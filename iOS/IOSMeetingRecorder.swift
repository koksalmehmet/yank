// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AVFoundation
import Foundation
import Observation

enum IOSMeetingAudio {
    private static let folderName = "MeetingAudio"

    static func url(for id: UUID, extension suffix: String = "m4a") -> URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent(folderName, isDirectory: true).appendingPathComponent(id.uuidString)
            .appendingPathExtension(suffix)
    }

    static func exists(_ id: UUID) -> Bool {
        urls(for: id)
            .contains { FileManager.default.fileExists(atPath: $0.path) }
    }

    static func delete(_ id: UUID) {
        for file in urls(for: id) {
            guard FileManager.default.fileExists(atPath: file.path) else { continue }
            do {
                try FileManager.default.removeItem(at: file)
            } catch {
                clipStoreLog.error("Could not delete a meeting recording.")
            }
        }
    }

    private static func urls(for id: UUID) -> [URL] {
        [url(for: id), url(for: id, extension: "wav"), url(for: id, extension: "pcm")].compactMap { $0 }
    }

    /// Creates the file for a new recording in a folder the backup leaves out.
    static func create(_ id: UUID) throws -> AVAudioFile {
        guard let url = url(for: id) else { throw CocoaError(.fileWriteNoPermission) }
        let folder = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        var excluded = folder
        var attributes = URLResourceValues()
        attributes.isExcludedFromBackup = true
        try excluded.setResourceValues(attributes)
        let file = try SavedRecording.openAAC(at: url, sampleRate: Double(SpeechEngine.sampleRate), channels: 1)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600, .protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: url.path
        )
        return file
    }

    static func openTranscriptionSpool(_ id: UUID) throws -> (writer: FileHandle, reader: FileHandle) {
        guard let url = url(for: id, extension: "pcm"), FileManager.default.createFile(atPath: url.path, contents: nil,
            attributes: [.posixPermissions: 0o600, .protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        else { throw CocoaError(.fileWriteUnknown) }
        let writer = try FileHandle(forWritingTo: url)
        let reader = try FileHandle(forReadingFrom: url)
        try FileManager.default.removeItem(at: url)
        return (writer, reader)
    }
}

final class IOSMeetingAudioSink: @unchecked Sendable {
    private static let minimumTailSamples = SpeechEngine.sampleRate / 2
    private static let maximumPendingBuffers = 64

    private let writer = DispatchQueue(label: "yank.meeting.audio-writer", qos: .utility)
    private let pendingBuffers = DispatchSemaphore(value: IOSMeetingAudioSink.maximumPendingBuffers)
    private var file: AVAudioFile?
    private var spool: FileHandle?
    private let chunkSamples: Int
    private let continuation: AsyncThrowingStream<Int, Error>.Continuation
    private var buffer: [Float] = []
    private var emitted = 0
    private var writeFailed = false

    init(file: AVAudioFile, spool: FileHandle, chunkSamples: Int,
         continuation: AsyncThrowingStream<Int, Error>.Continuation) {
        self.file = file
        self.spool = spool
        self.chunkSamples = chunkSamples
        self.continuation = continuation
    }

    /// Whether the recording file could not be written, as when the phone is full.
    var didFailToWrite: Bool {
        writer.sync { writeFailed }
    }

    func accept(_ samples: [Float]) {
        pendingBuffers.wait()
        writer.async { [self] in
            defer { _ = pendingBuffers.signal() }
            write(samples)
            guard spool != nil else { return }
            buffer.append(contentsOf: samples)
            while buffer.count >= chunkSamples {
                emit(Array(buffer.prefix(chunkSamples)))
                buffer.removeFirst(chunkSamples)
            }
        }
    }

    func stopTranscribing() {
        writer.sync {
            buffer = []
            spool = nil
        }
    }

    /// Writes what has been heard so far, closes the file, sends what is left and ends the chunk stream.
    func finish() {
        writer.sync {
            file = nil
            if buffer.count >= Self.minimumTailSamples { emit(buffer) }
            buffer = []
            spool = nil
            continuation.finish()
        }
    }

    private func write(_ samples: [Float]) {
        guard let file, !samples.isEmpty else { return }
        let count = AVAudioFrameCount(samples.count)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: count),
              let channel = buffer.floatChannelData?[0] else {
            writeFailed = true
            return
        }
        buffer.frameLength = count
        for (index, sample) in samples.enumerated() { channel[index] = max(-1, min(1, sample)) }
        do {
            try file.write(from: buffer)
        } catch {
            writeFailed = true
        }
    }

    private func emit(_ samples: [Float]) {
        guard let spool else { return }
        do {
            try spool.write(contentsOf: samples.withUnsafeBytes { Data($0) })
            emitted += samples.count
            continuation.yield(emitted)
        } catch {
            self.spool = nil
            continuation.finish(throwing: error)
        }
    }
}

