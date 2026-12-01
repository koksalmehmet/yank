// SPDX-FileCopyrightText: 2026 Samir Patil and the Buffer contributors
// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only AND MIT

import CryptoKit
import Foundation

enum YankToolOrigin: String, Codable, Sendable {
    case own, model, shared
}

enum YankToolInputType: String, Codable, Sendable {
    case text, number, files
}

struct YankToolInput: Equatable, Sendable {
    let key: String
    let type: YankToolInputType
    let required: Bool
}

enum YankToolEntryKind: String, Codable, Sendable {
    case shell, applescript, javascript, shortcut

    static let maximumShortcutNameLength = 200
    static let fileTouch = "files"
    static let networkTouch = "network"

    var executable: URL {
        switch self {
        case .shell: URL(fileURLWithPath: "/bin/zsh")
        case .applescript: URL(fileURLWithPath: "/usr/bin/osascript")
        case .shortcut: URL(fileURLWithPath: "/usr/bin/shortcuts")
        case .javascript: URL(fileURLWithPath: "/usr/bin/false")
        }
    }

    func arguments(for entry: URL) -> [String] {
        switch self {
        case .shell: ["-f", entry.path]
        case .applescript: [entry.path]
        case .shortcut, .javascript: []
        }
    }

    func validateSource(_ source: String) throws {
        guard self == .shortcut else { return }
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let lines = source.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        guard (lines.count == 1 || (lines.count == 2 && lines[1].isEmpty)),
              YankToolManifest.isLine(trimmed), !trimmed.hasPrefix("-"),
              trimmed.count <= Self.maximumShortcutNameLength else {
            throw YankToolFormatError("A Shortcut tool names one Shortcut, on a single line.")
        }
    }

    func shortcutArguments(named name: String) -> [String] {
        ["run", name, "--input-path", "-", "--output-path", "-", "--output-type", "public.plain-text"]
    }
}

struct YankToolEntry: Equatable, Sendable {
    let kind: YankToolEntryKind
    let file: String
}

struct YankToolManifest: Equatable, Sendable {
    static let maximumSourceLength = 64_000

    let id: String
    let name: String
    let icon: String
    let keywords: [String]
    let description: String
    let inputs: [YankToolInput]
    let effect: YankActionEffect
    let touches: [String]
    let entry: YankToolEntry
    let origin: YankToolOrigin

    var needsReview: Bool { origin != .own }
    var requiresPerRunApproval: Bool { needsReview && entry.kind == .shortcut }

