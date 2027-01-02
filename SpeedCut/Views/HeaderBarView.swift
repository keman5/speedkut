import SwiftUI

struct HeaderBarView: View {
    @ObservedObject var vm: EditorViewModel
    let isLandscape: Bool
    let title: String
    let onBack: () -> Void
    var onOpenShortcuts: (() -> Void)? = nil
    var onUpgradeToMultiTrack: (() -> Void)? = nil
    @ObservedObject private var shortcutStore = ShortcutStore.shared

    var body: some View {
        HStack(spacing: 8) {
            // 左侧：返回 + 标题(仅横屏) + 撤销/重做 + 智能标删
            HStack(spacing: 6) {
                Button(action: onBack) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(ClipFlowTheme.textPrimary)
                        .frame(width: 26, height: 26)
                        .background(ClipFlowTheme.bgSurface)
                        .overlay(
                            RoundedRectangle(cornerRadius: 7)
                                .stroke(ClipFlowTheme.borderSubtle, lineWidth: 1)
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 7))
                }
                .buttonStyle(.plain)

                iconButton(systemName: "arrow.uturn.backward", disabled: !vm.canUndo) {
                    vm.undo()
                }
                #if os(macOS)
                .help("\(L10n.t("shortcut.action.undo")) (\(shortcutStore.key(for: .undo).displayLabel))")
                #endif
                iconButton(systemName: "arrow.uturn.forward", disabled: !vm.canRedo) {
                    vm.redo()
                }
                #if os(macOS)
                .help("\(L10n.t("shortcut.action.redo")) (\(shortcutStore.key(for: .redo).displayLabel))")
                #endif

                Button {
                    vm.smartMarkWaste()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "bolt.fill")
                            .font(.system(size: 10, weight: .bold))
                        Text(L10n.t("header.smart_mark"))
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundStyle(ClipFlowTheme.iosYellow)
                    .padding(.horizontal, 8)
                    .frame(height: 26)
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
                .fixedSize()
                #if os(macOS)
                .help("\(L10n.t("header.smart_mark")) (\(shortcutStore.key(for: .smartMark).displayLabel))")
                #endif

                iconButton(systemName: "arrow.counterclockwise", disabled: !vm.hasAnyCuts) {
                    vm.resetAllCuts()
                }
                .accessibilityLabel(L10n.t("header.reset_cuts_a11y"))
                #if os(macOS)
                .help("\(L10n.t("shortcut.action.reset_cuts")) (\(shortcutStore.key(for: .resetCuts).displayLabel))")
                #endif

                if !vm.exportSnapshots.isEmpty {
                    Button {
                        vm.pause()
                        vm.showExportHistory = true
                    } label: {
                        ZStack(alignment: .topTrailing) {
                            Image(systemName: "clock.arrow.circlepath")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(ClipFlowTheme.textPrimary)
                                .frame(width: 26, height: 26)
                                .background(ClipFlowTheme.bgSurface)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 7)
                                        .stroke(ClipFlowTheme.borderSubtle, lineWidth: 1)
                                )
                                .clipShape(RoundedRectangle(cornerRadius: 7))

                            if vm.exportSnapshots.count > 1 {
                                Text("\(min(vm.exportSnapshots.count, 99))")
                                    .font(ClipFlowTheme.mono(8, weight: .bold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 3.5)
                                    .frame(minWidth: 13, minHeight: 13)
                                    .background(ClipFlowTheme.iosBlue)
                                    .clipShape(Capsule())
                                    .offset(x: 4, y: -4)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                    .accessibilityLabel(L10n.t("header.export_history"))
                    #if os(macOS)
                    .help(L10n.t("export.history.sheet_title"))
                    #endif
                }
            }

            Spacer(minLength: 4)

            // 中间（仅横屏显示）：时间码 + 播放/后退/前进 + 原片/跳删模式切换
            if isLandscape {
                HStack(spacing: 8) {
                    timecodeLabel
                    PlaybackTransportControls(vm: vm)
                    modePill
                }
                Spacer(minLength: 4)
            }

            // 右侧：切竖屏/切横屏（仅 iOS 手机/iPad） + 快捷键设置（macOS / Designed for iPad / iPad） + 批量操作（带角标）
            HStack(spacing: 6) {
                #if os(iOS)
                if !ProcessInfo.processInfo.isiOSAppOnMac {
                    Button {
                        vm.toggleOrientation(currentlyLandscape: isLandscape)
                    } label: {
                        Text(isLandscape ? L10n.t("header.to_portrait") : L10n.t("header.to_landscape"))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(ClipFlowTheme.textPrimary)
                            .padding(.horizontal, 8)
                            .frame(height: 26)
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
                #endif

                if PlatformSupport.isDesktopOrPad, let onOpenShortcuts {
                    Button(action: onOpenShortcuts) {
                        HStack(spacing: 4) {
                            Image(systemName: "keyboard")
                                .font(.system(size: 11, weight: .semibold))
                            Text(L10n.t("header.shortcuts"))
                                .font(.system(size: 10.5, weight: .semibold))
                        }
                        .foregroundStyle(ClipFlowTheme.textPrimary)
                        .padding(.horizontal, 8)
                        .frame(height: 26)
                        .background(ClipFlowTheme.bgSurface)
                        .overlay(
                            RoundedRectangle(cornerRadius: 7)
                                .stroke(ClipFlowTheme.borderSubtle, lineWidth: 1)
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 7))
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                    #if os(macOS)
                    .help(L10n.t("shortcut.title"))
                    #endif
                }

                if let onUpgradeToMultiTrack {
                    Button(action: onUpgradeToMultiTrack) {
                        HStack(spacing: 3.5) {
                            Image(systemName: "square.stack.3d.up.fill")
                                .font(.system(size: 10, weight: .bold))
                            if isLandscape {
                                Text(L10n.t("multitrack.badge"))
                                    .font(.system(size: 10.5, weight: .semibold))
                            }
                        }
                        .foregroundStyle(Color(hex: 0xC4B5FD))
                        .padding(.horizontal, isLandscape ? 8 : 7)
                        .frame(height: 26)
                        .background(Color(hex: 0x7C3AED).opacity(0.22))
                        .overlay(
                            RoundedRectangle(cornerRadius: 7)
                                .stroke(Color(hex: 0x8B5CF6).opacity(0.45), lineWidth: 1)
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 7))
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                    .accessibilityLabel(L10n.t("multitrack.upgrade"))
                    #if os(macOS)
                    .help(L10n.t("multitrack.upgrade"))
                    #endif
                }

                Button {
                    vm.pause()
                    vm.showBatchModal = true
                } label: {
                    HStack(spacing: 5) {
                        Text(L10n.t("header.batch"))
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(.white)
                        if vm.markedDeleteCount > 0 {
                            Text(L10n.f("list.card.marked", vm.markedDeleteCount))
                                .font(ClipFlowTheme.mono(9.5, weight: .heavy))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1.5)
                                .background(ClipFlowTheme.iosRed)
                                .clipShape(Capsule())
                        }
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 27)
                    .background(ClipFlowTheme.batchGradient)
                    .clipShape(Capsule())
                    .shadow(color: ClipFlowTheme.iosBlue.opacity(0.4), radius: 6, y: 2)
                }
                .buttonStyle(.plain)
                .fixedSize()
                #if os(macOS)
                .help("\(L10n.t("header.batch")) (\(shortcutStore.key(for: .openBatch).displayLabel))")
                #endif
            }
        }
        .padding(.horizontal, 10)
        .frame(height: isLandscape ? 38 : 44)
        .background(ClipFlowTheme.bgPhone)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(ClipFlowTheme.borderSubtle)
                .frame(height: 1)
        }
        .focusEffectDisabled()
    }

