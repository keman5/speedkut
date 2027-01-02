import Foundation
#if os(macOS)
import AppKit
#endif

/// 多轨道项目中引用的单个媒体素材（视频或音频），不复制原文件
struct MediaAssetRef: Identifiable, Codable, Hashable, Sendable {
    var id: UUID
    var displayName: String
    var filePath: String
    var bookmarkData: Data? = nil
    var duration: Double
    var hasVideo: Bool
    var hasAudio: Bool
    var naturalWidth: Int? = nil
    var naturalHeight: Int? = nil
    var isAudioOnly: Bool = false

    var aspectRatio: Double {
        guard let w = naturalWidth, let h = naturalHeight, w > 0, h > 0 else {
            return 16.0 / 9.0
        }
        return Double(w) / Double(h)
    }

    func resolveURL() -> (url: URL, scopedAccess: Bool) {
        if let bookmarkData {
            var isStale = false
            #if os(macOS)
            let options: URL.BookmarkResolutionOptions = [.withSecurityScope]
            #else
            let options: URL.BookmarkResolutionOptions = []
            #endif
            if let resolved = try? URL(
                resolvingBookmarkData: bookmarkData,
                options: options,
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            ) {
                let accessed = resolved.startAccessingSecurityScopedResource()
                return (resolved, accessed)
            }
        }
        return (URL(fileURLWithPath: filePath), false)
    }

    static func createBookmark(for url: URL) -> Data? {
        #if os(macOS)
        let options: URL.BookmarkCreationOptions = [.withSecurityScope]
        #else
        let options: URL.BookmarkCreationOptions = [.minimalBookmark]
        #endif
        return try? url.bookmarkData(
            options: options,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
    }
}

enum TrackKind: String, Codable, Hashable, Sendable {
    case mainVideo
    case overlayVideo
    case audio
}

/// 位于多轨道时间轴上的单个片段
struct TimelineClip: Identifiable, Codable, Hashable, Sendable {
    static let minDuration: Double = 0.1

    var id: String
    var assetID: UUID
    var timelineStart: Double
    var srcStart: Double
    var srcEnd: Double
    var markedDelete: Bool = false
    var volume: Float = 1.0
    var isMuted: Bool = false
    var tag: String = ""

    var duration: Double {
        max(Self.minDuration, srcEnd - srcStart)
    }

    var timelineEnd: Double {
        timelineStart + duration
    }

    static func newID() -> String {
        UUID().uuidString
    }
}

struct TimelineTrack: Identifiable, Codable, Hashable, Sendable {
    var id: UUID
    var kind: TrackKind
    var name: String
    var isMuted: Bool = false
    var isHidden: Bool = false
    var volume: Float = 1.0
    var clips: [TimelineClip] = []
}

/// 多轨道剪辑时间轴：主视频轨（磁性拼接）+ 多条叠加视频轨（上层全屏覆盖下层）+ 多条独立音频轨
struct MultiTrackTimeline: Codable, Hashable, Sendable {
    var assets: [MediaAssetRef] = []
    /// 规范存储顺序：mainVideo 在前，overlayVideo 按层级从低到高在中间，audio 在后
    var tracks: [TimelineTrack] = []
    var canvasWidth: Int? = nil
    var canvasHeight: Int? = nil

    // MARK: - 轨道与统计查询

    var mainVideoTrackIndex: Int? {
        tracks.firstIndex { $0.kind == .mainVideo }
    }

    var mainVideoTrack: TimelineTrack? {
        tracks.first { $0.kind == .mainVideo }
    }

    /// 按层级从低到高返回叠加视频轨（index 越大越靠顶层）
    var overlayVideoTracks: [TimelineTrack] {
        tracks.filter { $0.kind == .overlayVideo }
    }

    var audioTracks: [TimelineTrack] {
        tracks.filter { $0.kind == .audio }
    }

    func asset(for id: UUID) -> MediaAssetRef? {
        assets.first { $0.id == id }
    }

    func track(for id: UUID) -> TimelineTrack? {
        tracks.first { $0.id == id }
    }

