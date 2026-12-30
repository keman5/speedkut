import AVFoundation
import os

/// Expected media in output coordinates. Empty edits and a shorter soundtrack are legal.
struct ExportTimeline: Sendable {
    let duration: Double
    let video: [CMTimeRange]
    let audio: [CMTimeRange]

    // Common clock for 24/30/60k NTSC rates, 90 kHz video and 48 kHz PCM.
    // Quantize shared boundaries, never each clip's duration in isolation.
    static func range(start: Double, duration: Double) -> CMTimeRange {
        func endpoint(_ seconds: Double) -> CMTime {
            let scale: CMTimeScale = 720_000
            guard let ticks = Int64(exactly: (seconds * Double(scale)).rounded()) else { return .invalid }
            return CMTime(value: ticks, timescale: scale)
        }
        let start = max(0, start)
        return CMTimeRange(start: endpoint(start), end: endpoint(start + max(0.05, duration)))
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
        // A cut at movie zero can still land seconds after the first IDR.
        // Check retained edit starts as well, including those inside a clip.
        if let segments = try? await track.load(.segments),
           let formats = try? await track.load(.formatDescriptions), formats.first?.mediaSubType == .h264,
           (try? await track.load(.requiresFrameReordering)) == false {
            let starts = segments.compactMap { segment -> Double? in
                let map = segment.timeMapping
                guard !segment.isEmpty, map.source.start > .zero,
                      ranges.contains(where: { $0.containsTime(map.target.start) }) else { return nil }
                return map.source.start.seconds
            }
            if !starts.isEmpty, !SCVideoCutsAreSync(source.path, starts, Int32(starts.count)) { return false }
        }
        return await copyableRanges(source: source, track: track, ranges: ranges, requireAll: true).allSatisfy { $0 }
    }

