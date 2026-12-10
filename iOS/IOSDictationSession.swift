// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

// The warm session, the keyboard's commands and the Live Activity follow the design of Hex's iOS app
// (https://github.com/anomalyco/hex, MIT, see NOTICE).

import AVFoundation
import Observation

@MainActor
enum IOSMicrophoneOwner: Equatable {
    case dictation, meeting, voiceMemo

    static var current: Self?
}

/// Dictation in the app, kept warm so the keyboard can start it without opening the app each time. The
/// microphone stays on, and the Live Activity says so, until the person stops it or the warm time runs out.
/// The words go to the keyboard or to a computer the person chose.
@MainActor
@Observable
final class IOSDictationSession {
    enum Phase: Equatable {
        case off
        case warm
        case recording
        case writing
    }

    private static let warmSeconds: TimeInterval = 5 * 60
    private static let maxRecordingSeconds: TimeInterval = 5 * 60
    private static let pollInterval: TimeInterval = 0.2
    private static let heartbeatInterval: TimeInterval = 1
    /// A keyboard command older than this was sent for a moment that has passed, so it is not run.
    private static let commandMaxAge: TimeInterval = 5
    private static let tapBufferFrames: AVAudioFrameCount = 4_096

    private(set) var phase: Phase = .off
    private(set) var message: String?

    @ObservationIgnored private let settings: IOSSettings
    @ObservationIgnored private let engine = SpeechEngine(store: IOSSpeechModels.store)
    @ObservationIgnored private let bridge = KeyboardDictationBridge()
    @ObservationIgnored private let capture = IOSPCMCapture()
    @ObservationIgnored private let audio = AVAudioEngine()
    @ObservationIgnored private let activity = IOSMicrophoneActivityController()
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var transcription: Task<Void, Never>?
    @ObservationIgnored private var lastCommandID: UUID?
    /// The last finished job's result, published again with each heartbeat until the keyboard takes it.
    @ObservationIgnored private var finishedJob: (snapshot: DictationSnapshot, until: Date)?
    @ObservationIgnored private var jobID: UUID?
    @ObservationIgnored private var jobDestinationID: String?
    @ObservationIgnored private var recordingStartedAt: Date?
    @ObservationIgnored private var warmUntil = Date.distantPast
    @ObservationIgnored private var lastHeartbeat: TimeInterval = 0
    @ObservationIgnored private var lastTypingTagWindow: UInt64?
    @ObservationIgnored private var interruption: NSObjectProtocol?
    /// Sends text to the computer with this id and returns its name, or nil when it could not be sent.
    @ObservationIgnored var sendToComputer: ((String, String) async -> String?)?
    @ObservationIgnored var typingTagWindowDidChange: (() -> Void)?

    init(settings: IOSSettings) {
        self.settings = settings
    }

    // MARK: Turning the microphone on and off

