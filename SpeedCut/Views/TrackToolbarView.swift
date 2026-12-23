import SwiftUI

struct TrackToolbarView: View {
    @ObservedObject var vm: EditorViewModel
    let isLandscape: Bool
    var onOpenExportTasks: (() -> Void)? = nil
    @ObservedObject private var exportManager = ExportManager.shared
    #if os(macOS)
    @ObservedObject private var shortcutStore = ShortcutStore.shared
    #endif

    private var showExportProgress: Bool {
        !exportManager.jobs.isEmpty && onOpenExportTasks != nil
    }

    var body: some View {
        Group {
            if isLandscape {
                HStack(spacing: 6) {
                    leftControls
                    Spacer(minLength: 4)
                    rangeMarkButton
                    Spacer(minLength: 4)
                    rightControls
                }
                .padding(.horizontal, 10)
                .frame(height: 42)
            } else {
                VStack(spacing: 6) {
                    HStack(spacing: 6) {
                        leftControls
                        Spacer(minLength: 4)
                        exportProgressButton
                        exportButton
                    }
                    HStack(spacing: 4) {
                        compactButton(title: L10n.t("toolbar.cut_left")) {
                            vm.splitAtPlayhead(markSide: .left)
                        }
                        markCurrentButton(shortTitle: true)
                        Spacer(minLength: 4)
                        rangeMarkButton
                        Spacer(minLength: 4)
                        cutButton
                        compactButton(title: L10n.t("toolbar.cut_right")) {
                            vm.splitAtPlayhead(markSide: .right)
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
            }
        }
        .background(ClipFlowTheme.bgSurface)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(ClipFlowTheme.borderSubtle)
                .frame(height: 1)
        }
        .focusEffectDisabled()
    }

    // MARK: - 居中核心按钮：一键区间标记 / 结束标记

    private var rangeMarkButton: some View {
        let isMarking = vm.isMarkingRange
        return Button {
            vm.toggleRangeMark()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: isMarking ? "stop.circle.fill" : "flag.fill")
                    .font(.system(size: 12, weight: .bold))
                Text(isMarking ? L10n.t("toolbar.range_mark.end") : L10n.t("toolbar.range_mark.start"))
                    .font(.system(size: 12.5, weight: isMarking ? .heavy : .bold))
                #if os(macOS)
                keycapBadge(shortcutStore.key(for: .rangeMark).displayLabel, inverted: true)
                #endif
            }
            .foregroundStyle(.white)
            .padding(.horizontal, isLandscape ? 16 : 14)
            .frame(height: isLandscape ? 32 : 34)
            .background(
                Group {
                    if isMarking {
                        ClipFlowTheme.iosRed
                    } else {
                        ClipFlowTheme.deleteGradient
                    }
                }
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(isMarking ? Color.white : Color.clear, lineWidth: 1.5)
            )
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .shadow(color: ClipFlowTheme.iosRed.opacity(isMarking ? 0.65 : 0.42), radius: 8, y: 2)
        }
        .buttonStyle(.plain)
        .fixedSize()
        #if os(macOS)
        .help("\(L10n.t("shortcut.action.range_mark")) (\(shortcutStore.key(for: .rangeMark).displayLabel))")
        #endif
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
            .buttonStyle(.plain)
            #if os(macOS)
            .help("\(L10n.t("shortcut.action.play_pause")) (\(shortcutStore.key(for: .playPause).displayLabel))")
            #endif

            // 后退 / 前进微调 ±0.1s
            stepButton(systemName: "chevron.left") {
                vm.step(by: -0.1)
            }
            #if os(macOS)
            .help("\(L10n.t("shortcut.action.step_back")) (\(shortcutStore.key(for: .stepBack).displayLabel))")
            #endif
            stepButton(systemName: "chevron.right") {
                vm.step(by: 0.1)
            }
            #if os(macOS)
            .help("\(L10n.t("shortcut.action.step_forward")) (\(shortcutStore.key(for: .stepForward).displayLabel))")
            #endif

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
                .frame(width: isLandscape ? 72 : (showExportProgress ? 64 : 96))
            }
            .padding(.horizontal, 8)
            .frame(height: 25)
            .background(Color(hex: 0x111116))
            .overlay(
                RoundedRectangle(cornerRadius: 7)
                    .stroke(ClipFlowTheme.borderSubtle, lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 7))
        }
    }

    private var rightControls: some View {
        HStack(spacing: 5) {
            compactButton(title: L10n.t("toolbar.cut_left")) {
                vm.splitAtPlayhead(markSide: .left)
            }
            #if os(macOS)
            .help("\(L10n.t("shortcut.action.cut_left")) (\(shortcutStore.key(for: .cutMarkLeft).displayLabel))")
            #endif
            compactButton(title: L10n.t("toolbar.cut_right")) {
                vm.splitAtPlayhead(markSide: .right)
            }
            #if os(macOS)
            .help("\(L10n.t("shortcut.action.cut_right")) (\(shortcutStore.key(for: .cutMarkRight).displayLabel))")
            #endif
            markCurrentButton(shortTitle: true)
            cutButton
            exportProgressButton
            exportButton
        }
    }

    private func markCurrentButton(shortTitle: Bool) -> some View {
        let isMarkedDelete = vm.activeClipMarkedDelete
        let labelText = isMarkedDelete
            ? L10n.t(shortTitle ? "toolbar.unmark.short" : "toolbar.unmark.full")
            : L10n.t(shortTitle ? "toolbar.mark.short" : "toolbar.mark.full")

        return Button {
            vm.toggleCurrentMarkDelete()
        } label: {
            HStack(spacing: 3) {
                Image(systemName: isMarkedDelete ? "arrow.uturn.left" : "trash")
                    .font(.system(size: 10, weight: .bold))
                Text(labelText)
                    .font(.system(size: 10.5, weight: .bold))
                #if os(macOS)
                keycapBadge(shortcutStore.key(for: .toggleMark).displayLabel, inverted: false)
                #endif
            }
            .foregroundStyle(isMarkedDelete ? ClipFlowTheme.iosGreen : ClipFlowTheme.iosRed)
            .padding(.horizontal, 7)
            .frame(height: 26)
            .background((isMarkedDelete ? ClipFlowTheme.iosGreen : ClipFlowTheme.iosRed).opacity(0.16))
            .overlay(
                RoundedRectangle(cornerRadius: 7)
                    .stroke((isMarkedDelete ? ClipFlowTheme.iosGreen : ClipFlowTheme.iosRed).opacity(0.55), lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 7))
        }
        .buttonStyle(.plain)
        .fixedSize()
        #if os(macOS)
        .help("\(L10n.t("shortcut.action.toggle_mark")) (\(shortcutStore.key(for: .toggleMark).displayLabel))")
        #endif
    }

    private var cutButton: some View {
        Button {
            vm.splitAtPlayhead(markSide: nil)
        } label: {
            HStack(spacing: 3) {
                Image(systemName: "scissors")
                    .font(.system(size: 11, weight: .bold))
                Text(L10n.t("toolbar.cut"))
                    .font(.system(size: 11.5, weight: .heavy))
                #if os(macOS)
                keycapBadge(shortcutStore.key(for: .cut).displayLabel, inverted: true)
                #endif
            }
            .foregroundStyle(.white)
            .padding(.horizontal, isLandscape ? 10 : 9)
            .frame(height: 28)
            .background(ClipFlowTheme.cutGradient)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .shadow(color: ClipFlowTheme.accentOrange.opacity(0.45), radius: 8, y: 2)
        }
        .buttonStyle(.plain)
        .fixedSize()
        #if os(macOS)
        .help("\(L10n.t("shortcut.action.cut")) (\(shortcutStore.key(for: .cut).displayLabel))")
        #endif
    }

    @ViewBuilder
    private var exportProgressButton: some View {
        if let onOpenExportTasks, !exportManager.jobs.isEmpty {
            ExportProgressEntryButton(
                manager: exportManager,
                compact: true,
                action: onOpenExportTasks
            )
        }
    }

    private var exportButton: some View {
        let disabled = vm.keptCount == 0
        return Menu {
            if let folder = vm.sourceFolderURL {
                Button {
                    vm.exportKeptDirect(to: .originalFolder(folder))
                } label: {
                    Label(L10n.t("export.dest.folder"), systemImage: "folder.badge.plus")
                }
            }
            Button {
                vm.exportKeptDirect(to: .photos)
            } label: {
                Label(L10n.t("export.dest.photos"), systemImage: "photo.on.rectangle")
            }
            Divider()
            Toggle(isOn: $vm.deleteOriginalAfterExport) {
                Label(L10n.t("export.delete_original"), systemImage: "trash")
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "square.and.arrow.up")
                    .font(.system(size: 11, weight: .bold))
                Text(L10n.t("toolbar.export"))
                    .font(.system(size: 11.5, weight: .bold))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 10)
            .frame(height: isLandscape ? 28 : 26)
            .background(ClipFlowTheme.batchGradient)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .shadow(color: ClipFlowTheme.iosBlue.opacity(0.38), radius: 6, y: 2)
        }
        #if os(macOS)
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        #endif
        .disabled(disabled)
        .opacity(disabled ? 0.35 : 1.0)
        .fixedSize()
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
        .buttonStyle(.plain)
    }

    private func compactButton(title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(ClipFlowTheme.textSecondary)
                .padding(.horizontal, 6)
                .frame(height: 26)
                .background(ClipFlowTheme.bgCard)
                .overlay(
                    RoundedRectangle(cornerRadius: 7)
                        .stroke(ClipFlowTheme.borderSubtle, lineWidth: 1)
                )
                .clipShape(RoundedRectangle(cornerRadius: 7))
        }
        .buttonStyle(.plain)
        .fixedSize()
    }

    #if os(macOS)
    private func keycapBadge(_ label: String, inverted: Bool) -> some View {
        Text(label)
            .font(ClipFlowTheme.mono(8.5, weight: .bold))
            .foregroundStyle(inverted ? Color.white.opacity(0.92) : ClipFlowTheme.textPrimary)
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .background(inverted ? Color.black.opacity(0.28) : Color.white.opacity(0.10))
            .clipShape(RoundedRectangle(cornerRadius: 4))
    }
    #endif
}
