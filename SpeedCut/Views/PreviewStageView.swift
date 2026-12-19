import AVFoundation
import SwiftUI

struct PreviewStageView: View {
    @ObservedObject var vm: EditorViewModel
    let isLandscape: Bool

    var body: some View {
        GeometryReader { geo in
            let padH: CGFloat = isLandscape ? 8 : 8
            let padV: CGFloat = isLandscape ? 4 : 6
            let availW = max(1, geo.size.width - padH * 2)
            let availH = max(1, geo.size.height - padV * 2)
            let ratio = max(0.2, min(5.0, vm.videoAspectRatio))
            let boxSize = maxFittedSize(aspectRatio: ratio, in: CGSize(width: availW, height: availH))

            ZStack {
                ClipFlowTheme.bgPreview

                previewBox
                    .frame(width: boxSize.width, height: boxSize.height)
                    .animation(.easeOut(duration: 0.16), value: vm.videoAspectRatio)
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
            // 真实视频画面渲染层（零拷贝 IOSurface 直出，原生 CALayer 圆角避免离屏遮罩）
            AVPlayerLayerView(player: vm.player)

            // 已标删斜向红色条纹遮罩
            if isMarkedDelete {
                DiagonalStripesView(
                    stripeColor: ClipFlowTheme.iosRed.opacity(0.24),
                    backgroundColor: Color.black.opacity(0.38),
                    stripeWidth: 10,
                    spacing: 10
                )
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

                Text("🗑 已标记删除 · 批量操作中可一键移除")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(ClipFlowTheme.iosRed.opacity(0.94))
                    .clipShape(Capsule())
                    .shadow(color: .black.opacity(0.55), radius: 8, y: 3)
            }

            // 顶部角标：左侧视频标题 + 右侧非阻塞分析状态胶囊
            VStack {
                HStack(spacing: 6) {
                    Text(vm.title)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(0.92))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: 200, alignment: .leading)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.black.opacity(0.62))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .stroke(Color.white.opacity(0.14), lineWidth: 1)
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 6))

                    Spacer()

                    if vm.isLoadingVideo {
                        HStack(spacing: 5) {
                            ProgressView()
                                .scaleEffect(0.62)
                                .tint(.white)
                            Text(analysisStatusText)
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(Color.white.opacity(0.9))
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.black.opacity(0.66))
                        .overlay(
                            Capsule().stroke(Color.white.opacity(0.16), lineWidth: 1)
                        )
                        .clipShape(Capsule())
                        .transition(.opacity)
                    }
                }
                Spacer()
            }
            .padding(8)

            // 右下角当前片段状态角标
            VStack {
                Spacer()
                HStack {
                    Spacer()
                    HStack(spacing: 5) {
                        Circle()
                            .fill(isMarkedDelete ? ClipFlowTheme.iosRed : ClipFlowTheme.iosGreen)
                            .frame(width: 6, height: 6)
                        Text("片段 #\(clipIndex) · \(isMarkedDelete ? "待删" : "保留")")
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

    private var analysisStatusText: String {
        if vm.isAnalyzingThumbs && vm.isAnalyzingWave { return "解析缩略图与波形…" }
        if vm.isAnalyzingThumbs { return "解析缩略图…" }
        return "解析波形…"
    }
}

private struct AVPlayerLayerView: UIViewRepresentable {
    let player: AVPlayer

    func makeUIView(context: Context) -> PlayerContainerView {
        let view = PlayerContainerView()
        view.playerLayer.player = player
        view.playerLayer.videoGravity = .resizeAspect
        view.backgroundColor = .black
        view.layer.cornerRadius = 10
        view.layer.cornerCurve = .continuous
        view.clipsToBounds = true
        return view
    }

    func updateUIView(_ uiView: PlayerContainerView, context: Context) {
        if uiView.playerLayer.player !== player {
            uiView.playerLayer.player = player
        }
    }

    final class PlayerContainerView: UIView {
        override static var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }
}
