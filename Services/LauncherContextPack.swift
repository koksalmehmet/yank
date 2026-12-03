// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
@preconcurrency import ApplicationServices
import Foundation

struct ContextPackPart: Identifiable, Equatable, Sendable {
    let id: UUID
    var heading: String
    var source: String
    var body: String
    let readAuthorization: AppLockController.ReadAuthorization?

    var isClipboardDerived: Bool { readAuthorization != nil }

    init(
        id: UUID = UUID(),
        heading: String,
        source: String,
        body: String,
        readAuthorization: AppLockController.ReadAuthorization? = nil
    ) {
        self.id = id
        self.heading = heading
        self.source = source
        self.body = body
        self.readAuthorization = readAuthorization
    }
}

struct ContextPackDocument: Equatable, Sendable {
    struct Displayed: Equatable, Sendable {
        let parts: [ContextPackPart]
        let text: String
        let hidden: Int
        let sizeLabel: String
    }

    var parts: [ContextPackPart]
    var hideSecrets: Bool

    var markdown: String {
        Self.formatMarkdown(parts)
    }

    func displayed() -> Displayed {
        let shownParts: [ContextPackPart]
        let hidden: Int
        if hideSecrets {
            let fields = parts.flatMap { [$0.heading, $0.source, $0.body] }
            let redacted = LauncherRedactor.redact(fields)
            shownParts = parts.enumerated().map { index, part in
                let base = index * 3
                return ContextPackPart(
                    id: part.id,
                    heading: redacted.parts[base],
                    source: redacted.parts[base + 1],
                    body: redacted.parts[base + 2],
                    readAuthorization: part.readAuthorization
                )
            }
            hidden = redacted.redaction.count
        } else {
            shownParts = parts
            hidden = 0
        }
        let text = Self.formatMarkdown(shownParts)
        return Displayed(parts: shownParts, text: text, hidden: hidden, sizeLabel: Self.sizeLabel(for: text))
    }

    var sizeLabel: String {
        displayed().sizeLabel
    }

    private static func formatMarkdown(_ parts: [ContextPackPart]) -> String {
        parts.map { part in
            "## \(part.heading)\nSource: \(part.source)\n\n\(part.body)"
        }.joined(separator: "\n\n")
    }

    private static func sizeLabel(for text: String) -> String {
        let characters = text.count.formatted()
        return "\(characters) characters · \(byteLabel(text.utf8.count))"
    }

    private static func byteLabel(_ bytes: Int) -> String {
        if bytes < 1_024 { return "\(bytes.formatted()) bytes" }
        let kilobytes = Double(bytes) / 1_024
        return kilobytes.formatted(.number.precision(.fractionLength(1))) + " KB"
    }
}

@MainActor
enum ContextPackReader {
    nonisolated static let maximumFileCharacters = 48_000
    private nonisolated static let maxUTF8BytesPerCharacter = 4
    private nonisolated static let maximumFileBytes = maximumFileCharacters * maxUTF8BytesPerCharacter
    private nonisolated static let probeLength = 8_192
    private nonisolated static let readChunkSize = 32_768
    private static let messagingTimeout: Float = 0.15

    static func selection(source: String, text: String) -> ContextPackPart {
        ContextPackPart(heading: "Selection", source: source, body: text)
    }

    static func accessibilityNotice(for app: NSRunningApplication) -> ContextPackPart {
        ContextPackPart(
            heading: "Selection",
            source: app.localizedName ?? "App",
            body: "Allow Accessibility to read selected text."
        )
    }

    static func clip(
        _ clip: ClipboardItem,
        text: String,
        readAuthorization: AppLockController.ReadAuthorization
    ) -> ContextPackPart {
        let source = [clip.sourceApp, clip.age(asOf: .now)].compactMap { $0 }.joined(separator: " · ")
        let body = text.allSatisfy(\.isWhitespace) ? "This clip has no text." : text
        return ContextPackPart(
            heading: "Clip",
            source: source.isEmpty ? "Clipboard" : source,
            body: body,
            readAuthorization: readAuthorization
        )
    }

    nonisolated static func loadFile(at url: URL) async -> ContextPackPart {
        await Task.detached(priority: .userInitiated) {
            Self.readFilePart(at: url)
        }.value
    }

