// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import CryptoKit
import Foundation
import NaturalLanguage
import TranscribeCpp

/// A speech model file kept on this device. The id is what the `speechModel` setting names.
struct SpeechModel: Identifiable, Equatable, Sendable {
    let id: String
    let fileName: String
    let bytes: Int64
    /// Whether it turns speech into text.
    let transcribes: Bool
    /// Whether it tells speakers apart.
    let separatesSpeakers: Bool
}

enum SpeechModelError: Error, Equatable {
    case storageUnavailable
    case catalogueUnavailable
    case notAModel
    case copyFailed
    case downloadFailed
    case checksumMismatch
    case notEnoughSpace
    case cancelled

    var message: String {
        switch self {
        case .storageUnavailable: "Yank has no place to keep speech models."
        case .catalogueUnavailable: "Yank couldn’t read its list of speech models."
        case .notAModel: "That file isn’t a speech model Yank can use."
        case .copyFailed: "Yank couldn’t save the model."
        case .downloadFailed: "The download didn’t finish. Check your connection and try again."
        case .checksumMismatch: "The download was damaged, so Yank threw it away. Try again."
        case .notEnoughSpace: "There isn’t enough room for this model."
        case .cancelled: "The download stopped."
        }
    }
}

/// Which languages a model understands: all of them, or a list of codes.
enum SpeechLanguages: Decodable, Equatable, Sendable {
    case multilingual
    case only([String])

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        do {
            self = .only(try container.decode([String].self))
        } catch DecodingError.typeMismatch {
            guard try container.decode(String.self) == "multilingual" else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unknown languages value.")
            }
            self = .multilingual
        }
    }
}

/// Whether dictated words are English, which is when the English filler words and spoken punctuation apply.
enum SpokenLanguage {
    /// English when the engine was told so; with no language given, when the text itself reads as English.
    static func isEnglish(hint: String?, text: String) -> Bool {
        if let hint { return hint == "en" || hint.hasPrefix("en-") }
        let recogniser = NLLanguageRecognizer()
        recogniser.processString(text)
        return recogniser.dominantLanguage == .english
    }
}

/// One model in `docs/speech-models.json`, with the exact file to download and what it must hash to.
struct SpeechCatalogueEntry: Identifiable, Decodable, Equatable, Sendable {
    let id: String
    let name: String
    let family: String
    let repository: String
    let revision: String
    let file: String
    let bytes: Int64
    let sha256: String
    let languages: SpeechLanguages
    let streams: Bool
    let phone: Bool
    let desktop: Bool
    /// The local file name, when the downloaded name would clash with another model's.
    let storedAs: String?
    /// "diarize" for a model that tells speakers apart. Absent for one that writes speech down.
    let role: String?

    var fileName: String { storedAs ?? file }

    /// The language code to give the engine for this model. A model for one language always gets that language,
    /// whatever the setting says. A model for several gets the chosen one when it lists it. `nil` lets the model
    /// decide.
    func languageHint(chosen: String?) -> String? {
        switch languages {
        case .multilingual:
            return chosen
        case .only(let codes):
            if codes.count == 1 { return codes.first }
            return chosen.flatMap { codes.contains($0) ? $0 : nil }
        }
    }
    var separatesSpeakers: Bool { role == "diarize" }

    /// transcribe.cpp opens GGUF files only, so anything else in the list is not offered.
    var isUsable: Bool { file.hasSuffix(".gguf") }

    var downloadURL: URL? {
        URL(string: "https://huggingface.co/\(repository)/resolve/\(revision)/\(file)")
    }
}

/// A helper file the list names next to the models: the speech detector, which finds where in a recording
/// someone speaks. Desktop downloads it with every model; a phone does not use it.
struct SpeechCompanionEntry: Decodable, Equatable, Sendable {
    let id: String
    let name: String
    let repository: String
    let revision: String
    let file: String
    let bytes: Int64
    let sha256: String

    var downloadURL: URL? {
        URL(string: "https://huggingface.co/\(repository)/resolve/\(revision)/\(file)")
    }
}

