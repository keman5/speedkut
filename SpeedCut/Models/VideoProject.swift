import Foundation

struct VideoProject: Identifiable, Codable, Hashable {
    var id: UUID
    var title: String
    var videoFileName: String      // 仅保存相对文件名，避免容器路径变化失效
    var coverFileName: String?     // 相对 Covers 目录的文件名
    var duration: Double
    var createdAt: Date
    var updatedAt: Date
    var clips: [ClipSegment]

    var clipCount: Int { clips.count }
    var markedCount: Int { clips.filter(\.markedDelete).count }
    var keptDuration: Double { clips.filter { !$0.markedDelete }.reduce(0) { $0 + $1.duration } }
}
