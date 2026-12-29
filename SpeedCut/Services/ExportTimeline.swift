import AVFoundation

/// Expected media in output coordinates. Empty edits and a shorter soundtrack are legal.
struct ExportTimeline: Sendable {
    let duration: Double
    let video: [CMTimeRange]
    let audio: [CMTimeRange]

    static func range(start: Double, duration: Double) -> CMTimeRange {
        CMTimeRange(start: CMTime(seconds: max(0, start), preferredTimescale: 600),
                    duration: CMTime(seconds: max(0.05, duration), preferredTimescale: 600))
    }

    static func full(duration: Double, video: Bool, audio: Bool) -> Self {
        let all = [range(start: 0, duration: duration)]
        return Self(duration: duration, video: video ? all : [], audio: audio ? all : [])
    }

    private static func coverage(_ track: AVAssetTrack) async throws -> [CMTimeRange] {
        let bounds = try await track.load(.timeRange)
        let segments = try await track.load(.segments)
        if segments.isEmpty { return [bounds] }
        return segments.filter { !$0.isEmpty }.map {
            CMTimeRangeGetIntersection($0.timeMapping.target, otherRange: bounds)
        }.filter { $0.duration.seconds > 0 }
    }

    static func native(asset: AVAsset, clips: [ClipSegment]) async throws -> Self {
        guard let picture = try await asset.loadTracks(withMediaType: .video).first else { throw invalid }
        let videoRanges = try await coverage(picture)
        var audioRanges = [CMTimeRange]()
        if let sound = try await asset.loadTracks(withMediaType: .audio).first {
            audioRanges = try await coverage(sound)
        }
        var video = [CMTimeRange]()
        var audio = [CMTimeRange]()
        var cursor = CMTime.zero
        for clip in clips {
            let selection = range(start: clip.srcStart, duration: clip.duration)
            func project(_ source: CMTimeRange) -> CMTimeRange? {
                let overlap = CMTimeRangeGetIntersection(selection, otherRange: source)
                guard overlap.duration.seconds > 0 else { return nil }
                return CMTimeRange(start: cursor + (overlap.start - selection.start), duration: overlap.duration)
            }
            let frames = videoRanges.compactMap(project)
            guard !frames.isEmpty else { throw invalid }
            video += frames
            audio += audioRanges.compactMap(project)
            cursor = cursor + selection.duration
        }
        let end = max(video.last?.end.seconds ?? 0, audio.last?.end.seconds ?? 0)
        return Self(duration: end, video: video, audio: audio)
    }

    // Edit lists can hide pre-roll without removing it. Only copy complete GOPs.
    // Keep the user's cuts fixed when the sync sample is missing or unknown.
    static func canCopyVideo(source: URL, track: AVAssetTrack, ranges: [CMTimeRange]) async -> Bool {
        guard let bounds = try? await track.load(.timeRange) else { return false }
        let edges = Set(ranges.flatMap { [$0.start, $0.end] }
            .filter { $0 > bounds.start && $0 < bounds.end }.map(\.seconds)).sorted()
        guard !edges.isEmpty else { return true }
        guard source.isFileURL, !Task.isCancelled else { return false }
        return SCVideoCutsAreSync(source.path, edges, Int32(edges.count))
    }

    struct RenderPart {
        let range: CMTimeRange
        let copy: Bool
    }

    static func smartParts(source: URL, track: AVAssetTrack, clips: [ClipSegment]) async -> [RenderPart]? {
        guard let segments = try? await track.load(.segments), segments.count == 1,
              let traits = try? await track.load(.mediaCharacteristics), !traits.contains(.containsHDRVideo),
              let formats = try? await track.load(.formatDescriptions), formats.count == 1,
              formats[0].mediaSubType == .h264 || formats[0].mediaSubType == .hevc,
              let bounds = try? await track.load(.timeRange) else { return nil }
        let mapping = segments[0].timeMapping
        guard mapping.source.duration == mapping.target.duration else { return nil }
        let offset = mapping.source.start - mapping.target.start
        func inward(_ time: CMTime, direction: Int64) -> CMTime? {
            if time == bounds.start || time == bounds.end { return time }
            guard let cursor = track.makeSampleCursor(presentationTimeStamp: time + offset) else { return nil }
            for _ in 0..<600 {
                let point = cursor.presentationTimeStamp - offset
                let distance = (point - time).seconds * Double(direction)
                if cursor.currentSampleSyncInfo.sampleIsFullSync.boolValue,
                   distance == 0 || distance >= 0.05 { return point }
                if Task.isCancelled || cursor.stepInPresentationOrder(byCount: direction) == 0 { break }
            }
            return nil
        }
        var parts = [RenderPart]()
        for clip in clips {
            let range = range(start: clip.srcStart, duration: clip.duration)
            guard range.start >= bounds.start, range.end <= bounds.end, !Task.isCancelled else { return nil }
            guard let start = inward(range.start, direction: 1),
                  let end = inward(range.end, direction: -1), end > start else {
                // Leave long unseekable spans to the resumable checkpoint path.
                guard range.duration.seconds <= 90 else { return nil }
                parts.append(RenderPart(range: range, copy: false))
                continue
            }
            if start > range.start {
                parts.append(RenderPart(range: CMTimeRange(start: range.start, end: start), copy: false))
            }
            parts.append(RenderPart(range: CMTimeRange(start: start, end: end), copy: true))
            if end < range.end {
                parts.append(RenderPart(range: CMTimeRange(start: end, end: range.end), copy: false))
            }
        }
        let copied = parts.filter(\.copy).map(\.range)
        // Avoid starting many encoder sessions to save only a few seconds of work.
        let edges = parts.count - copied.count
        guard edges > 0, copied.reduce(0, { $0 + $1.duration.seconds }) >= max(2, Double(edges)),
              await canCopyVideo(source: source, track: track, ranges: copied) else { return nil }
        return parts
    }