struct SpeechCatalogue: Decodable, Sendable {
    struct Defaults: Decodable, Sendable {
        let desktop: String
        let phone: String
        /// The model that tells speakers apart, for meetings.
        let diarize: String?
    }

    static let resourceName = "speech-models"

    let models: [SpeechCatalogueEntry]
    let companions: [SpeechCompanionEntry]
    let defaults: Defaults

    /// The list the app was built with.
    static func bundled(in bundle: Bundle = .main) throws(SpeechModelError) -> SpeechCatalogue {
        guard let url = bundle.url(forResource: resourceName, withExtension: "json") else {
            throw .catalogueUnavailable
        }
        do {
            return try JSONDecoder().decode(SpeechCatalogue.self, from: Data(contentsOf: url))
        } catch {
            speechLog.error("Could not read the speech model list.")
            throw .catalogueUnavailable
        }
    }

    func entry(_ id: String) -> SpeechCatalogueEntry? {
        models.first { $0.id == id }
    }

    func entry(forFileName name: String) -> SpeechCatalogueEntry? {
        models.first { $0.fileName == name }
    }

    /// The speech detector, which is the list's first companion.
    var detector: SpeechCompanionEntry? { companions.first }

    var phoneModels: [SpeechCatalogueEntry] { models.filter { $0.phone && $0.isUsable } }
    var desktopModels: [SpeechCatalogueEntry] { models.filter { $0.desktop && $0.isUsable } }
}

/// The speech models on this device, in a folder the backup leaves out. A model comes from the list in
/// `SpeechCatalogue` (downloaded and checked against its SHA-256) or from a file the person chose.
struct SpeechModelStore: Sendable {
    private static let fileExtensions: Set<String> = ["gguf"]
    private static let maxIDLength = 64
    private static let allowedIDCharacters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789._-")
    private static let partialSuffix = ".part"

    let directory: URL
    let catalogue: SpeechCatalogue?

    init(directory: URL, catalogue: SpeechCatalogue?) {
        self.directory = directory
        self.catalogue = catalogue
    }

