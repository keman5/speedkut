import AVFoundation
import SwiftUI
import UIKit

@MainActor
final class EditorViewModel: ObservableObject {
    // 常量（对齐原型参数）
    let minZoom: Double = 0.5
    let maxZoom: Double = 8.0
    let basePxPerSec: Double = 20.0 // 0.5x=10pt/s, 8.0x=160pt/s

    // 项目与持久化
    let project: VideoProject
    let videoURL: URL
    let cacheDir: URL?
    private let persist: ([ClipSegment]) -> Void
    private var persistWorkItem: DispatchWorkItem?
    private var loadThumbsTask: Task<Void, Never>?
    private var loadWaveTask: Task<Void, Never>?
    private var loadAspectTask: Task<Void, Never>?

    // 媒体状态
    @Published var thumbnails: [Int: UIImage] = [:]
    @Published var waveform: [Float] = []
    @Published var videoAspectRatio: CGFloat = 16.0 / 9.0
    @Published var isAnalyzingThumbs: Bool = false
    @Published var isAnalyzingWave: Bool = false
    let player = AVPlayer()

    // 剪辑状态
    @Published var currentTime: Double = 0
    @Published var isPlaying: Bool = false
    @Published var skipMarked: Bool = true
    @Published var zoom: Double = 2.5
    @Published var clips: [ClipSegment] {
        didSet {
            schedulePersist()
        }
    }

    // UI 反馈与弹窗状态
    @Published var toastMessage: String?
    @Published var showToast: Bool = false
    @Published var showZoomHud: Bool = false
    @Published var cutFlashToken: Int = 0
    @Published var showBatchModal: Bool = false
    @Published var isExporting: Bool = false
    @Published var exportProgress: Double = 0
    @Published var exportTitle: String = "正在导出保留片段..."
    @Published var exportSubtitle: String = "硬件加速无损封装中，请稍候..."
    @Published var exportFinished: Bool = false
    @Published var exportError: String?

    // 撤销 / 重做
    @Published private(set) var undoStack: [HistorySnapshot] = []
    @Published private(set) var redoStack: [HistorySnapshot] = []

    // 内部计时与惯性
    private var inertiaVelocityPx: Double = 0
    private var isCoastingInertia: Bool = false
    private var lastTickDate: Date?
    private var playbackTimer: Timer?
    private var toastWorkItem: DispatchWorkItem?
    private var zoomHudWorkItem: DispatchWorkItem?
    private var exportTask: Task<Void, Never>?
    private var lastSeekedSrcTime: Double = -1
    private var isSeekInProgress: Bool = false
    private var chaseTime: CMTime = .invalid
    private var chaseTolerance: CMTime = .zero
    private var chaseRequiresExact: Bool = false
    private var seekGeneration: UInt64 = 0

    // 震动反馈
    private let lightHaptic = UIImpactFeedbackGenerator(style: .light)
    private let mediumHaptic = UIImpactFeedbackGenerator(style: .medium)
    private let notifyHaptic = UINotificationFeedbackGenerator()

    var isLoadingVideo: Bool {
        isAnalyzingThumbs || isAnalyzingWave
    }

    init(
        project: VideoProject,
        videoURL: URL,
        cacheDir: URL? = nil,
        persist: @escaping ([ClipSegment]) -> Void
    ) {
        self.project = project
        self.videoURL = videoURL
        self.cacheDir = cacheDir
        self.persist = persist

        if project.clips.isEmpty {
            self.clips = [
                ClipSegment(
                    id: ClipSegment.newID(),
                    srcStart: 0,
                    srcEnd: max(0.5, project.duration),
                    markedDelete: false,
                    tag: ""
                )
            ]
        } else {
            self.clips = project.clips
        }

        self.currentTime = 0
        self.player.automaticallyWaitsToMinimizeStalling = false
        self.player.actionAtItemEnd = .pause
        self.player.replaceCurrentItem(with: AVPlayerItem(url: videoURL))

        startRenderLoop()
        loadMedia()
    }

    deinit {
        playbackTimer?.invalidate()
        exportTask?.cancel()
        loadThumbsTask?.cancel()
        loadWaveTask?.cancel()
        loadAspectTask?.cancel()
    }

    // MARK: - 媒体加载与生命周期

