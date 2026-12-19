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
        let cacheDir = store.projectCacheDir(for: project)
        _vm = StateObject(
            wrappedValue: EditorViewModel(
                project: project,
                videoURL: videoURL,
                cacheDir: cacheDir,
                persist: { [weak store] clips in
                    store?.updateClips(projectID: project.id, clips: clips)
                }
            )
        )
        self.onClose = onClose
    }

    var body: some View {
        GeometryReader { geo in
            let isLandscape = geo.size.width > geo.size.height

            ZStack {
                ClipFlowTheme.bgPhone
                    .ignoresSafeArea()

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

                    // 底部 100% 全宽一体化轨道
                    VStack(spacing: 0) {
                        TrackToolbarView(vm: vm, isLandscape: isLandscape)
                        TimelineTrackView(vm: vm)
                    }
                    .frame(height: isLandscape ? 152 : 204)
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
            HStack(spacing: 2) {
                Text(ClipFlowTheme.fmtShort(vm.currentTime))
                    .foregroundStyle(.white)
                Text("/ \(ClipFlowTheme.fmtShort(vm.totalDuration))")
                    .foregroundStyle(ClipFlowTheme.textMuted)
            }
            .font(ClipFlowTheme.mono(11, weight: .semibold))

            Spacer()

            HStack(spacing: 2) {
                Button {
                    vm.setSkipMode(false)
                } label: {
                    Text("原片预览")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(!vm.skipMarked ? .white : ClipFlowTheme.textSecondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(!vm.skipMarked ? ClipFlowTheme.bgCardHover : .clear)
                        .clipShape(Capsule())
                }

                Button {
                    vm.setSkipMode(true)
                } label: {
                    Text("跳删预览")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(vm.skipMarked ? ClipFlowTheme.iosGreen : ClipFlowTheme.textSecondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(vm.skipMarked ? ClipFlowTheme.iosGreen.opacity(0.22) : .clear)
                        .clipShape(Capsule())
                }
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
}
