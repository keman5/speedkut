import AVFoundation
import SwiftUI
import Combine

enum MultiTrackAddTarget: Equatable {
    case mainVideo
    case overlayVideo(trackID: UUID?)
    case audio(trackID: UUID?)
}

@MainActor
final class MultiTrackEditorViewModel: ObservableObject {
    static let maxUndoHistory = 100
    let basePxPerSec: Double = 28.0
    let maxZoom: Double = 6.0
    let minZoom: Double = 0.25

    let project: VideoProject
    weak var store: ProjectStore?
    let clock = PlayheadClock()
    let player = AVPlayer()

    @Published var timeline: MultiTrackTimeline
    @Published var isPlaying: Bool = false
    @Published var skipMarked: Bool = true
    @Published var zoom: Double = 1.0
    @Published var fitsTimeline: Bool = false
    @Published var selectedTrackID: UUID?
    @Published var selectedClipID: String?
    @Published var toastMessage: String?
    @Published var showToast: Bool = false
    @Published private(set) var isBuildingComposition: Bool = false
    @Published private(set) var isImportingMedia: Bool = false
    @Published private(set) var videoAspectRatio: CGFloat = 16.0 / 9.0
    @Published private(set) var undoStack: [MultiTrackHistorySnapshot] = []
    @Published private(set) var redoStack: [MultiTrackHistorySnapshot] = []
    @Published private(set) var activeVideoLabel: String = ""

    private var currentComposition: BuiltMultiTrackComposition?
    private var buildTask: Task<Void, Never>?
    private var buildGeneration: UInt64 = 0
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var persistWorkItem: DispatchWorkItem?
    private var toastHideTask: Task<Void, Never>?
    private var isSeeking = false
    private var pendingSeekTime: Double?
    private var isTornDown = false
    private var timelineViewportWidth: Double = 600
    private let haptics = PlatformHaptics()

    init(project: VideoProject, store: ProjectStore) {
        self.project = project
        self.store = store
        if let existing = project.multiTrack {
            self.timeline = existing
        } else {
            let url = store.videoURL(for: project)
            self.timeline = MultiTrackTimeline.fromSingleVideo(
                project: project,
                videoURL: url,
                bookmark: MediaAssetRef.createBookmark(for: url)
            )
        }
        if let firstMain = self.timeline.mainVideoTrack {
            self.selectedTrackID = firstMain.id
            self.selectedClipID = firstMain.clips.first?.id
        }
        setupPlayerObservers()
        rebuildComposition(preservePlayhead: false)
    }

    deinit {
        if let timeObserver {
            player.removeTimeObserver(timeObserver)
        }
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
        buildTask?.cancel()
        persistWorkItem?.cancel()
        toastHideTask?.cancel()
    }

    // MARK: - 派生状态

