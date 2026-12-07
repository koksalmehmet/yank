// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import CoreSpotlight
import Foundation

/// Spotlight indexing is gone. This removes the clip text it left in the system index.
enum RemovedFeatureCleanup {
    private static let doneKey = "yank.removedFeatureCleanupDone"
    private static let spotlightDomain = "yank.clips"

    /// Runs until it succeeds once, so a failed delete is tried again on the next launch.
    static func run(defaults: UserDefaults) async {
        guard !defaults.bool(forKey: doneKey) else { return }
        do {
            try await deleteSpotlightDomain()
        } catch {
            Log.app.error("Could not remove the old Spotlight index: \(error.localizedDescription, privacy: .public)")
            return
        }
        defaults.removeObject(forKey: SettingsKeys.spotlightIndexing)
        defaults.set(true, forKey: doneKey)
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
