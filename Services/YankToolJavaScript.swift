// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Darwin
import Foundation
import JavaScriptCore

enum YankToolJavaScript {
    static let workerArgument = "--yank-js-tool-worker"
    static let timeout = Duration.seconds(30)
    private static let killGraceDelay: TimeInterval = 0.2
    fileprivate static let networkTimeout: TimeInterval = 15
    private static let byteLimit = 1_000_000
    private static let workerOutputLimit = 2_000_000
    private static let workerInputLimit = 4_000_000
    private static let workerErrorLimit = 64_000
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = networkTimeout
        configuration.timeoutIntervalForResource = networkTimeout
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: configuration, delegate: YankToolFetchGuard(), delegateQueue: nil)
    }()

    static func run(
        source: String, touches: [String], inputs: [String: YankToolValue], timeout: Duration = Self.timeout
    ) async throws -> YankToolOutput {
        try Task.checkCancellation()
        guard let executable = Bundle.main.executableURL else {
            throw YankPlanError("Could not start JavaScript.")
        }
        let payload: Data
        do {
            payload = try JSONEncoder().encode(WorkerRequest(source: source, touches: touches, inputs: inputs))
        } catch {
            Log.app.error("Could not encode JavaScript tool input: \(error.localizedDescription, privacy: .private)")
            throw YankPlanError("Could not pass input to the tool.")
        }
        let process = Process()
        process.executableURL = executable
        process.arguments = [workerArgument]
        var environment: [String: String] = [:]
        let base = ProcessInfo.processInfo.environment
        for key in ["PATH", "HOME", "TMPDIR", "CFFIXED_USER_HOME", "LANG", "LC_ALL", "USER", "LOGNAME"] {
            if let value = base[key] { environment[key] = value }
        }
        process.environment = environment
        let input = Pipe()
        let output = Pipe()
        let errors = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
        let stdout = JSByteBuffer(limit: workerOutputLimit)
        let stderr = JSByteBuffer(limit: workerErrorLimit)
        let exitBox = JSExitBox()
        collect(output.fileHandleForReading, into: stdout)
        collect(errors.fileHandleForReading, into: stderr)
        process.terminationHandler = { process in
            exitBox.finish(status: process.terminationStatus)
        }
        do {
            try process.run()
        } catch {
            Log.app.error("Could not start JavaScript worker: \(error.localizedDescription, privacy: .private)")
            throw YankPlanError("Could not start JavaScript.")
        }
        do {
            try input.fileHandleForWriting.write(contentsOf: payload)
            try input.fileHandleForWriting.close()
        } catch {
            stop(process)
            Log.app.error("Could not pass input to JavaScript worker: \(error.localizedDescription, privacy: .private)")
            throw YankPlanError("Could not pass input to the tool.")
        }
        let timedOut = JSFlag()
        let timer = Task {
            do {
                try await Task.sleep(for: timeout)
            } catch is CancellationError {
                return
            } catch {
                Log.app.debug("Could not time a JavaScript tool.")
                return
            }
            timedOut.set()
            stop(process)
        }
        let status = await withTaskCancellationHandler {
            await exitBox.wait()
        } onCancel: {
            stop(process)
        }
        timer.cancel()
        finish(output.fileHandleForReading, into: stdout)
        finish(errors.fileHandleForReading, into: stderr)
        try Task.checkCancellation()
        if timedOut.get() {
            Log.app.error("A JavaScript tool took too long and its worker was terminated.")
            throw YankPlanError("The tool took too long.")
        }
        if stdout.overflowed { throw YankPlanError("The tool returned too much text.") }
        if let response = try? JSONDecoder().decode(WorkerResponse.self, from: stdout.contents()) {
            if let result = response.output { return result.output }
            if let message = response.error { throw YankPlanError(message) }
        }
        if status != 0 {
            throw YankPlanError("The script failed.")
        }
        throw YankPlanError("The tool’s output could not be read.")
    }

    static func runWorkerMain() -> Never {
        do {
            let data = try readStandardInput(limit: workerInputLimit)
            let request = try JSONDecoder().decode(WorkerRequest.self, from: data)
            let output = try evaluate(source: request.source, touches: request.touches, inputs: request.toolInputs)
            writeWorkerResponse(WorkerResponse(output: .init(output), error: nil))
            Darwin.exit(0)
        } catch {
            let message = (error as? LocalizedError)?.errorDescription ?? "The script failed."
            writeWorkerResponse(WorkerResponse(output: nil, error: message))
            Darwin.exit(1)
        }
    }

    private static func readStandardInput(limit: Int) throws -> Data {
        let handle = FileHandle.standardInput
        var data = Data()
        while true {
            let chunk = handle.availableData
            if chunk.isEmpty { break }
            guard data.count + chunk.count <= limit else {
                throw YankPlanError("The tool input is too long.")
            }
            data.append(chunk)
        }
        return data
    }

    private static func writeWorkerResponse(_ response: WorkerResponse) {
        guard let encoded = try? JSONEncoder().encode(response) else { return }
        do {
            try FileHandle.standardOutput.write(contentsOf: encoded)
        } catch {
            // Worker exits immediately; parent detects empty output.
        }
    }

    private static func stop(_ process: Process) {
        guard process.isRunning else { return }
        let pid = process.processIdentifier
        process.terminate()
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + killGraceDelay) {
            if process.isRunning && pid > 0 {
                _ = kill(pid, SIGKILL)
            }
        }
    }

    private static func collect(_ handle: FileHandle, into buffer: JSByteBuffer) {
        handle.readabilityHandler = { handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            buffer.append(chunk)
        }
    }

    private static func finish(_ handle: FileHandle, into buffer: JSByteBuffer) {
        handle.readabilityHandler = nil
        let rest = handle.readDataToEndOfFile()
        if !rest.isEmpty { buffer.append(rest) }
    }

    private static func evaluate(source: String, touches: [String], inputs: [String: YankToolValue]) throws -> YankToolOutput {
        guard let context = JSContext() else { throw YankPlanError("Could not start JavaScript.") }
        let bridge = YankToolJSBridge(touches: Set(touches), session: session, byteLimit: byteLimit)
        bridge.context = context
        context.setObject(bridge, forKeyedSubscript: "yank" as NSString)
        guard let input = JSValue(newObjectIn: context) else {
            throw YankPlanError("Could not pass input to the tool.")
        }
        for (key, value) in inputs {
            switch value {
            case let .text(text):
                input.setObject(text, forKeyedSubscript: key as NSString)
            case let .number(number):
                input.setObject(number, forKeyedSubscript: key as NSString)
            case let .files(files):
                input.setObject(files, forKeyedSubscript: key as NSString)
            }
        }
        context.setObject(input, forKeyedSubscript: "yankInput" as NSString)
        // The source is a function body, so a return reaches Yank.
        let value = context.evaluateScript("(function(input){\"use strict\";\n\(source)\n})(yankInput)")
        if let exception = context.exception {
            throw YankPlanError(message(from: exception))
        }
        if value == nil || value?.isUndefined == true || value?.isNull == true {
            return YankToolOutput()
        }
        if value?.isString == true, let text = value?.toString() {
            guard text.count <= YankToolOutput.maximumPlainText else {
                throw YankPlanError("The tool returned too much text.")
            }
            return YankToolOutput(text: text)
        }
        context.setObject(value, forKeyedSubscript: "yankResult" as NSString)
        guard let encoded = context.evaluateScript("JSON.stringify(yankResult)"), encoded.isString,
              let json = encoded.toString(), let data = json.data(using: .utf8) else {
            throw YankPlanError("The tool’s output was not JSON.")
        }
        return try YankToolOutput.parse(data)
    }

    private static func message(from exception: JSValue) -> String {
        let text = exception.toString() ?? "The script failed."
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
        return String(line.prefix(240))
    }

    private struct WorkerRequest: Codable {
        enum Value: Codable {
            case text(String)
            case number(Double)
            case files([String])

            init(_ value: YankToolValue) {
                switch value {
                case let .text(text): self = .text(text)
                case let .number(number): self = .number(number)
                case let .files(files): self = .files(files)
                }
            }

            var toolValue: YankToolValue {
                switch self {
                case let .text(text): .text(text)
                case let .number(number): .number(number)
                case let .files(files): .files(files)
                }
            }
        }

        let source: String
        let touches: [String]
        let inputs: [String: Value]

        init(source: String, touches: [String], inputs: [String: YankToolValue]) {
            self.source = source
            self.touches = touches
            self.inputs = inputs.mapValues(Value.init)
        }

        var toolInputs: [String: YankToolValue] { inputs.mapValues(\.toolValue) }
    }

    private struct WorkerResponse: Codable {
        struct Output: Codable {
            struct Row: Codable {
                let title: String
                let subtitle: String?
            }

            let text: String?
            let rows: [Row]?
            let clip: String?

            init(_ output: YankToolOutput) {
                text = output.text
                rows = output.rows?.map { Row(title: $0.title, subtitle: $0.subtitle) }
                clip = output.clip
            }

            var output: YankToolOutput {
                YankToolOutput(
                    text: text,
                    rows: rows?.map { YankToolOutput.Row(title: $0.title, subtitle: $0.subtitle) },
                    clip: clip
                )
            }
        }

        let output: Output?
        let error: String?
    }
}

