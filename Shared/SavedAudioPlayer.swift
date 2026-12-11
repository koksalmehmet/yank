import AVFoundation
import CoreTransferable
import SwiftUI
import UniformTypeIdentifiers

struct SavedAudioPlayer: View {
    let file: URL
    var type: AVFileType? = nil
    var allowsDownload = false
    private static let playbackRefresh: TimeInterval = 1
    @State private var audio: AVAudioPlayer?
    @State private var failed = false
    @State private var exportsRecording = false
    @State private var exportFailed = false

    private struct Recording: Transferable {
        let url: URL

        static var transferRepresentation: some TransferRepresentation {
            FileRepresentation(exportedContentType: .data) { (recording: Recording) in
                SentTransferredFile(recording.url)
            }
        }
    }

    var body: some View {
        if failed {
            Text("Yank couldn’t play this recording.")
                .foregroundStyle(Color.yankDanger)
            if allowsDownload {
                Button("Download recording") { exportsRecording = true }
                    .fileExporter(isPresented: $exportsRecording, item: Recording(url: file),
                                  defaultFilename: "Recording.m4a", onCompletion: { result in
                        if case .failure = result { exportFailed = true }
                    })
                if exportFailed { Text("Yank couldn’t save this recording.").foregroundStyle(Color.yankDanger) }
            }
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
            let player = try audio ?? AVAudioPlayer(contentsOf: file, fileTypeHint: type?.rawValue)
            guard player.play() else { throw CocoaError(.fileReadUnknown) }
            audio = player
        } catch {
            failed = true
        }
    }
}
