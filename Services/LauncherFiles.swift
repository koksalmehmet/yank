// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
import CoreServices
import UniformTypeIdentifiers

@MainActor
final class LauncherFiles {
    private static let resultLimit = 5
    private static let resultsPerBatch = 64
    private static let planSearchTimeout = Duration.seconds(10)
    private static let searchDelay = Duration.milliseconds(150)

    private let scope: String
    private let limit: Int?
    private let accepts: ((URL) -> Bool)?
    private let onResults: ([LauncherItem]) -> Void
    private var query: NSMetadataQuery?
    private var observer: NSObjectProtocol?
    private var task: Task<Void, Never>?
    private var timeout: Task<Void, Never>?
    private var pending: CheckedContinuation<[URL], any Error>?

    init(onResults: @escaping ([LauncherItem]) -> Void) {
        self.scope = NSMetadataQueryLocalComputerScope
        self.limit = Self.resultLimit
        self.accepts = nil
        self.onResults = onResults
    }

    private init(scope: URL, limit: Int?, accepts: @escaping (URL) -> Bool) {
        self.scope = scope.path
        self.limit = limit
        self.accepts = accepts
        self.onResults = { _ in }
    }

    static func searchForPlan(
        _ term: String, in folder: URL, limit: Int?, accepts: @escaping (URL) -> Bool
    ) async throws -> [URL] {
        let search = LauncherFiles(scope: folder, limit: limit, accepts: accepts)
        return try await search.collect(term)
    }

    private func collect(_ term: String) async throws -> [URL] {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pending = continuation
                guard !Task.isCancelled else {
                    cancel()
                    return
                }
                timeout = Task { [weak self] in
                    do {
                        try await Task.sleep(for: Self.planSearchTimeout)
                        self?.complete(.failure(YankPlanError("Spotlight took too long to search.")))
                    } catch is CancellationError {
                        return
                    } catch {
                        self?.complete(.failure(error))
                    }
                }
                start(term)
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancel() }
        }
    }

    private func complete(_ result: Result<[URL], any Error>) {
        guard let pending else { return }
        self.pending = nil
        cancel()
        pending.resume(with: result)
    }

    @discardableResult
    func search(_ text: String) -> Bool {
        cancel()
        let term = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard term.count >= 2 else { return false }
        task = Task { [weak self] in
            do {
                try await Task.sleep(for: Self.searchDelay)
                self?.start(term)
            } catch is CancellationError {
                return
            } catch {
                Log.app.warning("Could not wait to search for launcher files.")
                self?.onResults([])
            }
        }
        return true
    }

    func cancel() {
        task?.cancel()
        task = nil
        timeout?.cancel()
        timeout = nil
        stopQuery()
        if let pending {
            self.pending = nil
            pending.resume(throwing: CancellationError())
        }
    }

    private func start(_ term: String) {
        let query = NSMetadataQuery()
        query.searchScopes = [scope]
        query.predicate = NSPredicate(
            format: "%K CONTAINS[cd] %@ AND %K != %@",
            NSMetadataItemFSNameKey, term,
            NSMetadataItemContentTypeKey, UTType.applicationBundle.identifier
        )
        query.operationQueue = .main
        observer = NotificationCenter.default.addObserver(
            forName: .NSMetadataQueryDidFinishGathering, object: query, queue: .main
        ) { [weak self] notification in
            guard let finished = notification.object as? NSMetadataQuery else { return }
            let finishedID = ObjectIdentifier(finished)
            MainActor.assumeIsolated {
                guard let self, let current = self.query, ObjectIdentifier(current) == finishedID else { return }
                self.finish(current)
            }
        }
        self.query = query
        if !query.start() {
            stopQuery()
            Log.app.warning("Could not start the launcher file index.")
            if pending != nil {
                complete(.failure(YankPlanError("Could not start Spotlight search.")))
            } else {
                onResults([])
            }
        }
    }

    private func finish(_ query: NSMetadataQuery) {
        stopQuery()
        task = Task { [weak self] in
            guard let self else { return }
            var matches: [LauncherFileMatch] = []
            for index in 0..<query.resultCount {
                if index.isMultiple(of: Self.resultsPerBatch) {
                    await Task.yield()
                    guard !Task.isCancelled else { return }
                }
                // Read the metadata item directly: query attribute lookups and the URL key can be empty.
                guard let result = query.result(at: index) as? NSMetadataItem,
                      let path = result.value(forAttribute: NSMetadataItemPathKey) as? String,
                      path.hasPrefix("/") else { continue }
                let url = URL(fileURLWithPath: path, isDirectory: false).standardizedFileURL
                guard LauncherPaths.isSearchableFile(url), accepts?(url) != false else { continue }
                let lastUsed = result.value(forAttribute: kMDItemLastUsedDate as String) as? Date
                matches.append(LauncherFileMatch(url: url, lastUsed: lastUsed))
            }
            guard !Task.isCancelled else { return }
            let urls = LauncherFileMatch.rankedURLs(from: matches, limit: limit ?? matches.count)
            if pending != nil {
                complete(.success(urls))
            } else {
                onResults(urls.map(Self.item(for:)))
            }
        }
    }

    private func stopQuery() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        query?.stop()
        query = nil
    }

    static func item(for url: URL) -> LauncherItem {
        LauncherItem(
            command: LauncherCommand(
                id: .init(provider: "files", name: url.path),
                title: url.lastPathComponent,
                subtitle: location(for: url),
                keywords: [],
                defaultAction: LauncherAction.open.commandAction,
                otherActions: [LauncherAction.showInFinder.commandAction, LauncherAction.copyPath.commandAction]
            ),
            icon: .file(url)
        )
    }

    private static func location(for url: URL) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let label = LauncherPaths.folderLabel(for: url, home: home)
        if url.deletingLastPathComponent().deletingLastPathComponent() == home {
            return url.deletingLastPathComponent().lastPathComponent
        }
        return label
    }
}
