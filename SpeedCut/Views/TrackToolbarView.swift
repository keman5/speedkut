import SwiftUI

struct TrackToolbarView: View {
    @ObservedObject var vm: EditorViewModel
    let isLandscape: Bool
    let onCloseEditor: () -> Void
    var onOpenExportTasks: (() -> Void)? = nil
    @ObservedObject private var exportManager = ExportManager.shared
    #if os(macOS)
    @ObservedObject private var shortcutStore = ShortcutStore.shared
    #endif

    var body: some View {
        HStack(spacing: 8) {
            cutButton
            Spacer(minLength: 4)
            rangeMarkButton
            Spacer(minLength: 4)
            rightExportControls
        }
        .padding(.horizontal, 12)
        .frame(height: isLandscape ? 42 : 48)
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

    private var rightExportControls: some View {
        HStack(spacing: 6) {
            exportProgressButton
            exportButton
        }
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
            .padding(.horizontal, isLandscape ? 10 : 12)
            .frame(height: isLandscape ? 28 : 32)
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
                    vm.startExport(to: .originalFolder(folder), onCloseEditor: onCloseEditor)
                } label: {
                    Label(L10n.t("export.dest.folder"), systemImage: "folder.badge.plus")
                }
            }
            Button {
                vm.startExport(to: .photos, onCloseEditor: onCloseEditor)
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
            .padding(.horizontal, isLandscape ? 10 : 12)
            .frame(height: isLandscape ? 28 : 32)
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
