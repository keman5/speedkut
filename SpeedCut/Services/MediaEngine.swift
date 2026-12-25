import AVFoundation
import CoreImage
import Photos
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// 交互优先门控：用户正在搓轨/缩放/播放时，后台缩略图硬解与长视频波形磁盘扫描自动让路，
/// 确保 100% VideoToolbox 解码器与闪存 I/O 带宽留给实时预览。
final class InteractionGate: @unchecked Sendable {
    static let shared = InteractionGate()

    private let lock = NSLock()
    private var activeUntil: CFAbsoluteTime = 0

    func markActive(duration: CFAbsoluteTime = 0.28) {
        let deadline = CFAbsoluteTimeGetCurrent() + duration
        lock.lock()
        if deadline > activeUntil {
            activeUntil = deadline
        }
        lock.unlock()
    }

    var isActive: Bool {
        lock.lock()
        let active = CFAbsoluteTimeGetCurrent() < activeUntil
        lock.unlock()
        return active
    }

    func waitIfActive() async {
        while !Task.isCancelled && isActive {
            try? await Task.sleep(nanoseconds: 45_000_000)
        }
    }
}

enum ExportDestination: Equatable, Sendable {
    case photos
    case originalFolder(URL)
}

struct ExportChunk: Codable, Equatable, Sendable, Identifiable {
    let index: Int
    let srcStart: Double
    let srcEnd: Double

    var id: Int { index }
    var duration: Double { max(0.05, srcEnd - srcStart) }
}

struct ExportSplitPointsSegment: Codable, Equatable, Sendable {
    let index: Int
    let start: Double
    let end: Double
    let duration: Double
    let sourceStart: Double
    let sourceEnd: Double
    let tag: String?
}

struct ExportSplitPointsDocument: Codable, Equatable, Sendable {
    let version: Int
    let videoFileName: String
    let sourceFileName: String
    let title: String
    let exportedAt: Date
    let totalDuration: Double
    let segmentCount: Int
    let splitPoints: [Double]
    let segments: [ExportSplitPointsSegment]
}

final class ActiveExportSessionBox: @unchecked Sendable {
    private let lock = NSLock()
    private weak var session: AVAssetExportSession?
    private var cancelled = false

    func set(_ newSession: AVAssetExportSession?) {
        lock.lock()
        let shouldCancel = cancelled
        session = newSession
        lock.unlock()
        if shouldCancel {
            newSession?.cancelExport()
        }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let s = session
        lock.unlock()
        s?.cancelExport()
    }

    var isCancelled: Bool {
        lock.lock()
        let c = cancelled
        lock.unlock()
        return c
    }
}

enum MediaEngineError: LocalizedError {
    case noKeptClips
    case exportSessionCreationFailed
    case exportFailed(String)
    case exportCancelled
    case photoLibraryDenied

    var errorDescription: String? {
        switch self {
        case .noKeptClips:
            return L10n.t("error.no_kept_clips")
        case .exportSessionCreationFailed:
            return L10n.t("error.export_session")
        case .exportFailed(let reason):
            return L10n.f("error.export_failed", reason)
        case .exportCancelled:
            return L10n.t("error.export_cancelled")
        case .photoLibraryDenied:
            return L10n.t("error.photo_denied")
        }
    }
}