private final class JSByteBuffer: @unchecked Sendable {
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

private final class JSExitBox: @unchecked Sendable {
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

private final class JSFlag: @unchecked Sendable {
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

private final class YankToolFetchGuard: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        let scheme = request.url?.scheme?.lowercased()
        guard scheme == "http" || scheme == "https" else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}

private final class YankToolJSBridge: NSObject, YankToolJSExports {
    private let touches: Set<String>
    private let session: URLSession
    private let byteLimit: Int
    private let paths = YankPlanFiles()
    weak var context: JSContext?

    init(touches: Set<String>, session: URLSession, byteLimit: Int) {
        self.touches = touches
        self.session = session
        self.byteLimit = byteLimit
    }

    func readText(_ path: String) -> String {
        guard touches.contains(YankToolEntryKind.fileTouch) else {
            raise("This tool did not declare file access.")
            return ""
        }
        do {
            let url = try paths.file(path)
            let data = try Data(contentsOf: url)
            guard data.count <= byteLimit, let text = String(data: data, encoding: .utf8) else {
                raise("Could not read that file as text.")
                return ""
            }
            return text
        } catch {
            Log.app.error("A tool could not read a file: \(error.localizedDescription, privacy: .private)")
            raise(error.localizedDescription)
            return ""
        }
    }

