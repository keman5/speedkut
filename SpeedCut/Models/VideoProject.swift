import Foundation

struct VideoProject: Identifiable, Codable, Hashable {
    var id: UUID
    var title: String
    var originalBaseName: String? = nil // 保留导入时的原始文件名（不含扩展名）
    var videoFileName: String      // 仅保存相对文件名，避免容器路径变化失效
    var coverFileName: String?     // 相对 Covers 目录的文件名
    var duration: Double
    var createdAt: Date
    var updatedAt: Date
    var clips: [ClipSegment]
    var isCompleted: Bool? = nil   // 可选字段兼容旧版 projects.json
    var deletedAt: Date? = nil     // 回收站删除时间（非 nil 表示在回收站中）

    var completed: Bool { isCompleted == true }
    var isDeleted: Bool { deletedAt != nil }
    var clipCount: Int { clips.count }
    var markedCount: Int { clips.filter(\.markedDelete).count }
    var keptDuration: Double { clips.filter { !$0.markedDelete }.reduce(0) { $0 + $1.duration } }
}
