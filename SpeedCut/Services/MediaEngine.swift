import AVFoundation
import CoreImage
import Photos
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Local export artifacts are immutable after completion. Store subsecond timestamps
/// as numbers so they survive the job manifest's ISO 8601 date encoding.
struct ExportFileStamp: Codable, Equatable, Sendable {
    let name: String
    let size: Int
    let inode: UInt64
    let modified: Double

    init?(_ url: URL) {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let bytes = attrs[.size] as? NSNumber, bytes.intValue > 0,
              let file = attrs[.systemFileNumber] as? NSNumber,
              let date = attrs[.modificationDate] as? Date else { return nil }
        name = url.lastPathComponent
        size = bytes.intValue
        inode = file.uint64Value
        modified = date.timeIntervalSinceReferenceDate
    }
}

private struct StitchReceipt: Codable {
    let inputs: [ExportFileStamp]
    let output: ExportFileStamp
    let usedPassthrough: Bool
}

/// 交互优先门控：用户正在搓轨/缩放/播放时，后台缩略图硬解与长视频波形磁盘扫描自动让路，
/// 确保 100% VideoToolbox 解码器与闪存 I/O 带宽留给实时预览。
final class InteractionGate: @unchecked Sendable {
    static let shared = InteractionGate()

    private let lock = NSLock()
    private var activeUntil: CFAbsoluteTime = 0
    private var exportActive: Bool = false
    private var exportActivatedHandlers: [UUID: () -> Void] = [:]

    func addExportActivatedHandler(_ handler: @escaping () -> Void) -> UUID {
        let id = UUID()
        lock.lock()
        exportActivatedHandlers[id] = handler
        lock.unlock()
        return id
    }

    func removeExportActivatedHandler(_ id: UUID) {
        lock.lock()
        exportActivatedHandlers.removeValue(forKey: id)
        lock.unlock()
    }

    func markActive(duration: CFAbsoluteTime = 0.28) {
        let deadline = CFAbsoluteTimeGetCurrent() + duration
        lock.lock()
        if deadline > activeUntil {
            activeUntil = deadline
        }
        lock.unlock()
    }

