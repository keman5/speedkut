import AVFoundation
import QuartzCore
import SwiftUI
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

#if os(iOS)
/// 轻量弱引用桥接，避免 CADisplayLink 强持有 ViewModel 造成循环引用
@MainActor
private final class DisplayLinkProxy: NSObject {
    weak var target: EditorViewModel?

    @objc func onFrame(_ link: CADisplayLink) {
        target?.onDisplayLinkTick(timestamp: link.timestamp)
    }
}
#endif

@MainActor
final class EditorViewModel: ObservableObject {
    // 常量（对齐原型参数）
    let minZoom: Double = 0.5
    let maxZoom: Double = 8.0
    let basePxPerSec: Double = 20.0 // 0.5x=10pt/s, 8.0x=160pt/s

    // 项目与持久化
    let project: VideoProject
    let videoURL: URL
    let sourceFolderURL: URL?
    let cacheDir: URL?
    private let persist: ([ClipSegment]) -> Void
    private let onExportedToFolder: (() -> Void)?
    private let onDeleteOriginal: (() -> Void)?
    private var lastExportedToFolder: Bool = false
    private static let deleteOriginalPrefKey = "speedcut.export.deleteOriginalAfterExport"
    private var persistWorkItem: DispatchWorkItem?
    private var loadWaveTask: Task<Void, Never>?
    private var loadAspectTask: Task<Void, Never>?

    // 独立高频时钟（仅轨道与时间码局部订阅，避免 120Hz 全屏重绘）
    let clock = PlayheadClock()

    // 媒体状态
    let asset: AVURLAsset
    private let scrubAudio: ScrubAudioEngine
    @Published var waveform: [Float] = []
    @Published var videoAspectRatio: CGFloat = 16.0 / 9.0
    @Published var isAnalyzingWave: Bool = false
    let player = AVPlayer()

    // 剪辑状态
    var currentTime: Double {
        get { clock.currentTime }
        set {
            clock.set(newValue)
            syncActiveClipState()
        }
    }

    @Published private(set) var activeClipIndex: Int = 0
    @Published private(set) var activeClipMarkedDelete: Bool = false
    @Published var isPlaying: Bool = false {
        didSet { updateDisplayLinkRunning() }
    }
    @Published var skipMarked: Bool = true
    @Published var zoom: Double = 1.0
    @Published var clips: [ClipSegment] {
        didSet {
            syncActiveClipState()
            schedulePersist()
        }
    }

    // UI 反馈与弹窗状态
    @Published private(set) var markRangeAnchor: Double?
    @Published var toastMessage: String?
    @Published var showToast: Bool = false
    @Published var showZoomHud: Bool = false
    @Published var cutFlashToken: Int = 0
    @Published var showBatchModal: Bool = false
    @Published var isExporting: Bool = false
    @Published var exportProgress: Double = 0
    @Published var exportTitle: String = L10n.t("export.title.running")
    @Published var exportSubtitle: String = L10n.t("export.subtitle.running")
    @Published var exportFinished: Bool = false
    @Published var exportError: String?
    @Published var exportedFileURL: URL?
    @Published private(set) var didDeleteOriginalOnExport: Bool = false
    @Published var deleteOriginalAfterExport: Bool = (UserDefaults.standard.object(forKey: EditorViewModel.deleteOriginalPrefKey) as? Bool) ?? true {
        didSet {
            UserDefaults.standard.set(deleteOriginalAfterExport, forKey: Self.deleteOriginalPrefKey)
        }
    }

    // 撤销 / 重做
    @Published private(set) var undoStack: [HistorySnapshot] = []
    @Published private(set) var redoStack: [HistorySnapshot] = []

    // VSync 帧循环与惯性（平时完全暂停，0 空闲开销）
    #if os(iOS)
    private var displayLink: CADisplayLink?
    private let displayLinkProxy = DisplayLinkProxy()
    #elseif os(macOS)
    private var macFrameTimer: Timer?
    #endif
    private var lastDisplayTimestamp: CFTimeInterval?
    private var inertiaVelocityPx: Double = 0 // 每 1/60s 参考帧的像素速度
    private var capturedCoastingVelocityPx: Double = 0
    private var flywheelStage: Int = 0
    private var flywheelDirection: Double = 0
    private var lastFastFlickTimestamp: CFAbsoluteTime = 0
    private var hasBumpedStageThisSwipe: Bool = false
    private var isCoastingInertia: Bool = false {
        didSet { updateDisplayLinkRunning() }
    }

    // 搓轨与自适应非对称 seek 状态
    private var toastWorkItem: DispatchWorkItem?
    private var zoomHudWorkItem: DispatchWorkItem?
    private var settleWorkItem: DispatchWorkItem?
    private var exportTask: Task<Void, Never>?

    private var lastActualPlayerSec: Double = 0
    private var lastRequestedSeekSec: Double = -1
    private var lastScrubInputSec: Double = 0
    private var lastScrubWallTime: CFAbsoluteTime = 0
    private var emaScrubSpeed: Double = 0 // 视频秒 / 真实秒
    private var isSeekInProgress: Bool = false
    private var chaseTime: CMTime = .invalid
    private var chaseTolBefore: CMTime = .zero
    private var chaseTolAfter: CMTime = .zero
    private var chaseRequiresExact: Bool = false
    private var chaseIsInertia: Bool = false
    private var inertiaSeekDirection: Int = 0
    private var seekGeneration: UInt64 = 0

