import SwiftUI

struct TrackToolbarView: View {
    @ObservedObject var vm: EditorViewModel
    let isLandscape: Bool
    let onCloseEditor: () -> Void
    var onOpenExportTasks: (() -> Void)? = nil
    #if os(macOS)
    @ObservedObject private var shortcutStore = ShortcutStore.shared
    #endif

    var body: some View {
        ViewThatFits(in: .horizontal) {
            controls(compact: false)
            controls(compact: true)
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

    private func controls(compact: Bool) -> some View {
        HStack(spacing: compact ? 4 : 8) {
            #if os(macOS)
            Button { vm.toggleTimelineFit() } label: {
                HStack(spacing: 5) {
                    Image(systemName: "arrow.left.and.right.square")
                    Text(L10n.t(vm.fitsTimeline ? "toolbar.fit.restore" : "toolbar.fit"))
                    keycapBadge("⌘0", inverted: vm.fitsTimeline)
                }
                .font(.system(size: 12, weight: .semibold))
                .padding(.horizontal, 10)
                .frame(height: 30)
                .foregroundStyle(vm.fitsTimeline ? .white : ClipFlowTheme.textPrimary)
                .background(vm.fitsTimeline ? ClipFlowTheme.iosBlue : ClipFlowTheme.bgCard)
                .clipShape(RoundedRectangle(cornerRadius: 8))
            }
            .buttonStyle(.plain)
            .fixedSize()
            .help(L10n.t("toolbar.fit.help"))
            #endif
            cutButton(compact: compact)
            deleteButton(compact: compact)
            Spacer(minLength: 1)
            rangeMarkButton
            Spacer(minLength: 1)
            exportProgressButton
            exportButton(compact: compact)
        }
    }

    private func deleteButton(compact: Bool) -> some View {
        let title = L10n.t(vm.isMarkingRange ? "toolbar.delete.range" : "toolbar.delete")
        return Button { vm.deleteImmediately() } label: {
            HStack(spacing: 4) {
                Image(systemName: "trash")
                if !compact { Text(title) }
                #if os(macOS)
                keycapBadge("⇧⌫", inverted: false)
                #endif
            }
            .font(.system(size: 12, weight: .bold))
            .foregroundStyle(ClipFlowTheme.iosRed)
            .padding(.horizontal, compact ? 0 : 10)
            .frame(minWidth: 36, minHeight: isLandscape ? 32 : 34)
            .background(ClipFlowTheme.iosRed.opacity(0.13))
            .clipShape(RoundedRectangle(cornerRadius: 9))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .disabled(!vm.canDeleteImmediately)
        .opacity(vm.canDeleteImmediately ? 1 : 0.4)
        .fixedSize()
        #if os(macOS)
        .help(L10n.t("toolbar.delete.help"))
        #endif
    }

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

    private func cutButton(compact: Bool) -> some View {
        Button {
            vm.splitAtPlayhead(markSide: nil)
        } label: {
            HStack(spacing: 3) {
                Image(systemName: "scissors")
                    .font(.system(size: 11, weight: .bold))
                if !compact {
                    Text(L10n.t("toolbar.cut"))
                        .font(.system(size: 11.5, weight: .bold))
                }
                #if os(macOS)
                keycapBadge(shortcutStore.key(for: .cut).displayLabel, inverted: true)
                #endif
            }
            .foregroundStyle(.white)
            .padding(.horizontal, compact ? 0 : (isLandscape ? 10 : 12))
            .frame(minWidth: 36)
            .frame(height: isLandscape ? 28 : 32)
            .background(ClipFlowTheme.cutGradient)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .shadow(color: ClipFlowTheme.accentOrange.opacity(0.45), radius: 8, y: 2)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(L10n.t("toolbar.cut"))
        .fixedSize()
        #if os(macOS)
        .help("\(L10n.t("shortcut.action.cut")) (\(shortcutStore.key(for: .cut).displayLabel))")
        #endif
    }

    @ViewBuilder
    private var exportProgressButton: some View {
        if let onOpenExportTasks { ToolbarExportProgress(action: onOpenExportTasks) }
    }

    private func exportButton(compact: Bool) -> some View {
        let disabled = vm.keptCount == 0
        return Menu {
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
            Divider()
            Toggle(isOn: $vm.deleteOriginalAfterExport) {
                Label(L10n.t("export.delete_original"), systemImage: "trash")
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "square.and.arrow.up")
                    .font(.system(size: 11, weight: .bold))
                if !compact {
                    Text(L10n.t("toolbar.export"))
                        .font(.system(size: 11.5, weight: .bold))
                }
            }
            .foregroundStyle(.white)
            .padding(.horizontal, compact ? 0 : (isLandscape ? 10 : 12))
            .frame(minWidth: 36)
            .frame(height: isLandscape ? 28 : 32)
            .background(ClipFlowTheme.batchGradient)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .shadow(color: ClipFlowTheme.iosBlue.opacity(0.38), radius: 6, y: 2)
        }
        #if os(macOS)
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        #endif
        .accessibilityLabel(L10n.t("toolbar.export"))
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


private struct ToolbarExportProgress: View {
    @ObservedObject private var manager = ExportManager.shared
    let action: () -> Void

    var body: some View {
        if !manager.jobs.isEmpty {
            ExportProgressEntryButton(manager: manager, compact: true, action: action)
        }
    }
}
