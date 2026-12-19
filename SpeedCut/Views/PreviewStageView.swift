import AVFoundation
import SwiftUI

struct PreviewStageView: View {
    @ObservedObject var vm: EditorViewModel
    let isLandscape: Bool

    var body: some View {
        ZStack {
            ClipFlowTheme.bgPreview

            previewBox
                .padding(.horizontal, isLandscape ? 12 : 12)
                .padding(.vertical, isLandscape ? 6 : 10)
        }
        .frame(maxWidth: .infinity, maxHeight: isLandscape ? .infinity : 272)
    }

    @ViewBuilder
    private var previewBox: some View {
        let res = vm.currentResolution
        let isMarkedDelete = res?.clip.markedDelete ?? false
        let clipIndex = (res?.index ?? 0) + 1

        ZStack {
            Color.black

            // 真实视频画面渲染层
            AVPlayerLayerView(player: vm.player)

            // 已标删斜向红色条纹遮罩
            if isMarkedDelete {
                DiagonalStripesView(
                    stripeColor: ClipFlowTheme.iosRed.opacity(0.24),
                    backgroundColor: Color.black.opacity(0.38),
                    stripeWidth: 10,
                    spacing: 10
                )

                Text("🗑 已标记删除 · 批量操作中可一键移除")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(ClipFlowTheme.iosRed.opacity(0.94))
                    .clipShape(Capsule())
                    .shadow(color: .black.opacity(0.55), radius: 8, y: 3)
            }

            // 左上角视频标题角标
            VStack {
                HStack {
                    Text(vm.title)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(0.92))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: 220, alignment: .leading)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.black.opacity(0.62))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .stroke(Color.white.opacity(0.14), lineWidth: 1)
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 6))

                    Spacer()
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

            if vm.isLoadingVideo {
                Color.black.opacity(0.45)
                ProgressView("分析缩略图与波形…")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white)
                    .tint(.white)
            }
        }
        .aspectRatio(isLandscape ? 16.0 / 9.0 : nil, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(ClipFlowTheme.borderSubtle, lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.65), radius: 14, y: 6)
        .onTapGesture {
            vm.togglePlay()
        }
    }
}

private struct AVPlayerLayerView: UIViewRepresentable {
    let player: AVPlayer

    func makeUIView(context: Context) -> PlayerContainerView {
        let view = PlayerContainerView()
        view.playerLayer.player = player
        view.playerLayer.videoGravity = .resizeAspect
        view.backgroundColor = .black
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
