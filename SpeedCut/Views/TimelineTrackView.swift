import SwiftUI
import Accelerate
#if os(iOS)
import UIKit
import UIKit.UIGestureRecognizerSubclass
#endif

/// Screen columns are anchored to the clip, so scrolling never changes the
/// audio represented by a column. Never join two clips across a cut.
enum TimelineWaveform {
    static func path(peaks: [Float], binsPerSecond: Double, sourceStart: Double,
                     clipX: CGFloat, pointsPerSecond: CGFloat, visible: CGRect, gain: Float = 1) -> CGPath {
        let path = CGMutablePath()
        guard !peaks.isEmpty, binsPerSecond > 0, pointsPerSecond > 0, visible.width > 0 else { return path }
        let center = visible.midY
        let height = max(0, visible.height / 2 - 5)
        let step: CGFloat = 0.65
        let binsPerPoint = binsPerSecond / pointsPerSecond
        let origin = sourceStart * binsPerSecond
        let limit = min(visible.maxX, clipX + (Double(peaks.count) - origin) / binsPerPoint)
        guard limit > visible.minX else { return path }
        var x = clipX + floor((visible.minX - clipX) / step) * step
        var points: [CGPoint] = []
        points.reserveCapacity(Int((limit - visible.minX) / step) + 2)
        while x < limit {
            let right = min(x + step, limit)
            let first = max(0, Int(floor(origin + (x - clipX) * binsPerPoint)))
            let end = min(peaks.count, Int(ceil(origin + (right - clipX) * binsPerPoint)))
            if end > first {
                // Peak preserves brief attacks. RMS over the same bins shows
                // sustained sound without letting one spike fill the column.
                var peak: Float = 0
                var rms: Float = 0
                if end - first > 32 {
                    // A single column may span seconds or minutes in overview.
                    peaks.withUnsafeBufferPointer { buffer in
                        guard let samples = buffer.baseAddress?.advanced(by: first) else { return }
                        let count = vDSP_Length(end - first)
                        vDSP_maxv(samples, 1, &peak, count)
                        vDSP_rmsqv(samples, 1, &rms, count)
                    }
                } else {
                    var power: Float = 0
                    for i in first..<end {
                        let value = peaks[i]
                        peak = max(peak, value)
                        power += value * value
                    }
                    rms = sqrt(power / Float(end - first))
                }
                let level = min(1, CGFloat((0.4 * peak + 0.6 * rms) * gain))
                points.append(CGPoint(x: (x + right) / 2, y: height * level))
            }
            x += step
        }
        guard let first = points.first, let last = points.last else { return path }
        // Round only adjacent screen columns. Silent bins stay on the axis.
        path.move(to: CGPoint(x: visible.minX, y: center - first.y))
        var previous = first
        for point in points.dropFirst() {
            path.addQuadCurve(to: CGPoint(x: (previous.x + point.x) / 2, y: center - (previous.y + point.y) / 2),
                              control: CGPoint(x: previous.x, y: center - previous.y))
            previous = point
        }
        path.addLine(to: CGPoint(x: limit, y: center - last.y))
        path.addLine(to: CGPoint(x: limit, y: center + last.y))
        for point in points.dropLast().reversed() {
            path.addQuadCurve(to: CGPoint(x: (previous.x + point.x) / 2, y: center + (previous.y + point.y) / 2),
                              control: CGPoint(x: previous.x, y: center + previous.y))
            previous = point
        }
        path.addLine(to: CGPoint(x: visible.minX, y: center + first.y))
        path.closeSubpath()
        return path
    }
}

/// Owned by one editor. Only the current viewport is retained, never a whole
/// zoomed-in timeline. Replacing clips or finished PCM peaks invalidates it.
@MainActor
final class TimelineWaveformCache {
    private var track: CGRect = .null
    private var viewportWidth: CGFloat = 0
    private var envelopes: [Int: CGPath] = [:]
    #if SPEEDCUT_REVIEW
    private(set) var buildCount = 0
    #endif

    func invalidate() {
        envelopes.removeAll(keepingCapacity: true)
    }

    func prepare(track: CGRect, viewportWidth: CGFloat) {
        guard track != self.track || viewportWidth != self.viewportWidth else { return }
        self.track = track
        self.viewportWidth = viewportWidth
        invalidate()
    }

    func path(for index: Int, build: () -> CGPath) -> CGPath {
        if let cached = envelopes[index] { return cached }
        #if SPEEDCUT_REVIEW
        buildCount += 1
        #endif
        let result = build()
        envelopes[index] = result
        return result
    }
}

struct TimelineLayout {
    let width: CGFloat
    let offset: CGFloat
    let playhead: CGFloat

    init(viewport: CGFloat, manualWidth: CGFloat, duration: Double, time: Double, fit: Bool) {
        width = fit ? viewport : manualWidth
        let progress = min(1, max(0, time / duration))
        playhead = fit ? progress * width : viewport / 2
        offset = fit ? 0 : playhead - progress * width
    }

    static func rulerStep(pointsPerSecond: Double) -> Double {
        let minimum = 76 / pointsPerSecond
        let steps = [0.1, 0.2, 0.5, 1, 2, 5, 10, 15, 30, 60, 120, 300, 600, 900, 1800, 3600]
        return steps.first(where: { $0 >= minimum }) ?? ceil(minimum / 3600) * 3600
    }
}

struct TimelineOverviewMetrics: Equatable {
    let progress: Double
    let percent: Int
    let activeClipStart: Double
    let activeClipEnd: Double
    let activeClipMarkedDelete: Bool
    let hasMultipleClips: Bool

    init(time: Double, duration: Double, clips: [ClipSegment]) {
        let safeDuration = max(0.1, duration)
        let clampedTime = min(safeDuration, max(0.0, time))
        let clampedProgress = clampedTime / safeDuration
        self.progress = clampedProgress
        self.percent = Int((clampedProgress * 100.0).rounded())
        self.hasMultipleClips = clips.count > 1

        var acc = 0.0
        var foundStart = 0.0
        var foundEnd = safeDuration
        var foundMarked = false
        for (idx, clip) in clips.enumerated() {
            let start = acc
            let end = acc + clip.duration
            acc = end
            let isLast = idx == clips.count - 1
            if clampedTime < end || isLast {
                foundStart = start
                foundEnd = end
                foundMarked = clip.markedDelete
                break
            }
        }
        self.activeClipStart = min(1.0, max(0.0, foundStart / safeDuration))
        self.activeClipEnd = min(1.0, max(self.activeClipStart, foundEnd / safeDuration))
        self.activeClipMarkedDelete = foundMarked
    }

    static func targetTime(forX x: CGFloat, barWidth: CGFloat, duration: Double) -> Double {
        let safeWidth = max(1, barWidth)
        let ratio = min(1.0, max(0.0, Double(x / safeWidth)))
        return ratio * max(0.1, duration)
    }
}

struct TimelineTrackView: View {
    @ObservedObject var vm: EditorViewModel
    @ObservedObject var clock: PlayheadClock
    @ObservedObject private var preview: WaveformPreview

    let blocked: Bool
    @GestureState private var draggingBoundary = false

    init(vm: EditorViewModel, clock: PlayheadClock, blocked: Bool = false) {
        self.blocked = blocked
        self.vm = vm
        self.clock = clock
        self.preview = vm.wavePreview
    }

    @State private var showWaveProgress = false
    @State private var isTouchActive = false
    @State private var isDraggingTrack = false
    @State private var wasCoastingOnTouchDown = false
    @State private var maxTouchTravel: CGFloat = 0
    @State private var lastDragTranslationX: CGFloat = 0
    @State private var lastTouchTimestamp: CFAbsoluteTime = 0
    @State private var emaFingerPtsPerSec: Double = 0

