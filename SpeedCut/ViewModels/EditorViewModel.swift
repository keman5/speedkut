import AVFoundation
import QuartzCore
import SwiftUI
import Combine
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// 轻量弱引用桥接，避免 CADisplayLink 强持有 ViewModel 造成循环引用
@MainActor
private final class DisplayLinkProxy: NSObject {
    weak var target: EditorViewModel?

    @objc func onFrame(_ link: CADisplayLink) {
        target?.onDisplayLinkTick(timestamp: link.timestamp)
    }
}

/// 原速试听每隔几十毫秒跳到下一段。平滑画面与音频的时间差，避免反拖时画面随每段原声往前跑。
struct ScrubFrameClock {
    private var lastTarget: Double?
    private var lastClip: Int?
    private var offset = 0.0

    mutating func frameTime(target: Double, clip: Int, audio: Double?) -> Double? {
        defer {
            lastTarget = target
            lastClip = clip
        }
        guard let lastTarget, lastClip == clip else {
            offset = 0
            return target
        }
        let step = target - lastTarget
        guard step != 0 else { return nil }
        if step * offset < 0 || abs(step) > 0.25 { offset = 0 }
        // 仅补偿同方向、最近三个刷新周期内的延迟，跨段、跳转时丢弃旧音频位置。
        let lag = target - (audio ?? target)
        let limit = min(0.25, 3 * abs(step))
        let correction = lag * step > 0 && abs(lag) <= limit ? lag : 0
        offset += (correction - offset) * 0.25
        offset = max(-limit, min(limit, offset))
        return target - offset
    }
}

@MainActor
final class EditorViewModel: ObservableObject {
    // 常量（对齐原型参数）
    static let maxUndoHistory = 200
    let maxZoom: Double = 8.0
    let basePxPerSec: Double = 20.0

    // 项目与持久化
    let project: VideoProject
    let videoURL: URL
    let sourceFolderURL: URL?
    let cacheDir: URL?
    private let persist: ([ClipSegment]) -> Void
    private let persistZoom: ((Double, Bool) -> Void)?
    private let persistHistory: (([HistorySnapshot], [HistorySnapshot]) -> Void)?
    private let persistExportSnapshot: ((ExportClipSnapshot) -> Void)?
    private let onExportedToFolder: ((URL, Bool) -> Void)?
    private let onDeleteOriginal: (() -> Void)?
    private let onRestoreOriginal: (() -> Void)?
    private var lastExportedToFolder: Bool = false
    private static let deleteOriginalPrefKey = PreferenceKey.deleteOriginal.rawValue
    private static let returnHomePrefKey = PreferenceKey.returnHomeAfterExport.rawValue
    private static let exportBySegmentPrefKey = PreferenceKey.exportBySegment.rawValue
    private var persistWorkItem: DispatchWorkItem?
    private var persistZoomWorkItem: DispatchWorkItem?
    private var loadWaveTask: Task<Void, Never>?
    private var scrubWindowURL: URL?
    private var loadProxyTask: Task<Void, Never>?
    private var loadAspectTask: Task<Void, Never>?

    // 独立高频时钟（仅轨道与时间码局部订阅，避免 120Hz 全屏重绘）
    let clock = PlayheadClock()

    // 媒体状态
    let asset: AVURLAsset
    let decodedPreview: DecodedPreview?
    private let silentSource: Bool
    private let scrubAudio: ScrubAudioEngine
    private let seekChaser = SeekChaser()
    var scrubPreviewLayer: CALayer {
        #if os(macOS)
        seekChaser.reversePreview.layer
        #else
        seekChaser.mobilePreview.layer
        #endif
    }
    private var scrubFrameClock = ScrubFrameClock()
    @Published private(set) var isUsingProxy: Bool = false
    let wavePreview: WaveformPreview
    private var waveformViewport: Double = 400
    private var requestedSecond: Int?
    let waveformCache = TimelineWaveformCache()
    @Published private(set) var waveform: [Float] = [] {
        didSet {
            waveformCache.invalidate()
            if !waveform.isEmpty { wavePreview.finish() }
        }
    }
    #if SPEEDCUT_REVIEW
    func setWaveformForTesting(_ peaks: [Float]) { waveform = peaks }
    #endif
    var waveformBinCount: Int { MediaEngine.waveformBins(duration: sourceDuration) }
    @Published var videoAspectRatio: CGFloat = 16.0 / 9.0
    @Published private(set) var isAnalyzingWave: Bool = false {
        didSet { if !isAnalyzingWave { wavePreview.finish() } }
    }
    @Published private(set) var canSmartMark = false
    let player = AVPlayer()

    // 剪辑状态
    var currentTime: Double {
        get { clock.currentTime }
        set {
            clock.set(newValue)
            syncActiveClipState()
            requestVisibleWaveform()
        }
    }

    @Published private(set) var activeClipIndex: Int = 0
    @Published private(set) var activeClipMarkedDelete: Bool = false
    @Published var isPlaying: Bool = false {
        didSet { updateDisplayLinkRunning() }
    }
    @Published var skipMarked: Bool = true
    @Published private(set) var fitsTimeline = false
    @Published private var manualZoom = 1.0
    private var fitZoom: Double { waveformViewport / (totalDuration * basePxPerSec) }
    var zoom: Double {
        get { fitsTimeline ? fitZoom : manualZoom }
        set { setZoom(newValue) }
    }
    @Published var clips: [ClipSegment] {
        didSet {
            waveformCache.invalidate()
            syncActiveClipState()
            requestVisibleWaveform(force: true)
            if !isTrimmingBoundary {
                if !selectedDeleteIDs.isEmpty { selectedDeleteIDs = [] }
                schedulePersist()
                schedulePreExport()
            }
        }
    }
    @Published private(set) var isTrimmingBoundary = false
    // A single selection can span several discontinuous source intervals.
    @Published private(set) var selectedDeleteIDs: Set<String> = []

    // UI 反馈与弹窗状态
    @Published private(set) var markRangeAnchor: Double?
    @Published var toastMessage: String?
    @Published var showToast: Bool = false
    @Published var showZoomHud: Bool = false
    @Published var cutFlashToken: Int = 0
    @Published var showBatchModal: Bool = false
    @Published var showExportHistory: Bool = false
    @Published var isExporting: Bool = false
    @Published var exportProgress: Double = 0
    @Published var exportTitle: String = L10n.t("export.title.running")
    @Published var exportSubtitle: String = L10n.t("export.subtitle.running")
    @Published var exportFinished: Bool = false
    @Published var exportError: String?
    @Published var exportedFileURL: URL?
    @Published private(set) var didDeleteOriginalOnExport: Bool = false
    @Published var deleteOriginalAfterExport: Bool = (UserDefaults.standard.object(forKey: EditorViewModel.deleteOriginalPrefKey) as? Bool) ?? false {
        didSet {
            UserDefaults.standard.set(deleteOriginalAfterExport, forKey: Self.deleteOriginalPrefKey)
        }
    }
    @Published var returnHomeAfterExport: Bool = (UserDefaults.standard.object(forKey: EditorViewModel.returnHomePrefKey) as? Bool) ?? true {
        didSet {
            UserDefaults.standard.set(returnHomeAfterExport, forKey: Self.returnHomePrefKey)
        }
    }
    @Published var exportBySegment: Bool = (UserDefaults.standard.object(forKey: EditorViewModel.exportBySegmentPrefKey) as? Bool) ?? false {
        didSet {
            UserDefaults.standard.set(exportBySegment, forKey: Self.exportBySegmentPrefKey)
        }
    }

    // 撤销 / 重做与导出快照
    @Published private(set) var undoStack: [HistorySnapshot] = []
    @Published private(set) var redoStack: [HistorySnapshot] = []
    @Published private(set) var exportSnapshots: [ExportClipSnapshot] = []

    // VSync 帧循环与惯性（平时完全暂停，0 空闲开销）
    private var displayLink: CADisplayLink?
    private let displayLinkProxy = DisplayLinkProxy()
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

    // 搓轨与播放管线状态
    private var toastWorkItem: DispatchWorkItem?
    private var zoomHudWorkItem: DispatchWorkItem?
    #if os(iOS)
    private var fingerHoldDeadline: CFTimeInterval?
    #else
    private var settleWorkItem: DispatchWorkItem?
    #endif
    private var exportTask: Task<Void, Never>?
    private var isTornDown: Bool = false
    private var activePlaybackClipIndex: Int?
    private var activePlaybackUsesScrubAudio: Bool = false
    private var lastPlaybackDriftSeekTime: CFAbsoluteTime = 0
    private var playbackClipEndWaitStart: CFAbsoluteTime?
    private var scrubMediaReady: Bool = false