    func writeText(_ path: String, _ text: String) {
        guard touches.contains(YankToolEntryKind.fileTouch) else {
            raise("This tool did not declare file access.")
            return
        }
        do {
            let url = try paths.file(path)
            let parent = url.deletingLastPathComponent()
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: parent.path, isDirectory: &isDirectory), isDirectory.boolValue else {
                raise("The folder does not exist.")
                return
            }
            let data = Data(text.utf8)
            guard data.count <= byteLimit else {
                raise("The text is too long to write.")
                return
            }
            try data.write(to: url, options: .atomic)
        } catch {
            Log.app.error("A tool could not write a file: \(error.localizedDescription, privacy: .private)")
            raise(error.localizedDescription)
        }
    }

    func fetchText(_ address: String) -> String {
        guard touches.contains(YankToolEntryKind.networkTouch) else {
            raise("This tool did not declare network access.")
            return ""
        }
        guard let components = URLComponents(string: address),
              let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
              components.host?.isEmpty == false, let url = components.url else {
            raise("Use an http or https link.")
            return ""
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = YankToolJavaScript.networkTimeout
        let box = FetchBox()
        let task = session.dataTask(with: request) { data, response, error in
            box.finish(data: data, response: response, error: error)
        }
        task.resume()
        guard box.wait(seconds: YankToolJavaScript.networkTimeout) else {
            task.cancel()
            raise("The request took too long.")
            return ""
        }
        if let error = box.error {
            Log.app.error("A tool could not fetch a link: \(error.localizedDescription, privacy: .private)")
            raise("Could not fetch that link.")
            return ""
        }
        guard let http = box.response as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let data = box.data, data.count <= byteLimit, let text = String(data: data, encoding: .utf8) else {
            raise("The link did not return text.")
            return ""
        }
        return text
    }

    private func raise(_ message: String) {
        guard let context else { return }
        let line = message.split(whereSeparator: \.isNewline).first.map(String.init) ?? message
        context.exception = JSValue(newErrorFromMessage: String(line.prefix(240)), in: context)
    }
}

@objc private protocol YankToolJSExports: JSExport {
    func readText(_ path: String) -> String
    func writeText(_ path: String, _ text: String)
    func fetchText(_ address: String) -> String
}

private final class FetchBox: @unchecked Sendable {
    private let lock = NSLock()
    private let semaphore = DispatchSemaphore(value: 0)
    private(set) var data: Data?
    private(set) var response: URLResponse?
    private(set) var error: Error?
    private var finished = false

    func finish(data: Data?, response: URLResponse?, error: Error?) {
        lock.lock()
        self.data = data
        self.response = response
        self.error = error
        finished = true
        lock.unlock()
        semaphore.signal()
    }

    func wait(seconds: TimeInterval) -> Bool {
        if semaphore.wait(timeout: .now() + seconds) == .timedOut { return false }
        lock.lock()
        defer { lock.unlock() }
        return finished
    }
}