    func withOrigin(_ origin: YankToolOrigin) -> YankToolManifest {
        YankToolManifest(
            id: id, name: name, icon: icon, keywords: keywords, description: description, inputs: inputs,
            effect: effect, touches: touches, entry: entry, origin: origin
        )
    }

    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(Wire(self))
    }

    static func decode(_ data: Data, folderName: String) throws -> YankToolManifest {
        let manifest = try JSONDecoder().decode(Wire.self, from: data).manifest
        try manifest.validate(folderName: folderName)
        return manifest
    }

    static func decodeShared(_ data: Data) throws -> YankToolManifest {
        let manifest = try JSONDecoder().decode(Wire.self, from: data).manifest
        try manifest.validate(folderName: manifest.id)
        return manifest.withOrigin(.shared)
    }

    func validate(folderName: String) throws {
        guard id == folderName else { throw YankToolFormatError("The tool’s folder name must match its id.") }
        guard Self.isIdentifier(id), !YankCommandCatalog.reservedToolIDs.contains(id) else {
            throw YankToolFormatError("The tool id must be a short lowercase name that is not a built-in action.")
        }
        guard Self.isLine(name), Self.isLine(icon), Self.isSymbol(icon) else {
            throw YankToolFormatError("The tool needs a name and an SF Symbol.")
        }
        guard Self.isLine(description) else {
            throw YankToolFormatError("The tool needs a one-line description.")
        }
        guard keywords.allSatisfy(Self.isLine), Set(keywords).count == keywords.count else {
            throw YankToolFormatError("Keywords must be non-empty and unique.")
        }
        var keys: Set<String> = []
        for input in inputs {
            guard Self.isInputKey(input.key), keys.insert(input.key).inserted else {
                throw YankToolFormatError("Each input needs a unique short key.")
            }
        }
        guard touches.allSatisfy(Self.isLine) else {
            throw YankToolFormatError("Each touched item must be on one line.")
        }
        guard Self.isFileName(entry.file) else {
            throw YankToolFormatError("The entry file must stay inside the tool folder.")
        }
    }

    private static func isIdentifier(_ value: String) -> Bool {
        matches(value, #"^[a-z][a-z0-9-]{0,40}$"#)
    }

    private static func isInputKey(_ value: String) -> Bool {
        matches(value, #"^[a-z][a-z0-9_]{0,31}$"#)
    }

    private static func isSymbol(_ value: String) -> Bool {
        matches(value, #"^[A-Za-z][A-Za-z0-9.]{0,80}$"#)
    }

    private static func isFileName(_ value: String) -> Bool {
        value != "tool.json" && matches(value, #"^[A-Za-z0-9][A-Za-z0-9._-]{0,64}$"#)
    }

    static func isLine(_ value: String) -> Bool {
        !value.allSatisfy(\.isWhitespace) && !value.unicodeScalars.contains {
            switch $0.value {
            case 0x061C, 0x200E...0x200F, 0x2028...0x202E, 0x2066...0x2069: true
            default: $0.properties.generalCategory == .control
            }
        }
    }

    private static func matches(_ value: String, _ pattern: String) -> Bool {
        value.range(of: pattern, options: .regularExpression) != nil
    }
}

struct YankToolFormatError: LocalizedError, Equatable, Sendable {
    let message: String

    init(_ message: String) { self.message = message }

    var errorDescription: String? { message }
}

enum YankToolApproval {
    static func digest(manifest: Data, entry: Data) -> String {
        SHA256.hash(data: manifest + entry).map { String(format: "%02x", $0) }.joined()
    }
}

enum YankToolValue: Equatable, Sendable {
    case text(String), number(Double), files([String])

    func environmentText() throws -> String {
        switch self {
        case let .text(value): return value
        case let .number(value):
            if value.isFinite, value.rounded() == value, let whole = Int64(exactly: value) { return String(whole) }
            return String(value)
        case let .files(paths):
            let data = try JSONEncoder().encode(paths)
            guard let text = String(data: data, encoding: .utf8) else {
                throw YankToolFormatError("A file path could not be passed to the tool.")
            }
            return text
        }
    }

    fileprivate var json: YankToolJSON {
        switch self {
        case let .text(value): .text(value)
        case let .number(value): .number(value)
        case let .files(paths): .files(paths)
        }
    }
}

enum YankToolInputs {
    static func fromQuery(_ query: String, manifest: YankToolManifest) throws -> [String: YankToolValue] {
        var values: [String: YankToolValue] = [:]
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if let field = manifest.inputs.first(where: { $0.type == .text }) {
            if text.isEmpty {
                if field.required { throw YankPlanError("\(manifest.name) needs \(field.key).") }
            } else {
                values[field.key] = .text(text)
            }
        }
        for field in manifest.inputs where field.required && values[field.key] == nil {
            throw YankPlanError("\(manifest.name) needs \(field.key).")
        }
        return values
    }
}

struct YankToolInvocation: Equatable, Sendable {
    let executable: URL
    let arguments: [String]
    let environment: [String: String]
    let standardInput: Data

    static func make(
        kind: YankToolEntryKind, source: String, entry: URL, inputs: [String: YankToolValue],
        base: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> YankToolInvocation {
        var environment: [String: String] = [:]
        for key in ["PATH", "HOME", "TMPDIR", "LANG", "LC_ALL", "USER", "LOGNAME"] {
            if let value = base[key] { environment[key] = value }
        }
        var payload: [String: YankToolJSON] = [:]
        for key in inputs.keys.sorted() {
            guard let value = inputs[key], YankToolManifest.isLine(key),
                  key.range(of: #"^[A-Za-z][A-Za-z0-9_]{0,31}$"#, options: .regularExpression) != nil else {
                throw YankToolFormatError("An input key cannot be passed as an environment variable.")
            }
            environment["YANK_INPUT_\(key.uppercased())"] = try value.environmentText()
            payload[key] = value.json
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let arguments: [String]
        let executable: URL
        switch kind {
        case .javascript:
            throw YankToolFormatError("JavaScript runs inside Yank.")
        case .shortcut:
            try kind.validateSource(source)
            let name = source.trimmingCharacters(in: .whitespacesAndNewlines)
            executable = kind.executable
            arguments = kind.shortcutArguments(named: name)
        case .shell, .applescript:
            executable = kind.executable
            arguments = kind.arguments(for: entry)
        }
        return YankToolInvocation(
            executable: executable, arguments: arguments, environment: environment,
            standardInput: try encoder.encode(payload)
        )
    }
}

struct YankToolOutput: Equatable, Sendable {
    var text: String?
    var rows: [Row]?
    var clip: String?

    struct Row: Equatable, Sendable {
        var title: String
        var subtitle: String?
    }

    var planText: String? {
        if let text, !text.isEmpty { return text }
        if let clip, !clip.isEmpty { return clip }
        guard let rows, !rows.isEmpty else { return nil }
        return rows.map { row in
            row.subtitle.map { "\(row.title) — \($0)" } ?? row.title
        }.joined(separator: "\n")
    }

    static let maximumPlainText = 100_000

    static func parse(_ data: Data) throws -> YankToolOutput {
        guard !data.isEmpty else { return YankToolOutput() }
        do {
            return try JSONDecoder().decode(Wire.self, from: data).output
        } catch is DecodingError {
            return try plain(data)
        } catch {
            Log.app.debug("Could not read tool output as JSON.")
            return try plain(data)
        }
    }

    private static func plain(_ data: Data) throws -> YankToolOutput {
        guard let text = String(data: data, encoding: .utf8) else {
            throw YankPlanError("The tool’s output was not text.")
        }
        guard text.count <= maximumPlainText else { throw YankPlanError("The tool returned too much text.") }
        return YankToolOutput(text: text)
    }

    private struct Wire: Decodable {
        static let maximumText = 100_000
        static let maximumRows = 50

        let output: YankToolOutput

        enum CodingKeys: String, CodingKey, CaseIterable { case text, rows, clip }

        init(from decoder: Decoder) throws {
            let fields = try decoder.strictContainer(keyedBy: CodingKeys.self)
            let text = try fields.decodeIfPresent(String.self, forKey: .text)
            let clip = try fields.decodeIfPresent(String.self, forKey: .clip)
            let rows = try fields.decodeIfPresent([RowWire].self, forKey: .rows)
            if let text, text.count > Self.maximumText { throw YankPlanError("The tool returned too much text.") }
            if let clip, clip.count > Self.maximumText { throw YankPlanError("The tool returned too much text.") }
            if let rows, rows.count > Self.maximumRows { throw YankPlanError("The tool returned too many rows.") }
            output = YankToolOutput(text: text, rows: rows?.map(\.row), clip: clip)
        }
    }

    private struct RowWire: Decodable {
        let row: YankToolOutput.Row

        enum CodingKeys: String, CodingKey, CaseIterable { case title, subtitle }

        init(from decoder: Decoder) throws {
            let fields = try decoder.strictContainer(keyedBy: CodingKeys.self)
            let title = try fields.decode(String.self, forKey: .title)
            guard YankToolManifest.isLine(title) else {
                throw YankPlanError("A tool row needs a one-line title.")
            }
            let subtitle = try fields.decodeIfPresent(String.self, forKey: .subtitle)
            if let subtitle, !YankToolManifest.isLine(subtitle) {
                throw YankPlanError("A tool row’s subtitle must be on one line.")
            }
            row = .init(title: title, subtitle: subtitle)
        }
    }
}

struct YankToolDraft: Equatable, Sendable {
    let manifest: YankToolManifest
    let manifestData: Data
    let source: String

    var approvalHash: String { YankToolApproval.digest(manifest: manifestData, entry: Data(source.utf8)) }

    static func make(from data: Data, restoring redaction: LauncherRedaction = .identity) throws -> YankToolDraft {
        let decoded = try JSONDecoder().decode(YankToolDraftPayload.self, from: data)
        let name = redaction.restore(decoded.name)
        let description = redaction.restore(decoded.description)
        let source = redaction.restore(decoded.source)
        let manifest = YankToolManifest(
            id: decoded.id, name: name, icon: decoded.icon, keywords: decoded.keywords,
            description: description, inputs: decoded.inputs, effect: decoded.effect,
            touches: decoded.touches, entry: decoded.entry, origin: .model
        )
        try manifest.validate(folderName: manifest.id)
        guard !source.isEmpty, source.count <= YankToolManifest.maximumSourceLength,
              source.utf8.count <= YankToolManifest.maximumSourceLength else {
            throw YankToolFormatError("The tool’s script is empty or too long.")
        }
        try manifest.entry.kind.validateSource(source)
        return YankToolDraft(manifest: manifest, manifestData: try manifest.encoded(), source: source)
    }
}

private struct YankToolJSON: Encodable {
    let value: Value

    enum Value { case text(String), number(Double), files([String]) }

    static func text(_ value: String) -> YankToolJSON { .init(value: .text(value)) }
    static func number(_ value: Double) -> YankToolJSON { .init(value: .number(value)) }
    static func files(_ value: [String]) -> YankToolJSON { .init(value: .files(value)) }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch value {
        case let .text(value): try container.encode(value)
        case let .number(value): try container.encode(value)
        case let .files(value): try container.encode(value)
        }
    }
}

extension Decoder {
    func strictContainer<Key>(keyedBy type: Key.Type) throws -> KeyedDecodingContainer<Key>
    where Key: CodingKey & CaseIterable {
        let all = try container(keyedBy: YankToolCodingKey.self)
        let expected = Set(Key.allCases.map(\.stringValue))
        guard all.allKeys.allSatisfy({ expected.contains($0.stringValue) }) else {
            throw YankToolFormatError("The tool file has an unexpected field.")
        }
        return try container(keyedBy: type)
    }
}

private struct YankToolCodingKey: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }

    init(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { return nil }
}

private struct YankToolManifestWire: Decodable {
    let manifest: YankToolManifest

    enum CodingKeys: String, CodingKey, CaseIterable {
        case id, name, icon, keywords, description, inputs, effect, touches, entry, origin
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.strictContainer(keyedBy: CodingKeys.self)
        let entry = try fields.decode(EntryWire.self, forKey: .entry)
        self.init(YankToolManifest(
            id: try fields.decode(String.self, forKey: .id),
            name: try fields.decode(String.self, forKey: .name),
            icon: try fields.decode(String.self, forKey: .icon),
            keywords: try fields.decode([String].self, forKey: .keywords),
            description: try fields.decode(String.self, forKey: .description),
            inputs: try fields.decode([InputWire].self, forKey: .inputs).map(\.input),
            effect: try fields.decode(YankActionEffect.self, forKey: .effect),
            touches: try fields.decode([String].self, forKey: .touches),
            entry: entry.entry,
            origin: try fields.decode(YankToolOrigin.self, forKey: .origin)
        ))
    }

    init(_ manifest: YankToolManifest) {
        self.manifest = manifest
    }
}

extension YankToolManifest {
    fileprivate struct Wire: Codable {
        let manifest: YankToolManifest

        init(_ manifest: YankToolManifest) { self.manifest = manifest }

        init(from decoder: Decoder) throws {
            manifest = try YankToolManifestWire(from: decoder).manifest
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: YankToolManifestWire.CodingKeys.self)
            try container.encode(manifest.id, forKey: .id)
            try container.encode(manifest.name, forKey: .name)
            try container.encode(manifest.icon, forKey: .icon)
            try container.encode(manifest.keywords, forKey: .keywords)
            try container.encode(manifest.description, forKey: .description)
            try container.encode(manifest.inputs.map(InputWire.init), forKey: .inputs)
            try container.encode(manifest.effect, forKey: .effect)
            try container.encode(manifest.touches, forKey: .touches)
            try container.encode(EntryWire(manifest.entry), forKey: .entry)
            try container.encode(manifest.origin, forKey: .origin)
        }
    }
}

private struct InputWire: Codable {
    let input: YankToolInput

    enum CodingKeys: String, CodingKey, CaseIterable { case key, type, required }

    init(_ input: YankToolInput) { self.input = input }

    init(from decoder: Decoder) throws {
        let fields = try decoder.strictContainer(keyedBy: CodingKeys.self)
        input = YankToolInput(
            key: try fields.decode(String.self, forKey: .key),
            type: try fields.decode(YankToolInputType.self, forKey: .type),
            required: try fields.decode(Bool.self, forKey: .required)
        )
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(input.key, forKey: .key)
        try container.encode(input.type, forKey: .type)
        try container.encode(input.required, forKey: .required)
    }
}

private struct EntryWire: Codable {
    let entry: YankToolEntry

    enum CodingKeys: String, CodingKey, CaseIterable { case kind, file }

    init(_ entry: YankToolEntry) { self.entry = entry }

    init(from decoder: Decoder) throws {
        let fields = try decoder.strictContainer(keyedBy: CodingKeys.self)
        entry = YankToolEntry(
            kind: try fields.decode(YankToolEntryKind.self, forKey: .kind),
            file: try fields.decode(String.self, forKey: .file)
        )
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(entry.kind, forKey: .kind)
        try container.encode(entry.file, forKey: .file)
    }
}

private struct YankToolDraftPayload: Decodable {
    let id: String
    let name: String
    let icon: String
    let keywords: [String]
    let description: String
    let inputs: [YankToolInput]
    let effect: YankActionEffect
    let touches: [String]
    let entry: YankToolEntry
    let source: String

    enum CodingKeys: String, CodingKey, CaseIterable {
        case id, name, icon, keywords, description, inputs, effect, touches, entry, source
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.strictContainer(keyedBy: CodingKeys.self)
        id = try fields.decode(String.self, forKey: .id)
        name = try fields.decode(String.self, forKey: .name)
        icon = try fields.decode(String.self, forKey: .icon)
        keywords = try fields.decode([String].self, forKey: .keywords)
        description = try fields.decode(String.self, forKey: .description)
        inputs = try fields.decode([InputWire].self, forKey: .inputs).map(\.input)
        effect = try fields.decode(YankActionEffect.self, forKey: .effect)
        touches = try fields.decode([String].self, forKey: .touches)
        entry = try fields.decode(EntryWire.self, forKey: .entry).entry
        source = try fields.decode(String.self, forKey: .source)
    }
}

