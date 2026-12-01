// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
import SQLite3

enum LauncherBrowser: String, CaseIterable, Sendable {
    case chrome = "com.google.Chrome"
    case chromium = "org.chromium.Chromium"
    case edge = "com.microsoft.edgemac"
    case brave = "com.brave.Browser"
    case arc = "company.thebrowser.Browser"
    case vivaldi = "com.vivaldi.Vivaldi"
    case opera = "com.operasoftware.Opera"
    case helium = "net.imput.helium"
    case safari = "com.apple.Safari"
    case firefox = "org.mozilla.firefox"
    case zen = "app.zen-browser.zen"

    var bookmarkDirectory: String? {
        switch self {
        case .chrome: "Google/Chrome"
        case .chromium: "Chromium"
        case .edge: "Microsoft Edge"
        case .brave: "BraveSoftware/Brave-Browser"
        case .arc: "Arc/User Data"
        case .vivaldi: "Vivaldi"
        case .opera: rawValue
        case .helium: rawValue
        case .safari, .firefox, .zen: nil
        }
    }
}

actor LauncherBookmarks {
    private static let profiles = ["Default"] + (1...9).map { "Profile \($0)" }
    private static let snapshotAttempts = 3

    private struct File: Decodable {
        let roots: [String: Node]
    }

    private struct Node: Decodable {
        let type: String?
        let name: String?
        let url: String?
        let children: [Node]?
    }

    private struct SafariNode: Decodable {
        struct URI: Decodable {
            let title: String?
        }

        let type: String?
        let name: String?
        let uri: URI?
        let address: String?
        let children: [SafariNode]?

        enum CodingKeys: String, CodingKey {
            case type = "WebBookmarkType"
            case name = "Title"
            case uri = "URIDictionary"
            case address = "URLString"
            case children = "Children"
        }
    }

    private struct FileVersion: Equatable {
        let info: stat

        static func == (lhs: Self, rhs: Self) -> Bool {
            let left = lhs.info
            let right = rhs.info
            return left.st_dev == right.st_dev && left.st_ino == right.st_ino && left.st_size == right.st_size
                && left.st_mtimespec.tv_sec == right.st_mtimespec.tv_sec
                && left.st_mtimespec.tv_nsec == right.st_mtimespec.tv_nsec
                && left.st_ctimespec.tv_sec == right.st_ctimespec.tv_sec
                && left.st_ctimespec.tv_nsec == right.st_ctimespec.tv_nsec
        }
    }

    func scan() -> [LauncherIntegration.Result] {
        // realpath keeps /private, which resolvingSymlinksInPath strips and O_NOFOLLOW_ANY then refuses.
        let home = Self.realPath(of: FileManager.default.homeDirectoryForCurrentUser)
        let support = home.appendingPathComponent("Library/Application Support", isDirectory: true)
        var results: [LauncherIntegration.Result] = []
        for browser in LauncherBrowser.allCases {
            guard !Task.isCancelled else { return [] }
            guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: browser.rawValue) else { continue }
            do {
                switch browser {
                case .safari:
                    results += try safariBookmarks(in: home, app: app)
                case .firefox, .zen:
                    let directory = browser == .firefox ? "Firefox/Profiles" : "zen/Profiles"
                    results += try placesBookmarks(in: support.appendingPathComponent(directory, isDirectory: true), app: app)
                default:
                    if let directory = browser.bookmarkDirectory {
                        results += try chromiumBookmarks(in: support.appendingPathComponent(directory, isDirectory: true), app: app)
                    }
                }
            } catch is CancellationError {
                return []
            } catch let error as POSIXError where error.code == .ENOENT {
                continue
            } catch {
                Log.app.warning("Could not read a browser’s launcher bookmarks.")
            }
        }
        return results
    }

    private func chromiumBookmarks(in directory: URL, app: URL) throws -> [LauncherIntegration.Result] {
        var results: [LauncherIntegration.Result] = []
        let decoder = JSONDecoder()
        for profile in Self.profiles {
            try Task.checkCancellation()
            let file = directory.appendingPathComponent(profile, isDirectory: true).appendingPathComponent("Bookmarks")
            do {
                guard let source = try Self.openBookmarkFile(file), let data = try source.handle.readToEnd() else { continue }
                let bookmarks = try decoder.decode(File.self, from: data)
                var nodes = Array(bookmarks.roots.values)
                while let node = nodes.popLast() {
                    try Task.checkCancellation()
                    nodes.append(contentsOf: node.children ?? [])
                    if node.type == "url", let address = node.url,
                       let result = bookmark(title: node.name, address: address, app: app, profile: profile) {
                        results.append(result)
                    }
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                Log.app.warning("Could not read a browser’s launcher bookmarks.")
            }
        }
        return results
    }

    nonisolated static func canReadSafariBookmarks() -> Bool {
        let home = realPath(of: FileManager.default.homeDirectoryForCurrentUser)
        do {
            _ = try openBookmarkFile(safariBookmarkFile(in: home))
        } catch let error as POSIXError where error.code == .EPERM || error.code == .EACCES {
            return false
        } catch {
            Log.app.warning("Could not check Safari bookmarks access.")
        }
        return true
    }

    private static func safariBookmarkFile(in home: URL) -> URL {
        home.appendingPathComponent("Library/Safari/Bookmarks.plist")
    }

    private func safariBookmarks(in home: URL, app: URL) throws -> [LauncherIntegration.Result] {
        let file = Self.safariBookmarkFile(in: home)
        let handle: FileHandle
        do {
            guard let bookmark = try Self.openBookmarkFile(file) else { return [] }
            handle = bookmark.handle
        } catch let error as POSIXError where error.code == .EPERM {
            return [LauncherIntegration.bookmarks.result(
                id: "safari-full-disk-access", title: "Allow Full Disk Access for Safari bookmarks",
                keywords: ["Privacy & Security", "System Settings"], symbol: "lock.shield", action: .open
            ) {
                YankPermissions.shared.requestFullDiskAccess()
            }]
        }

        guard let data = try handle.readToEnd() else { return [] }
        var nodes = [try PropertyListDecoder().decode(SafariNode.self, from: data)]
        var results: [LauncherIntegration.Result] = []
        while let node = nodes.popLast() {
            try Task.checkCancellation()
            if node.name == "com.apple.ReadingList" { continue }
            nodes.append(contentsOf: node.children ?? [])
            if node.type == "WebBookmarkTypeLeaf", let address = node.address,
               let result = bookmark(title: node.uri?.title, address: address, app: app) {
                results.append(result)
            }
        }
        return results
    }

    private func placesBookmarks(in directory: URL, app: URL) throws -> [LauncherIntegration.Result] {
        let descriptor = open(directory.path, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW_ANY)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard let profiles = fdopendir(descriptor) else {
            let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            close(descriptor)
            throw error
        }
        defer { closedir(profiles) }

        var results: [LauncherIntegration.Result] = []
        while true {
            try Task.checkCancellation()
            errno = 0
            guard let entry = readdir(profiles) else {
                guard errno == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                return results
            }
            let profile = entry.pointee
            guard profile.d_type == DT_DIR || profile.d_type == DT_UNKNOWN,
                  let name = withUnsafeBytes(of: profile.d_name, {
                      String(bytes: $0.prefix(Int(profile.d_namlen)), encoding: .utf8)
                  }), name != ".", name != ".." else { continue }
            do {
                results += try readPlaces(in: directory.appendingPathComponent(name, isDirectory: true), app: app)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                Log.app.warning("Could not read a browser’s launcher bookmarks.")
            }
        }
    }

    private func readPlaces(in profile: URL, app: URL) throws -> [LauncherIntegration.Result] {
        let manager = FileManager.default
        let database = profile.appendingPathComponent("places.sqlite")
        let wal = profile.appendingPathComponent("places.sqlite-wal")
        for _ in 0..<Self.snapshotAttempts {
            try Task.checkCancellation()
            guard let source = try Self.openBookmarkFile(database) else { return [] }
            let sourceWAL = try Self.openBookmarkFile(wal)
            let directory = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try manager.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer {
                do {
                    try manager.removeItem(at: directory)
                } catch {
                    Log.app.warning("Could not remove a browser bookmark snapshot.")
                }
            }

            let snapshot = directory.appendingPathComponent(database.lastPathComponent)
            try copyPlacesFile(source.handle, to: snapshot)
            if let sourceWAL {
                try copyPlacesFile(sourceWAL.handle, to: directory.appendingPathComponent(wal.lastPathComponent))
            }
            guard try Self.openBookmarkFile(database)?.version == source.version,
                  try Self.openBookmarkFile(wal)?.version == sourceWAL?.version else { continue }
            return try queryPlaces(snapshot, app: app, profile: profile.lastPathComponent)
        }
        throw POSIXError(.EBUSY)
    }

    private static func realPath(of url: URL) -> URL {
        guard let resolved = realpath(url.path, nil) else { return url }
        defer { free(resolved) }
        return URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
    }

    private static func openBookmarkFile(_ file: URL) throws -> (handle: FileHandle, version: FileVersion)? {
        let descriptor = open(file.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY)
        guard descriptor >= 0 else {
            let error = POSIXErrorCode(rawValue: errno) ?? .EIO
            if error == .ENOENT || error == .ENOTDIR { return nil }
            throw POSIXError(error)
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { throw POSIXError(.EINVAL) }
        return (handle, FileVersion(info: info))
    }

    private func copyPlacesFile(_ source: FileHandle, to destination: URL) throws {
        if fclonefileat(source.fileDescriptor, AT_FDCWD, destination.path, UInt32(CLONE_NOOWNERCOPY)) == 0 { return }
        let cloneError = POSIXErrorCode(rawValue: errno) ?? .EIO
        guard cloneError == .ENOTSUP || cloneError == .EXDEV else { throw POSIXError(cloneError) }

        let target = open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, mode_t(S_IRUSR | S_IWUSR))
        guard target >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(target) }
        guard fcopyfile(source.fileDescriptor, target, nil, copyfile_flags_t(COPYFILE_DATA)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private func queryPlaces(_ file: URL, app: URL, profile: String) throws -> [LauncherIntegration.Result] {
        var database: OpaquePointer?
        defer { sqlite3_close(database) }
        // Read-write on the private copy: SQLite applies the copied WAL only when it can write beside it.
        guard sqlite3_open_v2(file.path, &database, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
            throw POSIXError(.EIO)
        }
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        let query = """
            SELECT b.title, p.url
            FROM moz_bookmarks AS b JOIN moz_places AS p ON p.id = b.fk
            WHERE b.type = 1
            """
        guard sqlite3_prepare_v2(database, query, -1, &statement, nil) == SQLITE_OK else { throw POSIXError(.EIO) }
        var results: [LauncherIntegration.Result] = []
        var status = sqlite3_step(statement)
        while status == SQLITE_ROW {
            try Task.checkCancellation()
            if let address = sqlite3_column_text(statement, 1),
               let result = bookmark(title: sqlite3_column_text(statement, 0).map { String(cString: $0) },
                                     address: String(cString: address), app: app, profile: profile) {
                results.append(result)
            }
            status = sqlite3_step(statement)
        }
        guard status == SQLITE_DONE else { throw POSIXError(.EIO) }
        return results
    }

    private func bookmark(title: String?, address: String, app: URL, profile: String? = nil) -> LauncherIntegration.Result? {
        guard let url = URL(string: address), url.scheme != nil else { return nil }
        let name = app.deletingPathExtension().lastPathComponent
        let title = title.flatMap { $0.isEmpty ? nil : $0 } ?? address
        var keywords = [name, address]
        if let profile { keywords.append(profile) }
        return LauncherIntegration.bookmarks.result(
            title: title, subtitle: "\(name) · \(address)", keywords: keywords, symbol: "bookmark", action: .open
        ) {
            do {
                _ = try await NSWorkspace.shared.open(
                    [url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration()
                )
                return true
            } catch {
                return false
            }
        }
    }
}
