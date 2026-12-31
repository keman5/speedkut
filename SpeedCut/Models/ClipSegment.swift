import Foundation

struct ClipSegment: Identifiable, Codable, Hashable {
    var id: String
    var srcStart: Double
    var srcEnd: Double
    var markedDelete: Bool
    var tag: String

    var duration: Double {
        max(0.1, srcEnd - srcStart)
    }

    func isContinuous(with next: ClipSegment) -> Bool {
        abs(srcEnd - next.srcStart) < 0.000001
    }

    static func newID() -> String {
        UUID().uuidString
    }
}

struct TimelineResolution {
    let clip: ClipSegment
    let index: Int
    let tlStart: Double
    let tlEnd: Double
    let duration: Double
    let localOffset: Double
    let srcTime: Double
}

struct HistorySnapshot: Codable, Hashable {
    let clips: [ClipSegment]
    let currentTime: Double
    let selectedDeleteIDs: Set<String>
}

struct ExportClipSnapshot: Identifiable, Codable, Hashable {
    let id: UUID
    let exportedAt: Date
    let clips: [ClipSegment]
    let currentTime: Double
    let selectedDeleteIDs: Set<String>
    let destinationType: String // "photos" | "folder"
    var outputFileName: String?

    var keptCount: Int { clips.filter { !$0.markedDelete }.count }
    var markedDeleteCount: Int { clips.filter(\.markedDelete).count }
    var keptDuration: Double { clips.filter { !$0.markedDelete }.reduce(0) { $0 + $1.duration } }
    var totalDuration: Double { clips.reduce(0) { $0 + $1.duration } }

    var thumbnailSampleTime: Double {
        guard let first = clips.first(where: { !$0.markedDelete }) ?? clips.first else { return 0 }
        return first.srcStart + min(1.0, first.duration * 0.25)
    }

    var firstKeptRange: (start: Double, end: Double)? {
        guard let first = clips.first(where: { !$0.markedDelete }) else { return nil }
        return (first.srcStart, first.srcEnd)
    }
}
