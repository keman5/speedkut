import AVFoundation
import SwiftUI
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

struct MultiTrackEditorView: View {
    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject private var languageManager: LanguageManager
    @StateObject private var vm: MultiTrackEditorViewModel
    @State private var showExportTasks = false
    @State private var pendingImportTarget: MultiTrackAddTarget?
    @State private var showFileImporter = false
    @State private var importContentTypes: [UTType] = [.movie, .video]
    #if os(macOS)
    @State private var dropTargeted = false
    #endif
    let onClose: () -> Void

    private let trackHeaderWidth: CGFloat = 92
    private let rulerHeight: CGFloat = 24
    private let rowHeight: CGFloat = 46

    init(project: VideoProject, store: ProjectStore, onClose: @escaping () -> Void) {
        _vm = StateObject(wrappedValue: MultiTrackEditorViewModel(project: project, store: store))
        self.onClose = onClose
    }

    var body: some View {
        GeometryReader { geo in
            let isLandscape = geo.size.width > geo.size.height || geo.size.width >= 680

            ZStack {
                ClipFlowTheme.bgPhone.ignoresSafeArea()

                VStack(spacing: 0) {
                    headerBar(isLandscape: isLandscape)
                    previewStage
                    transportSubBar
                    timelineSection
                    bottomToolbar
                }

                VStack {
                    ToastOverlayView(message: vm.toastMessage, isVisible: vm.showToast)
                        .padding(.top, 50)
                    Spacer()
                }

                if vm.isImportingMedia {
                    ZStack {
                        Color.black.opacity(0.45).ignoresSafeArea()
                        VStack(spacing: 10) {
                            ProgressView().tint(.white)
                            Text(L10n.t("list.importing"))
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(.white)
                        }
                        .padding(20)
                        .background(ClipFlowTheme.bgCard, in: RoundedRectangle(cornerRadius: 14))
                    }
                }
            }
            #if os(macOS)
            .overlay {
                if dropTargeted {
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(ClipFlowTheme.iosBlue, lineWidth: 3)
                        .background(ClipFlowTheme.iosBlue.opacity(0.08))
                        .padding(6)
                        .allowsHitTesting(false)
                }
            }
            .dropDestination(for: URL.self) { urls, _ in
                let files = urls.filter(\.isFileURL)
                guard !files.isEmpty else { return false }
                let audioExts: Set<String> = ["mp3", "m4a", "wav", "aac", "flac", "aiff", "ogg"]
                let hasVideo = files.contains { !audioExts.contains($0.pathExtension.lowercased()) }
                let target: MultiTrackAddTarget = hasVideo ? .mainVideo : .audio(trackID: nil)
                Task { await vm.addMedia(urls: files, target: target) }
                return true
            } isTargeted: { dropTargeted = $0 }
            #endif
        }
        .preferredColorScheme(.dark)
        .onChange(of: scenePhase) { _, phase in
            if phase == .background {
                vm.flushPersist()
                vm.pause()
            }
        }
        .onDisappear {
            vm.teardown()
        }
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: importContentTypes,
            allowsMultipleSelection: true
        ) { result in
            guard let target = pendingImportTarget else { return }
            pendingImportTarget = nil
            if case .success(let urls) = result {
                Task { await vm.addMedia(urls: urls, target: target) }
            }
        }
        .sheet(isPresented: $showExportTasks) {
            ExportTasksSheet(manager: ExportManager.shared)
                .environmentObject(languageManager)
        }
    }

    // MARK: - 顶部栏

    private func headerBar(isLandscape: Bool) -> some View {
        HStack(spacing: 8) {
            Button {
                vm.teardown()
                onClose()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(ClipFlowTheme.textPrimary)
                    .frame(width: 26, height: 26)
                    .background(ClipFlowTheme.bgSurface, in: RoundedRectangle(cornerRadius: 7))
                    .overlay(RoundedRectangle(cornerRadius: 7).stroke(ClipFlowTheme.borderSubtle, lineWidth: 1))
            }
            .buttonStyle(.plain)

            iconHeaderButton("arrow.uturn.backward", disabled: !vm.canUndo) { vm.undo() }
            iconHeaderButton("arrow.uturn.forward", disabled: !vm.canRedo) { vm.redo() }

            HStack(spacing: 6) {
                Text(vm.title)
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Text(L10n.t("multitrack.badge"))
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(Color(hex: 0xC4B5FD))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color(hex: 0x7C3AED).opacity(0.28), in: Capsule())
            }

            Spacer(minLength: 4)

            Menu {
                Button {
                    triggerImport(.mainVideo)
                } label: {
                    Label(L10n.t("multitrack.add.main_video"), systemImage: "film")
                }
                Button {
                    triggerImport(.overlayVideo(trackID: nil))
                } label: {
                    Label(L10n.t("multitrack.add.overlay_video"), systemImage: "rectangle.stack.badge.plus")
                }
                Button {
                    triggerImport(.audio(trackID: nil))
                } label: {
                    Label(L10n.t("multitrack.add.audio"), systemImage: "waveform.badge.plus")
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "plus")
                        .font(.system(size: 10.5, weight: .bold))
                    if isLandscape {
                        Text(L10n.t("multitrack.add.media"))
                            .font(.system(size: 11, weight: .bold))
                    }
                }
                .foregroundStyle(.white)
                .padding(.horizontal, isLandscape ? 10 : 8)
                .frame(height: 26)
                .background(ClipFlowTheme.bgCard, in: RoundedRectangle(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7).stroke(ClipFlowTheme.borderStrong, lineWidth: 1))
            }
            #if os(macOS)
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            #endif
            .fixedSize()

            MultiTrackExportProgressButton {
                showExportTasks = true
            }

            Menu {
                if let folder = vm.sourceFolderURL {
                    Button {
                        vm.startExport(to: .originalFolder(folder), onCloseEditor: onClose)
                    } label: {
                        Label(L10n.t("export.dest.folder"), systemImage: "folder.badge.plus")
                    }
                }
                Button {
                    vm.startExport(to: .photos, onCloseEditor: onClose)
                } label: {
                    Label(L10n.t("export.dest.photos"), systemImage: "photo.on.rectangle")
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "square.and.arrow.up")
                        .font(.system(size: 11, weight: .bold))
                    if isLandscape {
                        Text(L10n.t("toolbar.export"))
                            .font(.system(size: 11, weight: .bold))
                    }
                }
                .foregroundStyle(.white)
                .padding(.horizontal, isLandscape ? 10 : 8)
                .frame(height: 26)
                .background(ClipFlowTheme.batchGradient, in: RoundedRectangle(cornerRadius: 7))
            }
            #if os(macOS)
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            #endif
            .fixedSize()
        }
        .padding(.horizontal, 10)
        .frame(height: 44)
        .background(ClipFlowTheme.bgPhone)
        .overlay(alignment: .bottom) {
            Rectangle().fill(ClipFlowTheme.borderSubtle).frame(height: 1)
        }
    }

    private func iconHeaderButton(_ name: String, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: name)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(ClipFlowTheme.textPrimary)
                .frame(width: 26, height: 26)
                .background(ClipFlowTheme.bgSurface, in: RoundedRectangle(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7).stroke(ClipFlowTheme.borderSubtle, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.35 : 1)
    }

    // MARK: - 实时合成预览区

    private var previewStage: some View {
        GeometryReader { geo in
            let availW = max(1, geo.size.width - 16)
            let availH = max(1, geo.size.height - 12)
            let ratio = max(0.25, min(4.0, vm.videoAspectRatio))
            let size = fittedSize(aspectRatio: ratio, in: CGSize(width: availW, height: availH))

            ZStack {
                ClipFlowTheme.bgPreview

                MultiTrackPlayerLayerView(player: vm.player)
                    .frame(width: size.width, height: size.height)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(alignment: .bottomTrailing) {
                        if !vm.activeVideoLabel.isEmpty {
                            Text(vm.activeVideoLabel)
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.92))
                                .lineLimit(1)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Color.black.opacity(0.66), in: Capsule())
                                .padding(8)
                        }
                    }

                if vm.isBuildingComposition {
                    ProgressView()
                        .tint(.white)
                        .padding(10)
                        .background(Color.black.opacity(0.5), in: Circle())
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func fittedSize(aspectRatio: CGFloat, in container: CGSize) -> CGSize {
        guard container.width > 0, container.height > 0 else { return container }
        if aspectRatio > container.width / container.height {
            return CGSize(width: container.width, height: container.width / aspectRatio)
        }
        return CGSize(width: container.height * aspectRatio, height: container.height)
    }

    // MARK: - 播控子条

    private var transportSubBar: some View {
        HStack(spacing: 10) {
            MultiTrackTimecodeView(clock: vm.clock, total: vm.totalDuration)

            Spacer(minLength: 4)

            HStack(spacing: 6) {
                Button { vm.step(by: -0.1) } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(ClipFlowTheme.textPrimary)
                        .frame(width: 24, height: 24)
                        .background(ClipFlowTheme.bgCard, in: RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)

                Button { vm.togglePlay() } label: {
                    Image(systemName: vm.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(ClipFlowTheme.bgPhone)
                        .offset(x: vm.isPlaying ? 0 : 1)
                        .frame(width: 28, height: 28)
                        .background(Color.white, in: Circle())
                }
                .buttonStyle(.plain)

                Button { vm.step(by: 0.1) } label: {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(ClipFlowTheme.textPrimary)
                        .frame(width: 24, height: 24)
                        .background(ClipFlowTheme.bgCard, in: RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)
            }

            Spacer(minLength: 4)

            HStack(spacing: 4) {
                Button { vm.adjustZoom(by: 0.75) } label: {
                    Image(systemName: "minus.magnifyingglass")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(ClipFlowTheme.textSecondary)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)

                Button { vm.toggleFitTimeline() } label: {
                    Text(L10n.t("multitrack.fit"))
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(vm.fitsTimeline ? .white : ClipFlowTheme.textSecondary)
                        .padding(.horizontal, 6)
                        .frame(height: 22)
                        .background(vm.fitsTimeline ? ClipFlowTheme.iosBlue : ClipFlowTheme.bgCard, in: RoundedRectangle(cornerRadius: 5))
                }
                .buttonStyle(.plain)

                Button { vm.adjustZoom(by: 1.33) } label: {
                    Image(systemName: "plus.magnifyingglass")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(ClipFlowTheme.textSecondary)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 36)
        .background(ClipFlowTheme.bgSurface)
        .overlay(alignment: .top) { Rectangle().fill(ClipFlowTheme.borderSubtle).frame(height: 1) }
        .overlay(alignment: .bottom) { Rectangle().fill(ClipFlowTheme.borderSubtle).frame(height: 1) }
    }

    // MARK: - 多轨道时间轴区

    private var timelineSection: some View {
        let tracks = vm.displayTracks
        let laneHeight = CGFloat(tracks.count) * (rowHeight + 6) + 12
        let maxHeight: CGFloat = 280
        let contentHeight = min(maxHeight, max(120, laneHeight + rulerHeight))

        return GeometryReader { geo in
            let availLaneWidth = max(120, geo.size.width - trackHeaderWidth)
            let pps = vm.pxPerSec
            let totalWidth = max(availLaneWidth, CGFloat(vm.totalDuration * pps) + 120)

            HStack(spacing: 0) {
                // 左侧固定轨道头
                VStack(spacing: 0) {
                    Color.clear
                        .frame(height: rulerHeight)
                        .overlay(alignment: .bottom) {
                            Rectangle().fill(ClipFlowTheme.borderSubtle).frame(height: 1)
                        }

                    ScrollView(.vertical, showsIndicators: false) {
                        VStack(spacing: 6) {
                            ForEach(tracks) { track in
                                trackHeader(track)
                                    .frame(height: rowHeight)
                            }
                        }
                        .padding(.vertical, 6)
                    }
                }
                .frame(width: trackHeaderWidth)
                .background(ClipFlowTheme.bgSurface)
                .overlay(alignment: .trailing) {
                    Rectangle().fill(ClipFlowTheme.borderSubtle).frame(width: 1)
                }

                // 右侧水平滚动时间轴
                ScrollView(.horizontal, showsIndicators: true) {
                    ZStack(alignment: .topLeading) {
                        VStack(spacing: 0) {
                            MultiTrackRulerView(
                                duration: vm.totalDuration,
                                pxPerSec: pps,
                                width: totalWidth,
                                onSeek: { vm.seek(to: $0) }
                            )
                            .frame(width: totalWidth, height: rulerHeight)

                            ScrollView(.vertical, showsIndicators: false) {
                                VStack(spacing: 6) {
                                    ForEach(tracks) { track in
                                        trackLane(track, pps: pps, totalWidth: totalWidth)
                                            .frame(width: totalWidth, height: rowHeight)
                                    }
                                }
                                .padding(.vertical, 6)
                            }
                        }

                        MultiTrackPlayheadOverlay(
                            clock: vm.clock,
                            pxPerSec: pps,
                            height: max(contentHeight, laneHeight + rulerHeight)
                        )
                    }
                    .frame(width: totalWidth, alignment: .leading)
                }
                .onAppear { vm.updateViewportWidth(availLaneWidth) }
                .onChange(of: availLaneWidth) { _, newW in vm.updateViewportWidth(newW) }
            }
        }
        .frame(height: contentHeight)
        .background(ClipFlowTheme.bgTrack)
    }

    private func trackHeader(_ track: TimelineTrack) -> some View {
        let tint = trackColor(for: track.kind)
        return VStack(spacing: 4) {
            HStack(spacing: 4) {
                Text(track.name)
                    .font(ClipFlowTheme.mono(10.5, weight: .bold))
                    .foregroundStyle(tint)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(tint.opacity(0.18), in: RoundedRectangle(cornerRadius: 4))

                Spacer(minLength: 2)

                Button {
                    let target: MultiTrackAddTarget
                    switch track.kind {
                    case .mainVideo: target = .mainVideo
                    case .overlayVideo: target = .overlayVideo(trackID: track.id)
                    case .audio: target = .audio(trackID: track.id)
                    }
                    triggerImport(target)
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(ClipFlowTheme.textPrimary)
                        .frame(width: 18, height: 18)
                        .background(ClipFlowTheme.bgCard, in: RoundedRectangle(cornerRadius: 4))
                }
                .buttonStyle(.plain)
            }

            HStack(spacing: 4) {
                Button {
                    vm.toggleTrackMute(track.id)
                } label: {
                    Image(systemName: track.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(track.isMuted ? ClipFlowTheme.iosRed : ClipFlowTheme.textSecondary)
                        .frame(width: 22, height: 18)
                        .background(ClipFlowTheme.bgCard, in: RoundedRectangle(cornerRadius: 4))
                }
                .buttonStyle(.plain)

                if track.kind != .audio {
                    Button {
                        vm.toggleTrackHidden(track.id)
                    } label: {
                        Image(systemName: track.isHidden ? "eye.slash.fill" : "eye.fill")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(track.isHidden ? ClipFlowTheme.iosAmber : ClipFlowTheme.textSecondary)
                            .frame(width: 22, height: 18)
                            .background(ClipFlowTheme.bgCard, in: RoundedRectangle(cornerRadius: 4))
                    }
                    .buttonStyle(.plain)
                }

                if track.kind != .mainVideo {
                    Menu {
                        if track.kind == .overlayVideo {
                            Button { vm.moveOverlayTrack(track.id, direction: 1) } label: {
                                Label(L10n.t("multitrack.track.move_up"), systemImage: "arrow.up")
                            }
                            Button { vm.moveOverlayTrack(track.id, direction: -1) } label: {
                                Label(L10n.t("multitrack.track.move_down"), systemImage: "arrow.down")
                            }
                            Divider()
                        }
                        Button { vm.setTrackVolume(track.id, volume: 0.5) } label: { Text("50%") }
                        Button { vm.setTrackVolume(track.id, volume: 1.0) } label: { Text("100%") }
                        Button { vm.setTrackVolume(track.id, volume: 1.5) } label: { Text("150%") }
                        Divider()
                        Button(role: .destructive) { vm.removeTrack(track.id) } label: {
                            Label(L10n.t("common.delete"), systemImage: "trash")
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundStyle(ClipFlowTheme.textSecondary)
                            .frame(width: 22, height: 18)
                            .background(ClipFlowTheme.bgCard, in: RoundedRectangle(cornerRadius: 4))
                    }
                    #if os(macOS)
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    #endif
                }
            }
        }
        .padding(.horizontal, 6)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ClipFlowTheme.bgSurface)
        .overlay(alignment: .bottom) {
            Rectangle().fill(ClipFlowTheme.borderSubtle.opacity(0.6)).frame(height: 1)
        }
    }

    private func trackLane(_ track: TimelineTrack, pps: Double, totalWidth: CGFloat) -> some View {
        ZStack(alignment: .leading) {
            RoundedRectangle(cornerRadius: 6)
                .fill(Color.white.opacity(0.03))
                .frame(width: totalWidth, height: rowHeight)

            if track.clips.isEmpty {
                Text(L10n.t(track.kind == .audio ? "multitrack.empty_audio" : "multitrack.empty_overlay"))
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(ClipFlowTheme.textMuted.opacity(0.7))
                    .padding(.leading, 10)
            }

            ForEach(track.clips) { clip in
                let isSelected = vm.selectedTrackID == track.id && vm.selectedClipID == clip.id
                MultiTrackClipBlock(
                    clip: clip,
                    trackKind: track.kind,
                    title: vm.displayName(for: clip),
                    pps: pps,
                    isSelected: isSelected,
                    isTrackMuted: track.isMuted,
                    isTrackHidden: track.isHidden,
                    onSelect: { vm.selectClip(trackID: track.id, clipID: clip.id) },
                    onBeginEdit: { vm.beginInteractiveEdit() },
                    onMove: { newStart in
                        vm.moveFreeClip(trackID: track.id, clipID: clip.id, toTimelineStart: newStart)
                    },
                    onTrim: { newSrcStart, newSrcEnd in
                        vm.trimClip(trackID: track.id, clipID: clip.id, newSrcStart: newSrcStart, newSrcEnd: newSrcEnd)
                    }
                )
            }
        }
    }

    private func trackColor(for kind: TrackKind) -> Color {
        switch kind {
        case .mainVideo: return ClipFlowTheme.iosBlue
        case .overlayVideo: return Color(hex: 0xA855F7)
        case .audio: return ClipFlowTheme.iosGreen
        }
    }

    // MARK: - 底部工具栏

    private var bottomToolbar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                toolButton(L10n.t("toolbar.cut"), icon: "scissors", tint: ClipFlowTheme.accentOrange) {
                    vm.splitAtPlayhead()
                }

                toolButton(
                    L10n.t(vm.selectedClip?.markedDelete == true ? "toolbar.unmark.short" : "toolbar.mark.short"),
                    icon: vm.selectedClip?.markedDelete == true ? "arrow.uturn.left" : "flag.fill",
                    tint: ClipFlowTheme.iosRed,
                    disabled: vm.selectedClip == nil
                ) {
                    vm.toggleMarkDeleteSelected()
                }

                toolButton(L10n.t("common.delete"), icon: "trash", tint: ClipFlowTheme.iosRed, disabled: vm.selectedClip == nil) {
                    vm.deleteSelectedClip()
                }

                if vm.markedDeleteCount > 0 {
                    toolButton(L10n.f("multitrack.delete_marked", vm.markedDeleteCount), icon: "trash.fill", tint: ClipFlowTheme.iosRed) {
                        vm.batchDeleteMarked()
                    }
                }

                if vm.isSelectedClipOnMainTrack {
                    toolButton(L10n.t("multitrack.move_left"), icon: "arrow.left", tint: ClipFlowTheme.textPrimary, disabled: !vm.canMoveSelectedLeft) {
                        vm.moveSelectedMainClip(offset: -1)
                    }
                    toolButton(L10n.t("multitrack.move_right"), icon: "arrow.right", tint: ClipFlowTheme.textPrimary, disabled: !vm.canMoveSelectedRight) {
                        vm.moveSelectedMainClip(offset: 1)
                    }
                } else if vm.selectedClip != nil {
                    toolButton(L10n.t("multitrack.align_playhead"), icon: "arrow.right.to.line", tint: ClipFlowTheme.iosBlue) {
                        vm.alignSelectedFreeClipToPlayhead()
                    }
                }

                if let clip = vm.selectedClip {
                    toolButton(
                        L10n.t(clip.isMuted ? "multitrack.unmute" : "multitrack.mute"),
                        icon: clip.isMuted ? "speaker.slash.fill" : "speaker.wave.2",
                        tint: clip.isMuted ? ClipFlowTheme.iosAmber : ClipFlowTheme.textSecondary
                    ) {
                        vm.toggleSelectedClipMute()
                    }
                }

                Menu {
                    Button { vm.addOverlayVideoTrack() } label: {
                        Label(L10n.t("multitrack.add_track.overlay"), systemImage: "rectangle.stack.badge.plus")
                    }
                    Button { vm.addAudioTrack() } label: {
                        Label(L10n.t("multitrack.add_track.audio"), systemImage: "waveform.badge.plus")
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "plus.rectangle.on.rectangle")
                            .font(.system(size: 11, weight: .bold))
                        Text(L10n.t("multitrack.add_track"))
                            .font(.system(size: 11.5, weight: .bold))
                    }
                    .foregroundStyle(Color(hex: 0xC4B5FD))
                    .padding(.horizontal, 10)
                    .frame(height: 30)
                    .background(Color(hex: 0x7C3AED).opacity(0.2), in: RoundedRectangle(cornerRadius: 8))
                }
                #if os(macOS)
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                #endif
            }
            .padding(.horizontal, 12)
        }
        .frame(height: 46)
        .background(ClipFlowTheme.bgSurface)
        .overlay(alignment: .top) { Rectangle().fill(ClipFlowTheme.borderSubtle).frame(height: 1) }
    }

    private func toolButton(_ title: String, icon: String, tint: Color, disabled: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 10.5, weight: .bold))
                Text(title)
                    .font(.system(size: 11.5, weight: .semibold))
            }
            .foregroundStyle(tint)
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.36 : 1)
        .fixedSize()
    }

    // MARK: - 文件选择

    private func triggerImport(_ target: MultiTrackAddTarget) {
        let isAudio: Bool
        if case .audio = target { isAudio = true } else { isAudio = false }

        #if os(macOS)
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = isAudio
            ? [.audio, .mp3, .mpeg4Audio, .wav, .movie, .video]
            : ProjectStore.videoContentTypes
        panel.begin { response in
            guard response == .OK, !panel.urls.isEmpty else { return }
            Task { await vm.addMedia(urls: panel.urls, target: target) }
        }
        #else
        pendingImportTarget = target
        importContentTypes = isAudio
            ? [.audio, .mp3, .mpeg4Audio, .wav, .movie]
            : [.movie, .video]
        showFileImporter = true
        #endif
    }
}

