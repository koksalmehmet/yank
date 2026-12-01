// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit

actor LauncherScripts {
    private static func folder(create: Bool) throws -> URL {
        try FileManager.default.url(for: .applicationScriptsDirectory, in: .userDomainMask,
                                    appropriateFor: nil, create: create)
    }

    func scan() -> [LauncherIntegration.Result] {
        let openFolder = LauncherIntegration.scripts.result(
            id: "openFolder", title: "Open Scripts Folder", symbol: "folder", action: .open
        ) { await self.openFolder() }
        var results = [openFolder]
        do {
            let urls = try FileManager.default.contentsOfDirectory(
                at: Self.folder(create: false), includingPropertiesForKeys: [.isSymbolicLinkKey], options: .skipsHiddenFiles
            )
            for url in urls {
                try Task.checkCancellation()
                guard (try? Self.task(at: url)) != nil else { continue }
                results.append(LauncherIntegration.scripts.result(
                    title: url.lastPathComponent, symbol: "doc.text", action: .run
                ) { await self.run(url) })
            }
        } catch is CancellationError {
            return []
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return results
        } catch {
            Log.app.warning("Could not read the launcher scripts folder.")
        }
        return results
    }

    func openFolder() -> Bool {
        do {
            return try NSWorkspace.shared.open(Self.folder(create: true))
        } catch {
            return false
        }
    }

    private static func task(at url: URL) throws -> NSUserScriptTask? {
        guard try url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else { return nil }
        let task = try NSUserScriptTask(url: url)
        return task is NSUserAppleScriptTask || task is NSUserUnixTask ? task : nil
    }

    private func run(_ url: URL) async -> Bool {
        do {
            guard let task = try Self.task(at: URL(fileURLWithPath: url.path)) else { return false }
            try await task.execute()
            return true
        } catch {
            return false
        }
    }
}
