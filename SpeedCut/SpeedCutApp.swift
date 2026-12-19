import AVFoundation
import SwiftUI

@main
struct SpeedCutApp: App {
    init() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .moviePlayback)
        try? session.setActive(true)
    }

    var body: some Scene {
        WindowGroup {
            ProjectListView()
                .preferredColorScheme(.dark)
        }
    }
}