// MARK: - 片段卡片（支持点击选中、自由轨拖动定位、左右手柄裁剪）

private struct MultiTrackClipBlock: View {
    let clip: TimelineClip
    let trackKind: TrackKind
    let title: String
    let pps: Double
    let isSelected: Bool
    let isTrackMuted: Bool
    let isTrackHidden: Bool
    let onSelect: () -> Void
    let onBeginEdit: () -> Void
    let onMove: (Double) -> Void
    let onTrim: (Double, Double) -> Void

    @State private var dragStartTimeline: Double?
    @State private var trimOriginStart: Double?
    @State private var trimOriginEnd: Double?

    private var baseColor: Color {
        if clip.markedDelete { return ClipFlowTheme.iosRed }
        switch trackKind {
        case .mainVideo: return ClipFlowTheme.iosBlue
        case .overlayVideo: return Color(hex: 0x9333EA)
        case .audio: return ClipFlowTheme.iosGreen
        }
    }

    var body: some View {
        let width = max(18, CGFloat(clip.duration * pps))
        let offsetX = CGFloat(clip.timelineStart * pps)

        ZStack(alignment: .leading) {
            RoundedRectangle(cornerRadius: 6)
                .fill(baseColor.opacity(isTrackHidden ? 0.16 : (clip.markedDelete ? 0.3 : 0.32)))

            if clip.markedDelete {
                DiagonalStripesView(
                    stripeColor: ClipFlowTheme.iosRed.opacity(0.28),
                    backgroundColor: .clear,
                    stripeWidth: 6,
                    spacing: 6
                )
                .clipShape(RoundedRectangle(cornerRadius: 6))
            }

            HStack(spacing: 4) {
                if clip.isMuted || isTrackMuted {
                    Image(systemName: "speaker.slash.fill")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(.white.opacity(0.8))
                }
                Text(title)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                if width > 78 {
                    Spacer(minLength: 2)
                    Text(ClipFlowTheme.fmtShort(clip.duration))
                        .font(ClipFlowTheme.mono(9, weight: .medium))
                        .foregroundStyle(.white.opacity(0.75))
                }
            }
            .padding(.horizontal, isSelected ? 10 : 6)

            if isSelected {
                HStack(spacing: 0) {
                    trimHandle(isLeft: true)
                    Spacer()
                    trimHandle(isLeft: false)
                }
            }
        }
        .frame(width: width, height: 40)
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(isSelected ? Color.white : baseColor.opacity(0.75), lineWidth: isSelected ? 1.8 : 1)
        )
        .contentShape(Rectangle())
        .onTapGesture {
            onSelect()
        }
        .gesture(
            trackKind == .mainVideo ? nil :
                DragGesture(minimumDistance: 6)
                    .onChanged { value in
                        if dragStartTimeline == nil {
                            onSelect()
                            onBeginEdit()
                            dragStartTimeline = clip.timelineStart
                        }
                        let deltaSec = Double(value.translation.width) / max(1, pps)
                        onMove((dragStartTimeline ?? clip.timelineStart) + deltaSec)
                    }
                    .onEnded { _ in
                        dragStartTimeline = nil
                    }
        )
        .offset(x: offsetX)
    }

    private func trimHandle(isLeft: Bool) -> some View {
        Rectangle()
            .fill(Color.white.opacity(0.92))
            .frame(width: 7, height: 40)
            .overlay(
                RoundedRectangle(cornerRadius: 1)
                    .fill(Color.black.opacity(0.5))
                    .frame(width: 2, height: 14)
            )
            .clipShape(RoundedRectangle(cornerRadius: 3))
            .contentShape(Rectangle().inset(by: -4))
            .gesture(
                DragGesture(minimumDistance: 2)
                    .onChanged { value in
                        if trimOriginStart == nil {
                            onBeginEdit()
                            trimOriginStart = clip.srcStart
                            trimOriginEnd = clip.srcEnd
                        }
                        let deltaSec = Double(value.translation.width) / max(1, pps)
                        let s0 = trimOriginStart ?? clip.srcStart
                        let e0 = trimOriginEnd ?? clip.srcEnd
                        if isLeft {
                            onTrim(s0 + deltaSec, e0)
                        } else {
                            onTrim(s0, e0 + deltaSec)
                        }
                    }
                    .onEnded { _ in
                        trimOriginStart = nil
                        trimOriginEnd = nil
                    }
            )
    }
}