    // 震动反馈
    private let haptics = PlatformHaptics()

    var isLoadingVideo: Bool {
        isAnalyzingWave
    }

    init(
        project: VideoProject,
        videoURL: URL,
        sourceFolderURL: URL? = nil,
        cacheDir: URL? = nil,
        persist: @escaping ([ClipSegment]) -> Void,
        onExportedToFolder: (() -> Void)? = nil,
        onDeleteOriginal: (() -> Void)? = nil
    ) {
        self.project = project
        self.videoURL = videoURL
        self.sourceFolderURL = sourceFolderURL
        self.cacheDir = cacheDir
        self.persist = persist
        self.onExportedToFolder = onExportedToFolder
        self.onDeleteOriginal = onDeleteOriginal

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

        let sharedAsset = AVURLAsset(
            url: videoURL,
            options: [AVURLAssetPreferPreciseDurationAndTimingKey: false]
        )
        self.asset = sharedAsset
        self.scrubAudio = ScrubAudioEngine(asset: sharedAsset)

        self.player.automaticallyWaitsToMinimizeStalling = false
        self.player.actionAtItemEnd = .pause
        let item = AVPlayerItem(asset: sharedAsset)
        self.player.replaceCurrentItem(with: item)

        self.clock.set(0)
        syncActiveClipState()
        setupDisplayLink()
        loadMedia()
    }

    deinit {
        #if os(iOS)
        displayLink?.invalidate()
        #elseif os(macOS)
        macFrameTimer?.invalidate()
        #endif
        exportTask?.cancel()
        loadWaveTask?.cancel()
        loadAspectTask?.cancel()
    }

    // MARK: - VSync DisplayLink（仅在播放或惯性滑行时激活）