/// A meeting being recorded: the microphone, a live transcript with speakers, and notes at the end.
@MainActor
@Observable
final class IOSMeetingRecorder {
    enum Phase: Equatable {
        case idle
        case recording
        case writing
    }

    struct Line: Identifiable, Equatable {
        let id = UUID()
        let speaker: Int?
        let startMs: Int64
        let text: String
    }

    private static let chunkSeconds = 15
    private static let chunkSamples = chunkSeconds * SpeechEngine.sampleRate
    private static let tapBufferFrames: AVAudioFrameCount = 4_096
    private static let maxTranscriptBytes = 8 * 1_024 * 1_024
    private static let transcriptSlackBytes = 4_096

    private(set) var phase: Phase = .idle
    private(set) var lines: [Line] = []
    private(set) var startedAt: Date?
    private(set) var title = ""
    private(set) var message: String?
    /// Why the microphone is not being heard right now, as after a phone call. Nil while it is.
    private(set) var listeningProblem: String?
    private(set) var transcriptionNotice: String?
    /// The meeting that was just written up, for the screen to open.
    private(set) var finishedID: UUID?

    @ObservationIgnored private let saved: IOSSavedStore
    @ObservationIgnored private let settings: IOSSettings
    @ObservationIgnored private let dictation: IOSDictationSession
    @ObservationIgnored private let engine = SpeechEngine(store: IOSSpeechModels.store)
    @ObservationIgnored private let capture = IOSPCMCapture()
    @ObservationIgnored private let audio = AVAudioEngine()
    @ObservationIgnored private let activity = IOSMicrophoneActivityController()
    @ObservationIgnored private var sink: IOSMeetingAudioSink?
    @ObservationIgnored private var consumer: Task<[SpokenSegment], Never>?
    @ObservationIgnored private var recordID: UUID?
    @ObservationIgnored private var hasSpeakerModel = false
    @ObservationIgnored private var interruption: NSObjectProtocol?
    @ObservationIgnored private var configurationChange: NSObjectProtocol?

    init(saved: IOSSavedStore, settings: IOSSettings, dictation: IOSDictationSession) {
        self.saved = saved
        self.settings = settings
        self.dictation = dictation
    }

    // MARK: Starting

