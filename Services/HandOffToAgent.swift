// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
import UniformTypeIdentifiers

/// Sends what is on the clipboard to Claude Code or Codex as the first prompt of a session in the person's
/// terminal. The prompt is written to a file only the person can read. A small script reads that file into one
/// argument and deletes it, so the content is never part of a shell command line.
@MainActor
final class HandOffToAgent: NSObject {
    private static let folderKey = "handOffFolder"
    private static let staleAge: TimeInterval = 24 * 60 * 60
    /// The prompt and picture files are removed this long after the terminal was asked to open.
    private static let fileLifetime: Duration = .seconds(60)
    /// A longer clipboard is cut, as the operating system limits arguments and environment to about 1 MB.
    private static let maxClipboardBytes = 200_000
    /// The first line is fixed, so the prompt can never start with "-" and be read as a flag.
    private static let promptIntro = "From Yank:\nI copied this on my Mac. Read it, then ask me what I want done with it."

    private let directory: URL
    private let hud = YankActionHUD()
    private var chosen: AgentCLI?

    init(directory: URL) {
        self.directory = directory
    }

    func run() async {
        let location: AgentCLILocation?
        if let remembered = AgentCLILocator.remembered() {
            location = remembered
        } else {
            location = await AgentCLILocator.locate()
        }
        guard let location, !location.executables.isEmpty else {
            say("No Claude Code or Codex found on this Mac")
            return
        }
        guard let agent = chooseAgent(from: AgentCLI.allCases.filter { location.executables[$0] != nil }),
              let executable = location.executables[agent], let folder = chooseFolder() else { return }
        var files: [URL] = []
        do {
            try prepareDirectory()
            let prompt = try promptText()
            files += prompt.pictureFile.map { [$0] } ?? []
            let script = try writeScript(prompt: prompt.text, folder: folder, executable: executable,
                                         searchPath: location.searchPath)
            files += [script.script, script.promptFile]
            guard NSWorkspace.shared.open(script.script) else {
                removeFiles(files)
                say("Could not open the terminal")
                return
            }
            let written = files
            Task { [weak self] in
                do { try await Task.sleep(for: Self.fileLifetime) } catch { return }
                self?.removeFiles(written)
            }
        } catch let failure as HandOffError {
            removeFiles(files)
            say(failure.message)
        } catch {
            Log.app.warning("Could not hand a clip to an agent.")
            removeFiles(files)
            say("Could not hand this to \(agent.title)")
        }
    }

    /// Removes the files this hand-off wrote, whichever of them the script has not already removed.
    private func removeFiles(_ files: [URL]) {
        for file in files where FileManager.default.fileExists(atPath: file.path) {
            do {
                try FileManager.default.removeItem(at: file)
            } catch {
                Log.app.warning("Could not remove a hand-off file.")
            }
        }
    }

    private struct HandOffError: Error {
        let message: String
    }

    private func say(_ message: String) {
        hud.show(.init(message: message), on: nil)
    }

    private func chooseAgent(from agents: [AgentCLI]) -> AgentCLI? {
        guard agents.count > 1 else { return agents.first }
        chosen = nil
        let menu = NSMenu(title: "Hand off to")
        for agent in agents {
            let item = NSMenuItem(title: agent.title, action: #selector(pick(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = agent.rawValue
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
        return chosen
    }

    @objc private func pick(_ item: NSMenuItem) {
        chosen = (item.representedObject as? String).flatMap(AgentCLI.init(rawValue:))
    }

    private func chooseFolder() -> URL? {
        let panel = NSOpenPanel()
        panel.title = "Choose a folder for the session"
        panel.prompt = "Start"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        if let saved = UserDefaults.standard.string(forKey: Self.folderKey) {
            panel.directoryURL = URL(fileURLWithPath: saved, isDirectory: true)
        }
        NSApp.activate()
        guard panel.runModal() == .OK, let folder = panel.url else { return nil }
        UserDefaults.standard.set(folder.path, forKey: Self.folderKey)
        return folder
    }

    private func prepareDirectory() throws {
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        let cutoff = Date().addingTimeInterval(-Self.staleAge)
        for file in try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.contentModificationDateKey]
        ) {
            let modified = try file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            if let modified, modified < cutoff { try FileManager.default.removeItem(at: file) }
        }
    }

    /// The prompt: what was copied, where it came from, and the path of a picture when the clipboard holds one.
    private func promptText() throws -> (text: String, pictureFile: URL?) {
        let board = NSPasteboard.general
        let held = Set((board.types ?? []).map(\.rawValue))
        guard held.isDisjoint(with: ConcealedPasteboardType.privateTypes.union([ConcealedPasteboardType.transient])) else {
            throw HandOffError(message: "The clipboard holds something private, so Yank did not hand it off")
        }
        var parts: [ContextPackPart] = []
        if let text = board.string(forType: .string), !text.isEmpty {
            parts.append(ContextPackPart(heading: "Clipboard", source: "Clipboard",
                                         body: Self.cut(text, toBytes: Self.maxClipboardBytes)))
        }
        var picture = ""
        var pictureFile: URL?
        if let png = pictureData(on: board) {
            let file = directory.appendingPathComponent("\(UUID().uuidString).png")
            try png.write(to: file, options: .atomic)
            pictureFile = file
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            picture = "\n\nA picture I copied is saved at \(file.path)."
        }
        guard !parts.isEmpty || !picture.isEmpty else { throw HandOffError(message: "Nothing on the clipboard to hand off") }
        parts.append(ContextPackReader.frontmost(app: NSWorkspace.shared.frontmostApplication))
        return (Self.promptIntro + "\n\n" + ContextPackReader.markdown(parts) + picture, pictureFile)
    }

    /// The start of `text` that fits in `limit` UTF-8 bytes, cut between two characters.
    private static func cut(_ text: String, toBytes limit: Int) -> String {
        guard text.utf8.count > limit else { return text }
        var end = text.utf8.index(text.utf8.startIndex, offsetBy: limit)
        while end > text.startIndex {
            if let head = String(text.utf8[..<end]) { return head }
            end = text.utf8.index(before: end)
        }
        return ""
    }

    private func pictureData(on board: NSPasteboard) -> Data? {
        if let png = board.data(forType: .png) { return png }
        guard let tiff = board.data(forType: .tiff), let image = NSBitmapImageRep(data: tiff) else { return nil }
        return image.representation(using: .png, properties: [:])
    }

    private func writeScript(prompt: String, folder: URL, executable: URL,
                             searchPath: String) throws -> (script: URL, promptFile: URL) {
        let name = UUID().uuidString
        let promptFile = directory.appendingPathComponent(name + ".prompt")
        try Data(prompt.utf8).write(to: promptFile, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: promptFile.path)
        let script = directory.appendingPathComponent(name + ".command")
        let body = """
        #!/bin/zsh
        prompt=$(cat \(ShellQuote.quoted(promptFile.path)))
        rm -f \(ShellQuote.quoted(promptFile.path)) "$0"
        cd \(ShellQuote.quoted(folder.path)) || exit 1
        PATH=\(ShellQuote.quoted(searchPath)) exec \(ShellQuote.quoted(executable.path)) "$prompt"
        """
        try Data(body.utf8).write(to: script, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        return (script, promptFile)
    }
}