    func clip(trackID: UUID, clipID: String) -> TimelineClip? {
        tracks.first(where: { $0.id == trackID })?.clips.first(where: { $0.id == clipID })
    }

    var totalDuration: Double {
        let maxEnd = tracks.flatMap(\.clips).map(\.timelineEnd).max() ?? 0.1
        return max(0.1, maxEnd)
    }

    var keptDuration: Double {
        if let main = mainVideoTrack {
            let mainKept = main.clips.filter { !$0.markedDelete }.reduce(0.0) { $0 + $1.duration }
            if mainKept > 0 { return max(0.1, mainKept) }
        }
        let anyKept = tracks.flatMap(\.clips).filter { !$0.markedDelete }.map(\.timelineEnd).max() ?? 0.1
        return max(0.1, anyKept)
    }

    var allClipsCount: Int {
        tracks.reduce(0) { $0 + $1.clips.count }
    }

    var keptClipsCount: Int {
        tracks.flatMap(\.clips).filter { !$0.markedDelete }.count
    }

    var markedDeleteCount: Int {
        tracks.flatMap(\.clips).filter(\.markedDelete).count
    }

    var hasAnyVideoClip: Bool {
        tracks.contains { ($0.kind == .mainVideo || $0.kind == .overlayVideo) && !$0.clips.isEmpty }
    }

    // MARK: - 工厂与迁移

    static func empty() -> MultiTrackTimeline {
        MultiTrackTimeline(
            assets: [],
            tracks: [TimelineTrack(id: UUID(), kind: .mainVideo, name: "V1")]
        )
    }

    static func fromSingleVideo(project: VideoProject, videoURL: URL, bookmark: Data?) -> MultiTrackTimeline {
        let assetID = UUID()
        let dur = max(0.1, project.duration)
        let asset = MediaAssetRef(
            id: assetID,
            displayName: project.title,
            filePath: videoURL.path,
            bookmarkData: bookmark,
            duration: dur,
            hasVideo: true,
            hasAudio: true,
            naturalWidth: nil,
            naturalHeight: nil,
            isAudioOnly: false
        )
        var cursor = 0.0
        let clips = project.clips.map { seg -> TimelineClip in
            let safeStart = max(0, min(seg.srcStart, dur - TimelineClip.minDuration))
            let safeEnd = max(safeStart + TimelineClip.minDuration, min(seg.srcEnd, dur))
            let clip = TimelineClip(
                id: seg.id,
                assetID: assetID,
                timelineStart: cursor,
                srcStart: safeStart,
                srcEnd: safeEnd,
                markedDelete: seg.markedDelete,
                volume: 1.0,
                isMuted: false,
                tag: seg.tag
            )
            cursor += clip.duration
            return clip
        }
        let main = TimelineTrack(id: UUID(), kind: .mainVideo, name: "V1", clips: clips)
        return MultiTrackTimeline(assets: [asset], tracks: [main])
    }

    // MARK: - 轨道与素材管理

    @discardableResult
    mutating func ensureAsset(_ asset: MediaAssetRef) -> UUID {
        let normalized = URL(fileURLWithPath: asset.filePath).standardizedFileURL.path
        if let idx = assets.firstIndex(where: { URL(fileURLWithPath: $0.filePath).standardizedFileURL.path == normalized }) {
            // 补充缺失的元信息或书签
            if assets[idx].bookmarkData == nil { assets[idx].bookmarkData = asset.bookmarkData }
            if assets[idx].naturalWidth == nil { assets[idx].naturalWidth = asset.naturalWidth }
            if assets[idx].naturalHeight == nil { assets[idx].naturalHeight = asset.naturalHeight }
            if assets[idx].duration < asset.duration { assets[idx].duration = asset.duration }
            return assets[idx].id
        }
        assets.append(asset)
        return asset.id
    }

    mutating func ensureMainVideoTrack() -> Int {
        if let idx = mainVideoTrackIndex { return idx }
        let main = TimelineTrack(id: UUID(), kind: .mainVideo, name: "V1")
        tracks.insert(main, at: 0)
        return 0
    }