    @State private var isPinching = false
    @State private var pinchStartZoom: Double = 1.0

    @State private var activeBoundaryIndex: Int?
    @State private var boundaryStartSrc: Double = 0
    @State private var isDraggingOverviewBar = false

    @State private var cutFlashOpacity: Double = 0
    @State private var cutFlashScaleX: CGFloat = 1
    #if os(macOS)
    @State private var reader = FilmstripReader()
    @State private var frames: [Double: CGImage] = [:]
    @State private var isHoveringTrack = false
    @State private var isHoveringHandle = false
    #endif

    var body: some View {
        GeometryReader { geo in
            let viewportW = max(1, geo.size.width)
            let total = vm.totalDuration
            let curTime = clock.currentTime
            let loadingWave = vm.isLoadingVideo
            let layout = TimelineLayout(viewport: viewportW, manualWidth: vm.trackWidthPt,
                                        duration: total, time: curTime, fit: vm.fitsTimeline)
            let trackW = layout.width
            let offsetX = layout.offset
            #if os(macOS)
            let tiles = TimelineFilmstrip.tiles(clips: vm.clips, offset: offsetX, viewport: viewportW,
                                                scale: max(1, trackW) / max(0.1, total))
            #endif
            let indicatorH: CGFloat = 16
            let timelineH = max(64, geo.size.height - indicatorH)
            let metrics = TimelineOverviewMetrics(
                time: curTime,
                duration: total,
                clips: vm.clips
            )
            let contentTop: CGFloat = 18
            let contentBottom: CGFloat = 16
            let trackH = max(48, timelineH - contentTop - contentBottom)

            VStack(spacing: 0) {
                overviewIndicatorBar(metrics: metrics, total: total)
                    .frame(width: viewportW, height: indicatorH)

                ZStack(alignment: .topLeading) {
                // 单张视口尺寸 Canvas：仅渲染当前可见窗口内的刻度、胶片缩略图、波形、片段遮罩与拼接标记
                // 统一使用零死区手势同时处理「极慢速 1:1 搓轨」与「轻点片段切换标删」，彻底消除多手势竞争与 6pt 启动死区
                Canvas { ctx, size in
                    #if os(macOS)
                    TimelineFilmstrip.draw(tiles, frames: frames, in: &ctx, top: contentTop,
                                           track: CGRect(x: offsetX, y: contentTop, width: trackW, height: trackH))
                    #endif
                    drawTimeline(
                        ctx: &ctx,
                        viewportSize: size,
                        offsetX: offsetX,
                        trackW: trackW,
                        contentTop: contentTop,
                        trackH: trackH,
                        total: total
                    )
                }
                .frame(width: viewportW, height: timelineH)
                .overlay {
                    if let anchor = vm.markRangeAnchor {
                        Canvas { ctx, size in
                            drawRange(ctx: &ctx, viewportW: size.width, offsetX: offsetX,
                                      safeTrackW: max(1, trackW), contentTop: contentTop, trackH: trackH,
                                      safeTotal: max(0.1, total), anchor: anchor, curTime: curTime)
                        }
                        .allowsHitTesting(false)
                    }
                }
                #if os(macOS)
                .task(id: tiles.map(\.time)) {
                    let times = Set(tiles.map(\.time))
                    frames = frames.filter { times.contains($0.key) }
                    for tile in tiles where frames[tile.time] == nil {
                        guard !Task.isCancelled else { return }
                        let image = await reader.frame(url: vm.videoURL, time: tile.time)
                        guard !Task.isCancelled else { return }
                        if let image { frames[tile.time] = image }
                    }
                }
                #endif
                .background(ClipFlowTheme.bgTrack)
                .contentShape(Rectangle())
                #if os(iOS)
                .overlay(
                    TrackTouchDownMonitor(
                        onTouchDown: {
                            handleTrackTouchDown(now: CFAbsoluteTimeGetCurrent())
                        },
                        onTouchUp: {
                            if isTouchActive && !isDraggingTrack {
                                let shouldBrake = wasCoastingOnTouchDown
                                isTouchActive = false
                                wasCoastingOnTouchDown = false
                                maxTouchTravel = 0
                                if shouldBrake {
                                    vm.brakeAndSettle()
                                }
                            }
                        }
                    )
                )
                #endif
                .gesture(
                    scrubAndTapGesture(
                        offsetX: offsetX,
                        trackW: Double(trackW),
                        contentTop: contentTop,
                        trackH: trackH,
                        total: total
                    )
                )
                .simultaneousGesture(pinchGesture)
                #if os(macOS)
                .onHover { hovering in
                    isHoveringTrack = hovering
                    updateTrackCursor()
                }
                .overlay {
                    if !blocked {
                        MacTrackScrollMonitor(
                            onScroll: { deltaX, deltaY, isZoom in
                                if isZoom {
                                    vm.pause()
                                    vm.cancelInertia()
                                    let factor = exp(deltaY * 0.015)
                                    vm.setZoom(vm.zoom * factor, showHud: true)
                                } else {
                                    let rawDelta = abs(deltaX) > abs(deltaY) ? deltaX : -deltaY
                                    guard abs(rawDelta) > 0.1 else { return }
                                    vm.scrubStep(
                                        deltaDx: rawDelta,
                                        dt: 1.0 / 60.0,
                                        fingerPtsPerSec: rawDelta * 60.0,
                                        trackW: max(1, Double(trackW)),
                                        total: total
                                    )
                                }
                            },
                            onScrollEnded: {
                                vm.brakeAndSettle()
                            }
                        )
                        .allowsHitTesting(false)
                    }
                }
                #endif

                // In overview, handles can overlap entire short clips. Keep
                // the full waveform available for direct pointer positioning.
                if !vm.fitsTimeline {
                    visibleSplitHandles(viewportW: viewportW, offsetX: offsetX, trackW: trackW,
                                        contentTop: contentTop, trackH: trackH, total: total)
                }

                // 切割白光闪烁
                Rectangle()
                    .fill(Color.white)
                    .frame(width: 4, height: timelineH)
                    .scaleEffect(x: cutFlashScaleX, y: 1)
                    .opacity(cutFlashOpacity)
                    .position(x: layout.playhead, y: timelineH / 2)
                    .allowsHitTesting(false)

                playheadView(height: timelineH, x: layout.playhead, viewport: viewportW)
                    .position(x: layout.playhead, y: timelineH / 2)

                // 当待删区域（实时区间标记或已标删片段）超出屏幕左/右侧时，在屏幕最左/最右边缘提供一键跳转至开始/结束位置
                offscreenMarkedJumpButtons(
                    viewportW: viewportW,
                    offsetX: offsetX,
                    trackW: trackW,
                    contentTop: contentTop,
                    trackH: trackH,
                    total: total,
                    curTime: curTime
                )

                // 初始化波形分析提示（居中悬浮在滑轨波形区，不拦截搓轨手势）
                if loadingWave && showWaveProgress {
                    HStack(spacing: 6) {
                        ProgressView()
                            .scaleEffect(0.65)
                            .tint(.white)
                        Text(L10n.t("preview.analyzing_wave"))
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(ClipFlowTheme.textPrimary)
                    }
                    .padding(.horizontal, 11)
                    .padding(.vertical, 5)
                    .background(.ultraThinMaterial)
                    .background(Color(hex: 0x14141C, opacity: 0.82))
                    .overlay(
                        Capsule().stroke(ClipFlowTheme.borderStrong, lineWidth: 1)
                    )
                    .clipShape(Capsule())
                    .shadow(color: .black.opacity(0.55), radius: 8, y: 2)
                    .position(x: viewportW / 2, y: contentTop + trackH / 2)
                    .allowsHitTesting(false)
                    .transition(.opacity)
                }

                // 缩放毛玻璃悬浮 HUD
                if vm.showZoomHud {
                    HStack(spacing: 4) {
                        Text("🤏 \(String(format: "%.3gx", vm.zoom)) · \(vm.zoomLabel)")
                            .font(ClipFlowTheme.mono(10, weight: .bold))
                            .foregroundStyle(.white)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(.ultraThinMaterial)
                    .background(Color(hex: 0x181820, opacity: 0.7))
                    .overlay(
                        Capsule().stroke(Color.white.opacity(0.18), lineWidth: 1)
                    )
                    .clipShape(Capsule())
                    .shadow(color: .black.opacity(0.55), radius: 8, y: 3)
                    .position(x: viewportW / 2, y: 18)
                    .allowsHitTesting(false)
                    .transition(.opacity.combined(with: .scale(scale: 0.94)))
                }
                }
                .frame(width: viewportW, height: timelineH)
                .clipped()
            }
            .onChange(of: draggingBoundary) { _, dragging in
                if !dragging { finishTrim() }
            }
            .onChange(of: vm.isTrimmingBoundary) { _, active in
                if !active { activeBoundaryIndex = nil }
            }
            .onChange(of: blocked) { _, open in
                if open { finishTrim() }
            }
            .onDisappear {
                finishTrim()
                #if os(macOS)
                if isHoveringTrack || isHoveringHandle { NSCursor.arrow.set() }
                #endif
            }
            .task(id: loadingWave) {
                // Avoid flashing a spinner over the playhead for fast segment reads.
                showWaveProgress = false
                guard loadingWave else { return }
                try? await Task.sleep(for: .milliseconds(180))
                if !Task.isCancelled { showWaveProgress = true }
            }
            .onChange(of: viewportW, initial: true) { _, width in
                vm.requestVisibleWaveform(width: width)
            }
            .onChange(of: Int(curTime)) { _, _ in
                vm.requestVisibleWaveform()
            }
            .onChange(of: vm.cutFlashToken) { _, _ in
                triggerCutFlash()
            }
        }
    }

    // MARK: - 全片进度细小指示条

    private func overviewIndicatorBar(metrics: TimelineOverviewMetrics, total: Double) -> some View {
        HStack(spacing: 6) {
            GeometryReader { barGeo in
                Canvas { ctx, size in
                    let barH: CGFloat = 3
                    let midY = size.height / 2
                    let barY = midY - barH / 2
                    let fullRect = CGRect(x: 0, y: barY, width: size.width, height: barH)
                    ctx.fill(Capsule().path(in: fullRect), with: .color(Color.white.opacity(0.14)))

                    let progW = size.width * CGFloat(metrics.progress)
                    if progW > 0.5 {
                        let progRect = CGRect(x: 0, y: barY, width: progW, height: barH)
                        let progColor = metrics.hasMultipleClips
                            ? Color.white.opacity(0.28)
                            : ClipFlowTheme.playheadRed.opacity(0.65)
                        ctx.fill(Capsule().path(in: progRect), with: .color(progColor))
                    }

                    if metrics.hasMultipleClips {
                        let clipX = size.width * CGFloat(metrics.activeClipStart)
                        let clipW = max(3, size.width * CGFloat(metrics.activeClipEnd - metrics.activeClipStart))
                        let clipRect = CGRect(x: clipX, y: barY, width: min(clipW, size.width - clipX), height: barH)
                        let clipColor = metrics.activeClipMarkedDelete
                            ? ClipFlowTheme.iosRed.opacity(0.65)
                            : ClipFlowTheme.iosBlue.opacity(0.88)
                        ctx.fill(Capsule().path(in: clipRect), with: .color(clipColor))
                    }

                    let markerW: CGFloat = 3
                    let markerH: CGFloat = 7
                    let markerCenterX = min(size.width - markerW / 2, max(markerW / 2, progW))
                    let markerRect = CGRect(
                        x: markerCenterX - markerW / 2,
                        y: midY - markerH / 2,
                        width: markerW,
                        height: markerH
                    )
                    ctx.fill(Capsule().path(in: markerRect), with: .color(ClipFlowTheme.playheadRed))
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            guard !blocked else { return }
                            let target = TimelineOverviewMetrics.targetTime(
                                forX: value.location.x,
                                barWidth: barGeo.size.width,
                                duration: total
                            )
                            let shouldHaptic = !isDraggingOverviewBar
                            isDraggingOverviewBar = true
                            vm.jumpToTimelineTime(target, haptic: shouldHaptic)
                        }
                        .onEnded { value in
                            defer { isDraggingOverviewBar = false }
                            guard !blocked else { return }
                            let target = TimelineOverviewMetrics.targetTime(
                                forX: value.location.x,
                                barWidth: barGeo.size.width,
                                duration: total
                            )
                            vm.jumpToTimelineTime(target, haptic: !isDraggingOverviewBar)
                        }
                )
            }
            .frame(maxWidth: .infinity)
            .frame(height: 16)

            Text("\(metrics.percent)%")
                .font(ClipFlowTheme.mono(8.5, weight: .semibold))
                .foregroundStyle(ClipFlowTheme.textSecondary)
                .frame(minWidth: 26, alignment: .trailing)
                .allowsHitTesting(false)
        }
        .padding(.horizontal, 10)
    }

