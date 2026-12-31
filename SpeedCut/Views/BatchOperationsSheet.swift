import SwiftUI

struct BatchOperationsSheet: View {
    @ObservedObject var vm: EditorViewModel
    let isLandscape: Bool
    let onCloseEditor: () -> Void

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
            .frame(maxWidth: vm.isExporting ? 320 : (isLandscape ? 540 : 370))
            .frame(maxHeight: vm.isExporting ? nil : (isLandscape ? 330 : 620))
            .background(Color(hex: 0x18181E, opacity: 0.96))
            .overlay(
                RoundedRectangle(cornerRadius: 20)
                    .stroke(ClipFlowTheme.borderStrong, lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 20))
            .shadow(color: .black.opacity(0.65), radius: 28, y: 12)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .focusEffectDisabled()
        }
    }

    // MARK: - 主列表与批量操作视图

    private var mainBatchView: some View {
        VStack(alignment: .leading, spacing: 10) {
            // 标题栏
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.t("batch.title"))
                        .font(.system(size: 14, weight: .heavy))
                        .foregroundStyle(.white)
                    Text(L10n.t("batch.subtitle"))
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
                .buttonStyle(.plain)
            }

            // 3 列统计卡片
            HStack(spacing: 8) {
                statBox(
                    title: L10n.t("batch.stat.total"),
                    value: L10n.f("batch.stat.value", vm.clips.count, vm.totalDuration),
                    color: .white
                )
                statBox(
                    title: L10n.t("batch.stat.kept"),
                    value: L10n.f("batch.stat.value", vm.keptCount, vm.keptDuration),
                    color: ClipFlowTheme.iosGreen
                )
                statBox(
                    title: L10n.t("batch.stat.deleted"),
                    value: L10n.f("batch.stat.value", vm.markedDeleteCount, vm.deletedDuration),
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
                        Text(L10n.t("batch.quick.smart"))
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
                .disabled(!vm.canSmartMark)
                .opacity(vm.canSmartMark ? 1 : 0.4)
                .buttonStyle(.plain)

                quickBtn(L10n.t("batch.quick.invert")) { vm.invertAllMarks() }
                quickBtn(L10n.t("batch.quick.clear")) { vm.clearAllMarks() }
                quickBtn(L10n.t("batch.quick.reset_cuts")) { vm.resetAllCuts() }
                    .disabled(!vm.hasAnyCuts)
                    .opacity(vm.hasAnyCuts ? 1.0 : 0.35)

                if !vm.exportSnapshots.isEmpty {
                    Button {
                        vm.showBatchModal = false
                        vm.showExportHistory = true
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "clock.arrow.circlepath")
                                .font(.system(size: 9.5, weight: .semibold))
                            Text(vm.exportSnapshots.count > 1
                                 ? "\(L10n.t("header.export_history")) (\(vm.exportSnapshots.count))"
                                 : L10n.t("header.export_history"))
                                .font(.system(size: 10.5, weight: .semibold))
                        }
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
                    .buttonStyle(.plain)
                    .fixedSize()
                }

                Spacer()
                Text(L10n.t("batch.tip.jump"))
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

            // 按分段导出、导出并删除原文件 & 导出并返回选项（永久记住勾选状态）
            HStack(spacing: 14) {
                Button {
                    vm.exportBySegment.toggle()
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: vm.exportBySegment ? "checkmark.square.fill" : "square")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(vm.exportBySegment ? ClipFlowTheme.iosBlue : ClipFlowTheme.textMuted)
                        Text(L10n.t("export.by_segment"))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(vm.exportBySegment ? .white : ClipFlowTheme.textSecondary)
                    }
                    .contentShape(Rectangle())
                    .padding(.vertical, 2)
                }
                .buttonStyle(.plain)

                Button {
                    vm.deleteOriginalAfterExport.toggle()
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: vm.deleteOriginalAfterExport ? "checkmark.square.fill" : "square")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(vm.deleteOriginalAfterExport ? ClipFlowTheme.iosRed : ClipFlowTheme.textMuted)
                        Text(L10n.t("export.delete_original"))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(vm.deleteOriginalAfterExport ? .white : ClipFlowTheme.textSecondary)
                    }
                    .contentShape(Rectangle())
                    .padding(.vertical, 2)
                }
                .buttonStyle(.plain)
                .disabled(vm.exportBySegment)
                .opacity(vm.exportBySegment ? 0.45 : 1.0)

                Button {
                    vm.returnHomeAfterExport.toggle()
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: vm.returnHomeAfterExport ? "checkmark.square.fill" : "square")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(vm.returnHomeAfterExport ? ClipFlowTheme.iosBlue : ClipFlowTheme.textMuted)
                        Text(L10n.t("export.return_home"))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(vm.returnHomeAfterExport ? .white : ClipFlowTheme.textSecondary)
                    }
                    .contentShape(Rectangle())
                    .padding(.vertical, 2)
                }
                .buttonStyle(.plain)

                Spacer()
            }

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
        .buttonStyle(.plain)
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
                Text(isDel ? L10n.t("batch.row.delete") : L10n.t("batch.row.keep"))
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

            Button {
                vm.deleteClip(id: clip.id)
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(ClipFlowTheme.iosRed)
                    .frame(width: 32, height: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(vm.clips.count <= 1)
            .opacity(vm.clips.count > 1 ? 1 : 0.35)
            .accessibilityLabel(L10n.t("toolbar.delete"))
            .help(L10n.t("toolbar.delete"))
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
            if vm.clips.indices.contains(index), vm.clips[index].id == clip.id { vm.jumpToClip(at: index) }
        }
    }

    private func deleteButton(disabled: Bool) -> some View {
        Button {
            vm.executeBatchDelete()
        } label: {
            HStack(spacing: 5) {
                Text(L10n.f("batch.action.delete", vm.markedDeleteCount))
                    .font(.system(size: 12, weight: .heavy))
                    .foregroundStyle(.white)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 38)
            .background(ClipFlowTheme.deleteGradient)
            .clipShape(RoundedRectangle(cornerRadius: 11))
            .shadow(color: ClipFlowTheme.iosRed.opacity(0.38), radius: 8, y: 3)
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.35 : 1.0)
    }

    private func exportButton(disabled: Bool) -> some View {
        Menu {
            if let folder = vm.sourceFolderURL {
                Button {
                    Task { await vm.startExport(to: .originalFolder(folder), onCloseEditor: onCloseEditor) }
                } label: {
                    Label(L10n.t("export.dest.folder"), systemImage: "folder.badge.plus")
                }
            }
            Button {
                Task { await vm.startExport(to: .photos, onCloseEditor: onCloseEditor) }
            } label: {
                Label(L10n.t("export.dest.photos"), systemImage: "photo.on.rectangle")
            }
        } label: {
            HStack(spacing: 5) {
                Text(L10n.t("batch.action.export"))
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(.white)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 38)
            .background(ClipFlowTheme.iosBlue)
            .clipShape(RoundedRectangle(cornerRadius: 11))
            .shadow(color: ClipFlowTheme.iosBlue.opacity(0.35), radius: 8, y: 3)
        }
        #if os(macOS)
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        #endif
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
                Button {
                    vm.finishExportAndClose(onCloseEditor: onCloseEditor)
                } label: {
                    Text(L10n.t("batch.export.done"))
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
                .buttonStyle(.plain)
                .padding(.top, 4)
            }
        }
        .padding(.vertical, 2)
    }
}
