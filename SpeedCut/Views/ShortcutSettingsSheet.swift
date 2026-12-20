import SwiftUI

#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

struct ShortcutSettingsSheet: View {
    @ObservedObject var store: ShortcutStore
    let onClose: () -> Void

    @State private var recordingAction: ShortcutAction?
    @State private var noticeText: String?
    #if os(macOS)
    @StateObject private var keyMonitor = MacKeyMonitor()
    #endif

    var body: some View {
        ZStack {
            Color.black.opacity(0.68)
                .background(.ultraThinMaterial.opacity(0.35))
                .ignoresSafeArea()
                .onTapGesture {
                    recordingAction = nil
                    onClose()
                }

            VStack(alignment: .leading, spacing: 12) {
                // 顶部标题栏
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L10n.t("shortcut.title"))
                            .font(.system(size: 14, weight: .heavy))
                            .foregroundStyle(.white)
                        Text(L10n.t("shortcut.subtitle"))
                            .font(.system(size: 10.5))
                            .foregroundStyle(ClipFlowTheme.textMuted)
                    }
                    Spacer()
                    Button {
                        recordingAction = nil
                        onClose()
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

                if let noticeText {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.left.arrow.right")
                            .font(.system(size: 10, weight: .bold))
                        Text(noticeText)
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundStyle(ClipFlowTheme.iosYellow)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(ClipFlowTheme.iosAmber.opacity(0.14))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(ClipFlowTheme.iosAmber.opacity(0.35), lineWidth: 1)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }

                // 快捷键列表
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(ShortcutAction.allCases) { action in
                            shortcutRow(for: action)
                        }
                    }
                    .padding(.vertical, 2)
                }
                .frame(maxHeight: 370)

                // 底部按钮
                HStack(spacing: 10) {
                    Button {
                        recordingAction = nil
                        store.resetDefaults()
                        noticeText = L10n.t("shortcut.notice.reset")
                    } label: {
                        Text(L10n.t("shortcut.reset"))
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(ClipFlowTheme.textPrimary)
                            .padding(.horizontal, 14)
                            .frame(height: 36)
                            .background(ClipFlowTheme.bgCard)
                            .overlay(
                                RoundedRectangle(cornerRadius: 10)
                                    .stroke(ClipFlowTheme.borderSubtle, lineWidth: 1)
                            )
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                    }
                    .buttonStyle(.plain)

                    Spacer()

                    Button {
                        recordingAction = nil
                        onClose()
                    } label: {
                        Text(L10n.t("shortcut.done"))
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 20)
                            .frame(height: 36)
                            .background(ClipFlowTheme.iosBlue)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(18)
            .frame(maxWidth: 480)
            .frame(maxHeight: 540)
            .background(Color(hex: 0x18181E, opacity: 0.97))
            .overlay(
                RoundedRectangle(cornerRadius: 18)
                    .stroke(ClipFlowTheme.borderStrong, lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 18))
            .shadow(color: .black.opacity(0.65), radius: 28, y: 12)
            .padding(20)

            #if os(iOS)
            HardwareKeyCatcher(isEnabled: true) { uiKey in
                handleRecordedKey(isEscape: uiKey.keyCode == .keyboardEscape) {
                    ShortcutKey.from(uiKey: uiKey)
                }
            }
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            #endif
        }
        #if os(macOS)
        .onAppear {
            keyMonitor.isEnabled = true
            keyMonitor.start { event in
                handleRecordedKey(isEscape: event.keyCode == 53) {
                    ShortcutKey.from(event: event)
                }
            }
        }
        .onDisappear {
            keyMonitor.stop()
        }
        #endif
    }

    private func handleRecordedKey(isEscape: Bool, resolveKey: () -> ShortcutKey?) -> Bool {
        guard let action = recordingAction else {
            if isEscape {
                onClose()
                return true
            }
            return false
        }

        if isEscape {
            recordingAction = nil
            return true
        }

        guard let newKey = resolveKey() else {
            return true
        }

        if let swapped = store.setKey(newKey, for: action) {
            noticeText = L10n.f(
                "shortcut.notice.swapped",
                newKey.displayLabel,
                action.localizedTitle,
                swapped.localizedTitle
            )
        } else {
            noticeText = L10n.f(
                "shortcut.notice.updated",
                action.localizedTitle,
                newKey.displayLabel
            )
        }
        recordingAction = nil
        return true
    }

    private func shortcutRow(for action: ShortcutAction) -> some View {
        let isRecording = recordingAction == action
        let label = store.key(for: action).displayLabel

        return HStack {
            Text(action.localizedTitle)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(.white)

            Spacer()

            Button {
                if isRecording {
                    recordingAction = nil
                } else {
                    recordingAction = action
                }
            } label: {
                Text(isRecording ? L10n.t("shortcut.recording") : label)
                    .font(ClipFlowTheme.mono(11, weight: .bold))
                    .foregroundStyle(isRecording ? .white : ClipFlowTheme.textPrimary)
                    .padding(.horizontal, 12)
                    .frame(minWidth: 74, minHeight: 28)
                    .background(isRecording ? ClipFlowTheme.accentOrange : ClipFlowTheme.bgSurface)
                    .overlay(
                        RoundedRectangle(cornerRadius: 7)
                            .stroke(isRecording ? ClipFlowTheme.accentOrange : ClipFlowTheme.borderStrong, lineWidth: 1)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 7))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(isRecording ? ClipFlowTheme.accentOrange.opacity(0.10) : ClipFlowTheme.bgCard)
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(isRecording ? ClipFlowTheme.accentOrange.opacity(0.55) : ClipFlowTheme.borderSubtle, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }
}