    // MARK: - 视口窗口 Canvas 绘制

    private func drawTimeline(
        ctx: inout GraphicsContext,
        viewportSize: CGSize,
        offsetX: CGFloat,
        trackW: CGFloat,
        contentTop: CGFloat,
        trackH: CGFloat,
        total: Double
    ) {
        let viewportW = viewportSize.width
        let safeTotal = max(0.1, total)
        let safeTrackW = max(1, trackW)

        let tMin = max(0, Double(-offsetX / safeTrackW) * safeTotal)
        let tMax = min(safeTotal, Double((viewportW - offsetX) / safeTrackW) * safeTotal)

        // 1. 刻度尺（仅绘制可见时间范围）
        let majorStep: Double
        let minorStep: Double
        if vm.fitsTimeline || vm.zoom < 0.5 {
            majorStep = TimelineLayout.rulerStep(pointsPerSecond: safeTrackW / safeTotal)
            minorStep = majorStep / 5
        } else if vm.zoom >= 6.0 { majorStep = 0.5; minorStep = 0.1 }
        else if vm.zoom >= 4.0 { majorStep = 1.0; minorStep = 0.5 }
        else if vm.zoom >= 2.0 { majorStep = 2.0; minorStep = 0.5 }
        else if vm.zoom >= 0.9 { majorStep = 5.0; minorStep = 1.0 }
        else { majorStep = 10.0; minorStep = 5.0 }

        let firstIdx = max(0, Int(floor(tMin / minorStep)))
        let lastIdx = Int(ceil(tMax / minorStep))
        let rulerBottomY = contentTop - 2

        for idx in firstIdx...max(firstIdx, lastIdx) {
            let sec = (Double(idx) * minorStep * 100).rounded() / 100
            if sec > safeTotal + 0.01 { break }
            let x = offsetX + CGFloat(sec / safeTotal) * safeTrackW
            guard x >= -40 && x <= viewportW + 40 else { continue }
            let ratio = sec / majorStep
            let isMajor = abs(ratio - ratio.rounded()) < 0.01
            if isMajor {
                if vm.fitsTimeline && x > viewportW - 58 { continue }
                let labelText = Self.formatRulerLabel(sec: sec, majorStep: majorStep)
                let t = Text(labelText)
                    .font(ClipFlowTheme.mono(9, weight: .medium))
                    .foregroundColor(ClipFlowTheme.textMuted)
                ctx.draw(t, at: CGPoint(x: x + 2, y: rulerBottomY - 6), anchor: .leading)
            } else {
                ctx.fill(
                    Path(CGRect(x: x, y: rulerBottomY - 4, width: 1, height: 4)),
                    with: .color(Color.white.opacity(0.2))
                )
            }
        }

        // 使用单次 value-copy clip 避免离屏 drawLayer 开销
        let trackRect = CGRect(x: offsetX, y: contentTop, width: safeTrackW, height: trackH)
        let trackPath = RoundedRectangle(cornerRadius: 9).path(in: trackRect)
        #if os(macOS)
        let waveY = contentTop + TimelineFilmstrip.height
        #else
        let waveY = contentTop
        #endif
        let waveH = trackH - (waveY - contentTop)

        do {
            var layerCtx = ctx
            layerCtx.clip(to: trackPath)

            let clips = vm.clips
            // 轨道底色与中轴参考线
            let visibleTrackLeft = max(0, offsetX)
            let visibleTrackRight = min(viewportW, offsetX + safeTrackW)
            let visibleTrackW = max(0, visibleTrackRight - visibleTrackLeft)

            layerCtx.fill(
                Path(CGRect(x: visibleTrackLeft, y: waveY, width: visibleTrackW, height: waveH)),
                with: .color(ClipFlowTheme.bgWaveform)
            )
            layerCtx.fill(
                Path(CGRect(x: visibleTrackLeft, y: waveY + waveH / 2 - 0.5, width: visibleTrackW, height: 1)),
                with: .color(Color.white.opacity(0.08))
            )

            let cache = vm.waveformCache
            cache.prepare(track: trackRect, viewportWidth: viewportW)
            let binsPerSecond = Double(vm.waveformBinCount) / vm.sourceDuration
            let pointsPerSecond = safeTrackW / safeTotal
            var clipStart = 0.0
            for (index, clip) in clips.enumerated() {
                let dur = clip.duration
                let clipStartX = offsetX + clipStart * pointsPerSecond
                clipStart += dur
                let clipEndX = offsetX + clipStart * pointsPerSecond

                guard clipEndX >= 0 && clipStartX <= viewportW else { continue }

                let visStart = max(clipStartX, 0)
                let visEnd = min(clipEndX, viewportW)
                let visW = visEnd - visStart
                guard visW > 0 else { continue }

                let visRect = CGRect(x: visStart, y: contentTop, width: visW, height: trackH)

                if !vm.waveform.isEmpty {
                    let envelope = cache.path(for: index) {
                        TimelineWaveform.path(peaks: vm.waveform, binsPerSecond: binsPerSecond,
                                              sourceStart: clip.srcStart, clipX: clipStartX,
                                              pointsPerSecond: pointsPerSecond,
                                              visible: CGRect(x: visStart, y: waveY, width: visW, height: waveH))
                    }
                    layerCtx.fill(Path(envelope), with: .color(ClipFlowTheme.waveKeep))
                } else if vm.isAnalyzingWave {
                    let first = preview.index(at: clip.srcStart + (visStart - clipStartX) / pointsPerSecond)
                    let last = preview.index(at: clip.srcStart + (visEnd - clipStartX) / pointsPerSecond)
                    for key in first...last {
                        guard let peaks = preview.segments[key] else { continue }
                        let start = Double(key * preview.segmentSize) / binsPerSecond
                        let x = clipStartX + (start - clip.srcStart) * pointsPerSecond
                        let left = max(x, visStart)
                        guard left < visEnd else { continue }
                        let rect = CGRect(x: left, y: waveY, width: visEnd - left, height: waveH)
                        let envelope = TimelineWaveform.path(peaks: peaks, binsPerSecond: binsPerSecond,
                                                              sourceStart: 0, clipX: x, pointsPerSecond: pointsPerSecond,
                                                              visible: rect, gain: preview.gain)
                        layerCtx.fill(Path(envelope), with: .color(ClipFlowTheme.waveKeep))
                    }
                }

                if clip.markedDelete {
                    var segCtx = layerCtx
                    segCtx.clip(to: Path(visRect))
                    segCtx.fill(Path(visRect), with: .color(ClipFlowTheme.bgPhone.opacity(0.68)))

                    var stripePath = Path()
                    let stripeW: CGFloat = 5
                    let gap: CGFloat = 5
                    let period = stripeW + gap
                    let startX = floor((visRect.minX - trackH) / period) * period
                    var sx = startX
                    while sx < visRect.maxX + period {
                        stripePath.move(to: CGPoint(x: sx, y: visRect.maxY))
                        stripePath.addLine(to: CGPoint(x: sx + stripeW, y: visRect.maxY))
                        stripePath.addLine(to: CGPoint(x: sx + stripeW + trackH, y: visRect.minY))
                        stripePath.addLine(to: CGPoint(x: sx + trackH, y: visRect.minY))
                        stripePath.closeSubpath()
                        sx += period
                    }
                    segCtx.fill(stripePath, with: .color(ClipFlowTheme.iosRed.opacity(0.42)))

                    let fullClipRect = CGRect(x: clipStartX, y: contentTop, width: max(2, clipEndX - clipStartX), height: trackH)
                    let selected = !vm.isMarkingRange && vm.selectedDeleteIDs.contains(clip.id)
                    layerCtx.stroke(
                        Path(fullClipRect.insetBy(dx: 0.75, dy: 0.75)),
                        with: .color(selected ? .white : ClipFlowTheme.iosRed.opacity(0.92)),
                        style: selected ? StrokeStyle(lineWidth: 2) : StrokeStyle(lineWidth: 1.5, dash: [4, 3])
                    )
                } else {
                    layerCtx.fill(
                        Path(CGRect(x: visStart, y: contentTop, width: visW, height: 3)),
                        with: .color(ClipFlowTheme.iosGreen)
                    )
                    if clipEndX <= viewportW + 2 {
                        layerCtx.fill(
                            Path(CGRect(x: clipEndX - 1, y: contentTop, width: 1, height: trackH)),
                            with: .color(ClipFlowTheme.iosGreen.opacity(0.25))
                        )
                    }
                }

                // 标签徽章（保持在可见左边缘 + 5pt）
                if visW > 34 {
                    let durStr = String(format: "%.1fs", dur)
                    let badgeText: String
                    if clip.markedDelete {
                        badgeText = visW > 72 ? L10n.f("timeline.badge.delete_dur", durStr) : L10n.t("timeline.badge.delete")
                    } else {
                        badgeText = visW > 64 ? "#\(index + 1) · \(durStr)" : "#\(index + 1)"
                    }

                    let badgeX = max(clipStartX, 0) + 5
                    let badgeY = contentTop + 5
                    let resolved = layerCtx.resolve(
                        Text(badgeText)
                            .font(ClipFlowTheme.mono(9, weight: .bold))
                            .foregroundColor(clip.markedDelete ? .white : ClipFlowTheme.iosGreen)
                    )
                    let textSize = resolved.measure(in: CGSize(width: visW - 8, height: 20))
                    let bgRect = CGRect(
                        x: badgeX,
                        y: badgeY,
                        width: textSize.width + 10,
                        height: textSize.height + 4
                    )
                    layerCtx.fill(
                        RoundedRectangle(cornerRadius: 4).path(in: bgRect),
                        with: .color(clip.markedDelete ? ClipFlowTheme.iosRed : Color.black.opacity(0.72))
                    )
                    layerCtx.draw(resolved, at: CGPoint(x: badgeX + 5, y: badgeY + 2), anchor: .topLeading)
                }
            }
        }

        // 6. 轨道外边框
        ctx.stroke(trackPath, with: .color(Color.white.opacity(0.14)), lineWidth: 1)

        // 7. 非连续拼接标记 ⚡（绘制在边框之上）
        var bAcc = 0.0
        for idx in 0..<max(0, vm.clips.count - 1) {
            let c = vm.clips[idx]
            let nextC = vm.clips[idx + 1]
            bAcc += c.duration
            let isContinuous = c.isContinuous(with: nextC)
            guard !isContinuous else { continue }

            let sx = offsetX + CGFloat(bAcc / safeTotal) * safeTrackW
            guard sx >= -20 && sx <= viewportW + 20 else { continue }

            ctx.fill(
                Path(CGRect(x: sx - 1, y: contentTop, width: 2, height: trackH)),
                with: .color(ClipFlowTheme.iosAmber.opacity(0.85))
            )

            let circleRect = CGRect(x: sx - 8.5, y: contentTop + trackH / 2 - 8.5, width: 17, height: 17)
            ctx.fill(Path(ellipseIn: circleRect), with: .color(ClipFlowTheme.bgSurface))
            ctx.stroke(Path(ellipseIn: circleRect), with: .color(ClipFlowTheme.iosAmber), lineWidth: 1.5)
            ctx.draw(
                Text("⚡").font(.system(size: 9)),
                at: CGPoint(x: sx, y: contentTop + trackH / 2),
                anchor: .center
            )
        }
    }

