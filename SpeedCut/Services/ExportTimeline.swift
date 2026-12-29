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
