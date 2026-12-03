// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Darwin
import Foundation

enum YankToolRunner {
    static let timeout = Duration.seconds(30)
    private static let outputLimit = 1_000_000
    private static let readBufferSize = 16_384
    private static let killGraceDelay: TimeInterval = 0.2
    private static let ioQueue = DispatchQueue(
        label: "com.thepatientzero.yank.tool.io",
        qos: .userInitiated
    )

    static func run(_ tool: YankLoadedTool, inputs: [String: YankToolValue]) async throws -> YankToolOutput {
        try await run(
            manifest: tool.manifest, source: tool.source, directory: tool.directory, inputs: inputs
        )
    }

    static func run(
        draft: YankToolDraft, inputs: [String: YankToolValue]
    ) async throws -> YankToolOutput {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appending(path: "YankTool-\(UUID().uuidString)", directoryHint: .isDirectory)
        let folder = root.appending(path: draft.manifest.id, directoryHint: .isDirectory)
        do {
            try manager.createDirectory(
                at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
            )
            try draft.manifestData.write(to: folder.appending(path: "tool.json"))
            try Data(draft.source.utf8).write(to: folder.appending(path: draft.manifest.entry.file))
        } catch {
            remove(root)
            Log.app.error("Could not prepare a tool to try: \(error.localizedDescription, privacy: .private)")
            throw YankPlanError("Could not prepare the tool.")
        }
        do {
            let output = try await run(
                manifest: draft.manifest, source: draft.source,
                directory: folder, inputs: inputs
            )
            remove(root)
            return output
        } catch {
            remove(root)
            throw error
        }
    }

