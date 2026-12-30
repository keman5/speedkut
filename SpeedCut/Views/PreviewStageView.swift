import AVFoundation
import SwiftUI

private struct DecodedFrameView: View {
    @ObservedObject var preview: DecodedPreview

    var body: some View {
        if let image = preview.image {
            Image(decorative: image, scale: 1)
                .resizable()
                .scaledToFit()
        } else {
            ProgressView()
        }
    }
}

struct PreviewStageView: View {
    @ObservedObject var vm: EditorViewModel
    @AppStorage("editor.showVideoPreview") private var showVideoPreview = true
    let isLandscape: Bool

    var body: some View {
        GeometryReader { geo in
            let padH: CGFloat = 8
            let padV: CGFloat = isLandscape ? 3 : 4
            let titleHeight: CGFloat = isLandscape ? 18 : 20
            let titleSpacing: CGFloat = isLandscape ? 4 : 6
            let availW = max(1, geo.size.width - padH * 2)
            #if os(macOS)
            let titleInset: CGFloat = 156
            #else
            let titleInset: CGFloat = 40
            #endif
            let availH = max(1, geo.size.height - padV * 2 - titleHeight - titleSpacing)
            let ratio = max(0.2, min(5.0, vm.videoAspectRatio))
            let boxSize = maxFittedSize(aspectRatio: ratio, in: CGSize(width: availW, height: availH))

            ZStack {
                ClipFlowTheme.bgPreview

                // 视频标题紧贴视频预览画布正上方（无论横竖屏或视频比例均不留空隙）
                VStack(spacing: titleSpacing) {
                    Text(vm.title)
                        .font(.system(size: isLandscape ? 11.5 : 12, weight: .semibold))
                        .foregroundStyle(ClipFlowTheme.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: min(max(1, availW - 2 * titleInset), max(boxSize.width, 240)), alignment: .center)
                        .frame(height: titleHeight)

                    previewBox
                        .frame(width: boxSize.width, height: boxSize.height)
                        .animation(.easeOut(duration: 0.16), value: vm.videoAspectRatio)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .overlay(alignment: .topTrailing) {
                let label = L10n.t(showVideoPreview ? "preview.hide" : "preview.show")
                Button {
                    showVideoPreview.toggle()
                } label: {
                    #if os(macOS)
                    Label(label, systemImage: showVideoPreview ? "eye.slash" : "eye")
                        .labelStyle(.titleAndIcon)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .frame(height: 30)
                        .background(ClipFlowTheme.bgCard, in: Capsule())
                        .overlay(Capsule().strokeBorder(ClipFlowTheme.borderStrong, lineWidth: 1))
                        .fixedSize()
                    #else
                    Image(systemName: showVideoPreview ? "eye" : "eye.slash")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 32, height: 28)
                        .background(.black.opacity(0.7), in: Capsule())
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                    #endif
                }
                .buttonStyle(.plain)
                #if os(macOS)
                .focusEffectDisabled()
                .padding(10)
                #endif
                .accessibilityLabel(label)
                .help(label)
            }
            .modifier(PreviewVolume(height: availH))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func maxFittedSize(aspectRatio: CGFloat, in container: CGSize) -> CGSize {
        guard container.width > 0, container.height > 0, aspectRatio > 0 else {
            return container
        }
        let containerRatio = container.width / container.height
        if aspectRatio > containerRatio {
            // 视频更宽：撑满宽度
            let w = container.width
            return CGSize(width: w, height: w / aspectRatio)
        } else {
            // 视频更高（如竖屏）：撑满高度
            let h = container.height
            return CGSize(width: h * aspectRatio, height: h)
        }
    }

    @ViewBuilder
    private var previewBox: some View {
        let isMarkedDelete = vm.activeClipMarkedDelete
        let clipIndex = vm.activeClipIndex + 1

        ZStack {
            // 真实视频画面渲染层（代理就绪后优先硬件 AVPlayerLayer，保证 MKV/TS/AV1 也能 60fps 全关键帧搓轨）
            if let preview = vm.decodedPreview, !vm.isUsingProxy {
                DecodedFrameView(preview: preview)
            } else {
                AVPlayerLayerView(player: vm.player, scrubPreview: vm.scrubPreviewLayer)
            }

            // 只遮住画面，保持播放器和拖动预览层挂载。
            if !showVideoPreview {
                Color(hex: 0x101218)
                    .overlay {
                        Image(systemName: "eye.slash")
                            .resizable()
                            .scaledToFit()
                            .foregroundStyle(.white.opacity(0.32))
                            .frame(maxWidth: 112, maxHeight: 80)
                            .padding(16)
                    }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .transition(.identity)
            }

            // 已标删斜向红色条纹遮罩
            if isMarkedDelete {
                DiagonalStripesView(
                    stripeColor: ClipFlowTheme.iosRed.opacity(0.24),
                    backgroundColor: Color.black.opacity(0.38),
                    stripeWidth: 10,
                    spacing: 10
                )
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

                Text(L10n.t("preview.marked_banner"))
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(ClipFlowTheme.iosRed.opacity(0.94))
                    .clipShape(Capsule())
                    .shadow(color: .black.opacity(0.55), radius: 8, y: 3)
            }

            // 右下角当前片段状态角标
            VStack {
                Spacer()
                HStack {
                    Spacer()
                    HStack(spacing: 5) {
                        Circle()
                            .fill(isMarkedDelete ? ClipFlowTheme.iosRed : ClipFlowTheme.iosGreen)
                            .frame(width: 6, height: 6)
                        Text(L10n.f(isMarkedDelete ? "preview.clip_status.delete" : "preview.clip_status.keep", clipIndex))
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(isMarkedDelete ? ClipFlowTheme.iosRed : ClipFlowTheme.iosGreen)
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(Color(hex: 0x0B0B0F, opacity: isMarkedDelete ? 0.84 : 0.78))
                    .overlay(
                        Capsule().stroke(
                            (isMarkedDelete ? ClipFlowTheme.iosRed : ClipFlowTheme.iosGreen).opacity(0.78),
                            lineWidth: 1
                        )
                    )
                    .clipShape(Capsule())
                }
            }
            .padding(8)
        }
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.black)
                .shadow(color: .black.opacity(0.65), radius: 14, y: 6)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(ClipFlowTheme.borderSubtle, lineWidth: 1)
        )
        .onTapGesture {
            vm.togglePlay()
        }
    }
}

#if os(iOS)
private struct AVPlayerLayerView: UIViewRepresentable {
    let player: AVPlayer
    let scrubPreview: CALayer

    func makeUIView(context: Context) -> PlayerContainerView {
        let view = PlayerContainerView()
        // 播放器会管理自己的视频子层，拖动预览单独放在播放器上方。
        view.layer.addSublayer(view.playerLayer)
        view.installPreview(scrubPreview)
        view.playerLayer.player = player
        view.playerLayer.videoGravity = .resizeAspect
        view.backgroundColor = .black
        view.layer.cornerRadius = 10
        view.layer.cornerCurve = .continuous
        view.clipsToBounds = true
        return view
    }

    func updateUIView(_ uiView: PlayerContainerView, context: Context) {
        uiView.installPreview(scrubPreview)
        if uiView.playerLayer.player !== player {
            uiView.playerLayer.player = player
        }
    }

    final class PlayerContainerView: UIView {
        let playerLayer = AVPlayerLayer()
        private weak var scrubPreview: CALayer?

        func installPreview(_ preview: CALayer) {
            guard preview.superlayer !== layer else { return }
            if scrubPreview?.superlayer === layer { scrubPreview?.removeFromSuperlayer() }
            scrubPreview = preview
            layer.addSublayer(preview)
            setNeedsLayout()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            playerLayer.frame = bounds
            scrubPreview?.frame = bounds
            CATransaction.commit()
        }
    }
}
#elseif os(macOS)
import AppKit

private struct AVPlayerLayerView: NSViewRepresentable {
    let player: AVPlayer

    let scrubPreview: CALayer

    func makeNSView(context: Context) -> PlayerContainerView {
        let view = PlayerContainerView()
        scrubPreview.frame = view.playerLayer.bounds
        view.playerLayer.addSublayer(scrubPreview)
        view.playerLayer.player = player
        view.playerLayer.videoGravity = .resizeAspect
        return view
    }

    func updateNSView(_ nsView: PlayerContainerView, context: Context) {
        if nsView.playerLayer.player !== player {
            nsView.playerLayer.player = player
        }
    }

    final class PlayerContainerView: NSView {
        let playerLayer = AVPlayerLayer()

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            layer = playerLayer
            playerLayer.backgroundColor = NSColor.black.cgColor
            playerLayer.cornerRadius = 10
            playerLayer.cornerCurve = .continuous
            playerLayer.masksToBounds = true
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }
    }
}
#endif

private struct PreviewVolume: ViewModifier {
    let height: CGFloat
    @State private var vertical: Bool?
    @State private var previousY: CGFloat = 0
    @State private var level: Float?
    @State private var showLevel = false
    @State private var hideTask: Task<Void, Never>?
    #if os(iOS)
    @StateObject private var control = SystemVolumeControl()
    #endif