    private nonisolated static func readFilePart(at url: URL) -> ContextPackPart {
        let source = homeLabel(url)
        let body: String
        if url.hasDirectoryPath {
            body = "Folder"
        } else {
            body = readText(at: url)
        }
        return ContextPackPart(heading: "File", source: source, body: body)
    }

    static func frontmost(app: NSRunningApplication?) -> ContextPackPart {
        let name = app?.localizedName ?? "Unknown app"
        let window = app.flatMap(windowTitle(of:)) ?? ""
        let body = window.isEmpty ? name : "\(name)\n\(window)"
        return ContextPackPart(heading: "Frontmost", source: name, body: body)
    }

    static func shelfFiles() -> [URL] {
        let shelf = FileShelf()
        return shelf.items.map(\.url)
    }

    private static func windowTitle(of app: NSRunningApplication) -> String? {
        guard AXIsProcessTrusted() else { return nil }
        let application = AXUIElementCreateApplication(app.processIdentifier)
        guard AXUIElementSetMessagingTimeout(application, messagingTimeout) == .success,
              let window = FocusedInputFrameProvider.elementAttribute(application, kAXFocusedWindowAttribute as CFString)
        else { return nil }
        guard AXUIElementSetMessagingTimeout(window, messagingTimeout) == .success else { return nil }
        return FocusedInputFrameProvider.stringAttribute(window, kAXTitleAttribute as CFString)
    }

    private nonisolated static func readText(at url: URL) -> String {
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer {
                do {
                    try handle.close()
                } catch {
                    Log.app.warning("Could not close a file after packing it.")
                }
            }
            let probe = try handle.read(upToCount: probeLength) ?? Data()
            if probe.contains(0) { return "This file isn’t text." }
            let readLimit = maximumFileBytes + 1
            var data = Data()
            data.reserveCapacity(min(readLimit, probe.count + readChunkSize))
            data.append(probe)
            while data.count < readLimit {
                let remaining = readLimit - data.count
                let chunk = try handle.read(upToCount: min(readChunkSize, remaining)) ?? Data()
                if chunk.isEmpty { break }
                data.append(chunk)
            }
            let truncatedByBytes = data.count > maximumFileBytes
            let rawPrefix = truncatedByBytes ? data.prefix(maximumFileBytes) : data
            let validBytes = truncatedByBytes ? trimIncompleteTrailingUTF8(Data(rawPrefix)) : rawPrefix
            guard let text = String(data: validBytes, encoding: .utf8) else { return "This file isn’t text." }
            if text.count > maximumFileCharacters {
                return String(text.prefix(maximumFileCharacters)) + "\n…"
            }
            if truncatedByBytes {
                return text + "\n…"
            }
            return text
        } catch {
            Log.app.warning("Could not read a file for the context pack: \(error.localizedDescription, privacy: .public)")
            return "Could not read this file."
        }
    }

    private nonisolated static func trimIncompleteTrailingUTF8(_ data: Data) -> Data {
        guard !data.isEmpty else { return data }
        let end = data.endIndex
        var start = end
        var continuationCount = 0
        while start > data.startIndex, continuationCount < 3 {
            let previous = data.index(before: start)
            if (data[previous] & 0b1100_0000) == 0b1000_0000 {
                start = previous
                continuationCount += 1
            } else {
                break
            }
        }
        guard start > data.startIndex else { return data }
        let leadIndex = data.index(before: start)
        let lead = data[leadIndex]
        let expectedLength: Int
        if lead < 0x80 {
            expectedLength = 1
        } else if (lead & 0b1110_0000) == 0b1100_0000 {
            expectedLength = 2
        } else if (lead & 0b1111_0000) == 0b1110_0000 {
            expectedLength = 3
        } else if (lead & 0b1111_1000) == 0b1111_0000 {
            expectedLength = 4
        } else {
            return data
        }
        return (1 + continuationCount) < expectedLength ? data[..<leadIndex] : data
    }

    private nonisolated static func homeLabel(_ url: URL) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
        let path = url.standardizedFileURL.path
        if path == home { return "~" }
        if path.hasPrefix(home + "/") { return "~" + path.dropFirst(home.count) }
        return path
    }
}
