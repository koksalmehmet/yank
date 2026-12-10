// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation
import IOKit.pwr_mgt

/// Keeps the Mac awake while a coding agent runs, or while one command the person picked runs, and says when
/// the run ends or goes quiet. Watching starts when the person asks; the Mac is held awake from the first
/// program that shows up until the last one is gone.
@MainActor
final class AgentKeepAwake {
    struct Agent {
        /// The program's file name, lowercase.
        let program: String
        let title: String
    }

    struct Session {
        var agents: [String]
        let startedAt: Date
        /// What the agent was asked to do, shortened, when its command line says so.
        let task: String?
        /// The name of the folder the agent works in.
        let folder: String?
    }

    enum Event {
        case finished(Session, endedAt: Date)
        case stalled(Session)
        /// Nothing to watch started in time, so nothing was held awake.
        case noAgent
    }

    /// What to watch: the coding agents, or one running command.
    enum Target {
        case agents
        case command(pid: pid_t)
    }

    static let agents = [
        Agent(program: "claude", title: "Claude Code"), Agent(program: "codex", title: "Codex"),
        Agent(program: "gemini", title: "Gemini CLI"), Agent(program: "grok", title: "Grok"),
        Agent(program: "aider", title: "Aider"), Agent(program: "cursor-agent", title: "Cursor Agent")
    ]

    /// How many of the running programs are coding agents.
    static func sessionCount(in running: [ProcessList.Entry]) -> Int {
        running.filter { entry in agents.contains { ProcessList.isProgram(entry, named: $0.program) } }.count
    }

    private static let nameFlag = "--name"
    private static let maxTaskCharacters = 40
    private static let pollInterval = Duration.seconds(5)
    /// How long to wait for an agent to start before giving up.
    private static let startGrace: TimeInterval = 120
    /// Less than this share of one processor for the whole window counts as quiet.
    private static let quietShare = 0.01
    private static let stallWindow: TimeInterval = 600
    private static let nanosecondsPerSecond = 1_000_000_000.0

    private let target: Target
    private let onEvent: @MainActor (Event) -> Void
    private var task: Task<Void, Never>?
    private var assertion: IOPMAssertionID?
    private var session: Session?
    private var windowStart = Date()
    private var windowCPU: UInt64 = 0
    private var windowPIDs: Set<pid_t> = []
    private var output: [pid_t: [ProcessList.Output]] = [:]
    private var reportedStall = false

    init(target: Target = .agents, onEvent: @escaping @MainActor (Event) -> Void) {
        self.target = target
        self.onEvent = onEvent
    }

    isolated deinit {
        task?.cancel()
        releaseAssertion()
    }

    var isWatching: Bool { task != nil }

    func start() {
        guard task == nil else { return }
        let begun = Date()
        task = Task { [weak self] in
            while !Task.isCancelled {
                let running = await Task.detached(priority: .utility) { ProcessList.running() }.value
                guard !Task.isCancelled, let self else { return }
                if !self.poll(running, watchingSince: begun) { return }
                do { try await Task.sleep(for: Self.pollInterval) } catch { return }
            }
        }
    }

    /// Stops watching without saying anything.
    func stop() {
        task?.cancel()
        task = nil
        session = nil
        reportedStall = false
        releaseAssertion()
    }

    /// Returns `false` when watching is over.
    /// A picked command is already running, so a missing one has ended; agents are given time to start.
    private var isCommand: Bool {
        if case .command = target { return true }
        return false
    }

    private func poll(_ running: [ProcessList.Entry], watchingSince begun: Date) -> Bool {
        let found = watched(in: running)
        let now = Date()
        guard !found.isEmpty else {
            if let session {
                finish(session, endedAt: now)
            } else if isCommand || now.timeIntervalSince(begun) >= Self.startGrace {
                stop()
                onEvent(.noAgent)
            } else {
                return true
            }
            return false
        }
        let titles = Array(Set(found.map(\.title))).sorted()
        if session == nil {
            guard holdAwake() else {
                stop()
                onEvent(.noAgent)
                return false
            }
            let entries = found.map(\.entry)
            session = Session(agents: titles, startedAt: now, task: task(among: entries),
                              folder: entries.lazy.compactMap { ProcessList.workingFolder(of: $0.pid) }.first)
            resetWindow(entries, at: now)
        } else {
            session?.agents = titles
            watchForQuiet(found.map(\.entry), at: now)
        }
        return true
    }