    // One demuxer probe for all distinct cut points. A failed seek invalidates
    // only the ranges using that point, including both sides of a shared cut.
    static func copyableRanges(source: URL, track: AVAssetTrack, ranges: [CMTimeRange],
                               indexedOrigin: CMTime? = nil, requireAll: Bool = false) async -> [Bool] {
        let rejected = Array(repeating: false, count: ranges.count)
        guard let bounds = try? await track.load(.timeRange) else { return rejected }
        func interior(_ time: CMTime) -> Bool { time > bounds.start && time < bounds.end }
        let edges = Set(ranges.flatMap { [$0.start, $0.end] }.filter(interior)).sorted()
        guard !edges.isEmpty else { return Array(repeating: true, count: ranges.count) }
        guard source.isFileURL, !Task.isCancelled, let count = Int32(exactly: edges.count),
              let segments = try? await track.load(.segments),
              let first = indexedOrigin ?? track.makeSampleCursor(presentationTimeStamp: .negativeInfinity)?.presentationTimeStamp,
              first.isNumeric else { return rejected }

        let offsets: [Double] = edges.map { edge in
            guard let segment = segments.first(where: { $0.timeMapping.target.containsTime(edge) }),
                  !segment.isEmpty else { return .nan }
            let map = segment.timeMapping
            guard map.source.duration == map.target.duration else { return .nan }
            let mediaTime = map.source.start + (edge - map.target.start)
            return (mediaTime - first).seconds
        }
        if requireAll {
            return Array(repeating: SCVideoCutsAreSync(source.path, offsets, count), count: ranges.count)
        }
        var mask = [UInt8](repeating: 0, count: edges.count)
        SCVideoSyncMask(source.path, offsets, count, &mask)
        let verified = Set(edges.indices.compactMap { mask[$0] == 1 ? edges[$0] : nil })
        func safe(_ time: CMTime) -> Bool { !interior(time) || verified.contains(time) }
        return ranges.map { safe($0.start) && safe($0.end) }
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

    static func smartParts(source: URL, track: AVAssetTrack, clips: [ClipSegment],
                           splitEdits: Bool = false) async -> [RenderPart]? {
        guard let segments = try? await track.load(.segments), !segments.isEmpty,
              let traits = try? await track.load(.mediaCharacteristics), !traits.contains(.containsHDRVideo),
              let formats = try? await track.load(.formatDescriptions), !formats.isEmpty,
              formats.allSatisfy({ $0.mediaSubType == .h264 }) ||
                (formats.count == 1 && formats[0].mediaSubType == .hevc),
              let bounds = try? await track.load(.timeRange) else { return nil }
        // Use the original media clock for MOV/MP4 without B frames. The
        // system cursor can be unavailable, and a 600-frame walk misses long GOPs.
        var index: OpaquePointer?
        if source.isFileURL, formats.first?.mediaSubType == .h264,
           (try? await track.load(.requiresFrameReordering)) == false {
            index = SCOpenPackets(source.path, false)
        }
        defer { if let index { SCFreePackets(index) } }
        let scale = SCVideoIndexScale(index)
        func indexedPoint(_ time: CMTime, offset: CMTime, direction: Int64) -> CMTime? {
            guard scale > 0 else { return nil }
            let backwards = direction < 0
            func find(_ boundary: CMTime) -> CMTime? {
                let tick = CMTimeConvertScale(boundary + offset, timescale: scale,
                    method: backwards ? .roundTowardNegativeInfinity : .roundTowardPositiveInfinity)
                guard tick.isNumeric else { return nil }
                let value = SCVideoIndexSync(index, tick.value, backwards)
                return value < 0 ? nil : CMTime(value: value, timescale: scale) - offset
            }
            guard let point = find(time) else { return nil }
            if point == time { return point }
            let limit = time + CMTime(value: direction, timescale: 10)
            if backwards ? point <= limit : point >= limit { return point }
            return find(limit)
        }
        func inward(_ time: CMTime, direction: Int64) -> CMTime? {
            // Every prior cut can have a different media offset. Search inside
            // the edit on the retained side. Never project hidden samples from
            // one edit into the next. AVComposition preserves all interior edits.
            guard let edit = segments.first(where: {
                let target = $0.timeMapping.target
                return direction > 0 ? target.start <= time && time < target.end
                                     : target.start < time && time <= target.end
            })?.timeMapping else { return nil }
            let offset = edit.source.start - edit.target.start
            if segments.count == 1 && offset == .zero && (time == bounds.start || time == bounds.end) { return time }
            if let point = indexedPoint(time, offset: offset, direction: direction),
               edit.target.containsTime(point) ||
               (splitEdits && direction < 0 && point == edit.target.end) { return point }
            guard let cursor = track.makeSampleCursor(presentationTimeStamp: time + offset) else { return nil }
            for _ in 0..<600 {
                let point = cursor.presentationTimeStamp - offset
                if direction > 0 ? point >= edit.target.end : point < edit.target.start { break }
                let distance = (point - time).seconds * Double(direction)
                if cursor.currentSampleSyncInfo.sampleIsFullSync.boolValue,
                   distance == 0 || distance >= 0.1 { return point }
                if Task.isCancelled || cursor.stepInPresentationOrder(byCount: direction) == 0 { break }
            }
            return nil
        }
        // Keep the original selection intact until both ends of its proposed
        // copy have been verified. Missing sync points must not shift later clips.
        var selections = [(range: CMTimeRange, target: CMTime, candidate: Int?)]()
        var candidates = [CMTimeRange]()
        var cursor = CMTime.zero
        for clip in clips {
            let selection = range(start: clip.srcStart, duration: clip.duration)
            let span = CMTimeRangeGetIntersection(selection, otherRange: bounds)
            guard span.duration > .zero, !Task.isCancelled else { return nil }
            func plan(_ piece: CMTimeRange, verified: Bool) {
                var candidate: Int?
                if verified, let start = inward(piece.start, direction: 1),
                   let end = inward(piece.end, direction: -1), end > start {
                    candidate = candidates.count
                    candidates.append(CMTimeRange(start: start, end: end))
                }
                selections.append((piece, cursor + (piece.start - selection.start), candidate))
            }
            var covered = span.start
            for segment in segments {
                let map = segment.timeMapping
                let overlap = CMTimeRangeGetIntersection(span, otherRange: map.target)
                guard overlap.duration > .zero else { continue }
                guard !segment.isEmpty, map.source.start.isNumeric, map.source.duration == map.target.duration,
                      overlap.start == covered else { break }
                if splitEdits { plan(overlap, verified: true) }
                covered = overlap.end
            }
            if splitEdits {
                guard covered == span.end else { return nil }
            } else {
                plan(span, verified: covered == span.end)
            }
            cursor = cursor + selection.duration
        }
        let verified: [Bool]
        if splitEdits {
            // At a shared boundary the outgoing end and incoming start can
            // have different media times. Verify both on their own side.
            guard scale > 0, !candidates.isEmpty, candidates.count <= 64 else { return nil }
            var offsets = [Double]()
            for range in candidates {
                guard let edit = segments.first(where: { $0.timeMapping.target.containsTime(range.start) })?.timeMapping,
                      range.end <= edit.target.end else { return nil }
                let start = edit.source.start + (range.start - edit.target.start)
                offsets.append(start.seconds)
                offsets.append((start + range.duration).seconds)
            }
            var mask = [UInt8](repeating: 0, count: offsets.count)
            SCVideoSyncMask(source.path, offsets, Int32(offsets.count), &mask)
            verified = candidates.indices.map { mask[2 * $0] == 1 && mask[2 * $0 + 1] == 1 }
        } else {
            verified = await copyableRanges(source: source, track: track, ranges: candidates,
                                            indexedOrigin: scale > 0 ? .zero : nil)
        }
        guard !Task.isCancelled, verified.contains(true) else { return nil }
        var parts = [RenderPart]()
        for (span, target, candidate) in selections {
            func append(_ range: CMTimeRange, copy: Bool) {
                guard range.duration > .zero else { return }
                parts.append(RenderPart(range: range, copy: copy, targetStart: target + (range.start - span.start)))
            }
            guard let candidate, verified[candidate] else {
                append(span, copy: false)
                continue
            }
            let middle = candidates[candidate]
            append(CMTimeRange(start: span.start, end: middle.start), copy: false)
            append(middle, copy: true)
            append(CMTimeRange(start: middle.end, end: span.end), copy: false)
        }
        guard parts.contains(where: { !$0.copy }) else { return nil }
        // Tiny whole clips already get independent copy decisions in the checkpoint
        // writer. Never discard a usable interior or split a long aligned copy.
        if parts.count == clips.count, parts.allSatisfy({ $0.range.duration.seconds <= 90 }),
           parts.filter(\.copy).reduce(0.0, { $0 + $1.range.duration.seconds }) < 2 { return nil }
        return parts
    }

    struct VerificationTimeout: Error {}
    static let verificationIdleLimit: Duration = .seconds(6)
    static let verificationBudget: Duration = .seconds(10)

    // Only the read-only verifier may outlive a cancelled run. A task group would
    // wait for AVFoundation to reply before releasing the serial export worker.
    static func verifyOutput(session: ActiveExportSessionBox, timeout: Duration = verificationIdleLimit,
                             budget: Duration = verificationBudget,
                             operation: @escaping @Sendable (@escaping @Sendable () -> Void) async throws -> ExportSplitTiming?) async throws -> ExportSplitTiming? {
        let (results, reply) = AsyncStream<Result<ExportSplitTiming?, Error>>.makeStream()
        session.setCancelHandler { reply.yield(.failure(MediaEngineError.exportCancelled)) }
        // Completing a probe can extend the idle deadline, never the total budget.
        let clock = ContinuousClock()
        let limit = clock.now.advanced(by: budget)
        let deadline = OSAllocatedUnfairLock(initialState: min(limit, clock.now.advanced(by: timeout)))
        let reader = Task {
            do {
                try Task.checkCancellation()
                let timing = try await operation {
                    deadline.withLock { end in
                        let now = clock.now
                        if now < end { end = min(limit, now.advanced(by: timeout)) }
                    }
                }
                guard deadline.withLock({ clock.now < $0 }) else { throw VerificationTimeout() }
                reply.yield(.success(timing))
            } catch {
                // A late decoder error is not evidence that the whole movie needs re-encoding.
                if deadline.withLock({ clock.now >= $0 }) {
                    reply.yield(.failure(VerificationTimeout()))
                } else {
                    reply.yield(.failure(error))
                }
            }
        }
        let timer = Task {
            while true {
                let next = deadline.withLock { end in end > clock.now ? end : nil }
                guard let next else { break }
                try await clock.sleep(until: next)
            }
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

    struct PictureSample {
        let time: CMTime
        let before: CMTime
        let after: CMTime
    }

    // Sample the displayed timeline, not every edit in the source file. A gap
    // at the midpoint uses the nearest visible range. Stay on one side of a cut.
    func pictureSamples(clips: [ClipSegment]) -> [PictureSample] {
        guard let first = video.first, let last = video.last else { return [] }
        let midpoint = (first.start.seconds + last.end.seconds) / 2
        func distance(_ range: CMTimeRange) -> Double {
            max(0, range.start.seconds - midpoint, midpoint - range.end.seconds)
        }
        let middle = video.min { distance($0) < distance($1) } ?? first
        var samples = [PictureSample]()
        for (range, desired) in [(first, first.start.seconds), (middle, midpoint), (last, last.end.seconds)] {
            var start = range.start
            var end = range.end
            // Decoder exports may represent multiple selected clips by one span.
            var cursor = CMTime.zero
            for clip in clips {
                let next = cursor + Self.range(start: clip.srcStart, duration: clip.duration).duration
                if next > start && cursor < end && (desired < next.seconds || next >= end) {
                    start = max(start, cursor)
                    end = min(end, next)
                    break
                }
                cursor = next
            }
            guard end > start else { continue }
            let margin = min(0.12, (end - start).seconds / 2)
            let seconds = min(end.seconds - margin, max(start.seconds + margin, desired))
            let time = CMTime(seconds: seconds, preferredTimescale: 720_000)
            guard samples.last?.time != time else { continue }
            let tolerance = CMTime(value: 1, timescale: 2)
            samples.append(PictureSample(time: time,
                before: min(tolerance, CMTimeMultiplyByFloat64(time - start, multiplier: 0.5)),
                after: min(tolerance, CMTimeMultiplyByFloat64(end - time, multiplier: 0.5))))
        }
        return samples
    }

    // Check decoded pictures as well as container metadata. Before replacing a
    // source, compare low-resolution luminance at corresponding source/output times.
    func validatePictures(_ url: URL, comparing source: AVAsset?, decodedSource: URL? = nil,
                          clips: [ClipSegment], session: ActiveExportSessionBox? = nil,
                          didCheck: @Sendable () -> Void = {}) async throws {
        guard !video.isEmpty else { throw Self.invalid }
        func generator(_ asset: AVAsset) -> AVAssetImageGenerator {
            let g = AVAssetImageGenerator(asset: asset)
            g.appliesPreferredTrackTransform = true
            g.maximumSize = CGSize(width: 128, height: 128)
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
        func matches(_ sample: PictureSample, exact: Bool) async throws -> Bool {
            try Task.checkCancellation()
            if session?.isCancelled == true { throw MediaEngineError.exportCancelled }
            for g in [output, original].compactMap({ $0 }) {
                g.requestedTimeToleranceBefore = exact ? .zero : sample.before
                g.requestedTimeToleranceAfter = exact ? .zero : sample.after
            }
            async let picture = image(output, at: sample.time)
            let reference = try await reference(at: sample.time)
            let frame = try await picture
            guard let reference else { return true }
            let actual = try Self.luma(frame)
            let expected = try Self.luma(reference)
            let error = zip(actual, expected).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
            return error <= 48 * actual.count
        }
        let samples = pictureSamples(clips: clips)
        guard !samples.isEmpty else { throw Self.invalid }
        for sample in samples {
            // Source and output may choose different nearby frames across a scene
            // change. Confirm only a mismatch at the exact requested time.
            if try await !matches(sample, exact: false) {
                guard try await matches(sample, exact: true) else { throw Self.invalid }
            }
            didCheck()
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
