import AVFoundation
import SwiftUI

@main
struct SpeedCutApp: App {
    @StateObject private var languageManager = LanguageManager.shared

    init() {
        if NSClassFromString("XCTestCase") == nil {
            SettingsSync.shared.start()
        }
    }

    var body: some Scene {
        WindowGroup {
            RootTabView()
                .environmentObject(languageManager)
                .environment(\.locale, languageManager.locale)
                .preferredColorScheme(.dark)
                #if os(macOS)
                .frame(minWidth: 860, minHeight: 560)
                #endif
        }
        #if os(macOS)
        .defaultSize(width: 1180, height: 740)
        #endif
    }
}