    private func setupDisplayLink() {
        #if os(iOS)
        displayLinkProxy.target = self
        let link = CADisplayLink(target: displayLinkProxy, selector: #selector(DisplayLinkProxy.onFrame(_:)))
        link.isPaused = true
        link.add(to: .main, forMode: .common)
        displayLink = link
        #endif
    }

    private func updateDisplayLinkRunning() {
        let shouldRun = isPlaying || isCoastingInertia
        #if os(iOS)
        if displayLink?.isPaused == shouldRun {
            if shouldRun {
                lastDisplayTimestamp = nil
            }
            displayLink?.isPaused = !shouldRun
        }
        #elseif os(macOS)
        if shouldRun {
            if macFrameTimer == nil {
                lastDisplayTimestamp = nil
                let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        self?.onDisplayLinkTick(timestamp: CACurrentMediaTime())
                    }
                }
                RunLoop.main.add(timer, forMode: .common)
                macFrameTimer = timer
            }
        } else {
            macFrameTimer?.invalidate()
            macFrameTimer = nil
        }
        #endif
    }

    // MARK: - 媒体加载与生命周期

    private func loadMedia() {
        let url = videoURL
        let duration = sourceDuration
        let waveBins = min(2000, max(240, Int(duration * 6)))
        let waveCacheFile = cacheDir?.appendingPathComponent("wave_\(waveBins).json")

        loadAspectTask?.cancel()
        loadAspectTask = Task { [weak self] in
            let ratio = await MediaEngine.loadVideoAspectRatio(for: url)
            guard !Task.isCancelled, let self else { return }
            self.videoAspectRatio = ratio
        }

        // 异步预加载实时搓轨音轨（不阻塞界面）
        Task { [scrubAudio] in
            await scrubAudio.prepare()
        }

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

    private func syncActiveClipState() {
        guard let res = resolve(timelineTime: clock.currentTime) else { return }
        if activeClipIndex != res.index {
            activeClipIndex = res.index
        }
        if activeClipMarkedDelete != res.clip.markedDelete {
            activeClipMarkedDelete = res.clip.markedDelete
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
        guard !didDeleteOriginalOnExport else { return }
        persist(clips)
    }

    func teardown() {
        flushPersist()
        #if os(iOS)
        displayLink?.invalidate()
        displayLink = nil
        #elseif os(macOS)
        macFrameTimer?.invalidate()
        macFrameTimer = nil
        #endif
        settleWorkItem?.cancel()
        settleWorkItem = nil
        loadWaveTask?.cancel()
        loadWaveTask = nil
        loadAspectTask?.cancel()
        loadAspectTask = nil
        exportTask?.cancel()
        exportTask = nil
        isPlaying = false
        isCoastingInertia = false
        markRangeAnchor = nil
        inertiaSeekDirection = 0
        isSeekInProgress = false
        chaseTime = .invalid
        seekGeneration &+= 1
        scrubAudio.teardown()
        player.pause()
        player.replaceCurrentItem(with: nil)
    }

    // MARK: - 计算属性

    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }
    var isMarkingRange: Bool { markRangeAnchor != nil }

    var hasAnyCuts: Bool {
        clips.count > 1 || (clips.first.map {
            $0.srcStart > 0.05 || abs($0.srcEnd - sourceDuration) > 0.1 || $0.markedDelete
        } ?? false)
    }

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
        if zoom < 1.0 { return L10n.t("zoom.overview") }
        if zoom < 2.2 { return L10n.t("zoom.rough") }
        if zoom < 4.5 { return L10n.t("zoom.standard") }
        return L10n.t("zoom.frame")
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
        return L10n.f("clip.default_label", ClipFlowTheme.fmtShort(clip.srcStart), ClipFlowTheme.fmtShort(clip.srcEnd))
    }

    // MARK: - 历史记录

    private func pushHistory() {
        undoStack.append(HistorySnapshot(clips: clips, currentTime: currentTime))
        if undoStack.count > 40 { undoStack.removeFirst() }
        redoStack.removeAll()
    }

    func undo() {
        guard let snap = undoStack.popLast() else { return }
        markRangeAnchor = nil
        redoStack.append(HistorySnapshot(clips: clips, currentTime: currentTime))
        clips = snap.clips
        currentTime = min(snap.currentTime, totalDuration)
        seekExactNow()
        haptics.light()
        toast(L10n.t("toast.undo"))
    }

    func redo() {
        guard let snap = redoStack.popLast() else { return }
        markRangeAnchor = nil
        undoStack.append(HistorySnapshot(clips: clips, currentTime: currentTime))
        clips = snap.clips
        currentTime = min(snap.currentTime, totalDuration)
        seekExactNow()
        haptics.light()
        toast(L10n.t("toast.redo"))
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
        InteractionGate.shared.markActive()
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

    // MARK: - 播放与搓轨（以 AVPlayer 时钟驱动，搓轨时同步通过 ScrubAudioEngine 输出音频）

    func togglePlay() {
        InteractionGate.shared.markActive(duration: 0.5)
        settleWorkItem?.cancel()
        scrubAudio.stop()
        inertiaVelocityPx = 0
        if isPlaying {
            pause()
            haptics.light()
            return
        }

        if currentTime >= totalDuration - 0.05 {
            currentTime = 0
        }

        if skipMarked, let cur = currentResolution, cur.clip.markedDelete {
            if let nextIdx = nextPlayableIndex(after: cur.index) {
                currentTime = timelineStart(forClipAt: nextIdx) + 0.001
            } else {
                toast(L10n.t("toast.no_playable_clips"))
                haptics.notifyWarning()
                return
            }
        }

        player.isMuted = false
        scrubAudio.stop()
        isCoastingInertia = false
        isPlaying = true
        seekExactNow()
        player.play()
        haptics.light()
    }

    func pause() {
        inertiaSeekDirection = 0
        scrubAudio.stop()
        if isPlaying {
            isPlaying = false
            player.pause()
            let ps = player.currentTime().seconds
            if ps.isFinite {
                lastActualPlayerSec = ps
            }
        }
    }

    func step(by delta: Double) {
        InteractionGate.shared.markActive()
        settleWorkItem?.cancel()
        if isPlaying { pause() }
        scrubAudio.stop()
        inertiaVelocityPx = 0
        isCoastingInertia = false
        inertiaSeekDirection = 0
        currentTime = max(0, min(totalDuration, currentTime + delta))
        seekExactNow()
        if let srcSec = currentResolution?.srcTime {
            scrubAudio.playSingleGrain(at: srcSec)
        }
        haptics.light()
    }

    /// 手指刚触碰轨道：若轨道正在惯性滑行，捕获当前残余速度供同向连续快滑叠加，同时立即刹停画面
    @discardableResult
    func onTrackTouchDown() -> Bool {
        InteractionGate.shared.markActive()
        settleWorkItem?.cancel()
        let now = CFAbsoluteTimeGetCurrent()
        let wasSliding = isCoastingInertia && abs(inertiaVelocityPx) > 2.0
        if wasSliding {
            capturedCoastingVelocityPx = inertiaVelocityPx
        } else if now - lastFastFlickTimestamp > 0.48 {
            capturedCoastingVelocityPx = 0
            flywheelStage = 0
        } else {
            capturedCoastingVelocityPx = 0
        }
        inertiaVelocityPx = 0
        isCoastingInertia = false
        inertiaSeekDirection = 0
        return wasSliding
    }

    /// 滑行中轻点轨道刹车并精确落帧（不误触发片段标删）
    func brakeAndSettle() {
        settleWorkItem?.cancel()
        scrubAudio.scheduleStop()
        capturedCoastingVelocityPx = 0
        inertiaVelocityPx = 0
        isCoastingInertia = false
        inertiaSeekDirection = 0
        flywheelStage = 0
        flywheelDirection = 0
        requestExactSettleCoalesced()
    }

    func beginScrub(initialDx: Double) {
        InteractionGate.shared.markActive()
        settleWorkItem?.cancel()
        if isPlaying { pause() }
        hasBumpedStageThisSwipe = false

        let dir: Double = initialDx >= 0 ? 1.0 : -1.0
        if (capturedCoastingVelocityPx * dir) < 0 || (flywheelDirection != 0 && flywheelDirection != dir) {
            // 反向滑动：立即清空原有飞轮动量
            capturedCoastingVelocityPx = 0
            flywheelStage = 0
        }
        flywheelDirection = dir
        emaScrubSpeed = 0
        lastScrubWallTime = CFAbsoluteTimeGetCurrent()
        lastScrubInputSec = currentResolution?.srcTime ?? 0
    }

    func scrubStep(
        deltaDx: Double,
        dt: Double,
        fingerPtsPerSec: Double,
        trackW: Double,
        total: Double
    ) {
        InteractionGate.shared.markActive()
        if isPlaying { pause() }
        inertiaVelocityPx = 0
        isCoastingInertia = false
        inertiaSeekDirection = 0

        let stepDir: Double = deltaDx >= 0 ? 1.0 : -1.0
        if abs(deltaDx) >= 1.2 && flywheelDirection != 0 && stepDir != flywheelDirection {
            // 拖动中途折返：重置加速档位，回到 1:1 精细控制
            capturedCoastingVelocityPx = 0
            flywheelStage = 0
            flywheelDirection = stepDir
            hasBumpedStageThisSwipe = false
        }

        if abs(fingerPtsPerSec) < 110 {
            // 慢速拖动：清空飞轮叠加，保持严格 1:1 像素跟手
            capturedCoastingVelocityPx = 0
            flywheelStage = 0
        }

        var effectiveStepPx = deltaDx
        if abs(fingerPtsPerSec) >= 240 && (abs(capturedCoastingVelocityPx) > 1.5 || flywheelStage > 0) {
            if !hasBumpedStageThisSwipe {
                flywheelStage = min(8, flywheelStage + 1)
                hasBumpedStageThisSwipe = true
            }
            let dragBoost = 1.0 + Double(flywheelStage) * 0.45
            let carryPx = capturedCoastingVelocityPx * (dt * 60.0)
            effectiveStepPx = carryPx + deltaDx * dragBoost
        }

        currentTime = max(0, min(total, currentTime - (effectiveStepPx / max(1, trackW)) * total))
        seekForScrub()
        if let srcSec = currentResolution?.srcTime {
            scrubAudio.scrub(to: srcSec)
        }
        scheduleFingerHoldSettle()
    }

    func endScrub() {
        settleWorkItem?.cancel()
        // 松手且无惯性滑行时，合并或触发最终精确落帧（不强行打断即将完成的在途帧）
        if !isCoastingInertia {
            scrubAudio.scheduleStop()
            requestExactSettleCoalesced()
        }
    }

    /// 松手惯性：同向连续快滑在原有滑行速度基础上累加并逐档放大，反向或慢速松手则重新起算/停稳
    func applyInertia(releasePtsPerSec: Double) {
        let now = CFAbsoluteTimeGetCurrent()
        let absSpeed = abs(releasePtsPerSec)
        guard absSpeed > 90 else {
            capturedCoastingVelocityPx = 0
            inertiaVelocityPx = 0
            isCoastingInertia = false
            flywheelStage = 0
            return
        }

        let dir: Double = releasePtsPerSec >= 0 ? 1.0 : -1.0
        let baseVelPer60Hz = (releasePtsPerSec / 60.0) * 1.05
        let isSameDirCombo = (capturedCoastingVelocityPx * dir > 0 && abs(capturedCoastingVelocityPx) > 1.5)
            || (flywheelDirection == dir && flywheelStage > 0 && (now - lastFastFlickTimestamp) < 0.48)

        if isSameDirCombo && absSpeed >= 240 {
            if !hasBumpedStageThisSwipe {
                flywheelStage = min(8, max(1, flywheelStage + 1))
            }
            let stackGain = 1.0 + Double(flywheelStage) * 0.55
            let stacked = capturedCoastingVelocityPx + baseVelPer60Hz * stackGain
            let maxVel: Double = 1200.0
            inertiaVelocityPx = max(-maxVel, min(maxVel, stacked))
            flywheelDirection = dir
            lastFastFlickTimestamp = now
        } else {
            flywheelDirection = dir
            flywheelStage = absSpeed >= 340 ? 1 : 0
            inertiaVelocityPx = baseVelPer60Hz
            if absSpeed >= 340 {
                lastFastFlickTimestamp = now
            }
        }

        capturedCoastingVelocityPx = 0
        isCoastingInertia = true
    }

    func cancelInertia() {
        settleWorkItem?.cancel()
        capturedCoastingVelocityPx = 0
        inertiaVelocityPx = 0
        isCoastingInertia = false
        inertiaSeekDirection = 0
        flywheelStage = 0
    }

    func setSkipMode(_ skip: Bool) {
        skipMarked = skip
        haptics.light()
        toast(skip ? L10n.t("toast.mode.skip") : L10n.t("toast.mode.raw"))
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

    fileprivate func onDisplayLinkTick(timestamp: CFTimeInterval) {
        let dt: Double
        if let last = lastDisplayTimestamp {
            dt = min(max(1.0 / 240.0, timestamp - last), 0.1)
        } else {
            dt = 1.0 / 60.0
        }
        lastDisplayTimestamp = timestamp

        let total = totalDuration
        let tw = trackWidthPt

        let frames60 = dt * 60.0

        if !isPlaying && abs(inertiaVelocityPx) > 0.22 {
            InteractionGate.shared.markActive()
            let stepPx = inertiaVelocityPx * frames60
            let nextTime = max(0, min(total, currentTime - (stepPx / tw) * total))
            currentTime = nextTime
            // ProMotion 60/120Hz 帧率无关阻尼；连续快滑高档位时采用更低飞轮阻尼以维持长距离高速滑行
            let frictionPer60Hz = flywheelStage >= 2
                ? min(0.982, 0.965 + Double(flywheelStage) * 0.0025)
                : 0.962
            inertiaVelocityPx *= pow(frictionPer60Hz, frames60)
            inertiaSeekDirection = inertiaVelocityPx < 0 ? 1 : -1
            seekForScrub(isInertia: true)
            if let srcSec = currentResolution?.srcTime {
                scrubAudio.scrub(to: srcSec)
            }

            if (nextTime <= 0.0001 && inertiaVelocityPx > 0) || (nextTime >= total - 0.0001 && inertiaVelocityPx < 0) {
                inertiaVelocityPx = 0
                isCoastingInertia = false
                inertiaSeekDirection = 0
                flywheelStage = 0
                scrubAudio.scheduleStop()
                requestExactSettleCoalesced()
            }
            return
        } else if !isPlaying && isCoastingInertia {
            inertiaVelocityPx = 0
            isCoastingInertia = false
            inertiaSeekDirection = 0
            flywheelStage = 0
            scrubAudio.scheduleStop()
            requestExactSettleCoalesced()
            return
        }

        guard isPlaying, let res = currentResolution else { return }
        let clip = clips[res.index]
        let ps = player.currentTime().seconds

        if ps.isFinite && ps >= clip.srcStart - 0.05 && ps <= clip.srcEnd + 0.25 {
            lastActualPlayerSec = ps
            currentTime = res.tlStart + min(clip.duration, max(0, ps - clip.srcStart))
        } else {
            currentTime = min(res.tlEnd, currentTime + dt)
        }

        if (ps.isFinite && ps >= clip.srcEnd - 0.03) || currentTime >= res.tlEnd - 0.005 {
            if let nextIdx = nextPlayableIndex(after: res.index) {
                let nextClip = clips[nextIdx]
                currentTime = timelineStart(forClipAt: nextIdx) + 0.001
                if abs(nextClip.srcStart - clip.srcEnd) > 0.05 {
                    seekExactNow()
                }
            } else {
                pause()
                currentTime = total
            }
        }
    }

    // MARK: - 速度自适应非对称容差 AVPlayer 搓轨（彻底消除 .positiveInfinity 空操作与整段 GOP 重解卡顿）

    /// 计算非对称搓轨容差：
    /// - 惯性减速阶段启用单调方向保护：若上一个 I-frame 已略超前于目标位置，则等待时间轴越过后再发起 seek，彻底杜绝来回乒乓；
    /// - 仅收窄朝向已显示帧的一侧（trailingGuard），绝不压缩前进方向容差，确保快速命中最接近的单帧 I-frame。
    private func computeScrubTolerances(targetSec: Double, isInertia: Bool) -> (tolBefore: Double, tolAfter: Double)? {
        if isInertia {
            if inertiaSeekDirection > 0 && targetSec <= lastActualPlayerSec + 0.08 {
                return nil
            }
            if inertiaSeekDirection < 0 && targetSec >= lastActualPlayerSec - 0.08 {
                return nil
            }
            let dist = abs(targetSec - lastActualPlayerSec)
            let desiredTol: Double
            if emaScrubSpeed >= 22.0 {
                desiredTol = 1.5
            } else if emaScrubSpeed >= 6.0 {
                desiredTol = 1.0
            } else {
                desiredTol = 0.95
            }
            let trailingGuard = max(0.0, dist * 0.85)
            if targetSec >= lastActualPlayerSec {
                return (min(desiredTol, trailingGuard), desiredTol)
            } else {
                return (desiredTol, min(desiredTol, trailingGuard))
            }
        }

        let distFromDisplayed = abs(targetSec - lastActualPlayerSec)
        guard distFromDisplayed >= 0.04 else { return nil }

        let desiredTol: Double
        if emaScrubSpeed >= 22.0 {
            desiredTol = 1.5
        } else if emaScrubSpeed >= 6.0 {
            desiredTol = 0.68
        } else {
            desiredTol = 0.24
        }

        let strictGuard = max(0.0, distFromDisplayed * 0.46)
        if targetSec >= lastActualPlayerSec {
            return (min(desiredTol, strictGuard), min(desiredTol, max(strictGuard, distFromDisplayed * 0.6)))
        } else {
            return (min(desiredTol * 1.35, max(strictGuard, distFromDisplayed * 0.85)), min(desiredTol, strictGuard))
        }
    }

    private func seekForScrub(isInertia: Bool = false) {
        guard let res = currentResolution else { return }
        let targetSec = res.srcTime
        let now = CFAbsoluteTimeGetCurrent()
        let wallDt = now - lastScrubWallTime
        if wallDt > 0.002 && wallDt < 0.25 {
            let instSpeed = abs(targetSec - lastScrubInputSec) / wallDt
            emaScrubSpeed = emaScrubSpeed * 0.5 + instSpeed * 0.5
        } else if wallDt >= 0.25 {
            emaScrubSpeed = 0.2
        }
        lastScrubInputSec = targetSec
        lastScrubWallTime = now

        // 先始终写入最新目标时间与状态，确保在途帧回调绝不漏掉最新位置
        let targetCM = CMTime(seconds: targetSec, preferredTimescale: 600)
        chaseTime = targetCM
        chaseIsInertia = isInertia

        // 极慢速精细搓轨（仅手指直接拖动且 < 1.0x 视频速率）：直接采用 .zero 精确逐帧跟随；
        // 惯性减速阶段绝不切入 .zero 逐帧 GOP 解码，避免松手减速时明显卡顿
        if !isInertia && emaScrubSpeed < 1.0 {
            chaseTolBefore = .zero
            chaseTolAfter = .zero
            chaseRequiresExact = true
            guard abs(targetSec - lastRequestedSeekSec) >= 0.006 else { return }
            if !isSeekInProgress {
                performSeek(to: targetCM, tolBefore: .zero, tolAfter: .zero, exact: true)
            }
            return
        }

        chaseRequiresExact = false
        guard let tols = computeScrubTolerances(targetSec: targetSec, isInertia: isInertia) else {
            return
        }

        chaseTolBefore = CMTime(seconds: tols.tolBefore, preferredTimescale: 600)
        chaseTolAfter = CMTime(seconds: tols.tolAfter, preferredTimescale: 600)

        if !isSeekInProgress {
            performSeek(
                to: targetCM,
                tolBefore: chaseTolBefore,
                tolAfter: chaseTolAfter,
                exact: false
            )
        }
    }

    /// 手指按住停稳 140ms 或松手时：清空飞轮残余速度并在在途帧完成后补齐精确帧
    private func scheduleFingerHoldSettle() {
        settleWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.isPlaying, !self.isCoastingInertia else { return }
            self.capturedCoastingVelocityPx = 0
            self.flywheelStage = 0
            self.requestExactSettleCoalesced()
        }
        settleWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14, execute: work)
    }

    private func requestExactSettleCoalesced() {
        guard let res = currentResolution else { return }
        let target = CMTime(seconds: res.srcTime, preferredTimescale: 600)
        chaseTime = target
        chaseTolBefore = .zero
        chaseTolAfter = .zero
        chaseRequiresExact = true
        if !isSeekInProgress {
            performSeek(to: target, tolBefore: .zero, tolAfter: .zero, exact: true)
        }
    }

    /// 显式离散动作（点击播放、±0.1s 微调、撤销/重做、片段跳转）：立即取消旧请求并精确落帧
    private func seekExactNow() {
        guard let res = currentResolution else { return }
        let target = CMTime(seconds: res.srcTime, preferredTimescale: 600)
        chaseTime = target
        chaseTolBefore = .zero
        chaseTolAfter = .zero
        chaseRequiresExact = true

        seekGeneration &+= 1
        player.currentItem?.cancelPendingSeeks()
        isSeekInProgress = false
        performSeek(to: target, tolBefore: .zero, tolAfter: .zero, exact: true)
    }

    private func performSeek(
        to time: CMTime,
        tolBefore: CMTime,
        tolAfter: CMTime,
        exact: Bool
    ) {
        isSeekInProgress = true
        seekGeneration &+= 1
        let gen = seekGeneration
        let requestedSec = time.seconds
        let requestedExact = exact
        lastRequestedSeekSec = requestedSec

        player.seek(to: time, toleranceBefore: tolBefore, toleranceAfter: tolAfter) { [weak self] finished in
            DispatchQueue.main.async { [weak self] in
                guard let self, gen == self.seekGeneration else { return }
                if finished {
                    let ps = self.player.currentTime().seconds
                    self.lastActualPlayerSec = ps.isFinite ? ps : requestedSec
                }
                guard self.chaseTime.isValid else {
                    self.isSeekInProgress = false
                    return
                }
                let nextSec = self.chaseTime.seconds
                if self.chaseRequiresExact {
                    if abs(nextSec - self.lastActualPlayerSec) > 0.008 || !requestedExact {
                        self.performSeek(
                            to: self.chaseTime,
                            tolBefore: .zero,
                            tolAfter: .zero,
                            exact: true
                        )
                    } else {
                        self.isSeekInProgress = false
                    }
                } else if self.chaseIsInertia {
                    // 使用最新的 lastActualPlayerSec 重新计算方向保护与非对称容差，避免陈旧容差导致反向回跳乒乓
                    if let tols = self.computeScrubTolerances(targetSec: nextSec, isInertia: true) {
                        self.performSeek(
                            to: self.chaseTime,
                            tolBefore: CMTime(seconds: tols.tolBefore, preferredTimescale: 600),
                            tolAfter: CMTime(seconds: tols.tolAfter, preferredTimescale: 600),
                            exact: false
                        )
                    } else {
                        self.isSeekInProgress = false
                    }
                } else {
                    let movedEnough = abs(nextSec - requestedSec) >= 0.005
                        && abs(nextSec - self.lastActualPlayerSec) > 0.02
                    if movedEnough {
                        self.performSeek(
                            to: self.chaseTime,
                            tolBefore: self.chaseTolBefore,
                            tolAfter: self.chaseTolAfter,
                            exact: false
                        )
                    } else {
                        self.isSeekInProgress = false
                    }
                }
            }
        }
    }

    // MARK: - 核心剪辑操作

    enum MarkSide {
        case left
        case right
    }

    /// 一键区间标删：
    /// - 首次点击：记录当前播放头位置为起点，滑动轨道时实时高亮待删区间
    /// - 再次点击：自动将 [起点, 终点] 区间切分并标记为待删（支持正反向滑动、跨多段切分、自动合并相邻连续待删段，且一步可撤销）
    func toggleRangeMark() {
        if let anchor = markRangeAnchor {
            markRangeAnchor = nil
            let startTl = max(0, min(anchor, currentTime))
            let endTl = min(totalDuration, max(anchor, currentTime))
            guard endTl - startTl >= 0.15 else {
                haptics.light()
                toast(L10n.t("toast.range.too_short"))
                return
            }
            applyMarkDeleteRange(startTl: startTl, endTl: endTl)
        } else {
            markRangeAnchor = currentTime
            haptics.medium()
            toast(L10n.f("toast.range.started", ClipFlowTheme.fmtShort(currentTime)))
        }
    }

    func cancelRangeMark() {
        guard markRangeAnchor != nil else { return }
        markRangeAnchor = nil
        haptics.light()
        toast(L10n.t("toast.range.cancelled"))
    }

    private func applyMarkDeleteRange(startTl: Double, endTl: Double) {
        let minSliver = 0.15
        var splitClips: [ClipSegment] = []
        var acc = 0.0

        for clip in clips {
            let dur = clip.duration
            let cStart = acc
            let cEnd = acc + dur
            acc = cEnd

            if cEnd <= startTl + 0.001 || cStart >= endTl - 0.001 {
                splitClips.append(clip)
                continue
            }

            let leftDur = max(cStart, startTl) - cStart
            let rightDur = cEnd - min(cEnd, endTl)

            let midStart = ((clip.srcStart + (leftDur < minSliver ? 0 : leftDur)) * 100).rounded() / 100
            let midEnd = ((clip.srcEnd - (rightDur < minSliver ? 0 : rightDur)) * 100).rounded() / 100

            if midStart - clip.srcStart >= minSliver {
                splitClips.append(ClipSegment(
                    id: clip.id,
                    srcStart: clip.srcStart,
                    srcEnd: midStart,
                    markedDelete: clip.markedDelete,
                    tag: ""
                ))
            }

            if midEnd - midStart >= 0.1 {
                splitClips.append(ClipSegment(
                    id: ClipSegment.newID(),
                    srcStart: midStart,
                    srcEnd: midEnd,
                    markedDelete: true,
                    tag: ""
                ))
            }

            if clip.srcEnd - midEnd >= minSliver {
                splitClips.append(ClipSegment(
                    id: ClipSegment.newID(),
                    srcStart: midEnd,
                    srcEnd: clip.srcEnd,
                    markedDelete: clip.markedDelete,
                    tag: ""
                ))
            }
        }

        // 合并相邻连续的「已标记删除」片段
        var merged: [ClipSegment] = []
        for seg in splitClips {
            if var last = merged.last,
               last.markedDelete && seg.markedDelete && abs(last.srcEnd - seg.srcStart) < 0.05 {
                last.srcEnd = seg.srcEnd
                last.tag = ""
                merged[merged.count - 1] = last
            } else {
                merged.append(seg)
            }
        }

        guard !merged.isEmpty else { return }
        pushHistory()
        clips = merged
        currentTime = min(currentTime, totalDuration)
        cutFlashToken += 1
        haptics.notifySuccess()
        toast(L10n.f("toast.range.marked", ClipFlowTheme.fmtShort(startTl), ClipFlowTheme.fmtShort(endTl), endTl - startTl))
    }

    func splitAtPlayhead(markSide: MarkSide? = nil) {
        markRangeAnchor = nil
        guard let res = currentResolution else { return }
        if res.localOffset < 0.4 || res.duration - res.localOffset < 0.4 {
            toast(L10n.t("toast.split.too_close"))
            haptics.notifyWarning()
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
        haptics.medium()

        if markSide == .left {
            toast(L10n.t("toast.split.left"))
        } else if markSide == .right {
            toast(L10n.t("toast.split.right"))
        } else {
            toast(L10n.f("toast.split.at", ClipFlowTheme.fmtShort(currentTime)))
        }
    }

    func mergeAdjacentClips(at index: Int) {
        guard index >= 0 && index < clips.count - 1 else { return }
        markRangeAnchor = nil
        pushHistory()
        clips[index].srcEnd = clips[index + 1].srcEnd
        clips[index].markedDelete = clips[index].markedDelete && clips[index + 1].markedDelete
        clips[index].tag = ""
        clips.remove(at: index + 1)
        haptics.medium()
        toast(L10n.t("toast.merged"))
    }

    func beginTrimBoundary() {
        pushHistory()
    }

    func trimBoundary(at boundaryIndex: Int, to newSrc: Double) {
        InteractionGate.shared.markActive()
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
        syncActiveClipState()
        haptics.light()
        let msgKey = clips[index].markedDelete ? "toast.clip.marked" : "toast.clip.unmarked"
        toast(L10n.f(msgKey, index + 1))
    }

    func toggleCurrentMarkDelete() {
        guard let res = currentResolution else { return }
        toggleMarkDelete(at: res.index)
    }

    func smartMarkWaste() {
        guard !waveform.isEmpty else {
            toast(L10n.t("toast.wave.analyzing"))
            return
        }
        let duration = sourceDuration
        let silentRanges = MediaEngine.detectSilentRanges(waveform: waveform, duration: duration)
        guard !silentRanges.isEmpty else {
            toast(L10n.t("toast.smart.none"))
            return
        }

        var newClips: [ClipSegment] = []
        var cursor = 0.0
        for (start, end) in silentRanges {
            if start - cursor >= 0.4 {
                newClips.append(ClipSegment(id: ClipSegment.newID(), srcStart: cursor, srcEnd: start, markedDelete: false, tag: L10n.t("clip.tag.keep")))
            }
            if end - start >= 0.4 {
                newClips.append(ClipSegment(id: ClipSegment.newID(), srcStart: start, srcEnd: end, markedDelete: true, tag: L10n.t("clip.tag.silence")))
            }
            cursor = end
        }
        if duration - cursor >= 0.4 {
            newClips.append(ClipSegment(id: ClipSegment.newID(), srcStart: cursor, srcEnd: duration, markedDelete: false, tag: L10n.t("clip.tag.keep")))
        }

        guard !newClips.isEmpty else { return }
        markRangeAnchor = nil
        pushHistory()
        clips = newClips
        currentTime = min(currentTime, totalDuration)
        seekExactNow()
        let saved = newClips.filter { $0.markedDelete }.reduce(0.0) { $0 + $1.duration }
        haptics.notifySuccess()
        toast(L10n.f("toast.smart.done", silentRanges.count, saved))
    }

    func invertAllMarks() {
        pushHistory()
        for i in clips.indices {
            clips[i].markedDelete.toggle()
        }
        syncActiveClipState()
        haptics.light()
        toast(L10n.t("toast.inverted"))
    }

    func clearAllMarks() {
        pushHistory()
        for i in clips.indices {
            clips[i].markedDelete = false
        }
        syncActiveClipState()
        haptics.light()
        toast(L10n.t("toast.cleared"))
    }

    func resetAllCuts() {
        guard hasAnyCuts else {
            toast(L10n.t("toast.reset_cuts.none"))
            return
        }
        let keepSrc = currentResolution?.srcTime ?? 0
        pushHistory()
        clips = [
            ClipSegment(
                id: ClipSegment.newID(),
                srcStart: 0,
                srcEnd: sourceDuration,
                markedDelete: false,
                tag: ""
            )
        ]
        currentTime = min(keepSrc, totalDuration)
        seekExactNow()
        haptics.medium()
        toast(L10n.t("toast.reset_cuts.done"))
    }

    func exportKeptDirect(to destination: ExportDestination) {
        guard keptCount > 0 else {
            toast(L10n.t("toast.keep_at_least_one"))
            return
        }
        showBatchModal = true
        startExport(to: destination)
    }

    func executeBatchDelete() {
        let delClips = clips.filter { $0.markedDelete }
        let keptClips = clips.filter { !$0.markedDelete }
        guard !delClips.isEmpty else {
            toast(L10n.t("toast.batch.none_marked"))
            return
        }
        guard !keptClips.isEmpty else {
            toast(L10n.t("toast.keep_at_least_one"))
            haptics.notifyWarning()
            return
        }
        let delDur = delClips.reduce(0.0) { $0 + $1.duration }
        markRangeAnchor = nil
        pushHistory()
        clips = keptClips
        currentTime = min(currentTime, totalDuration)
        showBatchModal = false
        seekExactNow()
        haptics.notifySuccess()
        toast(L10n.f("toast.batch.deleted", delClips.count, delDur))
    }

    func jumpToClip(at index: Int) {
        guard index >= 0 && index < clips.count else { return }
        let start = timelineStart(forClipAt: index)
        let dur = clips[index].duration
        currentTime = start + min(0.2, dur / 2)
        seekExactNow()
        haptics.light()
        toast(L10n.f("toast.jumped_to_clip", index + 1))
    }

    // MARK: - 导出流程

    func startExport(to destination: ExportDestination) {
        let kept = clips.filter { !$0.markedDelete }
        guard !kept.isEmpty else {
            toast(L10n.t("toast.keep_at_least_one"))
            return
        }

        let isToFolder: Bool
        if case .originalFolder = destination {
            isToFolder = true
        } else {
            isToFolder = false
        }
        lastExportedToFolder = isToFolder

        let shouldDeleteOriginal = deleteOriginalAfterExport
        pause()
        isExporting = true
        exportFinished = false
        exportError = nil
        exportedFileURL = nil
        didDeleteOriginalOnExport = false
        exportProgress = 0
        exportTitle = L10n.t("export.title.running")
        exportSubtitle = L10n.t("export.subtitle.running")

        let url = videoURL
        let baseName = project.originalBaseName ?? project.title
        exportTask?.cancel()
        exportTask = Task {
            do {
                let outURL = try await MediaEngine.shared.exportKeptClips(
                    sourceURL: url,
                    baseFileName: baseName,
                    keptClips: kept,
                    destination: destination
                ) { progress in
                    Task { @MainActor in
                        self.exportProgress = progress
                    }
                }
                exportedFileURL = outURL
                if shouldDeleteOriginal {
                    player.pause()
                    player.replaceCurrentItem(with: nil)
                    didDeleteOriginalOnExport = true
                    onDeleteOriginal?()
                    exportTitle = L10n.t("export.title.done_deleted")
                } else {
                    exportTitle = L10n.t(isToFolder ? "export.title.done_folder" : "export.title.done")
                }
                exportSubtitle = L10n.f("export.subtitle.done", outURL.lastPathComponent, kept.count)
                if isToFolder {
                    onExportedToFolder?()
                }
                exportFinished = true
                haptics.notifySuccess()
            } catch {
                exportError = error.localizedDescription
                exportTitle = L10n.t("export.title.failed")
                exportSubtitle = error.localizedDescription
                exportFinished = true
                haptics.notifyError()
            }
        }
    }

    func finishExportAndClose(onCloseEditor: (() -> Void)? = nil) {
        exportTask?.cancel()
        let wasError = exportError != nil
        let deletedOriginal = didDeleteOriginalOnExport
        isExporting = false
        showBatchModal = false
        if !wasError && deletedOriginal {
            teardown()
            onCloseEditor?()
        } else if !wasError {
            toast(L10n.t(lastExportedToFolder ? "export.toast.done_folder" : "export.toast.done"))
        }
    }

    // MARK: - 横竖屏切换

    func toggleOrientation(currentlyLandscape: Bool) {
        #if os(iOS)
        guard let windowScene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first else { return }

        let target: UIInterfaceOrientationMask = currentlyLandscape ? .portrait : .landscapeRight
        windowScene.requestGeometryUpdate(.iOS(interfaceOrientations: target)) { [weak self] error in
            Task { @MainActor in
                self?.toast(L10n.t("toast.rotate_device"))
                _ = error
            }
        }
        #endif
    }
}