    var title: String { project.title }
    var totalDuration: Double { timeline.totalDuration }
    var keptDuration: Double { timeline.keptDuration }
    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }
    var markedDeleteCount: Int { timeline.markedDeleteCount }

    var sourceFolderURL: URL? {
        if let folder = store?.selectedFolderURL { return folder }
        if let firstPath = timeline.assets.first?.filePath, !firstPath.isEmpty {
            return URL(fileURLWithPath: firstPath).deletingLastPathComponent()
        }
        return nil
    }

    var effectiveZoom: Double {
        if fitsTimeline {
            let fit = timelineViewportWidth / max(1, totalDuration * basePxPerSec)
            return max(0.05, min(maxZoom, fit))
        }
        return max(minZoom, min(maxZoom, zoom))
    }

    var pxPerSec: Double {
        basePxPerSec * effectiveZoom
    }

    var selectedTrack: TimelineTrack? {
        guard let tid = selectedTrackID else { return nil }
        return timeline.track(for: tid)
    }

    var selectedClip: TimelineClip? {
        guard let tid = selectedTrackID, let cid = selectedClipID else { return nil }
        return timeline.clip(trackID: tid, clipID: cid)
    }

    var isSelectedClipOnMainTrack: Bool {
        selectedTrack?.kind == .mainVideo
    }

    var canMoveSelectedLeft: Bool {
        guard isSelectedClipOnMainTrack,
              let main = timeline.mainVideoTrack,
              let cid = selectedClipID,
              let idx = main.clips.firstIndex(where: { $0.id == cid }) else { return false }
        return idx > 0
    }

    var canMoveSelectedRight: Bool {
        guard isSelectedClipOnMainTrack,
              let main = timeline.mainVideoTrack,
              let cid = selectedClipID,
              let idx = main.clips.firstIndex(where: { $0.id == cid }) else { return false }
        return idx < main.clips.count - 1
    }

    /// UI 展示顺序：顶层叠加视频轨 -> ... -> V2 -> V1 主轨 -> A1 -> ...
    var displayTracks: [TimelineTrack] {
        let overlaysTopDown = Array(timeline.overlayVideoTracks.reversed())
        let main = timeline.mainVideoTrack.map { [$0] } ?? []
        return overlaysTopDown + main + timeline.audioTracks
    }

    func updateViewportWidth(_ width: CGFloat) {
        let w = Double(max(120, width))
        if abs(w - timelineViewportWidth) > 1 {
            timelineViewportWidth = w
        }
    }

    func selectClip(trackID: UUID, clipID: String) {
        selectedTrackID = trackID
        selectedClipID = clipID
        haptics.light()
    }

    func displayName(for clip: TimelineClip) -> String {
        timeline.asset(for: clip.assetID)?.displayName ?? L10n.t("media.default_video_name")
    }

    // MARK: - 生命周期与播放器

    func teardown() {
        guard !isTornDown else { return }
        isTornDown = true
        pause()
        flushPersist()
        buildTask?.cancel()
        buildTask = nil
        if let timeObserver {
            player.removeTimeObserver(timeObserver)
            self.timeObserver = nil
        }
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
        player.replaceCurrentItem(with: nil)
        currentComposition?.stopScopedAccess()
        currentComposition = nil
    }

    private func setupPlayerObservers() {
        let interval = CMTime(value: 1, timescale: 30)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            Task { @MainActor [weak self] in
                guard let self, !self.isTornDown else { return }
                let sec = time.seconds
                guard sec.isFinite else { return }
                if self.isSeeking { return }
                if self.isPlaying && self.skipMarked {
                    if let main = self.timeline.mainVideoTrack,
                       let hit = main.clips.first(where: { $0.markedDelete && sec >= $0.timelineStart && sec < $0.timelineEnd - 0.02 }) {
                        let jumpTo = min(self.totalDuration, hit.timelineEnd)
                        if jumpTo >= self.totalDuration - 0.02 {
                            self.pause()
                            self.clock.set(self.totalDuration)
                        } else {
                            self.seekPlayer(to: jumpTo)
                            self.clock.set(jumpTo)
                        }
                        self.refreshActiveVideoLabel(at: self.clock.currentTime)
                        return
                    }
                }
                self.clock.set(max(0, min(self.totalDuration, sec)))
                self.refreshActiveVideoLabel(at: self.clock.currentTime)
            }
        }

        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: nil,
            queue: .main
        ) { [weak self] note in
            Task { @MainActor [weak self] in
                guard let self, !self.isTornDown else { return }
                guard let item = note.object as? AVPlayerItem, item === self.player.currentItem else { return }
                self.isPlaying = false
                self.clock.set(self.totalDuration)
            }
        }
    }

    private func refreshActiveVideoLabel(at time: Double) {
        if let hit = timeline.activeVideoClip(at: time, skipMarked: skipMarked),
           let asset = timeline.asset(for: hit.clip.assetID) {
            let next = "\(hit.track.name) · \(asset.displayName)"
            if activeVideoLabel != next { activeVideoLabel = next }
        } else if !activeVideoLabel.isEmpty {
            activeVideoLabel = ""
        }
    }

    func rebuildComposition(preservePlayhead: Bool = true) {
        guard !isTornDown else { return }
        buildTask?.cancel()
        buildGeneration &+= 1
        let gen = buildGeneration
        let snapshot = timeline
        let targetTime = preservePlayhead ? min(clock.currentTime, snapshot.totalDuration) : 0
        let resumePlaying = preservePlayhead && isPlaying
        isBuildingComposition = true

        buildTask = Task { [weak self] in
            do {
                let built = try await MultiTrackCompositionEngine.build(
                    timeline: snapshot,
                    forExport: false
                )
                guard !Task.isCancelled else {
                    built.stopScopedAccess()
                    return
                }
                await MainActor.run { [weak self] in
                    guard let self, !self.isTornDown, self.buildGeneration == gen else {
                        built.stopScopedAccess()
                        return
                    }
                    let oldComp = self.currentComposition
                    self.currentComposition = built
                    let item = AVPlayerItem(asset: built.composition)
                    item.videoComposition = built.videoComposition
                    item.audioMix = built.audioMix
                    self.player.replaceCurrentItem(with: item)
                    oldComp?.stopScopedAccess()

                    if built.renderSize.width > 0 && built.renderSize.height > 0 {
                        self.videoAspectRatio = built.renderSize.width / built.renderSize.height
                    }
                    self.isBuildingComposition = false
                    self.clock.set(max(0, min(built.duration, targetTime)))
                    self.refreshActiveVideoLabel(at: self.clock.currentTime)
                    let cm = CMTime(seconds: self.clock.currentTime, preferredTimescale: 600)
                    self.player.seek(to: cm, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
                        Task { @MainActor [weak self] in
                            guard let self, !self.isTornDown, self.buildGeneration == gen else { return }
                            if resumePlaying {
                                self.player.play()
                            }
                        }
                    }
                }
            } catch {
                await MainActor.run { [weak self] in
                    guard let self, self.buildGeneration == gen else { return }
                    self.isBuildingComposition = false
                }
            }
        }
    }

    // MARK: - 播放与搓轨

    func togglePlay() {
        if isPlaying {
            pause()
        } else {
            play()
        }
    }

    func play() {
        guard !isTornDown else { return }
        if clock.currentTime >= totalDuration - 0.05 {
            clock.set(0)
            seekPlayer(to: 0)
        }
        isPlaying = true
        player.play()
    }

    func pause() {
        isPlaying = false
        player.pause()
    }

    func seek(to time: Double, pauseFirst: Bool = true) {
        if pauseFirst && isPlaying { pause() }
        let clamped = max(0, min(totalDuration, time))
        clock.set(clamped)
        refreshActiveVideoLabel(at: clamped)
        seekPlayer(to: clamped)
    }

    func step(by delta: Double) {
        seek(to: clock.currentTime + delta, pauseFirst: true)
    }

    private func seekPlayer(to seconds: Double) {
        if isSeeking {
            pendingSeekTime = seconds
            return
        }
        isSeeking = true
        let cm = CMTime(seconds: max(0, seconds), preferredTimescale: 600)
        player.seek(to: cm, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isSeeking = false
                if let next = self.pendingSeekTime {
                    self.pendingSeekTime = nil
                    self.seekPlayer(to: next)
                }
            }
        }
    }

    func setSkipMode(_ skip: Bool) {
        skipMarked = skip
        refreshActiveVideoLabel(at: clock.currentTime)
        toast(L10n.t(skip ? "toast.mode.skip" : "toast.mode.raw"))
    }

    func adjustZoom(by factor: Double) {
        fitsTimeline = false
        zoom = max(minZoom, min(maxZoom, zoom * factor))
    }

    func toggleFitTimeline() {
        fitsTimeline.toggle()
    }

    // MARK: - 撤销 / 重做与持久化

    private func pushHistory() {
        undoStack.append(MultiTrackHistorySnapshot(timeline: timeline, currentTime: clock.currentTime))
        if undoStack.count > Self.maxUndoHistory {
            undoStack.removeFirst(undoStack.count - Self.maxUndoHistory)
        }
        redoStack.removeAll()
    }

    private func commitTimelineChange(rebuild: Bool = true) {
        schedulePersist()
        if rebuild {
            rebuildComposition(preservePlayhead: true)
        }
    }

    func undo() {
        guard let snap = undoStack.popLast() else { return }
        redoStack.append(MultiTrackHistorySnapshot(timeline: timeline, currentTime: clock.currentTime))
        timeline = snap.timeline
        clock.set(min(snap.currentTime, timeline.totalDuration))
        sanitizeSelection()
        commitTimelineChange(rebuild: true)
        toast(L10n.t("toast.undo"))
    }

    func redo() {
        guard let snap = redoStack.popLast() else { return }
        undoStack.append(MultiTrackHistorySnapshot(timeline: timeline, currentTime: clock.currentTime))
        timeline = snap.timeline
        clock.set(min(snap.currentTime, timeline.totalDuration))
        sanitizeSelection()
        commitTimelineChange(rebuild: true)
        toast(L10n.t("toast.redo"))
    }

    private func sanitizeSelection() {
        if let tid = selectedTrackID, let cid = selectedClipID,
           timeline.clip(trackID: tid, clipID: cid) != nil {
            return
        }
        selectedTrackID = timeline.mainVideoTrack?.id
        selectedClipID = timeline.mainVideoTrack?.clips.first?.id
    }

    private func schedulePersist() {
        persistWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.flushPersist()
        }
        persistWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }

    func flushPersist() {
        persistWorkItem?.cancel()
        persistWorkItem = nil
        store?.updateMultiTrack(projectID: project.id, timeline: timeline)
    }

    // MARK: - 导入媒体与轨道操作

    func addMedia(urls: [URL], target: MultiTrackAddTarget) async {
        guard !urls.isEmpty, !isImportingMedia else { return }
        isImportingMedia = true
        defer { isImportingMedia = false }
        pause()

        var probed: [MediaAssetRef] = []
        for url in urls where url.isFileURL {
            if let ref = await MultiTrackCompositionEngine.probeAsset(url: url, createBookmark: true) {
                probed.append(ref)
            }
        }
        guard !probed.isEmpty else {
            toast(L10n.t("multitrack.toast.import_failed"))
            haptics.notifyWarning()
            return
        }

        pushHistory()
        var insertedCount = 0
        var lastTrackID: UUID?
        var lastClipID: String?
        let insertAt = clock.currentTime

        switch target {
        case .mainVideo:
            let videos = probed.filter(\.hasVideo)
            guard !videos.isEmpty else {
                toast(L10n.t("multitrack.toast.need_video"))
                return
            }
            for ref in videos {
                let clip = timeline.appendVideoToMainTrack(asset: ref)
                lastTrackID = timeline.mainVideoTrack?.id
                lastClipID = clip.id
                insertedCount += 1
            }

        case .overlayVideo(let existingTrackID):
            let videos = probed.filter(\.hasVideo)
            guard !videos.isEmpty else {
                toast(L10n.t("multitrack.toast.need_video"))
                return
            }
            let targetTrackID = existingTrackID ?? timeline.overlayVideoTracks.last?.id ?? timeline.addOverlayVideoTrack().id
            var cursor = insertAt
            for ref in videos {
                if let clip = timeline.insertClip(asset: ref, onTrack: targetTrackID, at: cursor) {
                    lastTrackID = targetTrackID
                    lastClipID = clip.id
                    cursor = clip.timelineEnd
                    insertedCount += 1
                }
            }

        case .audio(let existingTrackID):
            let audioCapable = probed.filter(\.hasAudio)
            guard !audioCapable.isEmpty else {
                toast(L10n.t("multitrack.toast.need_audio"))
                return
            }
            let targetTrackID = existingTrackID ?? timeline.audioTracks.first?.id ?? timeline.addAudioTrack().id
            var cursor = insertAt
            for ref in audioCapable {
                if let clip = timeline.insertClip(asset: ref, onTrack: targetTrackID, at: cursor) {
                    lastTrackID = targetTrackID
                    lastClipID = clip.id
                    cursor = clip.timelineEnd
                    insertedCount += 1
                }
            }
        }

        if insertedCount > 0 {
            if let lastTrackID, let lastClipID {
                selectedTrackID = lastTrackID
                selectedClipID = lastClipID
            }
            commitTimelineChange(rebuild: true)
            haptics.notifySuccess()
            toast(L10n.f("multitrack.toast.added_media", insertedCount))
        }
    }

    func addOverlayVideoTrack() {
        pushHistory()
        let track = timeline.addOverlayVideoTrack()
        selectedTrackID = track.id
        selectedClipID = nil
        commitTimelineChange(rebuild: false)
        toast(L10n.f("multitrack.toast.track_added", track.name))
    }

    func addAudioTrack() {
        pushHistory()
        let track = timeline.addAudioTrack()
        selectedTrackID = track.id
        selectedClipID = nil
        commitTimelineChange(rebuild: false)
        toast(L10n.f("multitrack.toast.track_added", track.name))
    }

    func removeTrack(_ trackID: UUID) {
        guard timeline.track(for: trackID)?.kind != .mainVideo else { return }
        pushHistory()
        if timeline.removeTrack(trackID) {
            sanitizeSelection()
            commitTimelineChange(rebuild: true)
            toast(L10n.t("multitrack.toast.track_removed"))
        }
    }

    func toggleTrackMute(_ trackID: UUID) {
        guard let idx = timeline.tracks.firstIndex(where: { $0.id == trackID }) else { return }
        pushHistory()
        timeline.tracks[idx].isMuted.toggle()
        commitTimelineChange(rebuild: true)
    }

    func toggleTrackHidden(_ trackID: UUID) {
        guard let idx = timeline.tracks.firstIndex(where: { $0.id == trackID }),
              timeline.tracks[idx].kind != .audio else { return }
        pushHistory()
        timeline.tracks[idx].isHidden.toggle()
        commitTimelineChange(rebuild: true)
    }

    func setTrackVolume(_ trackID: UUID, volume: Float) {
        guard let idx = timeline.tracks.firstIndex(where: { $0.id == trackID }) else { return }
        let clamped = max(0, min(2.0, volume))
        timeline.tracks[idx].volume = clamped
        commitTimelineChange(rebuild: true)
    }

    func moveOverlayTrack(_ trackID: UUID, direction: Int) {
        pushHistory()
        if timeline.moveOverlayTrack(trackID, direction: direction) {
            commitTimelineChange(rebuild: true)
        }
    }

    // MARK: - 片段编辑动作

    func splitAtPlayhead() {
        let t = clock.currentTime
        var targetTrackID = selectedTrackID
        var targetClipID = selectedClipID

        if let tid = targetTrackID, let cid = targetClipID,
           let clip = timeline.clip(trackID: tid, clipID: cid),
           t > clip.timelineStart + 0.15 && t < clip.timelineEnd - 0.15 {
            // 直接切当前选中的片段
        } else if let hit = timeline.activeVideoClip(at: t, skipMarked: false) {
            targetTrackID = hit.track.id
            targetClipID = hit.clip.id
        } else {
            toast(L10n.t("toast.split.too_close"))
            return
        }

        guard let tid = targetTrackID, let cid = targetClipID else { return }
        pushHistory()
        if timeline.splitClip(trackID: tid, clipID: cid, at: t) {
            commitTimelineChange(rebuild: true)
            haptics.medium()
            toast(L10n.f("toast.split.at", ClipFlowTheme.fmtShort(t)))
        } else {
            undoStack.removeLast()
            toast(L10n.t("toast.split.too_close"))
        }
    }

    func toggleMarkDeleteSelected() {
        guard let tid = selectedTrackID, let cid = selectedClipID else { return }
        pushHistory()
        timeline.toggleMarkDelete(trackID: tid, clipID: cid)
        commitTimelineChange(rebuild: false)
        refreshActiveVideoLabel(at: clock.currentTime)
        haptics.light()
    }

    func deleteSelectedClip() {
        guard let tid = selectedTrackID, let cid = selectedClipID else { return }
        pushHistory()
        if timeline.deleteClip(trackID: tid, clipID: cid) {
            sanitizeSelection()
            clock.set(min(clock.currentTime, totalDuration))
            commitTimelineChange(rebuild: true)
            haptics.notifySuccess()
            toast(L10n.t("multitrack.toast.clip_deleted"))
        } else {
            undoStack.removeLast()
            toast(L10n.t("toast.keep_at_least_one"))
            haptics.notifyWarning()
        }
    }

    func batchDeleteMarked() {
        guard markedDeleteCount > 0 else {
            toast(L10n.t("toast.batch.none_marked"))
            return
        }
        pushHistory()
        let count = timeline.deleteAllMarkedClips()
        sanitizeSelection()
        clock.set(min(clock.currentTime, totalDuration))
        commitTimelineChange(rebuild: true)
        haptics.notifySuccess()
        toast(L10n.f("multitrack.toast.batch_deleted", count))
    }

    func moveSelectedMainClip(offset: Int) {
        guard let cid = selectedClipID else { return }
        pushHistory()
        if timeline.moveMainClip(clipID: cid, offset: offset) {
            commitTimelineChange(rebuild: true)
            haptics.light()
        } else {
            undoStack.removeLast()
        }
    }

    func moveFreeClip(trackID: UUID, clipID: String, toTimelineStart rawStart: Double, snapToPlayhead: Bool = true) {
        var target = max(0, rawStart)
        if snapToPlayhead && abs(target - clock.currentTime) < 0.25 {
            target = clock.currentTime
        }
        if timeline.moveFreeClip(trackID: trackID, clipID: clipID, toTimelineStart: target) {
            commitTimelineChange(rebuild: true)
        }
    }

    func beginInteractiveEdit() {
        pause()
        pushHistory()
    }

    func alignSelectedFreeClipToPlayhead() {
        guard let tid = selectedTrackID, let cid = selectedClipID,
              timeline.track(for: tid)?.kind != .mainVideo else { return }
        pushHistory()
        if timeline.moveFreeClip(trackID: tid, clipID: cid, toTimelineStart: clock.currentTime) {
            commitTimelineChange(rebuild: true)
            haptics.light()
        } else {
            undoStack.removeLast()
        }
    }

    func trimClip(trackID: UUID, clipID: String, newSrcStart: Double, newSrcEnd: Double) {
        if timeline.trimClip(trackID: trackID, clipID: clipID, newSrcStart: newSrcStart, newSrcEnd: newSrcEnd) {
            commitTimelineChange(rebuild: true)
        }
    }

    func toggleSelectedClipMute() {
        guard let tid = selectedTrackID, let cid = selectedClipID,
              let tIdx = timeline.tracks.firstIndex(where: { $0.id == tid }),
              let cIdx = timeline.tracks[tIdx].clips.firstIndex(where: { $0.id == cid }) else { return }
        pushHistory()
        timeline.tracks[tIdx].clips[cIdx].isMuted.toggle()
        commitTimelineChange(rebuild: true)
    }

    func setSelectedClipVolume(_ volume: Float) {
        guard let tid = selectedTrackID, let cid = selectedClipID,
              let tIdx = timeline.tracks.firstIndex(where: { $0.id == tid }),
              let cIdx = timeline.tracks[tIdx].clips.firstIndex(where: { $0.id == cid }) else { return }
        timeline.tracks[tIdx].clips[cIdx].volume = max(0, min(2.0, volume))
        commitTimelineChange(rebuild: true)
    }

    // MARK: - 导出

    func startExport(to destination: ExportDestination, onCloseEditor: () -> Void) {
        guard !isTornDown else { return }
        flushPersist()
        do {
            try ExportManager.shared.enqueueMultiTrack(
                project: project,
                timeline: timeline,
                destination: destination
            )
            haptics.notifySuccess()
            toast(L10n.t("export.toast.queued"))
        } catch {
            haptics.notifyWarning()
            toast(error.localizedDescription)
        }
    }

    // MARK: - Toast

    func toast(_ message: String) {
        toastHideTask?.cancel()
        toastMessage = message
        withAnimation(.easeOut(duration: 0.16)) {
            showToast = true
        }
        toastHideTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_100_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                withAnimation(.easeOut(duration: 0.2)) {
                    self?.showToast = false
                }
            }
        }
    }
}
