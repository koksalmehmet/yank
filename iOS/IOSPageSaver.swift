// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation
import UniformTypeIdentifiers

enum IOSPageSaveError: Error, Equatable {
    case invalidAddress
    case unreachable
    case unavailable

    var message: String {
        switch self {
        case .invalidAddress: "That is not a web address."
        case .unreachable: "Yank couldn’t reach that page."
        case .unavailable: "Yank couldn’t save that page."
        }
    }
}

/// Saves a web address to Saved. A page is fetched here, on the device that saves it, and kept as its address,
/// its title and its readable text. An address that serves a PDF, an image or another file becomes a Saved file.
@MainActor
struct IOSPageSaver {
    let store: IOSSavedStore

    private static let maxPageBytes: UInt64 = 8 * 1_024 * 1_024
    private static let maxFileBytes: UInt64 = 256 * 1_024 * 1_024
    private static let timeout: TimeInterval = 30
    private static let readableTypes: Set<String> = ["text/html", "application/xhtml+xml", "text/plain"]

    /// The address as it is kept: web scheme and host in lower case, no fragment. Nil when it is not a web address.
    static func normalized(_ text: String) -> String? {
        SavedRecord.normalizedWebAddress(text)
    }

    func saveText(_ text: String) async throws {
        if let address = Self.normalized(text) {
            do {
                try await save(address: address)
            } catch .unreachable {
                _ = try keepAddressOnly(address)
            }
        } else {
            _ = try saveNote(text)
        }
    }