    func installed() -> [SpeechModel] {
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        } catch {
            return []
        }
        return names.filter { Self.fileExtensions.contains(($0 as NSString).pathExtension) }.sorted().compactMap { name in
            let url = directory.appendingPathComponent(name)
            do {
                let model = try Model(path: url.path, options: ModelOptions(metadataOnly: true))
                let bytes = try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64 ?? 0
                let transcribes = model.roles.contains(.asr)
                let separatesSpeakers = model.roles.contains(.diarize)
                // The speech detector sits in this folder too, and is not a model to choose.
                guard transcribes || separatesSpeakers else { return nil }
                return SpeechModel(id: id(forFileName: name), fileName: name, bytes: bytes,
                                   transcribes: transcribes, separatesSpeakers: separatesSpeakers)
            } catch {
                speechLog.error("Could not read the header of a speech model file.")
                return nil
            }
        }
    }

    func url(for id: String) -> URL? {
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        } catch {
            return nil
        }
        return names.first { self.id(forFileName: $0) == id }.map { directory.appendingPathComponent($0) }
    }

    /// Downloads a model from the list. `progress` gets the bytes received so far, on a background queue.
    /// The file is kept only when its size and SHA-256 are the ones the list names.
    func download(_ entry: SpeechCatalogueEntry,
                  progress: @escaping @Sendable (Int64) -> Void) async throws(SpeechModelError) -> SpeechModel {
        guard let source = entry.downloadURL else { throw .downloadFailed }
        try prepareDirectory()
        let partial = partialURL(fileName: entry.fileName, sha256: entry.sha256)
        // A download that stopped half way is picked up again from the bytes already kept.
        guard hasRoom(for: entry.bytes - SpeechDownload.resumableBytes(of: partial, expected: entry.bytes)) else {
            throw .notEnoughSpace
        }
        #if os(macOS)
        try await installDetector()
        #endif
        let digest: String
        do {
            digest = try await SpeechDownload(destination: partial, expectedBytes: entry.bytes, onProgress: progress)
                .run(source)
        } catch {
            throw keepingResumable(partial, after: error)
        }
        guard digest == entry.sha256.lowercased() else {
            speechLog.error("A downloaded speech model did not match its checksum.")
            removeFile(at: partial)
            throw .checksumMismatch
        }
        let target = directory.appendingPathComponent(entry.fileName)
        do {
            removeFile(at: target)
            try FileManager.default.moveItem(at: partial, to: target)
        } catch {
            speechLog.error("Could not keep a downloaded speech model.")
            removeFile(at: partial)
            throw .copyFailed
        }
        return try confirmed(fileName: entry.fileName)
    }

    /// Where a download of this file is kept until it is whole. The name carries the list's SHA-256, so a changed
    /// list never continues onto bytes of an older file; partial files of other hashes are removed.
    private func partialURL(fileName: String, sha256: String) -> URL {
        let current = "\(fileName).\(sha256.lowercased())\(Self.partialSuffix)"
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        } catch {
            names = []
        }
        let unhashed = fileName + Self.partialSuffix
        for name in names where name != current && (name == unhashed || isOtherHash(name, of: fileName, like: current)) {
            removeFile(at: directory.appendingPathComponent(name))
        }
        return directory.appendingPathComponent(current)
    }

    /// Whether `name` is a partial file of `fileName` for another hash: the same shape as `current`, which is one.
    private func isOtherHash(_ name: String, of fileName: String, like current: String) -> Bool {
        name.count == current.count && name.hasPrefix(fileName + ".") && name.hasSuffix(Self.partialSuffix)
    }

    /// The error a failed download throws. A download the person stopped loses its partial file; one that failed
    /// keeps it, to be continued by the next try.
    private func keepingResumable(_ partial: URL, after error: any Error) -> SpeechModelError {
        let failure = error as? SpeechModelError ?? .downloadFailed
        if failure == .cancelled { removeFile(at: partial) }
        return failure
    }

    /// The speech detector's file when this device has it, whole.
    var detectorURL: URL? {
        guard let detector = catalogue?.detector else { return nil }
        let url = directory.appendingPathComponent(detector.file)
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int64
        return size == detector.bytes ? url : nil
    }

    /// Downloads the speech detector unless this device has it, and keeps it only when its size and SHA-256 are
    /// the ones the list names.
    private func installDetector() async throws(SpeechModelError) {
        guard let detector = catalogue?.detector, detectorURL == nil else { return }
        guard let source = detector.downloadURL else { throw .downloadFailed }
        let partial = partialURL(fileName: detector.file, sha256: detector.sha256)
        let digest: String
        do {
            digest = try await SpeechDownload(destination: partial, expectedBytes: detector.bytes, onProgress: { _ in })
                .run(source)
        } catch {
            throw keepingResumable(partial, after: error)
        }
        guard digest == detector.sha256.lowercased() else {
            speechLog.error("The downloaded speech detector did not match its checksum.")
            removeFile(at: partial)
            throw .checksumMismatch
        }
        let target = directory.appendingPathComponent(detector.file)
        do {
            removeFile(at: target)
            try FileManager.default.moveItem(at: partial, to: target)
        } catch {
            speechLog.error("Could not keep the downloaded speech detector.")
            removeFile(at: partial)
            throw .copyFailed
        }
    }

    /// Copies a model the person chose from Files into place and returns it.
    func add(from source: URL) throws(SpeechModelError) -> SpeechModel {
        let name = source.lastPathComponent
        guard Self.fileExtensions.contains((name as NSString).pathExtension), !id(forFileName: name).isEmpty else {
            throw .notAModel
        }
        let accessed = source.startAccessingSecurityScopedResource()
        defer { if accessed { source.stopAccessingSecurityScopedResource() } }
        try prepareDirectory()
        let target = directory.appendingPathComponent(name)
        do {
            removeFile(at: target)
            try FileManager.default.copyItem(at: source, to: target)
        } catch {
            speechLog.error("Could not copy a speech model.")
            throw .copyFailed
        }
        return try confirmed(fileName: name)
    }

    func remove(_ model: SpeechModel) {
        removeFile(at: directory.appendingPathComponent(model.fileName))
    }

    /// The model's catalogue id when the file is one from the list, otherwise its file name without the
    /// extension, lowercased, with anything outside the allowed characters turned into a dash, which keeps it
    /// within what the `speechModel` setting accepts.
    func id(forFileName name: String) -> String {
        if let entry = catalogue?.entry(forFileName: name) { return entry.id }
        let stem = (name as NSString).deletingPathExtension.lowercased()
        let mapped = String(stem.unicodeScalars.map { Self.allowedIDCharacters.contains($0) ? Character($0) : "-" })
        return String(mapped.prefix(Self.maxIDLength))
    }

    private func confirmed(fileName: String) throws(SpeechModelError) -> SpeechModel {
        guard let model = installed().first(where: { $0.fileName == fileName }),
              model.transcribes || model.separatesSpeakers else {
            removeFile(at: directory.appendingPathComponent(fileName))
            throw .notAModel
        }
        return model
    }

    private func prepareDirectory() throws(SpeechModelError) {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            var excluded = directory
            var attributes = URLResourceValues()
            attributes.isExcludedFromBackup = true
            try excluded.setResourceValues(attributes)
        } catch {
            speechLog.error("Could not prepare the speech model folder.")
            throw .storageUnavailable
        }
    }

    private func hasRoom(for bytes: Int64) -> Bool {
        do {
            let values = try directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            guard let free = values.volumeAvailableCapacityForImportantUsage else { return true }
            return free > bytes
        } catch {
            speechLog.error("Could not check the free space for a speech model.")
            return true
        }
    }

    private func removeFile(at url: URL) {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            speechLog.error("Could not remove a speech model file.")
        }
    }
}

