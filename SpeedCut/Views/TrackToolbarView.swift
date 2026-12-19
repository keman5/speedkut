import SwiftUI

struct TrackToolbarView: View {
    @ObservedObject var vm: EditorViewModel
    let isLandscape: Bool

    var body: some View {
        Group {
            if isLandscape {
                HStack(spacing: 8) {
                    leftControls
                    Spacer(minLength: 4)
                    rightControls
                }
                .padding(.horizontal, 10)
                .frame(height: 38)
            } else {
                VStack(spacing: 6) {
                    HStack {
                        leftControls
                    }
                    HStack(spacing: 6) {
                        rightControls
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
            }
        }
        .background(ClipFlowTheme.bgSurface)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(ClipFlowTheme.borderSubtle)
                .frame(height: 1)
        }
    }

    private var leftControls: some View {
        HStack(spacing: 6) {
            // 播放 / 暂停
            Button {
                vm.togglePlay()
            } label: {
                Image(systemName: vm.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(ClipFlowTheme.bgPhone)
                    .offset(x: vm.isPlaying ? 0 : 1)
                    .frame(width: 26, height: 26)
                    .background(Color.white)
                    .clipShape(Circle())
            }

            // 后退 / 前进微调 ±0.1s
            stepButton(systemName: "chevron.left") {
                vm.step(by: -0.1)
            }
            stepButton(systemName: "chevron.right") {
                vm.step(by: 0.1)
            }

            // 无级缩放控制条 (0.5x - 8.0x)
            HStack(spacing: 6) {
                Text(String(format: "%.1fx", vm.zoom))
                    .font(ClipFlowTheme.mono(10, weight: .bold))
                    .foregroundStyle(ClipFlowTheme.iosBlue)
                    .frame(minWidth: 30, alignment: .leading)

                Slider(
                    value: Binding(
                        get: { vm.zoom },
                        set: { vm.setZoom($0, showHud: true) }
                    ),
                    in: vm.minZoom...vm.maxZoom,
                    step: 0.1
                )
                .tint(ClipFlowTheme.iosBlue)
                .frame(width: isLandscape ? 78 : 110)
            }
            .padding(.horizontal, 8)
            .frame(height: 25)
            .background(Color(hex: 0x111116))
            .overlay(
                RoundedRectangle(cornerRadius: 7)
                    .stroke(ClipFlowTheme.borderSubtle, lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 7))

            if !isLandscape {
                Spacer(minLength: 0)
            }
        }
    }

    private var rightControls: some View {
        let isMarkedDelete = vm.currentResolution?.clip.markedDelete ?? false

        return HStack(spacing: 6) {
            compactButton(title: "◀ 切并标删左") {
                vm.splitAtPlayhead(markSide: .left)
            }
            compactButton(title: "切并标删右 ▶") {
                vm.splitAtPlayhead(markSide: .right)
            }

            if !isLandscape {
                Spacer(minLength: 0)
            }

            // 标记删除 / 取消标删
            Button {
                vm.toggleCurrentMarkDelete()
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: isMarkedDelete ? "arrow.uturn.left" : "trash")
                        .font(.system(size: 10, weight: .bold))
                    Text(isMarkedDelete ? "取消标删" : "标记删除")
                        .font(.system(size: 11, weight: .bold))
                }
                .foregroundStyle(isMarkedDelete ? ClipFlowTheme.iosGreen : ClipFlowTheme.iosRed)
                .padding(.horizontal, 9)
                .frame(height: 26)
                .background((isMarkedDelete ? ClipFlowTheme.iosGreen : ClipFlowTheme.iosRed).opacity(0.16))
                .overlay(
                    RoundedRectangle(cornerRadius: 7)
                        .stroke((isMarkedDelete ? ClipFlowTheme.iosGreen : ClipFlowTheme.iosRed).opacity(0.55), lineWidth: 1)
                )
                .clipShape(RoundedRectangle(cornerRadius: 7))
            }
            .fixedSize()

            // 主按钮：荧光橙 切割
            Button {
                vm.splitAtPlayhead(markSide: nil)
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "scissors")
                        .font(.system(size: 12, weight: .bold))
                    Text("切割")
                        .font(.system(size: 12, weight: .heavy))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 13)
                .frame(height: 28)
                .background(ClipFlowTheme.cutGradient)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .shadow(color: ClipFlowTheme.accentOrange.opacity(0.45), radius: 8, y: 2)
            }
            .fixedSize()
        }
    }

    private func stepButton(systemName: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 9.5, weight: .bold))
                .foregroundStyle(ClipFlowTheme.textPrimary)
                .frame(width: 24, height: 24)
                .background(ClipFlowTheme.bgCard)
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(ClipFlowTheme.borderSubtle, lineWidth: 1)
                )
                .clipShape(RoundedRectangle(cornerRadius: 6))
        }
    }

    private func compactButton(title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(ClipFlowTheme.textSecondary)
                .padding(.horizontal, 7)
                .frame(height: 26)
                .background(ClipFlowTheme.bgCard)
                .overlay(
                    RoundedRectangle(cornerRadius: 7)
                        .stroke(ClipFlowTheme.borderSubtle, lineWidth: 1)
                )
                .clipShape(RoundedRectangle(cornerRadius: 7))
        }
        .fixedSize()
    }
}
