import AVFoundation
import SwiftUI

@main
struct SpeedCutApp: App {
    @StateObject private var languageManager = LanguageManager.shared

    init() {
        #if os(iOS)
        DispatchQueue.global(qos: .userInitiated).async {
            let session = AVAudioSession.sharedInstance()
            try? session.setCategory(.playback, mode: .default)
            try? session.setPreferredIOBufferDuration(0.005)
            try? session.setActive(true)
        }
        #endif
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
