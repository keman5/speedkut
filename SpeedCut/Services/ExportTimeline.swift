import AVFoundation

/// Expected media in output coordinates. Empty edits and a shorter soundtrack are legal.
struct ExportTimeline: Sendable {
    let duration: Double
    let video: [CMTimeRange]
    let audio: [CMTimeRange]

    static func range(start: Double, duration: Double) -> CMTimeRange {
        // CMTime(seconds:) truncates. Floating-point subtraction can put a
        // cut just below an exact tick, creating a spurious trailing GOP.
        func time(_ seconds: Double) -> CMTime {
            let ticks = seconds * 600
            if abs(ticks - ticks.rounded()) < 1e-7, let value = Int64(exactly: ticks.rounded()) {
                return CMTime(value: value, timescale: 600)
            }
            return CMTime(seconds: seconds, preferredTimescale: 600)
        }
        let start = max(0, start)
        let duration = max(0.05, duration)
        let endTicks = (start + duration) * 600
        if abs(endTicks - endTicks.rounded()) < 1e-7,
           let first = Int64(exactly: (start * 600).rounded()), let last = Int64(exactly: endTicks.rounded()) {
            // Anchor an exact end (especially EOF) independently of a fractional start.
            return CMTimeRange(start: CMTime(value: first, timescale: 600), end: CMTime(value: last, timescale: 600))
        }
        return CMTimeRange(start: time(start), duration: time(duration))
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
            .filter { $0 > bounds.start && $0 < bounds.end }).sorted()
        guard !edges.isEmpty else { return true }
        guard source.isFileURL, !Task.isCancelled,
              let segments = try? await track.load(.segments),
              let first = track.makeSampleCursor(presentationTimeStamp: .negativeInfinity)?.presentationTimeStamp,
              first.isNumeric else { return false }