    mutating func repackMainTrack() {
        guard let idx = mainVideoTrackIndex else { return }
        var cursor = 0.0
        for i in tracks[idx].clips.indices {
            tracks[idx].clips[i].timelineStart = cursor
            cursor += tracks[idx].clips[i].duration
        }
    }

    private mutating func normalizeTrackOrder() {
        let mains = tracks.filter { $0.kind == .mainVideo }
        let overlays = tracks.filter { $0.kind == .overlayVideo }
        let audios = tracks.filter { $0.kind == .audio }
        tracks = mains + overlays + audios
    }

    @discardableResult
    mutating func appendVideoToMainTrack(asset: MediaAssetRef, srcStart: Double? = nil, srcEnd: Double? = nil) -> TimelineClip {
        let assetID = ensureAsset(asset)
        let mainIdx = ensureMainVideoTrack()
        let start = max(0, srcStart ?? 0)
        let end = max(start + TimelineClip.minDuration, min(asset.duration, srcEnd ?? asset.duration))
        let clip = TimelineClip(
            id: TimelineClip.newID(),
            assetID: assetID,
            timelineStart: 0,
            srcStart: start,
            srcEnd: end
        )
        tracks[mainIdx].clips.append(clip)
        repackMainTrack()
        return tracks[mainIdx].clips.last!
    }

    @discardableResult
    mutating func addOverlayVideoTrack() -> TimelineTrack {
        let nextIndex = overlayVideoTracks.count + 2
        let track = TimelineTrack(id: UUID(), kind: .overlayVideo, name: "V\(nextIndex)")
        if let lastVideoIdx = tracks.lastIndex(where: { $0.kind == .mainVideo || $0.kind == .overlayVideo }) {
            tracks.insert(track, at: lastVideoIdx + 1)
        } else {
            tracks.insert(track, at: 0)
        }
        normalizeTrackOrder()
        return track
    }

    @discardableResult
    mutating func addAudioTrack() -> TimelineTrack {
        let nextIndex = audioTracks.count + 1
        let track = TimelineTrack(id: UUID(), kind: .audio, name: "A\(nextIndex)")
        tracks.append(track)
        normalizeTrackOrder()
        return track
    }

    @discardableResult
    mutating func removeTrack(_ trackID: UUID) -> Bool {
        guard let idx = tracks.firstIndex(where: { $0.id == trackID }),
              tracks[idx].kind != .mainVideo else {
            return false
        }
        tracks.remove(at: idx)
        renumberTrackNames()
        return true
    }

    private mutating func renumberTrackNames() {
        var overlayNum = 2
        var audioNum = 1
        for i in tracks.indices {
            switch tracks[i].kind {
            case .mainVideo:
                tracks[i].name = "V1"
            case .overlayVideo:
                tracks[i].name = "V\(overlayNum)"
                overlayNum += 1
            case .audio:
                tracks[i].name = "A\(audioNum)"
                audioNum += 1
            }
        }
    }

    /// 调整叠加视频轨层级：direction > 0 上移（更靠顶层），direction < 0 下移
    @discardableResult
    mutating func moveOverlayTrack(_ trackID: UUID, direction: Int) -> Bool {
        guard direction != 0 else { return false }
        var overlays = overlayVideoTracks
        guard let idx = overlays.firstIndex(where: { $0.id == trackID }) else { return false }
        let target = idx + (direction > 0 ? 1 : -1)
        guard overlays.indices.contains(target) else { return false }
        overlays.swapAt(idx, target)
        let mains = tracks.filter { $0.kind == .mainVideo }
        let audios = tracks.filter { $0.kind == .audio }
        tracks = mains + overlays + audios
        renumberTrackNames()
        return true
    }

    // MARK: - 片段编辑（插入 / 切割 / 标删 / 删除 / 排序 / 移动 / 裁剪）