    // The live selection follows the playhead independently of the waveform.
    private func drawRange(ctx: inout GraphicsContext, viewportW: CGFloat, offsetX: CGFloat,
                           safeTrackW: CGFloat, contentTop: CGFloat, trackH: CGFloat,
                           safeTotal: Double, anchor: Double, curTime: Double) {
        let trackRect = CGRect(x: offsetX, y: contentTop, width: safeTrackW, height: trackH)
        let trackPath = RoundedRectangle(cornerRadius: 9).path(in: trackRect)
        let rangeStart = min(anchor, curTime)
        let rangeEnd = max(anchor, curTime)
        let startX = offsetX + CGFloat(rangeStart / safeTotal) * safeTrackW
        let endX = offsetX + CGFloat(rangeEnd / safeTotal) * safeTrackW
        let anchorX = offsetX + CGFloat(anchor / safeTotal) * safeTrackW

        if endX > startX + 1 {
            let visStart = max(0, startX)
            let visEnd = min(viewportW, endX)
            let visW = visEnd - visStart
            if visW > 0 {
                let visRect = CGRect(x: visStart, y: contentTop, width: visW, height: trackH)
                var rangeCtx = ctx
                rangeCtx.clip(to: trackPath)
                rangeCtx.clip(to: Path(visRect))

                // 半透明红色底色 + 斜向条纹
                rangeCtx.fill(Path(visRect), with: .color(ClipFlowTheme.iosRed.opacity(0.32)))

                var stripePath = Path()
                let stripeW: CGFloat = 5
                let gap: CGFloat = 5
                let period = stripeW + gap
                let sStartX = floor((visRect.minX - trackH) / period) * period
                var sx = sStartX
                while sx < visRect.maxX + period {
                    stripePath.move(to: CGPoint(x: sx, y: visRect.maxY))
                    stripePath.addLine(to: CGPoint(x: sx + stripeW, y: visRect.maxY))
                    stripePath.addLine(to: CGPoint(x: sx + stripeW + trackH, y: visRect.minY))
                    stripePath.addLine(to: CGPoint(x: sx + trackH, y: visRect.minY))
                    stripePath.closeSubpath()
                    sx += period
                }
                rangeCtx.fill(stripePath, with: .color(ClipFlowTheme.iosRed.opacity(0.45)))

                // 顶部与底部亮红高亮条
                rangeCtx.fill(
                    Path(CGRect(x: visStart, y: contentTop, width: visW, height: 2.5)),
                    with: .color(ClipFlowTheme.iosRed)
                )
                rangeCtx.fill(
                    Path(CGRect(x: visStart, y: contentTop + trackH - 2.5, width: visW, height: 2.5)),
                    with: .color(ClipFlowTheme.iosRed)
                )
                rangeCtx.stroke(
                    Path(CGRect(x: startX, y: contentTop, width: endX - startX, height: trackH)),
                    with: .color(ClipFlowTheme.iosRed),
                    lineWidth: 1.5
                )

                // 实时区间时长胶囊
                if visW > 44 {
                    let spanText = L10n.f("timeline.range.span", rangeEnd - rangeStart)
                    let resolved = rangeCtx.resolve(
                        Text(spanText)
                            .font(ClipFlowTheme.mono(9.5, weight: .bold))
                            .foregroundColor(.white)
                    )
                    let sz = resolved.measure(in: CGSize(width: visW - 8, height: 20))
                    let cx = (visStart + visEnd) / 2
                    let cy = contentTop + trackH * 0.5
                    let pillRect = CGRect(
                        x: cx - sz.width / 2 - 6,
                        y: cy - sz.height / 2 - 2.5,
                        width: sz.width + 12,
                        height: sz.height + 5
                    )
                    rangeCtx.fill(
                        Capsule().path(in: pillRect),
                        with: .color(ClipFlowTheme.iosRed.opacity(0.95))
                    )
                    rangeCtx.draw(resolved, at: CGPoint(x: cx, y: cy), anchor: .center)
                }
            }
        }

        // 起点竖线与「起点」胶囊
        if anchorX >= -10 && anchorX <= viewportW + 10 {
            ctx.fill(
                Path(CGRect(x: anchorX - 1.25, y: contentTop, width: 2.5, height: trackH)),
                with: .color(ClipFlowTheme.playheadRed)
            )
            let label = ctx.resolve(
                Text(L10n.t("timeline.range.anchor"))
                    .font(.system(size: 8.5, weight: .heavy))
                    .foregroundColor(.white)
            )
            let lSize = label.measure(in: CGSize(width: 40, height: 16))
            let lRect = CGRect(
                x: anchorX - lSize.width / 2 - 4,
                y: contentTop + 2,
                width: lSize.width + 8,
                height: lSize.height + 2
            )
            ctx.fill(
                RoundedRectangle(cornerRadius: 4).path(in: lRect),
                with: .color(ClipFlowTheme.playheadRed)
            )
            ctx.draw(label, at: CGPoint(x: anchorX, y: contentTop + 2 + lRect.height / 2), anchor: .center)
        }
    }

