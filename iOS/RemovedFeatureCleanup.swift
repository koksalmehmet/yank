// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import CoreSpotlight
import Foundation

/// Spotlight search and the Pinned clips widget are gone. This removes the clip text they left on the phone.
enum RemovedFeatureCleanup {
    private static let doneKey = "yank.removedFeatureCleanupDone"
    private static let spotlightDomain = "yank.clips"
    private static let widgetProjectionFilename = "pinned-widget-v1.json"

    /// Runs until it succeeds once, so a failed delete is tried again on the next launch.
    static func run(in context: AppGroupContext) async {
        guard !context.defaults.bool(forKey: doneKey) else { return }
        do {
            try await deleteSpotlightDomain()
            let projection = context.containerURL.appendingPathComponent(widgetProjectionFilename)
            if FileManager.default.fileExists(atPath: projection.path) {
                try FileManager.default.removeItem(at: projection)
            }
        } catch {
            Log.app.error("Could not remove the old Spotlight index or widget copy: \(error.localizedDescription, privacy: .public)")
            return
        }
        context.defaults.removeObject(forKey: SettingsKeys.spotlightIndexing)
        context.defaults.set(true, forKey: doneKey)
    }

    private static func deleteSpotlightDomain() async throws {
        let index = CSSearchableIndex.default()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            index.deleteSearchableItems(withDomainIdentifiers: [spotlightDomain]) { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
    }
}