    // 震动反馈
    private let haptics = PlatformHaptics()
    // 编辑期后台静默预导出调度器（交互时立即让路，绝不影响搓轨与音频）
    private let preExport = PreExportCoordinator()

    var isLoadingVideo: Bool {
        guard isAnalyzingWave, waveform.isEmpty, let playhead = currentResolution else { return false }
        return wavePreview.segments[wavePreview.index(at: playhead.srcTime)] == nil
    }

    func requestVisibleWaveform(width: Double? = nil, force: Bool = false) {
        if let width, width.isFinite, width > 0 { waveformViewport = width }
        guard !isTornDown, isAnalyzingWave, waveform.isEmpty else { return }
        let second = Int(currentTime)
        guard force || width != nil || second != requestedSecond else { return }
        requestedSecond = second
        // Even in overview, keep the priority reader near the playhead. The
        // sequential reader is already covering the rest of a long source.
        let visible = min(60, fitsTimeline ? totalDuration : waveformViewport / pxPerSec)
        wavePreview.request(clips: clips, center: currentTime, width: visible)
    }

    init(
        project: VideoProject,
        videoURL: URL,
        source: EditorSource,
        sourceFolderURL: URL? = nil,
        cacheDir: URL? = nil,
        persist: @escaping ([ClipSegment]) -> Void,
        persistZoom: ((Double, Bool) -> Void)? = nil,
        persistHistory: (([HistorySnapshot], [HistorySnapshot]) -> Void)? = nil,
        persistExportSnapshot: ((ExportClipSnapshot) -> Void)? = nil,
        onExportedToFolder: ((URL, Bool) -> Void)? = nil,
        onDeleteOriginal: (() -> Void)? = nil,
        onRestoreOriginal: (() -> Void)? = nil
    ) {
        self.project = project
        self.videoURL = videoURL
        self.wavePreview = WaveformPreview(url: videoURL, duration: max(0.5, project.duration))
        self.silentSource = source.decoder?.info.hasAudio == false
        self.scrubAudio = ScrubAudioEngine(sourceURL: videoURL)
        self.sourceFolderURL = sourceFolderURL
        self.cacheDir = cacheDir
        self.persist = persist
        self.persistZoom = persistZoom
        self.persistHistory = persistHistory
        self.persistExportSnapshot = persistExportSnapshot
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

        if let savedZoom = project.timelineZoom, savedZoom.isFinite, savedZoom > 0 {
            let minimum = min(1, 80 / (max(0.1, self.totalDuration) * basePxPerSec))
            self.manualZoom = max(minimum, min(maxZoom, savedZoom))
        }
        if let savedFits = project.timelineFits {
            self.fitsTimeline = savedFits
        }
        if let savedUndo = project.undoStack, !savedUndo.isEmpty {
            self.undoStack = Array(savedUndo.suffix(Self.maxUndoHistory))
        }
        if let savedRedo = project.redoStack, !savedRedo.isEmpty {
            self.redoStack = Array(savedRedo.suffix(Self.maxUndoHistory))
        }
        if let savedExports = project.exportSnapshots, !savedExports.isEmpty {
            self.exportSnapshots = savedExports
        }

        // 初始不静音 AVPlayer，直到 ScrubAudioEngine 已解码出覆盖播放头的 PCM 样本才接管并静音 AVPlayer，避免任何时期无声
        self.player.isMuted = false
        self.player.automaticallyWaitsToMinimizeStalling = false
        self.player.actionAtItemEnd = .pause
        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = 1.0
        self.player.replaceCurrentItem(with: item)
        self.seekChaser.attach(player: self.player)
        #if os(iOS)
        if source.decoder == nil {
            seekChaser.mobilePreview.prepare(at: clips.first?.srcStart ?? 0, asset: asset)
        }
        #endif

        self.clock.set(0)
        syncActiveClipState()
        setupDisplayLink()
        if let first = clips.first, first.srcStart > 0 { seekExactNow() }
        loadMedia(decodedInfo: source.decoder?.info)
        preferenceObserver = SettingsSync.shared.applied.sink { [weak self] keys in
            guard let self, !self.isTornDown else { return }
            if keys.contains(.deleteOriginal) {
                self.deleteOriginalAfterExport = UserDefaults.standard.bool(forKey: Self.deleteOriginalPrefKey)
            }
            if keys.contains(.returnHomeAfterExport) {
                self.returnHomeAfterExport = (UserDefaults.standard.object(forKey: Self.returnHomePrefKey) as? Bool) ?? true
            }
            if keys.contains(.exportBySegment) {
                self.exportBySegment = UserDefaults.standard.bool(forKey: Self.exportBySegmentPrefKey)
            }
        }
    }

    deinit {
        if let scrubWindowURL { try? FileManager.default.removeItem(at: scrubWindowURL) }
        displayLink?.invalidate()
        exportTask?.cancel()
        loadWaveTask?.cancel()
        loadProxyTask?.cancel()
        loadAspectTask?.cancel()
    }

    // MARK: - VSync DisplayLink（在播放、搓轨或惯性滑行时激活）