    /// Starts recording a meeting called `name`. Returns whether it started; `message` says why not.
    func start(name: String, group: String?) async -> Bool {
        guard phase == .idle else { return false }
        message = nil
        transcriptionNotice = nil
        finishedID = nil
        guard await AVAudioApplication.requestRecordPermission() else {
            message = "Allow the microphone in Settings to record."
            return false
        }
        let models = IOSSpeechModels.store.installed()
        let transcriber = IOSSpeechTranscriber(engine: engine, fields: settings.syncedFields, models: models)
        guard transcriber.isReady else {
            message = transcriber.missingSetupMessage
            return false
        }
        let speakerModel = models.first(where: \.separatesSpeakers)?.id
        if IOSMicrophoneOwner.current == .dictation { dictation.shutDown() }
        guard IOSMicrophoneOwner.current == nil else {
            message = "The microphone is already in use."
            return false
        }
        IOSMicrophoneOwner.current = .meeting
        var created: UUID?
        do {
            try saved.loadIfNeeded()
            try await engine.beginMeeting(speakerModel: speakerModel)
            let now = IOSSavedStore.now()
            let record = SavedRecord.meeting(
                name: name, startedAt: now, group: group, now: now,
                deviceOrigin: DeviceIdentity.current, deviceName: IOSDeviceWords.name
            )
            try saved.save(record)
            created = record.id
            try beginRecording(record, transcriber: transcriber)
            await MicrophoneCommandBus.shared.register(owner: ObjectIdentifier(self)) { [weak self] _ in
                await self?.stop()
            }
        } catch {
            clipStoreLog.error("Could not start recording a meeting.")
            message = (error as? SpeechError)?.message ?? "Yank couldn’t start recording."
            stopListening()
            await teardownSession()
            await engine.unload()
            if let created {
                IOSMeetingAudio.delete(created)
                do {
                    _ = try saved.delete(id: created)
                } catch {
                    clipStoreLog.error("Could not remove a meeting that did not start.")
                }
            }
            return false
        }
        hasSpeakerModel = speakerModel != nil
        return true
    }