    private func loadMedia() {
        let url = videoURL
        let duration = sourceDuration
        // 更精简的缩略图数量，46pt 轨道胶片条同样清晰且解码显著更快
        let thumbCount = min(60, max(16, Int(duration / 3.0)))
        let waveBins = min(2000, max(240, Int(duration * 6)))
        let thumbsCacheDir = cacheDir?.appendingPathComponent("thumbs_\(thumbCount)", isDirectory: true)
        let waveCacheFile = cacheDir?.appendingPathComponent("wave_\(waveBins).json")

        // 1. 立即异步读取真实视频宽高比
        loadAspectTask?.cancel()
        loadAspectTask = Task { [weak self] in
            let ratio = await MediaEngine.loadVideoAspectRatio(for: url)
            guard !Task.isCancelled, let self else { return }
            self.videoAspectRatio = ratio
        }

        // 2. 独立并发任务：关键帧加速 + 分批流式回传缩略图（不阻塞预览播放）
        isAnalyzingThumbs = true
        loadThumbsTask?.cancel()
        let onThumbBatch: @Sendable ([(Int, UIImage)]) -> Void = { [weak self] batch in
            Task { @MainActor in
                guard let self, !Task.isCancelled else { return }
                for (idx, img) in batch {
                    self.thumbnails[idx] = img
                }
            }
        }
        loadThumbsTask = Task.detached(priority: .userInitiated) { [weak self] in
            let _ = await MediaEngine.generateThumbnails(
                for: url,
                duration: duration,
                count: thumbCount,
                cacheDir: thumbsCacheDir,
                onBatch: onThumbBatch
            )
            await MainActor.run { [weak self] in
                self?.isAnalyzingThumbs = false
            }
        }

        // 3. 独立并发任务：4 kHz 单声道高速波形提取（与缩略图完全并行）
        isAnalyzingWave = true
        loadWaveTask?.cancel()
        loadWaveTask = Task.detached(priority: .utility) { [weak self] in
            let wave = await MediaEngine.extractWaveform(
                for: url,
                duration: duration,
                bins: waveBins,
                cacheFile: waveCacheFile
            )
            await MainActor.run { [weak self] in
                guard let self, !Task.isCancelled else { return }
                self.waveform = wave
                self.isAnalyzingWave = false
            }
        }
    }

