// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
import EventKit
import Observation

/// Records a call: the microphone is "You", the sound the Mac plays is "Them". The words appear as the call goes
/// on, and when it ends they become a Saved meeting with notes. The recording stays on this Mac.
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

    private static let windowSeconds: Duration = .seconds(12)
    private static let clockStep: Duration = .seconds(1)
    /// Quieter than this is silence, and is not sent to the engine.
    private static let speechLevel: Float = 0.004
    private static let eventLeadMinutes = 10
    private static let millisecondsPerSecond = 1_000.0
    private static let fallbackTitle = "Call"

    private(set) var phase: Phase = .idle
    private(set) var title = ""
    private(set) var elapsed: TimeInterval = 0
    private(set) var lines: [Line] = []
    private(set) var message: String?

    private let settings: SettingsManager
    private let models: SpeechModelStore
    private let library: SavedLibrary
    private let audioRoot: URL
    private let engine = SpeechEngine()
    private let microphone = AudioCapture()
    private let system = SystemAudioCapture()
    private var isStarting = false
    private var recordID = UUID()
    private var startedAt = Date()
    private var modelFile: URL?
    private var segments: [MeetingTranscript.Segment] = []
    private var tracks: (you: MeetingAudio.Track, them: MeetingAudio.Track)?
    private var youHeard: TimeInterval = 0
    private var themHeard: TimeInterval = 0
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var clock: Task<Void, Never>?
    @ObservationIgnored private var savedObserver: NSObjectProtocol?

    init(settings: SettingsManager, models: SpeechModelStore, library: SavedLibrary, audioRoot: URL) {
        self.settings = settings
        self.models = models
        self.library = library
        self.audioRoot = audioRoot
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

    var isRecording: Bool { phase == .recording }

    /// Starts recording, and tells whether it did. The reason it did not is in `message`.
    func start() async -> Bool {
        guard phase == .idle, !isStarting else { return false }
        isStarting = true
        defer { isStarting = false }
        message = nil
        guard let file = models.fileURL(of: settings.speechModel) else {
            message = "Download a speech model in Settings first"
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
        startedAt = started
        modelFile = file
        title = name
        segments = []
        lines = []
        youHeard = 0
        themHeard = 0
        elapsed = 0
        phase = .recording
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
                guard let self else { return }
                await listen(microphone.drain(), system.drain())
            }
        }
        return true
    }

    /// Ends the recording, keeps the meeting in Saved with its transcript, and writes its notes when it can.
    /// Returns the meeting, or `nil` when nothing was said.
    func stop() async -> SavedRecord? {
        guard phase == .recording else { return nil }
        phase = .writing
        clock?.cancel()
        work?.cancel()
        let youRest = microphone.stop()
        let themRest = await system.stop()
        await listen(youRest, themRest)
        closeTracks()
        let id = recordID
        let ended = Date()
        defer { phase = .idle }
        guard !segments.isEmpty else {
            message = "Nothing was heard"
            deleteRecord(id)
            return nil
        }
        do {
            try library.store.writeFile(try MeetingTranscript(segments: segments).data(), id: id, name: .transcript)
            try library.store.update(id: id) { record, now in
                record.setEnded(ended, now: now)
                record.setSpeakers([MeetingTranscript.you, MeetingTranscript.them], now: now)
                record.set(.hasTranscript, .boolean(true), now: now)
            }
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

    private func listen(_ you: [Float], _ them: [Float]) async {
        youHeard = await take(you, speaker: MeetingTranscript.you, label: "You", keep: tracks?.you, from: youHeard)
        themHeard = await take(them, speaker: MeetingTranscript.them, label: "Them", keep: tracks?.them, from: themHeard)
        lines.sort { $0.seconds < $1.seconds }
        segments.sort { $0.start < $1.start }
    }

    /// Keeps and writes down `samples`, which start `begin` seconds into the call. Returns where they end.
    private func take(_ samples: [Float], speaker: SavedSpeaker, label: String, keep track: MeetingAudio.Track?,
                      from begin: TimeInterval) async -> TimeInterval {
        guard !samples.isEmpty else { return begin }
        do {
            try track?.append(samples)
        } catch {
            Log.store.warning("Could not write a piece of a meeting recording.")
        }
        let length = Double(samples.count) / AudioCapture.sampleRate
        guard Self.hasSpeech(samples), let modelFile else { return begin + length }
        do {
            let text = try await engine.transcribe(samples, modelFile: modelFile,
                                                   vocabulary: settings.speechVocabulary.map(\.term))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return begin + length }
            lines.append(Line(speaker: label, seconds: begin, text: text))
            segments.append(.init(speaker: speaker.id, start: Self.milliseconds(begin),
                                  end: Self.milliseconds(begin + length), text: text))
        } catch {
            message = "Some of the call could not be written down"
        }
        return begin + length
    }

    private static func hasSpeech(_ samples: [Float]) -> Bool {
        let energy = samples.reduce(Float(0)) { $0 + $1 * $1 } / Float(max(samples.count, 1))
        return energy.squareRoot() > speechLevel
    }

    private static func milliseconds(_ seconds: TimeInterval) -> Int64 {
        Int64((seconds * millisecondsPerSecond).rounded())
    }

    /// The title of the calendar event that is on now or starts soon, when Calendar access is already given.
    private func calendarTitle(at date: Date) -> String? {
        guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else { return nil }
        let store = YankPermissions.shared.eventStore
        let soon = date.addingTimeInterval(TimeInterval(Self.eventLeadMinutes * 60))
        let events = store.events(matching: store.predicateForEvents(
            withStart: date.addingTimeInterval(-TimeInterval(Self.eventLeadMinutes * 60)), end: soon, calendars: nil
        ))
        let timed = events.filter { !$0.isAllDay && $0.endDate > date && $0.startDate <= soon }
        let closest = timed.min { abs($0.startDate.timeIntervalSince(date)) < abs($1.startDate.timeIntervalSince(date)) }
        return closest?.title.flatMap { $0.isEmpty ? nil : String($0.prefix(SavedRecord.maxNameCharacters)) }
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