actor MediaEngine {
    static let shared = MediaEngine()

    /// 生成项目列表封面图（480×270，取 min(1.0, duration * 0.3)）
    func generateCover(for url: URL, duration: Double) async -> PlatformImage? {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 480, height: 270)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.5, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.5, preferredTimescale: 600)

        let targetSec = min(1.0, max(0, duration * 0.3))
        let time = CMTime(seconds: targetSec, preferredTimescale: 600)
        guard let (cgImage, _) = try? await generator.image(at: time) else {
            return nil
        }
        return PlatformImage(cgImage: cgImage)
    }

    /// 读取视频显示宽高比（已应用 preferredTransform 旋转修正）
    nonisolated static func loadVideoAspectRatio(for url: URL) async -> CGFloat {
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .video).first else {
            return 16.0 / 9.0
        }
        guard let natural = try? await track.load(.naturalSize) else {
            return 16.0 / 9.0
        }
        let transform = (try? await track.load(.preferredTransform)) ?? .identity
        let transformed = natural.applying(transform)
        let w = abs(transformed.width)
        let h = abs(transformed.height)
        guard w > 1, h > 1 else { return 16.0 / 9.0 }
        return w / h
    }

    /// 并发流式生成视频时间轴缩略图（独立于 Actor，使用关键帧容差加速，分批回调）
    nonisolated static func generateThumbnails(
        for url: URL,
        duration: Double,
        count: Int,
        cacheDir: URL? = nil,
        onBatch: @escaping @Sendable ([(Int, PlatformImage)]) -> Void
    ) async -> [Int: PlatformImage] {
        let safeCount = max(1, count)
        let fm = FileManager.default
        if let cacheDir {
            try? fm.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        }

        // 先尝试从磁盘缓存秒读（并在后台线程完成位图预解码，避免主线程 Canvas 绘制时再解 JPEG）
        var results: [Int: PlatformImage] = [:]
        var missingIndices: [Int] = []
        if let cacheDir {
            var cachedBatch: [(Int, PlatformImage)] = []
            for idx in 0..<safeCount {
                if Task.isCancelled { return results }
                let fileURL = cacheDir.appendingPathComponent("\(idx).jpg")
                if let rawImg = PlatformImage(contentsOfFile: fileURL.path) {
                    let img = rawImg.preparingForDisplay() ?? rawImg
                    results[idx] = img
                    cachedBatch.append((idx, img))
                } else {
                    missingIndices.append(idx)
                }
            }
            if !cachedBatch.isEmpty {
                onBatch(cachedBatch)
            }
            if missingIndices.isEmpty {
                return results
            }
        } else {
            missingIndices = Array(0..<safeCount)
        }

        let asset = AVURLAsset(
            url: url,
            options: [AVURLAssetPreferPreciseDurationAndTimingKey: false]
        )
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 120, height: 72)
        // 放宽容差至关键帧对齐，跳过帧间解码
        generator.requestedTimeToleranceBefore = .positiveInfinity
        generator.requestedTimeToleranceAfter = .positiveInfinity

        // 逐帧协作式解码（绝不一次性向 mediaserverd 塞入 60 个 4K 解码请求阻塞 AVPlayer.seek）：
        // 用户一旦触摸轨道，立即在当前 1 帧结束后挂起让路
        let step = duration / Double(safeCount)
        var pendingBatch: [(Int, PlatformImage)] = []

        for idx in missingIndices {
            if Task.isCancelled { break }
            await InteractionGate.shared.waitIfActive()
            if Task.isCancelled { break }

            let sec = min(duration, (Double(idx) + 0.5) * step)
            let cm = CMTime(seconds: sec, preferredTimescale: 600)
            if let (cgImage, _) = try? await generator.image(at: cm) {
                let rawImg = PlatformImage(cgImage: cgImage)
                if let cacheDir, let data = rawImg.jpegData(compressionQuality: 0.65) {
                    let dst = cacheDir.appendingPathComponent("\(idx).jpg")
                    try? data.write(to: dst, options: [.atomic])
                }
                let readyImg = rawImg.preparingForDisplay() ?? rawImg
                results[idx] = readyImg
                pendingBatch.append((idx, readyImg))

                if pendingBatch.count >= 4 {
                    onBatch(pendingBatch)
                    pendingBatch.removeAll(keepingCapacity: true)
                }
            }
        }

        if !pendingBatch.isEmpty {
            onBatch(pendingBatch)
        }
        return results
    }

    /// 从真实视频音轨按时间轴精准分桶提取归一化波形振幅（支持磁盘缓存，4 kHz 单声道高速提取）
    nonisolated static func extractWaveform(
        for url: URL,
        duration: Double,
        bins: Int,
        cacheFile: URL? = nil
    ) async -> [Float] {
        let safeBins = max(1, bins)
        let safeDuration = max(0.1, duration)

        // 先尝试读取缓存
        if let cacheFile,
           let data = try? Data(contentsOf: cacheFile),
           let cached = try? JSONDecoder().decode([Float].self, from: data),
           cached.count == safeBins {
            return cached
        }

        let asset = AVURLAsset(
            url: url,
            options: [AVURLAssetPreferPreciseDurationAndTimingKey: false]
        )
        guard let track = try? await asset.loadTracks(withMediaType: .audio).first else {
            // 无音轨时返回平直线，避免误判静音
            return Array(repeating: 0.3, count: safeBins)
        }

        // 使用最通用的原生采样率/声道数 LinearPCM 设置，避免重采样或声道混音触发 NSInvalidArgumentException，
        // 同时省去 CoreAudio 重采样开销，解析速度更快
        let outputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]

        guard let reader = try? AVAssetReader(asset: asset) else {
            return Array(repeating: 0.3, count: safeBins)
        }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: outputSettings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else {
            return Array(repeating: 0.3, count: safeBins)
        }
        reader.add(output)
        guard reader.startReading() else {
            return Array(repeating: 0.3, count: safeBins)
        }

        var sumAbs = Array(repeating: Float(0), count: safeBins)
        var counts = Array(repeating: Int(0), count: safeBins)
        var scratchBytes = [UInt8]()
        var actualSampleRate = 44100.0
        var channelCount = 1
        var bufferCounter = 0

        while reader.status == .reading {
            if Task.isCancelled {
                reader.cancelReading()
                return Array(repeating: 0.3, count: safeBins)
            }
            bufferCounter &+= 1
            if (bufferCounter & 31) == 0 && InteractionGate.shared.isActive {
                await InteractionGate.shared.waitIfActive()
            }
            guard let sampleBuffer = output.copyNextSampleBuffer() else { break }
            let ptsSeconds = CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds
            guard ptsSeconds.isFinite else { continue }

            if let fmt = CMSampleBufferGetFormatDescription(sampleBuffer),
               let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fmt)?.pointee {
                if asbd.mSampleRate > 0 { actualSampleRate = asbd.mSampleRate }
                if asbd.mChannelsPerFrame > 0 { channelCount = Int(asbd.mChannelsPerFrame) }
            }

            guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { continue }

            let totalLength = CMBlockBufferGetDataLength(blockBuffer)
            let bytesPerFrame = MemoryLayout<Int16>.size * channelCount
            guard totalLength >= bytesPerFrame else { continue }

            // 安全拷贝到字节数组，彻底规避非连续 CMBlockBuffer 与内存未对齐崩溃
            if scratchBytes.count < totalLength {
                scratchBytes = [UInt8](repeating: 0, count: totalLength)
            }
            let copyStatus = scratchBytes.withUnsafeMutableBytes { rawBuf -> OSStatus in
                guard let base = rawBuf.baseAddress else { return kCMBlockBufferBadPointerParameterErr }
                return CMBlockBufferCopyDataBytes(blockBuffer, atOffset: 0, dataLength: totalLength, destination: base)
            }
            guard copyStatus == kCMBlockBufferNoErr else { continue }

            let frameCount = totalLength / bytesPerFrame
            // 每秒采样约 250 帧用于包络计算，兼顾精度与速度
            let frameStride = max(1, Int(actualSampleRate / 250.0))

            scratchBytes.withUnsafeBytes { rawBuf in
                var frame = 0
                while frame < frameCount {
                    let byteOffset = frame * bytesPerFrame
                    let sample = rawBuf.loadUnaligned(fromByteOffset: byteOffset, as: Int16.self)
                    let t = ptsSeconds + Double(frame) / actualSampleRate
                    let ratio = t / safeDuration
                    if ratio.isFinite {
                        let clampedRatio = min(0.9999, max(0.0, ratio))
                        let bin = min(safeBins - 1, max(0, Int(clampedRatio * Double(safeBins))))
                        let norm = abs(Float(sample)) / 32768.0
                        sumAbs[bin] += norm
                        counts[bin] += 1
                    }
                    frame += frameStride
                }
            }
        }

        var means = Array(repeating: Float(0.05), count: safeBins)
        var lastValue: Float = 0.05
        for b in 0..<safeBins {
            if counts[b] > 0 {
                let v = sumAbs[b] / Float(counts[b])
                means[b] = v
                lastValue = v
            } else {
                means[b] = lastValue
            }
        }

        let maxVal = max(0.001, means.max() ?? 1)
        let normalized = means.map { min(0.95, max(0.04, ($0 / maxVal) * 0.95)) }

        if let cacheFile, let encoded = try? JSONEncoder().encode(normalized) {
            try? FileManager.default.createDirectory(
                at: cacheFile.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try? encoded.write(to: cacheFile, options: [.atomic])
        }

        return normalized
    }

    /// 自动识别静音低能量区间（返回原片起止时间数组）
    static func detectSilentRanges(waveform: [Float], duration: Double, threshold: Float = 0.14, minDuration: Double = 1.2) -> [(Double, Double)] {
        guard !waveform.isEmpty, duration > 1 else { return [] }
        let binDur = duration / Double(waveform.count)
        var ranges: [(Double, Double)] = []
        var runStart: Int?

        for (i, amp) in waveform.enumerated() {
            if amp < threshold {
                if runStart == nil { runStart = i }
            } else if let s = runStart {
                let len = Double(i - s) * binDur
                if len >= minDuration {
                    ranges.append((Double(s) * binDur, Double(i) * binDur))
                }
                runStart = nil
            }
        }
        if let s = runStart {
            let len = Double(waveform.count - s) * binDur
            if len >= minDuration {
                ranges.append((Double(s) * binDur, duration))
            }
        }
        return ranges
    }

    /// 使用 AVMutableComposition 拼接保留片段并导出，支持写入系统相册或原文件夹（优先沿用原文件名，同名时自动追加 _v1 / _v2）
    func exportKeptClips(
        sourceURL: URL,
        baseFileName: String,
        keptClips: [ClipSegment],
        destination: ExportDestination,
        beforeWriteToFolder: (@MainActor @Sendable () -> Void)? = nil,
        progressHandler: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        guard !keptClips.isEmpty else {
            throw MediaEngineError.noKeptClips
        }

        let asset = AVURLAsset(url: sourceURL)
        let composition = AVMutableComposition()

        let srcVideoTrack = try? await asset.loadTracks(withMediaType: .video).first
        let srcAudioTrack = try? await asset.loadTracks(withMediaType: .audio).first

        let compVideo = srcVideoTrack != nil
            ? composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
            : nil
        let compAudio = srcAudioTrack != nil
            ? composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
            : nil

        if let srcVideoTrack, let compVideo {
            if let transform = try? await srcVideoTrack.load(.preferredTransform) {
                compVideo.preferredTransform = transform
            }
        }

        var cursor = CMTime.zero
        for clip in keptClips {
            let start = CMTime(seconds: clip.srcStart, preferredTimescale: 600)
            let dur = CMTime(seconds: max(0.1, clip.duration), preferredTimescale: 600)
            let range = CMTimeRange(start: start, duration: dur)

            if let srcVideoTrack, let compVideo {
                try compVideo.insertTimeRange(range, of: srcVideoTrack, at: cursor)
            }
            if let srcAudioTrack, let compAudio {
                try? compAudio.insertTimeRange(range, of: srcAudioTrack, at: cursor)
            }
            cursor = cursor + dur
        }

        // 先导出到唯一的临时文件，避免写入用户文件夹时出现半截损坏文件
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("clipflow_tmp_\(UUID().uuidString).mp4")
        try? FileManager.default.removeItem(at: tempURL)

        guard let exportSession = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetHighestQuality) else {
            throw MediaEngineError.exportSessionCreationFailed
        }
        exportSession.outputURL = tempURL
        exportSession.outputFileType = .mp4
        exportSession.shouldOptimizeForNetworkUse = true

        let progressTask = Task {
            while !Task.isCancelled {
                progressHandler(Double(exportSession.progress))
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }

        await exportSession.export()
        progressTask.cancel()

        switch exportSession.status {
        case .completed:
            progressHandler(1.0)
            switch destination {
            case .photos:
                let safeBase = Self.sanitizeBaseFileName(baseFileName)
                let namedTempURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent("\(safeBase).mp4")
                try? FileManager.default.removeItem(at: namedTempURL)
                try FileManager.default.moveItem(at: tempURL, to: namedTempURL)
                try await saveVideoToPhotos(url: namedTempURL)
                return namedTempURL

            case .originalFolder(let folderURL):
                await beforeWriteToFolder?()
                let destURL = Self.nextVersionedURL(
                    in: folderURL,
                    baseFileName: baseFileName,
                    ext: "mp4"
                )
                do {
                    try FileManager.default.copyItem(at: tempURL, to: destURL)
                    try? FileManager.default.removeItem(at: tempURL)
                    Self.writeSplitPointsJSON(
                        forExportedVideoURL: destURL,
                        sourceFileName: sourceURL.lastPathComponent,
                        title: baseFileName,
                        keptClips: keptClips
                    )
                    return destURL
                } catch {
                    try? FileManager.default.removeItem(at: tempURL)
                    throw error
                }
            }
        case .cancelled:
            try? FileManager.default.removeItem(at: tempURL)
            throw MediaEngineError.exportCancelled
        default:
            try? FileManager.default.removeItem(at: tempURL)
            let msg = exportSession.error?.localizedDescription ?? L10n.t("error.unknown")
            throw MediaEngineError.exportFailed(msg)
        }
    }

    /// 在目标文件夹中生成不重名的导出路径：
    /// 优先直接使用原文件名；若目标文件夹已存在同名文件，再追加 _v1, _v2, ...（若原名含 _vN 后缀，先剥离避免产生 _v1_v1）。
    nonisolated static func nextVersionedURL(in folderURL: URL, baseFileName: String, ext: String = "mp4") -> URL {
        let safeBase = sanitizeBaseFileName(baseFileName)
        let fm = FileManager.default
        let directCandidate = folderURL.appendingPathComponent("\(safeBase).\(ext)")
        if !fm.fileExists(atPath: directCandidate.path) {
            return directCandidate
        }
        let stem = stripVersionSuffix(safeBase)
        var version = 1
        while true {
            let candidate = folderURL.appendingPathComponent("\(stem)_v\(version).\(ext)")
            if !fm.fileExists(atPath: candidate.path) {
                return candidate
            }
            version += 1
        }
    }

    nonisolated private static func stripVersionSuffix(_ name: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: #"_v\d+$"#, options: [.caseInsensitive]) else {
            return name
        }
        let range = NSRange(name.startIndex..., in: name)
        let stripped = regex.stringByReplacingMatches(in: name, options: [], range: range, withTemplate: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return stripped.isEmpty ? name : stripped
    }

    private func saveVideoToPhotos(url: URL) async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            throw MediaEngineError.photoLibraryDenied
        }
        let targetFileName = url.lastPathComponent
        try await PHPhotoLibrary.shared().performChanges {
            let creationRequest = PHAssetCreationRequest.forAsset()
            let options = PHAssetResourceCreationOptions()
            options.originalFilename = targetFileName
            creationRequest.addResource(with: .video, fileURL: url, options: options)
        }
    }

    nonisolated private static func sanitizeBaseFileName(_ raw: String) -> String {
        let withoutExt = URL(fileURLWithPath: raw).deletingPathExtension().lastPathComponent
        let candidate = withoutExt.isEmpty ? raw : withoutExt
        let illegal = CharacterSet(charactersIn: "/:\\?%*|\"<>")
            .union(.controlCharacters)
            .union(.newlines)
        let cleaned = candidate
            .components(separatedBy: illegal)
            .joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? L10n.t("media.default_video_name") : cleaned
    }

    // MARK: - 分片断点续导引擎（Chunked Resumable Export）

    /// 将保留片段切分为不超过 `maxChunkDuration` 秒的检查点分片，支持随时暂停与断点续导
    nonisolated static func buildChunks(from keptClips: [ClipSegment], maxChunkDuration: Double = 12.0) -> [ExportChunk] {
        var chunks: [ExportChunk] = []
        var idx = 0
        for clip in keptClips {
            let start = max(0, clip.srcStart)
            let end = max(start + 0.05, clip.srcEnd)
            var cursor = start
            while cursor < end - 0.01 {
                let remaining = end - cursor
                let step = remaining <= maxChunkDuration + 2.5 ? remaining : maxChunkDuration
                let chunkEnd = min(end, cursor + step)
                chunks.append(ExportChunk(index: idx, srcStart: cursor, srcEnd: chunkEnd))
                idx += 1
                cursor = chunkEnd
            }
        }
        return chunks
    }

    /// 导出单个检查点分片到指定路径（先写临时文件，完成后原子替换，确保磁盘上存在的分片 100% 完整）
    nonisolated static func exportSingleChunk(
        sourceURL: URL,
        chunk: ExportChunk,
        outputURL: URL,
        sessionBox: ActiveExportSessionBox,
        progressHandler: @escaping @Sendable (Double) -> Void
    ) async throws {
        if sessionBox.isCancelled || Task.isCancelled {
            throw MediaEngineError.exportCancelled
        }

        let asset = AVURLAsset(url: sourceURL)
        let composition = AVMutableComposition()

        let srcVideoTrack = try? await asset.loadTracks(withMediaType: .video).first
        let srcAudioTrack = try? await asset.loadTracks(withMediaType: .audio).first

        let compVideo = srcVideoTrack != nil
            ? composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
            : nil
        let compAudio = srcAudioTrack != nil
            ? composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
            : nil

        if let srcVideoTrack, let compVideo,
           let transform = try? await srcVideoTrack.load(.preferredTransform) {
            compVideo.preferredTransform = transform
        }

        let start = CMTime(seconds: chunk.srcStart, preferredTimescale: 600)
        let dur = CMTime(seconds: max(0.05, chunk.duration), preferredTimescale: 600)
        let range = CMTimeRange(start: start, duration: dur)

        if let srcVideoTrack, let compVideo {
            try compVideo.insertTimeRange(range, of: srcVideoTrack, at: .zero)
        }
        if let srcAudioTrack, let compAudio {
            try? compAudio.insertTimeRange(range, of: srcAudioTrack, at: .zero)
        }

        let fm = FileManager.default
        try? fm.createDirectory(at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let tmpURL = outputURL.deletingLastPathComponent()
            .appendingPathComponent("tmp_chunk_\(chunk.index)_\(UUID().uuidString).mp4")
        try? fm.removeItem(at: tmpURL)

        guard let session = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetHighestQuality) else {
            throw MediaEngineError.exportSessionCreationFailed
        }
        session.outputURL = tmpURL
        session.outputFileType = .mp4
        session.shouldOptimizeForNetworkUse = false
        sessionBox.set(session)

        let progressTask = Task {
            while !Task.isCancelled {
                progressHandler(Double(session.progress))
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }

        await session.export()
        progressTask.cancel()
        sessionBox.set(nil)

        switch session.status {
        case .completed:
            try? fm.removeItem(at: outputURL)
            try fm.moveItem(at: tmpURL, to: outputURL)
            progressHandler(1.0)
        case .cancelled:
            try? fm.removeItem(at: tmpURL)
            throw MediaEngineError.exportCancelled
        default:
            try? fm.removeItem(at: tmpURL)
            if sessionBox.isCancelled || Task.isCancelled {
                throw MediaEngineError.exportCancelled
            }
            let msg = session.error?.localizedDescription ?? L10n.t("error.unknown")
            throw MediaEngineError.exportFailed(msg)
        }
    }

    /// 将所有已完成分片无损极速拼接为最终成品（优先 Passthrough 毫秒级封装，失败时自动降级 HighestQuality）
    nonisolated static func stitchChunks(
        chunkURLs: [URL],
        outputURL: URL,
        sessionBox: ActiveExportSessionBox,
        progressHandler: @escaping @Sendable (Double) -> Void
    ) async throws {
        guard !chunkURLs.isEmpty else {
            throw MediaEngineError.noKeptClips
        }
        if sessionBox.isCancelled || Task.isCancelled {
            throw MediaEngineError.exportCancelled
        }

        let fm = FileManager.default
        try? fm.createDirectory(at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)

        if chunkURLs.count == 1 {
            try? fm.removeItem(at: outputURL)
            try fm.copyItem(at: chunkURLs[0], to: outputURL)
            progressHandler(1.0)
            return
        }

        let composition = AVMutableComposition()
        let compVideo = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
        let compAudio = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)

        var cursor = CMTime.zero
        var didSetTransform = false
        var hasVideo = false
        var hasAudio = false

        for url in chunkURLs {
            if sessionBox.isCancelled || Task.isCancelled {
                throw MediaEngineError.exportCancelled
            }
            let asset = AVURLAsset(url: url)
            let vTrack = try? await asset.loadTracks(withMediaType: .video).first
            let aTrack = try? await asset.loadTracks(withMediaType: .audio).first

            let chunkDur: CMTime
            if let vTrack, let vRange = try? await vTrack.load(.timeRange), vRange.duration.seconds > 0.01 {
                chunkDur = vRange.duration
            } else {
                chunkDur = (try? await asset.load(.duration)) ?? .zero
            }
            guard chunkDur.seconds > 0.01 else { continue }
            let range = CMTimeRange(start: .zero, duration: chunkDur)

            if let vTrack, let compVideo {
                if !didSetTransform, let transform = try? await vTrack.load(.preferredTransform) {
                    compVideo.preferredTransform = transform
                    didSetTransform = true
                }
                try compVideo.insertTimeRange(range, of: vTrack, at: cursor)
                hasVideo = true
            }
            if let aTrack, let compAudio {
                let aRange = (try? await aTrack.load(.timeRange)) ?? range
                let safeAudioDur = CMTimeMinimum(chunkDur, aRange.duration)
                if safeAudioDur.seconds > 0.01 {
                    try? compAudio.insertTimeRange(CMTimeRange(start: .zero, duration: safeAudioDur), of: aTrack, at: cursor)
                    hasAudio = true
                }
            }
            cursor = cursor + chunkDur
        }

        if !hasVideo, let compVideo { composition.removeTrack(compVideo) }
        if !hasAudio, let compAudio { composition.removeTrack(compAudio) }

        let presets = [AVAssetExportPresetPassthrough, AVAssetExportPresetHighestQuality]
        var lastError: Error = MediaEngineError.exportSessionCreationFailed

        for preset in presets {
            if sessionBox.isCancelled || Task.isCancelled {
                throw MediaEngineError.exportCancelled
            }
            let tmpURL = outputURL.deletingLastPathComponent()
                .appendingPathComponent("tmp_stitch_\(UUID().uuidString).mp4")
            try? fm.removeItem(at: tmpURL)

            guard let session = AVAssetExportSession(asset: composition, presetName: preset) else {
                continue
            }
            session.outputURL = tmpURL
            session.outputFileType = .mp4
            session.shouldOptimizeForNetworkUse = true
            sessionBox.set(session)

            let progressTask = Task {
                while !Task.isCancelled {
                    progressHandler(Double(session.progress))
                    try? await Task.sleep(nanoseconds: 80_000_000)
                }
            }

            await session.export()
            progressTask.cancel()
            sessionBox.set(nil)

            switch session.status {
            case .completed:
                try? fm.removeItem(at: outputURL)
                try fm.moveItem(at: tmpURL, to: outputURL)
                progressHandler(1.0)
                return
            case .cancelled:
                try? fm.removeItem(at: tmpURL)
                throw MediaEngineError.exportCancelled
            default:
                try? fm.removeItem(at: tmpURL)
                if sessionBox.isCancelled || Task.isCancelled {
                    throw MediaEngineError.exportCancelled
                }
                let msg = session.error?.localizedDescription ?? L10n.t("error.unknown")
                lastError = MediaEngineError.exportFailed(msg)
            }
        }

        throw lastError
    }

    /// 将拼接完成的成品文件写入最终目标（系统相册或原文件夹）
    nonisolated static func deliverExportedFile(
        stitchedURL: URL,
        baseFileName: String,
        destination: ExportDestination,
        beforeWriteToFolder: (@MainActor @Sendable () -> Void)? = nil
    ) async throws -> URL {
        let fm = FileManager.default
        switch destination {
        case .photos:
            let safeBase = sanitizeBaseFileName(baseFileName)
            let namedTempURL = fm.temporaryDirectory
                .appendingPathComponent("\(safeBase).mp4")
            try? fm.removeItem(at: namedTempURL)
            try fm.copyItem(at: stitchedURL, to: namedTempURL)
            defer { try? fm.removeItem(at: namedTempURL) }
            try await MediaEngine.shared.saveVideoToPhotos(url: namedTempURL)
            return namedTempURL

        case .originalFolder(let folderURL):
            await beforeWriteToFolder?()
            let destURL = nextVersionedURL(
                in: folderURL,
                baseFileName: baseFileName,
                ext: "mp4"
            )
            try fm.copyItem(at: stitchedURL, to: destURL)
            return destURL
        }
    }

    // MARK: - 导出同名分割点 JSON 文件

    /// 返回与视频文件同路径、同名的 `.json` 文件路径
    nonisolated static func splitPointsURL(for videoURL: URL) -> URL {
        videoURL.deletingPathExtension().appendingPathExtension("json")
    }

    /// 从历史分片列表还原保留片段（合并仅因 12s 编码分片产生的连续边界，保留真实删段分割点）
    nonisolated static func reconstructClips(from chunks: [ExportChunk]) -> [ClipSegment] {
        guard !chunks.isEmpty else { return [] }
        let sorted = chunks.sorted { $0.index < $1.index }
        var merged: [(Double, Double)] = []
        for chunk in sorted {
            if let last = merged.last, abs(last.1 - chunk.srcStart) < 0.02 {
                merged[merged.count - 1].1 = max(last.1, chunk.srcEnd)
            } else {
                merged.append((chunk.srcStart, chunk.srcEnd))
            }
        }
        return merged.map { start, end in
            ClipSegment(
                id: ClipSegment.newID(),
                srcStart: start,
                srcEnd: max(start + 0.05, end),
                markedDelete: false,
                tag: ""
            )
        }
    }

    /// 在导出视频同路径生成同名分割点 `.json` 文件
    @discardableResult
    nonisolated static func writeSplitPointsJSON(
        forExportedVideoURL videoURL: URL,
        sourceFileName: String,
        title: String,
        keptClips: [ClipSegment],
        exportedAt: Date = Date(),
        overwrite: Bool = true
    ) -> URL? {
        let jsonURL = splitPointsURL(for: videoURL)
        let fm = FileManager.default
        if !overwrite && fm.fileExists(atPath: jsonURL.path) {
            return jsonURL
        }

        func round3(_ value: Double) -> Double {
            (value * 1000.0).rounded() / 1000.0
        }

        var cursor = 0.0
        var segments: [ExportSplitPointsSegment] = []
        var splitPoints: [Double] = []

        for (idx, clip) in keptClips.enumerated() {
            let dur = max(0.05, clip.srcEnd - clip.srcStart)
            let segStart = round3(cursor)
            cursor += dur
            let segEnd = round3(cursor)

            segments.append(
                ExportSplitPointsSegment(
                    index: idx,
                    start: segStart,
                    end: segEnd,
                    duration: round3(dur),
                    sourceStart: round3(clip.srcStart),
                    sourceEnd: round3(clip.srcEnd),
                    tag: clip.tag.isEmpty ? nil : clip.tag
                )
            )
            if idx < keptClips.count - 1 {
                splitPoints.append(segEnd)
            }
        }

        let doc = ExportSplitPointsDocument(
            version: 1,
            videoFileName: videoURL.lastPathComponent,
            sourceFileName: sourceFileName,
            title: title,
            exportedAt: exportedAt,
            totalDuration: round3(cursor),
            segmentCount: segments.count,
            splitPoints: splitPoints,
            segments: segments
        )

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]

        guard let data = try? encoder.encode(doc) else { return nil }
        do {
            try data.write(to: jsonURL, options: [.atomic])
            return jsonURL
        } catch {
            return nil
        }
    }
}