    @discardableResult
    mutating func insertClip(asset: MediaAssetRef, onTrack trackID: UUID, at timelineStart: Double) -> TimelineClip? {
        guard let trackIdx = tracks.firstIndex(where: { $0.id == trackID }) else { return nil }
        if tracks[trackIdx].kind == .mainVideo {
            return appendVideoToMainTrack(asset: asset)
        }
        let assetID = ensureAsset(asset)
        let duration = max(TimelineClip.minDuration, asset.duration)
        let safeStart = resolveNonOverlappingStart(
            desiredStart: max(0, timelineStart),
            duration: duration,
            in: tracks[trackIdx].clips,
            excludingClipID: nil
        )
        let clip = TimelineClip(
            id: TimelineClip.newID(),
            assetID: assetID,
            timelineStart: safeStart,
            srcStart: 0,
            srcEnd: duration
        )
        tracks[trackIdx].clips.append(clip)
        tracks[trackIdx].clips.sort { $0.timelineStart < $1.timelineStart }
        return clip
    }

    private func resolveNonOverlappingStart(
        desiredStart: Double,
        duration: Double,
        in clips: [TimelineClip],
        excludingClipID: String?
    ) -> Double {
        let others = clips
            .filter { $0.id != excludingClipID }
            .sorted { $0.timelineStart < $1.timelineStart }
        var candidate = max(0, desiredStart)
        let eps = 0.001
        for other in others {
            if candidate + duration <= other.timelineStart + eps {
                break
            }
            if candidate < other.timelineEnd - eps {
                candidate = other.timelineEnd
            }
        }
        return candidate
    }

    @discardableResult
    mutating func splitClip(trackID: UUID, clipID: String, at timelineTime: Double) -> Bool {
        guard let tIdx = tracks.firstIndex(where: { $0.id == trackID }),
              let cIdx = tracks[tIdx].clips.firstIndex(where: { $0.id == clipID }) else {
            return false
        }
        let clip = tracks[tIdx].clips[cIdx]
        let minEdge = 0.15
        guard timelineTime > clip.timelineStart + minEdge,
              timelineTime < clip.timelineEnd - minEdge else {
            return false
        }
        let offset = timelineTime - clip.timelineStart
        let splitSrc = clip.srcStart + offset

        var left = clip
        left.srcEnd = splitSrc

        var right = clip
        right.id = TimelineClip.newID()
        right.timelineStart = timelineTime
        right.srcStart = splitSrc

        tracks[tIdx].clips.replaceSubrange(cIdx...cIdx, with: [left, right])
        if tracks[tIdx].kind == .mainVideo {
            repackMainTrack()
        }
        return true
    }

    mutating func toggleMarkDelete(trackID: UUID, clipID: String) {
        guard let tIdx = tracks.firstIndex(where: { $0.id == trackID }),
              let cIdx = tracks[tIdx].clips.firstIndex(where: { $0.id == clipID }) else {
            return
        }
        tracks[tIdx].clips[cIdx].markedDelete.toggle()
    }

    @discardableResult
    mutating func deleteClip(trackID: UUID, clipID: String) -> Bool {
        guard let tIdx = tracks.firstIndex(where: { $0.id == trackID }),
              let cIdx = tracks[tIdx].clips.firstIndex(where: { $0.id == clipID }) else {
            return false
        }
        if tracks[tIdx].kind == .mainVideo {
            let otherVideoExists = tracks.contains {
                $0.kind == .overlayVideo && !$0.clips.isEmpty
            }
            guard tracks[tIdx].clips.count > 1 || otherVideoExists else {
                return false
            }
        }
        tracks[tIdx].clips.remove(at: cIdx)
        if tracks[tIdx].kind == .mainVideo {
            repackMainTrack()
        }
        return true
    }

