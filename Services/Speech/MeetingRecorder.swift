// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
import EventKit
import Observation

/// Records a call: the microphone is "You", the sound the Mac plays is "Them". The words appear as the call goes
/// on, and when it ends they become a Saved meeting with notes.
@MainActor
@Observable
final class MeetingRecorder {
    enum Phase: Equatable {
        case idle
        case recording
        case writing
    }

    struct Line: Identifiable, Equatable {
        let id = UUID()
        let speaker: String
        let seconds: TimeInterval
        let text: String
    }

    private static let windowSeconds: Duration = .seconds(SystemAudioCapture.windowSeconds)
    private static let clockStep: Duration = .seconds(1)
    /// Quieter than this is silence, and is not sent to the engine.
    private static let speechLevel: Float = 0.004
    private static let eventLeadMinutes = 10
    private static let millisecondsPerSecond = 1_000.0
    private static let fallbackTitle = "Call"
    private static let notTranscribed = "Not transcribed"

    private(set) var phase: Phase = .idle
    private(set) var title = ""
    private(set) var elapsed: TimeInterval = 0
    private(set) var lines: [Line] = []
    private(set) var message: String?

    private let settings: SettingsManager
    private let speech: SpeechLibrary
    private let library: SavedLibrary
    private let audioRoot: URL
    private let recordingChanged: @MainActor (Bool) -> Void
    private let microphone = AudioCapture()
    private let system = SystemAudioCapture()
    private var isStarting = false
    private var recordID = UUID()
    private var startedAt = Date()
    /// When the person pressed Stop, so the call's end time is that moment even if the app quits while it finishes.
    private var stoppedAt: Date?
    private var fellBackFromProvider = false
    /// Whether the speaker model hears the microphone, which then goes through it without a gap.
    private var followsSpeakers = false
    private var segments: [MeetingTranscript.Segment] = []
    private var tracks: (you: MeetingAudio.Track, them: MeetingAudio.Track)?
    private var youHeard: TimeInterval = 0
    private var themHeard: TimeInterval = 0
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var transcription: Task<Void, Never>?
    @ObservationIgnored private var clock: Task<Void, Never>?
    @ObservationIgnored private var savedObserver: NSObjectProtocol?
    @ObservationIgnored private var audioWrite: Task<URL, Error>?

