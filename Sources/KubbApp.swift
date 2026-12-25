import SwiftUI
import AVFoundation

@main
struct KubbApp: App {
    init() {
        // Let video audio keep playing when the app goes to background
        // or the screen locks (where the web player allows it).
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