    @discardableResult
    mutating func deleteAllMarkedClips() -> Int {
        var removed = 0
        for tIdx in tracks.indices {
            if tracks[tIdx].kind == .mainVideo {
                let kept = tracks[tIdx].clips.filter { !$0.markedDelete }
                let otherVideoExists = tracks.contains {
                    $0.kind == .overlayVideo && $0.clips.contains(where: { !$0.markedDelete })
                }
                if !kept.isEmpty || otherVideoExists {
                    removed += tracks[tIdx].clips.count - kept.count
                    tracks[tIdx].clips = kept
                } else if tracks[tIdx].clips.count > 1 {
                    // 主轨至少保留第一个片段
                    let first = tracks[tIdx].clips[0]
                    removed += tracks[tIdx].clips.count - 1
                    tracks[tIdx].clips = [first]
                }
            } else {
                let before = tracks[tIdx].clips.count
                tracks[tIdx].clips.removeAll { $0.markedDelete }
                removed += before - tracks[tIdx].clips.count
            }
        }
        repackMainTrack()
        return removed
    }

    @discardableResult
    mutating func moveMainClip(clipID: String, offset: Int) -> Bool {
        guard offset != 0,
              let mainIdx = mainVideoTrackIndex,
              let cIdx = tracks[mainIdx].clips.firstIndex(where: { $0.id == clipID }) else {
            return false
        }
        let target = cIdx + (offset > 0 ? 1 : -1)
        guard tracks[mainIdx].clips.indices.contains(target) else { return false }
        tracks[mainIdx].clips.swapAt(cIdx, target)
        repackMainTrack()
        return true
    }

    @discardableResult
    mutating func moveFreeClip(trackID: UUID, clipID: String, toTimelineStart: Double) -> Bool {
        guard let tIdx = tracks.firstIndex(where: { $0.id == trackID }),
              tracks[tIdx].kind != .mainVideo,
              let cIdx = tracks[tIdx].clips.firstIndex(where: { $0.id == clipID }) else {
            return false
        }
        let clip = tracks[tIdx].clips[cIdx]
        let clamped = max(0, toTimelineStart)
        let candidate = resolveNonOverlappingStart(
            desiredStart: clamped,
            duration: clip.duration,
            in: tracks[tIdx].clips,
            excludingClipID: clipID
        )
        // 若位置与上次相同则不产生多余变更
        if abs(candidate - clip.timelineStart) < 0.001 {
            return false
        }
        tracks[tIdx].clips[cIdx].timelineStart = candidate
        tracks[tIdx].clips.sort { $0.timelineStart < $1.timelineStart }
        return true
    }

    @discardableResult
    mutating func trimClip(trackID: UUID, clipID: String, newSrcStart: Double, newSrcEnd: Double) -> Bool {
        guard let tIdx = tracks.firstIndex(where: { $0.id == trackID }),
              let cIdx = tracks[tIdx].clips.firstIndex(where: { $0.id == clipID }) else {
            return false
        }
        let clip = tracks[tIdx].clips[cIdx]
        let maxDur = asset(for: clip.assetID)?.duration ?? max(clip.srcEnd, newSrcEnd)
        var s = max(0, min(newSrcStart, maxDur - TimelineClip.minDuration))
        var e = max(s + TimelineClip.minDuration, min(newSrcEnd, maxDur))

        if e - s < TimelineClip.minDuration {
            if abs(newSrcStart - clip.srcStart) > abs(newSrcEnd - clip.srcEnd) {
                s = max(0, e - TimelineClip.minDuration)
            } else {
                e = min(maxDur, s + TimelineClip.minDuration)
            }
        }

        if tracks[tIdx].kind == .mainVideo {
            tracks[tIdx].clips[cIdx].srcStart = s
            tracks[tIdx].clips[cIdx].srcEnd = e
            repackMainTrack()
        } else {
            let deltaStart = s - clip.srcStart
            var newTimelineStart = max(0, clip.timelineStart + deltaStart)
            // 防止左侧裁剪向右/向左延伸覆盖前一个片段
            let rightAnchor = clip.timelineEnd
            if abs(deltaStart) > 0.0001 {
                newTimelineStart = max(0, rightAnchor - (e - s))
            }
            let prevEnd = tracks[tIdx].clips
                .enumerated()
                .filter { $0.offset != cIdx && $0.element.timelineEnd <= clip.timelineStart + 0.005 }
                .map(\.element.timelineEnd)
                .max() ?? 0
            let nextStart = tracks[tIdx].clips
                .enumerated()
                .filter { $0.offset != cIdx && $0.element.timelineStart >= clip.timelineEnd - 0.005 }
                .map(\.element.timelineStart)
                .min() ?? .infinity

            if newTimelineStart < prevEnd {
                let shift = prevEnd - newTimelineStart
                newTimelineStart = prevEnd
                s = min(e - TimelineClip.minDuration, s + shift)
            }
            let newTimelineEnd = newTimelineStart + (e - s)
            if newTimelineEnd > nextStart {
                let trimRight = newTimelineEnd - nextStart
                e = max(s + TimelineClip.minDuration, e - trimRight)
            }
            tracks[tIdx].clips[cIdx].timelineStart = newTimelineStart
            tracks[tIdx].clips[cIdx].srcStart = s
            tracks[tIdx].clips[cIdx].srcEnd = e
        }
        return true
    }

