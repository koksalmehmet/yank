// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

/// The keyboard's side of dictation. The keyboard never listens and never makes a network request: it asks the
/// app's warm session over the App Group to start and stop, and inserts the text the session hands back.
@MainActor
final class KeyboardDictationClient {
    enum Status: Equatable {
        case idle
        /// The mic key needs Full Access first.
        case needsFullAccess
        /// The app's session is not running; the app was asked to open.
        case openingApp
        case starting
        case listening
        case writing
        case message(String)
    }

    private static let pollInterval: TimeInterval = 0.15
    private static let startTimeout: TimeInterval = 4
    private static let messageSeconds: TimeInterval = 4
    /// How long the keyboard waits for the app to come up before it stops saying it is opening.
    private static let openingTimeout: TimeInterval = 10
    private static let appURL = URL(string: "yank://dictate")

    private let bridge = KeyboardDictationBridge()
    private var timer: Timer?
    private var job: UUID?
    private var jobStartedAt: TimeInterval = 0
    private var messageUntil: TimeInterval = 0
    private var openingUntil: TimeInterval = 0

    private(set) var status: Status = .idle {
        didSet { if status != oldValue { onChange(status) } }
    }

    var hasFullAccess: () -> Bool = { false }
    var onChange: (Status) -> Void = { _ in }
    /// Called with the microphone's level, 0 to 1, as the app's session reports it while recording.
    var onLevel: (Float) -> Void = { _ in }
    var insert: (String) -> Void = { _ in }
    var openApp: (URL) -> Void = { _ in }

    /// Where the words go, as the bar names it: the phone itself, or a computer the person chose.
    var destinations: [DictationDestination] {
        do {
            return try bridge.destinations()
        } catch {
            return []
        }
    }

    var destinationID: String? {
        get { bridge.destinationID }
        set { bridge.destinationID = newValue }
    }

    var isActive: Bool {
        switch status {
        case .starting, .listening, .writing: true
        default: false
        }
    }

    func reportFullAccess() {
        bridge.recordFullAccess(hasFullAccess())
    }

    /// The mic key: starts listening, or stops when it already is.
    func toggle() {
        let now = Date().timeIntervalSince1970
        switch status {
        case .listening:
            stop()
        case .starting, .writing:
            break
        default:
            guard hasFullAccess() else {
                status = .needsFullAccess
                return
            }
            let snapshot = currentSnapshot()
            guard snapshot.isAlive(at: now), snapshot.state == .ready else {
                if let url = Self.appURL { openApp(url) }
                openingUntil = now + Self.openingTimeout
                status = .openingApp
                startPolling()
                return
            }
            let next = UUID()
            send(.start, job: next)
            job = next
            jobStartedAt = now
            status = .starting
            startPolling()
        }
    }

    func stop() {
        guard let job, status == .listening || status == .starting else { return }
        send(.stop, job: job)
        status = .writing
    }

    func cancel() {
        guard let job, isActive else { return }
        send(.cancel, job: job)
        self.job = nil
        status = .idle
        stopPolling()
    }

    func dismissNotice() {
        if !isActive { status = .idle }
    }

    func pause() {
        stopPolling()
    }

    func resume() {
        if isActive || status == .openingApp { startPolling() }
    }

    private func currentSnapshot() -> DictationSnapshot {
        do {
            return try bridge.snapshot()
        } catch {
            return .offline
        }
    }

    private func send(_ kind: DictationCommandKind, job: UUID) {
        do {
            try bridge.send(kind, jobID: job)
        } catch {
            status = .message("Yank couldn’t reach dictation.")
        }
    }

    private func startPolling() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: Self.pollInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
    }

    private func stopPolling() {
        timer?.invalidate()
        timer = nil
    }

    private func poll() {
        let now = Date().timeIntervalSince1970
        if case .message = status, now >= messageUntil {
            status = .idle
        }
        if status == .openingApp {
            let snapshot = currentSnapshot()
            if snapshot.isAlive(at: now), snapshot.state == .ready {
                status = .idle
            } else if now >= openingUntil {
                finish(with: "Yank didn’t open. Open Yank, then try again.")
                return
            }
        }
        guard isActive, let job else {
            if !isActive, status != .openingApp { stopPolling() }
            return
        }
        let snapshot = currentSnapshot()
        guard snapshot.isAlive(at: now) else {
            finish(with: "Dictation stopped. Open Yank to turn it on.")
            return
        }
        if snapshot.jobID == job {
            switch snapshot.state {
            case .recording:
                if status == .starting { status = .listening }
                onLevel(snapshot.level ?? 0)
            case .transcribing: status = .writing
            default: break
            }
        }
        if snapshot.jobID == job, snapshot.state == .ready {
            if snapshot.hasResult(at: now), let id = snapshot.resultID, let text = snapshot.text,
               id != bridge.consumedResultID {
                bridge.consumedResultID = id
                insert(text)
                finish(with: nil)
            } else {
                finish(with: snapshot.message ?? "Nothing was said.")
            }
        } else if status == .writing, snapshot.state == .ready {
            finish(with: "Yank lost that one. Try again.")
        } else if status == .starting, now - jobStartedAt > Self.startTimeout {
            send(.cancel, job: job)
            finish(with: "Yank didn’t answer. Open Yank and try again.")
        }
    }

    private func finish(with message: String?) {
        job = nil
        stopPolling()
        if let message {
            messageUntil = Date().timeIntervalSince1970 + Self.messageSeconds
            status = .message(message)
            startPolling()
        } else {
            status = .idle
        }
    }
}
