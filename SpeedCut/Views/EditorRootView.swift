import AVFoundation
import SwiftUI

struct EditorRootView: View {
    let project: VideoProject
    let store: ProjectStore
    let onClose: () -> Void
    @State private var activeProject: VideoProject
    @State private var source: EditorSource?
    @State private var failed = false

    init(project: VideoProject, store: ProjectStore, onClose: @escaping () -> Void) {
        self.project = project
        self.store = store
        self.onClose = onClose
        _activeProject = State(initialValue: project)
    }

    var body: some View {
        if activeProject.isMultiTrack {
            MultiTrackEditorView(project: activeProject, store: store, onClose: onClose)
        } else if let source {
            EditorContentView(
                project: activeProject,
                store: store,
                source: source,
                onUpgradeToMultiTrack: {
                    if let upgraded = store.upgradeToMultiTrack(projectID: activeProject.id) {
                        activeProject = upgraded
                    }
                },
                onClose: onClose
            )
        } else {
            VStack {
                if failed {
                    Text(L10n.t("error.unsupported_video"))
                } else {
                    ProgressView()
                }
                Button(L10n.t("common.cancel"), action: onClose)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(ClipFlowTheme.bgPhone.ignoresSafeArea())
            .task {
                let result = try? await EditorSource.open(store.videoURL(for: activeProject))
                guard !Task.isCancelled else { return }
                source = result
                failed = result == nil
            }
        }
    }
}

private struct EditorContentView: View {
    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject private var languageManager: LanguageManager
    @StateObject private var vm: EditorViewModel
    @ObservedObject private var shortcutStore = ShortcutStore.shared
    @State private var showShortcutSettings = false
    @State private var showExportTasks = false
    #if os(iOS)
    @State private var edgeBackOffset: CGFloat = 0
    @State private var isClosingViaEdgeSwipe = false
    #endif
    #if os(macOS)
    @StateObject private var keyMonitor = MacKeyMonitor()
    #endif
    let onUpgradeToMultiTrack: (() -> Void)?
    let onClose: () -> Void

    init(
        project: VideoProject,
        store: ProjectStore,
        source: EditorSource,
        onUpgradeToMultiTrack: (() -> Void)? = nil,
        onClose: @escaping () -> Void
    ) {
        self.onUpgradeToMultiTrack = onUpgradeToMultiTrack
        let videoURL = store.videoURL(for: project)
        let folderURL = project.referencedPath == nil ? store.selectedFolderURL : videoURL.deletingLastPathComponent()
        let cacheDir = store.projectCacheDir(for: project)
        _vm = StateObject(
            wrappedValue: EditorViewModel(
                project: project,
                videoURL: videoURL,
                source: source,
                sourceFolderURL: folderURL,
                cacheDir: cacheDir,
                persist: { [weak store] clips in
                    store?.updateClips(projectID: project.id, clips: clips)
                },
                persistZoom: { [weak store] zoom, fits in
                    store?.updateTimelineZoom(projectID: project.id, zoom: zoom, fitsTimeline: fits)
                },
                persistHistory: { [weak store] undo, redo in
                    store?.updateHistory(projectID: project.id, undoStack: undo, redoStack: redo)
                },
                persistExportSnapshot: { [weak store] snapshot in
                    store?.recordExportSnapshot(projectID: project.id, snapshot: snapshot)
                },
                onExportedToFolder: { [weak store] exportedURL, markCompleted in
                    Task {
                        await store?.refreshFolder(
                            markCompletedFileName: markCompleted ? exportedURL.lastPathComponent : nil
                        )
                    }
                },
                onDeleteOriginal: { [weak store] in
                    store?.delete(project.id)
                },
                onRestoreOriginal: { [weak store] in
                    Task { await store?.restoreFromTrash(project.id) }
                }
            )
        )
        self.onClose = onClose
    }