    private func beginRecording(_ record: SavedRecord, transcriber: IOSSpeechTranscriber) throws {
        let file = try IOSMeetingAudio.create(record.id)
        let spool = try IOSMeetingAudio.openTranscriptionSpool(record.id)
        let (stream, continuation) = AsyncThrowingStream<Int, Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let sink = IOSMeetingAudioSink(file: file, spool: spool.writer, chunkSamples: Self.chunkSamples,
                                      continuation: continuation)
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .default, options: [.mixWithOthers])
        try session.setActive(true)
        let format = audio.inputNode.outputFormat(forBus: 0)
        guard capture.prepare(input: format) else { throw CocoaError(.fileReadUnknown) }
        capture.attach(to: audio.inputNode, format: format, frames: Self.tapBufferFrames)
        audio.prepare()
        try audio.start()
        capture.begin(sink: { sink.accept($0) })
        self.sink = sink
        recordID = record.id
        title = record.name
        lines = []
        startedAt = record.startedAt
        phase = .recording
        consumer = Task { [weak self, reader = spool.reader] in
            defer { sink.stopTranscribing() }
            return await self?.transcribe(stream, reader: reader, using: transcriber) ?? []
        }
        listeningProblem = nil
        watchAudioSession()
        showActivity(.recording)
    }

    private func transcribe(_ stream: AsyncThrowingStream<Int, Error>, reader: FileHandle,
                            using transcriber: IOSSpeechTranscriber) async -> [SpokenSegment] {
        defer {
            do { try reader.close() }
            catch { clipStoreLog.error("Could not close the meeting transcription buffer.") }
        }
        var segments: [SpokenSegment] = []
        var allowsProvider = true
        var consumed = 0
        do {
            for try await available in stream {
                while consumed < available {
                    guard !Task.isCancelled else { return segments }
                    let count = min(Self.chunkSamples, available - consumed)
                    let byteCount = count * MemoryLayout<Float>.stride
                    guard let data = try reader.read(upToCount: byteCount), data.count == byteCount else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    var samples = [Float](repeating: 0, count: count)
                    _ = samples.withUnsafeMutableBytes { data.copyBytes(to: $0) }
                    let start = Int64(consumed) * 1_000 / Int64(SpeechEngine.sampleRate)
                    consumed += count
                    do throws(SpeechError) {
                        let spoken = try await transcriber.transcribe(samples, meetingStart: start, allowsProvider: allowsProvider) {
                            allowsProvider = false
                            transcriptionNotice = IOSSpeechTranscriber.fallbackNotice
                        }
                        segments += spoken.segments
                        show(spoken.segments)
                    } catch {
                        if Task.isCancelled { return segments }
                        if error == .providerFailed {
                            transcriptionNotice = error.message
                            message = error.message
                            return segments
                        }
                        if error != .tooShort {
                            clipStoreLog.error("The speech engine could not write a stretch of a meeting down.")
                        }
                    }
                }
            }
        } catch {
            clipStoreLog.error("Could not buffer meeting audio for transcription.")
            transcriptionNotice = "Yank couldn’t transcribe part of the recording."
        }
        return segments
    }

    /// Takes the microphone's tap off and stops the engine, whether or not they were fully started.
    private func stopListening() {
        removeAudioObservers()
        audio.inputNode.removeTap(onBus: 0)
        audio.stop()
        capture.discard()
    }

    // MARK: Interruptions

    private func watchAudioSession() {
        interruption = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            MainActor.assumeIsolated { self?.handleInterruption(raw) }
        }
        configurationChange = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: audio, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.restartListening() }
        }
    }

    private func removeAudioObservers() {
        if let interruption { NotificationCenter.default.removeObserver(interruption) }
        if let configurationChange { NotificationCenter.default.removeObserver(configurationChange) }
        interruption = nil
        configurationChange = nil
    }

    private func handleInterruption(_ rawType: UInt?) {
        guard phase == .recording, let rawType, let type = AVAudioSession.InterruptionType(rawValue: rawType) else { return }
        switch type {
        case .began: listeningProblem = "Paused by a call or another app. It carries on when that ends."
        case .ended: restartListening()
        @unknown default: break
        }
    }

    /// Turns the microphone back on after a call, Siri or a change of headphones stopped the engine.
    private func restartListening() {
        guard phase == .recording else { return }
        audio.inputNode.removeTap(onBus: 0)
        audio.stop()
        do {
            try AVAudioSession.sharedInstance().setActive(true)
            let format = audio.inputNode.outputFormat(forBus: 0)
            guard capture.prepare(input: format) else { throw CocoaError(.fileReadUnknown) }
            capture.attach(to: audio.inputNode, format: format, frames: Self.tapBufferFrames)
            audio.prepare()
            try audio.start()
            listeningProblem = nil
        } catch {
            clipStoreLog.error("Could not turn the microphone back on during a meeting.")
            listeningProblem = "The microphone stopped. Stop the meeting to keep what was heard."
        }
    }

    private func show(_ heard: [SpokenSegment]) {
        lines += heard.map { Line(speaker: $0.speaker, startMs: $0.startMs, text: $0.text) }
    }

    private func showActivity(_ phase: Phase) {
        activity.show(.meeting, state: MicrophoneActivityAttributes.ContentState(
            stage: phase == .writing ? .writing : .listening, startedAt: startedAt ?? Date(), destination: nil
        ))
    }

    // MARK: Finishing

    /// Stops recording and writes the meeting up: the transcript, who said what, and notes.
    func stop() async {
        guard phase == .recording, let id = recordID, let sink, let consumer else { return }
        phase = .writing
        let ended = IOSSavedStore.now()
        listeningProblem = nil
        showActivity(.writing)
        stopListening()
        sink.finish()
        let writeFailed = sink.didFailToWrite
        var segments = await consumer.value
        let turns = await engine.endMeeting()
        if !turns.isEmpty { segments = Self.relabelled(segments, with: turns) }
        await engine.unload()
        self.sink = nil
        self.consumer = nil
        await teardownSession()
        var recorded = false
        if let file = IOSMeetingAudio.url(for: id) {
            do {
                try saved.receiveSavedFile(at: file, id: id, name: .content)
                recorded = true
            } catch {
                clipStoreLog.error("Could not save the meeting audio.")
                message = "Yank couldn’t save the recording."
            }
        }
        await write(segments: segments, id: id, ended: ended, hasSpeakers: hasSpeakerModel, recorded: recorded)
        if writeFailed { message = "Yank couldn’t write part of the recording." }
        recordID = nil
        finishedID = id
        phase = .idle
    }

    /// Stops recording and throws the meeting away.
    func discard() async {
        guard phase == .recording, let id = recordID, let sink, let consumer else { return }
        phase = .writing
        listeningProblem = nil
        stopListening()
        consumer.cancel()
        sink.finish()
        _ = await consumer.value
        _ = await engine.endMeeting()
        await engine.unload()
        self.sink = nil
        self.consumer = nil
        await teardownSession()
        IOSMeetingAudio.delete(id)
        do {
            _ = try saved.delete(id: id)
        } catch {
            clipStoreLog.error("Could not remove a meeting that was discarded.")
        }
        recordID = nil
        phase = .idle
    }

    private func teardownSession() async {
        activity.end()
        await MicrophoneCommandBus.shared.clear(owner: ObjectIdentifier(self))
        do {
            try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        } catch {
            clipStoreLog.error("Could not release the audio session after a meeting.")
        }
        IOSMicrophoneOwner.current = nil
    }

    /// Gives every segment the speaker whose final turn overlaps it the most.
    private static func relabelled(_ segments: [SpokenSegment], with turns: [SpokenSegment]) -> [SpokenSegment] {
        segments.map { segment in
            var best: (speaker: Int, overlap: Int64)?
            for turn in turns {
                guard let speaker = turn.speaker else { continue }
                let overlap = min(segment.endMs, turn.endMs) - max(segment.startMs, turn.startMs)
                if overlap > (best?.overlap ?? 0) { best = (speaker, overlap) }
            }
            return SpokenSegment(speaker: best?.speaker ?? segment.speaker, startMs: segment.startMs,
                                 endMs: segment.endMs, text: segment.text)
        }
    }

    private struct TranscriptFile: Encodable {
        struct Segment: Encodable {
            let speaker: String
            let start: Int64
            let end: Int64
            let text: String
        }

        let segments: [Segment]
    }

    private func write(segments: [SpokenSegment], id: UUID, ended: Date, hasSpeakers: Bool, recorded: Bool) async {
        let spoken = segments.filter { !$0.text.isEmpty }
        var written: [TranscriptFile.Segment] = []
        var bytes = Self.transcriptSlackBytes
        for segment in spoken {
            bytes += segment.text.utf8.count + 80
            if bytes > Self.maxTranscriptBytes { break }
            written.append(.init(speaker: "S\(segment.speaker ?? 1)", start: segment.startMs, end: segment.endMs,
                                 text: segment.text))
        }
        // Without a speaker model every segment is written as S1, and the record names that one speaker.
        let speakerIDs = hasSpeakers
            ? Set(written.map(\.speaker)).sorted { (Int($0.dropFirst()) ?? 0) < (Int($1.dropFirst()) ?? 0) }
            : (written.isEmpty ? [] : ["S1"])
        let plain = written.map { piece in
            hasSpeakers ? "\(Self.speakerName(piece.speaker)): \(piece.text)" : piece.text
        }.joined(separator: "\n")
        do {
            if !written.isEmpty {
                try saved.writeFile(try JSONEncoder().encode(TranscriptFile(segments: written)), id: id, name: .transcript)
            }
            try saved.update(id: id) { record, now in
                record.setEnded(ended, now: now)
                record.setSpeakers(speakerIDs.map { SavedSpeaker(id: $0, name: Self.speakerName($0)) }, now: now)
                if !written.isEmpty { record.set(.hasTranscript, .boolean(true), now: now) }
                if recorded { record.set(.hasAudio, .boolean(true), now: now) }
            }
        } catch {
            clipStoreLog.error("Could not save a written-up meeting.")
            message = "Yank couldn’t save the meeting."
            return
        }
        guard !plain.isEmpty else { return }
        guard IOSLibraryAI.isAvailable else {
            message = "Notes need Apple Intelligence on this iPhone. The transcript is saved."
            return
        }
        do {
            let notes = try await IOSLibraryAI.meetingNotes(from: plain, meetingDate: startedAt ?? ended)
            try saved.update(id: id) { record, now in
                record.set(.summary, .string(notes.summary), now: now)
                record.setDecisions(notes.decisions, now: now)
                record.setTodos(MeetingTodoLine.carryingOver(notes.todos, from: record.todos), now: now)
            }
        } catch {
            clipStoreLog.error("Could not write meeting notes.")
            message = "Yank couldn’t write the notes. The transcript is saved."
        }
    }

    /// "S2" as "Speaker 2".
    static func speakerName(_ id: String) -> String {
        "Speaker \(id.dropFirst())"
    }
}
