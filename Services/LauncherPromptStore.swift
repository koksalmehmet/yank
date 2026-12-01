// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

struct LauncherPrompt: Codable, Identifiable, Equatable, Sendable {
    var id: UUID
    var title: String
    var body: String
}

@MainActor
final class LauncherPromptStore {
    private static let directoryMode = 0o700
    private let file: URL
    private var prompts: [LauncherPrompt] = []
    private var canSave = true

    init() {
        let destination: URL
        do {
            let support = try FileManager.default.url(
                for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
            )
            let directory = support.appending(path: "Yank", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true,
                attributes: [.posixPermissions: Self.directoryMode]
            )
            destination = directory.appending(path: "Prompts.json")
        } catch {
            file = URL(fileURLWithPath: "/dev/null")
            canSave = false
            Log.app.error("Could not open the prompts file: \(error.localizedDescription, privacy: .public)")
            return
        }
        file = destination
        do {
            prompts = try load()
        } catch {
            canSave = false
            Log.app.error("Could not read saved prompts: \(error.localizedDescription, privacy: .public)")
        }
    }

    func all() -> [LauncherPrompt] { prompts }

    func prompt(_ id: UUID) -> LauncherPrompt? { prompts.first { $0.id == id } }

    func save(title: String, body: String) throws {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, !body.isEmpty else {
            throw LauncherAIError("Add a title and a prompt.")
        }
        prompts.insert(LauncherPrompt(id: UUID(), title: title, body: body), at: 0)
        do {
            try write()
        } catch {
            prompts.removeFirst()
            throw error
        }
    }

    func remove(_ id: UUID) throws {
        let previous = prompts
        prompts.removeAll { $0.id == id }
        do {
            try write()
        } catch {
            prompts = previous
            throw error
        }
    }

    private func load() throws -> [LauncherPrompt] {
        do {
            return try JSONDecoder().decode([LauncherPrompt].self, from: Data(contentsOf: file))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return []
        }
    }

    private func write() throws {
        guard canSave else { throw LauncherAIError("Could not save the prompt.") }
        do {
            try JSONEncoder().encode(prompts).write(to: file, options: .atomic)
        } catch {
            Log.app.error("Could not save a prompt: \(error.localizedDescription, privacy: .public)")
            throw LauncherAIError("Could not save the prompt.")
        }
    }
}