    // MARK: - 可见范围内的连续切分点拖拽手柄

    private func visibleSplitHandles(
        viewportW: CGFloat,
        offsetX: CGFloat,
        trackW: CGFloat,
        contentTop: CGFloat,
        trackH: CGFloat,
        total: Double
    ) -> some View {
        let safeTotal = max(0.1, total)
        var items: [(Int, CGFloat)] = []
        var acc = 0.0
        for idx in 0..<max(0, vm.clips.count - 1) {
            let c = vm.clips[idx]
            let nextC = vm.clips[idx + 1]
            acc += c.duration
            let isContinuous = c.isContinuous(with: nextC)
            guard isContinuous else { continue }
            let sx = offsetX + CGFloat(acc / safeTotal) * trackW
            if (sx >= -20 && sx <= viewportW + 20) || activeBoundaryIndex == idx {
                items.append((idx, sx))
            }
        }

        return ZStack(alignment: .topLeading) {
            ForEach(items, id: \.0) { idx, screenX in
                splitHandle(index: idx, trackW: Double(trackW), total: safeTotal, trackH: trackH)
                    .position(x: screenX, y: contentTop + trackH / 2)
            }
        }
    }

    private func finishTrim() {
        activeBoundaryIndex = nil
        vm.endTrimBoundary()
    }