    func setExportActive(_ active: Bool) {
        let handlers: [() -> Void]
        lock.lock()
        let becameActive = active && !exportActive
        exportActive = active
        handlers = becameActive ? Array(exportActivatedHandlers.values) : []
        lock.unlock()
        for handler in handlers {
            handler()
        }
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
    private var cancelledForBackground = false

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

    func cancel(forBackground: Bool = false) {
        lock.lock()
        cancelled = true
        if forBackground {
            cancelledForBackground = true
        }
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

    var wasCancelledForBackground: Bool {
        lock.lock()
        let v = cancelledForBackground
        lock.unlock()
        return v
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
    nonisolated static let proxyFileName = "proxy_720p_allintra.mp4"

    nonisolated static func sourceFingerprint(for url: URL) -> String {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        let mtime = Int64(((attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0).rounded())
        return "\(mtime)_\(size)"
    }

    nonisolated static func pcmURL(in cacheDir: URL, fingerprint: String) -> URL {
        cacheDir.appendingPathComponent("audio_\(fingerprint)_48k_f32.pcm")
    }

    nonisolated static func pcmReadyMarkerURL(in cacheDir: URL, fingerprint: String) -> URL {
        cacheDir.appendingPathComponent("audio_\(fingerprint)_48k_f32.pcm.ready")
    }

    nonisolated static func waveURL(in cacheDir: URL, fingerprint: String, bins: Int) -> URL {
        cacheDir.appendingPathComponent("wave_\(fingerprint)_\(max(1, bins)).json")
    }

    nonisolated static func proxyURL(in cacheDir: URL, fingerprint: String) -> URL {
        cacheDir.appendingPathComponent("proxy_\(fingerprint)_720p_allintra.mp4")
    }

    nonisolated static func loadCachedPCMAndWaveform(
        cacheDir: URL?,
        sourceURL: URL,
        bins: Int
    ) -> (pcmURL: URL, waveform: [Float])? {
        guard let cacheDir else { return nil }
        let fm = FileManager.default
        let fp = sourceFingerprint(for: sourceURL)
        let pcmFile = pcmURL(in: cacheDir, fingerprint: fp)
        let readyURL = pcmReadyMarkerURL(in: cacheDir, fingerprint: fp)
        let waveFile = waveURL(in: cacheDir, fingerprint: fp, bins: bins)
        guard fm.fileExists(atPath: readyURL.path),
              let marker = try? String(contentsOf: readyURL, encoding: .utf8),
              marker.trimmingCharacters(in: .whitespacesAndNewlines) == fp,
              let size = (try? fm.attributesOfItem(atPath: pcmFile.path)[.size] as? NSNumber)?.int64Value,
              size >= 16,
              let data = try? Data(contentsOf: waveFile),
              let wave = try? JSONDecoder().decode([Float].self, from: data),
              wave.count == max(1, bins) else {
            return nil
        }
        return (pcmFile, wave)
    }

    nonisolated static func loadCachedWaveform(cacheDir: URL?, sourceURL: URL, bins: Int) -> [Float]? {
        guard let cacheDir else { return nil }
        let safeBins = max(1, bins)
        let fp = sourceFingerprint(for: sourceURL)
        let waveFile = waveURL(in: cacheDir, fingerprint: fp, bins: safeBins)
        guard let data = try? Data(contentsOf: waveFile),
              let wave = try? JSONDecoder().decode([Float].self, from: data),
              wave.count == safeBins else {
            return nil
        }
        return wave
    }

    /// 清理同一项目缓存目录中不属于当前源文件指纹的旧 PCM / 波形 / 代理文件
    nonisolated static func pruneStaleProjectCache(in cacheDir: URL, keepFingerprint: String) {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: cacheDir, includingPropertiesForKeys: nil) else { return }
        for url in items {
            let name = url.lastPathComponent
            if name == PreExportCache.folderName { continue }
            if (name.hasPrefix("audio_") || name.hasPrefix("wave_") || name.hasPrefix("proxy_") || name.hasPrefix("tmp_"))
                && !name.contains("_\(keepFingerprint)_") {
                try? fm.removeItem(at: url)
            }
        }
    }

    private final class CancellableFlagBox: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        func cancel() { lock.lock(); cancelled = true; lock.unlock() }
        func isCancelled() -> Bool { lock.lock(); let v = cancelled; lock.unlock(); return v }
    }

    /// 非原生格式后台流式将 48kHz 单声道 Float32 PCM 写入 mmap 缓冲区（实时发布 validSamplesAtomic）
    /// 强持有 `context` 直到 C 写入线程彻底返回，杜绝 UAF。
    nonisolated static func streamDecodedPCM(
        url: URL,
        context: PCMStreamContext,
        readyMarkerURL: URL,
        fingerprint: String
    ) async -> Bool {
        guard url.isFileURL, let capacity = context.mapped.mutableSamples?.count else { return false }
        let cancelBox = CancellableFlagBox()

        return await withTaskCancellationHandler {
            // C 解码循环只能同步等待，把它放到独立的后台队列，避免占用预览任务的执行线程。
            let ok: Bool = await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    var written: Int64 = 0
                    let cb: @convention(c) (UnsafeMutableRawPointer?) -> Bool = { rawCtx in
                        guard let rawCtx else { return true }
                        let flag = Unmanaged<CancellableFlagBox>.fromOpaque(rawCtx).takeUnretainedValue()
                        while InteractionGate.shared.isActive && !flag.isCancelled() {
                            Thread.sleep(forTimeInterval: 0.025)
                        }
                        return flag.isCancelled()
                    }
                    let result = withExtendedLifetime((context, cancelBox)) {
                        SCExtractPCMIntoMappedBuffer(
                            url.path, context.mapped.mutableSamples?.baseAddress, Int64(capacity),
                            context.validSampleCountPtr, &written, cb, Unmanaged.passUnretained(cancelBox).toOpaque()
                        )
                    }
                    continuation.resume(returning: result && written >= 2)
                }
            }

            if ok && !Task.isCancelled {
                try? Data(fingerprint.utf8).write(to: readyMarkerURL, options: [.atomic])
                return true
            }
            return false
        } onCancel: {
            cancelBox.cancel()
        }
    }

