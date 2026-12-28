#if os(macOS)
import AVFoundation
import CoreImage

/// Decode a group once in presentation order, then display it backwards.
/// Keep only small previews. The player supplies the full-resolution frame on release.
struct ReverseFrameWindow {
    struct Frame {
        let time: Double
        let image: CGImage
    }

    let start: Double
    let end: Double
    let frames: [Frame]

    func frame(at time: Double, tolerance: Double) -> Frame? {
        guard time >= start, time <= end,
              let nearest = frames.min(by: { abs($0.time - time) < abs($1.time - time) }),
              abs(nearest.time - time) <= tolerance else { return nil }
        return nearest
    }

    private static let context = CIContext(options: [.cacheIntermediates: false])

    static func read(asset: AVAsset, endingAt end: Double, spacing: Double) async -> Self? {
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let segments = try? await track.load(.segments), segments.count == 1,
              let transform = try? await track.load(.preferredTransform),
              let reader = try? AVAssetReader(asset: asset) else { return nil }

        // Sample cursors use media time. Cropped MP4s often start several seconds into it.
        let mapping = segments[0].timeMapping
        guard mapping.source.duration == mapping.target.duration else { return nil }
        let offset = mapping.source.start.seconds - mapping.target.start.seconds
        let probe = max(0, end - 1.0) + offset
        guard probe.isFinite, let cursor = track.makeSampleCursor(
            presentationTimeStamp: CMTime(seconds: probe, preferredTimescale: 60_000)
        ) else { return nil }
        for _ in 0..<600 {
            let sync = cursor.currentSampleSyncInfo
            if sync.sampleIsFullSync.boolValue || sync.sampleIsPartialSync.boolValue { break }
            if Task.isCancelled || cursor.stepInDecodeOrder(byCount: -1) == 0 { break }
        }
        let start = max(0, cursor.presentationTimeStamp.seconds - offset)
        guard !Task.isCancelled, start < end, end - start <= 16 else { return nil }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        reader.timeRange = CMTimeRange(
            start: CMTime(seconds: start, preferredTimescale: 60_000),
            end: CMTime(seconds: end, preferredTimescale: 60_000)
        )
        guard reader.startReading() else { return nil }
        defer { reader.cancelReading() }

        var frames: [Frame] = []
        let interval = max(spacing, (end - start) / 96)
        var next = start
        // The track matrix uses top-left coordinates. Core Image uses bottom-left.
        let flip = CGAffineTransform(scaleX: 1, y: -1)
        let orientation = flip.concatenating(transform).concatenating(flip)
        while !Task.isCancelled, frames.count < 96, let sample = output.copyNextSampleBuffer() {
            let time = sample.outputPresentationTimeStamp.seconds
            guard time.isFinite, time >= next - 0.001, let buffer = sample.imageBuffer else { continue }
            let raw = CIImage(cvPixelBuffer: buffer).transformed(by: orientation)
            let scale = min(1, 480 / max(raw.extent.width, raw.extent.height))
            let small = raw.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            if let image = context.createCGImage(small, from: small.extent) {
                frames.append(Frame(time: time, image: image))
                next = max(next + interval, time + 0.001)
            }
        }
        guard !Task.isCancelled, !frames.isEmpty else { return nil }
        return Self(start: start, end: end, frames: frames)
    }
}

@MainActor
final class ReverseScrubPreview {
    let layer = CALayer()
    private var windows: [ReverseFrameWindow] = []
    private var loading: Task<Void, Never>?
    private var lastTarget: (time: Double, host: Double)?
    private(set) var seekTolerance = 0.0
    private var speed = 0.0
    private var slowSeek = false
    private var failed = false

    var isScrubbing: Bool { lastTarget != nil }

    init() {
        layer.contentsGravity = .resizeAspect
        layer.zPosition = 1
        layer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        layer.actions = ["contents": NSNull()]
    }

    func show(_ time: Double, in clip: ClipSegment, asset: AVAsset, seekDuration: Double) -> Bool {
        let now = CACurrentMediaTime()
        defer { lastTarget = (time, now) }
        seekTolerance = 0
        let step = (lastTarget?.time ?? windows.first?.end ?? time) - time
        if lastTarget == nil && windows.isEmpty { return false }
        guard step > 0 else {
            reset()
            return false
        }

        let elapsed = lastTarget.map { now - $0.host } ?? 1.0 / 60
        let instantaneous = step / max(1.0 / 240, elapsed)
        speed = speed == 0 ? instantaneous : speed * 0.72 + instantaneous * 0.28
        if seekDuration > 0.028 { slowSeek = true }
        guard slowSeek, !failed else { return false }

        // Above the sequential decode rate the playhead would pass the entire
        // window before it was ready. Limit any approximation to 25 ms of motion.
        let decoding = loading != nil || !windows.isEmpty
        if speed > (decoding ? 55 : 38) {
            loading?.cancel()
            loading = nil
            windows.removeAll()
            if speed > 85 { seekTolerance = min(4, speed * 0.025) }
            return false
        }

        let window = windows.first { time >= $0.start && time <= $0.end }
        // While the first chunk decodes the playhead keeps moving backwards.
        // Aim a little ahead, then prefetch contiguous chunks at sync boundaries.
        let end = windows.first.flatMap { time >= $0.start ? $0.start : nil } ?? max(0, time - speed * 0.12)
        if loading == nil, end > clip.srcStart, window == nil || window?.start == windows.first?.start {
            load(asset: asset, end: end, spacing: max(1.0 / 60, speed / 120))
        }
        guard let frame = window?.frame(at: time, tolerance: max(0.05, step)),
              frame.time >= clip.srcStart, frame.time < clip.srcEnd else { return false }
        layer.contents = frame.image
        return true
    }

    func prepare(at time: Double, asset: AVAsset) {
        guard lastTarget == nil, loading == nil, time > 0,
              !InteractionGate.shared.isExportActive, !ProcessInfo.processInfo.isLowPowerModeEnabled,
              ProcessInfo.processInfo.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue else { return }
        slowSeek = true
        load(asset: asset, end: time, spacing: 1.0 / 24)
    }

    private func load(asset: AVAsset, end: Double, spacing: Double) {
        loading = Task { [weak self] in
            let loaded = await ReverseFrameWindow.read(asset: asset, endingAt: end, spacing: spacing)
            guard !Task.isCancelled, let self else { return }
            self.loading = nil
            guard let loaded else {
                self.failed = true
                return
            }
            self.windows = [loaded] + self.windows.prefix(1)
        }
    }

    func reset() {
        loading?.cancel()
        loading = nil
        windows.removeAll()
        lastTarget = nil
        slowSeek = false
        failed = false
        speed = 0
        seekTolerance = 0
    }
}
#endif
