// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation
import Observation

@MainActor
@Observable
final class ClipboardPanelSmartSearch {
    struct SearchResult {
        let items: [ClipboardItem]
        let usedLiteralFallback: Bool
    }

    typealias Search = @MainActor @Sendable (String) async -> SearchResult

    private(set) var results: [ClipboardItem]?
    private(set) var isInterpreting = false
    private(set) var usedLiteralFallback = false
    private(set) var resultRevision = 0

    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var requestID: UUID?

    var hasOwnedTask: Bool { task != nil }

    func interpret(_ phrase: String, using search: @escaping Search) {
        guard !phrase.isEmpty else {
            queryDidChange()
            return
        }

        invalidateOwnedRequest()
        let requestID = UUID()
        self.requestID = requestID
        isInterpreting = true
        usedLiteralFallback = false

        let task = Task { @MainActor [weak self, search] in
            let results = await search(phrase)
            guard let self,
                  !Task.isCancelled,
                  self.requestID == requestID else {
                return
            }
            self.task = nil
            self.requestID = nil
            self.results = results.items
            self.usedLiteralFallback = results.usedLiteralFallback
            self.isInterpreting = false
            self.resultRevision &+= 1
        }
        self.task = task
    }

    func queryDidChange() {
        invalidateOwnedRequest()
        results = nil
        usedLiteralFallback = false
    }

    private func invalidateOwnedRequest() {
        task?.cancel()
        task = nil
        requestID = nil
        isInterpreting = false
    }
}
