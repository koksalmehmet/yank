// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

enum YankFolderScan {
    static func emptyMessage(named query: String, in folder: String) -> String {
        "No files named “\(query)” in \(folder)"
    }

    static func files(
        named query: String, in folder: URL, paths: YankPlanFiles
    ) throws -> [URL] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard YankToolManifest.isLine(needle) else { throw YankPlanError("Search is missing.") }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw YankPlanError("Choose a folder to search.")
        }
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .isPackageKey, .isHiddenKey]
        guard let enumerator = FileManager.default.enumerator(
            at: folder, includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles, .skipsPackageDescendants],
            errorHandler: { _, error in
                Log.app.debug("Skipped a folder entry while scanning: \(error.localizedDescription, privacy: .private)")
                return true
            }
        ) else {
            throw YankPlanError("Could not read the folder.")
        }
        var matches: [URL] = []
        for case let url as URL in enumerator {
            if Task.isCancelled { throw CancellationError() }
            let name = url.lastPathComponent
            let values: URLResourceValues
            do {
                values = try url.resourceValues(forKeys: keys)
            } catch {
                Log.app.debug("Skipped a folder entry whose type could not be read.")
                continue
            }
            if values.isHidden == true || values.isSymbolicLink == true || name.hasPrefix(".") {
                enumerator.skipDescendants()
            } else if values.isPackage == true {
                enumerator.skipDescendants()
            } else if values.isRegularFile == true, name.range(of: needle, options: .caseInsensitive) != nil {
                do {
                    let checked = try paths.checked(url)
                    if checked.pathComponents.starts(with: folder.standardizedFileURL.pathComponents) {
                        matches.append(checked)
                    }
                } catch {
                    Log.app.debug("Skipped a scanned file whose location could not be verified.")
                }
            }
        }
        return matches
    }
}