    /// 原生格式单遍流式写入 mmap PCM 缓冲区 + 同步计算波形（支持 hev1 虚拟资产，首 50ms 即可出声）
    nonisolated static func streamNativePCMAndWaveform(
        for url: URL,
        duration: Double,
        bins: Int,
        context: PCMStreamContext,
        waveFile: URL?,
        readyMarkerURL: URL?,
        fingerprint: String
    ) async -> (completed: Bool, waveform: [Float]) {
        let safeBins = max(1, bins)
        let safeDuration = max(0.1, duration)
        guard let mutableBuf = context.mapped.mutableSamples, let basePtr = mutableBuf.baseAddress else {
            let fallback = await extractWaveform(for: url, duration: safeDuration, bins: safeBins, decodedInfo: nil, cacheFile: waveFile)
            return (false, fallback)
        }
        let maxSamples = mutableBuf.count
        let asset = await AVURLAsset.editingAsset(for: url)
        defer { withExtendedLifetime(asset) {} }
        guard let tracks = try? await asset.loadTracks(withMediaType: .audio), !tracks.isEmpty else {
            let ok = await streamDecodedPCM(
                url: url,
                context: context,
                readyMarkerURL: readyMarkerURL ?? context.mapped.fileURL.appendingPathExtension("ready"),
                fingerprint: fingerprint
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
                context: context,
                readyMarkerURL: readyMarkerURL ?? context.mapped.fileURL.appendingPathExtension("ready"),
                fingerprint: fingerprint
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
                context: context,
                readyMarkerURL: readyMarkerURL ?? context.mapped.fileURL.appendingPathExtension("ready"),
                fingerprint: fingerprint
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
            if InteractionGate.shared.isActive {
                await InteractionGate.shared.waitIfActive()
            }
            if Task.isCancelled {
                reader.cancelReading()
                return (false, Array(repeating: 0.3, count: safeBins))
            }
            guard let sb = output.copyNextSampleBuffer() else { break }
            let pts = CMSampleBufferGetPresentationTimeStamp(sb)
            guard pts.isNumeric, let block = CMSampleBufferGetDataBuffer(sb) else { continue }

            let totalBytes = CMBlockBufferGetDataLength(block)
            let incomingCount = totalBytes / MemoryLayout<Float>.size
            guard incomingCount > 0 else { continue }

            var srcByteOffset = 0
            var validIncoming = incomingCount
            let ptsSec = pts.seconds
            if ptsSec.isFinite && ptsSec < 0 {
                let startSample = Int((ptsSec * targetSR).rounded())
                let endSample = startSample + incomingCount
                if endSample <= 0 { continue }
                let skip = -startSample
                srcByteOffset = skip * MemoryLayout<Float>.size
                validIncoming = incomingCount - skip
            } else if ptsSec.isFinite && ptsSec > 0 {
                let startSample = Int((ptsSec * targetSR).rounded())
                if startSample > writtenSamples + 240 {
                    let gap = min(maxGapSamples, startSample - writtenSamples)
                    writtenSamples = min(maxSamples, writtenSamples + gap)
                }
            }
            if writtenSamples >= maxSamples { break }

            let sampleCount = min(validIncoming, maxSamples - writtenSamples)
            guard sampleCount > 0 else { break }
            let copyBytes = sampleCount * MemoryLayout<Float>.size

            var lengthAtOffset = 0
            var totalLenOut = 0
            var dataPtr: UnsafeMutablePointer<CChar>?
            let status = CMBlockBufferGetDataPointer(
                block,
                atOffset: srcByteOffset,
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
                    return CMBlockBufferCopyDataBytes(block, atOffset: srcByteOffset, dataLength: copyBytes, destination: base)
                }
                guard copyStatus == kCMBlockBufferNoErr else { continue }
                scratchBytes.withUnsafeBytes { rawBuf in
                    if let src = rawBuf.baseAddress {
                        memcpy(dstPtr, src, copyBytes)
                    }
                }
            }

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
                context.updateValidSampleCount(writtenSamples)
                lastPublished = writtenSamples
            }
        }

        if Task.isCancelled {
            return (false, Array(repeating: 0.3, count: safeBins))
        }

        if writtenSamples > lastPublished {
            context.updateValidSampleCount(writtenSamples)
        }

        guard reader.status == .completed, writtenSamples >= 2 else {
            let ok = await streamDecodedPCM(
                url: url,
                context: context,
                readyMarkerURL: readyMarkerURL ?? context.mapped.fileURL.appendingPathExtension("ready"),
                fingerprint: fingerprint
            )
            let wave = await extractWaveform(for: url, duration: safeDuration, bins: safeBins, decodedInfo: nil, cacheFile: waveFile)
            return (ok, wave)
        }

