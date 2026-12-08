// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation
import Observation

/// The speech models on this Mac: which are downloaded, and the downloads under way. A model is checked against
/// the size and SHA-256 of the table before it is kept.
@MainActor
@Observable
final class SpeechModelStore {
    enum State: Equatable {
        case missing
        case downloading(Double)
        case ready
        case failed(String)
    }

    private struct Failure: Error {
        let message: String
    }

    /// Lets a cancelled Swift task stop the transfer it started, and keeps the progress watch alive meanwhile.
    private final class Transfer: @unchecked Sendable {
        private let lock = NSLock()
        private var task: URLSessionDownloadTask?
        private var watching: NSKeyValueObservation?
        private var cancelled = false

        func begin(_ started: URLSessionDownloadTask, watching: NSKeyValueObservation) {
            let stop = lock.withLock {
                task = started
                self.watching = watching
                return cancelled
            }
            if stop { started.cancel() }
        }

        func cancel() {
            let running = lock.withLock {
                cancelled = true
                return task
            }
            running?.cancel()
        }
    }

    private(set) var states: [String: State] = [:]
    private let directory: URL
    @ObservationIgnored private var downloads: [String: Task<Void, Never>] = [:]

    init(directory: URL) {
        self.directory = directory
        refresh()
    }

    func state(of model: SpeechModel) -> State { states[model.id] ?? .missing }

    /// Where the model's file is, once it is downloaded.
    func fileURL(of model: SpeechModel) -> URL? {
        state(of: model) == .ready ? file(model) : nil
    }

    func refresh() {
        for model in SpeechModelTable.all {
            if case .downloading = states[model.id] { continue }
            states[model.id] = FileManager.default.fileExists(atPath: file(model).path) ? .ready : .missing
        }
    }

    func download(_ model: SpeechModel) {
        guard downloads[model.id] == nil else { return }
        states[model.id] = .downloading(0)
        downloads[model.id] = Task { [weak self] in
            guard let self else { return }
            do {
                try await fetch(model)
                states[model.id] = .ready
            } catch is CancellationError {
                states[model.id] = .missing
            } catch let failure as Failure {
                states[model.id] = .failed(failure.message)
            } catch {
                Log.store.error("A speech model download failed.")
                states[model.id] = .failed("Could not download this model. Try again.")
            }
            downloads[model.id] = nil
        }
    }

    func cancel(_ model: SpeechModel) {
        downloads[model.id]?.cancel()
    }

    func remove(_ model: SpeechModel) {
        downloads[model.id]?.cancel()
        do {
            if FileManager.default.fileExists(atPath: file(model).path) {
                try FileManager.default.trashItem(at: file(model), resultingItemURL: nil)
            }
        } catch {
            Log.store.error("Could not move a speech model to the Trash.")
        }
        states[model.id] = FileManager.default.fileExists(atPath: file(model).path) ? .ready : .missing
    }

    private func file(_ model: SpeechModel) -> URL {
        directory.appendingPathComponent(model.fileName)
    }

    private func setProgress(_ fraction: Double, for model: SpeechModel) {
        if case .downloading = states[model.id] { states[model.id] = .downloading(fraction) }
    }

    private func fetch(_ model: SpeechModel) async throws {
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        let kept = directory.appendingPathComponent(".download-\(UUID().uuidString)")
        defer { removeLeftover(kept) }
        let response = try await download(model, to: kept)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw Failure(message: "The model could not be downloaded. Try again.")
        }
        let size = try FileManager.default.attributesOfItem(atPath: kept.path)[.size] as? Int64
        let digest = try await Task.detached(priority: .utility) { try SavedStore.hexDigest(of: kept) }.value
        guard size == model.bytes, digest == model.sha256 else {
            throw Failure(message: "The download did not match the model. Try again.")
        }
        let target = file(model)
        if FileManager.default.fileExists(atPath: target.path) { try FileManager.default.removeItem(at: target) }
        try FileManager.default.moveItem(at: kept, to: target)
        var excluded = target
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try excluded.setResourceValues(values)
    }

    /// Downloads the model to `destination` and reports how far it got.
    private func download(_ model: SpeechModel, to destination: URL) async throws -> URLResponse {
        let transfer = Transfer()
        let report: @Sendable (Double) -> Void = { [weak self] fraction in
            Task { @MainActor in self?.setProgress(fraction, for: model) }
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URLResponse, any Error>) in
                let task = URLSession.shared.downloadTask(with: model.url) { location, response, error in
                    if let error {
                        continuation.resume(throwing: (error as? URLError)?.code == .cancelled ? CancellationError() : error)
                        return
                    }
                    guard let location, let response else {
                        continuation.resume(throwing: Failure(message: "The model could not be downloaded. Try again."))
                        return
                    }
                    do {
                        try FileManager.default.moveItem(at: location, to: destination)
                        continuation.resume(returning: response)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
                let watching = task.progress.observe(\.fractionCompleted, options: [.new]) { progress, _ in
                    report(progress.fractionCompleted)
                }
                transfer.begin(task, watching: watching)
                task.resume()
            }
        } onCancel: {
            transfer.cancel()
        }
    }

    private func removeLeftover(_ file: URL) {
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        do {
            try FileManager.default.removeItem(at: file)
        } catch {
            Log.store.warning("Could not remove a half-downloaded speech model.")
        }
    }
}