    func saveImage(_ data: Data) async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try data.write(to: file, options: .completeFileProtectionUntilFirstUserAuthentication)
        defer { remove(file) }
        _ = try await store.addFile(at: file, fileName: "Image.png", mimeType: "image/png", origin: "save")
    }

    /// Saves the page at `text`, or updates the record a saved copy of it already has.
    @discardableResult
    func save(address text: String) async throws(IOSPageSaveError) -> SavedRecord {
        guard let address = Self.normalized(text), let url = URL(string: address) else { throw .invalidAddress }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = Self.timeout
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        let downloaded: URL
        let response: URLResponse
        do {
            (downloaded, response) = try await session.download(for: URLRequest(url: url))
        } catch {
            clipStoreLog.error("Could not fetch a page to save.")
            throw .unreachable
        }
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            remove(downloaded)
            throw .unreachable
        }
        let mime = response.mimeType?.lowercased() ?? ""
        do {
            if Self.readableTypes.contains(mime) {
                return try await savePage(address: address, from: downloaded, response: response,
                                          isHTML: mime != "text/plain")
            }
            return try await saveFile(from: downloaded, response: response, url: url)
        } catch {
            remove(downloaded)
            clipStoreLog.error("Could not keep a fetched page.")
            throw .unavailable
        }
    }

    /// Imports what the share sheet queued and returns how many entries became Saved items. A page that cannot
    /// be fetched is still kept, by its address.
    func importQueued(from inbox: IOSSavedInbox) async -> Int {
        let entries: [IOSSavedInbox.Entry]
        do {
            entries = try inbox.pending()
        } catch {
            clipStoreLog.error("Could not read the Saved inbox.")
            return 0
        }
        var imported = 0
        for entry in entries {
            let outcome: ImportOutcome
            do {
                outcome = try await importEntry(entry, from: inbox)
            } catch {
                clipStoreLog.error("Could not import a shared item into Saved.")
                continue
            }
            if outcome == .imported { imported += 1 }
            do {
                try inbox.remove(entry)
            } catch {
                clipStoreLog.error("Could not clear an imported item from the Saved inbox.")
            }
        }
        return imported
    }

    /// What became of a queued entry that was read without a failure. An entry that fails is left in the inbox
    /// to be tried again the next time the app is in front.
    private enum ImportOutcome {
        case imported
        /// Already saved, or an address that can never be saved, so there is nothing to try again.
        case dropped
    }

    private func importEntry(_ entry: IOSSavedInbox.Entry, from inbox: IOSSavedInbox) async throws -> ImportOutcome {
        switch entry.kind {
        case .page:
            guard let address = entry.address else { return .dropped }
            do throws(IOSPageSaveError) {
                try await save(address: address)
                return .imported
            } catch {
                if error == .invalidAddress { return .dropped }
                return try keepAddressOnly(address) ? .imported : .dropped
            }
        case .note:
            let text = try String(contentsOf: inbox.payloadURL(for: entry), encoding: .utf8)
            return try saveNote(text) ? .imported : .dropped
        case .file:
            _ = try await store.addFile(
                at: inbox.payloadURL(for: entry), fileName: entry.fileName ?? "File",
                mimeType: entry.mimeType ?? "", origin: "share"
            )
            return .imported
        }
    }

    private func saveNote(_ text: String) throws -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(utf8Bytes: SavedRecord.maxNoteBytes)
        try store.loadIfNeeded()
        guard !trimmed.isEmpty, !store.records.contains(where: { $0.kind == .note && $0.text == trimmed }) else { return false }
        try store.save(.note(text: trimmed, now: IOSSavedStore.now(), deviceOrigin: DeviceIdentity.current,
                             deviceName: IOSDeviceWords.name))
        return true
    }

    /// Keeps a page that could not be fetched as its address alone. Returns false when it is already saved.
    private func keepAddressOnly(_ text: String) throws -> Bool {
        try store.loadIfNeeded()
        guard let address = Self.normalized(text),
              !store.savedForSync.contains(where: { !$0.isDeleted && $0.kind == .page && $0.address == address })
        else { return false }
        try store.save(.page(address: address, title: "", hasText: false, now: IOSSavedStore.now(),
                             deviceOrigin: DeviceIdentity.current, deviceName: IOSDeviceWords.name))
        return true
    }

    private func savePage(address: String, from file: URL, response: URLResponse,
                          isHTML: Bool) async throws -> SavedRecord {
        defer { remove(file) }
        try store.loadIfNeeded()
        var title = ""
        var text = ""
        let size = (try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? UInt64) ?? 0
        if size <= Self.maxPageBytes {
            let encodingName = response.textEncodingName
            (title, text) = try await Task.detached { () throws -> (String, String) in
                let html = Self.string(from: try Data(contentsOf: file), encodingName: encodingName)
                guard isHTML else { return ("", html.trimmingCharacters(in: .whitespacesAndNewlines)) }
                let page = IOSReadableText.extract(from: html)
                return (page.title, page.text)
            }.value
        }
        let keepsText = !text.isEmpty && text.utf8.count <= SavedRecord.maxPageTextBytes
        let now = IOSSavedStore.now()
        let existing = store.savedForSync.first { !$0.isDeleted && $0.kind == .page && $0.address == address }
        var record = existing ?? .page(address: address, title: title, hasText: keepsText, now: now,
                                       deviceOrigin: DeviceIdentity.current, deviceName: IOSDeviceWords.name)
        if existing != nil {
            record.set(.title, .string(title), now: now)
            record.set(.hasText, .boolean(keepsText), now: now)
            record.set(.name, .string(title.isEmpty ? address : title), now: now)
        }
        if keepsText { try store.writeFile(Data(text.utf8), id: record.id, name: .text) }
        try store.save(record)
        return record
    }

    private func saveFile(from file: URL, response: URLResponse, url: URL) async throws -> SavedRecord {
        let size = (try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? UInt64) ?? 0
        guard size > 0, size <= Self.maxFileBytes else { throw CocoaError(.fileReadTooLarge) }
        let name = response.suggestedFilename ?? url.lastPathComponent
        // The type comes from the file name, never from what the website says it served.
        let type = UTType(filenameExtension: (name as NSString).pathExtension)?.preferredMIMEType ?? ""
        return try await store.addFile(at: file, fileName: name, mimeType: type, origin: "save")
    }

    private func remove(_ file: URL) {
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        do {
            try FileManager.default.removeItem(at: file)
        } catch {
            clipStoreLog.error("Could not remove a fetched page file.")
        }
    }

    private nonisolated static func string(from data: Data, encodingName: String?) -> String {
        if let encodingName {
            let encoding = CFStringConvertEncodingToNSStringEncoding(CFStringConvertIANACharSetNameToEncoding(encodingName as CFString))
            if let decoded = String(data: data, encoding: String.Encoding(rawValue: encoding)) { return decoded }
        }
        return String(decoding: data, as: UTF8.self)
    }
}