    init(settings: SettingsManager, speech: SpeechLibrary, library: SavedLibrary, audioRoot: URL,
         recordingChanged: @escaping @MainActor (Bool) -> Void) {
        self.settings = settings
        self.speech = speech
        self.library = library
        self.audioRoot = audioRoot
        self.recordingChanged = recordingChanged
        savedObserver = NotificationCenter.default.addObserver(
            forName: .yankSavedChanged, object: library.store, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.removeDeletedRecordings() }
        }
        removeDeletedRecordings()
    }

    isolated deinit {
        if let savedObserver { NotificationCenter.default.removeObserver(savedObserver) }
    }

    /// Whether a call is being recorded or is being finished, so its files are still open.
    var isInProgress: Bool { phase != .idle || isStarting }

    /// Starts recording, and tells whether it did. The reason it did not is in `message`.
    func start() async -> Bool {
        guard phase == .idle, !isStarting else { return false }
        isStarting = true
        defer { isStarting = false }
        message = nil
        guard speech.isReady else {
            message = SpeechError.noModel.message
            return false
        }
        guard await AudioCapture.requestAccess() else {
            message = "Allow the microphone for Yank in System Settings"
            return false
        }
        let id = UUID()
        let started = Date()
        let name = calendarTitle(at: started) ?? Self.fallbackTitle
        recordID = id
        do {
            let folder = try MeetingAudio.prepare(in: audioRoot, id: id)
            tracks = (try MeetingAudio.Track(url: folder.appendingPathComponent("you.wav")),
                      try MeetingAudio.Track(url: folder.appendingPathComponent("them.wav")))
            try library.store.save(SavedRecord.meeting(id: id, name: name, startedAt: started, now: started,
                                                       deviceName: ThisMac.name))
        } catch {
            Log.store.error("Could not prepare a meeting recording.")
            abandon()
            message = "Could not start the recording"
            return false
        }
        do {
            try await system.start()
        } catch {
            abandon()
            message = "Allow Screen Recording in System Settings to record a call"
            return false
        }
        do {
            try microphone.start { _ in }
        } catch {
            _ = await system.stop()
            abandon()
            message = "Could not listen to the microphone"
            return false
        }
        let speakerModel = speech.speakerModelID
        do throws(SpeechError) {
            try await speech.engine.beginMeeting(speakerModel: speakerModel)
        } catch {
            _ = microphone.stop()
            _ = await system.stop()
            abandon()
            message = error.message
            return false
        }
        startedAt = started
        stoppedAt = nil
        fellBackFromProvider = false
        followsSpeakers = speakerModel != nil
        title = name
        segments = []
        lines = []
        youHeard = 0
        themHeard = 0
        elapsed = 0
        phase = .recording
        recordingChanged(true)
        clock = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: Self.clockStep) } catch { return }
                guard let self else { return }
                elapsed = Date().timeIntervalSince(startedAt)
            }
        }
        work = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: Self.windowSeconds) } catch { return }
                guard let self, phase == .recording, !Task.isCancelled else { return }
                let you = microphone.drain()
                let them = system.drain()
                let pass = Task { await self.listen(you, them) }
                transcription = pass
                await pass.value
                transcription = nil
            }
        }
        return true
    }

    /// Ends the recording, keeps the meeting in Saved with its transcript, and writes its notes when it can.
    /// Returns the meeting, or `nil` when nothing was said.
    func stop() async -> SavedRecord? {
        guard phase == .recording else { return nil }
        phase = .writing
        let ended = Date()
        stoppedAt = ended
        let rest = await endCapture()
        recordingChanged(false)
        await listen(rest.you, rest.them)
        let finalTurns = await speech.engine.endMeeting()
        closeTracks()
        relabel(microphoneWith: finalTurns)
        let id = recordID
        defer { phase = .idle }
        let recorded = await saveRecording(id: id)
        guard !segments.isEmpty else {
            do {
                try library.store.update(id: id) { record, now in
                    record.setEnded(ended, now: now)
                    record.set(.summary, .string(Self.notTranscribed), now: now)
                    if recorded { record.set(.hasAudio, .boolean(true), now: now) }
                }
            } catch {
                Log.store.error("Could not save the meeting.")
                message = "Could not save the meeting"
            }
            return library.store.record(id: id)
        }
        do {
            try saveTranscript(id: id, ended: ended, recorded: recorded)
        } catch {
            Log.store.error("Could not keep a meeting transcript.")
            message = "Could not save the meeting"
            return nil
        }
        do {
            return try await library.writeNotes(for: id, using: LibraryAI(settings: settings.launcherAI), via: .onDevice)
        } catch let failure as LauncherAIError {
            message = failure.message
        } catch {
            message = "The notes could not be written"
        }
        return library.store.record(id: id)
    }

    /// Ends a call that is still being recorded, or is being finished after Stop, when the app quits. The recording
    /// files are finished at once and the meeting is kept with what was written down so far, or marked as not
    /// transcribed, so the recording is never lost. The pass that is running is not waited for, and the notes are
    /// left for the person to ask for.
    func finishForQuit() async {
        guard phase != .idle || isStarting else { return }
        phase = .writing
        recordingChanged(false)
        defer { phase = .idle }
        clock?.cancel()
        work?.cancel()
        transcription?.cancel()
        keep(microphone.stop(), microphone: true)
        keep(await system.stop())
        closeTracks()
        let id = recordID
        let ended = stoppedAt ?? Date()
        guard library.store.record(id: id) != nil else { return }
        let recorded = await saveRecording(id: id)
        do {
            if segments.isEmpty {
                try library.store.update(id: id) { record, now in
                    record.setEnded(ended, now: now)
                    record.set(.summary, .string(Self.notTranscribed), now: now)
                    if recorded { record.set(.hasAudio, .boolean(true), now: now) }
                }
            } else {
                try saveTranscript(id: id, ended: ended, recorded: recorded)
            }
        } catch {
            Log.store.error("Could not keep a meeting when the app quit.")
        }
    }

    /// Stops the clock and the window passes, waits for the pass that is running so the last window starts where
    /// that one ended, and returns what each input still holds.
    private func endCapture() async -> (you: [Float], them: [SystemAudioCapture.Stretch]) {
        clock?.cancel()
        work?.cancel()
        let you = microphone.stop()
        let them = await system.stop()
        await work?.value
        work = nil
        return (you, them)
    }

    private func saveRecording(id: UUID) async -> Bool {
        if library.store.hasFile(id: id, name: .content) { return true }
        if audioWrite == nil {
            let folder = MeetingAudio.directory(in: audioRoot, id: id)
            audioWrite = Task.detached(priority: .utility) { try MeetingAudio.joinTracks(in: folder) }
        }
        do {
            guard let audioWrite else { return false }
            let file = try await audioWrite.value
            if !library.store.hasFile(id: id, name: .content) {
                try library.store.receiveSavedFile(at: file, id: id, name: .content)
                MeetingAudio.remove(deleted: [id], in: audioRoot)
            }
            self.audioWrite = nil
            return true
        } catch {
            audioWrite = nil
            Log.store.error("Could not save the meeting audio.")
            message = "Could not save the recording"
            return false
        }
    }

    private func saveTranscript(id: UUID, ended: Date, recorded: Bool) throws {
        let speakers = usedSpeakers()
        try library.store.writeFile(try MeetingTranscript(segments: segments).data(), id: id, name: .transcript)
        try library.store.update(id: id) { record, now in
            record.setEnded(ended, now: now)
            record.setSpeakers(speakers, now: now)
            record.set(.hasTranscript, .boolean(true), now: now)
            if recorded { record.set(.hasAudio, .boolean(true), now: now) }
        }
    }

    /// Writes both inputs to their recordings first, so a quit cannot lose them while a pass is writing words down.
    private func listen(_ you: [Float], _ them: [SystemAudioCapture.Stretch]) async {
        keep(you, microphone: true)
        keep(them)
        youHeard = await take(you, from: youHeard, microphone: true,
                              hasSpeech: Self.hasSpeech(energy: SystemAudioCapture.Stretch.energy(of: you), count: you.count))
        for stretch in them {
            themHeard += Double(stretch.gap) / AudioCapture.sampleRate
            themHeard = await take(stretch.samples, from: themHeard, microphone: false,
                                   hasSpeech: Self.hasSpeech(energy: stretch.heardEnergy, count: stretch.heardCount))
        }
        lines.sort { $0.seconds < $1.seconds }
        segments.sort { $0.start < $1.start }
    }

    /// Writes down `samples`, which start `begin` seconds into the call. Returns where they end.
    private func take(_ samples: [Float], from begin: TimeInterval, microphone isMicrophone: Bool,
                      hasSpeech: Bool) async -> TimeInterval {
        guard !samples.isEmpty else { return begin }
        let length = Double(samples.count) / AudioCapture.sampleRate
        // The speaker model needs the microphone without a gap; otherwise silence is not sent to the engine.
        guard (isMicrophone && followsSpeakers) || hasSpeech else { return begin + length }
        let startMs = Self.milliseconds(begin)
        let heard: [SpokenSegment]
        do throws(SpeechError) {
            let spoken = try await speech.transcribe(samples, meetingStart: isMicrophone ? startMs : nil,
                                                    usesProvider: !fellBackFromProvider) {
                self.fellBackFromProvider = true
                self.speech.showProviderFallback()
            }
            if isMicrophone {
                heard = spoken.segments
            } else {
                let endMs = Int64(length * Self.millisecondsPerSecond)
                let pieces = spoken.segments.isEmpty
                    ? [SpokenSegment(speaker: nil, startMs: 0, endMs: endMs, text: spoken.text)] : spoken.segments
                heard = pieces.map {
                    SpokenSegment(speaker: nil, startMs: startMs + $0.startMs, endMs: startMs + $0.endMs, text: $0.text)
                }
            }
        } catch {
            if error == .providerFailed { message = error.message }
            else if error != .tooShort { message = "Some of the call could not be written down" }
            return begin + length
        }
        for piece in heard {
            let text = piece.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let speaker = isMicrophone ? microphoneSpeaker(piece.speaker) : MeetingTranscript.them
            lines.append(Line(speaker: speaker.name, seconds: Double(piece.startMs) / Self.millisecondsPerSecond, text: text))
            segments.append(.init(speaker: speaker.id, start: piece.startMs, end: max(piece.endMs, piece.startMs), text: text))
        }
        return begin + length
    }

    /// Writes `samples` to the recording of their input.
    private func keep(_ samples: [Float], microphone isMicrophone: Bool) {
        guard !samples.isEmpty else { return }
        do {
            try (isMicrophone ? tracks?.you : tracks?.them)?.append(samples)
        } catch {
            Log.store.warning("Could not write a piece of a meeting recording.")
        }
    }

    /// Writes the sound the Mac played to its recording, with each long silence written a window at a time.
    private func keep(_ stretches: [SystemAudioCapture.Stretch]) {
        let window = Int(SystemAudioCapture.windowSeconds * AudioCapture.sampleRate)
        for stretch in stretches {
            for start in stride(from: 0, to: stretch.gap, by: window) {
                keep([Float](repeating: 0, count: min(window, stretch.gap - start)), microphone: false)
            }
            keep(stretch.samples, microphone: false)
        }
    }

    /// Who said it on the microphone: you, or a person in the room when the speaker model is following them.
    private func microphoneSpeaker(_ number: Int?) -> SavedSpeaker {
        number.map(MeetingTranscript.speaker) ?? MeetingTranscript.you
    }

    /// Gives each stretch from the microphone the speaker whose final turn overlaps it the most.
    private func relabel(microphoneWith turns: [SpokenSegment]) {
        guard !turns.isEmpty else { return }
        segments = segments.map { segment in
            guard segment.speaker != MeetingTranscript.them.id else { return segment }
            var best: (speaker: Int, overlap: Int64)?
            for turn in turns {
                guard let speaker = turn.speaker else { continue }
                let overlap = min(segment.end, turn.endMs) - max(segment.start, turn.startMs)
                if overlap > (best?.overlap ?? 0) { best = (speaker, overlap) }
            }
            guard let best else { return segment }
            return .init(speaker: MeetingTranscript.speaker(best.speaker).id, start: segment.start, end: segment.end,
                         text: segment.text)
        }
    }

    /// The speakers that appear in the transcript, in id order.
    private func usedSpeakers() -> [SavedSpeaker] {
        let ids = Set(segments.map(\.speaker))
        let known = [MeetingTranscript.you, MeetingTranscript.them] + (1...MeetingTranscript.maxRoomSpeakers).map(MeetingTranscript.speaker)
        return known.filter { ids.contains($0.id) }
    }

    /// Whether `count` samples with these squares added up are loud enough to hold speech.
    private static func hasSpeech(energy: Float, count: Int) -> Bool {
        (energy / Float(max(count, 1))).squareRoot() > speechLevel
    }

    private static func milliseconds(_ seconds: TimeInterval) -> Int64 {
        Int64((seconds * millisecondsPerSecond).rounded())
    }

    /// The title of the calendar event that is on now or starts soon, when Calendar access is already given.
    func calendarTitle(at date: Date) -> String? {
        guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else { return nil }
        let store = YankPermissions.shared.eventStore
        let soon = date.addingTimeInterval(TimeInterval(Self.eventLeadMinutes * 60))
        let events = store.events(matching: store.predicateForEvents(
            withStart: date.addingTimeInterval(-TimeInterval(Self.eventLeadMinutes * 60)), end: soon, calendars: nil
        ))
        let timed = events.filter { !$0.isAllDay && $0.endDate > date && $0.startDate <= soon }
        let closest = timed.min { abs($0.startDate.timeIntervalSince(date)) < abs($1.startDate.timeIntervalSince(date)) }
        return closest?.title.flatMap { $0.isEmpty ? nil : $0.prefix(scalars: SavedRecord.maxNameCharacters) }
    }

    private func closeTracks() {
        guard let tracks else { return }
        self.tracks = nil
        for track in [tracks.you, tracks.them] {
            do {
                try track.close()
            } catch {
                Log.store.warning("Could not finish a meeting recording.")
            }
        }
    }

    /// Undoes a start that did not finish: the recording files and the meeting that was added.
    private func abandon() {
        closeTracks()
        MeetingAudio.remove(deleted: [recordID], in: audioRoot)
        deleteRecord(recordID)
    }

    private func deleteRecord(_ id: UUID) {
        do {
            _ = try library.store.delete(id: id)
        } catch {
            Log.store.warning("Could not remove an empty meeting.")
        }
    }

    private func removeDeletedRecordings() {
        let deleted = Set(library.store.savedForSync.filter(\.isDeleted).map(\.id))
        MeetingAudio.remove(deleted: deleted, in: audioRoot)
    }
}