    var timecodeLabel: some View {
        TimecodeReadoutView(keptDuration: vm.keptDuration, totalDuration: vm.totalDuration)
    }

    var modePill: some View {
        HStack(spacing: 2) {
            Button {
                vm.setSkipMode(false)
            } label: {
                Text(L10n.t("header.mode.raw"))
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(!vm.skipMarked ? .white : ClipFlowTheme.textSecondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(!vm.skipMarked ? ClipFlowTheme.bgCardHover : .clear)
                    .clipShape(Capsule())
            }
            .buttonStyle(.plain)

            Button {
                vm.setSkipMode(true)
            } label: {
                Text(L10n.t("header.mode.skip"))
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(vm.skipMarked ? ClipFlowTheme.iosGreen : ClipFlowTheme.textSecondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(vm.skipMarked ? ClipFlowTheme.iosGreen.opacity(0.22) : .clear)
                    .clipShape(Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(2)
        .background(ClipFlowTheme.bgSurface)
        .overlay(
            Capsule().stroke(ClipFlowTheme.borderSubtle, lineWidth: 1)
        )
        .clipShape(Capsule())
        .fixedSize()
    }

    private func iconButton(systemName: String, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(ClipFlowTheme.textPrimary)
                .frame(width: 26, height: 26)
                .background(ClipFlowTheme.bgSurface)
                .overlay(
                    RoundedRectangle(cornerRadius: 7)
                        .stroke(ClipFlowTheme.borderSubtle, lineWidth: 1)
                )
                .clipShape(RoundedRectangle(cornerRadius: 7))
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.34 : 1.0)
    }
}

/// 播放/暂停与 ±0.1s 前进后退控件组（横屏位于顶部栏、竖屏位于时间码与原片/跳删切换之间）
struct PlaybackTransportControls: View {
    @ObservedObject var vm: EditorViewModel
    #if os(macOS)
    @ObservedObject private var shortcutStore = ShortcutStore.shared
    #endif

    var body: some View {
        HStack(spacing: 5) {
            stepButton(systemName: "chevron.left") {
                vm.step(by: -0.1)
            }
            #if os(macOS)
            .help("\(L10n.t("shortcut.action.step_back")) (\(shortcutStore.key(for: .stepBack).displayLabel))")
            #endif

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

            stepButton(systemName: "chevron.right") {
                vm.step(by: 0.1)
            }
            #if os(macOS)
            .help("\(L10n.t("shortcut.action.step_forward")) (\(shortcutStore.key(for: .stepForward).displayLabel))")
            #endif
        }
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
}