// MARK: - 标尺、播放头与局部订阅组件

private struct MultiTrackTimecodeView: View {
    @ObservedObject var clock: PlayheadClock
    let total: Double

    var body: some View {
        HStack(spacing: 3) {
            Text(ClipFlowTheme.fmtShort(clock.currentTime))
                .font(ClipFlowTheme.mono(12, weight: .bold))
                .foregroundStyle(.white)
            Text("/")
                .font(ClipFlowTheme.mono(11, weight: .medium))
                .foregroundStyle(ClipFlowTheme.textMuted)
            Text(ClipFlowTheme.fmtShort(total))
                .font(ClipFlowTheme.mono(11, weight: .medium))
                .foregroundStyle(ClipFlowTheme.textSecondary)
        }
    }
}

private struct MultiTrackRulerView: View {
    let duration: Double
    let pxPerSec: Double
    let width: CGFloat
    let onSeek: (Double) -> Void

    var body: some View {
        let step = TimelineLayout.rulerStep(pointsPerSecond: pxPerSec)
        Canvas { context, size in
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(ClipFlowTheme.bgSurface))
            var t = 0.0
            while t <= duration + step {
                let x = CGFloat(t * pxPerSec)
                if x > size.width { break }
                let tick = Path(CGRect(x: x, y: size.height - 8, width: 1, height: 8))
                context.fill(tick, with: .color(Color.white.opacity(0.32)))
                let label = Text(ClipFlowTheme.fmtShort(t))
                    .font(ClipFlowTheme.mono(9, weight: .medium))
                    .foregroundColor(ClipFlowTheme.textSecondary)
                context.draw(label, at: CGPoint(x: x + 4, y: 7), anchor: .topLeading)
                t += step
            }
            let bottomLine = Path(CGRect(x: 0, y: size.height - 1, width: size.width, height: 1))
            context.fill(bottomLine, with: .color(ClipFlowTheme.borderSubtle))
        }
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    let sec = Double(value.location.x) / max(1, pxPerSec)
                    onSeek(sec)
                }
        )
    }
}