/// One download from start to finish: it writes to a partial file as the bytes arrive and hashes them on the
/// way, so the checksum costs no second pass over a file of hundreds of megabytes. A partial file left by an
/// earlier try is continued with a range request, and started again when the server does not serve one.
private final class SpeechDownload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private static let progressStep: Int64 = 1_048_576
    private static let hashChunkBytes = 1_048_576
    private static let statusOK = 200
    private static let statusPartialContent = 206
    private static let statusRangeNotSatisfiable = 416

    private let destination: URL
    private let expectedBytes: Int64
    private let onProgress: @Sendable (Int64) -> Void
    private let lock = NSLock()
    private var session: URLSession?
    private var continuation: CheckedContinuation<String, any Error>?
    private var handle: FileHandle?
    private var hasher = SHA256()
    private var received: Int64 = 0
    private var reported: Int64 = 0
    private var failure: SpeechModelError?
    /// The bytes already in the partial file when this try started.
    private var held: Int64 = 0
    /// Set when the bytes that arrived cannot be trusted, so the partial file must not be continued.
    private var spoiled = false

    init(destination: URL, expectedBytes: Int64, onProgress: @escaping @Sendable (Int64) -> Void) {
        self.destination = destination
        self.expectedBytes = expectedBytes
        self.onProgress = onProgress
    }

    /// How many bytes of a partial file can be kept: all of them when it is shorter than the whole file, none otherwise.
    static func resumableBytes(of partial: URL, expected: Int64) -> Int64 {
        let size = (try? FileManager.default.attributesOfItem(atPath: partial.path))?[.size] as? Int64 ?? 0
        return size < expected ? size : 0
    }

    /// The lowercase hex SHA-256 of what was downloaded.
    func run(_ url: URL) async throws -> String {
        held = Self.resumableBytes(of: destination, expected: expectedBytes)
        if held > 0, !hashHeldBytes() { held = 0 }
        if held > 0 {
            received = held
            reported = held
            onProgress(held)
        }
        let request = makeRequest(for: url)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, any Error>) in
                let queue = OperationQueue()
                queue.maxConcurrentOperationCount = 1
                let session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: queue)
                lock.lock()
                self.continuation = continuation
                self.session = session
                lock.unlock()
                session.dataTask(with: request).resume()
                if Task.isCancelled { cancel() }
            }
        } onCancel: {
            cancel()
        }
    }

    /// The request for the whole file, or for what follows the bytes already kept.
    private func makeRequest(for url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        if held > 0 { request.setValue("bytes=\(held)-", forHTTPHeaderField: "Range") }
        return request
    }

    /// Feeds the bytes already on disk to the hash, so the checksum still covers the whole file. False when they
    /// cannot be read, in which case the file is started again.
    private func hashHeldBytes() -> Bool {
        do {
            let handle = try FileHandle(forReadingFrom: destination)
            defer {
                do { try handle.close() } catch { speechLog.error("Could not close a speech model download.") }
            }
            while let chunk = try handle.read(upToCount: Self.hashChunkBytes), !chunk.isEmpty {
                hasher.update(data: chunk)
            }
            return true
        } catch {
            speechLog.error("Could not read a speech model download to continue it.")
            hasher = SHA256()
            return false
        }
    }

    private func cancel() {
        lock.lock()
        let session = session
        lock.unlock()
        session?.invalidateAndCancel()
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let http = response as? HTTPURLResponse
        let continues = held > 0 && http?.statusCode == Self.statusPartialContent
            && http?.value(forHTTPHeaderField: "Content-Range")?.hasPrefix("bytes \(held)-") == true
        guard continues || http?.statusCode == Self.statusOK else {
            // The server has less than what was kept, so the kept bytes belong to another file.
            spoiled = http?.statusCode == Self.statusRangeNotSatisfiable
            failure = .downloadFailed
            completionHandler(.cancel)
            return
        }
        do {
            if continues {
                handle = try FileHandle(forWritingTo: destination)
                try handle?.seekToEnd()
            } else {
                // The server sent the whole file, so what was kept is not needed.
                hasher = SHA256()
                received = 0
                reported = 0
                if FileManager.default.fileExists(atPath: destination.path) {
                    try FileManager.default.removeItem(at: destination)
                }
                guard FileManager.default.createFile(atPath: destination.path, contents: nil) else {
                    throw SpeechModelError.copyFailed
                }
                handle = try FileHandle(forWritingTo: destination)
            }
            completionHandler(.allow)
        } catch {
            speechLog.error("Could not start writing a speech model download.")
            failure = .copyFailed
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard received + Int64(data.count) <= expectedBytes else {
            speechLog.error("A speech model download ran past its expected size.")
            failure = .downloadFailed
            spoiled = true
            dataTask.cancel()
            return
        }
        do {
            try handle?.write(contentsOf: data)
        } catch {
            speechLog.error("Could not write a speech model download.")
            failure = .copyFailed
            dataTask.cancel()
            return
        }
        hasher.update(data: data)
        received += Int64(data.count)
        if received - reported >= Self.progressStep || received == expectedBytes {
            reported = received
            onProgress(received)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        do {
            try handle?.close()
        } catch {
            speechLog.error("Could not close a speech model download.")
            failure = failure ?? .copyFailed
        }
        handle = nil
        if spoiled {
            do {
                try FileManager.default.removeItem(at: destination)
            } catch {
                speechLog.error("Could not remove a speech model download that ran too long.")
            }
        }
        lock.lock()
        let continuation = continuation
        self.continuation = nil
        lock.unlock()
        session.finishTasksAndInvalidate()
        if let failure {
            continuation?.resume(throwing: failure)
        } else if let error {
            let cancelled = (error as? URLError)?.code == .cancelled
            if !cancelled { speechLog.error("A speech model download failed.") }
            continuation?.resume(throwing: cancelled ? SpeechModelError.cancelled : SpeechModelError.downloadFailed)
        } else if received != expectedBytes {
            speechLog.error("A speech model download had the wrong size.")
            continuation?.resume(throwing: SpeechModelError.downloadFailed)
        } else {
            let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
            continuation?.resume(returning: digest)
        }
    }
}
