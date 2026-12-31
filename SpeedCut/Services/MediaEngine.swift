import AVFoundation
import Accelerate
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

struct ExportCheckpoint: Codable, Equatable, Sendable {
    let chunk: ExportChunk
    let file: ExportFileStamp

    init?(_ chunk: ExportChunk, at url: URL) {
        guard let stamp = ExportFileStamp(url) else { return nil }
        self.chunk = chunk
        self.file = stamp
    }

    func verifiedURL(for planned: ExportChunk, in directory: URL) -> URL? {
        guard chunk == planned, ["chunk_\(chunk.index).mp4", "chunk_\(chunk.index).mov"].contains(file.name) else { return nil }
        let url = directory.appendingPathComponent(file.name)
        return ExportFileStamp(url) == file ? url : nil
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

    #if DEBUG || SPEEDCUT_REVIEW
    func resetInteractionForTesting() {
        lock.withLock { activeUntil = 0 }
    }
    #endif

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
    let relativeStart: Double?
    let relativeEnd: Double?
    let tag: String?

    init(
        index: Int,
        start: Double,
        end: Double,
        duration: Double,
        sourceStart: Double,
        sourceEnd: Double,
        relativeStart: Double? = nil,
        relativeEnd: Double? = nil,
        tag: String?
    ) {
        self.index = index
        self.start = start
        self.end = end
        self.duration = duration
        self.sourceStart = sourceStart
        self.sourceEnd = sourceEnd
        self.relativeStart = relativeStart
        self.relativeEnd = relativeEnd
        self.tag = tag
    }
}

struct ExportSplitPointsDocument: Codable, Equatable, Sendable {
    let version: Int
    let videoFileName: String
    let sourceFileName: String
    let originalSourceFileName: String?
    let originalDuration: Double?
    let sourceDuration: Double?
    let timeReference: String?
    let title: String
    let exportedAt: Date
    let totalDuration: Double
    let segmentCount: Int
    let splitPoints: [Double]
    let segments: [ExportSplitPointsSegment]

    init(
        version: Int,
        videoFileName: String,
        sourceFileName: String,
        originalSourceFileName: String? = nil,
        originalDuration: Double? = nil,
        sourceDuration: Double? = nil,
        timeReference: String? = nil,
        title: String,
        exportedAt: Date,
        totalDuration: Double,
        segmentCount: Int,
        splitPoints: [Double],
        segments: [ExportSplitPointsSegment]
    ) {
        self.version = version
        self.videoFileName = videoFileName
        self.sourceFileName = sourceFileName
        self.originalSourceFileName = originalSourceFileName
        self.originalDuration = originalDuration
        self.sourceDuration = sourceDuration
        self.timeReference = timeReference
        self.title = title
        self.exportedAt = exportedAt
        self.totalDuration = totalDuration
        self.segmentCount = segmentCount
        self.splitPoints = splitPoints
        self.segments = segments
    }
}

final class ActiveExportSessionBox: @unchecked Sendable {
    private let lock = NSLock()
    private weak var session: AVAssetExportSession?
    private var cancelHandler: (() -> Void)?
    private var cancelled = false
    private var cancelledForBackground = false

    #if DEBUG || SPEEDCUT_REVIEW
    private var decodedWrites = 0
    var decodedWriteCount: Int { lock.withLock { decodedWrites } }

    func recordDecodedWrite() {
        lock.withLock { decodedWrites += 1 }
    }
    #endif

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

enum MediaDiskSpace {
    // Some file providers don't report capacity. Keep their normal write/error path.
    static func permits(_ bytes: Int64, in folder: URL) -> Bool {
        guard bytes >= 0 else { return false }
        guard let available = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity else { return true }
        return Int64(available) - 64 * 1024 * 1024 >= bytes
    }