    private static func stageSnapshot(source: String, fileName: String) throws -> (root: URL, entry: URL) {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appending(
            path: "YankToolRun-\(UUID().uuidString)", directoryHint: .isDirectory
        )
        let entry = root.appending(path: fileName, directoryHint: .notDirectory)
        do {
            try manager.createDirectory(
                at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
            )
            try Data(source.utf8).write(to: entry, options: .atomic)
            try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: entry.path)
            return (root, entry)
        } catch {
            remove(root)
            Log.app.error("Could not stage a tool snapshot: \(error.localizedDescription, privacy: .private)")
            throw YankPlanError("Could not prepare the tool.")
        }
    }

    private static func run(
        manifest: YankToolManifest, source: String, directory: URL, inputs: [String: YankToolValue]
    ) async throws -> YankToolOutput {
        try Task.checkCancellation()
        if manifest.entry.kind == .javascript {
            return try await YankToolJavaScript.run(source: source, touches: manifest.touches, inputs: inputs)
        }
        return try await runProcess(manifest: manifest, source: source, directory: directory, inputs: inputs)
    }

    private static func runProcess(
        manifest: YankToolManifest, source: String, directory: URL, inputs: [String: YankToolValue]
    ) async throws -> YankToolOutput {
        try Task.checkCancellation()
        let staged: (root: URL, entry: URL)?
        if manifest.entry.kind == .shell || manifest.entry.kind == .applescript {
            staged = try stageSnapshot(source: source, fileName: manifest.entry.file)
        } else {
            staged = nil
        }
        defer { if let staged { remove(staged.root) } }
        let entry = staged?.entry ?? directory.appending(path: manifest.entry.file, directoryHint: .notDirectory)
        let invocation = try YankToolInvocation.make(
            kind: manifest.entry.kind, source: source, entry: entry, inputs: inputs
        )
        let process = Process()
        process.executableURL = invocation.executable
        process.arguments = invocation.arguments
        process.environment = invocation.environment
        process.currentDirectoryURL = directory
        let input = Pipe()
        let output = Pipe()
        let errors = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors

        let stdout = ByteBuffer(limit: outputLimit)
        let stderr = ByteBuffer(limit: outputLimit)
        let exit = ExitBox()
        let stdoutDone = SignalBox()
        let stderrDone = SignalBox()
        let stdinError = ErrorBox()

        process.terminationHandler = { process in
            exit.finish(status: process.terminationStatus)
        }

        do {
            try Task.checkCancellation()
            try process.run()
        } catch is CancellationError {
            closeQuietly(input.fileHandleForWriting)
            closeQuietly(output.fileHandleForReading)
            closeQuietly(errors.fileHandleForReading)
            throw CancellationError()
        } catch {
            closeQuietly(input.fileHandleForWriting)
            closeQuietly(output.fileHandleForReading)
            closeQuietly(errors.fileHandleForReading)
            Log.app.error("Could not start a tool: \(error.localizedDescription, privacy: .private)")
            throw YankPlanError("Could not run the tool.")
        }

        let stdoutSource = startReader(handle: output.fileHandleForReading, into: stdout, done: stdoutDone)
        let stderrSource = startReader(handle: errors.fileHandleForReading, into: stderr, done: stderrDone)
        let stdinSource = startWriter(
            handle: input.fileHandleForWriting,
            data: invocation.standardInput,
            errorBox: stdinError
        )
        let controller = ProcessController(
            process: process,
            stdinSource: stdinSource,
            stdoutSource: stdoutSource,
            stderrSource: stderrSource,
            killGraceDelay: killGraceDelay,
            queue: ioQueue
        )

        let timedOut = Flag()
        let timer = Task {
            do {
                try await Task.sleep(for: timeout)
            } catch is CancellationError {
                return
            } catch {
                Log.app.debug("Could not time a tool.")
                return
            }
            timedOut.set()
            controller.stop()
        }

        let status = await withTaskCancellationHandler {
            let exitStatus = await exit.wait()
            await stdoutDone.wait()
            await stderrDone.wait()
            return exitStatus
        } onCancel: {
            controller.stop()
        }

        timer.cancel()
        controller.cancelStdin()

        try Task.checkCancellation()
        if timedOut.get() { throw YankPlanError("The tool took too long.") }
        if let writeErrno = stdinError.get() {
            Log.app.error("Could not pass input to a tool: errno \(writeErrno, privacy: .public)")
            throw YankPlanError("Could not pass input to the tool.")
        }
        if stdout.overflowed || stderr.overflowed { throw YankPlanError("The tool returned too much text.") }
        guard status == 0 else {
            let note = String(data: stderr.contents(), encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            Log.app.error("A tool stopped with status \(status, privacy: .public): \(note, privacy: .private)")
            let shown = note.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
            throw YankPlanError(shown.isEmpty ? "The tool stopped with status \(status)." : String(shown.prefix(240)))
        }
        return try YankToolOutput.parse(stdout.contents())
    }

    private static func startReader(
        handle: FileHandle,
        into buffer: ByteBuffer,
        done: SignalBox
    ) -> any DispatchSourceRead {
        let fd = handle.fileDescriptor
        setNonBlocking(fd)
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: ioQueue)
        source.setEventHandler {
            var chunk = [UInt8](repeating: 0, count: readBufferSize)
            while true {
                let count = Darwin.read(fd, &chunk, chunk.count)
                if count > 0 {
                    buffer.append(Data(chunk.prefix(count)))
                } else if count == 0 {
                    source.cancel()
                    return
                } else if errno == EINTR {
                    continue
                } else if errno == EAGAIN || errno == EWOULDBLOCK {
                    return
                } else {
                    source.cancel()
                    return
                }
            }
        }
        source.setCancelHandler {
            closeQuietly(handle)
            done.finish()
        }
        source.resume()
        return source
    }

    private static func startWriter(
        handle: FileHandle,
        data: Data,
        errorBox: ErrorBox
    ) -> (any DispatchSourceWrite)? {
        let fd = handle.fileDescriptor
        _ = fcntl(fd, F_SETNOSIGPIPE, 1)
        if data.isEmpty {
            closeQuietly(handle)
            return nil
        }
        setNonBlocking(fd)
        let source = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: ioQueue)
        var offset = 0
        source.setEventHandler {
            let total = data.count
            while offset < total {
                let written = data.withUnsafeBytes { raw -> Int in
                    guard let base = raw.baseAddress else { return 0 }
                    return Darwin.write(fd, base.advanced(by: offset), total - offset)
                }
                if written > 0 {
                    offset += written
                } else if written == -1 && errno == EINTR {
                    continue
                } else if written == -1 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                    return
                } else {
                    if errno != EPIPE {
                        errorBox.set(errno)
                    }
                    source.cancel()
                    return
                }
            }
            source.cancel()
        }
        source.setCancelHandler {
            closeQuietly(handle)
        }
        source.resume()
        return source
    }

    private static func setNonBlocking(_ fd: Int32) {
        let flags = fcntl(fd, F_GETFL)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
    }

    private static func closeQuietly(_ handle: FileHandle) {
        do {
            try handle.close()
        } catch {
            Log.app.debug("Could not close a tool pipe: \(error.localizedDescription, privacy: .public)")
        }
    }

    private static func remove(_ url: URL) {
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            Log.app.error("Could not remove a temporary tool: \(error.localizedDescription, privacy: .private)")
        }
    }
}