    private func schedulePersist() {
        persistWorkItem?.cancel()
        let snapshot = clips
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.persist(snapshot)
        }
        persistWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
    }

    func flushPersist() {
        persistWorkItem?.cancel()
        persistWorkItem = nil
        persist(clips)
    }

    func teardown() {
        flushPersist()
        playbackTimer?.invalidate()
        playbackTimer = nil
        loadThumbsTask?.cancel()
        loadThumbsTask = nil
        loadWaveTask?.cancel()
        loadWaveTask = nil
        loadAspectTask?.cancel()
        loadAspectTask = nil
        exportTask?.cancel()
        exportTask = nil
        isPlaying = false
        seekGeneration &+= 1
        isSeekInProgress = false
        chaseTime = .invalid
        player.pause()
        player.replaceCurrentItem(with: nil)
    }

    // MARK: - 计算属性

    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }

    var title: String { project.title }

    var sourceDuration: Double { max(0.5, project.duration) }

    var totalDuration: Double {
        let sum = clips.reduce(0.0) { $0 + $1.duration }
        return max(0.5, sum)
    }

    var pxPerSec: Double { basePxPerSec * zoom }

    var trackWidthPt: Double { max(80, totalDuration * pxPerSec) }

    var markedDeleteCount: Int { clips.filter { $0.markedDelete }.count }

    var keptCount: Int { clips.filter { !$0.markedDelete }.count }

    var keptDuration: Double {
        clips.filter { !$0.markedDelete }.reduce(0.0) { $0 + $1.duration }
    }

    var deletedDuration: Double {
        clips.filter { $0.markedDelete }.reduce(0.0) { $0 + $1.duration }
    }

    var zoomLabel: String {
        if zoom < 1.0 { return "全景总览" }
        if zoom < 2.2 { return "快速粗剪" }
        if zoom < 4.5 { return "标准剪辑" }
        return "精细帧级"
    }

    var currentResolution: TimelineResolution? {
        resolve(timelineTime: currentTime)
    }

    // MARK: - 时间映射

    func resolve(timelineTime: Double) -> TimelineResolution? {
        guard !clips.isEmpty else { return nil }
        let total = totalDuration
        let clamped = max(0, min(total, timelineTime))
        var acc = 0.0
        for (i, clip) in clips.enumerated() {
            let dur = clip.duration
            if clamped <= acc + dur || i == clips.count - 1 {
                let localOffset = max(0, min(dur, clamped - acc))
                return TimelineResolution(
                    clip: clip,
                    index: i,
                    tlStart: acc,
                    tlEnd: acc + dur,
                    duration: dur,
                    localOffset: localOffset,
                    srcTime: clip.srcStart + localOffset
                )
            }
            acc += dur
        }
        return nil
    }

    func timelineStart(forClipAt index: Int) -> Double {
        guard index > 0 else { return 0 }
        var acc = 0.0
        for i in 0..<min(index, clips.count) {
            acc += clips[i].duration
        }
        return acc
    }

    func label(for clip: ClipSegment) -> String {
        if !clip.tag.isEmpty { return clip.tag }
        return "片段 \(ClipFlowTheme.fmtShort(clip.srcStart)) – \(ClipFlowTheme.fmtShort(clip.srcEnd))"
    }

    // MARK: - 历史记录

    private func pushHistory() {
        undoStack.append(HistorySnapshot(clips: clips, currentTime: currentTime))
        if undoStack.count > 40 { undoStack.removeFirst() }
        redoStack.removeAll()
    }

    func undo() {
        guard let snap = undoStack.popLast() else { return }
        redoStack.append(HistorySnapshot(clips: clips, currentTime: currentTime))
        clips = snap.clips
        currentTime = min(snap.currentTime, totalDuration)
        seekPlayerIfNeeded(force: true)
        lightHaptic.impactOccurred()
        toast("已撤销上一步操作")
    }

    func redo() {
        guard let snap = redoStack.popLast() else { return }
        undoStack.append(HistorySnapshot(clips: clips, currentTime: currentTime))
        clips = snap.clips
        currentTime = min(snap.currentTime, totalDuration)
        seekPlayerIfNeeded(force: true)
        lightHaptic.impactOccurred()
        toast("已重做")
    }

    // MARK: - Toast 与 HUD

    func toast(_ message: String) {
        toastWorkItem?.cancel()
        toastMessage = message
        withAnimation(.easeOut(duration: 0.18)) {
            showToast = true
        }
        let item = DispatchWorkItem { [weak self] in
            withAnimation(.easeIn(duration: 0.2)) {
                self?.showToast = false
            }
        }
        toastWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: item)
    }

    func setZoom(_ newZoom: Double, showHud: Bool = false) {
        var clamped = max(minZoom, min(maxZoom, newZoom))
        clamped = (clamped * 20).rounded() / 20
        zoom = clamped
        if showHud {
            zoomHudWorkItem?.cancel()
            withAnimation(.easeOut(duration: 0.15)) {
                showZoomHud = true
            }
            let item = DispatchWorkItem { [weak self] in
                withAnimation(.easeIn(duration: 0.2)) {
                    self?.showZoomHud = false
                }
            }
            zoomHudWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.65, execute: item)
        }
    }

    // MARK: - 播放与搓轨（以 AVPlayer 时钟驱动）

    func togglePlay() {
        inertiaVelocityPx = 0
        if isPlaying {
            pause()
            lightHaptic.impactOccurred()
            return
        }

        if currentTime >= totalDuration - 0.05 {
            currentTime = 0
        }

        if skipMarked, let cur = currentResolution, cur.clip.markedDelete {
            if let nextIdx = nextPlayableIndex(after: cur.index) {
                currentTime = timelineStart(forClipAt: nextIdx) + 0.001
            } else {
                toast("没有可播放的保留片段")
                notifyHaptic.notificationOccurred(.warning)
                return
            }
        }

        isPlaying = true
        lastTickDate = Date()
        seekPlayerIfNeeded(force: true)
        player.play()
        lightHaptic.impactOccurred()
    }

    func pause() {
        if isPlaying {
            isPlaying = false
            player.pause()
        }
    }

    func step(by delta: Double) {
        pause()
        inertiaVelocityPx = 0
        isCoastingInertia = false
        currentTime = max(0, min(totalDuration, currentTime + delta))
        seekPlayerIfNeeded(force: true, exact: true)
        lightHaptic.impactOccurred()
    }

    func scrub(to newTime: Double) {
        pause()
        inertiaVelocityPx = 0
        isCoastingInertia = false
        currentTime = max(0, min(totalDuration, newTime))
        seekPlayerIfNeeded(force: false, exact: false)
    }

    func endScrub() {
        // 若没有触发惯性滑行，立即做一次精确落帧
        if !isCoastingInertia {
            seekPlayerIfNeeded(force: true, exact: true)
        }
    }

    func applyInertia(velocityPxPerFrame: Double) {
        if abs(velocityPxPerFrame) > 2.0 {
            inertiaVelocityPx = velocityPxPerFrame * 0.85
            isCoastingInertia = true
        } else {
            inertiaVelocityPx = 0
            isCoastingInertia = false
        }
    }

    func cancelInertia() {
        inertiaVelocityPx = 0
        isCoastingInertia = false
    }

    func setSkipMode(_ skip: Bool) {
        skipMarked = skip
        lightHaptic.impactOccurred()
        toast(skip ? "跳删预览：自动跳过已标删片段" : "原片预览：完整播放所有片段")
    }

    private func nextPlayableIndex(after index: Int) -> Int? {
        guard index + 1 < clips.count else { return nil }
        for j in (index + 1)..<clips.count {
            if !(skipMarked && clips[j].markedDelete) {
                return j
            }
        }
        return nil
    }

    private func startRenderLoop() {
        playbackTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.tick()
            }
        }
    }

    private func tick() {
        let now = Date()
        let dt = min(lastTickDate.map { now.timeIntervalSince($0) } ?? (1.0 / 60.0), 0.1)
        lastTickDate = now

        let total = totalDuration
        let tw = trackWidthPt

        if !isPlaying && abs(inertiaVelocityPx) > 0.25 {
            currentTime = max(0, min(total, currentTime - (inertiaVelocityPx / tw) * total))
            inertiaVelocityPx *= 0.9
            seekPlayerIfNeeded(force: false, exact: false)
            return
        } else if !isPlaying && isCoastingInertia {
            inertiaVelocityPx = 0
            isCoastingInertia = false
            seekPlayerIfNeeded(force: true, exact: true)
            return
        }

        guard isPlaying, let res = currentResolution else { return }
        let clip = clips[res.index]
        let ps = player.currentTime().seconds

        if ps.isFinite && ps >= clip.srcStart - 0.05 && ps <= clip.srcEnd + 0.25 {
            currentTime = res.tlStart + min(clip.duration, max(0, ps - clip.srcStart))
        } else {
            // seek 后短时间内 player 可能仍上报旧时间，先按 dt 平滑推进
            currentTime = min(res.tlEnd, currentTime + dt)
        }

        if (ps.isFinite && ps >= clip.srcEnd - 0.03) || currentTime >= res.tlEnd - 0.005 {
            if let nextIdx = nextPlayableIndex(after: res.index) {
                let nextClip = clips[nextIdx]
                currentTime = timelineStart(forClipAt: nextIdx) + 0.001
                // 连续片段不触发 seek，保证播放无卡顿
                if abs(nextClip.srcStart - clip.srcEnd) > 0.05 {
                    seekPlayerIfNeeded(force: true)
                }
            } else {
                pause()
                currentTime = total
            }
        }
    }

    /// 使用 Apple 推荐的 chaseTime + isSeekInProgress 合并机制：
    /// - 拖动/惯性滑行时（exact == false）不打断在途解码，并按速度自适应容差（慢速 0.1s，快速 0.5s 对齐关键帧），消除卡顿；
    /// - 停止拖动/微调/播放/跳转时（exact == true）立即取消旧任务并精确落帧。
    private func seekPlayerIfNeeded(force: Bool, exact: Bool = true) {
        guard let res = currentResolution else { return }
        let targetSec = res.srcTime
        let delta = abs(targetSec - lastSeekedSrcTime)
        if !force && delta < 0.04 { return }

        let target = CMTime(seconds: targetSec, preferredTimescale: 600)
        let tolerance: CMTime
        if exact {
            tolerance = .zero
        } else if delta >= 0.35 {
            tolerance = CMTime(seconds: 0.5, preferredTimescale: 600)
        } else {
            tolerance = CMTime(seconds: 0.1, preferredTimescale: 600)
        }

        chaseTime = target
        chaseTolerance = tolerance
        chaseRequiresExact = exact
        lastSeekedSrcTime = targetSec

        if exact {
            seekGeneration &+= 1
            player.currentItem?.cancelPendingSeeks()
            isSeekInProgress = false
            performSeek(to: target, tolerance: .zero, exact: true)
        } else if !isSeekInProgress {
            performSeek(to: target, tolerance: tolerance, exact: false)
        }
    }

    private func performSeek(to time: CMTime, tolerance: CMTime, exact: Bool) {
        isSeekInProgress = true
        seekGeneration &+= 1
        let gen = seekGeneration
        let requestedSec = time.seconds
        let requestedExact = exact

        player.seek(to: time, toleranceBefore: tolerance, toleranceAfter: tolerance) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, gen == self.seekGeneration else { return }
                guard self.chaseTime.isValid else {
                    self.isSeekInProgress = false
                    return
                }
                let needsAnother = abs(self.chaseTime.seconds - requestedSec) > 0.02
                    || (self.chaseRequiresExact && !requestedExact)
                if needsAnother {
                    let nextTime = self.chaseTime
                    let nextTolerance = self.chaseTolerance
                    let nextExact = self.chaseRequiresExact
                    self.performSeek(to: nextTime, tolerance: nextTolerance, exact: nextExact)
                } else {
                    self.isSeekInProgress = false
                }
            }
        }
    }

    // MARK: - 核心剪辑操作

    enum MarkSide {
        case left
        case right
    }

    func splitAtPlayhead(markSide: MarkSide? = nil) {
        guard let res = currentResolution else { return }
        if res.localOffset < 0.4 || res.duration - res.localOffset < 0.4 {
            toast("请将播放头搓离片段边界 0.4s 再切割")
            notifyHaptic.notificationOccurred(.warning)
            return
        }

        pushHistory()
        let splitSrc = (res.srcTime * 100).rounded() / 100
        let orig = res.clip

        let leftClip = ClipSegment(
            id: orig.id,
            srcStart: orig.srcStart,
            srcEnd: splitSrc,
            markedDelete: markSide == .left ? true : orig.markedDelete,
            tag: ""
        )
        let rightClip = ClipSegment(
            id: ClipSegment.newID(),
            srcStart: splitSrc,
            srcEnd: orig.srcEnd,
            markedDelete: markSide == .right ? true : orig.markedDelete,
            tag: ""
        )

        clips.replaceSubrange(res.index...res.index, with: [leftClip, rightClip])
        cutFlashToken += 1
        mediumHaptic.impactOccurred()

        if markSide == .left {
            toast("已切割并标记删除左侧片段")
        } else if markSide == .right {
            toast("已切割并标记删除右侧片段")
        } else {
            toast("已在 \(ClipFlowTheme.fmtShort(currentTime)) 切割")
        }
    }

    func mergeAdjacentClips(at index: Int) {
        guard index >= 0 && index < clips.count - 1 else { return }
        pushHistory()
        clips[index].srcEnd = clips[index + 1].srcEnd
        clips[index].markedDelete = clips[index].markedDelete && clips[index + 1].markedDelete
        clips[index].tag = ""
        clips.remove(at: index + 1)
        mediumHaptic.impactOccurred()
        toast("已合并相邻片段")
    }

    func beginTrimBoundary() {
        pushHistory()
    }

    func trimBoundary(at boundaryIndex: Int, to newSrc: Double) {
        guard boundaryIndex >= 0 && boundaryIndex < clips.count - 1 else { return }
        let left = clips[boundaryIndex]
        let right = clips[boundaryIndex + 1]
        let minSrc = left.srcStart + 0.5
        let maxSrc = right.srcEnd - 0.5
        let clamped = (max(minSrc, min(maxSrc, newSrc)) * 100).rounded() / 100
        clips[boundaryIndex].srcEnd = clamped
        clips[boundaryIndex + 1].srcStart = clamped
    }

    func toggleMarkDelete(at index: Int) {
        guard index >= 0 && index < clips.count else { return }
        pushHistory()
        clips[index].markedDelete.toggle()
        lightHaptic.impactOccurred()
        let suffix = clips[index].markedDelete ? " 已标记删除" : " 已取消标删"
        toast("片段 #\(index + 1)\(suffix)")
    }

    func toggleCurrentMarkDelete() {
        guard let res = currentResolution else { return }
        toggleMarkDelete(at: res.index)
    }

    func smartMarkWaste() {
        guard !waveform.isEmpty else {
            toast("波形分析中，请稍候再试")
            return
        }
        let duration = sourceDuration
        let silentRanges = MediaEngine.detectSilentRanges(waveform: waveform, duration: duration)
        guard !silentRanges.isEmpty else {
            toast("未检测到明显静音停顿片段")
            return
        }

        var newClips: [ClipSegment] = []
        var cursor = 0.0
        for (start, end) in silentRanges {
            if start - cursor >= 0.4 {
                newClips.append(ClipSegment(id: ClipSegment.newID(), srcStart: cursor, srcEnd: start, markedDelete: false, tag: "保留画面"))
            }
            if end - start >= 0.4 {
                newClips.append(ClipSegment(id: ClipSegment.newID(), srcStart: start, srcEnd: end, markedDelete: true, tag: "静音停顿"))
            }
            cursor = end
        }
        if duration - cursor >= 0.4 {
            newClips.append(ClipSegment(id: ClipSegment.newID(), srcStart: cursor, srcEnd: duration, markedDelete: false, tag: "保留画面"))
        }

        guard !newClips.isEmpty else { return }
        pushHistory()
        clips = newClips
        currentTime = min(currentTime, totalDuration)
        seekPlayerIfNeeded(force: true)
        let saved = newClips.filter { $0.markedDelete }.reduce(0.0) { $0 + $1.duration }
        notifyHaptic.notificationOccurred(.success)
        toast("⚡ 已自动切出并标删 \(silentRanges.count) 段静音废片（共 \(String(format: "%.1f", saved))s）")
    }

    func invertAllMarks() {
        pushHistory()
        for i in clips.indices {
            clips[i].markedDelete.toggle()
        }
        lightHaptic.impactOccurred()
        toast("已反选全部片段标记")
    }

    func clearAllMarks() {
        pushHistory()
        for i in clips.indices {
            clips[i].markedDelete = false
        }
        lightHaptic.impactOccurred()
        toast("已清空所有标删标记")
    }

    func executeBatchDelete() {
        let delClips = clips.filter { $0.markedDelete }
        let keptClips = clips.filter { !$0.markedDelete }
        guard !delClips.isEmpty else {
            toast("当前没有已标记删除的片段")
            return
        }
        guard !keptClips.isEmpty else {
            toast("至少需要保留 1 个片段")
            notifyHaptic.notificationOccurred(.warning)
            return
        }
        let delDur = delClips.reduce(0.0) { $0 + $1.duration }
        pushHistory()
        clips = keptClips
        currentTime = min(currentTime, totalDuration)
        showBatchModal = false
        seekPlayerIfNeeded(force: true)
        notifyHaptic.notificationOccurred(.success)
        toast("已批量删除 \(delClips.count) 个片段，节省 \(String(format: "%.1f", delDur))s（可撤销）")
    }

    func jumpToClip(at index: Int) {
        guard index >= 0 && index < clips.count else { return }
        let start = timelineStart(forClipAt: index)
        let dur = clips[index].duration
        currentTime = start + min(0.2, dur / 2)
        seekPlayerIfNeeded(force: true)
        lightHaptic.impactOccurred()
        toast("已跳转至片段 #\(index + 1)")
    }

    // MARK: - 导出流程

    func startExport() {
        let kept = clips.filter { !$0.markedDelete }
        guard !kept.isEmpty else {
            toast("至少需要保留 1 个片段")
            return
        }

        pause()
        isExporting = true
        exportFinished = false
        exportError = nil
        exportProgress = 0
        exportTitle = "正在导出保留片段..."
        exportSubtitle = "硬件加速无损封装中，请稍候..."

        let url = videoURL
        exportTask?.cancel()
        exportTask = Task {
            do {
                _ = try await MediaEngine.shared.exportKeptClips(
                    sourceURL: url,
                    keptClips: kept
                ) { progress in
                    Task { @MainActor in
                        self.exportProgress = progress
                    }
                }
                exportFinished = true
                exportTitle = "导出完成，已保存至相册"
                exportSubtitle = "仅包含未标记删除的 \(kept.count) 个保留片段"
                notifyHaptic.notificationOccurred(.success)
            } catch {
                exportError = error.localizedDescription
                exportTitle = "导出未完成"
                exportSubtitle = error.localizedDescription
                exportFinished = true
                notifyHaptic.notificationOccurred(.error)
            }
        }
    }

    func finishExportAndClose() {
        exportTask?.cancel()
        let wasError = exportError != nil
        isExporting = false
        showBatchModal = false
        if !wasError {
            toast("保留片段已导出至相册")
        }
    }

    // MARK: - 横竖屏切换

    func toggleOrientation(currentlyLandscape: Bool) {
        guard let windowScene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first else { return }

        let target: UIInterfaceOrientationMask = currentlyLandscape ? .portrait : .landscapeRight
        windowScene.requestGeometryUpdate(.iOS(interfaceOrientations: target)) { [weak self] error in
            Task { @MainActor in
                self?.toast("请旋转设备切换横竖屏")
                _ = error
            }
        }
    }
}
