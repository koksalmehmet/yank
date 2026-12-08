// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

/// Where the speech models live on this phone: the App Group, so the app and its extensions see one copy.
enum IOSSpeechModels {
    private static let folderName = "SpeechModels"

    static let store: SpeechModelStore = {
        var catalogue: SpeechCatalogue?
        do {
            catalogue = try SpeechCatalogue.bundled()
        } catch {
            speechLog.error("The speech model list is missing from the app.")
        }
        return SpeechModelStore(directory: directory, catalogue: catalogue)
    }()

    private static var directory: URL {
        if let group = AppGroupContainer.live() {
            return group.url.appendingPathComponent(folderName, isDirectory: true)
        }
        speechLog.error("The App Group is unavailable, so speech models are kept in the app's own folder.")
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent(folderName, isDirectory: true)
    }
}