    // Check decoded pictures as well as container metadata. Before replacing a
    // source, compare low-resolution luminance at corresponding source/output times.
    func validatePictures(_ url: URL, comparing source: AVAsset?, decodedSource: URL? = nil,
                          clips: [ClipSegment]) async throws {
        guard !video.isEmpty else { throw Self.invalid }
        func generator(_ asset: AVAsset) -> AVAssetImageGenerator {
            let g = AVAssetImageGenerator(asset: asset)
            g.appliesPreferredTrackTransform = true
            g.maximumSize = CGSize(width: 128, height: 128)
            g.requestedTimeToleranceBefore = .zero
            g.requestedTimeToleranceAfter = .zero
            return g
        }
        let output = generator(AVURLAsset(url: url))
        let original = source.map(generator)
        let decoder = decodedSource.flatMap { VideoDecoder($0) }
        if decodedSource != nil && decoder == nil { throw Self.invalid }
        if let decoder, decoder.info.isPQ || decoder.info.isHLG {
            guard let result = VideoDecoder(url), result.info.isPQ == decoder.info.isPQ,
                  result.info.isHLG == decoder.info.isHLG else { throw Self.invalid }
        }
        var positions = [Double]()
        for range in video {
            let margin = min(0.12, range.duration.seconds / 2)
            positions += [range.start.seconds + margin, range.start.seconds + range.duration.seconds / 2,
                          range.end.seconds - margin]
        }
        let count = min(24, positions.count)
        for i in 0..<count {
            try Task.checkCancellation()
            let seconds = positions[i * (positions.count - 1) / max(1, count - 1)]
            let time = CMTime(seconds: seconds, preferredTimescale: 60_000)
            let picture = try await output.image(at: time).image
            guard original != nil || decoder != nil else { continue }
            var offset = CMTime.zero
            for clip in clips {
                let range = Self.range(start: clip.srcStart, duration: clip.duration)
                if time < offset + range.duration {
                    let reference: CGImage
                    if let original {
                        reference = try await original.image(at: range.start + (time - offset)).image
                    } else if let decoder {
                        // Core Graphics and the decoder map HDR to SDR differently.
                        // The transfer check above protects HDR without comparing unlike images.
                        if decoder.info.isPQ || decoder.info.isHLG { break }
                        let sourceTime = clip.srcStart + (time - offset).seconds
                        guard let frame = decoder.image(at: sourceTime, maxSize: 128) else { throw Self.invalid }
                        reference = frame
                    } else { throw Self.invalid }
                    let actual = try Self.luma(picture)
                    let expected = try Self.luma(reference)
                    let error = zip(actual, expected).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
                    guard error <= 48 * actual.count else { throw Self.invalid }
                    break
                }
                offset = offset + range.duration
            }
        }
    }

    private static func luma(_ image: CGImage) throws -> [UInt8] {
        guard let context = CGContext(data: nil, width: 16, height: 16, bitsPerComponent: 8,
                                      bytesPerRow: 16, space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue), let bytes = context.data
        else { throw invalid }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: 16, height: 16))
        return Array(UnsafeBufferPointer(start: bytes.assumingMemoryBound(to: UInt8.self), count: 256))
    }

    private static var invalid: MediaEngineError {
        .exportFailed(L10n.t("export.error.validation_failed"))
    }

    func validate(_ url: URL) async throws {
        guard duration.isFinite, duration > 0, ExportFileStamp(url) != nil else { throw Self.invalid }
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let actual = try await asset.load(.duration).seconds
        let tolerance = min(0.15, duration * 0.1)
        guard actual.isFinite, abs(actual - duration) <= tolerance else { throw Self.invalid }

        for (type, expected) in [(AVMediaType.video, video), (.audio, audio)] where !expected.isEmpty {
            guard let track = try await asset.loadTracks(withMediaType: type).first else { throw Self.invalid }
            let available = try await Self.coverage(track)
            // Count missing time across the whole timeline, including holes inside the track.
            // Never multiply the error budget by the number of clips.
            var index = 0
            var missing = 0.0
            for range in expected {
                var covered = 0.0
                while index < available.count && available[index].start < range.end {
                    let part = available[index]
                    if part.end > range.start {
                        covered += CMTimeRangeGetIntersection(part, otherRange: range).duration.seconds
                    }
                    if part.end > range.end { break }
                    index += 1
                }
                missing += max(0, range.duration.seconds - covered)
            }
            let required = expected.reduce(0.0) { $0 + $1.duration.seconds }
            guard required > 0, missing < required, missing <= tolerance else { throw Self.invalid }
        }
    }
}
