import AudioToolbox
import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

extension SavedRecord {
    var voiceFileType: AVFileType? {
        let types: [String: AVFileType] = [
            "audio/mp4": .m4a, "audio/mpeg": .mp3, "audio/wav": .wav, "audio/x-wav": .wav
        ]
        return voiceMIME.flatMap { types[$0] }
    }

    var voiceFileName: String {
        let suffix = voiceMIME.flatMap { UTType(mimeType: $0)?.preferredFilenameExtension } ?? "audio"
        return "\(name).\(suffix)"
    }
}

struct SavedVoiceMemo: View {
    typealias Transcribe = @MainActor (URL) async throws -> String?
    typealias Save = @MainActor (URL, SavedRecord) throws -> Void
    private static let mime = "audio/mp4"
    private static let defaultName = "Voice memo"
    private static let maximumTranscriptBytes = 8 * 1_024
    private static let millisecondsPerSecond = 1_000.0

    let deviceName: String
    let transcribe: Transcribe
    let save: Save
    @Environment(\.dismiss) private var dismiss
    @State private var recorder: AVAudioRecorder?
    @State private var recording: (url: URL, durationMs: Int64)?
    @State private var folder: URL?
    @State private var name = ""
    @State private var busy = false
    @State private var ownsAudioSession = false
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: Space.lg) {
            Text(Self.defaultName).font(.headline)
            if recorder != nil {
                Label("Recording", systemImage: "mic.fill").foregroundStyle(Color.yankDanger)
                Button("Stop", action: stop)
            } else {
                TextField("Name", text: $name)
                    .disabled(busy)
                if recording == nil {
                    Button("Record") { Task { await start() } }.disabled(busy)
                } else {
                    Button("Save") { Task { await keep() } }.disabled(busy)
                }
            }
            if busy { ProgressView().controlSize(.small) }
            if let failure { Text(failure).foregroundStyle(Color.yankDanger) }
            Button("Cancel", role: .cancel) { dismiss() }.disabled(busy)
        }
        .padding(Space.xl)
        .interactiveDismissDisabled(busy || recorder != nil)
        .onDisappear {
            recorder?.stop()
            releaseAudioSession()
            removeTemporaryFiles()
        }
    }

    private func start() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        failure = nil
        #if os(iOS)
        guard microphoneIsFree() else { return }
        #endif
        guard await AVAudioApplication.requestRecordPermission() else {
            failure = "Allow Yank to use the microphone in Settings."
            return
        }
        #if os(iOS)
        guard microphoneIsFree() else { return }
        IOSMicrophoneOwner.current = .voiceMemo
        ownsAudioSession = true
        #endif
        do {
            #if os(iOS)
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord)
            try session.setActive(true)
            #endif
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            folder = directory
            let file = directory.appendingPathComponent("recording.m4a")
            let audio = try AVAudioRecorder(url: file, settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: SpeechEngine.sampleRate,
                AVNumberOfChannelsKey: 1
            ])
            guard audio.record() else { throw CocoaError(.fileWriteUnknown) }
            recorder = audio
        } catch {
            failure = "Yank couldn’t start the recording."
            releaseAudioSession()
            removeTemporaryFiles()
        }
    }

    private func stop() {
        guard let recorder else { return }
        let elapsed = recorder.currentTime
        recorder.stop()
        self.recorder = nil
        releaseAudioSession()
        recording = (recorder.url, Int64((elapsed * Self.millisecondsPerSecond).rounded()))
    }

    private func keep() async {
        guard let recording, !busy else { return }
        busy = true
        defer { busy = false }
        failure = nil
        let transcript: String?
        do {
            transcript = try await transcribe(recording.url)?.prefix(utf8Bytes: Self.maximumTranscriptBytes)
        } catch {
            speechLog.error("Could not transcribe a voice memo.")
            transcript = nil
        }
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let record = SavedRecord.voice(
            name: title.isEmpty ? Self.defaultName : title.prefix(scalars: SavedRecord.maxNameCharacters),
            durationMs: recording.durationMs, mime: Self.mime, transcript: transcript, now: .now, deviceName: deviceName
        )
        do {
            let staged = recording.url.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
            try FileManager.default.copyItem(at: recording.url, to: staged)
            try save(staged, record)
            dismiss()
        } catch {
            failure = "Yank couldn’t save the voice memo."
        }
    }

    private func releaseAudioSession() {
        #if os(iOS)
        guard ownsAudioSession else { return }
        ownsAudioSession = false
        do {
            try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        } catch {
            speechLog.error("Could not release the audio session after a voice memo.")
        }
        IOSMicrophoneOwner.current = nil
        #endif
    }

    #if os(iOS)
    private func microphoneIsFree() -> Bool {
        switch IOSMicrophoneOwner.current {
        case .dictation: failure = "Turn off dictation before recording a voice memo."
        case .meeting: failure = "Stop the meeting recording before recording a voice memo."
        case .voiceMemo: failure = "A voice memo is already recording."
        case nil: return true
        }
        return false
    }
    #endif

    private func removeTemporaryFiles() {
        guard let folder else { return }
        do {
            try FileManager.default.removeItem(at: folder)
            self.folder = nil
        } catch {
            speechLog.error("Could not remove a voice memo’s temporary files.")
        }
    }
}
