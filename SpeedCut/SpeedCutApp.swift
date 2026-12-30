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
                    #endif
            }
        }
        #if os(macOS)
        .defaultSize(width: 1180, height: 740)
        #endif
    }
}
