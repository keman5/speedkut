import Foundation

struct VideoProject: Identifiable, Codable, Hashable {
    var id: UUID
    var title: String
    var originalBaseName: String? = nil // 保留导入时的原始文件名（不含扩展名）
    var videoFileName: String      // 仅保存相对文件名，避免容器路径变化失效
    var coverFileName: String?     // 相对 Covers 目录的文件名
    var duration: Double
    var referencedPath: String? = nil // Individually added originals remain independent of the selected folder.
    var folderKey: String? = nil // Older indexes are migrated when the source folder is scanned.
    var fileSize: Int? = nil       // 原视频字节数，旧索引在扫描时补齐
    var sourceFingerprint: String? = nil
    var sourceSample: String? = nil
    var sourceModifiedAt: Date? = nil // 原视频磁盘修改时间，用于精确检测同大小文件替换
    var createdAt: Date
    var updatedAt: Date
    var clips: [ClipSegment]
    var undoStack: [HistorySnapshot]? = nil          // 只要原片未删，持久化保留撤销操作记录
    var redoStack: [HistorySnapshot]? = nil          // 持久化保留重做操作记录
    var exportSnapshots: [ExportClipSnapshot]? = nil // 每次导出时的完整片段记录（最新在前）
    var timelineZoom: Double? = nil // 按视频记住的时间轴缩放比例（nil 表示默认 1.0x）
    var timelineFits: Bool? = nil   // 按视频记住的全景自适应状态
    var isCompleted: Bool? = nil   // 可选字段兼容旧版 projects.json
    var trashBackupPending: Bool? = nil
    var deletedAt: Date? = nil     // 回收站删除时间（非 nil 表示在回收站中）
    var multiTrack: MultiTrackTimeline? = nil // 可选多轨道时间轴（nil 表示单视频极速剪辑项目）

    var isMultiTrack: Bool { multiTrack != nil }
    var trackCount: Int { multiTrack?.tracks.count ?? 1 }
    var completed: Bool { isCompleted == true }
    var isDeleted: Bool { deletedAt != nil }
    var clipCount: Int { multiTrack?.allClipsCount ?? clips.count }
    var hasEditedSpans: Bool {
        if let mt = multiTrack {
            return mt.tracks.count > 1 || mt.allClipsCount > 1 || mt.markedDeleteCount > 0
        }
        guard let first = clips.first else { return false }
        return clips.count > 1 || first.srcStart > 0.000001 || first.srcEnd < duration - 0.000001
    }
    var markedCount: Int { multiTrack?.markedDeleteCount ?? clips.filter(\.markedDelete).count }
    var keptDuration: Double {
        if let mt = multiTrack { return mt.keptDuration }
        return clips.filter { !$0.markedDelete }.reduce(0) { $0 + $1.duration }
    }
}

struct ProjectSort: Equatable {
    enum Field: String, CaseIterable {
        case name, date, size, duration
    }

    var field: Field
    var ascending: Bool

    func precedes(_ lhs: VideoProject, _ rhs: VideoProject) -> Bool {
        switch field {
        case .name:
            break
        case .date:
            if lhs.updatedAt != rhs.updatedAt {
                return ascending ? lhs.updatedAt < rhs.updatedAt : lhs.updatedAt > rhs.updatedAt
            }
        case .size:
            // 无法读取大小的文件在两个方向都放到末尾。
            if lhs.fileSize != rhs.fileSize {
                guard let left = lhs.fileSize, let right = rhs.fileSize else { return lhs.fileSize != nil }
                return ascending ? left < right : left > right
            }
        case .duration:
            if lhs.duration != rhs.duration {
                return ascending ? lhs.duration < rhs.duration : lhs.duration > rhs.duration
            }
        }

        let order = lhs.title.localizedStandardCompare(rhs.title)
        if order == .orderedSame { return lhs.videoFileName < rhs.videoFileName }
        return field == .name && !ascending ? order == .orderedDescending : order == .orderedAscending
    }
}