    /// Turns the microphone on and keeps it on for the warm time. Returns whether it is on.
    @discardableResult
    func warmUp() async -> Bool {
        if phase != .off {
            extendWarmth()
            return true
        }
        message = nil
        guard await AVAudioApplication.requestRecordPermission() else {
            message = "Allow the microphone in Settings to dictate."
            return false
        }
        let transcriber = IOSSpeechTranscriber(engine: engine, fields: settings.syncedFields)
        guard transcriber.isReady else {
            message = transcriber.missingSetupMessage
            return false
        }
        guard IOSMicrophoneOwner.current == nil else {
            message = "The microphone is already in use."
            return false
        }
        IOSMicrophoneOwner.current = .dictation
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
            let format = audio.inputNode.outputFormat(forBus: 0)
            guard capture.prepare(input: format) else { throw CocoaError(.fileReadUnknown) }
            capture.attach(to: audio.inputNode, format: format, frames: Self.tapBufferFrames)
            audio.prepare()
            try audio.start()
        } catch {
            clipStoreLog.error("Could not turn the microphone on for dictation.")
            message = "Yank couldn’t turn the microphone on."
            teardownAudio()
            return false
        }
        interruption = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.shutDown() }
        }
        await MicrophoneCommandBus.shared.register(owner: ObjectIdentifier(self)) { [weak self] _ in
            self?.stopFromActivity()
        }
        do {
            lastCommandID = try bridge.latestCommand()?.id
        } catch {
            clipStoreLog.error("Could not read the last dictation command before turning dictation on.")
        }
        phase = .warm
        extendWarmth()
        timer = Timer.scheduledTimer(withTimeInterval: Self.pollInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        publish()
        showActivity()
        return true
    }

    /// Turns the microphone off and drops the speech model from memory.
    func shutDown() {
        guard phase != .off else { return }
        capture.discard()
        transcription?.cancel()
        transcription = nil
        timer?.invalidate()
        timer = nil
        if let interruption { NotificationCenter.default.removeObserver(interruption) }
        interruption = nil
        teardownAudio()
        phase = .off
        jobID = nil
        jobDestinationID = nil
        finishedJob = nil
        publish()
        activity.end()
        let engine = engine
        let owner = ObjectIdentifier(self)
        Task {
            await engine.unload()
            await MicrophoneCommandBus.shared.clear(owner: owner)
        }
    }

    private func teardownAudio() {
        audio.inputNode.removeTap(onBus: 0)
        audio.stop()
        do {
            try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        } catch {
            clipStoreLog.error("Could not release the audio session after dictation.")
        }
        IOSMicrophoneOwner.current = nil
    }

    // MARK: Recording

    func start(job: UUID, to destination: String?) {
        guard phase == .warm else { return }
        jobID = job
        jobDestinationID = destination
        message = nil
        finishedJob = nil
        recordingStartedAt = Date()
        capture.begin()
        phase = .recording
        publish()
        showActivity()
    }

    /// Stops listening and writes down what was heard.
    func stop() {
        guard phase == .recording, let job = jobID else { return }
        let heard = capture.end()
        phase = .writing
        publish()
        showActivity()
        transcription = Task { [weak self] in await self?.finish(job: job, heard: heard) }
    }

    func cancel() {
        guard phase == .recording || phase == .writing else { return }
        transcription?.cancel()
        transcription = nil
        capture.discard()
        jobID = nil
        jobDestinationID = nil
        finishedJob = nil
        phase = .warm
        extendWarmth()
        publish()
        showActivity()
    }

    private func stopFromActivity() {
        if phase == .recording { stop() } else { shutDown() }
    }

    private func finish(job: UUID, heard: [Float]) async {
        let fields = settings.syncedFields
        let transcriber = IOSSpeechTranscriber(engine: engine, fields: fields)
        var result: DictationSnapshot
        var usedFallback = false
        do throws(SpeechError) {
            let spoken = try await transcriber.transcribe(heard) { usedFallback = true }
            let text = IOSDictationCleanup.clean(
                spoken.text, replacements: fields.replacements ?? [],
                english: SpokenLanguage.isEnglish(hint: transcriber.language, text: spoken.text)
            )
            guard !text.isEmpty else { throw SpeechError.tooShort }
            guard !Task.isCancelled, phase == .writing, jobID == job else { return }
            result = await deliver(text, job: job, at: Date().timeIntervalSince1970)
        } catch {
            result = DictationSnapshot(state: .ready, jobID: job, resultID: nil, text: nil, message: error.message,
                                       startedAt: nil, updatedAt: Date().timeIntervalSince1970)
        }
        guard !Task.isCancelled, phase == .writing, jobID == job else { return }
        if usedFallback {
            let notice = IOSSpeechTranscriber.fallbackNotice
            result.message = result.message.map { "\(notice) · \($0)" } ?? notice
        }
        result.updatedAt = Date().timeIntervalSince1970
        transcription = nil
        jobID = nil
        jobDestinationID = nil
        phase = .warm
        extendWarmth()
        message = result.message
        finishedJob = (result, Date().addingTimeInterval(DictationSnapshot.resultLifetime))
        publish(result)
        showActivity()
    }

    /// Puts the words where the person chose: back to the keyboard, or to a computer.
    private func deliver(_ text: String, job: UUID, at now: TimeInterval) async -> DictationSnapshot {
        if let computer = jobDestinationID {
            guard let send = sendToComputer, let name = await send(text, computer) else {
                return DictationSnapshot(state: .ready, jobID: job, resultID: nil, text: nil,
                                         message: "Yank couldn’t reach that computer.", startedAt: nil, updatedAt: now)
            }
            return DictationSnapshot(state: .ready, jobID: job, resultID: nil, text: nil,
                                     message: "Sent to \(name)", startedAt: nil, updatedAt: now)
        }
        return DictationSnapshot(state: .ready, jobID: job, resultID: UUID(), text: text, message: nil,
                                 startedAt: nil, updatedAt: now)
    }

    // MARK: Polling

    private func tick() {
        let now = Date()
        let typingTagWindow = TypedTextLANWire.window(at: now)
        if let lastTypingTagWindow, lastTypingTagWindow != typingTagWindow { typingTagWindowDidChange?() }
        lastTypingTagWindow = typingTagWindow
        do {
            if let command = try bridge.latestCommand(), command.id != lastCommandID {
                lastCommandID = command.id
                if now.timeIntervalSince1970 - command.sentAt <= Self.commandMaxAge { handle(command) }
            }
        } catch {
            clipStoreLog.error("Could not read a dictation command from the keyboard.")
        }
        if phase == .recording, let started = recordingStartedAt,
           now.timeIntervalSince(started) >= Self.maxRecordingSeconds {
            stop()
        }
        if phase == .warm, now >= warmUntil {
            shutDown()
            return
        }
        let sinceLast = now.timeIntervalSince1970 - lastHeartbeat
        if phase == .recording || sinceLast >= Self.heartbeatInterval { publish() }
    }

    private func handle(_ command: DictationCommand) {
        switch command.kind {
        case .start: start(job: command.jobID, to: bridge.destinationID)
        case .stop:
            if command.jobID == jobID { stop() }
        case .cancel:
            if command.jobID == jobID { cancel() }
        }
    }

    private func extendWarmth() {
        warmUntil = Date().addingTimeInterval(Self.warmSeconds)
    }

    // MARK: Publishing

    private var currentState: DictationState {
        switch phase {
        case .off: .offline
        case .warm: .ready
        case .recording: .recording
        case .writing: .transcribing
        }
    }

    private func publish(_ snapshot: DictationSnapshot? = nil) {
        let now = Date().timeIntervalSince1970
        lastHeartbeat = now
        let next = snapshot ?? heldResult(at: now) ?? DictationSnapshot(
            state: currentState, jobID: jobID, resultID: nil, text: nil, message: nil,
            startedAt: recordingStartedAt?.timeIntervalSince1970, updatedAt: now,
            level: phase == .recording ? capture.level : nil
        )
        do {
            try bridge.publish(next)
        } catch {
            clipStoreLog.error("Could not publish the dictation state to the keyboard.")
        }
    }

    /// The finished job's result, until the keyboard has taken it or its lifetime has passed.
    private func heldResult(at now: TimeInterval) -> DictationSnapshot? {
        guard phase == .warm, let held = finishedJob, Date(timeIntervalSince1970: now) < held.until else {
            finishedJob = nil
            return nil
        }
        if let resultID = held.snapshot.resultID, resultID == bridge.consumedResultID {
            finishedJob = nil
            return nil
        }
        var again = held.snapshot
        again.updatedAt = now
        return again
    }

    private func showActivity() {
        let stage: MicrophoneActivityAttributes.Stage = switch phase {
        case .recording: .listening
        case .writing: .writing
        default: .ready
        }
        activity.show(.dictation, state: MicrophoneActivityAttributes.ContentState(
            stage: stage, startedAt: recordingStartedAt ?? Date(), destination: destinationName
        ))
    }

    private var destinationName: String? {
        guard let id = jobID == nil ? bridge.destinationID : jobDestinationID else { return nil }
        do {
            return try bridge.destinations().first { $0.id == id }?.name
        } catch {
            clipStoreLog.error("Could not read the computers offered for dictation.")
            return nil
        }
    }
}
