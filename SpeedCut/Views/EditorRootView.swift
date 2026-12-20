import SwiftUI

struct EditorRootView: View {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var vm: EditorViewModel
    let onClose: () -> Void

    init(
        project: VideoProject,
        store: ProjectStore,
        onClose: @escaping () -> Void
    ) {
        let videoURL = store.videoURL(for: project)
        let folderURL = store.selectedFolderURL
        let cacheDir = store.projectCacheDir(for: project)
        _vm = StateObject(
            wrappedValue: EditorViewModel(
                project: project,
                videoURL: videoURL,
                sourceFolderURL: folderURL,
                cacheDir: cacheDir,
                persist: { [weak store] clips in
                    store?.updateClips(projectID: project.id, clips: clips)
                },
                onExportedToFolder: { [weak store] in
                    Task { await store?.refreshFolder() }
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

            ZStack {
                ClipFlowTheme.bgPhone
                    .ignoresSafeArea()

                #if os(macOS)
                macKeyboardShortcuts
                #endif

                VStack(spacing: 0) {
                    // 顶部导航栏
                    HeaderBarView(
                        vm: vm,
                        isLandscape: isLandscape,
                        title: vm.title,
                        onBack: {
                            vm.teardown()
                            onClose()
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
                        TimelineTrackView(vm: vm, clock: vm.clock)
                        TrackToolbarView(vm: vm, isLandscape: isLandscape)
                    }
                    .frame(height: isLandscape ? 162 : 228)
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

                // 「批量操作」毛玻璃弹窗
                if vm.showBatchModal {
                    BatchOperationsSheet(vm: vm, isLandscape: isLandscape)
                        .transition(.opacity.combined(with: .scale(scale: 0.96)))
                }
            }
            .animation(.easeOut(duration: 0.18), value: vm.showBatchModal)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background {
                vm.flushPersist()
                vm.pause()
            }
        }
    }

    private var portraitSubBar: some View {
        HStack {
            TimecodeReadoutView(clock: vm.clock, totalDuration: vm.totalDuration)

            Spacer()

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

    #if os(macOS)
    private var macKeyboardShortcuts: some View {
        ZStack {
            Button("") { vm.togglePlay() }
                .keyboardShortcut(.space, modifiers: [])
            Button("") { vm.splitAtPlayhead(markSide: nil) }
                .keyboardShortcut("s", modifiers: [])
            Button("") { vm.splitAtPlayhead(markSide: nil) }
                .keyboardShortcut(.return, modifiers: [])
            Button("") { vm.toggleCurrentMarkDelete() }
                .keyboardShortcut("d", modifiers: [])
            Button("") { vm.toggleCurrentMarkDelete() }
                .keyboardShortcut(.delete, modifiers: [])
            Button("") { vm.toggleRangeMark() }
                .keyboardShortcut("m", modifiers: [])
            Button("") { vm.step(by: -0.1) }
                .keyboardShortcut(.leftArrow, modifiers: [])
            Button("") { vm.step(by: 0.1) }
                .keyboardShortcut(.rightArrow, modifiers: [])
            Button("") { vm.setZoom(vm.zoom * 1.2, showHud: true) }
                .keyboardShortcut("=", modifiers: [])
            Button("") { vm.setZoom(vm.zoom / 1.2, showHud: true) }
                .keyboardShortcut("-", modifiers: [])
            Button("") { vm.undo() }
                .keyboardShortcut("z", modifiers: [.command])
            Button("") { vm.redo() }
                .keyboardShortcut("z", modifiers: [.command, .shift])
            Button("") {
                if vm.showBatchModal && !vm.isExporting {
                    vm.showBatchModal = false
                }
            }
            .keyboardShortcut(.escape, modifiers: [])
        }
        .frame(width: 0, height: 0)
        .opacity(0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
    #endif
}