    var body: some View {
        GeometryReader { geo in
            #if os(macOS)
            let isLandscape = geo.size.width >= 680
            #else
            let isLandscape = geo.size.width > geo.size.height
            #endif

            #if os(iOS)
            let dragProgress = min(1.0, max(0.0, edgeBackOffset / max(1, geo.size.width)))
            #endif

            ZStack {
                #if os(iOS)
                if edgeBackOffset > 0.5 {
                    Color.black
                        .opacity(0.36 * (1.0 - dragProgress))
                        .ignoresSafeArea()
                        .allowsHitTesting(false)
                }
                #endif

                ZStack {
                    ClipFlowTheme.bgPhone
                        .ignoresSafeArea()

                #if os(iOS)
                HardwareKeyCatcher(
                    isEnabled: !showShortcutSettings,
                    onKeyDown: handleIOSKeyEvent
                )
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
                #endif

                VStack(spacing: 0) {
                    // 顶部导航栏
                    HeaderBarView(
                        vm: vm,
                        isLandscape: isLandscape,
                        title: vm.title,
                        onBack: { vm.returnHome(onClose: onClose) },
                        onOpenShortcuts: {
                            vm.pause()
                            showShortcutSettings = true
                        },
                        onUpgradeToMultiTrack: onUpgradeToMultiTrack.map { upgrade in
                            {
                                vm.flushPersist()
                                vm.teardown()
                                upgrade()
                            }
                        }
                    )

                    // 中间超大无遮挡预览画布
                    PreviewStageView(vm: vm, isLandscape: isLandscape)

                    // 竖屏专用时间码与跳删切换子条
                    if !isLandscape {
                        portraitSubBar
                    }

                    // 底部 100% 全宽一体化轨道（操作条位于最底部，方便单手大拇指操作）
                    VStack(spacing: 0) {
                        TimelineTrackView(vm: vm, clock: vm.clock, blocked: vm.showBatchModal || vm.showExportHistory || showExportTasks || showShortcutSettings)
                        TrackToolbarView(
                            vm: vm,
                            isLandscape: isLandscape,
                            onCloseEditor: onClose,
                            onOpenExportTasks: {
                                showExportTasks = true
                            }
                        )
                    }
                    #if os(macOS)
                    .frame(height: isLandscape ? 214 : 244)
                    #else
                    .frame(height: isLandscape ? 162 : 192)
                    #endif
                    .background(ClipFlowTheme.bgTrack)
                    .overlay(alignment: .top) {
                        Rectangle()
                            .fill(ClipFlowTheme.borderSubtle)
                            .frame(height: 1)
                    }
                }

                // 轻提示 Toast
                VStack {
                    ToastOverlayView(message: vm.toastMessage, isVisible: vm.showToast)
                        .padding(.top, isLandscape ? 44 : 50)
                    Spacer()
                }

                #if os(iOS)
                // 左边缘右滑返回首页（避开顶部返回按钮与底部时间轴，避免与搓轨冲突）
                if !vm.showBatchModal && !showShortcutSettings && !showExportTasks {
                    HStack {
                        LeftEdgeBackSwipeView(
                            onChanged: { dx in
                                edgeBackOffset = max(0, dx)
                            },
                            onEnded: { dx, vx in
                                guard !isClosingViaEdgeSwipe else { return }
                                if dx > 85 || vx > 500 {
                                    isClosingViaEdgeSwipe = true
                                    withAnimation(.easeOut(duration: 0.16)) {
                                        edgeBackOffset = geo.size.width
                                    }
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) {
                                        vm.returnHome(onClose: onClose)
                                    }
                                } else {
                                    withAnimation(.spring(response: 0.26, dampingFraction: 0.86)) {
                                        edgeBackOffset = 0
                                    }
                                }
                            },
                            onCancelled: {
                                withAnimation(.spring(response: 0.26, dampingFraction: 0.86)) {
                                    edgeBackOffset = 0
                                }
                            }
                        )
                        .frame(width: 24)
                        .padding(.top, 46)
                        .padding(.bottom, isLandscape ? 162 : 192)
                        Spacer()
                    }
                }
                #endif

                // 「批量操作」毛玻璃弹窗
                if vm.showBatchModal {
                    BatchOperationsSheet(vm: vm, isLandscape: isLandscape, onCloseEditor: onClose)
                        .transition(.opacity.combined(with: .scale(scale: 0.96)))
                }

                // 快捷键设置弹窗
                if showShortcutSettings {
                    ShortcutSettingsSheet(store: shortcutStore) {
                        showShortcutSettings = false
                    }
                    .transition(.opacity.combined(with: .scale(scale: 0.96)))
                }
                }
                #if os(iOS)
                .offset(x: edgeBackOffset)
                .shadow(color: edgeBackOffset > 0.5 ? .black.opacity(0.55) : .clear, radius: 14, x: -4, y: 0)
                #endif
            }
            .animation(.easeOut(duration: 0.18), value: vm.showBatchModal)
            .animation(.easeOut(duration: 0.18), value: showShortcutSettings)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background {
                vm.flushPersist()
                vm.pause()
            } else if phase == .active {
                vm.recoverForegroundAudio()
            }
        }
        .sheet(isPresented: $showExportTasks) {
            ExportTasksSheet(manager: ExportManager.shared)
                .environmentObject(languageManager)
        }
        .sheet(isPresented: $vm.showExportHistory) {
            ExportHistorySheet(vm: vm)
                .environmentObject(languageManager)
        }
        .onDisappear {
            vm.teardown()
            vm.restorePortraitOrientation()
        }
        #if os(macOS)
        .onAppear {
            keyMonitor.isEnabled = !showShortcutSettings
            keyMonitor.start { handleMacKeyEvent($0) }
        }
        .onDisappear {
            keyMonitor.stop()
        }
        .onChange(of: showShortcutSettings) { _, open in
            keyMonitor.isEnabled = !open
        }
        #endif
    }

