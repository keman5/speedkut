import SwiftUI

struct BatchOperationsSheet: View {
    @ObservedObject var vm: EditorViewModel
    let isLandscape: Bool

    var body: some View {
        ZStack {
            // 毛玻璃半透明遮罩
            Color.black.opacity(0.68)
                .background(.ultraThinMaterial.opacity(0.35))
                .ignoresSafeArea()
                .onTapGesture {
                    if !vm.isExporting {
                        vm.showBatchModal = false
                    }
                }

            VStack(spacing: 0) {
                if vm.isExporting {
                    exportProgressView
                } else {
                    mainBatchView
                }
            }
            .padding(16)
            .frame(maxWidth: isLandscape ? 540 : 370)
            .frame(maxHeight: isLandscape ? 330 : 620)
            .background(Color(hex: 0x18181E, opacity: 0.96))
            .overlay(
                RoundedRectangle(cornerRadius: 20)
                    .stroke(ClipFlowTheme.borderStrong, lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 20))
            .shadow(color: .black.opacity(0.65), radius: 28, y: 12)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
    }

    // MARK: - 主列表与批量操作视图

    private var mainBatchView: some View {
        VStack(alignment: .leading, spacing: 10) {
            // 标题栏
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("批量操作 · 片段管理")
                        .font(.system(size: 14, weight: .heavy))
                        .foregroundStyle(.white)
                    Text("勾选「待删」片段后可一键永久移除并无缝拼接，或直接导出保留片段")
                        .font(.system(size: 10))
                        .foregroundStyle(ClipFlowTheme.textMuted)
                }
                Spacer()
                Button {
                    vm.showBatchModal = false
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(ClipFlowTheme.textPrimary)
                        .frame(width: 26, height: 26)
                        .background(ClipFlowTheme.bgCard)
                        .overlay(
                            RoundedRectangle(cornerRadius: 7)
                                .stroke(ClipFlowTheme.borderSubtle, lineWidth: 1)
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 7))
                }
            }

            // 3 列统计卡片
            HStack(spacing: 8) {
                statBox(
                    title: "当前总片段",
                    value: "\(vm.clips.count) 段 · \(String(format: "%.1fs", vm.totalDuration))",
                    color: .white
                )
                statBox(
                    title: "保留片段",
                    value: "\(vm.keptCount) 段 · \(String(format: "%.1fs", vm.keptDuration))",
                    color: ClipFlowTheme.iosGreen
                )
                statBox(
                    title: "已标记删除",
                    value: "\(vm.markedDeleteCount) 段 · \(String(format: "%.1fs", vm.deletedDuration))",
                    color: ClipFlowTheme.iosRed
                )
            }

