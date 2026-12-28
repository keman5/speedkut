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
    let isLandscape: Bool

    var body: some View {
        GeometryReader { geo in
            let padH: CGFloat = 8
            let padV: CGFloat = isLandscape ? 3 : 4
            let titleHeight: CGFloat = isLandscape ? 18 : 20
            let titleSpacing: CGFloat = isLandscape ? 4 : 6
            let availW = max(1, geo.size.width - padH * 2)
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
                        .frame(maxWidth: max(boxSize.width, min(availW, 240)), alignment: .center)
                        .frame(height: titleHeight)

                    previewBox
                        .frame(width: boxSize.width, height: boxSize.height)
                        .animation(.easeOut(duration: 0.16), value: vm.videoAspectRatio)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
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
