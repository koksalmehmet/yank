// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

/// A prompt written before prompts became Saved text.
struct LauncherPrompt: Codable, Sendable {
    let id: UUID
    let title: String
    let body: String
}

/// Reads the old prompts file so the prompts can move into Saved. The file stays on disk, unread afterwards.
enum LauncherPromptStore {
    private static let fileName = "Prompts.json"

    /// Throws when the file exists but cannot be read, so the move can try again later.
    static func load() throws -> [LauncherPrompt] {
        let support = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: false
        )
        let file = support.appending(path: "Yank", directoryHint: .isDirectory).appending(path: fileName)
        do {
            return try JSONDecoder().decode([LauncherPrompt].self, from: Data(contentsOf: file))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return []
        }
    }
}
