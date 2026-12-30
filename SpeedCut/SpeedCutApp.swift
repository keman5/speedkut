import AVFoundation
import SwiftUI

@main
struct SpeedCutApp: App {
    @StateObject private var languageManager = LanguageManager.shared

    #if DEBUG || SPEEDCUT_REVIEW
    private let testing = NSClassFromString("XCTestCase") != nil ||
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    #else
    private let testing = false
    #endif

    init() {
        if !testing {
            SettingsSync.shared.start()
        }
    }

    var body: some Scene {
        WindowGroup {
            if testing {
                Color.clear
            } else {
                RootTabView()
                    .environmentObject(languageManager)
                    .environment(\.locale, languageManager.locale)
                    .preferredColorScheme(.dark)
                    #if os(macOS)
                    .frame(minWidth: 860, minHeight: 560)
                    .modifier(WindowPinModifier())
                    #endif
            }
        }
        #if os(macOS)
        .defaultSize(width: 1180, height: 740)
        .windowToolbarStyle(.unifiedCompact)
        .commands { WindowPinCommands(title: L10n.t("window.pin")) }
        #endif
    }
}

#if os(macOS)
private struct WindowPinKey: FocusedValueKey {
    typealias Value = Binding<Bool>
}

private extension FocusedValues {
    var windowPin: Binding<Bool>? {
        get { self[WindowPinKey.self] }
        set { self[WindowPinKey.self] = newValue }
    }
}

private struct WindowPinCommands: Commands {
    let title: String
    @FocusedValue(\.windowPin) private var pin

    var body: some Commands {
        CommandGroup(after: .windowSize) {
            Toggle(title, isOn: pin ?? .constant(false))
                .disabled(pin == nil)
        }
    }
}

private struct WindowPinModifier: ViewModifier {
    @State private var pinned = false

    func body(content: Content) -> some View {
        let action = L10n.t(pinned ? "window.unpin" : "window.pin")
        content
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        pinned.toggle()
                    } label: {
                        Image(systemName: pinned ? "pin.fill" : "pin")
                            .foregroundStyle(pinned ? Color.blue : Color.primary)
                    }
                    .help(Text(action))
                    .accessibilityLabel(Text(action))
                }
            }
            .focusedSceneValue(\.windowPin, $pinned)
            .background { WindowPinView(pinned: pinned).frame(width: 0, height: 0) }
    }
}

private struct WindowPinView: NSViewRepresentable {
    let pinned: Bool

    func makeNSView(context: Context) -> WindowPinAnchor { WindowPinAnchor() }

    func updateNSView(_ view: WindowPinAnchor, context: Context) {
        view.pinned = pinned
    }
}

final class WindowPinAnchor: NSView {
    var pinned = false {
        didSet { applyLevel() }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyLevel()
    }

    private func applyLevel() {
        guard let window else { return }
        let level: NSWindow.Level = pinned ? .floating : .normal
        if window.level != level { window.level = level }
    }
}
#endif