        // The editor uses movie time. Remove empty leading edits and restore trimmed
        // media before measuring the distance from the first video sample.
        var offsets = [Double]()
        for edge in edges {
            guard let segment = segments.first(where: { $0.timeMapping.target.containsTime(edge) }),
                  !segment.isEmpty else { return false }
            let map = segment.timeMapping
            guard map.source.duration == map.target.duration else { return false }
            let mediaTime = map.source.start + (edge - map.target.start)
            offsets.append((mediaTime - first).seconds)
        }
        return SCVideoCutsAreSync(source.path, offsets, Int32(offsets.count))
    }

    struct RenderPart {
        let range: CMTimeRange
        let copy: Bool
        var targetStart: CMTime = .zero
    }

    /// MP4 can round a re-encoded edge down when writing its track timebase.
    /// Accept at most one track tick, capped at 1 ms even for coarse timebases.
    static func encodedEdgeRange(_ available: CMTimeRange, requested: CMTime) -> CMTimeRange? {
        guard available.isValid, available.start.isNumeric, available.duration.isNumeric,
              requested.isNumeric, available.duration > .zero, requested > .zero else { return nil }
        let duration = CMTimeMinimum(available.duration, requested)
        let tick = CMTime(value: 1, timescale: max(1000, available.duration.timescale))
        guard requested - duration <= tick else { return nil }
        return CMTimeRange(start: available.start, duration: duration)
    }

    static func smartParts(source: URL, track: AVAssetTrack, clips: [ClipSegment]) async -> [RenderPart]? {
        guard let segments = try? await track.load(.segments), segments.count == 1,
              let traits = try? await track.load(.mediaCharacteristics), !traits.contains(.containsHDRVideo),
              let formats = try? await track.load(.formatDescriptions), !formats.isEmpty,
              formats.allSatisfy({ $0.mediaSubType == .h264 }) ||
                (formats.count == 1 && formats[0].mediaSubType == .hevc),
              let bounds = try? await track.load(.timeRange) else { return nil }
        let mapping = segments[0].timeMapping
        guard mapping.source.duration == mapping.target.duration else { return nil }
        let offset = mapping.source.start - mapping.target.start
        func inward(_ time: CMTime, direction: Int64) -> CMTime? {
            // A trimmed movie can begin or end inside a raw GOP.
            if offset == .zero && (time == bounds.start || time == bounds.end) { return time }
            guard let cursor = track.makeSampleCursor(presentationTimeStamp: time + offset) else { return nil }
            for _ in 0..<600 {
                let point = cursor.presentationTimeStamp - offset
                let distance = (point - time).seconds * Double(direction)
                if cursor.currentSampleSyncInfo.sampleIsFullSync.boolValue,
                   distance == 0 || distance >= 0.1 { return point }
                if Task.isCancelled || cursor.stepInPresentationOrder(byCount: direction) == 0 { break }
            }
            return nil
        }
        var parts = [RenderPart]()
        var cursor = CMTime.zero
        for clip in clips {
            let selection = range(start: clip.srcStart, duration: clip.duration)
            let range = CMTimeRangeGetIntersection(selection, otherRange: bounds)
            guard range.duration > .zero, !Task.isCancelled else { return nil }
            let first = parts.count
            defer {
                for index in first..<parts.count {
                    parts[index].targetStart = cursor + (parts[index].range.start - selection.start)
                }
                cursor = cursor + selection.duration
            }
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

    struct VerificationTimeout: Error {}

    // Only the read-only verifier may outlive a cancelled run. A task group would
    // wait for AVFoundation to reply before releasing the serial export worker.
    static func verifyOutput(session: ActiveExportSessionBox, timeout: Duration = .seconds(90),
                             operation: @escaping @Sendable () async throws -> ExportSplitTiming?) async throws -> ExportSplitTiming? {
        let (results, reply) = AsyncStream<Result<ExportSplitTiming?, Error>>.makeStream()
        session.setCancelHandler { reply.yield(.failure(MediaEngineError.exportCancelled)) }
        let reader = Task {
            do {
                try Task.checkCancellation()
                let timing = try await operation()
                reply.yield(.success(timing))
            } catch {
                reply.yield(.failure(error))
            }
        }
        let timer = Task {
            try await Task.sleep(for: timeout)
            reply.yield(.failure(VerificationTimeout()))
        }
        defer {
            session.setCancelHandler(nil)
            reply.finish()
            timer.cancel()
            reader.cancel()
        }
        var iterator = results.makeAsyncIterator()
        guard let result = await iterator.next(), !session.isCancelled else {
            throw MediaEngineError.exportCancelled
        }
        return try result.get()
    }

    // Check decoded pictures as well as container metadata. Before replacing a
    // source, compare low-resolution luminance at corresponding source/output times.
    func validatePictures(_ url: URL, comparing source: AVAsset?, decodedSource: URL? = nil,
                          clips: [ClipSegment], session: ActiveExportSessionBox? = nil) async throws {
        guard !video.isEmpty else { throw Self.invalid }
        func generator(_ asset: AVAsset) -> AVAssetImageGenerator {
            let g = AVAssetImageGenerator(asset: asset)
            g.appliesPreferredTrackTransform = true
            g.maximumSize = CGSize(width: 128, height: 128)
            g.requestedTimeToleranceBefore = .zero
            g.requestedTimeToleranceAfter = .zero
            return g
        }
        @Sendable func image(_ generator: AVAssetImageGenerator, at time: CMTime) async throws -> CGImage {
            try Task.checkCancellation()
            return try await withTaskCancellationHandler {
                try await generator.image(at: time).image
            } onCancel: {
                generator.cancelAllCGImageGeneration()
            }
        }
        let output = generator(AVURLAsset(url: url))
        let original = source.map(generator)
        let decoder = decodedSource.flatMap { VideoDecoder($0) }
        if decodedSource != nil && decoder == nil { throw Self.invalid }
        if let decoder, decoder.info.isPQ || decoder.info.isHLG {
            guard let result = VideoDecoder(url), result.info.isPQ == decoder.info.isPQ,
                  result.info.isHLG == decoder.info.isHLG else { throw Self.invalid }
        }
        func reference(at time: CMTime) async throws -> CGImage? {
            guard original != nil || decoder != nil else { return nil }
            var offset = CMTime.zero
            for clip in clips {
                let range = Self.range(start: clip.srcStart, duration: clip.duration)
                if time < offset + range.duration {
                    if let original {
                        return try await image(original, at: range.start + (time - offset))
                    }
                    // Core Graphics and the decoder map HDR to SDR differently.
                    // The transfer check above protects HDR without comparing unlike images.
                    guard let decoder, !decoder.info.isPQ, !decoder.info.isHLG else { return nil }
                    let sourceTime = clip.srcStart + (time - offset).seconds
                    guard let frame = decoder.image(at: sourceTime, maxSize: 128) else { throw Self.invalid }
                    return frame
                }
                offset = offset + range.duration
            }
            return nil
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
            if session?.isCancelled == true { throw MediaEngineError.exportCancelled }
            let seconds = positions[i * (positions.count - 1) / max(1, count - 1)]
            let time = CMTime(seconds: seconds, preferredTimescale: 60_000)
            // Decode the reference while AVFoundation seeks to the matching output frame.
            async let picture = image(output, at: time)
            let reference = try await reference(at: time)
            let frame = try await picture
            guard let reference else { continue }
            let actual = try Self.luma(frame)
            let expected = try Self.luma(reference)
            let error = zip(actual, expected).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
            guard error <= 48 * actual.count else { throw Self.invalid }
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

extension ExportChunk {
    /// Match every source interval before trusting a project snapshot or a video edit list.
    static func endIndices(of clips: [ClipSegment], in ordered: [ExportChunk]) -> [Int]? {
        var result = [Int]()
        var index = 0
        let epsilon = 0.000001
        for clip in clips {
            var cursor = clip.srcStart
            let first = index
            while index < ordered.count && cursor < clip.srcEnd - epsilon {
                let chunk = ordered[index]
                guard abs(chunk.srcStart - cursor) < epsilon, chunk.srcEnd > cursor else { return nil }
                cursor = chunk.srcEnd
                index += 1
            }
            guard index > first, abs(cursor - clip.srcEnd) < epsilon else { return nil }
            result.append(index - 1)
        }
        return index == ordered.count ? result : nil
    }
}

/// The movie's presentation timeline can drift from the requested source ranges
/// as independently encoded chunks are rounded to frame boundaries.
struct ExportSplitTiming {
    let duration: Double
    let editEnds: [Double]

    static func read(_ url: URL) async -> Self? {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let range = try? await track.load(.timeRange),
              range.start == .zero, range.duration.seconds.isFinite, range.duration.seconds > 0 else { return nil }
        let edits = (try? await track.load(.segments)) ?? []
        return Self(duration: range.end.seconds,
                    editEnds: edits.filter { !$0.isEmpty }.map { $0.timeMapping.target.end.seconds })
    }

    func boundaries(clips: [ClipSegment], chunks: [ExportChunk]) -> [Double]? {
        let lengths = clips.map { $0.srcEnd - $0.srcStart }
        let total = lengths.reduce(0, +)
        guard !clips.isEmpty, lengths.allSatisfy({ $0 > 0 }),
              abs(duration - total) <= min(0.5, total * 0.1) else { return nil }

        // Only accept an ordered match of the whole plan. An arbitrary nearby
        // edit may be a codec checkpoint rather than a user cut.
        func matches(_ expected: [Double]) -> Bool {
            guard editEnds.count == expected.count, let end = editEnds.last,
                  abs(end - duration) < 0.001 else { return false }
            var previous = 0.0
            for (index, edge) in editEnds.enumerated() {
                let length = edge - previous
                guard length > 0, abs(length - expected[index]) <= min(0.05, expected[index] * 0.25)
                else { return false }
                previous = edge
            }
            return true
        }

        if matches(lengths) { return editEnds }
        let ordered = chunks.sorted { $0.index < $1.index }
        if matches(ordered.map { $0.srcEnd - $0.srcStart }),
           let indices = ExportChunk.endIndices(of: clips, in: ordered) {
            return indices.map { editEnds[$0] }
        }

        // A flattened re-encode has no internal edit map. Keep the planned
        // cuts and only use the measured end if the last clip still exists.
        var cursor = 0.0
        var ends = lengths.dropLast().map { length in
            cursor += length
            return cursor
        }
        guard duration > cursor else { return nil }
        ends.append(duration)
        return ends
    }
}