    static func permitsProxy(seconds: Double, in folder: URL) -> Bool {
        guard let bytes = Int64(exactly: ceil(seconds * 5_500_000 / 8 * 1.1)) else { return false }
        return permits(bytes, in: folder)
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
    func writeCover(for url: URL, duration: Double, to destination: URL) async -> Bool {
        guard let cover = await generateCover(for: url, duration: duration),
              let jpeg = cover.jpegData(compressionQuality: 0.78), !Task.isCancelled else { return false }
        do {
            try jpeg.write(to: destination, options: .atomic)
            await ProjectCoverCache.shared.invalidate(destination)
            return true
        } catch {
            return false
        }
    }

    private func generateCover(for url: URL, duration: Double) async -> PlatformImage? {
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

    nonisolated static func sourceFingerprint(for url: URL) -> String {
        PreExportCache.sourceStamp(for: url)
    }

    nonisolated static func pcmURL(in cacheDir: URL, fingerprint: String) -> URL {
        cacheDir.appendingPathComponent("audio_\(fingerprint)_pts2_48k_f32.pcm")
    }

    nonisolated static func pcmReadyMarkerURL(in cacheDir: URL, fingerprint: String) -> URL {
        cacheDir.appendingPathComponent("audio_\(fingerprint)_pts2_48k_f32.pcm.ready")
    }

    nonisolated static func waveURL(in cacheDir: URL, fingerprint: String, bins: Int) -> URL {
        cacheDir.appendingPathComponent("wave_\(fingerprint)_peaks4_\(max(1, bins)).json")
    }

    nonisolated static func proxyURL(in cacheDir: URL, fingerprint: String) -> URL {
        cacheDir.appendingPathComponent("proxy_\(fingerprint)_720p_allintra_v2.mp4")
    }

    nonisolated static func loadCachedPCMAndWaveform(
        cacheDir: URL?,
        sourceURL: URL,
        bins: Int, duration: Double? = nil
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
              size >= 16 else { return nil }
        if let duration, size < Int64(ceil(duration * 48_000)) * 4 { return nil }
        if let wave = loadCachedWaveform(cacheDir: cacheDir, sourceURL: sourceURL, bins: bins) {
            return (pcmFile, wave)
        }
        // An older editor may already have decoded the whole soundtrack.
        guard let duration, let mapped = MappedPCMFile(url: pcmFile),
              let context = PCMStreamContext(mapped: mapped, initialValidSamples: mapped.samples.count),
              let wave = fullWaveform(context: context, duration: duration, bins: bins,
                                      cacheFile: waveFile) else { return nil }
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
                && (!name.contains("_\(keepFingerprint)_") ||
                    (name.hasPrefix("audio_") && !name.contains("_pts2_")) ||
                    (name.hasPrefix("wave_") && !name.contains("_peaks4_"))) {
                try? fm.removeItem(at: url)
            }
        }
    }

    private final class CancellableFlagBox: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        let context: PCMStreamContext
        init(_ context: PCMStreamContext) { self.context = context }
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
        let cancelBox = CancellableFlagBox(context)

        return await withTaskCancellationHandler {
            // C 解码循环只能同步等待，把它放到独立的后台队列，避免占用预览任务的执行线程。
            let ok: Bool = await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    var written: Int64 = 0
                    let cb: @convention(c) (UnsafeMutableRawPointer?) -> Bool = { rawCtx in
                        guard let rawCtx else { return true }
                        let flag = Unmanaged<CancellableFlagBox>.fromOpaque(rawCtx).takeUnretainedValue()
                        while MediaEngine.shouldYieldAudio(after: flag.context.validSampleCount) && !flag.isCancelled() {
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
                context.mapped.publishReady(at: readyMarkerURL, fingerprint: fingerprint)
                return true
            }
            return false
        } onCancel: {
            cancelBox.cancel()
        }
    }

    // Decode the initial viewport even while dragging, then yield to scrubbing.
    private nonisolated static func shouldYieldAudio(after samples: Int) -> Bool {
        let gate = InteractionGate.shared
        return samples >= 12 * 48_000 && gate.isActive
    }

    // Subdivide each original silence-detection window into display bins, up
    // to 192 per second at 160 pt/s, with a bounded footprint on long takes.
    nonisolated static func waveformBins(duration: Double) -> Int {
        let windows = min(120_000, max(240, Int(duration * 6)))
        let subdivisions = max(1, min(32, Int(duration * 192) / windows, 2_000_000 / windows))
        return windows * subdivisions
    }

    nonisolated static func silencePeaks(_ waveform: [Float], duration: Double) -> [Float] {
        let windows = min(120_000, max(240, Int(duration * 6)))
        let step = max(1, waveform.count / windows)
        guard step > 1 else { return waveform }
        return stride(from: 0, to: waveform.count, by: step).map {
            waveform[$0..<min(waveform.count, $0 + step)].max() ?? 0
        }
    }

    // Use absolute bin boundaries for both random-access previews and the
    // final scan. Rounding each segment independently would shift the joins.
    nonisolated static func waveformPeaks(samples: UnsafeBufferPointer<Float>, firstSample: Int,
                                          totalSamples: Int, bins: Int, range: Range<Int>) -> [Float]? {
        guard let base = samples.baseAddress, bins > 0, totalSamples > 0,
              range.lowerBound >= 0, range.upperBound <= bins,
              firstSample <= range.lowerBound * totalSamples / bins else { return nil }
        var peaks = [Float]()
        peaks.reserveCapacity(range.count)
        for bin in range {
            if Task.isCancelled { return nil }
            let start = bin * totalSamples / bins - firstSample
            let end = min(samples.count, (bin + 1) * totalSamples / bins - firstSample)
            var peak: Float = 0
            if end > start {
                vDSP_maxmgv(base.advanced(by: start), 1, &peak, vDSP_Length(end - start))
            }
            peaks.append(peak.isFinite ? peak : 0)
        }
        return peaks
    }

    nonisolated static func fullWaveform(context: PCMStreamContext, duration: Double,
                                         bins: Int, cacheFile: URL?) -> [Float]? {
        let valid = min(context.validSampleCount, context.mapped.samples.count)
        guard duration.isFinite, duration > 0, valid > 1, bins > 0 else { return nil }
        let samples = UnsafeBufferPointer(rebasing: context.mapped.samples.prefix(valid))
        guard let peaks = withExtendedLifetime(context, {
            waveformPeaks(samples: samples, firstSample: 0, totalSamples: Int(ceil(duration * 48_000)),
                          bins: bins, range: 0..<bins)
        }), !Task.isCancelled else { return nil }
        let normalized = normalizedPeaks(peaks)
        if let cacheFile, let encoded = try? JSONEncoder().encode(normalized), !Task.isCancelled {
            try? encoded.write(to: cacheFile, options: [.atomic])
        }
        return normalized
    }

    nonisolated static func normalizedPeaks(_ peaks: [Float]) -> [Float] {
        let scale: Float = 0.95 / max(0.001, peaks.max() ?? 0)
        return peaks.map { $0 * scale }
    }

    nonisolated static func streamNativePCMAndWaveform(
        for url: URL, duration: Double, bins: Int, context: PCMStreamContext,
        waveFile: URL?, readyMarkerURL: URL?, fingerprint: String
    ) async -> (completed: Bool, waveform: [Float]) {
        let safeBins = max(1, bins)
        func decodedFallback() async -> (Bool, [Float]) {
            let ok = await streamDecodedPCM(url: url, context: context,
                readyMarkerURL: readyMarkerURL ?? context.mapped.fileURL.appendingPathExtension("ready"),
                fingerprint: fingerprint)
            guard ok, let wave = fullWaveform(context: context, duration: duration, bins: safeBins,
                                               cacheFile: waveFile) else { return (false, []) }
            return (true, wave)
        }
        guard let mutableBuf = context.mapped.mutableSamples, let basePtr = mutableBuf.baseAddress else {
            return (false, [])
        }
        let maxSamples = mutableBuf.count
        let asset = await AVURLAsset.editingAsset(for: url)
        defer { withExtendedLifetime(asset) {} }
        guard let tracks = try? await asset.loadTracks(withMediaType: .audio), !tracks.isEmpty else {
            return await decodedFallback()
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

        guard let reader = try? AVAssetReader(asset: asset) else { return await decodedFallback() }
        let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: outputSettings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return await decodedFallback() }
        reader.add(output)
        guard reader.startReading() else { return await decodedFallback() }

        let targetSR = 48_000.0
        let publishStep = 24_000 // ~0.5s
        var writtenSamples = 0
        var lastPublished = 0
        defer { if reader.status == .reading { reader.cancelReading() } }
        var scratchBytes = [UInt8]()

        while reader.status == .reading {
            if shouldYieldAudio(after: writtenSamples) {
                await InteractionGate.shared.waitIfActive()
            }
            if Task.isCancelled {
                reader.cancelReading()
                return (false, [])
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
            guard let startSample = Int(exactly: (ptsSec * targetSR).rounded()) else { return (false, []) }
            if ptsSec < 0 {
                let endSample = startSample + incomingCount
                if endSample <= 0 { continue }
                let skip = -startSample
                srcByteOffset = skip * MemoryLayout<Float>.size
                validIncoming = incomingCount - skip
            } else if ptsSec.isFinite && ptsSec > 0 {
                if startSample > writtenSamples + 240 {
                    writtenSamples = min(maxSamples, startSample)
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
                guard copyStatus == kCMBlockBufferNoErr else { reader.cancelReading(); return (false, []) }
                scratchBytes.withUnsafeBytes { rawBuf in
                    if let src = rawBuf.baseAddress {
                        memcpy(dstPtr, src, copyBytes)
                    }
                }
            }

            writtenSamples += sampleCount
            if writtenSamples == maxSamples { break }
            if (writtenSamples - lastPublished) >= publishStep {
                context.updateValidSampleCount(writtenSamples)
                lastPublished = writtenSamples
            }
        }

        if Task.isCancelled {
            return (false, [])
        }

        if writtenSamples > lastPublished {
            context.updateValidSampleCount(writtenSamples)
        }

        guard reader.status == .completed || writtenSamples == maxSamples, writtenSamples >= 2 else {
            // Never rewrite a buffer already published to the playback thread.
            return writtenSamples == 0 ? await decodedFallback() : (false, [])
        }
        guard let normalized = fullWaveform(context: context, duration: duration,
                                            bins: safeBins, cacheFile: waveFile) else { return (false, []) }
        if let readyMarkerURL {
            context.mapped.publishReady(at: readyMarkerURL, fingerprint: fingerprint)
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

        let duration: Double
        if let decodedInfo { duration = decodedInfo.duration }
        else if let time = try? await AVURLAsset(url: url).load(.duration) { duration = time.seconds }
        else { return nil }
        guard MediaDiskSpace.permitsProxy(seconds: duration, in: cacheDir) else { return nil }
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

    nonisolated static func waitForProxyRecovery() async -> Bool {
        guard !Task.isCancelled, !canRunBackgroundMediaWork() else { return false }
        repeat {
            do { try await Task.sleep(for: .seconds(2)) } catch { return false }
        } while !canRunBackgroundMediaWork() && !Task.isCancelled
        return !Task.isCancelled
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

    // 先完成播放头附近的一分钟。短代理只用于拖动，不替换播放器的音视频源。
    nonisolated static func scrubWindow(for url: URL, cacheDir: URL, duration: Double,
                                       playhead: Double) async -> (url: URL, start: Double)? {
        let fp = sourceFingerprint(for: url)
        guard duration > 60, canRunBackgroundMediaWork(), MediaDiskSpace.permitsProxy(seconds: 60, in: cacheDir),
              !FileManager.default.fileExists(atPath: proxyURL(in: cacheDir, fingerprint: fp).path) else { return nil }
        let start = floor(max(0, min(duration - 60, playhead - 30)))
        let file = cacheDir.appendingPathComponent("tmp_window_\(fp)_\(UUID().uuidString).mp4")
        let range = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600),
                                duration: CMTime(seconds: 60, preferredTimescale: 600))
        guard await generateProxyNative(url: url, outputURL: file, range: range), !Task.isCancelled else {
            try? FileManager.default.removeItem(at: file)
            return nil
        }
        return (file, start)
    }

    private nonisolated static func generateProxyNative(url: URL, outputURL: URL, range: CMTimeRange? = nil) async -> Bool {
        let asset = await AVURLAsset.editingAsset(for: url)
        guard let vTrack = try? await asset.loadTracks(withMediaType: .video).first,
              let natural = try? await vTrack.load(.naturalSize) else {
            return false
        }
        let transform = (try? await vTrack.load(.preferredTransform)) ?? .identity
        let (targetW, targetH) = evenSize(width: abs(natural.width), height: abs(natural.height), maxEdge: 720)

        guard let reader = try? AVAssetReader(asset: asset) else { return false }
        if let range { reader.timeRange = range }
        let hdr = (try? await vTrack.load(.mediaCharacteristics))?.contains(.containsHDRVideo) == true
        let readSettings: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: hdr ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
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
                kCVPixelBufferPixelFormatTypeKey as String: hdr ? kCVPixelFormatType_32BGRA : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelBufferWidthKey as String: targetW,
                kCVPixelBufferHeightKey as String: targetH,
            ]
        )

        guard reader.startReading(), writer.startWriting() else {
            reader.cancelReading()
            return false
        }
        writer.startSession(atSourceTime: range?.start ?? .zero)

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
            guard pts.isNumeric, let pb = CMSampleBufferGetImageBuffer(sb) else { cancelled = true; break }
            var output = pb
            if hdr {
                var mapped: CVPixelBuffer?
                guard let pool = adaptor.pixelBufferPool,
                      CVPixelBufferPoolCreatePixelBuffer(nil, pool, &mapped) == kCVReturnSuccess,
                      let mapped else { cancelled = true; break }
                let image = CIImage(cvPixelBuffer: pb, options: [.toneMapHDRtoSDR: true])
                VideoDecoder.previewContext.render(image, to: mapped, bounds: image.extent, colorSpace: VideoDecoder.sRGB)
                output = mapped
            }
            if !adaptor.append(output, withPresentationTime: pts) {
                cancelled = true
                break
            }
            frameCount += 1
        }

        if cancelled || reader.status != .completed || frameCount == 0 {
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
            guard let pb = maybePB else { cancelled = true; break }

            let sec = Double(idx) / fps
            CVPixelBufferLockBaseAddress(pb, [])
            let ok: Bool
            if let yPtr = CVPixelBufferGetBaseAddressOfPlane(pb, 0),
               let uvPtr = CVPixelBufferGetBaseAddressOfPlane(pb, 1) {
                let yStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
                let uvStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
                ok = decoder.readBiPlanar(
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

            if !ok { cancelled = true; break }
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

    // Without a writable PCM cache, reduce decoded samples directly into
    // bins. A missing audio track has no waveform.
    nonisolated static func uncachedWaveform(for url: URL, duration: Double, bins: Int) -> [Float] {
        guard url.isFileURL, bins > 0, !Task.isCancelled else { return [] }
        var peaks = [Float](repeating: 0, count: bins)
        let ok = SCExtractWaveform(url.path, duration, Int32(bins), &peaks, { _ in Task.isCancelled }, nil)
        guard ok, !Task.isCancelled else { return [] }
        // A corrupt packet has unknown content. Treat it as speech, never silence.
        let maximum = peaks.lazy.filter { $0.isFinite }.max() ?? 0
        let gain: Float = 0.95 / max(0.001, maximum)
        return peaks.map { $0.isFinite ? $0 * gain : 1 }
    }

    /// 自动识别静音低能量区间（返回原片起止时间数组）
    static func detectSilentRanges(waveform: [Float], duration: Double, threshold: Float = 0.14, minDuration: Double = 1.2) -> [(Double, Double)] {
        guard !waveform.isEmpty, duration > 1 else { return [] }
        // Ignore isolated transients without raising the existing threshold in noisy clips.
        let sorted = waveform.filter { $0.isFinite && $0 < 1 }.sorted()
        guard !sorted.isEmpty else { return [] }
        let reference = sorted[Int(Double(sorted.count - 1) * 0.95)]
        let threshold = min(threshold, max(0.005, reference * threshold / 0.95))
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

        let useOriginalTime = UserDefaults.standard.bool(forKey: PreferenceKey.jsonTimeBasedOnOriginal.rawValue)
        let parentSplitDoc = useOriginalTime ? Self.splitDocument(for: sourceURL) : nil
        let srcDuration = useOriginalTime ? await self.duration(for: sourceURL) : nil

        let asset = await AVURLAsset.editingAsset(for: sourceURL)
        if !(await asset.supportsEditing) {
            let output = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
            defer { try? FileManager.default.removeItem(at: output) }
            try await DecodedExport.write(source: sourceURL, clips: keptClips, output: output,
                                          session: ActiveExportSessionBox(), progress: progressHandler)
            let delivered = try await Self.deliverExportedFile(stitchedURL: output, baseFileName: baseFileName,
                                                               destination: destination, beforeWriteToFolder: beforeWriteToFolder)
            if case .originalFolder = destination {
                Self.writeSplitPointsJSON(forExportedVideoURL: delivered, sourceFileName: sourceURL.lastPathComponent,
                                          title: baseFileName, keptClips: keptClips,
                                          timing: await ExportSplitTiming.read(delivered),
                                          sourceDuration: srcDuration,
                                          parentDocument: parentSplitDoc,
                                          useOriginalTime: useOriginalTime)
            }
            return delivered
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
            let range = ExportTimeline.range(start: clip.srcStart, duration: clip.duration)

            if let srcVideoTrack, let compVideo {
                try compVideo.insertTimeRange(range, of: srcVideoTrack, at: cursor)
            }
            if let srcAudioTrack, let compAudio {
                try? compAudio.insertTimeRange(range, of: srcAudioTrack, at: cursor)
            }
            cursor = cursor + range.duration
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
                        keptClips: keptClips,
                        timing: await ExportSplitTiming.read(destURL),
                        sourceDuration: srcDuration,
                        parentDocument: parentSplitDoc,
                        useOriginalTime: useOriginalTime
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
        if !fm.fileExists(atPath: directCandidate.path), !fm.fileExists(atPath: splitPointsURL(for: directCandidate).path) {
            return directCandidate
        }
        let stem = stripVersionSuffix(safeBase)
        var version = 1
        while true {
            let candidate = folderURL.appendingPathComponent("\(stem)_v\(version).\(ext)")
            if !fm.fileExists(atPath: candidate.path), !fm.fileExists(atPath: splitPointsURL(for: candidate).path) {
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
        // Import already removed the extension. Dates and dotted titles are part of the stem.
        let candidate = raw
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
        try await ExportTimeline.full(duration: expectedDuration, video: expectVideo, audio: expectAudio).validate(url)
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
        guard let picture = srcVideoTrack, await ExportTimeline.canCopyVideo(
            source: sourceURL, track: picture, ranges: keptClips.map { ExportTimeline.range(start: $0.srcStart, duration: $0.duration) }
        ) else { return nil }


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
            let range = ExportTimeline.range(start: clip.srcStart, duration: clip.duration)
            let start = range.start
            let dur = range.duration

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

        return try await writeComposition(composition, outputDir: outputDir, sessionBox: sessionBox,
                                          preferMovie: false, progressHandler: progressHandler)
    }

    enum MixedFailure: String, Error { case plan, formats, edge }

    /// Only render the partial GOPs. Keep the original audio continuous across internal joins.
    nonisolated static func exportMixed(sourceURL: URL, asset: AVURLAsset, clips: [ClipSegment],
                                        outputDir: URL, sessionBox: ActiveExportSessionBox,
                                        resumeSource: ExportSourceIdentity? = nil,
                                        progressHandler: @escaping @Sendable (Double) -> Void) async throws -> URL? {
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw MixedFailure.plan }
        let composition = AVMutableComposition()
        guard let video = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { return nil }
        video.preferredTransform = try await track.load(.preferredTransform)
        let size = try await track.load(.naturalSize)
        let formats = try await track.load(.formatDescriptions)
        let codec = formats.first?.mediaSubType
        let edits = try await track.load(.segments)
        let multiEdit = edits.count > 1
        let trimmed = edits.first.map { $0.timeMapping.source.start > .zero } ?? false
        let parts = multiEdit ? nil : await ExportTimeline.smartParts(source: sourceURL, track: track, clips: clips)
        let work = outputDir.appendingPathComponent("edges-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        if codec == .h264, multiEdit || trimmed || formats.count > 1 || clips.reduce(0.0, { $0 + $1.duration }) > 90 {
            do {
                // Each old edit has its own hidden pre-roll. Never copy a GOP
                // across a discontinuity or ask the passthrough muxer to hide it.
                let packetParts: [ExportTimeline.RenderPart]
                if multiEdit {
                    guard let split = await ExportTimeline.smartParts(source: sourceURL, track: track,
                        clips: clips, splitEdits: true) else { throw PacketMovie.Failure.unsupported }
                    packetParts = split
                } else {
                    guard let parts else { throw MixedFailure.plan }
                    packetParts = parts
                }
                return try await PacketMovie.write(source: sourceURL, asset: asset, video: track, parts: packetParts,
                                                   clips: clips, work: work, resumeSource: resumeSource,
                                                   session: sessionBox, progress: progressHandler)
            } catch {
                if sessionBox.isCancelled || Task.isCancelled || isMediaInterruptionError(error) {
                    throw MediaEngineError.exportCancelled
                }
                // Re-edited movies switch sample descriptions at the old cut points.
                // AVComposition retains those descriptions and the audio edit list.
                // Permit switches only within the same SDR H.264 picture geometry.
                guard let first = formats.first else { throw MixedFailure.formats }
                let dimensions = CMVideoFormatDescriptionGetDimensions(first)
                guard formats.allSatisfy({ entry in
                    let current = CMVideoFormatDescriptionGetDimensions(entry)
                    return entry.mediaSubType == .h264 && current.width == dimensions.width &&
                        current.height == dimensions.height &&
                        CMVideoFormatDescriptionGetPresentationDimensions(entry, usePixelAspectRatio: true,
                            useCleanAperture: true) == CMVideoFormatDescriptionGetPresentationDimensions(first,
                            usePixelAspectRatio: true, useCleanAperture: true)
                }) else { throw MixedFailure.formats }
            }
        }
        let fallback = multiEdit ? await ExportTimeline.smartParts(source: sourceURL, track: track, clips: clips) : parts
        guard let parts = fallback else { throw MixedFailure.plan }
        var edgeCount = parts.filter { !$0.copy }.count
        var copied = false
        var completed = 0
        var cursor = CMTime.zero
        for (index, part) in parts.enumerated() {
            guard !sessionBox.isCancelled, !Task.isCancelled else { throw MediaEngineError.exportCancelled }
            cursor = part.targetStart
            let range = part.range
            if part.copy {
                do {
                    try video.insertTimeRange(range, of: track, at: cursor)
                    copied = true
                    continue
                } catch {
                    if sessionBox.isCancelled || Task.isCancelled || isMediaInterruptionError(error) {
                        throw MediaEngineError.exportCancelled
                    }
                    // A verified sync point doesn't guarantee that AVFoundation
                    // accepts this sample description. Encode just this span.
                    edgeCount += 1
                }
            }
            let count = edgeCount
            let base = completed
            let edge = try await exportSingleChunk(sourceURL: sourceURL,
                chunk: ExportChunk(index: index, srcStart: range.start.seconds, srcEnd: range.end.seconds),
                outputURL: work.appendingPathComponent("edge_\(index).mp4"), sessionBox: sessionBox,
                needsDecoder: false, forceReencode: true, exactRange: range, preloadedVideoTrack: track,
                preferredTransform: .identity,
                progressHandler: { progressHandler(0.5 * (Double(base) + $0) / Double(count)) })
            let piece = AVURLAsset(url: edge.outputURL)
            guard let encoded = try await piece.loadTracks(withMediaType: .video).first,
                  try await encoded.load(.naturalSize) == size,
                  try await encoded.load(.formatDescriptions).first?.mediaSubType == codec,
                  let available = ExportTimeline.encodedEdgeRange(try await encoded.load(.timeRange),
                                                                 requested: range.duration) else { throw MixedFailure.edge }
            try video.insertTimeRange(available, of: encoded, at: cursor)
            if available.duration < range.duration {
                // Restore only the rounding loss. Keep the next cut and audio on the original clock.
                video.scaleTimeRange(CMTimeRange(start: cursor, duration: available.duration),
                                     toDuration: range.duration)
            }
            completed += 1
        }
        guard copied else { return nil }
        if let sound = try await asset.loadTracks(withMediaType: .audio).first {
            guard let audio = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
            else { return nil }
            let bounds = try await sound.load(.timeRange)
            cursor = .zero
            for clip in clips {
                let range = ExportTimeline.range(start: clip.srcStart, duration: clip.duration)
                let overlap = CMTimeRangeGetIntersection(range, otherRange: bounds)
                if overlap.duration.seconds > 0 {
                    try audio.insertTimeRange(overlap, of: sound, at: cursor + (overlap.start - range.start))
                }
                cursor = cursor + range.duration
            }
        }
        if multiEdit, codec == .h264 {
            do {
                // Insert the entire mixed timeline once, so AVFoundation can
                // retain old edits while copying the interior video samples.
                let duration = try await composition.load(.duration)
                return try await copyEditedMovie(composition, sources: [composition], durations: [duration],
                    outputURL: outputDir.appendingPathComponent("stitched.mov"), session: sessionBox,
                    progress: { progressHandler(0.5 + 0.5 * $0) })
            } catch {
                if sessionBox.isCancelled || Task.isCancelled || isMediaInterruptionError(error) {
                    throw MediaEngineError.exportCancelled
                }
            }
        }
        return try await writeComposition(composition, outputDir: outputDir, sessionBox: sessionBox,
                                          preferMovie: true, progressHandler: { progressHandler(0.5 + $0 * 0.5) })
    }

    private nonisolated static func writeComposition(_ composition: AVMutableComposition, outputDir: URL,
        sessionBox: ActiveExportSessionBox, preferMovie: Bool,
        progressHandler: @escaping @Sendable (Double) -> Void) async throws -> URL? {
        guard let session = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) else {
            return nil
        }

        let fileType: AVFileType
        let ext: String
        if !preferMovie && session.supportedFileTypes.contains(.mp4) {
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
        forceReencode: Bool = false,
        exactRange: CMTimeRange? = nil,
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

        let range = exactRange ?? ExportTimeline.range(start: chunk.srcStart, duration: chunk.duration)
        let start = range.start

        guard let srcVideoTrack, let compVideo else {
            throw MediaEngineError.exportFailed(L10n.t("export.error.validation_failed"))
        }
        let frames = CMTimeRangeGetIntersection(range, otherRange: try await srcVideoTrack.load(.timeRange))
        guard frames.duration.seconds > 0 else {
            throw MediaEngineError.exportFailed(L10n.t("export.error.validation_failed"))
        }
        try compVideo.insertTimeRange(frames, of: srcVideoTrack, at: frames.start - start)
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
        let safeCut = forceReencode ? false : await ExportTimeline.canCopyVideo(source: sourceURL, track: srcVideoTrack, ranges: [range])
        let hdr = try await srcVideoTrack.load(.mediaCharacteristics).contains(.containsHDRVideo)
        let hevcEdge = exactRange != nil ? try await srcVideoTrack.load(.formatDescriptions).first?.mediaSubType == .hevc : false
        let encodingPreset = hdr || hevcEdge ? AVAssetExportPresetHEVCHighestQuality : AVAssetExportPresetHighestQuality
        let presets = !safeCut ? [encodingPreset] : [AVAssetExportPresetPassthrough, encodingPreset]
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
        plannedDurations: [CMTime]? = nil,
        stageProgressHandler: (@Sendable (Int, Int, Double) -> Void)? = nil,
        progressHandler: @escaping @Sendable (Double) -> Void
    ) async throws -> (outputURL: URL, usedPassthrough: Bool) {
        _ = decodedSource
        guard !chunkURLs.isEmpty, plannedDurations == nil || plannedDurations?.count == chunkURLs.count else {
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
                chunkURLs: chunkURLs, durations: plannedDurations,
                singleBatch: true, outputURL: outputURL,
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

        var currentLevel = inputs.enumerated().map { index, stamp in
            (url: chunkURLs[index], weight: stamp.size, stamp: stamp, duration: plannedDurations?[index] ?? CMTime.zero)
        }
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
            var nextLevel: [(url: URL, weight: Int, stamp: ExportFileStamp, duration: CMTime)] = []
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
                        chunkURLs: slice.map(\.url), durations: plannedDurations == nil ? nil : slice.map(\.duration),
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

                nextLevel.append((actualBatchOut, sliceWeight, outputStamp, slice.reduce(CMTime.zero) { $0 + $1.duration }))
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
            chunkURLs: currentLevel.map(\.url), durations: plannedDurations == nil ? nil : currentLevel.map(\.duration),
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

    // Repeated partial inserts from a composition can also insert its preceding
    // edits. Copy each file from zero, using the composition only as a reference.
    private nonisolated static func copyEditedMovie(_ composition: AVMutableComposition, sources: [AVAsset], durations: [CMTime],
        outputURL: URL, session: ActiveExportSessionBox, progress: @Sendable (Double) -> Void) async throws -> URL {
        let fm = FileManager.default
        let temp = outputURL.deletingLastPathComponent().appendingPathComponent("tmp_stitch_\(UUID()).mov")
        defer { try? fm.removeItem(at: temp) }
        let movie = try AVMutableMovie(settingsFrom: nil, options: nil)
        movie.timescale = 720_000
        try movie.writeHeader(to: temp, fileType: .mov, options: .truncateDestinationToMovieHeaderOnly)
        movie.defaultMediaDataStorage = AVMediaDataStorage(url: temp, options: nil)
        let end = try await composition.load(.duration)
        var cursor = CMTime.zero
        for (index, duration) in durations.enumerated() {
            guard !session.isCancelled, !Task.isCancelled else { throw MediaEngineError.exportCancelled }
            let next = index == durations.count - 1 ? end : cursor + duration
            guard next > cursor, next <= end else { throw MixedFailure.edge }
            let source = sources[index]
            let tracks = try await source.load(.tracks)
            guard tracks.allSatisfy({ $0.mediaType == .video || $0.mediaType == .audio }),
                  tracks.filter({ $0.mediaType == .video }).count == 1,
                  tracks.filter({ $0.mediaType == .audio }).count <= 1 else { throw MixedFailure.formats }
            try movie.insertTimeRange(CMTimeRange(start: .zero, duration: next - cursor), of: source,
                                      at: cursor, copySampleData: true)
            cursor = next
            progress(0.99 * cursor.seconds / end.seconds)
        }
        try movie.writeHeader(to: temp, fileType: .mov, options: [])
        let asset = AVURLAsset(url: temp)
        for type in [AVMediaType.video, .audio] {
            let expected = try await composition.loadTracks(withMediaType: type)
            let actual = try await asset.loadTracks(withMediaType: type)
            guard expected.count == actual.count else { throw MixedFailure.formats }
            if let input = expected.first, let result = actual.first {
                let range = try await input.load(.timeRange)
                let copied = try await result.load(.timeRange)
                guard abs((copied.start - range.start).seconds) < 0.001,
                      abs((copied.end - range.end).seconds) < 0.001,
                      try await input.load(.preferredTransform) == result.load(.preferredTransform)
                else { throw MixedFailure.formats }
            }
        }
        guard !session.isCancelled, !Task.isCancelled else { throw MediaEngineError.exportCancelled }
        let final = outputURL.deletingPathExtension().appendingPathExtension("mov")
        if fm.fileExists(atPath: final.path) { _ = try fm.replaceItemAt(final, withItemAt: temp) }
        else { try fm.moveItem(at: temp, to: final) }
        progress(1)
        return final
    }

    @discardableResult
    nonisolated private static func stitchBatchWithComposition(
        chunkURLs: [URL], durations: [CMTime]?,
        singleBatch: Bool = false, outputURL: URL,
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

        for (index, url) in chunkURLs.enumerated() {
            if sessionBox.isCancelled || Task.isCancelled {
                throw MediaEngineError.exportCancelled
            }
            let asset = AVURLAsset(url: url)
            let vTrack = try await asset.loadTracks(withMediaType: .video).first
            let aTrack = try await asset.loadTracks(withMediaType: .audio).first
            guard vTrack != nil, compVideo != nil, aTrack == nil || compAudio != nil else {
                throw MediaEngineError.exportFailed(L10n.t("export.error.missing_chunk"))
            }

            // Advance on the edit clock, not AAC padding. Preserve real audio tails in the plan.
            let chunkDur: CMTime
            if let durations { chunkDur = durations[index] }
            else if index + 1 < chunkURLs.count, let vTrack { chunkDur = try await vTrack.load(.timeRange).end }
            else { chunkDur = try await asset.load(.duration) }
            guard chunkDur.seconds > 0.01 else {
                throw MediaEngineError.exportFailed(L10n.t("export.error.missing_chunk"))
            }
            let range = CMTimeRange(start: .zero, duration: chunkDur)

            if let vTrack, let compVideo {
                if !didSetTransform, let transform = try? await vTrack.load(.preferredTransform) {
                    compVideo.preferredTransform = transform
                    didSetTransform = true
                }
                let frames = CMTimeRangeGetIntersection(range, otherRange: try await vTrack.load(.timeRange))
                guard frames.duration.seconds > 0 else {
                    throw MediaEngineError.exportFailed(L10n.t("export.error.missing_chunk"))
                }
                try compVideo.insertTimeRange(frames, of: vTrack, at: cursor + frames.start)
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

        let hdr = try await compVideo?.load(.mediaCharacteristics).contains(.containsHDRVideo) == true
        if singleBatch, let durations, cursor.seconds > 90, !hdr,
           let formats = try await compVideo?.load(.formatDescriptions), !formats.isEmpty,
           formats.allSatisfy({ $0.mediaSubType == .h264 }) {
            do {
                let movie = try await copyEditedMovie(composition, sources: chunkURLs.map { AVURLAsset(url: $0) },
                                                      durations: durations, outputURL: outputURL,
                                                      session: sessionBox, progress: progressHandler)
                return (movie, true)
            } catch {
                if sessionBox.isCancelled || Task.isCancelled || isMediaInterruptionError(error) {
                    throw MediaEngineError.exportCancelled
                }
                // Some assets cannot supply sample references. Use the normal session below.
            }
        }
        let presets = [AVAssetExportPresetPassthrough, hdr ? AVAssetExportPresetHEVCHighestQuality : AVAssetExportPresetHighestQuality]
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
        backupOriginal: (@MainActor @Sendable () async -> URL?)? = nil,
        commitOriginalBackup: (@MainActor @Sendable () -> Void)? = nil,
        abortOriginalBackup: (@MainActor @Sendable (URL) async -> Void)? = nil,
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
            // Use a system-managed temporary directory on the destination volume.
            // A killed process must not strand hidden video copies next to user files.
            let staging = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                     appropriateFor: folderURL, create: true)
            defer { try? fm.removeItem(at: staging) }
            let stagedURL = staging.appendingPathComponent("output.\(ext)")
            do {
                do {
                    try fm.linkItem(at: stitchedURL, to: stagedURL)
                } catch {
                    if let stamp = ExportFileStamp(stitchedURL),
                       !MediaDiskSpace.permits(Int64(stamp.size), in: staging) {
                        throw MediaEngineError.exportFailed(L10n.t("export.error.disk_space"))
                    }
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

    nonisolated static func splitDocument(for video: URL) -> ExportSplitPointsDocument? {
        let url = splitPointsURL(for: video)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              let data = try? Data(contentsOf: url),
              let doc = try? decoder.decode(ExportSplitPointsDocument.self, from: data),
              doc.version == 1, doc.videoFileName == video.lastPathComponent,
              doc.segmentCount > 0, doc.segments.count == doc.segmentCount,
              doc.splitPoints.count == doc.segmentCount - 1 else { return nil }
        return doc
    }

    /// Old manifests only stored codec chunks. A short final chunk followed
    /// by continuous source time can still be a deliberate user split.
    nonisolated static func reconstructClips(from chunks: [ExportChunk], expectedCount: Int,
                                            originalClips: [ClipSegment] = []) -> [ClipSegment] {
        let ordered = chunks.sorted { $0.index < $1.index }
        let epsilon = 0.000001
        let original = originalClips.filter { !$0.markedDelete }
        if original.count == expectedCount, !original.isEmpty,
           ExportChunk.endIndices(of: original, in: ordered) != nil {
            return original
        }

        func group(checkpoint: Double?) -> [ClipSegment] {
            var result = [ClipSegment]()
            for (index, chunk) in ordered.enumerated() {
                if index > 0, expectedCount != ordered.count,
                   abs(ordered[index - 1].srcEnd - chunk.srcStart) < epsilon,
                   checkpoint.map({ abs(ordered[index - 1].duration - $0) < epsilon }) ?? true {
                    result[result.count - 1].srcEnd = chunk.srcEnd
                } else {
                    result.append(ClipSegment(id: ClipSegment.newID(), srcStart: chunk.srcStart,
                                              srcEnd: chunk.srcEnd, markedDelete: false, tag: ""))
                }
            }
            return result
        }

        let spans = group(checkpoint: nil)
        guard spans.count < expectedCount else { return spans }
        let candidates = [12.0, 30.0, 90.0].map { group(checkpoint: $0) }
            .filter { $0.count == expectedCount }
        // Do not invent a cut if multiple historical checkpoint sizes fit.
        return candidates.count == 1 ? candidates[0] : spans
    }

    /// 在导出视频同路径生成同名分割点 `.json` 文件
    @discardableResult
    nonisolated static func writeSplitPointsJSON(
        forExportedVideoURL videoURL: URL,
        sourceFileName: String,
        title: String,
        keptClips: [ClipSegment],
        timing: ExportSplitTiming? = nil,
        chunks: [ExportChunk] = [],
        exportedAt: Date = Date(),
        overwrite: Bool = true,
        sourceDuration: Double? = nil,
        parentDocument: ExportSplitPointsDocument? = nil,
        useOriginalTime: Bool = false
    ) -> URL? {
        let jsonURL = splitPointsURL(for: videoURL)
        let fm = FileManager.default
        let exists = fm.fileExists(atPath: jsonURL.path)
        if exists {
            guard overwrite else { return jsonURL }
            guard splitDocument(for: videoURL) != nil else { return nil }
        }

        func round3(_ value: Double) -> Double {
            (value * 1000.0).rounded() / 1000.0
        }

        let measured = timing?.boundaries(clips: keptClips, chunks: chunks)
        var cursor = 0.0
        var segments: [ExportSplitPointsSegment] = []

        for (idx, clip) in keptClips.enumerated() {
            let clipStart = cursor
            let clipTargetEnd = measured?[idx] ?? (cursor + (clip.srcEnd - clip.srcStart))
            cursor = clipTargetEnd

            if useOriginalTime {
                let mappedParts: [(origStart: Double, origEnd: Double, relStart: Double, relEnd: Double)]
                if let parent = parentDocument, !parent.segments.isEmpty {
                    var overlaps: [(Double, Double, Double, Double)] = []
                    for p in parent.segments {
                        let oStart = max(clip.srcStart, p.start)
                        let oEnd = min(clip.srcEnd, p.end)
                        guard oEnd - oStart > 0.0005 else { continue }
                        let parentSpan = max(0.000001, p.end - p.start)
                        let origSpan = p.sourceEnd - p.sourceStart
                        let origStart = p.sourceStart + ((oStart - p.start) / parentSpan) * origSpan
                        let origEnd = p.sourceStart + ((oEnd - p.start) / parentSpan) * origSpan
                        overlaps.append((origStart, origEnd, oStart, oEnd))
                    }
                    mappedParts = overlaps.isEmpty
                        ? [(clip.srcStart, clip.srcEnd, clip.srcStart, clip.srcEnd)]
                        : overlaps
                } else {
                    mappedParts = [(clip.srcStart, clip.srcEnd, clip.srcStart, clip.srcEnd)]
                }

                let totalRelDur = max(0.000001, mappedParts.reduce(0.0) { $0 + ($1.relEnd - $1.relStart) })
                let clipOutDur = max(0.0, clipTargetEnd - clipStart)
                var partCursor = clipStart

                for (partIdx, part) in mappedParts.enumerated() {
                    let isLastPart = partIdx == mappedParts.count - 1
                    let partEnd = isLastPart
                        ? clipTargetEnd
                        : partCursor + clipOutDur * ((part.relEnd - part.relStart) / totalRelDur)
                    let segStart = round3(partCursor)
                    let segEnd = round3(partEnd)
                    partCursor = partEnd
                    guard segEnd > segStart else { continue }

                    segments.append(
                        ExportSplitPointsSegment(
                            index: segments.count,
                            start: segStart,
                            end: segEnd,
                            duration: round3(segEnd - segStart),
                            sourceStart: round3(part.origStart),
                            sourceEnd: round3(part.origEnd),
                            relativeStart: round3(part.relStart),
                            relativeEnd: round3(part.relEnd),
                            tag: clip.tag.isEmpty ? nil : clip.tag
                        )
                    )
                }
            } else {
                let segStart = round3(clipStart)
                let segEnd = round3(clipTargetEnd)
                guard segEnd > segStart else { return nil }

                segments.append(
                    ExportSplitPointsSegment(
                        index: idx,
                        start: segStart,
                        end: segEnd,
                        duration: round3(segEnd - segStart),
                        sourceStart: round3(clip.srcStart),
                        sourceEnd: round3(clip.srcEnd),
                        tag: clip.tag.isEmpty ? nil : clip.tag
                    )
                )
            }
        }

        guard !segments.isEmpty else { return nil }
        let splitPoints = segments.dropLast().map(\.end)
        let resolvedOriginalFileName: String? = useOriginalTime
            ? (parentDocument?.originalSourceFileName ?? parentDocument?.sourceFileName ?? sourceFileName)
            : nil
        let resolvedOriginalDuration: Double? = useOriginalTime
            ? (parentDocument?.originalDuration ?? parentDocument?.sourceDuration ?? sourceDuration).map(round3)
            : nil
        let resolvedSourceDuration: Double? = useOriginalTime
            ? sourceDuration.map(round3)
            : nil

        let doc = ExportSplitPointsDocument(
            version: 1,
            videoFileName: videoURL.lastPathComponent,
            sourceFileName: sourceFileName,
            originalSourceFileName: resolvedOriginalFileName,
            originalDuration: resolvedOriginalDuration,
            sourceDuration: resolvedSourceDuration,
            timeReference: useOriginalTime ? "original" : nil,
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
            try data.write(to: jsonURL, options: exists ? .atomic : .withoutOverwriting)
            return jsonURL
        } catch {
            return nil
        }
    }
}