    private func splitHandle(index: Int, trackW: Double, total: Double, trackH: CGFloat) -> some View {
        let isDragging = activeBoundaryIndex == index

        return ZStack {
            VStack(spacing: 0) {
                // 顶部合并 × 按钮
                Button {
                    vm.mergeAdjacentClips(at: index)
                } label: {
                    Text("×")
                        .font(.system(size: 11, weight: .black))
                        .foregroundStyle(ClipFlowTheme.bgPhone)
                        .frame(width: 16, height: 16)
                        .background(Color.white)
                        .overlay(Circle().stroke(ClipFlowTheme.bgPhone, lineWidth: 1.5))
                        .clipShape(Circle())
                        .shadow(color: .black.opacity(0.7), radius: 3, y: 1)
                }
                .offset(y: -6)
                .buttonStyle(.plain)

                Rectangle()
                    .fill(Color.white)
                    .frame(width: 2)
                    .frame(maxHeight: .infinity)
                    .shadow(color: .black.opacity(0.85), radius: 3)

                Circle()
                    .fill(isDragging ? ClipFlowTheme.iosBlue : Color.white)
                    .frame(width: isDragging ? 13 : 11, height: isDragging ? 13 : 11)
                    .overlay(Circle().stroke(ClipFlowTheme.bgPhone, lineWidth: 2))
                    .shadow(color: .black.opacity(0.7), radius: 3, y: 1)
                    .offset(y: 5)
            }
        }
        .frame(width: 34, height: trackH)
        .contentShape(Rectangle())
        #if os(macOS)
        .onHover { hovering in
            isHoveringHandle = hovering
            updateTrackCursor()
        }
        #endif
        .highPriorityGesture(
            DragGesture(minimumDistance: 2, coordinateSpace: .global)
                .updating($draggingBoundary) { _, active, _ in active = true }
                .onChanged { value in
                    guard !blocked, !isPinching, !vm.fitsTimeline, index >= 0, index < vm.clips.count - 1,
                          trackW > 0 else { finishTrim(); return }
                    if activeBoundaryIndex != index {
                        vm.pause()
                        vm.cancelInertia()
                        activeBoundaryIndex = index
                        boundaryStartSrc = vm.clips[index].srcEnd
                        vm.beginTrimBoundary()
                    }
                    let deltaSec = (Double(value.translation.width) / trackW) * total
                    vm.trimBoundary(at: index, to: boundaryStartSrc + deltaSec)
                }
                .onEnded { _ in
                    activeBoundaryIndex = nil
                    if vm.endTrimBoundary() { vm.toast(L10n.t("timeline.toast.trimmed")) }
                }
        )
    }

    // MARK: - 播放头

