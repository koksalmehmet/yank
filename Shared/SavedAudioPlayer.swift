import AVFoundation
import SwiftUI

struct SavedAudioPlayer: View {
    let file: URL
    let type: AVFileType
    private static let playbackRefresh: TimeInterval = 1
    @State private var audio: AVAudioPlayer?
    @State private var failed = false

    var body: some View {
        if failed {
            Text("Yank couldn’t play this recording.")
                .foregroundStyle(Color.yankDanger)
        } else {
            TimelineView(.periodic(from: .now, by: Self.playbackRefresh)) { _ in
                Button(action: toggle) {
                    let playing = audio?.isPlaying == true
                    Label(playing ? "Pause recording" : "Play recording", systemImage: playing ? "pause.fill" : "play.fill")
                }
            }
            .onDisappear { audio?.stop() }
        }
    }

    private func toggle() {
        if let audio, audio.isPlaying {
            audio.pause()
            return
        }
        do {
            #if os(iOS)
            let session = AVAudioSession.sharedInstance()
            if session.category == .ambient || session.category == .soloAmbient {
                try session.setCategory(.playback)
            }
            try session.setActive(true)
            #endif
            let player = try audio ?? AVAudioPlayer(contentsOf: file, fileTypeHint: type.rawValue)
            guard player.play() else { throw CocoaError(.fileReadUnknown) }
            audio = player
        } catch {
            failed = true
        }
    }
}