    private var portraitSubBar: some View {
        HStack(spacing: 8) {
            TimecodeReadoutView(keptDuration: vm.keptDuration, totalDuration: vm.totalDuration)

            Spacer(minLength: 4)

            PlaybackTransportControls(vm: vm)

            Spacer(minLength: 4)

            HStack(spacing: 2) {
                Button {
                    vm.setSkipMode(false)
                } label: {
                    Text(L10n.t("header.mode.raw"))
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(!vm.skipMarked ? .white : ClipFlowTheme.textSecondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(!vm.skipMarked ? ClipFlowTheme.bgCardHover : .clear)
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)

                Button {
                    vm.setSkipMode(true)
                } label: {
                    Text(L10n.t("header.mode.skip"))
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(vm.skipMarked ? ClipFlowTheme.iosGreen : ClipFlowTheme.textSecondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(vm.skipMarked ? ClipFlowTheme.iosGreen.opacity(0.22) : .clear)
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            }
            .padding(2)
            .background(ClipFlowTheme.bgSurface)
            .overlay(Capsule().stroke(ClipFlowTheme.borderSubtle, lineWidth: 1))
            .clipShape(Capsule())
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 6)
        .background(ClipFlowTheme.bgPhone)
    }

    #if os(iOS)
    private func handleIOSKeyEvent(_ key: UIKey) -> Bool {
        // Escape 关闭弹窗
        if key.keyCode == .keyboardEscape {
            if vm.showBatchModal && !vm.isExporting {
                vm.showBatchModal = false
                return true
            }
            return false
        }

        guard !vm.showBatchModal, !showExportTasks, !showShortcutSettings else { return false }
        // 保留 ⌘Z / ⇧⌘Z 桌面撤销重做习惯
        let mods = key.modifierFlags.intersection([.command, .shift, .alternate, .control])
        if mods == [.shift], key.keyCode == .keyboardDeleteOrBackspace || key.keyCode == .keyboardDeleteForward {
            vm.deleteImmediately()
            return true
        }
        if mods == [.command], key.keyCode == .keyboardZ {
            vm.undo()
            return true
        }
        if mods == [.command, .shift], key.keyCode == .keyboardZ {
            vm.redo()
            return true
        }

        guard let shortcutKey = ShortcutKey.from(uiKey: key),
              let action = shortcutStore.action(for: shortcutKey) else {
            return false
        }

        performShortcutAction(action)
        return true
    }
    #endif

    #if os(macOS)
    private func handleMacKeyEvent(_ event: NSEvent) -> Bool {
        // 文本框激活时不拦截
        if let responder = event.window?.firstResponder, responder is NSTextView {
            return false
        }

        // Escape 关闭弹窗
        if event.keyCode == 53 {
            if vm.showBatchModal && !vm.isExporting {
                vm.showBatchModal = false
                return true
            }
            return false
        }

        guard !vm.showBatchModal, !showExportTasks, !showShortcutSettings else { return false }
        // 保留 ⌘Z / ⇧⌘Z 桌面撤销重做习惯（兼容中文输入法物理 keyCode == 6）
        let mods = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if mods == [.command], event.keyCode == 29 {
            if !event.isARepeat { vm.toggleTimelineFit() }
            return true
        }
        if mods == [.shift], event.keyCode == 51 || event.keyCode == 117 {
            if !event.isARepeat { vm.deleteImmediately() }
            return true
        }
        let isZKey = event.keyCode == 6 || event.charactersIgnoringModifiers?.lowercased() == "z"
        if mods == [.command], isZKey {
            vm.undo()
            return true
        }
        if mods == [.command, .shift], isZKey {
            vm.redo()
            return true
        }

        // 单键自定义快捷键
        guard let key = ShortcutKey.from(event: event),
              let action = shortcutStore.action(for: key) else {
            return false
        }

        // 仅连续微调与缩放允许长按连发，其余离散/切换操作消费重复事件防止误闪
        if event.isARepeat {
            switch action {
            case .stepBack, .stepForward, .zoomIn, .zoomOut:
                break
            default:
                return true
            }
        }

        performShortcutAction(action)
        return true
    }
    #endif

    private func performShortcutAction(_ action: ShortcutAction) {
        switch action {
        case .toggleMark:
            vm.toggleCurrentMarkDelete()
        case .cut:
            vm.splitAtPlayhead(markSide: nil)
        case .playPause:
            vm.togglePlay()
        case .rangeMark:
            vm.toggleRangeMark()
        case .cutMarkLeft:
            vm.splitAtPlayhead(markSide: .left)
        case .cutMarkRight:
            vm.splitAtPlayhead(markSide: .right)
        case .stepBack:
            vm.step(by: -0.1)
        case .stepForward:
            vm.step(by: 0.1)
        case .zoomIn:
            vm.setZoom(vm.zoom * 1.2, showHud: true)
        case .zoomOut:
            vm.setZoom(vm.zoom / 1.2, showHud: true)
        case .toggleSkipMode:
            vm.setSkipMode(!vm.skipMarked)
        case .smartMark:
            vm.smartMarkWaste()
        case .undo:
            vm.undo()
        case .redo:
            vm.redo()
        case .resetCuts:
            if vm.hasAnyCuts {
                vm.resetAllCuts()
            }
        case .openBatch:
            vm.pause()
            vm.showBatchModal.toggle()
        case .exportVideo:
            if vm.keptCount > 0 {
                if let folder = vm.sourceFolderURL {
                    Task { await vm.startExport(to: .originalFolder(folder), onCloseEditor: onClose) }
                } else {
                    vm.pause()
                    vm.showBatchModal = true
                }
            }
        }
    }
}

#if os(iOS)
/// 编辑器左边缘右滑返回手势（使用 UIKit `UIScreenEdgePanGestureRecognizer`，不干扰时间轴与按钮点击）
private struct LeftEdgeBackSwipeView: UIViewRepresentable {
    let onChanged: (CGFloat) -> Void
    let onEnded: (CGFloat, CGFloat) -> Void
    let onCancelled: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onChanged: onChanged, onEnded: onEnded, onCancelled: onCancelled)
    }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        let edgePan = UIScreenEdgePanGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleEdgePan(_:))
        )
        edgePan.edges = .left
        edgePan.delegate = context.coordinator
        view.addGestureRecognizer(edgePan)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.onChanged = onChanged
        context.coordinator.onEnded = onEnded
        context.coordinator.onCancelled = onCancelled
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var onChanged: (CGFloat) -> Void
        var onEnded: (CGFloat, CGFloat) -> Void
        var onCancelled: () -> Void

        init(
            onChanged: @escaping (CGFloat) -> Void,
            onEnded: @escaping (CGFloat, CGFloat) -> Void,
            onCancelled: @escaping () -> Void
        ) {
            self.onChanged = onChanged
            self.onEnded = onEnded
            self.onCancelled = onCancelled
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return true }
            let v = pan.velocity(in: nil)
            return v.x > 0 && abs(v.x) >= abs(v.y) * 0.8
        }

        @objc func handleEdgePan(_ pan: UIScreenEdgePanGestureRecognizer) {
            let tx = pan.translation(in: nil).x
            let vx = pan.velocity(in: nil).x
            switch pan.state {
            case .began, .changed:
                onChanged(tx)
            case .ended:
                onEnded(tx, vx)
            case .cancelled, .failed:
                onCancelled()
            default:
                break
            }
        }
    }
}
#endif