            // 快捷操作条
            HStack(spacing: 6) {
                Button {
                    vm.smartMarkWaste()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "bolt.fill")
                            .font(.system(size: 9.5, weight: .bold))
                        Text("标删废片")
                            .font(.system(size: 10.5, weight: .semibold))
                    }
                    .foregroundStyle(ClipFlowTheme.iosYellow)
                    .padding(.horizontal, 8)
                    .frame(height: 25)
                    .background(ClipFlowTheme.iosAmber.opacity(0.14))
                    .overlay(
                        RoundedRectangle(cornerRadius: 7)
                            .stroke(ClipFlowTheme.iosAmber.opacity(0.42), lineWidth: 1)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 7))
                }

                quickBtn("反选标记") { vm.invertAllMarks() }
                quickBtn("清空标记") { vm.clearAllMarks() }
                quickBtn("撤销全切") { vm.resetAllCuts() }
                    .disabled(!vm.hasAnyCuts)
                    .opacity(vm.hasAnyCuts ? 1.0 : 0.35)

                Spacer()
                Text("点击条目跳转预览")
                    .font(.system(size: 10))
                    .foregroundStyle(ClipFlowTheme.textMuted)
            }

            // 可滚动片段列表
            ScrollView {
                LazyVStack(spacing: 5) {
                    ForEach(Array(vm.clips.enumerated()), id: \.element.id) { index, clip in
                        clipRow(index: index, clip: clip)
                    }
                }
                .padding(.vertical, 1)
            }
            .frame(minHeight: 70, maxHeight: isLandscape ? 140 : 320)

            // 底部双主操作按钮
            let delDisabled = vm.markedDeleteCount == 0 || vm.keptCount == 0
            let exportDisabled = vm.keptCount == 0

            Group {
                if isLandscape {
                    HStack(spacing: 8) {
                        deleteButton(disabled: delDisabled)
                            .frame(maxWidth: .infinity)
                        exportButton(disabled: exportDisabled)
                            .frame(maxWidth: .infinity)
                    }
                } else {
                    VStack(spacing: 8) {
                        deleteButton(disabled: delDisabled)
                        exportButton(disabled: exportDisabled)
                    }
                }
            }
        }
    }

    private func statBox(title: String, value: String, color: Color) -> some View {
        VStack(spacing: 2) {
            Text(title)
                .font(.system(size: 10))
                .foregroundStyle(ClipFlowTheme.textMuted)
            Text(value)
                .font(ClipFlowTheme.mono(11.5, weight: .bold))
                .foregroundStyle(color)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
        .padding(.horizontal, 6)
        .background(ClipFlowTheme.bgCard)
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(ClipFlowTheme.borderSubtle, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private func quickBtn(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(ClipFlowTheme.textPrimary)
                .padding(.horizontal, 8)
                .frame(height: 25)
                .background(ClipFlowTheme.bgSurface)
                .overlay(
                    RoundedRectangle(cornerRadius: 7)
                        .stroke(ClipFlowTheme.borderSubtle, lineWidth: 1)
                )
                .clipShape(RoundedRectangle(cornerRadius: 7))
        }
    }

    private func clipRow(index: Int, clip: ClipSegment) -> some View {
        let tlStart = vm.timelineStart(forClipAt: index)
        let tlEnd = tlStart + clip.duration
        let isDel = clip.markedDelete

        return HStack(spacing: 8) {
            // 序号
            Text("#\(index + 1)")
                .font(ClipFlowTheme.mono(10, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 24, height: 24)
                .background(Color.white.opacity(0.08))
                .clipShape(RoundedRectangle(cornerRadius: 6))

            // 名称与时间范围
            VStack(alignment: .leading, spacing: 1) {
                Text(vm.label(for: clip))
                    .font(.system(size: 11.5, weight: .bold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text("\(ClipFlowTheme.fmtShort(tlStart)) - \(ClipFlowTheme.fmtShort(tlEnd)) · \(String(format: "%.1fs", clip.duration))")
                    .font(ClipFlowTheme.mono(9.5, weight: .medium))
                    .foregroundStyle(ClipFlowTheme.textMuted)
            }

            Spacer(minLength: 4)

            // 切换保留 / 待删胶囊按钮
            Button {
                vm.toggleMarkDelete(at: index)
            } label: {
                Text(isDel ? "🗑 待删" : "✓ 保留")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(isDel ? .white : ClipFlowTheme.iosGreen)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(isDel ? ClipFlowTheme.iosRed : ClipFlowTheme.iosGreen.opacity(0.15))
                    .overlay(
                        Capsule().stroke(
                            isDel ? Color.clear : ClipFlowTheme.iosGreen.opacity(0.45),
                            lineWidth: 1
                        )
                    )
                    .clipShape(Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(isDel ? ClipFlowTheme.iosRed.opacity(0.10) : ClipFlowTheme.bgCard)
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(isDel ? ClipFlowTheme.iosRed.opacity(0.42) : ClipFlowTheme.borderSubtle, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .contentShape(Rectangle())
        .onTapGesture {
            vm.jumpToClip(at: index)
        }
    }

    private func deleteButton(disabled: Bool) -> some View {
        Button {
            vm.executeBatchDelete()
        } label: {
            HStack(spacing: 5) {
                Text("🗑 批量删除已标记片段 (\(vm.markedDeleteCount)段)")
                    .font(.system(size: 12, weight: .heavy))
                    .foregroundStyle(.white)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 38)
            .background(ClipFlowTheme.deleteGradient)
            .clipShape(RoundedRectangle(cornerRadius: 11))
            .shadow(color: ClipFlowTheme.iosRed.opacity(0.38), radius: 8, y: 3)
        }
        .disabled(disabled)
        .opacity(disabled ? 0.35 : 1.0)
    }

    private func exportButton(disabled: Bool) -> some View {
        Button {
            vm.startExport()
        } label: {
            HStack(spacing: 5) {
                Text("🚀 直接导出保留片段")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(.white)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 38)
            .background(ClipFlowTheme.iosBlue)
            .clipShape(RoundedRectangle(cornerRadius: 11))
            .shadow(color: ClipFlowTheme.iosBlue.opacity(0.35), radius: 8, y: 3)
        }
        .disabled(disabled)
        .opacity(disabled ? 0.35 : 1.0)
    }

    // MARK: - 导出进度视图

    private var exportProgressView: some View {
        VStack(spacing: 12) {
            HStack {
                Text(vm.exportTitle)
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.white)
                Spacer()
                Text("\(Int((vm.exportProgress * 100).rounded()))%")
                    .font(ClipFlowTheme.mono(12, weight: .bold))
                    .foregroundStyle(vm.exportError != nil ? ClipFlowTheme.iosRed : ClipFlowTheme.iosBlue)
            }

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.white.opacity(0.1))
                    Capsule()
                        .fill(vm.exportError != nil ? ClipFlowTheme.deleteGradient : ClipFlowTheme.exportProgressGradient)
                        .frame(width: max(0, geo.size.width * CGFloat(vm.exportProgress)))
                        .animation(.linear(duration: 0.1), value: vm.exportProgress)
                }
            }
            .frame(height: 8)

            Text(vm.exportSubtitle)
                .font(.system(size: 11))
                .foregroundStyle(ClipFlowTheme.textMuted)
                .multilineTextAlignment(.center)

            if vm.exportFinished {
                HStack(spacing: 8) {
                    if let exportedURL = vm.exportedFileURL {
                        ShareLink(item: exportedURL) {
                            Label("分享 / 存到文件", systemImage: "square.and.arrow.up")
                                .font(.system(size: 12, weight: .bold))
                                .foregroundStyle(.white)
                                .frame(maxWidth: .infinity)
                                .frame(height: 38)
                                .background(ClipFlowTheme.iosBlue)
                                .clipShape(RoundedRectangle(cornerRadius: 11))
                        }
                    }

                    Button {
                        vm.finishExportAndClose()
                    } label: {
                        Text("完成并返回")
                            .font(.system(size: 12.5, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .frame(height: 38)
                            .background(ClipFlowTheme.bgCard)
                            .overlay(
                                RoundedRectangle(cornerRadius: 11)
                                    .stroke(ClipFlowTheme.borderSubtle, lineWidth: 1)
                            )
                            .clipShape(RoundedRectangle(cornerRadius: 11))
                    }
                }
                .padding(.top, 4)
            }
        }
        .padding(.vertical, 12)
    }
}
