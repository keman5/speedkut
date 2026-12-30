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

struct HistorySnapshot: Codable {
    let clips: [ClipSegment]
    let currentTime: Double
    let selectedDeleteIDs: Set<String>
}
