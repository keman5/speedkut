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
    private var exportActive: Bool = false

    func markActive(duration: CFAbsoluteTime = 0.28) {
        let deadline = CFAbsoluteTimeGetCurrent() + duration
        lock.lock()
        if deadline > activeUntil {
            activeUntil = deadline
        }
        lock.unlock()
    }

    func setExportActive(_ active: Bool) {
        lock.lock()
        exportActive = active
        lock.unlock()
    }

    var isExportActive: Bool {
        lock.lock()
        let active = exportActive
        lock.unlock()
        return active
    }

    var isUserInteracting: Bool {
        lock.lock()
        let active = CFAbsoluteTimeGetCurrent() < activeUntil
        lock.unlock()
        return active
    }

    var isActive: Bool {
        lock.lock()
        let active = exportActive || CFAbsoluteTimeGetCurrent() < activeUntil
        lock.unlock()
        return active
    }

    func waitIfActive() async {
        while !Task.isCancelled && isActive {
            try? await Task.sleep(nanoseconds: 45_000_000)
        }
    }

    func waitIfUserInteracting() async {
        while !Task.isCancelled && isUserInteracting {
            try? await Task.sleep(nanoseconds: 35_000_000)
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
    private var cancelHandler: (() -> Void)?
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

    func setCancelHandler(_ handler: (() -> Void)?) {
        lock.lock()
        let shouldCancel = cancelled
        cancelHandler = handler
        lock.unlock()
        if shouldCancel {
            handler?()
        }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let s = session
        let handler = cancelHandler
        cancelHandler = nil
        lock.unlock()
        s?.cancelExport()
        handler?()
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

    func duration(for url: URL) async -> Double {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: false])
        if let value = try? await asset.load(.duration).seconds, value.isFinite, value > 0 {
            return value
        }
        return VideoDecoder(url)?.info.duration ?? 0
    }

    /// 生成项目列表封面图（480×270，取 min(1.0, duration * 0.3)）
    func generateCover(for url: URL, duration: Double) async -> PlatformImage? {
        let asset = await AVURLAsset.editingAsset(for: url)
        let targetSec = min(1.0, max(0, duration * 0.3))
        if !(await asset.supportsEditing) {
            guard let decoder = VideoDecoder(url),
                  let frame = decoder.image(at: targetSec, maxSize: 480) ?? decoder.image(at: 0, maxSize: 480)
            else { return nil }
            return PlatformImage(cgImage: frame)
        }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 480, height: 270)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.5, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.5, preferredTimescale: 600)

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

        let asset = await AVURLAsset.editingAsset(for: url)
        let decoder = await asset.supportsEditing ? nil : VideoDecoder(url)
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
            let frame: CGImage?
            if let decoder {
                frame = decoder.image(at: sec, maxSize: 120)
            } else {
                frame = try? await generator.image(at: cm).image
            }
            if let cgImage = frame {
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

    nonisolated static let pcmFileName = "audio_48k_f32.pcm"
    nonisolated static let pcmReadyMarkerName = "audio_48k_f32.pcm.ready"

    nonisolated static func pcmReadyMarkerURL(in cacheDir: URL) -> URL {
        cacheDir.appendingPathComponent(pcmReadyMarkerName)
    }

    nonisolated static func loadCachedPCMAndWaveform(
        cacheDir: URL?,
        bins: Int
    ) -> (pcmURL: URL, waveform: [Float])? {
        guard let cacheDir else { return nil }
        let fm = FileManager.default
        let pcmURL = cacheDir.appendingPathComponent(pcmFileName)
        let readyURL = pcmReadyMarkerURL(in: cacheDir)
        let waveFile = cacheDir.appendingPathComponent("wave_\(max(1, bins)).json")
        guard fm.fileExists(atPath: readyURL.path),
              let size = (try? fm.attributesOfItem(atPath: pcmURL.path)[.size] as? NSNumber)?.int64Value,
              size >= 16,
              let data = try? Data(contentsOf: waveFile),
              let wave = try? JSONDecoder().decode([Float].self, from: data),
              wave.count == max(1, bins) else {
            return nil
        }
        return (pcmURL, wave)
    }

    nonisolated static func loadCachedWaveform(cacheDir: URL?, bins: Int) -> [Float]? {
        guard let cacheDir else { return nil }
        let safeBins = max(1, bins)
        let waveFile = cacheDir.appendingPathComponent("wave_\(safeBins).json")
        guard let data = try? Data(contentsOf: waveFile),
              let wave = try? JSONDecoder().decode([Float].self, from: data),
              wave.count == safeBins else {
            return nil
        }
        return wave
    }

    private final class CancellableFlagBox: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        func cancel() { lock.lock(); cancelled = true; lock.unlock() }
        func isCancelled() -> Bool { lock.lock(); let v = cancelled; lock.unlock(); return v }
    }

    /// 非原生格式后台流式将 48kHz 单声道 Float32 PCM 写入 mmap 缓冲区（实时发布 validSamplesAtomic）
    nonisolated static func streamDecodedPCM(
        url: URL,
        mapped: MappedPCMFile,
        validSamplesPtr: UnsafeMutablePointer<SCAtomicU64>,
        readyMarkerURL: URL
    ) async -> Bool {
        guard url.isFileURL, let mutableBuf = mapped.mutableSamples, let basePtr = mutableBuf.baseAddress else {
            return false
        }
        let maxSamples = Int64(mutableBuf.count)
        let cancelBox = CancellableFlagBox()

        return await withTaskCancellationHandler {
            let ok: Bool = await Task.detached(priority: .utility) {
                var written: Int64 = 0
                let ctx = Unmanaged.passUnretained(cancelBox).toOpaque()
                let cb: @convention(c) (UnsafeMutableRawPointer?) -> Bool = { rawCtx in
                    guard let rawCtx else { return true }
                    return Unmanaged<CancellableFlagBox>.fromOpaque(rawCtx).takeUnretainedValue().isCancelled()
                }
                let result = SCExtractPCMIntoMappedBuffer(
                    url.path,
                    basePtr,
                    maxSamples,
                    validSamplesPtr,
                    &written,
                    cb,
                    ctx
                )
                return result && written >= 2
            }.value

            if ok && !Task.isCancelled {
                try? Data("ok".utf8).write(to: readyMarkerURL, options: [.atomic])
                return true
            }
            return false
        } onCancel: {
            cancelBox.cancel()
        }
    }

    /// 原生格式单遍流式写入 mmap PCM 缓冲区 + 同步计算波形（零 `FileHandle.write` 系统调用，首 50ms 即可出声）
    nonisolated static func streamNativePCMAndWaveform(
        for url: URL,
        duration: Double,
        bins: Int,
        mapped: MappedPCMFile,
        validSamplesPtr: UnsafeMutablePointer<SCAtomicU64>,
        waveFile: URL?,
        readyMarkerURL: URL?
    ) async -> (completed: Bool, waveform: [Float]) {
        let safeBins = max(1, bins)
        let safeDuration = max(0.1, duration)
        guard let mutableBuf = mapped.mutableSamples, let basePtr = mutableBuf.baseAddress else {
            let fallback = await extractWaveform(for: url, duration: safeDuration, bins: safeBins, decodedInfo: nil, cacheFile: waveFile)
            return (false, fallback)
        }
        let maxSamples = mutableBuf.count
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: false])
        guard let tracks = try? await asset.loadTracks(withMediaType: .audio), !tracks.isEmpty else {
            // 兜底 C 层探测音轨
            let ok = await streamDecodedPCM(
                url: url,
                mapped: mapped,
                validSamplesPtr: validSamplesPtr,
                readyMarkerURL: readyMarkerURL ?? mapped.fileURL.appendingPathExtension("ready")
            )
            let wave = ok
                ? (extractWaveformViaC(url: url, duration: safeDuration, bins: safeBins, cacheFile: waveFile) ?? Array(repeating: 0.3, count: safeBins))
                : Array(repeating: 0.3, count: safeBins)
            return (ok, wave)
        }

        let outputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]

        guard let reader = try? AVAssetReader(asset: asset) else {
            let ok = await streamDecodedPCM(
                url: url,
                mapped: mapped,
                validSamplesPtr: validSamplesPtr,
                readyMarkerURL: readyMarkerURL ?? mapped.fileURL.appendingPathExtension("ready")
            )
            let wave = await extractWaveform(for: url, duration: safeDuration, bins: safeBins, decodedInfo: nil, cacheFile: waveFile)
            return (ok, wave)
        }

        let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: outputSettings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else {
            let wave = await extractWaveform(for: url, duration: safeDuration, bins: safeBins, decodedInfo: nil, cacheFile: waveFile)
            return (false, wave)
        }
        reader.add(output)
        guard reader.startReading() else {
            let ok = await streamDecodedPCM(
                url: url,
                mapped: mapped,
                validSamplesPtr: validSamplesPtr,
                readyMarkerURL: readyMarkerURL ?? mapped.fileURL.appendingPathExtension("ready")
            )
            let wave = await extractWaveform(for: url, duration: safeDuration, bins: safeBins, decodedInfo: nil, cacheFile: waveFile)
            return (ok, wave)
        }

        let targetSR = 48_000.0
        let maxGapSamples = 48_000 * 10
        let publishStep = 24_000 // ~0.5s
        var writtenSamples = 0
        var lastPublished = 0
        var sumAbs = Array(repeating: Float(0), count: safeBins)
        var counts = Array(repeating: Int(0), count: safeBins)
        var scratchBytes = [UInt8]()

        while reader.status == .reading {
            if Task.isCancelled {
                reader.cancelReading()
                return (false, Array(repeating: 0.3, count: safeBins))
            }
            guard let sb = output.copyNextSampleBuffer() else { break }
            let pts = CMSampleBufferGetPresentationTimeStamp(sb)
            guard pts.isNumeric, let block = CMSampleBufferGetDataBuffer(sb) else { continue }

            // PTS 对齐：文件由 ftruncate 预置零静音，只需推进游标即可
            let ptsSec = pts.seconds
            if ptsSec.isFinite && ptsSec > 0 {
                let startSample = Int((ptsSec * targetSR).rounded())
                if startSample > writtenSamples + 240 {
                    let gap = min(maxGapSamples, startSample - writtenSamples)
                    writtenSamples = min(maxSamples, writtenSamples + gap)
                }
            }
            if writtenSamples >= maxSamples { break }

            let totalBytes = CMBlockBufferGetDataLength(block)
            let incomingCount = totalBytes / MemoryLayout<Float>.size
            guard incomingCount > 0 else { continue }
            let sampleCount = min(incomingCount, maxSamples - writtenSamples)
            guard sampleCount > 0 else { break }
            let copyBytes = sampleCount * MemoryLayout<Float>.size

            var lengthAtOffset = 0
            var totalLenOut = 0
            var dataPtr: UnsafeMutablePointer<CChar>?
            let status = CMBlockBufferGetDataPointer(
                block,
                atOffset: 0,
                lengthAtOffsetOut: &lengthAtOffset,
                totalLengthOut: &totalLenOut,
                dataPointerOut: &dataPtr
            )

            let dstPtr = basePtr.advanced(by: writtenSamples)
            if status == kCMBlockBufferNoErr, let dataPtr, lengthAtOffset >= copyBytes {
                memcpy(dstPtr, dataPtr, copyBytes)
            } else {
                if scratchBytes.count < copyBytes {
                    scratchBytes = [UInt8](repeating: 0, count: copyBytes)
                }
                let copyStatus = scratchBytes.withUnsafeMutableBytes { rawBuf -> OSStatus in
                    guard let base = rawBuf.baseAddress else { return kCMBlockBufferBadPointerParameterErr }
                    return CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: copyBytes, destination: base)
                }
                guard copyStatus == kCMBlockBufferNoErr else { continue }
                scratchBytes.withUnsafeBytes { rawBuf in
                    if let src = rawBuf.baseAddress {
                        memcpy(dstPtr, src, copyBytes)
                    }
                }
            }

            // 同步累计波形包络（零二次解码）
            let baseSec = Double(writtenSamples) / targetSR
            let invDur = 1.0 / safeDuration
            let binsDouble = Double(safeBins)
            let stride = sampleCount > 256 ? max(1, sampleCount / 64) : 1
            var i = 0
            while i < sampleCount {
                let s = dstPtr[i]
                let t = baseSec + Double(i) / targetSR
                let ratio = min(0.9999, max(0.0, t * invDur))
                let b = min(safeBins - 1, max(0, Int(ratio * binsDouble)))
                sumAbs[b] += s.isFinite ? abs(s) : 0
                counts[b] += 1
                i += stride
            }

            writtenSamples += sampleCount
            if (writtenSamples - lastPublished) >= publishStep {
                SCAtomicStoreU64(validSamplesPtr, UInt64(writtenSamples))
                lastPublished = writtenSamples
            }
        }

        if writtenSamples > lastPublished {
            SCAtomicStoreU64(validSamplesPtr, UInt64(writtenSamples))
        }

        if Task.isCancelled {
            return (false, Array(repeating: 0.3, count: safeBins))
        }

        guard reader.status == .completed, writtenSamples >= 2 else {
            let ok = await streamDecodedPCM(
                url: url,
                mapped: mapped,
                validSamplesPtr: validSamplesPtr,
                readyMarkerURL: readyMarkerURL ?? mapped.fileURL.appendingPathExtension("ready")
            )
            let wave = await extractWaveform(for: url, duration: safeDuration, bins: safeBins, decodedInfo: nil, cacheFile: waveFile)
            return (ok, wave)
        }

        let normalized = Self.finalizeWaveform(sumAbs: sumAbs, counts: counts, safeBins: safeBins, cacheFile: waveFile)
        if let readyMarkerURL {
            try? Data("ok".utf8).write(to: readyMarkerURL, options: [.atomic])
        }
        return (true, normalized)
    }

    /// 单遍预处理：一次性将音轨解为 48kHz 单声道 Float32 PCM 文件（供 mmap 实时搓轨主时钟），并同步产出波形振幅数组。
    nonisolated static func prepareAudioPCMAndWaveform(
        for url: URL,
        duration: Double,
        bins: Int,
        decodedInfo: SCMediaInfo? = nil,
        cacheDir: URL? = nil
    ) async -> (pcmURL: URL?, waveform: [Float]) {
        let safeBins = max(1, bins)
        let safeDuration = max(0.1, duration)
        let fm = FileManager.default

        let pcmURL = cacheDir?.appendingPathComponent("audio_48k_f32.pcm")
        let waveFile = cacheDir?.appendingPathComponent("wave_\(safeBins).json")

        if let pcmURL, let waveFile {
            let pcmSize = (try? fm.attributesOfItem(atPath: pcmURL.path)[.size] as? NSNumber)?.int64Value ?? 0
            if pcmSize >= 16,
               let data = try? Data(contentsOf: waveFile),
               let cachedWave = try? JSONDecoder().decode([Float].self, from: data),
               cachedWave.count == safeBins {
                return (pcmURL, cachedWave)
            }
        }

        if let cacheDir {
            try? fm.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        }

        // 若无缓存目录，仍回退到纯波形提取
        guard let pcmURL else {
            let wave = await extractWaveform(for: url, duration: safeDuration, bins: safeBins, decodedInfo: decodedInfo, cacheFile: waveFile)
            return (nil, wave)
        }

        // 非原生格式（MKV/TS/AV1 等）：直接走 C 层 FFmpeg 单遍导出 48kHz Float32 PCM + 波形
        if let decodedInfo {
            guard decodedInfo.hasAudio else {
                let flat = Array(repeating: Float(0.3), count: safeBins)
                return (nil, flat)
            }
            var waveOut = Array(repeating: Float(0.3), count: safeBins)
            let ok = waveOut.withUnsafeMutableBufferPointer { buf -> Bool in
                guard let base = buf.baseAddress else { return false }
                return SCExtractPCMToFile(url.path, pcmURL.path, safeDuration, Int32(safeBins), base)
            }
            if ok && !Task.isCancelled {
                if let waveFile, let encoded = try? JSONEncoder().encode(waveOut) {
                    try? encoded.write(to: waveFile, options: [.atomic])
                }
                return (pcmURL, waveOut)
            }
            let fallbackWave = await extractWaveform(for: url, duration: safeDuration, bins: safeBins, decodedInfo: decodedInfo, cacheFile: waveFile)
            return (nil, fallbackWave)
        }

        // 原生格式（MP4/MOV/hev1）：使用 AVAssetReaderAudioMixOutput 单遍解出 48kHz 单声道 Float32 PCM + 波形
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: false])
        guard let tracks = try? await asset.loadTracks(withMediaType: .audio), !tracks.isEmpty else {
            // 兜底尝试 C 层探测音轨
            var waveOut = Array(repeating: Float(0.3), count: safeBins)
            let ok = waveOut.withUnsafeMutableBufferPointer { buf -> Bool in
                guard let base = buf.baseAddress else { return false }
                return SCExtractPCMToFile(url.path, pcmURL.path, safeDuration, Int32(safeBins), base)
            }
            if ok && !Task.isCancelled {
                if let waveFile, let encoded = try? JSONEncoder().encode(waveOut) {
                    try? encoded.write(to: waveFile, options: [.atomic])
                }
                return (pcmURL, waveOut)
            }
            return (nil, Array(repeating: Float(0.3), count: safeBins))
        }

        let tmpURL = pcmURL.deletingLastPathComponent()
            .appendingPathComponent("tmp_audio_\(UUID().uuidString).pcm")
        try? fm.removeItem(at: tmpURL)
        guard fm.createFile(atPath: tmpURL.path, contents: nil),
              let handle = try? FileHandle(forWritingTo: tmpURL) else {
            return (nil, Array(repeating: Float(0.3), count: safeBins))
        }

        let outputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]

        guard let reader = try? AVAssetReader(asset: asset) else {
            try? handle.close()
            try? fm.removeItem(at: tmpURL)
            return await fallbackPCMWithFFmpeg(url: url, pcmURL: pcmURL, waveFile: waveFile, duration: safeDuration, bins: safeBins)
        }

        let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: outputSettings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else {
            try? handle.close()
            try? fm.removeItem(at: tmpURL)
            return await fallbackPCMWithFFmpeg(url: url, pcmURL: pcmURL, waveFile: waveFile, duration: safeDuration, bins: safeBins)
        }
        reader.add(output)
        guard reader.startReading() else {
            try? handle.close()
            try? fm.removeItem(at: tmpURL)
            return await fallbackPCMWithFFmpeg(url: url, pcmURL: pcmURL, waveFile: waveFile, duration: safeDuration, bins: safeBins)
        }

        let targetSR = 48_000.0
        let maxGapSamples = 48_000 * 10
        let zeroChunk = Data(count: 4096 * MemoryLayout<Float>.size)
        var writtenSamples = 0
        var sumAbs = Array(repeating: Float(0), count: safeBins)
        var counts = Array(repeating: Int(0), count: safeBins)
        var scratchBytes = [UInt8]()
        var writeFailed = false

        while reader.status == .reading {
            if Task.isCancelled {
                reader.cancelReading()
                try? handle.close()
                try? fm.removeItem(at: tmpURL)
                return (nil, Array(repeating: Float(0.3), count: safeBins))
            }
            guard let sb = output.copyNextSampleBuffer() else { break }
            let pts = CMSampleBufferGetPresentationTimeStamp(sb)
            guard pts.isNumeric, let block = CMSampleBufferGetDataBuffer(sb) else { continue }

            // PTS 对齐补静音（单次空隙上限 10s，防异常时间戳撑爆磁盘）
            let ptsSec = pts.seconds
            if ptsSec.isFinite && ptsSec > 0 {
                let startSample = Int((ptsSec * targetSR).rounded())
                if startSample > writtenSamples + 240 {
                    var gap = min(maxGapSamples, startSample - writtenSamples)
                    while gap > 0 {
                        let step = min(4096, gap)
                        do {
                            if step == 4096 {
                                try handle.write(contentsOf: zeroChunk)
                            } else {
                                try handle.write(contentsOf: zeroChunk.prefix(step * MemoryLayout<Float>.size))
                            }
                        } catch {
                            writeFailed = true
                            break
                        }
                        writtenSamples += step
                        gap -= step
                    }
                    if writeFailed { break }
                }
            }

            let totalBytes = CMBlockBufferGetDataLength(block)
            let sampleCount = totalBytes / MemoryLayout<Float>.size
            guard sampleCount > 0 else { continue }
            let alignedBytes = sampleCount * MemoryLayout<Float>.size

            var lengthAtOffset = 0
            var totalLenOut = 0
            var dataPtr: UnsafeMutablePointer<CChar>?
            let status = CMBlockBufferGetDataPointer(
                block,
                atOffset: 0,
                lengthAtOffsetOut: &lengthAtOffset,
                totalLengthOut: &totalLenOut,
                dataPointerOut: &dataPtr
            )

            let baseSec = Double(writtenSamples) / targetSR
            let invDur = 1.0 / safeDuration
            let binsDouble = Double(safeBins)
            let stride = sampleCount > 256 ? max(1, sampleCount / 64) : 1

            @inline(__always)
            func accumulateAndWrite(raw: UnsafeRawBufferPointer) -> Bool {
                var i = 0
                while i < sampleCount {
                    let s = raw.loadUnaligned(fromByteOffset: i * 4, as: Float.self)
                    let t = baseSec + Double(i) / targetSR
                    let ratio = min(0.9999, max(0.0, t * invDur))
                    let b = min(safeBins - 1, max(0, Int(ratio * binsDouble)))
                    sumAbs[b] += s.isFinite ? abs(s) : 0
                    counts[b] += 1
                    i += stride
                }
                do {
                    try handle.write(contentsOf: Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: raw.baseAddress!), count: alignedBytes, deallocator: .none))
                    return true
                } catch {
                    return false
                }
            }

            if status == kCMBlockBufferNoErr, let dataPtr, lengthAtOffset >= alignedBytes {
                if !accumulateAndWrite(raw: UnsafeRawBufferPointer(start: dataPtr, count: alignedBytes)) {
                    writeFailed = true
                    break
                }
            } else {
                if scratchBytes.count < alignedBytes {
                    scratchBytes = [UInt8](repeating: 0, count: alignedBytes)
                }
                let copyStatus = scratchBytes.withUnsafeMutableBytes { rawBuf -> OSStatus in
                    guard let base = rawBuf.baseAddress else { return kCMBlockBufferBadPointerParameterErr }
                    return CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: alignedBytes, destination: base)
                }
                guard copyStatus == kCMBlockBufferNoErr else { continue }
                let wrote = scratchBytes.withUnsafeBytes { rawBuf in
                    accumulateAndWrite(raw: UnsafeRawBufferPointer(start: rawBuf.baseAddress!, count: alignedBytes))
                }
                if !wrote {
                    writeFailed = true
                    break
                }
            }
            writtenSamples += sampleCount
        }

        try? handle.close()

        guard !writeFailed, reader.status == .completed, writtenSamples >= 2 else {
            try? fm.removeItem(at: tmpURL)
            return await fallbackPCMWithFFmpeg(url: url, pcmURL: pcmURL, waveFile: waveFile, duration: safeDuration, bins: safeBins)
        }

        try? fm.removeItem(at: pcmURL)
        do {
            try fm.moveItem(at: tmpURL, to: pcmURL)
        } catch {
            try? fm.removeItem(at: tmpURL)
            return await fallbackPCMWithFFmpeg(url: url, pcmURL: pcmURL, waveFile: waveFile, duration: safeDuration, bins: safeBins)
        }

        let normalized = Self.finalizeWaveform(sumAbs: sumAbs, counts: counts, safeBins: safeBins, cacheFile: waveFile)
        return (pcmURL, normalized)
    }

    private nonisolated static func fallbackPCMWithFFmpeg(
        url: URL,
        pcmURL: URL,
        waveFile: URL?,
        duration: Double,
        bins: Int
    ) async -> (pcmURL: URL?, waveform: [Float]) {
        var waveOut = Array(repeating: Float(0.3), count: bins)
        let ok = waveOut.withUnsafeMutableBufferPointer { buf -> Bool in
            guard let base = buf.baseAddress else { return false }
            return SCExtractPCMToFile(url.path, pcmURL.path, duration, Int32(bins), base)
        }
        if ok && !Task.isCancelled {
            if let waveFile, let encoded = try? JSONEncoder().encode(waveOut) {
                try? encoded.write(to: waveFile, options: [.atomic])
            }
            return (pcmURL, waveOut)
        }
        let wave = await extractWaveform(for: url, duration: duration, bins: bins, decodedInfo: nil, cacheFile: waveFile)
        return (nil, wave)
    }

    /// 后台生成 720p 全关键帧代理（H.264 All-Intra，保留真实帧 PTS 与旋转信息），用于零延迟正拖/倒拖。
    nonisolated static func generateAllIntraProxy(
        for url: URL,
        decodedInfo: SCMediaInfo?,
        cacheDir: URL
    ) async -> URL? {
        let fm = FileManager.default
        try? fm.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        let proxyURL = cacheDir.appendingPathComponent("proxy_720p_allintra.mp4")
        let existingSize = (try? fm.attributesOfItem(atPath: proxyURL.path)[.size] as? NSNumber)?.int64Value ?? 0
        if existingSize > 1024 {
            return proxyURL
        }

        if Task.isCancelled || InteractionGate.shared.isExportActive {
            return nil
        }

        let tmpURL = cacheDir.appendingPathComponent("tmp_proxy_\(UUID().uuidString).mp4")
        try? fm.removeItem(at: tmpURL)

        let success: Bool
        if let decodedInfo {
            success = await generateProxyFromDecoder(url: url, info: decodedInfo, outputURL: tmpURL)
        } else {
            success = await generateProxyNative(url: url, outputURL: tmpURL)
        }

        guard success, !Task.isCancelled else {
            try? fm.removeItem(at: tmpURL)
            return nil
        }

        try? fm.removeItem(at: proxyURL)
        do {
            try fm.moveItem(at: tmpURL, to: proxyURL)
            return proxyURL
        } catch {
            try? fm.removeItem(at: tmpURL)
            return nil
        }
    }

    private nonisolated static func evenSize(width: CGFloat, height: CGFloat, maxEdge: CGFloat = 720) -> (Int, Int) {
        let safeW = max(16, width)
        let safeH = max(16, height)
        let scale = min(1.0, maxEdge / max(safeW, safeH))
        var w = max(16, Int((safeW * scale).rounded()))
        var h = max(16, Int((safeH * scale).rounded()))
        if w % 2 != 0 { w -= 1 }
        if h % 2 != 0 { h -= 1 }
        return (max(16, w), max(16, h))
    }

    private nonisolated static func generateProxyNative(url: URL, outputURL: URL) async -> Bool {
        let asset = await AVURLAsset.editingAsset(for: url)
        guard let vTrack = try? await asset.loadTracks(withMediaType: .video).first,
              let natural = try? await vTrack.load(.naturalSize) else {
            return false
        }
        let transform = (try? await vTrack.load(.preferredTransform)) ?? .identity
        let (targetW, targetH) = evenSize(width: abs(natural.width), height: abs(natural.height), maxEdge: 720)

        guard let reader = try? AVAssetReader(asset: asset) else { return false }
        let readSettings: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferWidthKey as String: targetW,
            kCVPixelBufferHeightKey as String: targetH,
        ]
        let readerOutput = AVAssetReaderTrackOutput(track: vTrack, outputSettings: readSettings)
        readerOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(readerOutput) else { return false }
        reader.add(readerOutput)

        guard let writer = try? AVAssetWriter(outputURL: outputURL, fileType: .mp4) else { return false }
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: targetW,
            AVVideoHeightKey: targetH,
            AVVideoCompressionPropertiesKey: [
                AVVideoMaxKeyFrameIntervalKey: 1,
                AVVideoAllowFrameReorderingKey: false,
                AVVideoAverageBitRateKey: 5_500_000,
                AVVideoExpectedSourceFrameRateKey: 30,
            ],
        ]
        let writerInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        writerInput.expectsMediaDataInRealTime = false
        writerInput.transform = transform
        guard writer.canAdd(writerInput) else { return false }
        writer.add(writerInput)

        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: writerInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelBufferWidthKey as String: targetW,
                kCVPixelBufferHeightKey as String: targetH,
            ]
        )

        guard reader.startReading(), writer.startWriting() else {
            reader.cancelReading()
            return false
        }
        writer.startSession(atSourceTime: .zero)

        var frameCount = 0
        var cancelled = false
        while reader.status == .reading {
            if Task.isCancelled || InteractionGate.shared.isExportActive {
                cancelled = true
                break
            }
            while !writerInput.isReadyForMoreMediaData {
                if Task.isCancelled || InteractionGate.shared.isExportActive {
                    cancelled = true
                    break
                }
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
            if cancelled { break }
            guard let sb = readerOutput.copyNextSampleBuffer() else { break }
            let pts = CMSampleBufferGetPresentationTimeStamp(sb)
            guard pts.isNumeric, let pb = CMSampleBufferGetImageBuffer(sb) else { continue }
            if !adaptor.append(pb, withPresentationTime: pts) {
                cancelled = true
                break
            }
            frameCount += 1
        }

        if cancelled || frameCount == 0 {
            reader.cancelReading()
            writer.cancelWriting()
            return false
        }

        writerInput.markAsFinished()
        await writer.finishWriting()
        return writer.status == .completed
    }

    private nonisolated static func generateProxyFromDecoder(url: URL, info: SCMediaInfo, outputURL: URL) async -> Bool {
        guard let decoder = VideoDecoder(url) else { return false }
        let (targetW, targetH) = evenSize(width: CGFloat(info.width), height: CGFloat(info.height), maxEdge: 720)
        let fps = max(1.0, min(60.0, info.fps))
        let totalFrames = max(1, Int((info.duration * fps).rounded()))

        guard let writer = try? AVAssetWriter(outputURL: outputURL, fileType: .mp4) else { return false }
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: targetW,
            AVVideoHeightKey: targetH,
            AVVideoCompressionPropertiesKey: [
                AVVideoMaxKeyFrameIntervalKey: 1,
                AVVideoAllowFrameReorderingKey: false,
                AVVideoAverageBitRateKey: 5_500_000,
                AVVideoExpectedSourceFrameRateKey: Int(fps.rounded()),
            ],
        ]
        let writerInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        writerInput.expectsMediaDataInRealTime = false
        guard writer.canAdd(writerInput) else { return false }
        writer.add(writerInput)

        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: writerInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelBufferWidthKey as String: targetW,
                kCVPixelBufferHeightKey as String: targetH,
            ]
        )

        guard writer.startWriting() else { return false }
        writer.startSession(atSourceTime: .zero)

        let pool = adaptor.pixelBufferPool
        var cancelled = false
        var appended = 0

        for idx in 0..<totalFrames {
            if Task.isCancelled || InteractionGate.shared.isExportActive {
                cancelled = true
                break
            }
            while !writerInput.isReadyForMoreMediaData {
                if Task.isCancelled || InteractionGate.shared.isExportActive {
                    cancelled = true
                    break
                }
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
            if cancelled { break }

            var maybePB: CVPixelBuffer?
            if let pool {
                CVPixelBufferPoolCreatePixelBuffer(nil, pool, &maybePB)
            } else {
                CVPixelBufferCreate(nil, targetW, targetH, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &maybePB)
            }
            guard let pb = maybePB else { continue }

            let sec = Double(idx) / fps
            CVPixelBufferLockBaseAddress(pb, [])
            let ok: Bool
            if let yPtr = CVPixelBufferGetBaseAddressOfPlane(pb, 0),
               let uvPtr = CVPixelBufferGetBaseAddressOfPlane(pb, 1) {
                let yStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
                let uvStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
                ok = decoder.readNV12(
                    at: sec,
                    yPlane: yPtr,
                    yStride: yStride,
                    uvPlane: uvPtr,
                    uvStride: uvStride,
                    width: targetW,
                    height: targetH
                )
            } else {
                ok = false
            }
            CVPixelBufferUnlockBaseAddress(pb, [])

            if !ok { break }
            let pts = CMTime(seconds: sec, preferredTimescale: 600)
            if !adaptor.append(pb, withPresentationTime: pts) {
                cancelled = true
                break
            }
            appended += 1
        }

        if cancelled || appended == 0 {
            writer.cancelWriting()
            return false
        }

        writerInput.markAsFinished()
        await writer.finishWriting()
        return writer.status == .completed
    }

    /// 从真实视频音轨按时间轴精准分桶提取归一化波形振幅（支持磁盘缓存，4 kHz 单声道高速提取）
    nonisolated static func extractWaveform(
        for url: URL,
        duration: Double,
        bins: Int,
        decodedInfo: SCMediaInfo? = nil,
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

        // 快速路径：非原生格式直接调用 C 层 SCExtractWaveform（长视频 220 锚点稀疏寻址 + 无 swr_convert 重采样，10 分钟 4K 仅需 1~3 秒）
        if let decodedInfo {
            guard decodedInfo.hasAudio else {
                return Array(repeating: 0.3, count: safeBins)
            }
            if let fastWave = extractWaveformViaC(url: url, duration: safeDuration, bins: safeBins, cacheFile: cacheFile) {
                return fastWave
            }
            return Array(repeating: 0.3, count: safeBins)
        }

        // 原生格式长视频（> 60s）：4 路并发分段 AVAssetReader 提取，低电量模式下也保持秒级完成
        if safeDuration > 60.0 {
            if let parallelWave = await extractWaveformParallelNative(
                url: url,
                duration: safeDuration,
                bins: safeBins,
                slices: 4,
                cacheFile: cacheFile
            ) {
                return parallelWave
            }
        }

        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: false])
        guard let track = try? await asset.loadTracks(withMediaType: .audio).first else {
            // 若原生未能识别音轨，尝试 C 层兜底
            if let fallback = extractWaveformViaC(url: url, duration: safeDuration, bins: safeBins, cacheFile: cacheFile) {
                return fallback
            }
            return Array(repeating: 0.3, count: safeBins)
        }

        // 使用最通用的原生采样率/声道数 LinearPCM 设置，避免重采样或声道混音触发 NSInvalidArgumentException
        let outputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]

        guard let reader = try? AVAssetReader(asset: asset) else {
            return extractWaveformViaC(url: url, duration: safeDuration, bins: safeBins, cacheFile: cacheFile)
                ?? Array(repeating: 0.3, count: safeBins)
        }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: outputSettings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else {
            return Array(repeating: 0.3, count: safeBins)
        }
        reader.add(output)
        guard reader.startReading() else {
            return extractWaveformViaC(url: url, duration: safeDuration, bins: safeBins, cacheFile: cacheFile)
                ?? Array(repeating: 0.3, count: safeBins)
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
            if (bufferCounter & 255) == 0 && InteractionGate.shared.isUserInteracting {
                await InteractionGate.shared.waitIfUserInteracting()
            }
            guard let sampleBuffer = output.copyNextSampleBuffer() else { break }
            Self.accumulateAudioSampleBuffer(
                sampleBuffer,
                safeDuration: safeDuration,
                safeBins: safeBins,
                actualSampleRate: &actualSampleRate,
                channelCount: &channelCount,
                scratchBytes: &scratchBytes,
                sumAbs: &sumAbs,
                counts: &counts
            )
        }

        return Self.finalizeWaveform(sumAbs: sumAbs, counts: counts, safeBins: safeBins, cacheFile: cacheFile)
    }

    private final class WaveformCancelFlag: @unchecked Sendable {
        var isCancelled: Bool { Task.isCancelled }
    }

    private nonisolated static func extractWaveformViaC(
        url: URL,
        duration: Double,
        bins: Int,
        cacheFile: URL?
    ) -> [Float]? {
        guard url.isFileURL else { return nil }
        var out = Array(repeating: Float(0.3), count: bins)
        let ok = out.withUnsafeMutableBufferPointer { buf -> Bool in
            guard let base = buf.baseAddress else { return false }
            return SCExtractWaveform(url.path, duration, Int32(bins), base, nil, nil)
        }
        guard ok, !Task.isCancelled else { return nil }
        if let cacheFile, let encoded = try? JSONEncoder().encode(out) {
            try? FileManager.default.createDirectory(
                at: cacheFile.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try? encoded.write(to: cacheFile, options: [.atomic])
        }
        return out
    }

    private nonisolated static func extractWaveformParallelNative(
        url: URL,
        duration: Double,
        bins: Int,
        slices: Int,
        cacheFile: URL?
    ) async -> [Float]? {
        let probeAsset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: false])
        guard (try? await probeAsset.loadTracks(withMediaType: .audio).first) != nil else {
            return nil
        }

        let segDur = duration / Double(slices)
        let outputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]

        let partialResults = await withTaskGroup(of: ([Float], [Int])?.self) { group in
            for i in 0..<slices {
                let startSec = Double(i) * segDur
                let sliceDur = (i == slices - 1) ? max(0.05, duration - startSec) : segDur
                group.addTask {
                    let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: false])
                    guard let track = try? await asset.loadTracks(withMediaType: .audio).first,
                          let reader = try? AVAssetReader(asset: asset) else {
                        return nil
                    }
                    reader.timeRange = CMTimeRange(
                        start: CMTime(seconds: startSec, preferredTimescale: 600),
                        duration: CMTime(seconds: sliceDur, preferredTimescale: 600)
                    )
                    let output = AVAssetReaderTrackOutput(track: track, outputSettings: outputSettings)
                    output.alwaysCopiesSampleData = false
                    guard reader.canAdd(output) else { return nil }
                    reader.add(output)
                    guard reader.startReading() else { return nil }

                    var localSum = Array(repeating: Float(0), count: bins)
                    var localCounts = Array(repeating: Int(0), count: bins)
                    var scratchBytes = [UInt8]()
                    var sr = 44100.0
                    var ch = 1
                    var counter = 0

                    while reader.status == .reading {
                        if Task.isCancelled {
                            reader.cancelReading()
                            return nil
                        }
                        counter &+= 1
                        if (counter & 255) == 0 && InteractionGate.shared.isUserInteracting {
                            await InteractionGate.shared.waitIfUserInteracting()
                        }
                        guard let sb = output.copyNextSampleBuffer() else { break }
                        Self.accumulateAudioSampleBuffer(
                            sb,
                            safeDuration: duration,
                            safeBins: bins,
                            actualSampleRate: &sr,
                            channelCount: &ch,
                            scratchBytes: &scratchBytes,
                            sumAbs: &localSum,
                            counts: &localCounts
                        )
                    }
                    return (localSum, localCounts)
                }
            }

            var mergedSum = Array(repeating: Float(0), count: bins)
            var mergedCounts = Array(repeating: Int(0), count: bins)
            var succeeded = 0
            for await item in group {
                guard let (s, c) = item else { continue }
                succeeded += 1
                for b in 0..<bins {
                    mergedSum[b] += s[b]
                    mergedCounts[b] += c[b]
                }
            }
            return succeeded > 0 ? (mergedSum, mergedCounts) : nil
        }

        guard !Task.isCancelled, let (sumAbs, counts) = partialResults else { return nil }
        return Self.finalizeWaveform(sumAbs: sumAbs, counts: counts, safeBins: bins, cacheFile: cacheFile)
    }

    private nonisolated static func accumulateAudioSampleBuffer(
        _ sampleBuffer: CMSampleBuffer,
        safeDuration: Double,
        safeBins: Int,
        actualSampleRate: inout Double,
        channelCount: inout Int,
        scratchBytes: inout [UInt8],
        sumAbs: inout [Float],
        counts: inout [Int]
    ) {
        let ptsSeconds = CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds
        guard ptsSeconds.isFinite else { return }

        if let fmt = CMSampleBufferGetFormatDescription(sampleBuffer),
           let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fmt)?.pointee {
            if asbd.mSampleRate > 0 { actualSampleRate = asbd.mSampleRate }
            if asbd.mChannelsPerFrame > 0 { channelCount = Int(asbd.mChannelsPerFrame) }
        }

        guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
        let totalLength = CMBlockBufferGetDataLength(blockBuffer)
        let bytesPerFrame = MemoryLayout<Int16>.size * channelCount
        guard totalLength >= bytesPerFrame else { return }

        let frameCount = totalLength / bytesPerFrame
        let frameStride = max(1, Int(actualSampleRate / 120.0))
        let invDuration = 1.0 / safeDuration
        let invSampleRate = 1.0 / actualSampleRate
        let binsDouble = Double(safeBins)

        @inline(__always)
        func accumulate(rawBuf: UnsafeRawBufferPointer) {
            var frame = 0
            while frame < frameCount {
                let byteOffset = frame * bytesPerFrame
                let sample = rawBuf.loadUnaligned(fromByteOffset: byteOffset, as: Int16.self)
                let t = ptsSeconds + Double(frame) * invSampleRate
                let ratio = t * invDuration
                if ratio.isFinite {
                    let clampedRatio = min(0.9999, max(0.0, ratio))
                    let bin = min(safeBins - 1, max(0, Int(clampedRatio * binsDouble)))
                    sumAbs[bin] += abs(Float(sample)) / 32768.0
                    counts[bin] += 1
                }
                frame += frameStride
            }
        }

        var lengthAtOffset = 0
        var totalLenOut = 0
        var dataPointer: UnsafeMutablePointer<CChar>?
        let ptrStatus = CMBlockBufferGetDataPointer(
            blockBuffer,
            atOffset: 0,
            lengthAtOffsetOut: &lengthAtOffset,
            totalLengthOut: &totalLenOut,
            dataPointerOut: &dataPointer
        )
        if ptrStatus == kCMBlockBufferNoErr, let dataPointer, lengthAtOffset >= totalLength {
            accumulate(rawBuf: UnsafeRawBufferPointer(start: dataPointer, count: totalLength))
        } else {
            if scratchBytes.count < totalLength {
                scratchBytes = [UInt8](repeating: 0, count: totalLength)
            }
            let copyStatus = scratchBytes.withUnsafeMutableBytes { rawBuf -> OSStatus in
                guard let base = rawBuf.baseAddress else { return kCMBlockBufferBadPointerParameterErr }
                return CMBlockBufferCopyDataBytes(blockBuffer, atOffset: 0, dataLength: totalLength, destination: base)
            }
            guard copyStatus == kCMBlockBufferNoErr else { return }
            scratchBytes.withUnsafeBytes { accumulate(rawBuf: $0) }
        }
    }

    private nonisolated static func finalizeWaveform(
        sumAbs: [Float],
        counts: [Int],
        safeBins: Int,
        cacheFile: URL?
    ) -> [Float] {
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

        let asset = await AVURLAsset.editingAsset(for: sourceURL)
        if !(await asset.supportsEditing) {
            let output = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
            defer { try? FileManager.default.removeItem(at: output) }
            try await DecodedExport.write(source: sourceURL, clips: keptClips, output: output,
                                          session: ActiveExportSessionBox(), progress: progressHandler)
            return try await Self.deliverExportedFile(stitchedURL: output, baseFileName: baseFileName,
                                                       destination: destination, beforeWriteToFolder: beforeWriteToFolder)
        }
        // Composition tracks do not retain their source asset's resource loader.
        defer { withExtendedLifetime(asset) {} }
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

    /// 单次无损直出通道（AVAssetExportPresetPassthrough）：
    /// 优先输出 .mp4，若仅支持 .mov（如 iPhone 杜比视界/特殊音轨）则无损直出 .mov，避免回退到全量重编码。
    /// 返回写出的成品文件 URL（stitched.mp4 / stitched.mov），返回 `nil` 表示不支持直出或非取消错误，交由调用方回退至分片重编码。
    nonisolated static func exportDirectPassthrough(
        sourceURL: URL,
        keptClips: [ClipSegment],
        outputDir: URL,
        sessionBox: ActiveExportSessionBox,
        progressHandler: @escaping @Sendable (Double) -> Void
    ) async throws -> URL? {
        guard !keptClips.isEmpty else {
            throw MediaEngineError.noKeptClips
        }
        if sessionBox.isCancelled || Task.isCancelled {
            throw MediaEngineError.exportCancelled
        }

        let asset = await AVURLAsset.editingAsset(for: sourceURL)
        guard await asset.supportsEditing else { return nil }
        defer { withExtendedLifetime(asset) {} }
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

        var cursor = CMTime.zero
        for clip in keptClips {
            if sessionBox.isCancelled || Task.isCancelled {
                throw MediaEngineError.exportCancelled
            }
            let start = CMTime(seconds: max(0, clip.srcStart), preferredTimescale: 600)
            let dur = CMTime(seconds: max(0.05, clip.duration), preferredTimescale: 600)
            let range = CMTimeRange(start: start, duration: dur)

            if let srcVideoTrack, let compVideo {
                try? compVideo.insertTimeRange(range, of: srcVideoTrack, at: cursor)
            }
            if let srcAudioTrack, let compAudio {
                try? compAudio.insertTimeRange(range, of: srcAudioTrack, at: cursor)
            }
            cursor = cursor + dur
        }

        guard let session = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) else {
            return nil
        }

        let fileType: AVFileType
        let ext: String
        if session.supportedFileTypes.contains(.mp4) {
            fileType = .mp4
            ext = "mp4"
        } else if session.supportedFileTypes.contains(.mov) {
            fileType = .mov
            ext = "mov"
        } else {
            return nil
        }

        let fm = FileManager.default
        try? fm.createDirectory(at: outputDir, withIntermediateDirectories: true)
        let tmpURL = outputDir.appendingPathComponent("tmp_passthrough_\(UUID().uuidString).\(ext)")
        let finalURL = outputDir.appendingPathComponent("stitched.\(ext)")
        try? fm.removeItem(at: tmpURL)

        session.outputURL = tmpURL
        session.outputFileType = fileType
        // 关闭 moov 前置重排，避免写完后二次拷贝整部多 GB 视频
        session.shouldOptimizeForNetworkUse = false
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
            let fileSize = (try? fm.attributesOfItem(atPath: tmpURL.path)[.size] as? NSNumber)?.int64Value ?? 0
            guard fileSize > 0 else {
                try? fm.removeItem(at: tmpURL)
                return nil
            }
            try? fm.removeItem(at: finalURL)
            try fm.moveItem(at: tmpURL, to: finalURL)
            progressHandler(1.0)
            return finalURL
        case .cancelled:
            try? fm.removeItem(at: tmpURL)
            throw MediaEngineError.exportCancelled
        default:
            try? fm.removeItem(at: tmpURL)
            if sessionBox.isCancelled || Task.isCancelled {
                throw MediaEngineError.exportCancelled
            }
            return nil
        }
    }

    /// 将保留片段切分为不超过 `maxChunkDuration` 秒的检查点分片，支持随时暂停与断点续导
    nonisolated static func buildChunks(from keptClips: [ClipSegment], maxChunkDuration: Double = 15.0) -> [ExportChunk] {
        var chunks: [ExportChunk] = []
        var idx = 0
        for clip in keptClips {
            let start = max(0, clip.srcStart)
            let end = max(start + 0.05, clip.srcEnd)
            var cursor = start
            while cursor < end - 0.01 {
                let remaining = end - cursor
                let step = remaining <= maxChunkDuration + 8.0 ? remaining : maxChunkDuration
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
        needsDecoder: Bool? = nil,
        preloadedVideoTrack: AVAssetTrack? = nil,
        preloadedAudioTrack: AVAssetTrack? = nil,
        preferredTransform: CGAffineTransform? = nil,
        progressHandler: @escaping @Sendable (Double) -> Void
    ) async throws {
        if sessionBox.isCancelled || Task.isCancelled {
            throw MediaEngineError.exportCancelled
        }

        let decode: Bool
        if let needsDecoder {
            decode = needsDecoder
        } else {
            let asset = await AVURLAsset.editingAsset(for: sourceURL)
            decode = !(await asset.supportsEditing)
        }
        if decode {
            let clip = ClipSegment(id: ClipSegment.newID(), srcStart: chunk.srcStart, srcEnd: chunk.srcEnd,
                                   markedDelete: false, tag: "")
            try await DecodedExport.write(source: sourceURL, clips: [clip], output: outputURL,
                                          session: sessionBox, progress: progressHandler)
            return
        }

        let srcVideoTrack: AVAssetTrack?
        let srcAudioTrack: AVAssetTrack?
        let sourceAsset: AVURLAsset?
        if preloadedVideoTrack != nil || preloadedAudioTrack != nil {
            sourceAsset = nil
            srcVideoTrack = preloadedVideoTrack
            srcAudioTrack = preloadedAudioTrack
        } else {
            let asset = await AVURLAsset.editingAsset(for: sourceURL)
            sourceAsset = asset
            srcVideoTrack = try? await asset.loadTracks(withMediaType: .video).first
            srcAudioTrack = try? await asset.loadTracks(withMediaType: .audio).first
        }
        defer { withExtendedLifetime(sourceAsset) {} }

        let composition = AVMutableComposition()
        let compVideo = srcVideoTrack != nil
            ? composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
            : nil
        let compAudio = srcAudioTrack != nil
            ? composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
            : nil

        if let compVideo {
            if let preferredTransform {
                compVideo.preferredTransform = preferredTransform
            } else if let srcVideoTrack, let transform = try? await srcVideoTrack.load(.preferredTransform) {
                compVideo.preferredTransform = transform
            }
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

        // 优先无损直出分片（秒级落盘且保留断点检查点），不支持或失败时自动回退重编码
        let presets = [AVAssetExportPresetPassthrough, AVAssetExportPresetHighestQuality]
        var lastErrorMsg = L10n.t("error.unknown")

        for (presetIndex, preset) in presets.enumerated() {
            if sessionBox.isCancelled || Task.isCancelled {
                throw MediaEngineError.exportCancelled
            }
            guard let session = AVAssetExportSession(asset: composition, presetName: preset),
                  session.supportedFileTypes.contains(.mp4) else {
                continue
            }

            let tmpURL = outputURL.deletingLastPathComponent()
                .appendingPathComponent("tmp_chunk_\(chunk.index)_\(UUID().uuidString).mp4")
            try? fm.removeItem(at: tmpURL)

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
                let fileSize = (try? fm.attributesOfItem(atPath: tmpURL.path)[.size] as? NSNumber)?.int64Value ?? 0
                if fileSize > 0 {
                    try? fm.removeItem(at: outputURL)
                    try fm.moveItem(at: tmpURL, to: outputURL)
                    progressHandler(1.0)
                    return
                }
                try? fm.removeItem(at: tmpURL)
                if presetIndex == presets.count - 1 {
                    throw MediaEngineError.exportFailed(L10n.t("error.unknown"))
                }
            case .cancelled:
                try? fm.removeItem(at: tmpURL)
                throw MediaEngineError.exportCancelled
            default:
                try? fm.removeItem(at: tmpURL)
                if sessionBox.isCancelled || Task.isCancelled {
                    throw MediaEngineError.exportCancelled
                }
                lastErrorMsg = session.error?.localizedDescription ?? L10n.t("error.unknown")
                if presetIndex == presets.count - 1 {
                    throw MediaEngineError.exportFailed(lastErrorMsg)
                }
            }
        }
        throw MediaEngineError.exportFailed(lastErrorMsg)
    }

    /// Use AVFoundation edit lists to preserve AAC priming and video decode timestamps.
    nonisolated static func stitchChunks(
        chunkURLs: [URL],
        outputURL: URL,
        sessionBox: ActiveExportSessionBox,
        decodedSource: Bool = false,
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
            do {
                try fm.moveItem(at: chunkURLs[0], to: outputURL)
            } catch {
                try fm.copyItem(at: chunkURLs[0], to: outputURL)
            }
            progressHandler(1.0)
            return
        }

        // Limit the number of concurrently open native assets for large checkpoint jobs.
        let sequential = !decodedSource && chunkURLs.count > 32
        if sequential {
            do {
                try await stitchChunksSequentialRemux(
                    chunkURLs: chunkURLs, outputURL: outputURL,
                    sessionBox: sessionBox, progressHandler: progressHandler
                )
                return
            } catch {
                if sessionBox.isCancelled || Task.isCancelled { throw MediaEngineError.exportCancelled }
            }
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

        let tmpURL = outputURL.deletingLastPathComponent()
            .appendingPathComponent("tmp_stitch_\(UUID().uuidString).mp4")
        try? fm.removeItem(at: tmpURL)

        let preset = sequential ? AVAssetExportPresetHighestQuality : AVAssetExportPresetPassthrough
        guard let session = AVAssetExportSession(asset: composition, presetName: preset) else {
            throw MediaEngineError.exportSessionCreationFailed
        }
        session.outputURL = tmpURL
        session.outputFileType = .mp4
        // 严禁在多 GB 成品回退路径开启 moov 重排
        session.shouldOptimizeForNetworkUse = false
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

    private final class RemuxSession: @unchecked Sendable {
        let writer: AVAssetWriter
        let videoInput: AVAssetWriterInput?
        let audioInput: AVAssetWriterInput?
        var chunkBaseTime: CMTime = .zero
        var lastVideoDTS: CMTime = .invalid
        var lastAudioPTS: CMTime = .invalid

        init(writer: AVAssetWriter, videoInput: AVAssetWriterInput?, audioInput: AVAssetWriterInput?) {
            self.writer = writer
            self.videoInput = videoInput
            self.audioInput = audioInput
        }

        func cancel() {
            writer.cancelWriting()
        }

        func waitUntilReady(_ input: AVAssetWriterInput, sessionBox: ActiveExportSessionBox) -> Bool {
            let deadline = ContinuousClock.now.advanced(by: .seconds(10))
            while !input.isReadyForMoreMediaData && writer.status == .writing && !sessionBox.isCancelled {
                if ContinuousClock.now >= deadline { return false }
                Thread.sleep(forTimeInterval: 0.002)
            }
            return writer.status == .writing && !sessionBox.isCancelled
        }

        func appendChunk(
            asset: AVURLAsset,
            vTrack: AVAssetTrack?,
            aTrack: AVAssetTrack?,
            sessionBox: ActiveExportSessionBox
        ) -> Error? {
            autoreleasepool {
                guard let reader = try? AVAssetReader(asset: asset) else {
                    return MediaEngineError.exportFailed(L10n.t("error.unknown"))
                }

                var vOutput: AVAssetReaderTrackOutput?
                if videoInput != nil, let vTrack {
                    let out = AVAssetReaderTrackOutput(track: vTrack, outputSettings: nil)
                    out.alwaysCopiesSampleData = false
                    if reader.canAdd(out) {
                        reader.add(out)
                        vOutput = out
                    }
                }

                var aOutput: AVAssetReaderTrackOutput?
                if audioInput != nil, let aTrack {
                    let out = AVAssetReaderTrackOutput(track: aTrack, outputSettings: nil)
                    out.alwaysCopiesSampleData = false
                    if reader.canAdd(out) {
                        reader.add(out)
                        aOutput = out
                    }
                }

                guard vOutput != nil || aOutput != nil else {
                    return nil
                }
                guard reader.startReading() else {
                    return reader.error ?? MediaEngineError.exportFailed(L10n.t("error.unknown"))
                }
                defer {
                    reader.cancelReading()
                }

                var pendingVideo: CMSampleBuffer? = vOutput?.copyNextSampleBuffer()
                var pendingAudio: CMSampleBuffer? = aOutput?.copyNextSampleBuffer()

                var videoOffset = CMTime.zero
                if let firstV = pendingVideo {
                    let firstPTS = CMSampleBufferGetPresentationTimeStamp(firstV)
                    let firstDTS = CMSampleBufferGetDecodeTimeStamp(firstV)
                    let minStart = (firstDTS.isValid && firstDTS.isNumeric) ? firstDTS : firstPTS
                    let base = lastVideoDTS.isValid
                        ? CMTimeMaximum(chunkBaseTime, lastVideoDTS + CMTime(value: 1, timescale: 600))
                        : chunkBaseTime
                    videoOffset = base - minStart
                }

                var audioOffset = CMTime.zero
                if let firstA = pendingAudio {
                    let firstPTS = CMSampleBufferGetPresentationTimeStamp(firstA)
                    let base = lastAudioPTS.isValid
                        ? CMTimeMaximum(chunkBaseTime, lastAudioPTS + CMTime(value: 1, timescale: 48000))
                        : chunkBaseTime
                    audioOffset = base - firstPTS
                }

                var maxChunkEnd = chunkBaseTime

                while pendingVideo != nil || pendingAudio != nil {
                    if sessionBox.isCancelled || writer.status == .cancelled {
                        return MediaEngineError.exportCancelled
                    }
                    if writer.status == .failed {
                        return writer.error ?? MediaEngineError.exportFailed(L10n.t("error.unknown"))
                    }

                    let takeVideo: Bool
                    if let pv = pendingVideo, let pa = pendingAudio {
                        let vPTS = CMSampleBufferGetPresentationTimeStamp(pv) + videoOffset
                        let aPTS = CMSampleBufferGetPresentationTimeStamp(pa) + audioOffset
                        takeVideo = vPTS <= aPTS
                    } else {
                        takeVideo = (pendingVideo != nil)
                    }

                    if takeVideo, let sb = pendingVideo, let vIn = videoInput {
                        if let shifted = MediaEngine.shiftSampleTiming(sb, offset: videoOffset) {
                            let sPTS = CMSampleBufferGetPresentationTimeStamp(shifted)
                            let sDTS = CMSampleBufferGetDecodeTimeStamp(shifted)
                            let sDur = CMSampleBufferGetDuration(shifted)
                            let orderTime = (sDTS.isValid && sDTS.isNumeric) ? sDTS : sPTS

                            let isMonotonic = !lastVideoDTS.isValid || orderTime > lastVideoDTS
                            if isMonotonic && sPTS.isValid && sPTS.isNumeric {
                                guard waitUntilReady(vIn, sessionBox: sessionBox) else {
                                    return sessionBox.isCancelled ? MediaEngineError.exportCancelled : (writer.error ?? MediaEngineError.exportFailed(L10n.t("error.unknown")))
                                }
                                if vIn.append(shifted) {
                                    lastVideoDTS = orderTime
                                    let end = sPTS + ((sDur.isValid && sDur.isNumeric && sDur.seconds > 0) ? sDur : .zero)
                                    if end > maxChunkEnd { maxChunkEnd = end }
                                } else if writer.status == .failed {
                                    return writer.error ?? MediaEngineError.exportFailed(L10n.t("error.unknown"))
                                }
                            }
                        }
                        pendingVideo = vOutput?.copyNextSampleBuffer()
                    } else if let sb = pendingAudio, let aIn = audioInput {
                        if let shifted = MediaEngine.shiftSampleTiming(sb, offset: audioOffset) {
                            let sPTS = CMSampleBufferGetPresentationTimeStamp(shifted)
                            let sDur = CMSampleBufferGetDuration(shifted)

                            let isMonotonic = !lastAudioPTS.isValid || sPTS > lastAudioPTS
                            if isMonotonic && sPTS.isValid && sPTS.isNumeric {
                                guard waitUntilReady(aIn, sessionBox: sessionBox) else {
                                    return sessionBox.isCancelled ? MediaEngineError.exportCancelled : (writer.error ?? MediaEngineError.exportFailed(L10n.t("error.unknown")))
                                }
                                if aIn.append(shifted) {
                                    lastAudioPTS = sPTS
                                    let end = sPTS + ((sDur.isValid && sDur.isNumeric && sDur.seconds > 0) ? sDur : .zero)
                                    if end > maxChunkEnd { maxChunkEnd = end }
                                } else if writer.status == .failed {
                                    return writer.error ?? MediaEngineError.exportFailed(L10n.t("error.unknown"))
                                }
                            }
                        }
                        pendingAudio = aOutput?.copyNextSampleBuffer()
                    } else {
                        break
                    }
                }

                if reader.status == .failed {
                    return reader.error ?? MediaEngineError.exportFailed(L10n.t("error.unknown"))
                }

                if maxChunkEnd > chunkBaseTime {
                    chunkBaseTime = maxChunkEnd
                }
                return nil
            }
        }
    }

    private final class SendableBox<T>: @unchecked Sendable {
        let value: T
        init(_ value: T) { self.value = value }
    }

    /// 顺序无损封装分片：每次仅打开 1 个分片文件，音视频按 PTS 交错写入，杜绝多文件同时打开与二次编码
    nonisolated private static func stitchChunksSequentialRemux(
        chunkURLs: [URL],
        outputURL: URL,
        sessionBox: ActiveExportSessionBox,
        progressHandler: @escaping @Sendable (Double) -> Void
    ) async throws {
        var videoFormatHint: CMFormatDescription?
        var videoTransform: CGAffineTransform = .identity
        var audioFormatHint: CMFormatDescription?

        for url in chunkURLs {
            if sessionBox.isCancelled || Task.isCancelled {
                throw MediaEngineError.exportCancelled
            }
            let asset = AVURLAsset(url: url)
            if videoFormatHint == nil, let vTrack = try? await asset.loadTracks(withMediaType: .video).first {
                if let descs = try? await vTrack.load(.formatDescriptions), let first = descs.first {
                    videoFormatHint = first
                }
                if let t = try? await vTrack.load(.preferredTransform) {
                    videoTransform = t
                }
            }
            if audioFormatHint == nil, let aTrack = try? await asset.loadTracks(withMediaType: .audio).first {
                if let descs = try? await aTrack.load(.formatDescriptions), let first = descs.first {
                    audioFormatHint = first
                }
            }
            if videoFormatHint != nil && audioFormatHint != nil {
                break
            }
        }

        guard videoFormatHint != nil || audioFormatHint != nil else {
            throw MediaEngineError.exportFailed(L10n.t("error.unknown"))
        }

        let fm = FileManager.default
        let tmpURL = outputURL.deletingLastPathComponent()
            .appendingPathComponent("tmp_remux_\(UUID().uuidString).mp4")
        try? fm.removeItem(at: tmpURL)

        let writer = try AVAssetWriter(outputURL: tmpURL, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = false

        var videoInput: AVAssetWriterInput?
        if let vHint = videoFormatHint {
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: vHint)
            input.transform = videoTransform
            input.expectsMediaDataInRealTime = false
            if writer.canAdd(input) {
                writer.add(input)
                videoInput = input
            }
        }

        var audioInput: AVAssetWriterInput?
        if let aHint = audioFormatHint {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: aHint)
            input.expectsMediaDataInRealTime = false
            if writer.canAdd(input) {
                writer.add(input)
                audioInput = input
            }
        }

        guard videoInput != nil || audioInput != nil else {
            throw MediaEngineError.exportSessionCreationFailed
        }

        guard writer.startWriting() else {
            throw MediaEngineError.exportFailed(writer.error?.localizedDescription ?? L10n.t("error.unknown"))
        }
        writer.startSession(atSourceTime: .zero)

        let remux = RemuxSession(writer: writer, videoInput: videoInput, audioInput: audioInput)
        let queue = DispatchQueue(label: "com.speedcut.remux", qos: .userInitiated)
        let totalChunks = Double(max(1, chunkURLs.count))

        sessionBox.setCancelHandler {
            remux.cancel()
        }
        defer {
            sessionBox.setCancelHandler(nil)
        }

        for (i, url) in chunkURLs.enumerated() {
            if sessionBox.isCancelled || Task.isCancelled || remux.writer.status == .cancelled {
                remux.cancel()
                try? FileManager.default.removeItem(at: tmpURL)
                throw MediaEngineError.exportCancelled
            }

            let asset = AVURLAsset(url: url)
            let vTrack = remux.videoInput != nil ? (try? await asset.loadTracks(withMediaType: .video).first) : nil
            let aTrack = remux.audioInput != nil ? (try? await asset.loadTracks(withMediaType: .audio).first) : nil
            let assetBox = SendableBox(asset)
            let vTrackBox = SendableBox(vTrack)
            let aTrackBox = SendableBox(aTrack)

            let chunkError: Error? = await withCheckedContinuation { continuation in
                queue.async {
                    let err = remux.appendChunk(
                        asset: assetBox.value,
                        vTrack: vTrackBox.value,
                        aTrack: aTrackBox.value,
                        sessionBox: sessionBox
                    )
                    continuation.resume(returning: err)
                }
            }

            if let chunkError {
                remux.cancel()
                try? FileManager.default.removeItem(at: tmpURL)
                throw chunkError
            }

            progressHandler(Double(i + 1) / totalChunks)
        }

        if sessionBox.isCancelled || Task.isCancelled || remux.writer.status == .cancelled {
            remux.cancel()
            try? FileManager.default.removeItem(at: tmpURL)
            throw MediaEngineError.exportCancelled
        }

        remux.videoInput?.markAsFinished()
        remux.audioInput?.markAsFinished()

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            remux.writer.finishWriting {
                let localFM = FileManager.default
                if sessionBox.isCancelled || remux.writer.status == .cancelled {
                    try? localFM.removeItem(at: tmpURL)
                    continuation.resume(throwing: MediaEngineError.exportCancelled)
                    return
                }
                if remux.writer.status == .completed {
                    do {
                        try? localFM.removeItem(at: outputURL)
                        try localFM.moveItem(at: tmpURL, to: outputURL)
                        progressHandler(1.0)
                        continuation.resume(returning: ())
                    } catch {
                        try? localFM.removeItem(at: tmpURL)
                        continuation.resume(throwing: error)
                    }
                } else {
                    try? localFM.removeItem(at: tmpURL)
                    let msg = remux.writer.error?.localizedDescription ?? L10n.t("error.unknown")
                    continuation.resume(throwing: MediaEngineError.exportFailed(msg))
                }
            }
        }
    }

    nonisolated private static func shiftSampleTiming(_ sampleBuffer: CMSampleBuffer, offset: CMTime) -> CMSampleBuffer? {
        var count: CMItemCount = 0
        guard CMSampleBufferGetSampleTimingInfoArray(
            sampleBuffer,
            entryCount: 0,
            arrayToFill: nil,
            entriesNeededOut: &count
        ) == noErr, count > 0 else {
            return nil
        }

        var timingInfos = Array(repeating: CMSampleTimingInfo(), count: count)
        guard CMSampleBufferGetSampleTimingInfoArray(
            sampleBuffer,
            entryCount: count,
            arrayToFill: &timingInfos,
            entriesNeededOut: &count
        ) == noErr else {
            return nil
        }

        for i in 0..<timingInfos.count {
            if timingInfos[i].presentationTimeStamp.isValid && timingInfos[i].presentationTimeStamp.isNumeric {
                timingInfos[i].presentationTimeStamp = timingInfos[i].presentationTimeStamp + offset
            }
            if timingInfos[i].decodeTimeStamp.isValid && timingInfos[i].decodeTimeStamp.isNumeric {
                timingInfos[i].decodeTimeStamp = timingInfos[i].decodeTimeStamp + offset
            }
        }

        var shifted: CMSampleBuffer?
        guard CMSampleBufferCreateCopyWithNewTiming(
            allocator: kCFAllocatorDefault,
            sampleBuffer: sampleBuffer,
            sampleTimingEntryCount: timingInfos.count,
            sampleTimingArray: &timingInfos,
            sampleBufferOut: &shifted
        ) == noErr else {
            return nil
        }
        return shifted
    }

    /// 将拼接完成的成品文件写入最终目标（系统相册或原文件夹）
    /// 同卷优先使用 moveItem（APFS O(1) 瞬时完成），避免二次拷贝多 GB 成品文件
    nonisolated static func deliverExportedFile(
        stitchedURL: URL,
        baseFileName: String,
        destination: ExportDestination,
        beforeWriteToFolder: (@MainActor @Sendable () -> Void)? = nil
    ) async throws -> URL {
        let fm = FileManager.default
        let ext = stitchedURL.pathExtension.isEmpty ? "mp4" : stitchedURL.pathExtension.lowercased()
        switch destination {
        case .photos:
            let safeBase = sanitizeBaseFileName(baseFileName)
            let namedTempURL = fm.temporaryDirectory
                .appendingPathComponent("\(safeBase).\(ext)")
            try? fm.removeItem(at: namedTempURL)
            do {
                try fm.moveItem(at: stitchedURL, to: namedTempURL)
            } catch {
                try fm.copyItem(at: stitchedURL, to: namedTempURL)
            }
            defer { try? fm.removeItem(at: namedTempURL) }
            try await MediaEngine.shared.saveVideoToPhotos(url: namedTempURL)
            return namedTempURL

        case .originalFolder(let folderURL):
            await beforeWriteToFolder?()
            let destURL = nextVersionedURL(
                in: folderURL,
                baseFileName: baseFileName,
                ext: ext
            )
            do {
                try fm.moveItem(at: stitchedURL, to: destURL)
            } catch {
                try fm.copyItem(at: stitchedURL, to: destURL)
            }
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
