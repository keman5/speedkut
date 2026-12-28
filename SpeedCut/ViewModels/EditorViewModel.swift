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
    private let onExportedToFolder: ((URL, Bool) -> Void)?
    private let onDeleteOriginal: (() -> Void)?
    private let onRestoreOriginal: (() -> Void)?
    private var lastExportedToFolder: Bool = false
    private static let deleteOriginalPrefKey = "speedcut.export.deleteOriginalAfterExport"
    private var persistWorkItem: DispatchWorkItem?
    private var loadWaveTask: Task<Void, Never>?
    private var loadAspectTask: Task<Void, Never>?

    // 独立高频时钟（仅轨道与时间码局部订阅，避免 120Hz 全屏重绘）
    let clock = PlayheadClock()

    // 媒体状态
    let asset: AVURLAsset
    let decodedPreview: DecodedPreview?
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
            if !isTrimmingBoundary {
                schedulePersist()
                schedulePreExport()
            }
        }
    }
    private var isTrimmingBoundary: Bool = false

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
    private var predictedLandingTlTime: Double?
    private var predictedLandingSrcTime: Double?
    private var hasPrewarmedLandingFrame: Bool = false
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
    private enum ScrubSpeedTier {
        case slow
        case medium
        case fast
    }
    private var scrubTier: ScrubSpeedTier = .slow
    private var chaseTime: CMTime = .invalid
    private var chaseTolBefore: CMTime = .zero
    private var chaseTolAfter: CMTime = .zero
    private var chaseRequiresExact: Bool = false
    private var chaseIsInertia: Bool = false
    private var scrubSeekDirection: Int = 0
    private var inertiaSeekDirection: Int = 0
    private var seekGeneration: UInt64 = 0

    // 震动反馈
    private let haptics = PlatformHaptics()
    // 编辑期后台静默预导出调度器（交互时立即让路，绝不影响搓轨与音频）
    private let preExport = PreExportCoordinator()

    var isLoadingVideo: Bool {
        isAnalyzingWave
    }

    init(
        project: VideoProject,
        videoURL: URL,
        source: EditorSource,
        sourceFolderURL: URL? = nil,
        cacheDir: URL? = nil,
        persist: @escaping ([ClipSegment]) -> Void,
        onExportedToFolder: ((URL, Bool) -> Void)? = nil,
        onDeleteOriginal: (() -> Void)? = nil,
        onRestoreOriginal: (() -> Void)? = nil
    ) {
        self.project = project
        self.videoURL = videoURL
        self.sourceFolderURL = sourceFolderURL
        self.cacheDir = cacheDir
        self.persist = persist
        self.onExportedToFolder = onExportedToFolder
        self.onDeleteOriginal = onDeleteOriginal
        self.onRestoreOriginal = onRestoreOriginal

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

        let asset = source.asset
        self.asset = asset
        self.decodedPreview = source.decoder.map { DecodedPreview(decoder: $0) }
        self.scrubAudio = ScrubAudioEngine(
            asset: asset,
            sourceURL: videoURL,
            decodedInfo: source.decoder?.info
        )

        self.player.automaticallyWaitsToMinimizeStalling = false
        self.player.actionAtItemEnd = .pause
        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = 1.0
        self.player.replaceCurrentItem(with: item)

        self.clock.set(0)
        syncActiveClipState()
        setupDisplayLink()
        loadMedia(decodedInfo: source.decoder?.info)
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

    private func loadMedia(decodedInfo: SCMediaInfo?) {
        let url = videoURL
        let duration = sourceDuration
        let waveBins = min(2000, max(240, Int(duration * 6)))
        let waveCacheFile = cacheDir?.appendingPathComponent("wave_\(waveBins).json")

        loadAspectTask?.cancel()
        if let decodedInfo {
            videoAspectRatio = CGFloat(decodedInfo.width) / CGFloat(decodedInfo.height)
        } else {
            loadAspectTask = Task { [weak self] in
                let ratio = await MediaEngine.loadVideoAspectRatio(for: url)
                guard !Task.isCancelled, let self else { return }
                self.videoAspectRatio = ratio
            }
        }

        // 异步预加载实时搓轨音轨（不阻塞界面）
        Task { [scrubAudio] in
            await scrubAudio.prepare()
        }

        isAnalyzingWave = true
        loadWaveTask?.cancel()
        // 使用 .userInitiated 避免 iOS 低电量模式下 .utility 被锁死在极低频能效核导致 10 分钟视频耗时数分钟
        loadWaveTask = Task.detached(priority: .userInitiated) { [weak self] in
            let wave = await MediaEngine.extractWaveform(
                for: url,
                duration: duration,
                bins: waveBins,
                decodedInfo: decodedInfo,
                cacheFile: waveCacheFile
            )
            await MainActor.run { [weak self] in
                guard let self, !Task.isCancelled else { return }
                self.waveform = wave
                self.isAnalyzingWave = false
                self.schedulePreExport()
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
        preExport.teardown()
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
        preExport.suspendForInteraction()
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
        scrubSeekDirection = 0
        inertiaSeekDirection = 0
        currentTime = max(0, min(totalDuration, currentTime + delta))
        seekExactNow()
        if let srcSec = currentResolution?.srcTime {
            scrubAudio.playSingleGrain(at: srcSec)
        }
        haptics.light()
    }

    /// 手指刚触碰轨道：若轨道正在惯性滑行，立即刹停滑行惯性与搓轨音频
    /// （不在 touchesBegan 时立刻发 .zero 精确帧 seek，避免用户紧接着拖动时被整段 GOP 解码卡住；
    ///  若只是轻点刹车未拖动，则由抬手时的 `brakeAndSettle()` 补齐精确落帧）
    @discardableResult
    func onTrackTouchDown() -> Bool {
        InteractionGate.shared.markActive()
        preExport.suspendForInteraction()
        settleWorkItem?.cancel()
        let wasSliding = isCoastingInertia || abs(inertiaVelocityPx) > 0.22
        capturedCoastingVelocityPx = 0
        inertiaVelocityPx = 0
        isCoastingInertia = false
        clearPredictedLanding()
        scrubSeekDirection = 0
        inertiaSeekDirection = 0
        flywheelStage = 0
        flywheelDirection = 0
        if wasSliding {
            scrubAudio.scheduleStop()
        }
        return wasSliding
    }

    /// 滑行中轻点轨道刹车并精确落帧（不误触发片段标删）
    func brakeAndSettle() {
        settleWorkItem?.cancel()
        scrubAudio.scheduleStop()
        capturedCoastingVelocityPx = 0
        inertiaVelocityPx = 0
        isCoastingInertia = false
        clearPredictedLanding()
        scrubSeekDirection = 0
        inertiaSeekDirection = 0
        flywheelStage = 0
        flywheelDirection = 0
        requestExactSettleCoalesced()
    }

    func beginScrub(initialDx: Double) {
        InteractionGate.shared.markActive()
        preExport.suspendForInteraction()
        settleWorkItem?.cancel()
        if isPlaying { pause() }
        hasBumpedStageThisSwipe = false

        let dir: Double = initialDx >= 0 ? 1.0 : -1.0
        scrubSeekDirection = initialDx < 0 ? 1 : (initialDx > 0 ? -1 : 0)
        if (capturedCoastingVelocityPx * dir) < 0 || (flywheelDirection != 0 && flywheelDirection != dir) {
            // 反向滑动：立即清空原有飞轮动量
            capturedCoastingVelocityPx = 0
            flywheelStage = 0
        }
        flywheelDirection = dir
        // 初始速度设为慢速档，保证慢滑首帧即逐帧跟手；快滑时随速度自动平顺升档
        emaScrubSpeed = 0.5
        scrubTier = .slow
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

        if abs(fingerPtsPerSec) < 150 {
            // 慢速拖动：清空飞轮叠加，保持严格 1:1 像素跟手
            capturedCoastingVelocityPx = 0
            flywheelStage = 0
        }

        var effectiveStepPx = deltaDx
        if abs(fingerPtsPerSec) >= 260 && (abs(capturedCoastingVelocityPx) > 1.5 || flywheelStage > 0) {
            if !hasBumpedStageThisSwipe {
                flywheelStage = min(8, flywheelStage + 1)
                hasBumpedStageThisSwipe = true
            }
            let dragBoost = 1.0 + Double(flywheelStage) * 0.45
            let carryPx = capturedCoastingVelocityPx * (dt * 60.0)
            effectiveStepPx = carryPx + deltaDx * dragBoost
        }

        if abs(effectiveStepPx) >= 3.0 {
            scrubSeekDirection = effectiveStepPx < 0 ? 1 : -1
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
        scrubSeekDirection = 0
        // 松手且无惯性滑行时，合并或触发最终精确落帧（不强行打断即将完成的在途帧）
        if !isCoastingInertia {
            scrubAudio.scheduleStop()
            requestExactSettleCoalesced()
            schedulePreExport()
        }
    }

    private func schedulePreExport() {
        preExport.schedule(
            sourceURL: videoURL,
            clips: clips,
            currentSrcTime: currentResolution?.srcTime ?? 0,
            cacheDir: cacheDir,
            isAnalyzingWave: isAnalyzingWave,
            isPlaying: isPlaying
        )
    }

    /// 松手惯性：
    /// - 慢速松手（< 190 pt/s）：零惯性、松手即停，保证精细跟手定位；
    /// - 中速轻滑（190~340 pt/s）：平滑过渡起步惯性（0.78x → 1.0x），保证正常滑动顺畅有惯性；
    /// - 快速甩滑（>= 340 pt/s）及同向连续快滑（>= 260 pt/s）：保留畅快惯性与飞轮逐档叠加。
    func applyInertia(releasePtsPerSec: Double) {
        let now = CFAbsoluteTimeGetCurrent()
        let absSpeed = abs(releasePtsPerSec)
        let inertiaThreshold: Double = 190.0
        let fullInertiaSpeed: Double = 340.0
        let comboMinSpeed: Double = 260.0

        guard absSpeed >= inertiaThreshold else {
            capturedCoastingVelocityPx = 0
            inertiaVelocityPx = 0
            isCoastingInertia = false
            flywheelStage = 0
            return
        }

        let dir: Double = releasePtsPerSec >= 0 ? 1.0 : -1.0
        let ramp = min(1.0, 0.78 + 0.22 * ((absSpeed - inertiaThreshold) / (fullInertiaSpeed - inertiaThreshold)))
        let baseVelPer60Hz = (releasePtsPerSec / 60.0) * 1.08 * ramp
        let isSameDirCombo = (capturedCoastingVelocityPx * dir > 0 && abs(capturedCoastingVelocityPx) > 1.5)
            || (flywheelDirection == dir && flywheelStage > 0 && (now - lastFastFlickTimestamp) < 0.48)

        if isSameDirCombo && absSpeed >= comboMinSpeed {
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
            flywheelStage = absSpeed >= 360 ? 1 : 0
            inertiaVelocityPx = baseVelPer60Hz
            if absSpeed >= 360 {
                lastFastFlickTimestamp = now
            }
        }

        capturedCoastingVelocityPx = 0
        let friction = inertiaFrictionPer60Hz(for: flywheelStage)
        let landingTl = predictInertiaLandingTime(
            from: currentTime,
            velocityPx: inertiaVelocityPx,
            friction: friction
        )
        predictedLandingTlTime = landingTl
        predictedLandingSrcTime = resolve(timelineTime: landingTl)?.srcTime
        hasPrewarmedLandingFrame = false
        isCoastingInertia = true
    }

    private func inertiaFrictionPer60Hz(for stage: Int) -> Double {
        stage >= 2
            ? min(0.982, 0.965 + Double(stage) * 0.0025)
            : 0.962
    }

    /// 等比衰减级数解析解：松手瞬间精确预判惯性最终停稳的时间轴落点
    private func predictInertiaLandingTime(
        from startTime: Double,
        velocityPx: Double,
        friction: Double
    ) -> Double {
        let stopVel = 0.22
        guard abs(velocityPx) > stopVel else { return startTime }
        let sign: Double = velocityPx >= 0 ? 1.0 : -1.0
        let totalDispPx = (velocityPx - sign * stopVel) / max(0.001, 1.0 - friction)
        let total = totalDuration
        let tw = max(1.0, trackWidthPt)
        return max(0, min(total, startTime - (totalDispPx / tw) * total))
    }

    private func clearPredictedLanding() {
        predictedLandingTlTime = nil
        predictedLandingSrcTime = nil
        hasPrewarmedLandingFrame = false
    }

    /// 在惯性减速尾段提前发起落点精确帧预热（不打断在途 seek，停稳时零等待直接命中）
    private func prewarmLandingFrame(at srcSec: Double) {
        let target = CMTime(seconds: srcSec, preferredTimescale: 600)
        chaseTime = target
        chaseTolBefore = .zero
        chaseTolAfter = .zero
        chaseRequiresExact = true
        chaseIsInertia = false
        if !isSeekInProgress {
            performSeek(to: target, tolBefore: .zero, tolAfter: .zero, exact: true)
        }
    }

    func cancelInertia() {
        settleWorkItem?.cancel()
        capturedCoastingVelocityPx = 0
        inertiaVelocityPx = 0
        isCoastingInertia = false
        clearPredictedLanding()
        scrubSeekDirection = 0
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
            let frictionPer60Hz = inertiaFrictionPer60Hz(for: flywheelStage)
            inertiaVelocityPx *= pow(frictionPer60Hz, frames60)
            inertiaSeekDirection = inertiaVelocityPx < 0 ? 1 : -1

            // 预判落点预热：进入最后 ~150-250ms 减速尾段（或短惯性滑行）时，提前解码落点精确帧，停稳即零等待
            if !hasPrewarmedLandingFrame,
               let landTl = predictedLandingTlTime,
               let landSrc = predictedLandingSrcTime,
               (abs(inertiaVelocityPx) <= 2.2 || abs(landTl - nextTime) <= 0.35) {
                hasPrewarmedLandingFrame = true
                prewarmLandingFrame(at: landSrc)
            } else if !hasPrewarmedLandingFrame {
                seekForScrub(isInertia: true)
            }

            if let srcSec = currentResolution?.srcTime {
                scrubAudio.scrub(to: srcSec)
            }

            if (nextTime <= 0.0001 && inertiaVelocityPx > 0) || (nextTime >= total - 0.0001 && inertiaVelocityPx < 0) {
                inertiaVelocityPx = 0
                isCoastingInertia = false
                clearPredictedLanding()
                inertiaSeekDirection = 0
                flywheelStage = 0
                scrubAudio.scheduleStop()
                requestExactSettleCoalesced()
            }
            return
        } else if !isPlaying && isCoastingInertia {
            let wasPrewarmed = hasPrewarmedLandingFrame
            inertiaVelocityPx = 0
            isCoastingInertia = false
            clearPredictedLanding()
            inertiaSeekDirection = 0
            flywheelStage = 0
            scrubAudio.scheduleStop()
            // 若已提前预热并命中落点精确帧（误差 <= 30ms），无需二次 seek，停稳瞬间即刻清晰
            if let curSrc = currentResolution?.srcTime,
               wasPrewarmed,
               abs(curSrc - lastActualPlayerSec) <= 0.03,
               !isSeekInProgress {
                return
            }
            requestExactSettleCoalesced()
            return
        }

        guard isPlaying, let res = currentResolution else { return }
        let clip = clips[res.index]
        let ps = player.currentTime().seconds

        if ps.isFinite && ps >= clip.srcStart - 0.05 && ps <= clip.srcEnd + 0.25 {
            decodedPreview?.show(ps)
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

    // MARK: - 单在途分档 Scrubber（绝不中途打断在途解码，按素材速度平滑分档 + 停手补精确帧）

    /// 带滞回缓冲的速度分档，避免在临界速度附近来回抖动切档：
    /// - 慢档（< 1.0×，退出 1.3×）：逐帧精确（.zero）
    /// - 中档（1.0×–8.0×）：随速度平滑放宽容差 0.08s–0.50s
    /// - 快档（>= 8.0× 或惯性滑行，退出 < 6.0×）：关键帧友好容差，追求高帧率连续追帧
    private func updateScrubTier(speed: Double, isInertia: Bool) -> ScrubSpeedTier {
        if isInertia {
            scrubTier = .fast
            return .fast
        }
        switch scrubTier {
        case .slow:
            if speed >= 8.0 {
                scrubTier = .fast
            } else if speed >= 1.3 {
                scrubTier = .medium
            }
        case .medium:
            if speed >= 8.0 {
                scrubTier = .fast
            } else if speed < 0.9 {
                scrubTier = .slow
            }
        case .fast:
            if speed < 0.9 {
                scrubTier = .slow
            } else if speed < 6.0 {
                scrubTier = .medium
            }
        }
        return scrubTier
    }

    /// 根据当前速度档位计算非对称容差（后侧保护防回退旧帧，前侧按速度平滑放宽）
    private func computeScrubTolerances(targetSec: Double, isInertia: Bool) -> (tolBefore: Double, tolAfter: Double)? {
        let tier = updateScrubTier(speed: emaScrubSpeed, isInertia: isInertia)

        if isInertia {
            if inertiaSeekDirection > 0 && targetSec <= lastActualPlayerSec + 0.06 {
                return nil
            }
            if inertiaSeekDirection < 0 && targetSec >= lastActualPlayerSec - 0.06 {
                return nil
            }
        }

        let dist = abs(targetSec - lastActualPlayerSec)
        switch tier {
        case .slow:
            // 拖动中保留约 1~2 帧容差，避免每移动 15ms 就触发 .zero 整段 GOP 硬解卡顿；停手/松手再补精确帧
            guard dist >= 0.018 else { return nil }
            let forwardTol = 0.08
            let trailingGuard = min(0.04, dist * 0.75)
            return targetSec >= lastActualPlayerSec
                ? (trailingGuard, forwardTol)
                : (forwardTol, trailingGuard)

        case .medium:
            guard dist >= 0.025 else { return nil }
            let forwardTol = min(0.60, max(0.12, emaScrubSpeed * 0.08))
            let trailingGuard = max(0.0, min(forwardTol, dist * 0.80))
            return targetSec >= lastActualPlayerSec
                ? (trailingGuard, forwardTol)
                : (forwardTol, trailingGuard)

        case .fast:
            guard dist >= 0.04 else { return nil }
            let forwardTol = min(3.5, max(1.2, emaScrubSpeed * 0.14))
            let trailingGuard = max(0.0, min(forwardTol, dist * 0.78))
            return targetSec >= lastActualPlayerSec
                ? (trailingGuard, forwardTol)
                : (forwardTol, trailingGuard)
        }
    }

    private func seekForScrub(isInertia: Bool = false) {
        guard let res = currentResolution else { return }
        let targetSec = res.srcTime
        let now = CFAbsoluteTimeGetCurrent()
        let wallDt = now - lastScrubWallTime
        if wallDt > 0.002 && wallDt < 0.25 {
            let instSpeed = abs(targetSec - lastScrubInputSec) / wallDt
            emaScrubSpeed = emaScrubSpeed * 0.55 + instSpeed * 0.45
        } else if wallDt >= 0.25 {
            emaScrubSpeed = 0.5
            scrubTier = .slow
        }
        lastScrubInputSec = targetSec
        lastScrubWallTime = now

        // 始终更新最新目标时间；若已有在途 seek，绝不 cancel 打断，等其解码完成立即追最新目标
        let targetCM = CMTime(seconds: targetSec, preferredTimescale: 600)
        chaseTime = targetCM
        chaseIsInertia = isInertia

        guard let tols = computeScrubTolerances(targetSec: targetSec, isInertia: isInertia) else {
            return
        }

        let isExact = (tols.tolBefore == 0 && tols.tolAfter == 0)
        chaseRequiresExact = isExact
        chaseTolBefore = isExact ? .zero : CMTime(seconds: tols.tolBefore, preferredTimescale: 600)
        chaseTolAfter = isExact ? .zero : CMTime(seconds: tols.tolAfter, preferredTimescale: 600)

        guard !isSeekInProgress else { return }
        performSeek(
            to: targetCM,
            tolBefore: chaseTolBefore,
            tolAfter: chaseTolAfter,
            exact: isExact
        )
    }

    /// 手指按住停稳 120ms 或松手时：清空飞轮残余速度并在在途帧完成后补齐精确帧
    private func scheduleFingerHoldSettle() {
        settleWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.isPlaying, !self.isCoastingInertia else { return }
            self.capturedCoastingVelocityPx = 0
            self.flywheelStage = 0
            self.scrubTier = .slow
            self.requestExactSettleCoalesced()
        }
        settleWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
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
        scrubTier = .slow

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
        decodedPreview?.show(requestedSec, fast: !requestedExact)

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
                } else {
                    // 每次回调都基于最新 lastActualPlayerSec 与当前速度档位追赶最新手指位置
                    if abs(nextSec - requestedSec) >= 0.01,
                       let tols = self.computeScrubTolerances(targetSec: nextSec, isInertia: self.chaseIsInertia) {
                        let nextExact = (tols.tolBefore == 0 && tols.tolAfter == 0)
                        self.performSeek(
                            to: self.chaseTime,
                            tolBefore: nextExact ? .zero : CMTime(seconds: tols.tolBefore, preferredTimescale: 600),
                            tolAfter: nextExact ? .zero : CMTime(seconds: tols.tolAfter, preferredTimescale: 600),
                            exact: nextExact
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
        isTrimmingBoundary = true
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
        guard abs(clamped - left.srcEnd) > 0.0001 || abs(clamped - right.srcStart) > 0.0001 else {
            return
        }
        var updated = clips
        updated[boundaryIndex].srcEnd = clamped
        updated[boundaryIndex + 1].srcStart = clamped
        clips = updated
    }

    func endTrimBoundary() {
        isTrimmingBoundary = false
        schedulePersist()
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

    /// 轨道轻点片段切换标删：
    /// 若当前处于「开始标记」状态（存在 `markRangeAnchor`），则把标记起点直接当作分割点切开，
    /// 并切换所点前段/后段整段的可删/正常状态（一步可撤销）。
    func handleTapOnTrack(at timelineTime: Double) {
        if let anchor = markRangeAnchor {
            toggleMarkWithAnchorSplit(anchor: anchor, targetTime: timelineTime)
            return
        }
        if let idx = resolve(timelineTime: timelineTime)?.index {
            toggleMarkDelete(at: idx)
        }
    }

    func toggleCurrentMarkDelete() {
        if let anchor = markRangeAnchor {
            toggleMarkWithAnchorSplit(anchor: anchor, targetTime: currentTime)
            return
        }
        guard let res = currentResolution else { return }
        toggleMarkDelete(at: res.index)
    }

    private func toggleMarkWithAnchorSplit(anchor: Double, targetTime: Double) {
        markRangeAnchor = nil
        let minSliver = 0.15
        guard let anchorRes = resolve(timelineTime: anchor) else {
            if let idx = resolve(timelineTime: targetTime)?.index {
                toggleMarkDelete(at: idx)
            }
            return
        }

        pushHistory()
        var didSplit = false
        let splitIdx = anchorRes.index

        if anchorRes.localOffset >= minSliver && anchorRes.duration - anchorRes.localOffset >= minSliver {
            let splitSrc = (anchorRes.srcTime * 100).rounded() / 100
            let orig = anchorRes.clip
            if splitSrc - orig.srcStart >= 0.1 && orig.srcEnd - splitSrc >= 0.1 {
                let leftClip = ClipSegment(
                    id: orig.id,
                    srcStart: orig.srcStart,
                    srcEnd: splitSrc,
                    markedDelete: orig.markedDelete,
                    tag: ""
                )
                let rightClip = ClipSegment(
                    id: ClipSegment.newID(),
                    srcStart: splitSrc,
                    srcEnd: orig.srcEnd,
                    markedDelete: orig.markedDelete,
                    tag: ""
                )
                clips.replaceSubrange(splitIdx...splitIdx, with: [leftClip, rightClip])
                didSplit = true
            }
        }

        let targetIdx: Int?
        if didSplit && targetTime >= anchorRes.tlStart && targetTime <= anchorRes.tlEnd {
            targetIdx = targetTime < anchor ? splitIdx : splitIdx + 1
        } else {
            targetIdx = resolve(timelineTime: targetTime)?.index
        }

        guard let idx = targetIdx, idx >= 0, idx < clips.count else { return }
        clips[idx].markedDelete.toggle()
        syncActiveClipState()
        if didSplit {
            cutFlashToken += 1
            haptics.medium()
        } else {
            haptics.light()
        }
        let msgKey = clips[idx].markedDelete ? "toast.clip.marked" : "toast.clip.unmarked"
        toast(L10n.f(msgKey, idx + 1))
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

    /// 立即跳转到时间轴指定位置（用于待删区域超出视口边缘时一键跳至起点/终点）
    func jumpToTimelineTime(_ targetTime: Double) {
        pause()
        cancelInertia()
        scrubAudio.scheduleStop()
        currentTime = max(0, min(totalDuration, targetTime))
        seekExactNow()
        haptics.light()
    }

    // MARK: - 后台分片断点导出流程（不阻塞剪辑）

    func startExport(to destination: ExportDestination) {
        let kept = clips.filter { !$0.markedDelete }
        guard !kept.isEmpty else {
            toast(L10n.t("toast.keep_at_least_one"))
            return
        }

        flushPersist()
        ExportManager.shared.enqueue(
            project: project,
            sourceURL: videoURL,
            keptClips: kept,
            destination: destination,
            deleteOriginalAfterExport: deleteOriginalAfterExport
        )
        showBatchModal = false
        haptics.notifySuccess()
        toast(L10n.t("export.toast.queued"))
    }

    func finishExportAndClose(onCloseEditor: (() -> Void)? = nil) {
        exportTask?.cancel()
        let wasError = exportError != nil
        let deletedOriginal = didDeleteOriginalOnExport
        isExporting = false
        showBatchModal = false
        if !wasError && deletedOriginal {
            restorePortraitOrientation()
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

    func restorePortraitOrientation() {
        #if os(iOS)
        guard !ProcessInfo.processInfo.isiOSAppOnMac,
              UIDevice.current.userInterfaceIdiom == .phone,
              let windowScene = UIApplication.shared.connectedScenes
                  .compactMap({ $0 as? UIWindowScene })
                  .first,
              windowScene.interfaceOrientation.isLandscape else { return }

        windowScene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait)) { _ in }
        #endif
    }
}