    private func playheadView(height: CGFloat, x: CGFloat, viewport: CGFloat) -> some View {
        return VStack(spacing: 0) {
            Text(clock.formattedTime)
                .font(ClipFlowTheme.mono(9, weight: .heavy))
                .foregroundStyle(.white)
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(ClipFlowTheme.playheadRed)
                .clipShape(RoundedRectangle(cornerRadius: 4))
                .offset(x: min(viewport - 38, max(38, x)) - x)
                .allowsHitTesting(false)

            Rectangle()
                .fill(Color.white)
                .frame(width: 2)
                .frame(maxHeight: .infinity)
                .allowsHitTesting(false)

            Button {
                vm.splitAtPlayhead(markSide: nil)
            } label: {
                Image(systemName: "scissors")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 23, height: 23)
                    .background(ClipFlowTheme.cutGradient)
                    .overlay(Circle().stroke(Color.white, lineWidth: 2))
                    .clipShape(Circle())
            }
            .offset(x: min(viewport - 13, max(13, x)) - x)
            .padding(.bottom, 1)
            .buttonStyle(.plain)
        }
        .frame(height: height)
    }

    // MARK: - 待删区域超出屏幕左右边缘时的一键跳转按钮

    private func offscreenMarkedTargets(
        viewportW: CGFloat,
        offsetX: CGFloat,
        trackW: CGFloat,
        total: Double,
        curTime: Double
    ) -> (leftStart: Double?, rightEnd: Double?) {
        let safeTotal = max(0.1, total)
        let safeTrackW = max(1, trackW)

        func screenX(for time: Double) -> CGFloat {
            offsetX + CGFloat(time / safeTotal) * safeTrackW
        }

        // 若正在进行实时区间标记，优先针对当前待删区间判断起点/终点是否超出屏幕左右边缘
        if let anchor = vm.markRangeAnchor {
            let rangeStart = min(anchor, curTime)
            let rangeEnd = max(anchor, curTime)
            let leftTarget = screenX(for: rangeStart) < -2 ? rangeStart : nil
            let rightTarget = screenX(for: rangeEnd) > viewportW + 2 ? rangeEnd : nil
            return (leftTarget, rightTarget)
        }

        // 合并相邻的已标删片段为连续待删区域 [(start, end)]
        var regions: [(start: Double, end: Double)] = []
        var acc = 0.0
        for clip in vm.clips {
            let start = acc
            let end = acc + clip.duration
            acc = end
            if clip.markedDelete {
                if let last = regions.last, abs(last.end - start) < 0.01 {
                    regions[regions.count - 1].end = end
                } else {
                    regions.append((start, end))
                }
            }
        }

        guard !regions.isEmpty else { return (nil, nil) }

        // 屏幕左侧之外的最近待删区域起点（开始位置）
        let leftTarget = regions.last(where: { screenX(for: $0.start) < -2 })?.start
        // 屏幕右侧之外的最近待删区域终点（结束位置）
        let rightTarget = regions.first(where: { screenX(for: $0.end) > viewportW + 2 })?.end
        return (leftTarget, rightTarget)
    }

    @ViewBuilder
    private func offscreenMarkedJumpButtons(
        viewportW: CGFloat,
        offsetX: CGFloat,
        trackW: CGFloat,
        contentTop: CGFloat,
        trackH: CGFloat,
        total: Double,
        curTime: Double
    ) -> some View {
        let targets = offscreenMarkedTargets(
            viewportW: viewportW,
            offsetX: offsetX,
            trackW: trackW,
            total: total,
            curTime: curTime
        )
        let centerY = contentTop + trackH / 2

        if let leftTime = targets.leftStart {
            edgeJumpButton(isLeft: true) {
                vm.jumpToTimelineTime(leftTime)
            }
            .position(x: 15, y: centerY)
            .transition(.opacity)
        }

        if let rightTime = targets.rightEnd {
            edgeJumpButton(isLeft: false) {
                vm.jumpToTimelineTime(rightTime)
            }
            .position(x: viewportW - 15, y: centerY)
            .transition(.opacity)
        }
    }

    private func edgeJumpButton(isLeft: Bool, action: @escaping () -> Void) -> some View {
        let shape = UnevenRoundedRectangle(
            topLeadingRadius: isLeft ? 0 : 10,
            bottomLeadingRadius: isLeft ? 0 : 10,
            bottomTrailingRadius: isLeft ? 10 : 0,
            topTrailingRadius: isLeft ? 10 : 0
        )
        return Button(action: action) {
            Image(systemName: isLeft ? "arrowtriangle.left.fill" : "arrowtriangle.right.fill")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 30, height: 42)
                .background(ClipFlowTheme.iosRed.opacity(0.92))
                .overlay(
                    shape.stroke(Color.white.opacity(0.32), lineWidth: 1)
                )
                .clipShape(shape)
                .shadow(color: .black.opacity(0.55), radius: 6, x: isLeft ? 2 : -2, y: 1)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(L10n.t(isLeft ? "timeline.jump.start" : "timeline.jump.end"))
    }

    private func handleTrackTouchDown(now: CFAbsoluteTime, initialDx: CGFloat = 0) {
        guard !isTouchActive else { return }
        isTouchActive = true
        isDraggingTrack = false
        maxTouchTravel = 0
        lastDragTranslationX = initialDx
        lastTouchTimestamp = now
        emaFingerPtsPerSec = 0
        wasCoastingOnTouchDown = vm.onTrackTouchDown()
    }

    // MARK: - 手势：统一零死区搓轨 + 轻点切换标删 + 双指捏合缩放

    private func scrubAndTapGesture(
        offsetX: CGFloat,
        trackW: Double,
        contentTop: CGFloat,
        trackH: CGFloat,
        total: Double
    ) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .local)
            .onChanged { value in
                guard !isPinching, activeBoundaryIndex == nil else { return }
                let now = CFAbsoluteTimeGetCurrent()
                let dx = value.translation.width
                let dy = value.translation.height

                if !isTouchActive {
                    handleTrackTouchDown(now: now, initialDx: dx)
                }

                let travel = hypot(dx, dy)
                if travel > maxTouchTravel {
                    maxTouchTravel = travel
                }

                if vm.fitsTimeline {
                    if !isDraggingTrack && abs(dx) >= 1.5 {
                        isDraggingTrack = true
                        vm.beginScrub(initialDx: Double(dx))
                    }
                    if isDraggingTrack {
                        vm.scrubTo((value.location.x - offsetX) / trackW * total)
                    }
                    return
                }

                // 仅需 1.5pt 微小位移即进入平滑搓轨，过滤点击抖动同时保证慢速微移 1:1 跟手
                if !isDraggingTrack && abs(dx) >= 1.5 {
                    isDraggingTrack = true
                    #if os(macOS)
                    updateTrackCursor()
                    lastDragTranslationX = dx
                    lastTouchTimestamp = now
                    #else
                    // 越过点击阈值的第一笔位移也要送到播放头。
                    lastDragTranslationX = 0
                    #endif
                    emaFingerPtsPerSec = 0
                    vm.beginScrub(initialDx: Double(dx))
                    #if os(macOS)
                    return
                    #endif
                }

                if isDraggingTrack {
                    let stepDx = Double(dx - lastDragTranslationX)
                    guard abs(stepDx) > 0.005 else { return }
                    let dt = max(0.002, min(0.1, now - lastTouchTimestamp))
                    let instVel = stepDx / dt
                    emaFingerPtsPerSec = abs(emaFingerPtsPerSec) < 1.0
                        ? instVel
                        : (emaFingerPtsPerSec * 0.45 + instVel * 0.55)
                    lastDragTranslationX = dx
                    lastTouchTimestamp = now

                    vm.scrubStep(
                        deltaDx: stepDx,
                        dt: dt,
                        fingerPtsPerSec: emaFingerPtsPerSec,
                        trackW: max(1, trackW),
                        total: total
                    )
                }
            }
            .onEnded { value in
                defer {
                    isTouchActive = false
                    isDraggingTrack = false
                    wasCoastingOnTouchDown = false
                    maxTouchTravel = 0
                    #if os(macOS)
                    updateTrackCursor()
                    #endif
                }
                guard !isPinching, activeBoundaryIndex == nil else { return }

                if vm.fitsTimeline {
                    let target = (value.location.x - offsetX) / trackW * total
                    if isDraggingTrack {
                        vm.scrubTo(target)
                        vm.endScrub()
                    } else if maxTouchTravel < 6 {
                        vm.jumpToTimelineTime(target)
                    }
                    return
                }

                if isDraggingTrack {
                    let timeSinceLastMove = CFAbsoluteTimeGetCurrent() - lastTouchTimestamp
                    let totalTravelX = abs(Double(value.translation.width))
                    let predictedVel = Double(value.predictedEndTranslation.width - value.translation.width) * 4.0
                    let releasePtsPerSec: Double
                    if timeSinceLastMove > 0.085 || totalTravelX < 12.0 {
                        // 手指已停稳再抬起，或仅做了极短距离微调：不触发惯性滑行
                        releasePtsPerSec = 0
                    } else if abs(emaFingerPtsPerSec) >= 130
                                && emaFingerPtsPerSec * predictedVel > 0
                                && abs(predictedVel) > abs(emaFingerPtsPerSec) {
                        // 慢速拖动(<130)不叠加预测速度；正常及以上滑动融合预测末速度，避免抬手末帧减速吃掉惯性
                        releasePtsPerSec = emaFingerPtsPerSec * 0.4 + predictedVel * 0.6
                    } else {
                        releasePtsPerSec = emaFingerPtsPerSec
                    }

                    vm.applyInertia(releasePtsPerSec: releasePtsPerSec)
                    vm.endScrub()
                } else if maxTouchTravel < 6.0 {
                    if wasCoastingOnTouchDown {
                        // 轨道正在高速滑行时轻点：仅作为刹车停稳，避免误把路过的片段标记删除
                        vm.brakeAndSettle()
                        return
                    }
                    let loc = value.startLocation
                    guard loc.y >= contentTop && loc.y <= contentTop + trackH else { return }
                    let safeTrackW = CGFloat(max(1, trackW))
                    let ratio = Double((loc.x - offsetX) / safeTrackW)
                    guard ratio >= 0 && ratio <= 1 else { return }
                    let tappedTime = ratio * total
                    vm.handleTapOnTrack(at: tappedTime)
                }
            }
    }

    private var pinchGesture: some Gesture {
        MagnificationGesture()
            .onChanged { scale in
                if !isPinching {
                    isPinching = true
                    pinchStartZoom = vm.zoom
                    vm.pause()
                    vm.cancelInertia()
                }
                vm.setZoom(pinchStartZoom * Double(scale), showHud: true)
            }
            .onEnded { _ in
                isPinching = false
            }
    }

    private func triggerCutFlash() {
        cutFlashOpacity = 0.95
        cutFlashScaleX = 3.5
        withAnimation(.easeOut(duration: 0.22)) {
            cutFlashOpacity = 0
            cutFlashScaleX = 1.0
        }
    }

    private static func formatRulerLabel(sec: Double, majorStep: Double) -> String {
        if majorStep < 1 {
            if sec >= 60 {
                let totalSec = Int(sec)
                let frac = Int(((sec - Double(totalSec)) * 10).rounded())
                let m = (totalSec % 3600) / 60
                let s = totalSec % 60
                let h = totalSec / 3600
                if h > 0 {
                    return String(format: "%d:%02d:%02d.%d", h, m, s, frac)
                }
                return String(format: "%02d:%02d.%d", m, s, frac)
            }
            return String(format: "%.1fs", sec)
        }
        let totalSec = Int(sec.rounded())
        if totalSec >= 3600 {
            let h = totalSec / 3600
            let m = (totalSec % 3600) / 60
            let s = totalSec % 60
            return String(format: "%d:%02d:%02d", h, m, s)
        } else if totalSec >= 60 {
            let m = totalSec / 60
            let s = totalSec % 60
            return String(format: "%02d:%02d", m, s)
        }
        return String(format: "%02ds", totalSec)
    }

    #if os(macOS)
    private func updateTrackCursor() {
        if isDraggingTrack {
            NSCursor.closedHand.set()
        } else if isHoveringHandle || activeBoundaryIndex != nil {
            NSCursor.resizeLeftRight.set()
        } else if isHoveringTrack {
            (vm.fitsTimeline ? NSCursor.crosshair : NSCursor.openHand).set()
        } else {
            NSCursor.arrow.set()
        }
    }
    #endif
}

#if os(macOS)
import AppKit