        let normalized = Self.finalizeWaveform(sumAbs: sumAbs, counts: counts, safeBins: safeBins, cacheFile: waveFile)
        if let readyMarkerURL {
            try? Data(fingerprint.utf8).write(to: readyMarkerURL, options: [.atomic])
        }
        return (true, normalized)
    }

    /// 后台生成 720p 全关键帧代理（H.264 All-Intra，遵守交互/低电量/发热三门控，按源文件指纹命名）。
    nonisolated static func generateAllIntraProxy(
        for url: URL,
        decodedInfo: SCMediaInfo?,
        cacheDir: URL
    ) async -> URL? {
        let fm = FileManager.default
        try? fm.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        let fp = sourceFingerprint(for: url)
        let proxyURL = proxyURL(in: cacheDir, fingerprint: fp)
        let existingSize = (try? fm.attributesOfItem(atPath: proxyURL.path)[.size] as? NSNumber)?.int64Value ?? 0
        if existingSize > 1024 {
            return proxyURL
        }

        if !canRunBackgroundMediaWork() {
            return nil
        }

        let tmpURL = cacheDir.appendingPathComponent("tmp_proxy_\(fp)_\(UUID().uuidString).mp4")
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

    nonisolated static func canRunBackgroundMediaWork() -> Bool {
        guard !Task.isCancelled else { return false }
        guard !InteractionGate.shared.isExportActive else { return false }
        guard !ProcessInfo.processInfo.isLowPowerModeEnabled else { return false }
        let thermal = ProcessInfo.processInfo.thermalState
        return thermal != .serious && thermal != .critical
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
            if !canRunBackgroundMediaWork() {
                cancelled = true
                break
            }
            if InteractionGate.shared.isUserInteracting {
                await InteractionGate.shared.waitIfUserInteracting()
                if !canRunBackgroundMediaWork() {
                    cancelled = true
                    break
                }
            }
            while !writerInput.isReadyForMoreMediaData {
                if !canRunBackgroundMediaWork() {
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
        switch info.rotation {
        case 90: writerInput.transform = CGAffineTransform(rotationAngle: .pi / 2)
        case 180: writerInput.transform = CGAffineTransform(rotationAngle: .pi)
        case 270: writerInput.transform = CGAffineTransform(rotationAngle: -.pi / 2)
        default: break
        }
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
            if !canRunBackgroundMediaWork() {
                cancelled = true
                break
            }
            if InteractionGate.shared.isUserInteracting {
                await InteractionGate.shared.waitIfUserInteracting()
                if !canRunBackgroundMediaWork() {
                    cancelled = true
                    break
                }
            }
            while !writerInput.isReadyForMoreMediaData {
                if !canRunBackgroundMediaWork() {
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


    nonisolated static func waveformPreview(for url: URL, duration: Double, bins: Int) -> [Float]? {
        guard duration > 60, bins > 0, !Task.isCancelled else { return nil }
        return extractWaveformViaC(url: url, duration: duration, bins: bins, cacheFile: nil)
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
            return SCExtractWaveform(url.path, duration, Int32(bins), base, { _ in Task.isCancelled }, nil)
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

    nonisolated static func isMediaInterruptionError(_ error: Error?) -> Bool {
        guard let error else { return false }
        let nsErr = error as NSError
        if nsErr.domain == AVFoundationErrorDomain,
           [-11847, -11819, -11818].contains(nsErr.code) {
            return true
        }
        if nsErr.domain == NSOSStatusErrorDomain,
           [-12903, -12909, -12910].contains(nsErr.code) {
            return true
        }
        if let underlying = nsErr.userInfo[NSUnderlyingErrorKey] as? Error {
            return isMediaInterruptionError(underlying)
        }
        return false
    }

    nonisolated static func validateExportedVideo(
        at url: URL,
        expectedDuration: Double,
        expectVideo: Bool,
        expectAudio: Bool
    ) async throws {
        let fm = FileManager.default
        let size = (try? fm.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
        guard size > 0 else {
            throw MediaEngineError.exportFailed(L10n.t("export.error.validation_failed"))
        }

        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let videoTracks = (try? await asset.loadTracks(withMediaType: .video)) ?? []
        let audioTracks = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
        if expectVideo && videoTracks.isEmpty {
            throw MediaEngineError.exportFailed(L10n.t("export.error.validation_failed"))
        }
        if expectAudio && audioTracks.isEmpty {
            throw MediaEngineError.exportFailed(L10n.t("export.error.validation_failed"))
        }

        let actualDuration = (try? await asset.load(.duration).seconds) ?? 0
        // Bound rounding / codec padding independently of movie length.
        let tolerance = min(0.15, expectedDuration * 0.1)
        guard expectedDuration.isFinite, expectedDuration > 0, actualDuration.isFinite,
              abs(actualDuration - expectedDuration) <= tolerance else {
            throw MediaEngineError.exportFailed(L10n.t("export.error.validation_failed"))
        }
        if expectVideo, let video = videoTracks.first {
            let range = try await video.load(.timeRange)
            guard range.duration.seconds.isFinite,
                  abs(range.duration.seconds - expectedDuration) <= tolerance else {
                throw MediaEngineError.exportFailed(L10n.t("export.error.validation_failed"))
            }
        }
    }

    /// 单次无损直出通道（AVAssetExportPresetPassthrough）：
    /// 优先输出 .mp4，若仅支持 .mov（如 iPhone 杜比视界/特殊音轨）则无损直出 .mov，避免回退到全量重编码。
    /// 返回写出的成品文件 URL（stitched.mp4 / stitched.mov），返回 `nil` 表示不支持直出或非取消错误，交由调用方回退至分片导出。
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
        guard srcVideoTrack != nil else { return nil }

        let compVideo = srcVideoTrack != nil
            ? composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
            : nil
        let compAudio = srcAudioTrack != nil
            ? composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
            : nil

        guard compVideo != nil, srcAudioTrack == nil || compAudio != nil else { return nil }
        let videoRange = srcVideoTrack != nil ? (try? await srcVideoTrack?.load(.timeRange)) : nil
        let audioRange = srcAudioTrack != nil ? (try? await srcAudioTrack?.load(.timeRange)) : nil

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
                let effectiveVideoRange = videoRange.map { CMTimeRangeGetIntersection(range, otherRange: $0) } ?? range
                guard effectiveVideoRange.duration.seconds > 0.01 else {
                    throw MediaEngineError.exportFailed(L10n.t("export.error.validation_failed"))
                }
                do {
                    let videoAt = cursor + CMTimeMaximum(.zero, effectiveVideoRange.start - start)
                    try compVideo.insertTimeRange(effectiveVideoRange, of: srcVideoTrack, at: videoAt)
                } catch {
                    return nil
                }
            }
            if let srcAudioTrack, let compAudio {
                let effectiveAudioRange = audioRange.map { CMTimeRangeGetIntersection(range, otherRange: $0) } ?? range
                if effectiveAudioRange.duration.seconds > 0.01 {
                    let audioOffset = CMTimeSubtract(effectiveAudioRange.start, start)
                    let audioAt = CMTimeAdd(cursor, CMTimeMaximum(.zero, audioOffset))
                    do {
                        try compAudio.insertTimeRange(effectiveAudioRange, of: srcAudioTrack, at: audioAt)
                    } catch {
                        return nil
                    }
                }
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
            if sessionBox.isCancelled || Task.isCancelled || Self.isMediaInterruptionError(session.error) {
                throw MediaEngineError.exportCancelled
            }
            return nil
        }
    }

    /// 将保留片段切分为不超过 `maxChunkDuration` 秒的检查点分片，支持随时暂停与断点续导
    nonisolated static func buildChunks(from keptClips: [ClipSegment], maxChunkDuration: Double = 90.0) -> [ExportChunk] {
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
    /// 优先无损直出 .mp4 / .mov，避免 iPhone .MOV/杜比视界因不支持 .mp4 Passthrough 而回退重编码。
    /// 返回 `(outputURL, usedPassthrough)`：`outputURL` 为实际落盘路径，`usedPassthrough` 表示是否走无损直出。
    @discardableResult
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
    ) async throws -> (outputURL: URL, usedPassthrough: Bool) {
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
            return (outputURL, false)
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

        guard let srcVideoTrack, let compVideo else {
            throw MediaEngineError.exportFailed(L10n.t("export.error.validation_failed"))
        }
        try compVideo.insertTimeRange(range, of: srcVideoTrack, at: .zero)
        if let srcAudioTrack {
            guard let compAudio else { throw MediaEngineError.exportSessionCreationFailed }
            let available = try await srcAudioTrack.load(.timeRange)
            let audioRange = CMTimeRangeGetIntersection(range, otherRange: available)
            if audioRange.duration.seconds > 0 {
                try compAudio.insertTimeRange(audioRange, of: srcAudioTrack, at: audioRange.start - start)
            }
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
            guard let session = AVAssetExportSession(asset: composition, presetName: preset) else {
                continue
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
                continue
            }

            let tmpURL = outputURL.deletingLastPathComponent()
                .appendingPathComponent("tmp_chunk_\(chunk.index)_\(UUID().uuidString).\(ext)")
            try? fm.removeItem(at: tmpURL)

            session.outputURL = tmpURL
            session.outputFileType = fileType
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
                    let finalURL = outputURL.deletingPathExtension().appendingPathExtension(ext)
                    let otherExt = (ext == "mp4") ? "mov" : "mp4"
                    let otherURL = outputURL.deletingPathExtension().appendingPathExtension(otherExt)
                    try? fm.removeItem(at: finalURL)
                    try? fm.removeItem(at: otherURL)
                    try fm.moveItem(at: tmpURL, to: finalURL)
                    progressHandler(1.0)
                    return (finalURL, preset == AVAssetExportPresetPassthrough)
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
                if sessionBox.isCancelled || Task.isCancelled || Self.isMediaInterruptionError(session.error) {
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

    nonisolated static let stitchBatchSize = 24

    /// 分层无损归并拼接（每批最多 24 个分片，全程保留 Edit List / AAC priming / 帧时间戳精度，支持 .mp4 / .mov 无损直出）
    /// 传入 `batchCachePrefix` 时持久化确定性中间批次，中断恢复后直接复用避免重复合并。
    /// 返回 `(outputURL, usedPassthrough)`。
    @discardableResult
    nonisolated static func stitchChunks(
        chunkURLs: [URL],
        outputURL: URL,
        sessionBox: ActiveExportSessionBox,
        decodedSource: Bool = false,
        batchCachePrefix: String? = nil,
        stageProgressHandler: (@Sendable (Int, Int, Double) -> Void)? = nil,
        progressHandler: @escaping @Sendable (Double) -> Void
    ) async throws -> (outputURL: URL, usedPassthrough: Bool) {
        _ = decodedSource
        guard !chunkURLs.isEmpty else {
            throw MediaEngineError.noKeptClips
        }
        if sessionBox.isCancelled || Task.isCancelled {
            throw MediaEngineError.exportCancelled
        }

        let fm = FileManager.default
        let inputs = try chunkURLs.map { url in
            guard let stamp = ExportFileStamp(url) else {
                throw MediaEngineError.exportFailed(L10n.t("export.error.missing_chunk"))
            }
            return stamp
        }

        let workDir = outputURL.deletingLastPathComponent()
        try? fm.createDirectory(at: workDir, withIntermediateDirectories: true)

        if chunkURLs.count == 1 {
            let ext = chunkURLs[0].pathExtension.isEmpty ? "mp4" : chunkURLs[0].pathExtension.lowercased()
            let finalURL = outputURL.deletingPathExtension().appendingPathExtension(ext)
            try? fm.removeItem(at: finalURL)
            do {
                try fm.linkItem(at: chunkURLs[0], to: finalURL)
            } catch {
                try fm.copyItem(at: chunkURLs[0], to: finalURL)
            }
            stageProgressHandler?(1, 1, 1.0)
            progressHandler(1.0)
            return (finalURL, true)
        }

        let maxBatchSize = stitchBatchSize
        if chunkURLs.count <= maxBatchSize {
            let res = try await stitchBatchWithComposition(
                chunkURLs: chunkURLs,
                outputURL: outputURL,
                sessionBox: sessionBox
            ) { p in
                stageProgressHandler?(1, 1, p)
                progressHandler(p)
            }
            return res
        }

        // 预先规划层级与每批叶子权重，按实际读写量分配进度
        var levelBytes = inputs.map(\.size)
        var totalBytes = 0
        var totalBatches = 0
        while levelBytes.count > maxBatchSize {
            var nextBytes: [Int] = []
            var start = 0
            while start < levelBytes.count {
                let end = min(levelBytes.count, start + maxBatchSize)
                let sliceWeight = levelBytes[start..<end].reduce(0, +)
                if end - start > 1 {
                    totalBytes += sliceWeight
                    totalBatches += 1
                }
                nextBytes.append(sliceWeight)
                start = end
            }
            levelBytes = nextBytes
        }
        totalBytes += levelBytes.reduce(0, +)
        totalBatches += 1
        let safeTotalWork = Double(max(1, totalBytes))
        let plannedTotalBatches = totalBatches

        var currentLevel = zip(chunkURLs, inputs).map { (url: $0, weight: $1.size, stamp: $1) }
        var tempBatches: [URL] = []
        defer {
            if batchCachePrefix == nil {
                for temp in tempBatches {
                    try? fm.removeItem(at: temp)
                }
            }
        }

        var completedBytes = 0.0
        var completedBatches = 0
        var levelIndex = 0
        var allPassthrough = true

        while currentLevel.count > maxBatchSize {
            var nextLevel: [(url: URL, weight: Int, stamp: ExportFileStamp)] = []
            var start = 0
            var batchIndex = 0
            while start < currentLevel.count {
                if sessionBox.isCancelled || Task.isCancelled {
                    throw MediaEngineError.exportCancelled
                }
                let end = min(currentLevel.count, start + maxBatchSize)
                let slice = Array(currentLevel[start..<end])
                let sliceWeight = slice.reduce(0) { $0 + $1.weight }
                if slice.count == 1 {
                    nextLevel.append(slice[0])
                    start = end
                    continue
                }

                let batchNumber = completedBatches + 1
                let baseProg = completedBytes / safeTotalWork
                let spanProg = Double(sliceWeight) / safeTotalWork

                let batchName = batchCachePrefix.map { "\($0)_L\(levelIndex)_B\(batchIndex)" }
                    ?? "tmp_stitch_batch_\(completedBatches)_\(UUID().uuidString)"
                let base = workDir.appendingPathComponent(batchName)
                let receiptURL = base.appendingPathExtension("json")
                let stamps = slice.map(\.stamp)
                let actualBatchOut: URL
                let outputStamp: ExportFileStamp
                if batchCachePrefix != nil, let data = try? Data(contentsOf: receiptURL),
                   let cached = try? JSONDecoder().decode(StitchReceipt.self, from: data),
                   cached.inputs == stamps,
                   let candidate = ["mp4", "mov"].map({ base.appendingPathExtension($0) })
                       .first(where: { $0.lastPathComponent == cached.output.name }),
                   ExportFileStamp(candidate) == cached.output {
                    actualBatchOut = candidate
                    outputStamp = cached.output
                    allPassthrough = allPassthrough && cached.usedPassthrough
                } else {
                    let batchOut = base.appendingPathExtension("mp4")
                    let batchResult = try await stitchBatchWithComposition(
                        chunkURLs: slice.map(\.url),
                        outputURL: batchOut,
                        sessionBox: sessionBox
                    ) { p in
                        let overall = min(0.99, baseProg + p * spanProg)
                        stageProgressHandler?(batchNumber, plannedTotalBatches, overall)
                        progressHandler(overall)
                    }
                    actualBatchOut = batchResult.outputURL
                    allPassthrough = allPassthrough && batchResult.usedPassthrough
                    guard let stamp = ExportFileStamp(actualBatchOut) else {
                        throw MediaEngineError.exportFailed(L10n.t("export.error.missing_chunk"))
                    }
                    outputStamp = stamp
                    if batchCachePrefix == nil {
                        tempBatches.append(actualBatchOut)
                    } else {
                        let receipt = StitchReceipt(inputs: stamps, output: stamp, usedPassthrough: batchResult.usedPassthrough)
                        try? JSONEncoder().encode(receipt).write(to: receiptURL, options: .atomic)
                    }
                }

                completedBytes += Double(sliceWeight)
                completedBatches += 1
                let doneProg = min(0.99, completedBytes / safeTotalWork)
                stageProgressHandler?(batchNumber, totalBatches, doneProg)
                progressHandler(doneProg)

                nextLevel.append((actualBatchOut, sliceWeight, outputStamp))
                batchIndex += 1
                start = end
            }
            currentLevel = nextLevel
            levelIndex += 1
        }

        let finalWeight = Double(currentLevel.reduce(0) { $0 + $1.weight })
        let baseProg = completedBytes / safeTotalWork
        let spanProg = finalWeight / safeTotalWork
        let finalBatchNumber = totalBatches
        let finalResult = try await stitchBatchWithComposition(
            chunkURLs: currentLevel.map(\.url),
            outputURL: outputURL,
            sessionBox: sessionBox
        ) { p in
            let overall = min(1.0, baseProg + p * spanProg)
            stageProgressHandler?(finalBatchNumber, plannedTotalBatches, overall)
            progressHandler(overall)
        }
        allPassthrough = allPassthrough && finalResult.usedPassthrough
        stageProgressHandler?(totalBatches, totalBatches, 1.0)
        progressHandler(1.0)
        return (finalResult.outputURL, allPassthrough)
    }

    @discardableResult
    nonisolated private static func stitchBatchWithComposition(
        chunkURLs: [URL],
        outputURL: URL,
        sessionBox: ActiveExportSessionBox,
        progressHandler: @escaping @Sendable (Double) -> Void
    ) async throws -> (outputURL: URL, usedPassthrough: Bool) {
        let fm = FileManager.default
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
            let vTrack = try await asset.loadTracks(withMediaType: .video).first
            let aTrack = try await asset.loadTracks(withMediaType: .audio).first
            guard vTrack != nil, compVideo != nil, aTrack == nil || compAudio != nil else {
                throw MediaEngineError.exportFailed(L10n.t("export.error.missing_chunk"))
            }

            let chunkDur: CMTime
            if let vTrack, let vRange = try? await vTrack.load(.timeRange), vRange.duration.seconds > 0.01 {
                chunkDur = vRange.duration
            } else {
                chunkDur = (try? await asset.load(.duration)) ?? .zero
            }
            guard chunkDur.seconds > 0.01 else {
                throw MediaEngineError.exportFailed(L10n.t("export.error.missing_chunk"))
            }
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
                let aRange = CMTimeRangeGetIntersection(range, otherRange: try await aTrack.load(.timeRange))
                if aRange.duration.seconds > 0 {
                    try compAudio.insertTimeRange(aRange, of: aTrack, at: cursor + aRange.start)
                    hasAudio = true
                }
            }
            cursor = cursor + chunkDur
        }

        if !hasVideo, let compVideo { composition.removeTrack(compVideo) }
        if !hasAudio, let compAudio { composition.removeTrack(compAudio) }

        let presets = [AVAssetExportPresetPassthrough, AVAssetExportPresetHighestQuality]
        var lastErrorMsg = L10n.t("error.unknown")

        let preferMOV = chunkURLs.contains { $0.pathExtension.lowercased() == "mov" }
        for (idx, preset) in presets.enumerated() {
            if sessionBox.isCancelled || Task.isCancelled {
                throw MediaEngineError.exportCancelled
            }
            guard let session = AVAssetExportSession(asset: composition, presetName: preset) else {
                continue
            }

            let fileType: AVFileType
            let ext: String
            if preferMOV, session.supportedFileTypes.contains(.mov) {
                fileType = .mov
                ext = "mov"
            } else if session.supportedFileTypes.contains(.mp4) {
                fileType = .mp4
                ext = "mp4"
            } else if session.supportedFileTypes.contains(.mov) {
                fileType = .mov
                ext = "mov"
            } else {
                continue
            }

            let tmpURL = outputURL.deletingLastPathComponent()
                .appendingPathComponent("tmp_stitch_\(UUID().uuidString).\(ext)")
            try? fm.removeItem(at: tmpURL)

            session.outputURL = tmpURL
            session.outputFileType = fileType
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
                let finalURL = outputURL.deletingPathExtension().appendingPathExtension(ext)
                try? fm.removeItem(at: finalURL)
                try fm.moveItem(at: tmpURL, to: finalURL)
                progressHandler(1.0)
                return (finalURL, preset == AVAssetExportPresetPassthrough)
            case .cancelled:
                try? fm.removeItem(at: tmpURL)
                throw MediaEngineError.exportCancelled
            default:
                try? fm.removeItem(at: tmpURL)
                if sessionBox.isCancelled || Task.isCancelled || Self.isMediaInterruptionError(session.error) {
                    throw MediaEngineError.exportCancelled
                }
                lastErrorMsg = session.error?.localizedDescription ?? L10n.t("error.unknown")
                if idx == presets.count - 1 {
                    throw MediaEngineError.exportFailed(lastErrorMsg)
                }
            }
        }
        throw MediaEngineError.exportFailed(lastErrorMsg)
    }

    /// 将拼接完成的成品文件写入最终目标（系统相册或原文件夹）
    /// 同目录同扩展名替换原文件时，先备份原文件再通过 `replaceItemAt` 原子替换；不同扩展名或不删原文件时先完整落盘可见目标文件，绝不在成品可见前移走原文件。
    nonisolated static func deliverExportedFile(
        stitchedURL: URL,
        baseFileName: String,
        destination: ExportDestination,
        beforeWriteToFolder: (@MainActor @Sendable () -> Void)? = nil,
        replacingOriginalURL: URL? = nil,
        backupOriginal: (@MainActor @Sendable () -> URL?)? = nil,
        commitOriginalBackup: (@MainActor @Sendable () -> Void)? = nil,
        abortOriginalBackup: (@MainActor @Sendable (URL) -> Void)? = nil,
        expectedOriginal: ExportSourceIdentity? = nil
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
                try fm.linkItem(at: stitchedURL, to: namedTempURL)
            } catch {
                try fm.copyItem(at: stitchedURL, to: namedTempURL)
            }
            defer { try? fm.removeItem(at: namedTempURL) }
            try await MediaEngine.shared.saveVideoToPhotos(url: namedTempURL)
            return namedTempURL

        case .originalFolder(let folderURL):
            let stagedURL = folderURL.appendingPathComponent(".speedcut_export_\(UUID().uuidString).\(ext)")
            try? fm.removeItem(at: stagedURL)
            do {
                do {
                    try fm.linkItem(at: stitchedURL, to: stagedURL)
                } catch {
                    try fm.copyItem(at: stitchedURL, to: stagedURL)
                }
                let size = (try? fm.attributesOfItem(atPath: stagedURL.path)[.size] as? NSNumber)?.int64Value ?? 0
                guard size > 0 else {
                    try? fm.removeItem(at: stagedURL)
                    throw MediaEngineError.exportFailed(L10n.t("error.unknown"))
                }
            } catch {
                try? fm.removeItem(at: stagedURL)
                throw error
            }

            // 同目录同扩展名替换原文件：先备份到回收站，再内核级原子替换（备份失败立即中止，绝不静默删原片）
            if let originalURL = replacingOriginalURL,
               originalURL.deletingLastPathComponent().standardizedFileURL == folderURL.standardizedFileURL,
               originalURL.pathExtension.lowercased() == ext,
               originalURL.isFileURL {
                guard fm.fileExists(atPath: originalURL.path),
                      let backupURL = await backupOriginal?() else {
                    try? fm.removeItem(at: stagedURL)
                    throw MediaEngineError.exportFailed(L10n.t("export.error.backup_failed"))
                }
                do {
                    if let expectedOriginal, !expectedOriginal.matches(url: originalURL) {
                        throw MediaEngineError.exportFailed(L10n.t("export.error.source_identity_mismatch"))
                    }
                    let replaced = try fm.replaceItemAt(originalURL, withItemAt: stagedURL) ?? originalURL
                    await commitOriginalBackup?()
                    return replaced
                } catch {
                    await abortOriginalBackup?(backupURL)
                    try? fm.removeItem(at: stagedURL)
                    throw error
                }
            }

            // 不同扩展名或不删原文件：先将成品落盘至可见目标路径并校验，绝不提前移走原文件
            let destURL = nextVersionedURL(
                in: folderURL,
                baseFileName: baseFileName,
                ext: ext
            )
            do {
                try fm.moveItem(at: stagedURL, to: destURL)
                let finalSize = (try? fm.attributesOfItem(atPath: destURL.path)[.size] as? NSNumber)?.int64Value ?? 0
                guard finalSize > 0 else {
                    try? fm.removeItem(at: destURL)
                    throw MediaEngineError.exportFailed(L10n.t("error.unknown"))
                }
                await beforeWriteToFolder?()
                return destURL
            } catch {
                try? fm.removeItem(at: stagedURL)
                throw error
            }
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