    // MARK: - 上层全屏覆盖下层查询 & 导出紧缩

    /// 按叠加视频轨从顶到底、再主视频轨的优先级查找当前时间点显示的视频片段
    func activeVideoClip(at time: Double, skipMarked: Bool) -> (track: TimelineTrack, clip: TimelineClip)? {
        let eps = 0.0005
        let overlaysTopDown = overlayVideoTracks.reversed()
        for track in overlaysTopDown where !track.isHidden {
            if let clip = track.clips.first(where: {
                (!skipMarked || !$0.markedDelete) && time >= $0.timelineStart - eps && time < $0.timelineEnd - eps
            }) {
                return (track, clip)
            }
        }
        if let main = mainVideoTrack, !main.isHidden {
            if let clip = main.clips.first(where: {
                (!skipMarked || !$0.markedDelete) && time >= $0.timelineStart - eps && time < $0.timelineEnd - eps
            }) {
                return (main, clip)
            }
        }
        return nil
    }

    /// 导出前移除所有标删片段：重排主轨并记录主轨删段引起的区间偏移，同步映射叠加轨与音频轨时间点
    func compactedForExport() -> MultiTrackTimeline {
        var result = self
        // 记录被删除的主轨时间区间 [(deletedStart, deletedEnd)]
        var deletedMainRanges: [(Double, Double)] = []
        if let mainIdx = result.mainVideoTrackIndex {
            for clip in result.tracks[mainIdx].clips where clip.markedDelete {
                deletedMainRanges.append((clip.timelineStart, clip.timelineEnd))
            }
            result.tracks[mainIdx].clips.removeAll { $0.markedDelete }
            result.repackMainTrack()
        }

        deletedMainRanges.sort { $0.0 < $1.0 }

        func mapTime(_ t: Double) -> Double {
            var shift = 0.0
            for (s, e) in deletedMainRanges {
                if t >= e {
                    shift += (e - s)
                } else if t > s {
                    shift += (t - s)
                }
            }
            return max(0, t - shift)
        }

        for tIdx in result.tracks.indices where result.tracks[tIdx].kind != .mainVideo {
            result.tracks[tIdx].clips.removeAll { $0.markedDelete }
            for cIdx in result.tracks[tIdx].clips.indices {
                let oldStart = result.tracks[tIdx].clips[cIdx].timelineStart
                result.tracks[tIdx].clips[cIdx].timelineStart = mapTime(oldStart)
            }
            // 按映射后的顺序防止重叠
            result.tracks[tIdx].clips.sort { $0.timelineStart < $1.timelineStart }
            var prevEnd = 0.0
            for cIdx in result.tracks[tIdx].clips.indices {
                if result.tracks[tIdx].clips[cIdx].timelineStart < prevEnd {
                    result.tracks[tIdx].clips[cIdx].timelineStart = prevEnd
                }
                prevEnd = result.tracks[tIdx].clips[cIdx].timelineEnd
            }
        }
        return result
    }
}

struct MultiTrackHistorySnapshot: Codable, Hashable {
    let timeline: MultiTrackTimeline
    let currentTime: Double
}