private struct MultiTrackPlayheadOverlay: View {
    @ObservedObject var clock: PlayheadClock
    let pxPerSec: Double
    let height: CGFloat

    var body: some View {
        let x = CGFloat(clock.currentTime * pxPerSec)
        VStack(spacing: 0) {
            Capsule()
                .fill(Color.white)
                .frame(width: 10, height: 10)
            Rectangle()
                .fill(Color.white)
                .frame(width: 2, height: max(0, height - 10))
        }
        .shadow(color: .black.opacity(0.6), radius: 3)
        .offset(x: x - 5)
        .allowsHitTesting(false)
    }
}

private struct MultiTrackExportProgressButton: View {
    @ObservedObject private var manager = ExportManager.shared
    let action: () -> Void

    var body: some View {
        if !manager.jobs.isEmpty {
            ExportProgressEntryButton(manager: manager, compact: true, action: action)
        }
    }
}

// MARK: - 独立 AVPlayerLayer 渲染视图（避免修改单视频 PreviewStageView）

#if os(iOS)
private struct MultiTrackPlayerLayerView: UIViewRepresentable {
    let player: AVPlayer

    func makeUIView(context: Context) -> PlayerView {
        let view = PlayerView()
        view.playerLayer.player = player
        view.playerLayer.videoGravity = .resizeAspect
        view.backgroundColor = .black
        return view
    }

    func updateUIView(_ uiView: PlayerView, context: Context) {
        if uiView.playerLayer.player !== player {
            uiView.playerLayer.player = player
        }
    }

    final class PlayerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }
}
#elseif os(macOS)
private struct MultiTrackPlayerLayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> PlayerView {
        let view = PlayerView()
        view.playerLayer.player = player
        view.playerLayer.videoGravity = .resizeAspect
        return view
    }

    func updateNSView(_ nsView: PlayerView, context: Context) {
        if nsView.playerLayer.player !== player {
            nsView.playerLayer.player = player
        }
    }

    final class PlayerView: NSView {
        let playerLayer = AVPlayerLayer()

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            layer = playerLayer
            playerLayer.backgroundColor = NSColor.black.cgColor
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }
    }
}
#endif