    private func setupDisplayLink() {
        displayLinkProxy.target = self
        let selector = #selector(DisplayLinkProxy.onFrame(_:))
        #if os(macOS)
        guard let link = NSScreen.main?.displayLink(target: displayLinkProxy, selector: selector) else { return }
        #else
        let link = CADisplayLink(target: displayLinkProxy, selector: selector)
        let maximum = Float(UIScreen.main.maximumFramesPerSecond)
        link.preferredFrameRateRange = CAFrameRateRange(minimum: min(60, maximum), maximum: maximum, preferred: maximum)
        #endif
        link.isPaused = true
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func updateDisplayLinkRunning() {
        #if os(iOS)
        let shouldRun = isPlaying || isCoastingInertia || fingerHoldDeadline != nil
        #else
        let shouldRun = isPlaying || isCoastingInertia
        #endif
        if displayLink?.isPaused == shouldRun {
            lastDisplayTimestamp = nil
            displayLink?.isPaused = !shouldRun
        }
    }

    // MARK: - 媒体加载与生命周期

    private func loadMedia(decodedInfo: SCMediaInfo?) {
        let url = videoURL
        let duration = sourceDuration
        let waveBins = waveformBinCount
        let cache = cacheDir

        loadAspectTask?.cancel()
        if let decodedInfo {
            let dispW = (decodedInfo.rotation == 90 || decodedInfo.rotation == 270) ? decodedInfo.height : decodedInfo.width
            let dispH = (decodedInfo.rotation == 90 || decodedInfo.rotation == 270) ? decodedInfo.width : decodedInfo.height
            videoAspectRatio = CGFloat(max(1, dispW)) / CGFloat(max(1, dispH))
        } else {
            loadAspectTask = Task { [weak self] in
                let ratio = await MediaEngine.loadVideoAspectRatio(for: url)
                guard !Task.isCancelled, let self, !self.isTornDown else { return }
                self.videoAspectRatio = ratio
            }
        }

        canSmartMark = false
        isAnalyzingWave = true
        if decodedInfo?.hasAudio != false { requestVisibleWaveform() }
        loadWaveTask?.cancel()
        loadProxyTask?.cancel()

        let sampleCount = max(2, Int((duration * ScrubAudioEngine.sampleRate).rounded(.up)) + 48_000)

        loadWaveTask = Task.detached(priority: .utility) { [weak self] in
            let fp = MediaEngine.sourceFingerprint(for: url)
            if let cache {
                try? FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
                MediaEngine.pruneStaleProjectCache(in: cache, keepFingerprint: fp)
                #if os(iOS)
                if decodedInfo == nil, !Task.isCancelled,
                   let track = try? await AVURLAsset(url: url).loadTracks(withMediaType: .video).first,
                   let format = try? await track.load(.formatDescriptions).first,
                   format.mediaSubType.rawValue == kCMVideoCodecType_HEVC {
                    await self?.startScrubProxy(url: url, cache: cache, duration: duration)
                }
                #endif
            }

            // 命中缓存时按需加载，避免打开长视频就预读整条音轨。
            if let cached = MediaEngine.loadCachedPCMAndWaveform(cacheDir: cache, sourceURL: url, bins: waveBins, duration: duration),
               let mapped = MappedPCMFile(url: cached.pcmURL),
               let context = PCMStreamContext(mapped: mapped, initialValidSamples: mapped.samples.count) {
                guard !Task.isCancelled else { return }
                await MainActor.run { [weak self] in
                    guard let self, !self.isTornDown, !Task.isCancelled else { return }
                    self.waveform = cached.waveform
                    self.canSmartMark = true
                    self.scrubMediaReady = self.scrubAudio.load(context: context)
                    self.isAnalyzingWave = false
                    self.schedulePreExport()
                    if self.scrubMediaReady, let cache {
                        self.startBackgroundProxyGeneration(url: url, decodedInfo: decodedInfo, cacheDir: cache)
                    }
                }
                return
            }

            let cachedWave = MediaEngine.loadCachedWaveform(cacheDir: cache, sourceURL: url, bins: waveBins)
            if let cachedWave {
                await MainActor.run { [weak self] in
                    guard let self, !self.isTornDown, !Task.isCancelled else { return }
                    self.waveform = cachedWave
                }
            }
            guard !Task.isCancelled else { return }

            guard decodedInfo?.hasAudio != false, let cache,
                  let mapped = MappedPCMFile(createAt: MediaEngine.pcmURL(in: cache, fingerprint: fp),
                                             sampleCount: sampleCount,
                                             readyMarkerURL: MediaEngine.pcmReadyMarkerURL(in: cache, fingerprint: fp)),
                  let context = PCMStreamContext(mapped: mapped, initialValidSamples: 0) else {
                let silent = decodedInfo?.hasAudio == false
                let wave = silent ? [] : cachedWave ?? MediaEngine.uncachedWaveform(
                    for: url, duration: duration, bins: waveBins)
                await MainActor.run { [weak self] in
                    guard let self, !self.isTornDown, !Task.isCancelled else { return }
                    self.waveform = wave
                    self.canSmartMark = !wave.isEmpty
                    self.isAnalyzingWave = false
                    self.scrubMediaReady = silent
                    self.schedulePreExport()
                    if silent, let cache {
                        self.startBackgroundProxyGeneration(url: url, decodedInfo: decodedInfo, cacheDir: cache)
                    }
                }
                return
            }

            let readyURL = MediaEngine.pcmReadyMarkerURL(in: cache, fingerprint: fp)
            let waveFile = MediaEngine.waveURL(in: cache, fingerprint: fp, bins: waveBins)
            let attached = await MainActor.run { [weak self] () -> Bool in
                guard let self, !self.isTornDown, !Task.isCancelled else { return false }
                self.wavePreview.pcm = context
                return self.scrubAudio.loadStreaming(context: context) != nil
            }
            guard !Task.isCancelled else { return }

            let completed: Bool
            let wave: [Float]
            if decodedInfo != nil {
                let ok = await MediaEngine.streamDecodedPCM(url: url, context: context,
                                                            readyMarkerURL: readyURL, fingerprint: fp)
                wave = ok ? MediaEngine.fullWaveform(context: context, duration: duration,
                                                      bins: waveBins, cacheFile: waveFile) ?? [] : []
                completed = !wave.isEmpty
            } else {
                (completed, wave) = await MediaEngine.streamNativePCMAndWaveform(
                    for: url, duration: duration, bins: waveBins, context: context,
                    waveFile: waveFile, readyMarkerURL: readyURL, fingerprint: fp)
            }
            guard !Task.isCancelled else { return }
            let result = completed ? wave : cachedWave ?? MediaEngine.uncachedWaveform(
                for: url, duration: duration, bins: waveBins)
            await MainActor.run { [weak self] in
                guard let self, !self.isTornDown, !Task.isCancelled else { return }
                self.waveform = result
                self.canSmartMark = !result.isEmpty
                self.isAnalyzingWave = false
                if completed { self.scrubAudio.finishStreaming(context, duration: duration) }
                self.scrubMediaReady = completed && (attached || self.scrubAudio.isEngineRunning)
                self.schedulePreExport()
                if self.scrubMediaReady {
                    self.startBackgroundProxyGeneration(url: url, decodedInfo: decodedInfo, cacheDir: cache)
                }
            }
        }
    }

    #if os(iOS)
    private func startScrubProxy(url: URL, cache: URL, duration: Double) {
        guard !isTornDown, !Task.isCancelled else { return }
        let playhead = currentResolution?.srcTime ?? 0
        loadProxyTask = Task.detached(priority: .utility) { [weak self] in
            if let window = await MediaEngine.scrubWindow(for: url, cacheDir: cache, duration: duration, playhead: playhead) {
                await MainActor.run { [weak self] in
                    guard let self, !self.isTornDown, !Task.isCancelled else {
                        try? FileManager.default.removeItem(at: window.url)
                        return
                    }
                    self.scrubWindowURL = window.url
                    self.seekChaser.mobilePreview.installProxy(window.url, for: self.asset, start: window.start,
                        duration: 60, playhead: self.currentResolution?.srcTime ?? playhead)
                }
            }
            // Keep a single cancellable worker. A temporary gate can close before
            // startup or during encoding. Permanent encoder failures must not loop.
            while !Task.isCancelled {
                if let full = await MediaEngine.generateAllIntraProxy(for: url, decodedInfo: nil, cacheDir: cache) {
                    await MainActor.run { [weak self] in
                        guard let self, !self.isTornDown, !Task.isCancelled else { return }
                        self.seekChaser.mobilePreview.installProxy(full, for: self.asset, start: 0,
                            duration: duration, playhead: self.currentResolution?.srcTime ?? playhead)
                    }
                    return
                }
                guard await MediaEngine.waitForProxyRecovery() else { return }
            }
        }
    }
    #endif

    private func startBackgroundProxyGeneration(url: URL, decodedInfo: SCMediaInfo?, cacheDir: URL) {
        guard loadProxyTask == nil else { return }
        loadProxyTask = Task.detached(priority: .utility) { [weak self] in
            guard let proxyURL = await MediaEngine.generateAllIntraProxy(
                for: url,
                decodedInfo: decodedInfo,
                cacheDir: cacheDir
            ) else { return }
            await MainActor.run { [weak self] in
                guard let self, !Task.isCancelled else { return }
                self.switchPlayerToProxy(proxyURL)
            }
        }
    }

    private func switchPlayerToProxy(_ proxyURL: URL) {
        guard !isTornDown, scrubMediaReady else { return }
        let wasPlaying = isPlaying
        let curSrc = (activePlaybackUsesScrubAudio && wasPlaying)
            ? scrubAudio.videoTimeSeconds
            : (currentResolution?.srcTime ?? 0)
        // 若正在播放且未走 scrubAudio，不在中途强行切到无音轨代理以免中断原声
        if wasPlaying && !activePlaybackUsesScrubAudio { return }
        let proxyItem = AVPlayerItem(url: proxyURL)
        proxyItem.preferredForwardBufferDuration = 1.0
        seekChaser.reset()
        player.pause()
        player.isMuted = activePlaybackUsesScrubAudio || scrubAudio.hasSamples(at: curSrc)
        player.replaceCurrentItem(with: proxyItem)
        isUsingProxy = true
        seekChaser.show(curSrc)
        if wasPlaying {
            player.play()
        }
    }

    // For non-native video, asset is the seekable DecodedAudio clock.
    private func playWithPlayerAudio(at seconds: Double, seek: Bool = true) {
        activePlaybackUsesScrubAudio = false
        scrubAudio.pause()
        let restore = isUsingProxy && !silentSource
        if restore {
            player.pause()
            seekChaser.reset()
            let original = AVPlayerItem(asset: asset)
            original.preferredForwardBufferDuration = 1
            player.replaceCurrentItem(with: original)
            isUsingProxy = false
        }
        if restore || seek {
            if !isUsingProxy { decodedPreview?.show(seconds, fast: false) }
            seekChaser.show(seconds)
        }
        player.isMuted = false
        player.play()
    }

    #if SPEEDCUT_REVIEW
    func installPlaybackFixture(proxy: URL, context: PCMStreamContext) -> ScrubAudioEngine {
        scrubMediaReady = scrubAudio.load(context: context)
        switchPlayerToProxy(proxy)
        return scrubAudio
    }

    func tickPlaybackForTesting() { onDisplayLinkTick(timestamp: CACurrentMediaTime()) }
    #endif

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
        let undoSnapshot = undoStack
        let redoSnapshot = redoStack
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.persist(snapshot)
            self.persistHistory?(undoSnapshot, redoSnapshot)
        }
        persistWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
    }

    func flushPersist() {
        persistWorkItem?.cancel()
        persistWorkItem = nil
        flushPersistZoom()
        guard !didDeleteOriginalOnExport else { return }
        persist(clips)
        persistHistory?(undoStack, redoStack)
    }

    private func schedulePersistZoom() {
        guard persistZoom != nil else { return }
        persistZoomWorkItem?.cancel()
        let zoomSnapshot = manualZoom
        let fitsSnapshot = fitsTimeline
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.didDeleteOriginalOnExport else { return }
            self.persistZoom?(zoomSnapshot, fitsSnapshot)
        }
        persistZoomWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }

    private func flushPersistZoom() {
        let hadPending = persistZoomWorkItem != nil
        persistZoomWorkItem?.cancel()
        persistZoomWorkItem = nil
        guard hadPending, !didDeleteOriginalOnExport else { return }
        persistZoom?(manualZoom, fitsTimeline)
    }

    func teardown() {
        endTrimBoundary()
        guard !isTornDown else { return }
        isTornDown = true
        wavePreview.finish()
        flushPersist()
        preExport.teardown()
        displayLink?.invalidate()
        displayLink = nil
        cancelFingerHold()
        loadWaveTask?.cancel()
        loadWaveTask = nil
        loadProxyTask?.cancel()
        loadProxyTask = nil
        loadAspectTask?.cancel()
        loadAspectTask = nil
        exportTask?.cancel()
        exportTask = nil
        isPlaying = false
        isCoastingInertia = false
        activePlaybackClipIndex = nil
        activePlaybackUsesScrubAudio = false
        playbackClipEndWaitStart = nil
        markRangeAnchor = nil
        seekChaser.reset()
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
        return max(0.1, sum)
    }

    var pxPerSec: Double { basePxPerSec * zoom }

    var trackWidthPt: Double { fitsTimeline ? waveformViewport : max(80, totalDuration * pxPerSec) }

    #if os(macOS)
    func toggleTimelineFit() {
        endTrimBoundary()
        cancelInertia()
        showZoomHud = false
        fitsTimeline.toggle()
        schedulePersistZoom()
        requestVisibleWaveform(force: true)
    }
    #endif

    var markedDeleteCount: Int { clips.filter { $0.markedDelete }.count }

    var keptCount: Int { clips.filter { !$0.markedDelete }.count }

    var keptDuration: Double {
        clips.filter { !$0.markedDelete }.reduce(0.0) { $0 + $1.duration }
    }

    var deletedDuration: Double {
        clips.filter { $0.markedDelete }.reduce(0.0) { $0 + $1.duration }
    }

    var zoomLabel: String {
        if fitsTimeline || zoom < 1.0 { return L10n.t("zoom.overview") }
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
            // 严格半开区间 [tlStart, tlEnd)，仅最后一段为闭区间含 total，避免切点回落到上一段
            if clamped < acc + dur || i == clips.count - 1 {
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

    private var historySnapshot: HistorySnapshot {
        HistorySnapshot(clips: clips, currentTime: currentTime, selectedDeleteIDs: selectedDeleteIDs)
    }

    private func pushHistory() {
        recordHistory(historySnapshot)
    }

    private func recordHistory(_ snapshot: HistorySnapshot) {
        undoStack.append(snapshot)
        if undoStack.count > Self.maxUndoHistory { undoStack.removeFirst() }
        redoStack.removeAll()
    }

    var latestExportSnapshot: ExportClipSnapshot? { exportSnapshots.first }

    func restoreLatestExportSnapshot() {
        guard let latest = latestExportSnapshot else { return }
        restoreExportSnapshot(latest)
    }

    func restoreExportSnapshot(_ snapshot: ExportClipSnapshot) {
        endTrimBoundary()
        pause()
        cancelInertia()
        markRangeAnchor = nil
        pushHistory()
        clips = snapshot.clips
        selectedDeleteIDs = snapshot.selectedDeleteIDs
        currentTime = min(snapshot.currentTime, totalDuration)
        seekExactNow()
        haptics.light()
        toast(L10n.t("toast.restored_export_snapshot"))
    }

    func undo() {
        endTrimBoundary()
        guard let snap = undoStack.popLast() else { return }
        pause()
        cancelInertia()
        markRangeAnchor = nil
        redoStack.append(historySnapshot)
        clips = snap.clips
        selectedDeleteIDs = snap.selectedDeleteIDs
        currentTime = min(snap.currentTime, totalDuration)
        seekExactNow()
        haptics.light()
        toast(L10n.t("toast.undo"))
    }

    func redo() {
        endTrimBoundary()
        guard let snap = redoStack.popLast() else { return }
        pause()
        cancelInertia()
        markRangeAnchor = nil
        undoStack.append(historySnapshot)
        clips = snap.clips
        selectedDeleteIDs = snap.selectedDeleteIDs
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
        guard newZoom.isFinite else { return }
        InteractionGate.shared.markActive()
        // 缩到整条时间轴刚好可见时，播放头改为在窗口内移动，首尾都不裁切。
        // 短片本来就比窗口窄时，缩小不能反过来把它放大。
        let fit = fitZoom
        let overview = newZoom <= fit && (fitsTimeline || fit <= 1 || manualZoom >= fit)
        if overview != fitsTimeline {
            cancelInertia()
            fitsTimeline = overview
        }
        if !overview {
            let minimum = min(1, 80 / (totalDuration * basePxPerSec))
            manualZoom = max(minimum, min(maxZoom, newZoom))
        }
        schedulePersistZoom()
        requestVisibleWaveform(force: true)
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
        cancelFingerHold()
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

        isCoastingInertia = false
        isPlaying = true
        if let res = currentResolution {
            let clip = clips[res.index]
            scrubAudio.recoverAudio()
            let useScrubAudio = scrubAudio.hasSamples(at: res.srcTime)
            activePlaybackClipIndex = res.index
            activePlaybackUsesScrubAudio = useScrubAudio
            playbackClipEndWaitStart = nil
            lastPlaybackDriftSeekTime = CFAbsoluteTimeGetCurrent()
            if useScrubAudio {
                player.isMuted = true
                scrubAudio.startPlayback(from: res.srcTime, clipEnd: clip.srcEnd)
                showVideoFrame(at: res.srcTime)
                if decodedPreview == nil || isUsingProxy { player.play() }
            } else {
                playWithPlayerAudio(at: res.srcTime)
            }
        } else {
            activePlaybackClipIndex = nil
            playWithPlayerAudio(at: 0)
        }
        haptics.light()
    }

    func pause() {
        activePlaybackClipIndex = nil
        activePlaybackUsesScrubAudio = false
        playbackClipEndWaitStart = nil
        scrubAudio.pause()
        if isPlaying {
            isPlaying = false
            player.pause()
            #if os(iOS)
            if decodedPreview == nil || isUsingProxy, let asset = player.currentItem?.asset {
                seekChaser.mobilePreview.prepare(at: currentResolution?.srcTime ?? 0, asset: asset)
            }
            #endif
        }
    }

    func step(by delta: Double) {
        InteractionGate.shared.markActive()
        cancelFingerHold()
        if isPlaying { pause() }
        scrubAudio.stop()
        inertiaVelocityPx = 0
        isCoastingInertia = false
        currentTime = max(0, min(totalDuration, currentTime + delta))
        seekExactNow()
        if let srcSec = currentResolution?.srcTime {
            scrubAudio.setScrubTarget(seconds: srcSec)
        }
        haptics.light()
    }

    /// 手指刚触碰轨道：先捕获惯性速度以支持连续快滑飞轮叠档，再刹停滑行惯性与搓轨音频
    @discardableResult
    func onTrackTouchDown() -> Bool {
        scrubFrameClock = ScrubFrameClock()
        InteractionGate.shared.markActive()
        preExport.suspendForInteraction()
        cancelFingerHold()
        let wasSliding = isCoastingInertia || abs(inertiaVelocityPx) > 0.22
        let now = CFAbsoluteTimeGetCurrent()
        if wasSliding {
            capturedCoastingVelocityPx = inertiaVelocityPx
        } else {
            capturedCoastingVelocityPx = 0
            if (now - lastFastFlickTimestamp) > 0.48 {
                flywheelStage = 0
                flywheelDirection = 0
            }
        }
        inertiaVelocityPx = 0
        isCoastingInertia = false
        if wasSliding {
            scrubAudio.pause()
        }
        return wasSliding
    }

    /// 滑行中轻点轨道刹车并精确落帧（不误触发片段标删）
    func brakeAndSettle() {
        cancelFingerHold()
        scrubAudio.pause()
        capturedCoastingVelocityPx = 0
        inertiaVelocityPx = 0
        isCoastingInertia = false
        flywheelStage = 0
        flywheelDirection = 0
        requestExactSettleCoalesced()
    }

    func recoverForegroundAudio() {
        scrubAudio.recoverAudio(foreground: true)
    }

    func beginScrub(initialDx: Double) {
        scrubAudio.recoverAudio()
        InteractionGate.shared.markActive()
        preExport.suspendForInteraction()
        cancelFingerHold()
        if isPlaying { pause() }
        hasBumpedStageThisSwipe = false

        let dir: Double = initialDx >= 0 ? 1.0 : -1.0
        if (capturedCoastingVelocityPx * dir) < 0 || (flywheelDirection != 0 && flywheelDirection != dir) {
            // 反向滑动：立即清空原有飞轮动量
            capturedCoastingVelocityPx = 0
            flywheelStage = 0
        }
        flywheelDirection = dir
        if let srcSec = currentResolution?.srcTime {
            scrubAudio.setScrubTarget(seconds: srcSec)
        }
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

        scrubTo(currentTime - (effectiveStepPx / max(1, trackW)) * total)
    }

    func scrubTo(_ time: Double) {
        InteractionGate.shared.markActive()
        currentTime = max(0, min(totalDuration, time))
        if let resolution = currentResolution {
            scrubAudio.setScrubTarget(seconds: resolution.srcTime)
            showScrubFrame(resolution)
        }
        scheduleFingerHoldSettle()
    }

    func endScrub() {
        cancelFingerHold()
        // 松手且无惯性滑行时，若音频主时钟已基本追上目标则直接落精确帧
        if !isCoastingInertia {
            scrubAudio.pause()
            requestExactSettleCoalesced()
            schedulePreExport()
        }
    }

    private func schedulePreExport() {
        guard decodedPreview != nil else { return }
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
        isCoastingInertia = true
    }

    private func inertiaFrictionPer60Hz(for stage: Int) -> Double {
        stage >= 2
            ? min(0.982, 0.965 + Double(stage) * 0.0025)
            : 0.962
    }

    func cancelInertia() {
        cancelFingerHold()
        capturedCoastingVelocityPx = 0
        inertiaVelocityPx = 0
        isCoastingInertia = false
        flywheelStage = 0
        flywheelDirection = 0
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

    private func showScrubFrame(_ resolution: TimelineResolution) {
        #if os(iOS)
        // 触摸位置已经是最新请求，避免再叠加蓝牙输出和试听分段的延迟。
        showVideoFrame(at: resolution.srcTime, scrubbingIn: resolution.clip)
        #else
        guard let time = scrubFrameClock.frameTime(
            target: resolution.srcTime, clip: resolution.index, audio: scrubAudio.scrubTimeSeconds
        ) else { return }
        showVideoFrame(at: max(resolution.clip.srcStart, min(time, resolution.clip.srcEnd)), scrubbingIn: resolution.clip)
        #endif
    }

    private func showVideoFrame(at srcSec: Double, scrubbingIn clip: ClipSegment? = nil) {
        if let preview = decodedPreview, !isUsingProxy {
            preview.show(srcSec, fast: clip != nil)
        } else {
            #if os(iOS)
            seekChaser.show(srcSec, scrubbingIn: clip)
            #else
            seekChaser.show(srcSec, scrubbingIn: isUsingProxy ? nil : clip)
            #endif
        }
    }

    fileprivate func onDisplayLinkTick(timestamp: CFTimeInterval) {
        #if os(iOS)
        // 拖动期间保持高刷新率请求。触摸回调直接送帧，屏幕时钟仅检测停手。
        if let deadline = fingerHoldDeadline, !isPlaying, !isCoastingInertia {
            if timestamp >= deadline {
                cancelFingerHold()
                settleFingerHold()
            }
            return
        }
        #endif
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

        // 惯性滑行和手动拖动共用试听时钟。
        if !isPlaying && abs(inertiaVelocityPx) > 0.22 {
            InteractionGate.shared.markActive()
            let stepPx = inertiaVelocityPx * frames60
            let nextTime = max(0, min(total, currentTime - (stepPx / tw) * total))
            currentTime = nextTime
            let frictionPer60Hz = inertiaFrictionPer60Hz(for: flywheelStage)
            inertiaVelocityPx *= pow(frictionPer60Hz, frames60)

            if let res = currentResolution {
                scrubAudio.setScrubTarget(seconds: res.srcTime)
                showScrubFrame(res)
            }

            if (nextTime <= 0.0001 && inertiaVelocityPx > 0) || (nextTime >= total - 0.0001 && inertiaVelocityPx < 0) {
                inertiaVelocityPx = 0
                isCoastingInertia = false
                flywheelStage = 0
                scrubAudio.pause()
                requestExactSettleCoalesced()
            }
            return
        } else if !isPlaying && isCoastingInertia {
            inertiaVelocityPx = 0
            isCoastingInertia = false
            flywheelStage = 0
            scrubAudio.pause()
            requestExactSettleCoalesced()
            return
        }

        // 3. 正常播放：锁定 activePlaybackClipIndex，杜绝 outputLatency 回写导致切点死循环与蓝牙提前截断
        guard isPlaying, !clips.isEmpty else { return }
        let clipIdx: Int
        if let locked = activePlaybackClipIndex, locked >= 0, locked < clips.count {
            clipIdx = locked
        } else if let res = currentResolution {
            clipIdx = res.index
            activePlaybackClipIndex = clipIdx
        } else {
            return
        }
        let clip = clips[clipIdx]
        let tlStart = timelineStart(forClipAt: clipIdx)
        let tlEnd = tlStart + clip.duration
        let nowWall = CFAbsoluteTimeGetCurrent()

        if activePlaybackUsesScrubAudio {
            if !scrubAudio.isEngineRunning {
                // 紧急降级：音频引擎异常停止时立即恢复 AVPlayer 原声，杜绝永久静音
                playbackClipEndWaitStart = nil
                let fallbackSrc = min(clip.srcEnd, max(clip.srcStart, scrubAudio.videoTimeSeconds))
                playWithPlayerAudio(at: fallbackSrc)
                return
            }

            scrubAudio.updatePlaybackClipEnd(clip.srcEnd)
            let audioSec = scrubAudio.videoTimeSeconds
            let clampedSrc = min(clip.srcEnd, max(clip.srcStart, audioSec))
            let newTl = tlStart + (clampedSrc - clip.srcStart)
            clock.set(newTl)

            if let preview = decodedPreview, !isUsingProxy {
                preview.show(clampedSrc, fast: false)
            } else {
                synchronizeMutedVideo(to: clampedSrc, now: nowWall)
            }

            if Self.reachedAudioBoundary(audioTime: audioSec, playhead: scrubAudio.playheadSeconds,
                                         end: clip.srcEnd, latency: scrubAudio.outputLatencySeconds,
                                         now: nowWall, waitingSince: &playbackClipEndWaitStart) {
                playbackClipEndWaitStart = nil
                advancePlayback(after: clipIdx, total: total)
            }
        } else {
            // 当前片段保持 AVPlayer 原声播放，绝不在片段中途硬切静音导致爆音
            guard !seekChaser.isSeeking else { return }
            let ps = player.currentTime().seconds
            let inClip = ps.isFinite && ps >= clip.srcStart - 0.05 && ps <= clip.srcEnd + 0.25
            if inClip {
                if !isUsingProxy { decodedPreview?.show(ps, fast: false) }
                clock.set(tlStart + min(clip.duration, max(0, ps - clip.srcStart)))
            } else {
                clock.set(min(tlEnd, clock.currentTime + dt))
            }

            if (inClip && ps >= clip.srcEnd - 0.03) || clock.currentTime >= tlEnd - 0.005 {
                advancePlayback(after: clipIdx, total: total)
            }
        }
    }

    static func reachedAudioBoundary(audioTime: Double, playhead: Double, end: Double,
                                     latency: Double, now: Double, waitingSince: inout Double?) -> Bool {
        if audioTime >= end - 0.012 { return true }
        guard playhead >= end - 0.004 else {
            waitingSince = nil
            return false
        }
        if let start = waitingSince { return now - start >= latency + 0.05 }
        waitingSince = now
        return false
    }

    /// PCM 主时钟持续播放。小偏差只微调静音视频的速度，避免反复跳帧。
    private func synchronizeMutedVideo(to seconds: Double, now: CFAbsoluteTime) {
        let drift = seconds - player.currentTime().seconds
        if !drift.isFinite || abs(drift) > 0.22 {
            if now - lastPlaybackDriftSeekTime > 0.40 {
                lastPlaybackDriftSeekTime = now
                seekChaser.show(seconds)
            }
            return
        }
        guard player.timeControlStatus == .playing else { return }
        // 改变 AVPlayer 速率也会重新缓冲。进入与退出纠偏使用不同阈值，避免临界点反复变速。
        if player.rate == 1 {
            if abs(drift) > 0.070 { player.rate = drift > 0 ? 1.08 : 0.92 }
        } else if (player.rate > 1 && drift <= 0.010) || (player.rate < 1 && drift >= -0.010) {
            player.rate = 1
        }
    }

    private func advancePlayback(after clipIdx: Int, total: Double) {
        if let nextIdx = nextPlayableIndex(after: clipIdx) {
            let nextClip = clips[nextIdx]
            let prevClip = clips[clipIdx]
            let nextStart = timelineStart(forClipAt: nextIdx)
            activePlaybackClipIndex = nextIdx
            playbackClipEndWaitStart = nil
            lastPlaybackDriftSeekTime = CFAbsoluteTimeGetCurrent()
            clock.set(nextStart)
            syncActiveClipState()

            let nextCovered = scrubAudio.hasSamples(at: nextClip.srcStart)
            let discontinuous = abs(nextClip.srcStart - prevClip.srcEnd) > 0.05
            if nextCovered {
                activePlaybackUsesScrubAudio = true
                player.isMuted = true
                scrubAudio.jumpPlayback(to: nextClip.srcStart, clipEnd: nextClip.srcEnd)
                if discontinuous { showVideoFrame(at: nextClip.srcStart) }
                if decodedPreview == nil || isUsingProxy { player.play() } else { player.pause() }
            } else {
                let needsAudioSeek = activePlaybackUsesScrubAudio && decodedPreview != nil
                playWithPlayerAudio(at: nextClip.srcStart, seek: discontinuous || needsAudioSeek)
            }
        } else {
            pause()
            currentTime = total
        }
    }

    // MARK: - 精确落帧与停稳调度

    private func cancelFingerHold() {
        #if os(iOS)
        fingerHoldDeadline = nil
        updateDisplayLinkRunning()
        #else
        settleWorkItem?.cancel()
        settleWorkItem = nil
        #endif
    }

    /// 手指按住停稳 120ms：静音音频并补一次精确帧。
    private func scheduleFingerHoldSettle() {
        #if os(iOS)
        fingerHoldDeadline = CACurrentMediaTime() + 0.12
        updateDisplayLinkRunning()
        #else
        cancelFingerHold()
        let work = DispatchWorkItem { [weak self] in self?.settleFingerHold() }
        settleWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
        #endif
    }

    private func settleFingerHold() {
        guard !isPlaying, !isCoastingInertia else { return }
        capturedCoastingVelocityPx = 0
        flywheelStage = 0
        scrubAudio.pause()
        requestExactSettleCoalesced()
    }

    private func requestExactSettleCoalesced() {
        scrubFrameClock = ScrubFrameClock()
        guard let res = currentResolution else { return }
        showVideoFrame(at: res.srcTime)
    }

    /// 显式离散动作（±0.1s 微调、撤销/重做、片段跳转）：精确落帧并同步音频播放头
    private func seekExactNow() {
        guard let res = currentResolution else { return }
        // The source end is exclusive, especially after removing the tail.
        let time = min(res.srcTime, max(res.clip.srcStart, res.clip.srcEnd - 1.0 / 600))
        scrubAudio.jumpTo(seconds: time)
        showVideoFrame(at: time)
    }

    // MARK: - 核心剪辑操作

    enum MarkSide {
        case left
        case right
    }

    /// 区间标删：
    /// - 首次点击：记录当前播放头位置为起点，滑动轨道时实时高亮待删区间
    /// - 再次点击：自动将 [起点, 终点] 区间切分并标记为待删（支持正反向滑动、跨多段切分、自动合并相邻连续待删段，且一步可撤销）
    func toggleRangeMark() {
        if let anchor = markRangeAnchor {
            let startTl = max(0, min(anchor, currentTime))
            let endTl = min(totalDuration, max(anchor, currentTime))
            guard endTl - startTl >= 0.15 else {
                haptics.light()
                toast(L10n.t("toast.range.too_short"))
                return
            }
            applyMarkDeleteRange(startTl: startTl, endTl: endTl)
        } else {
            selectedDeleteIDs = []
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
        var splitClips: [ClipSegment] = []
        var selected = Set<String>()
        var acc = 0.0

        for clip in clips {
            let dur = clip.duration
            let cStart = acc
            let cEnd = acc + dur
            acc = cEnd

            if cEnd <= startTl + 0.000001 || cStart >= endTl - 0.000001 {
                splitClips.append(clip)
                continue
            }

            let leftDur = max(cStart, startTl) - cStart
            let rightDur = cEnd - min(cEnd, endTl)

            guard ![leftDur, rightDur].contains(where: { $0 > 0.000001 && $0 < 0.1 - 0.000001 }) else {
                toast(L10n.t("toast.delete.short_remainder"))
                return
            }
            let midStart = leftDur < 0.000001 ? clip.srcStart : clip.srcStart + leftDur
            let midEnd = rightDur < 0.000001 ? clip.srcEnd : clip.srcEnd - rightDur

            if midStart > clip.srcStart {
                splitClips.append(ClipSegment(
                    id: clip.id,
                    srcStart: clip.srcStart,
                    srcEnd: midStart,
                    markedDelete: clip.markedDelete,
                    tag: ""
                ))
            }

            // Merge only within this selection. Older adjacent marks must
            // survive deletion, as must gaps from previous ripple edits.
            if let last = splitClips.last, selected.contains(last.id),
               abs(last.srcEnd - midStart) < 0.000001 {
                splitClips[splitClips.count - 1].srcEnd = midEnd
            } else {
                let id = ClipSegment.newID()
                selected.insert(id)
                splitClips.append(ClipSegment(id: id, srcStart: midStart, srcEnd: midEnd,
                                              markedDelete: true, tag: ""))
            }

            if midEnd < clip.srcEnd {
                splitClips.append(ClipSegment(
                    id: ClipSegment.newID(),
                    srcStart: midEnd,
                    srcEnd: clip.srcEnd,
                    markedDelete: clip.markedDelete,
                    tag: ""
                ))
            }
        }

        // A short overlap at a cut may join the next selected piece. Check
        // only after merging so we never silently skip part of the selection.
        guard !selected.isEmpty, splitClips.allSatisfy({
            !selected.contains($0.id) || $0.srcEnd - $0.srcStart >= 0.1 - 0.000001
        }) else {
            toast(L10n.t("toast.range.too_short"))
            return
        }
        endTrimBoundary()
        pause()
        markRangeAnchor = nil
        pushHistory()
        clips = splitClips
        selectedDeleteIDs = selected
        currentTime = min(currentTime, totalDuration)
        cutFlashToken += 1
        haptics.notifySuccess()
        toast(L10n.f("toast.range.marked", ClipFlowTheme.fmtShort(startTl), ClipFlowTheme.fmtShort(endTl), endTl - startTl))
    }

    func splitAtPlayhead(markSide: MarkSide? = nil) {
        endTrimBoundary()
        pause()
        markRangeAnchor = nil
        guard let res = currentResolution else { return }
        if res.localOffset < 0.4 || res.duration - res.localOffset < 0.4 {
            toast(L10n.t("toast.split.too_close"))
            haptics.notifyWarning()
            return
        }

        pushHistory()
        let splitSrc = res.srcTime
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
        if let markSide { selectedDeleteIDs = [markSide == .left ? leftClip.id : rightClip.id] }
        currentTime = timelineStart(forClipAt: res.index + 1)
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
        endTrimBoundary()
        pause()
        guard index >= 0 && index < clips.count - 1,
              clips[index].isContinuous(with: clips[index + 1]) else { return }
        markRangeAnchor = nil
        pushHistory()
        var updated = clips
        updated[index].srcEnd = updated[index + 1].srcEnd
        updated[index].markedDelete = updated[index].markedDelete && updated[index + 1].markedDelete
        updated[index].tag = ""
        updated.remove(at: index + 1)
        clips = updated
        haptics.medium()
        toast(L10n.t("toast.merged"))
    }

    private var trimStart: HistorySnapshot?

    func beginTrimBoundary() {
        guard !isTrimmingBoundary else { return }
        trimStart = historySnapshot
        isTrimmingBoundary = true
    }

    func trimBoundary(at boundaryIndex: Int, to newSrc: Double) {
        InteractionGate.shared.markActive()
        guard boundaryIndex >= 0 && boundaryIndex < clips.count - 1 else { return }
        let left = clips[boundaryIndex]
        let right = clips[boundaryIndex + 1]
        guard left.isContinuous(with: right) else { return }
        let minSrc = left.srcStart + 0.5
        let maxSrc = right.srcEnd - 0.5
        guard maxSrc >= minSrc else { return }
        let clamped = (max(minSrc, min(maxSrc, newSrc)) * 100).rounded() / 100
        guard abs(clamped - left.srcEnd) > 0.0001 || abs(clamped - right.srcStart) > 0.0001 else {
            return
        }
        var updated = clips
        updated[boundaryIndex].srcEnd = clamped
        updated[boundaryIndex + 1].srcStart = clamped
        clips = updated
    }

    @discardableResult
    func endTrimBoundary() -> Bool {
        guard let start = trimStart else { return false }
        trimStart = nil
        isTrimmingBoundary = false
        guard start.clips != clips else { return false }
        recordHistory(start)
        schedulePersist()
        schedulePreExport()
        return true
    }

    func toggleMarkDelete(at index: Int) {
        guard index >= 0 && index < clips.count else { return }
        pushHistory()
        clips[index].markedDelete.toggle()
        if clips[index].markedDelete { selectedDeleteIDs = [clips[index].id] }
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
        endTrimBoundary()
        pause()
        markRangeAnchor = nil
        let minSliver = 0.15
        guard let anchorRes = resolve(timelineTime: anchor) else {
            if let idx = resolve(timelineTime: targetTime)?.index {
                toggleMarkDelete(at: idx)
            }
            return
        }

        pushHistory()
        var updated = clips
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
                updated.replaceSubrange(splitIdx...splitIdx, with: [leftClip, rightClip])
                didSplit = true
            }
        }

        let targetIdx: Int?
        if didSplit && targetTime >= anchorRes.tlStart && targetTime <= anchorRes.tlEnd {
            targetIdx = targetTime < anchor ? splitIdx : splitIdx + 1
        } else {
            targetIdx = resolve(timelineTime: targetTime).map {
                didSplit && $0.index > splitIdx ? $0.index + 1 : $0.index
            }
        }

        guard let idx = targetIdx, idx >= 0, idx < updated.count else { return }
        updated[idx].markedDelete.toggle()
        clips = updated
        if clips[idx].markedDelete { selectedDeleteIDs = [clips[idx].id] }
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

    nonisolated static func smartSegments(duration: Double, silence: [(Double, Double)]) -> [ClipSegment] {
        var clips = [ClipSegment]()
        var cursor = 0.0
        func append(until end: Double, deleting: Bool) {
            guard end > cursor else { return }
            clips.append(ClipSegment(id: ClipSegment.newID(), srcStart: cursor, srcEnd: end,
                                     markedDelete: deleting, tag: L10n.t(deleting ? "clip.tag.silence" : "clip.tag.keep")))
            cursor = end
        }
        for (start, end) in silence {
            // Keep 100 ms around speech, including fragments shorter than the
            // timeline's minimum clip duration. Never advance past a skipped gap.
            let left = start <= 0 ? 0 : start + 0.1
            let right = end >= duration ? duration : end - 0.1
            guard left >= cursor, right - left >= 0.4 else { continue }
            append(until: left, deleting: false)
            append(until: right, deleting: true)
        }
        append(until: duration, deleting: false)
        return clips
    }

    nonisolated static func markSilence(in clips: [ClipSegment], silence: [(Double, Double)]) -> [ClipSegment] {
        clips.flatMap { clip -> [ClipSegment] in
            guard !clip.markedDelete else { return [clip] }
            let local = silence.compactMap { start, end -> (Double, Double)? in
                guard start < clip.srcEnd, end > clip.srcStart else { return nil }
                return (max(0, start - clip.srcStart), min(clip.duration, end - clip.srcStart))
            }
            guard !local.isEmpty else { return [clip] }
            var parts = smartSegments(duration: clip.duration, silence: local)
            guard parts.contains(where: { $0.markedDelete }) else { return [clip] }
            for i in parts.indices {
                parts[i].srcStart += clip.srcStart
                parts[i].srcEnd += clip.srcStart
            }
            parts[0].id = clip.id
            return parts
        }
    }

    func smartMarkWaste() {
        guard canSmartMark, !isAnalyzingWave, !waveform.isEmpty else {
            toast(L10n.t("toast.wave.analyzing"))
            return
        }
        let duration = sourceDuration
        let peaks = MediaEngine.silencePeaks(waveform, duration: duration)
        let silentRanges = MediaEngine.detectSilentRanges(waveform: peaks, duration: duration)
        guard !silentRanges.isEmpty else {
            toast(L10n.t("toast.smart.none"))
            return
        }

        // Work only inside retained source spans. Rebuilding the original
        // timeline here would resurrect every previous ripple deletion.
        let previouslyMarked = deletedDuration
        let originalCount = markedDeleteCount
        let newClips = Self.markSilence(in: clips, silence: silentRanges)
        guard newClips != clips, newClips.contains(where: { $0.markedDelete }),
              newClips.contains(where: { !$0.markedDelete }) else {
            toast(L10n.t("toast.smart.none"))
            return
        }
        pause()
        cancelInertia()
        markRangeAnchor = nil
        pushHistory()
        clips = newClips
        currentTime = min(currentTime, totalDuration)
        seekExactNow()
        let saved = deletedDuration - previouslyMarked
        haptics.notifySuccess()
        toast(L10n.f("toast.smart.done", markedDeleteCount - originalCount, saved))
    }

    func invertAllMarks() {
        pushHistory()
        var updated = clips
        for i in updated.indices {
            updated[i].markedDelete.toggle()
        }
        clips = updated
        syncActiveClipState()
        haptics.light()
        toast(L10n.t("toast.inverted"))
    }

    func clearAllMarks() {
        pushHistory()
        var updated = clips
        for i in updated.indices {
            updated[i].markedDelete = false
        }
        clips = updated
        syncActiveClipState()
        haptics.light()
        toast(L10n.t("toast.cleared"))
    }

    func resetAllCuts() {
        guard hasAnyCuts else {
            toast(L10n.t("toast.reset_cuts.none"))
            return
        }
        pause()
        cancelInertia()
        markRangeAnchor = nil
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

    var canDeleteImmediately: Bool {
        !isExporting && !isTrimmingBoundary &&
            (isMarkingRange || (!selectedDeleteIDs.isEmpty && selectedDeleteIDs.count < clips.count))
    }

    func deleteImmediately() {
        guard canDeleteImmediately else { return }
        guard let anchor = markRangeAnchor else {
            let indices = IndexSet(clips.indices.filter {
                clips[$0].markedDelete && selectedDeleteIDs.contains(clips[$0].id)
            })
            guard indices.count == selectedDeleteIDs.count else { return }
            removeClips(at: indices)
            return
        }

        let lower = min(anchor, currentTime)
        let upper = max(anchor, currentTime)
        guard upper - lower >= 0.15 else {
            toast(L10n.t("toast.range.too_short"))
            return
        }
        var kept: [ClipSegment] = []
        var start = 0.0
        for clip in clips {
            let end = start + clip.duration
            defer { start = end }
            guard lower < end, upper > start else {
                kept.append(clip)
                continue
            }
            let left = max(0, lower - start)
            let right = max(0, end - upper)
            // A shorter remainder would be inflated by ClipSegment.duration.
            // Never silently delete material outside the selected range.
            guard ![left, right].contains(where: { $0 > 0.000001 && $0 < 0.1 - 0.000001 }) else {
                toast(L10n.t("toast.delete.short_remainder"))
                return
            }
            if left > 0.000001 {
                var part = clip
                part.srcEnd = clip.srcStart + left
                kept.append(part)
            }
            if right > 0.000001 {
                var part = clip
                if left > 0.000001 { part.id = ClipSegment.newID() }
                part.srcStart = clip.srcEnd - right
                kept.append(part)
            }
        }
        applyDeletion(keeping: kept, playhead: lower)
    }

    func deleteClip(id: String) {
        guard !isExporting, !isTrimmingBoundary,
              let index = clips.firstIndex(where: { $0.id == id }) else { return }
        removeClips(at: IndexSet(integer: index))
    }

    func executeBatchDelete() {
        let indices = IndexSet(clips.indices.filter { clips[$0].markedDelete })
        guard !indices.isEmpty else {
            toast(L10n.t("toast.batch.none_marked"))
            return
        }
        removeClips(at: indices, batch: true)
    }

    private func removeClips(at indices: IndexSet, batch: Bool = false) {
        guard let current = currentResolution else { return }
        var kept = [ClipSegment]()
        var playhead = 0.0
        for (index, clip) in clips.enumerated() where !indices.contains(index) {
            if index < current.index { playhead += clip.duration }
            if index == current.index { playhead += current.localOffset }
            kept.append(clip)
        }
        applyDeletion(keeping: kept, playhead: playhead, batchCount: batch ? indices.count : nil)
    }

    private func applyDeletion(keeping kept: [ClipSegment], playhead: Double, batchCount: Int? = nil) {
        endTrimBoundary()
        guard !kept.isEmpty else {
            toast(L10n.t("toast.keep_at_least_one"))
            haptics.notifyWarning()
            return
        }
        let previousDuration = totalDuration
        pause()
        cancelInertia()
        markRangeAnchor = nil
        pushHistory()
        clips = kept
        currentTime = min(playhead, totalDuration)
        seekExactNow()
        haptics.notifySuccess()
        let removed = previousDuration - totalDuration
        if let batchCount {
            showBatchModal = false
            toast(L10n.f("toast.batch.deleted", batchCount, removed))
        } else {
            toast(L10n.f("toast.delete.done", removed))
        }
    }

    func jumpToClip(at index: Int) {
        guard index >= 0 && index < clips.count else { return }
        selectedDeleteIDs = clips[index].markedDelete ? [clips[index].id] : []
        let start = timelineStart(forClipAt: index)
        let dur = clips[index].duration
        currentTime = start + min(0.2, dur / 2)
        seekExactNow()
        haptics.light()
        toast(L10n.f("toast.jumped_to_clip", index + 1))
    }

    /// 立即跳转到时间轴指定位置（用于待删区域超出视口边缘或点击全片指示条时一键跳转）
    func jumpToTimelineTime(_ targetTime: Double, haptic: Bool = true) {
        pause()
        cancelInertia()
        scrubAudio.scheduleStop()
        currentTime = max(0, min(totalDuration, targetTime))
        seekExactNow()
        if haptic { haptics.light() }
    }

    // MARK: - 后台分片断点导出流程（不阻塞剪辑）

    func returnHome(onClose: () -> Void) {
        guard !isTornDown else { return }
        teardown()
        onClose()
    }

    private var preferenceObserver: AnyCancellable?
    private var preparingExport = false

    func startExport(to destination: ExportDestination, manager: ExportManager? = nil, onCloseEditor: () -> Void) async {
        guard !isTornDown, !preparingExport else { return }
        preparingExport = true
        defer { preparingExport = false }
        let snapshot = clips
        let replace = deleteOriginalAfterExport
        let bySegment = exportBySegment
        let kept = clips.filter { !$0.markedDelete }
        guard !kept.isEmpty else {
            toast(L10n.t("toast.keep_at_least_one"))
            return
        }

        let manager = manager ?? .shared
        let destType: String
        switch destination {
        case .photos: destType = "photos"
        case .originalFolder: destType = "folder"
        }

        if bySegment {
            let rawBase = project.originalBaseName ?? project.title
            var queuedJobs: [ExportJob] = []
            for (index, clip) in kept.enumerated() {
                let queued: ExportJob
                do {
                    queued = try await manager.enqueueChecked(
                        project: project,
                        sourceURL: videoURL,
                        keptClips: [clip],
                        destination: destination,
                        // 分段导出期间禁止单个分段任务提前删除原文件，以免后续分段读取失败
                        deleteOriginalAfterExport: false,
                        baseFileNameOverride: "\(rawBase)_\(index)",
                        titleOverride: "\(project.title)_\(index)",
                        stillCurrent: { !self.isTornDown && self.clips == snapshot && self.exportBySegment == bySegment }
                    )
                } catch {
                    guard !isTornDown else { return }
                    haptics.notifyWarning()
                    switch error {
                    case ExportManager.EnqueueError.manifest: toast(L10n.t("export.error.save_manifest"))
                    case ExportManager.EnqueueError.sourceChanged: toast(L10n.t("export.error.source_identity_mismatch"))
                    default: toast(L10n.t("export.error.source_unavailable"))
                    }
                    if queuedJobs.isEmpty { return }
                    break
                }
                queuedJobs.append(queued)
                let exportSnap = ExportClipSnapshot(
                    id: queued.id,
                    exportedAt: Date(),
                    clips: snapshot,
                    currentTime: currentTime,
                    selectedDeleteIDs: selectedDeleteIDs,
                    destinationType: destType,
                    outputFileName: nil
                )
                exportSnapshots.removeAll { $0.id == exportSnap.id }
                exportSnapshots.insert(exportSnap, at: 0)
                persistExportSnapshot?(exportSnap)
            }
            guard !queuedJobs.isEmpty else { return }
            showBatchModal = false
            haptics.notifySuccess()
            if returnHomeAfterExport {
                returnHome(onClose: onCloseEditor)
            } else {
                flushPersist()
                toast(L10n.f("export.toast.queued_segments", queuedJobs.count))
            }
            return
        }

        let previous = manager.jobs.map(\.id)
        let queued: ExportJob
        do {
            queued = try await manager.enqueueChecked(
                project: project,
                sourceURL: videoURL,
                keptClips: kept,
                destination: destination,
                deleteOriginalAfterExport: replace,
                stillCurrent: { !self.isTornDown && self.clips == snapshot && self.deleteOriginalAfterExport == replace }
            )
        } catch {
            guard !isTornDown else { return }
            haptics.notifyWarning()
            switch error {
            case ExportManager.EnqueueError.manifest: toast(L10n.t("export.error.save_manifest"))
            case ExportManager.EnqueueError.sourceChanged: toast(L10n.t("export.error.source_identity_mismatch"))
            default: toast(L10n.t("export.error.source_unavailable"))
            }
            return
        }
        if previous.contains(queued.id) {
            haptics.notifyWarning()
            toast(L10n.t("export.error.already_queued"))
            return
        }
        let exportSnap = ExportClipSnapshot(
            id: queued.id,
            exportedAt: Date(),
            clips: snapshot,
            currentTime: currentTime,
            selectedDeleteIDs: selectedDeleteIDs,
            destinationType: destType,
            outputFileName: nil
        )
        exportSnapshots.removeAll { $0.id == exportSnap.id }
        exportSnapshots.insert(exportSnap, at: 0)
        persistExportSnapshot?(exportSnap)
        showBatchModal = false
        haptics.notifySuccess()
        if returnHomeAfterExport {
            // The queue owns the job. The same exit as Back persists edits and releases playback.
            returnHome(onClose: onCloseEditor)
        } else {
            flushPersist()
            toast(L10n.t("export.toast.queued"))
        }
    }

    func finishExportAndClose(onCloseEditor: () -> Void) {
        exportTask?.cancel()
        let wasError = exportError != nil
        let deletedOriginal = didDeleteOriginalOnExport
        isExporting = false
        showBatchModal = false
        if !wasError && deletedOriginal {
            returnHome(onClose: onCloseEditor)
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