    func body(content: Content) -> some View {
        content
            .contentShape(Rectangle())
            #if os(iOS)
            .background {
                VolumeControl(view: control.view)
                    .frame(width: 120, height: 32)
                    .opacity(0.01).allowsHitTesting(false).accessibilityHidden(true)
            }
            #else
            .background {
                MacTrackScrollMonitor(onScroll: { _, dy, _ in adjust(Float(dy)) },
                                      onScrollEnded: {}, volumeMode: true)
            }
            #endif
            .simultaneousGesture(DragGesture(minimumDistance: 10)
                .onChanged { value in
                    let delta = value.translation
                    if vertical == nil { vertical = abs(delta.height) > abs(delta.width) }
                    guard vertical == true else { return }
                    adjust(Float((previousY - delta.height) / max(160, height * 0.8)))
                    previousY = delta.height
                }
                .onEnded { _ in
                    previousY = 0
                    vertical = nil
                })
            .overlay(alignment: .top) {
                if showLevel {
                    HStack(spacing: 8) {
                        Image(systemName: (level ?? 0) > 0 ? "speaker.wave.2.fill" : "speaker.slash.fill")
                        if let level {
                            ProgressView(value: level).frame(width: 88).tint(.white)
                            Text(level, format: .percent.precision(.fractionLength(0)))
                        } else {
                            Image(systemName: "lock.fill")
                        }
                    }
                    .font(.system(size: 12, weight: .medium).monospacedDigit())
                    .foregroundStyle(.white).padding(.horizontal, 14).padding(.vertical, 9)
                    .background(.black.opacity(0.8), in: Capsule()).padding(.top, 32)
                    .allowsHitTesting(false)
                }
            }
            .onDisappear { hideTask?.cancel() }
    }