/// 监听 macOS 鼠标滚轮与触控板双指滚动：
/// - 普通滚动：沿时间轴丝滑搓轨（横滚优先，无横滚时纵滚映射为横向移动）
/// - 按住 ⌥ / ⌘ 滚动：无级缩放时间轴
struct MacTrackScrollMonitor: NSViewRepresentable {
    let onScroll: (_ deltaX: Double, _ deltaY: Double, _ isZoom: Bool) -> Void
    let onScrollEnded: () -> Void
    var volumeMode = false

    func makeNSView(context: Context) -> ScrollMonitorView {
        let view = ScrollMonitorView()
        view.volumeMode = volumeMode
        view.onScroll = onScroll
        view.onScrollEnded = onScrollEnded
        return view
    }

    func updateNSView(_ nsView: ScrollMonitorView, context: Context) {
        nsView.onScroll = onScroll
        nsView.onScrollEnded = onScrollEnded
    }

    static func dismantleNSView(_ nsView: ScrollMonitorView, coordinator: ()) {
        nsView.stopMonitoring()
    }

    final class ScrollMonitorView: NSView {
        var volumeMode = false
        var onScroll: ((_ deltaX: Double, _ deltaY: Double, _ isZoom: Bool) -> Void)?
        var onScrollEnded: (() -> Void)?
        private var monitor: Any?
        private var settleWorkItem: DispatchWorkItem?

        override func hitTest(_ point: NSPoint) -> NSView? {
            nil
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil {
                startMonitoring()
            } else {
                stopMonitoring()
            }
        }

        deinit {
            stopMonitoring()
        }

        private func startMonitoring() {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                guard let self,
                      let window = self.window,
                      event.window === window else {
                    return event
                }
                let localPoint = self.convert(event.locationInWindow, from: nil)
                guard self.bounds.contains(localPoint) else {
                    return event
                }

                if self.volumeMode {
                    guard event.momentumPhase.isEmpty, abs(event.scrollingDeltaY) > abs(event.scrollingDeltaX)
                    else { return event }
                    let y = event.scrollingDeltaY
                    let step = event.hasPreciseScrollingDeltas ? y / 420 : (y > 0 ? 0.05 : -0.05)
                    self.onScroll?(0, event.isDirectionInvertedFromDevice ? -step : step, false)
                    return nil
                }
                let isZoom = event.modifierFlags.contains(.option) || event.modifierFlags.contains(.command)
                let scale: Double = event.hasPreciseScrollingDeltas ? 1.0 : 8.0
                let dx = Double(event.scrollingDeltaX) * scale
                let dy = Double(event.scrollingDeltaY) * scale

                if isZoom || abs(dx) > 0.01 || abs(dy) > 0.01 {
                    self.onScroll?(dx, dy, isZoom)
                    if !isZoom {
                        self.scheduleSettle()
                    }
                    return nil
                }
                return event
            }
        }

        func stopMonitoring() {
            settleWorkItem?.cancel()
            settleWorkItem = nil
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }

        private func scheduleSettle() {
            settleWorkItem?.cancel()
            let work = DispatchWorkItem { [weak self] in
                self?.onScrollEnded?()
            }
            settleWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.14, execute: work)
        }
    }
}
#endif

#if os(iOS)
/// 零延迟监听手指按下轨道（touchesBegan）：
/// 在 SwiftUI DragGesture 尚未触发位移前即刻刹停惯性滑行，且不拦截/不延迟后续拖拽与双指缩放手势。
private struct TrackTouchDownMonitor: UIViewRepresentable {
    let onTouchDown: () -> Void
    let onTouchUp: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onTouchDown: onTouchDown, onTouchUp: onTouchUp)
    }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = true

        let recognizer = ImmediateTouchDownRecognizer(
            onTouchDown: { context.coordinator.onTouchDown() },
            onTouchUp: { context.coordinator.onTouchUp() }
        )
        recognizer.delegate = context.coordinator
        recognizer.cancelsTouchesInView = false
        recognizer.delaysTouchesBegan = false
        recognizer.delaysTouchesEnded = false
        view.addGestureRecognizer(recognizer)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.onTouchDown = onTouchDown
        context.coordinator.onTouchUp = onTouchUp
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var onTouchDown: () -> Void
        var onTouchUp: () -> Void

        init(onTouchDown: @escaping () -> Void, onTouchUp: @escaping () -> Void) {
            self.onTouchDown = onTouchDown
            self.onTouchUp = onTouchUp
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            true
        }
    }

    private final class ImmediateTouchDownRecognizer: UIGestureRecognizer {
        private let onTouchDown: () -> Void
        private let onTouchUp: () -> Void

        init(onTouchDown: @escaping () -> Void, onTouchUp: @escaping () -> Void) {
            self.onTouchDown = onTouchDown
            self.onTouchUp = onTouchUp
            super.init(target: nil, action: nil)
        }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
            super.touchesBegan(touches, with: event)
            onTouchDown()
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
            super.touchesEnded(touches, with: event)
            state = .failed
            onTouchUp()
        }

        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
            super.touchesCancelled(touches, with: event)
            state = .cancelled
            onTouchUp()
        }
    }
}
#endif

#if os(macOS)
private actor FilmstripReader {
    private var decoder: VideoDecoder?
    private var source: URL?
    private let cache = NSCache<NSNumber, CGImage>()

    func frame(url: URL, time: Double) -> CGImage? {
        guard !Task.isCancelled else { return nil }
        if source != url {
            source = url
            cache.removeAllObjects()
            cache.countLimit = 160
            decoder = VideoDecoder(url, scrubOnly: true)
        }
        let key = NSNumber(value: time)
        if let image = cache.object(forKey: key) { return image }
        guard let image = decoder?.image(at: time, maxSize: 260) else { return nil }
        cache.setObject(image, forKey: key)
        return image
    }
}

enum TimelineFilmstrip {
    static let height: CGFloat = 76
    struct Tile {
        let time: Double
        let rect: CGRect
    }

    static func tiles(clips: [ClipSegment], offset: CGFloat, viewport: CGFloat, scale: CGFloat) -> [Tile] {
        guard scale.isFinite, scale > 0, offset.isFinite else { return [] }
        let width: CGFloat = 130
        var result = [Tile]()
        var start = 0.0
        for clip in clips {
            let left = offset + start * scale
            if left >= viewport { break }
            start += clip.duration
            let right = offset + start * scale
            guard right > 0 else { continue }
            // Anchor samples to the clip, independent of the playhead and viewport.
            var local = max(0, floor(-left / width)) * width
            while left + local < min(viewport, right) {
                let span = min(width, clip.duration * scale - local)
                guard span > 0 else { break }
                let time = clip.srcStart + (local + span / 2) / scale
                result.append(Tile(time: time, rect: CGRect(x: left + local, y: 0, width: span, height: height - 2)))
                local += width
            }
        }
        return result
    }

    static func draw(_ tiles: [Tile], frames: [Double: CGImage], in context: inout GraphicsContext,
                     top: CGFloat, track: CGRect) {
        var strip = context
        strip.clip(to: RoundedRectangle(cornerRadius: 9).path(in: track))
        for tile in tiles {
            let rect = tile.rect.offsetBy(dx: 0, dy: top)
            guard let image = frames[tile.time] else {
                strip.fill(Path(rect), with: .color(.white.opacity(0.06)))
                continue
            }
            let scale = max(rect.width / CGFloat(image.width), rect.height / CGFloat(image.height))
            let w = CGFloat(image.width) * scale
            let h = CGFloat(image.height) * scale
            var cell = strip
            cell.clip(to: Path(rect))
            cell.draw(Image(decorative: image, scale: 1),
                      in: CGRect(x: rect.midX - w / 2, y: rect.midY - h / 2, width: w, height: h))
        }
    }
}
#endif