    /// What the first agent that says what it works on was asked to do. A picked command has no task.
    private func task(among entries: [ProcessList.Entry]) -> String? {
        guard case .agents = target else { return nil }
        return entries.lazy.compactMap(Self.taskName).first
    }

    /// The name an agent was given with `--name`, or else the first line of its prompt, which is the last word of
    /// its command line that holds a space. Cut to fit a notice.
    private static func taskName(of entry: ProcessList.Entry) -> String? {
        let words = entry.arguments
        let given = words.firstIndex(of: nameFlag).flatMap { words.indices.contains($0 + 1) ? words[$0 + 1] : nil }
        let prompt = words.dropFirst().last { $0.contains(" ") && !$0.hasPrefix("-") }
        guard let text = given ?? prompt,
              let line = text.split(whereSeparator: \.isNewline).first?.trimmingCharacters(in: .whitespaces),
              !line.isEmpty else { return nil }
        return String(line.prefix(maxTaskCharacters))
    }

    /// The running programs being watched, each with the name to show for it.
    private func watched(in running: [ProcessList.Entry]) -> [(entry: ProcessList.Entry, title: String)] {
        switch target {
        case .agents:
            return running.compactMap { entry in
                Self.agents.first { ProcessList.isProgram(entry, named: $0.program) }.map { (entry, $0.title) }
            }
        case let .command(pid):
            return running.filter { $0.pid == pid }.map { ($0, $0.name) }
        }
    }

    private func watchForQuiet(_ entries: [ProcessList.Entry], at now: Date) {
        guard let session else { return }
        let pids = Set(entries.map(\.pid))
        guard pids == windowPIDs else {
            resetWindow(entries, at: now)
            return
        }
        let activity = outputFiles(entries)
        if activity != output {
            reportedStall = false
            resetWindow(entries, at: now, output: activity)
            return
        }
        let elapsed = now.timeIntervalSince(windowStart)
        guard elapsed >= Self.stallWindow else { return }
        let used = entries.reduce(UInt64(0)) { $0 &+ $1.cpuNanoseconds }
        let share = used < windowCPU ? Self.quietShare : Double(used - windowCPU) / (elapsed * Self.nanosecondsPerSecond)
        if share < Self.quietShare, !reportedStall {
            reportedStall = true
            onEvent(.stalled(session))
        } else if share >= Self.quietShare {
            reportedStall = false
        }
        resetWindow(entries, at: now, output: activity)
    }

    private func resetWindow(_ entries: [ProcessList.Entry], at now: Date, output: [pid_t: [ProcessList.Output]]? = nil) {
        windowStart = now
        windowPIDs = Set(entries.map(\.pid))
        windowCPU = entries.reduce(UInt64(0)) { $0 &+ $1.cpuNanoseconds }
        self.output = output ?? outputFiles(entries)
    }

    private func outputFiles(_ entries: [ProcessList.Entry]) -> [pid_t: [ProcessList.Output]] {
        Dictionary(entries.map {
            ($0.pid, ProcessList.outputFiles(of: $0.pid, includingAgentLogs: !isCommand))
        }, uniquingKeysWith: { first, _ in first })
    }

    private func finish(_ finished: Session, endedAt: Date) {
        stop()
        onEvent(.finished(finished, endedAt: endedAt))
    }

    private func holdAwake() -> Bool {
        guard assertion == nil else { return true }
        var created = IOPMAssertionID()
        let status = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleSystemSleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
            "Yank: Keep awake while work runs" as CFString, &created
        )
        guard status == kIOReturnSuccess else {
            Log.app.warning("Could not keep the Mac awake for a run.")
            return false
        }
        assertion = created
        return true
    }

    private func releaseAssertion() {
        guard let assertion else { return }
        if IOPMAssertionRelease(assertion) != kIOReturnSuccess {
            Log.app.warning("Could not release the agent keep-awake assertion.")
        }
        self.assertion = nil
    }
}