    private func adjust(_ delta: Float) {
        guard delta != 0 else { return }
        #if os(iOS)
        if let slider = control.view.subviews.compactMap({ $0 as? UISlider }).first, slider.isEnabled {
            slider.setValue(min(1, max(0, slider.value + delta)), animated: false)
            slider.sendActions(for: .valueChanged)
            level = slider.value
        } else {
            level = nil
        }
        #else
        level = changeOutputVolume(delta)
        #endif
        showLevel = true
        hideTask?.cancel()
        hideTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(1))
            if !Task.isCancelled { showLevel = false }
        }
    }
}

#if os(iOS)
import MediaPlayer

@MainActor private final class SystemVolumeControl: ObservableObject {
    let view = MPVolumeView()
}

private struct VolumeControl: UIViewRepresentable {
    let view: MPVolumeView
    func makeUIView(context: Context) -> MPVolumeView { view }
    func updateUIView(_ uiView: MPVolumeView, context: Context) {}
}
#else
import AudioToolbox
import CoreAudio

private func changeOutputVolume(_ delta: Float) -> Float? {
    var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
        mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var device = AudioDeviceID(0)
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr else { return nil }
    address.mSelector = kAudioHardwareServiceDeviceProperty_VirtualMainVolume
    address.mScope = kAudioDevicePropertyScopeOutput
    var volume: Float = 0
    size = UInt32(MemoryLayout<Float>.size)
    guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &volume) == noErr else { return nil }
    volume = min(1, max(0, volume + delta))
    guard AudioObjectSetPropertyData(device, &address, 0, nil, size, &volume) == noErr else { return nil }
    return volume
}

#endif