private final class ProcessController: @unchecked Sendable {
    private let lock = NSLock()
    private let process: Process
    private let stdinSource: (any DispatchSourceWrite)?
    private let stdoutSource: any DispatchSourceRead
    private let stderrSource: any DispatchSourceRead
    private let killGraceDelay: TimeInterval
    private let queue: DispatchQueue
    private var stopped = false

    init(
        process: Process,
        stdinSource: (any DispatchSourceWrite)?,
        stdoutSource: any DispatchSourceRead,
        stderrSource: any DispatchSourceRead,
        killGraceDelay: TimeInterval,
        queue: DispatchQueue
    ) {
        self.process = process
        self.stdinSource = stdinSource
        self.stdoutSource = stdoutSource
        self.stderrSource = stderrSource
        self.killGraceDelay = killGraceDelay
        self.queue = queue
    }

    func cancelStdin() {
        stdinSource?.cancel()
    }

    func stop() {
        lock.lock()
        let alreadyStopped = stopped
        stopped = true
        lock.unlock()
        guard !alreadyStopped else { return }

        stdinSource?.cancel()
        stdoutSource.cancel()
        stderrSource.cancel()

        guard process.isRunning else { return }
        let pid = process.processIdentifier
        process.terminate()
        queue.asyncAfter(deadline: .now() + killGraceDelay) { [process] in
            if process.isRunning, pid > 0 {
                _ = Darwin.kill(pid, SIGKILL)
            }
        }
    }
}

private final class SignalBox: @unchecked Sendable {
    private let lock = NSLock()
    private var completed = false
    private var waiter: CheckedContinuation<Void, Never>?

    func finish() {
        lock.lock()
        guard !completed else {
            lock.unlock()
            return
        }
        completed = true
        let waiter = waiter
        self.waiter = nil
        lock.unlock()
        waiter?.resume()
    }

    func wait() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if completed {
                lock.unlock()
                continuation.resume()
            } else {
                waiter = continuation
                lock.unlock()
            }
        }
    }
}

private final class ErrorBox: @unchecked Sendable {
    private let lock = NSLock()
    private var code: Int32?

    func set(_ value: Int32) {
        lock.lock()
        if code == nil { code = value }
        lock.unlock()
    }

    func get() -> Int32? {
        lock.lock()
        defer { lock.unlock() }
        return code
    }
}

private final class ByteBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private let limit: Int
    private(set) var overflowed = false

    init(limit: Int) { self.limit = limit }

    func append(_ chunk: Data) {
        lock.lock()
        defer { lock.unlock() }
        guard !overflowed else { return }
        if data.count + chunk.count > limit {
            overflowed = true
            return
        }
        data.append(chunk)
    }

    func contents() -> Data {
        lock.lock()
        defer { lock.unlock() }
        return data
    }
}

private final class ExitBox: @unchecked Sendable {
    private let lock = NSLock()
    private var status: Int32?
    private var waiter: CheckedContinuation<Int32, Never>?

    func finish(status: Int32) {
        lock.lock()
        self.status = status
        let waiter = waiter
        self.waiter = nil
        lock.unlock()
        waiter?.resume(returning: status)
    }

    func wait() async -> Int32 {
        await withCheckedContinuation { continuation in
            lock.lock()
            if let status {
                lock.unlock()
                continuation.resume(returning: status)
            } else {
                waiter = continuation
                lock.unlock()
            }
        }
    }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    func set() {
        lock.lock()
        value = true
        lock.unlock()
    }

    func get() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}
