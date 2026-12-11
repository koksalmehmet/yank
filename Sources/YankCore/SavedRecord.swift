// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation
#if SWIFT_PACKAGE
import YankSync
#endif

/// A speaker a meeting transcript labels, such as `S1`.
public struct SavedSpeaker: Codable, Equatable, Sendable {
    public let id: String
    public var name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

/// One action item of a meeting.
public struct SavedTodo: Codable, Equatable, Sendable, Identifiable {
    /// A to-do id is 8 to 32 characters. This one is 12 random hex digits.
    public static func newID() -> String {
        String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(idLength))
    }

    private static let idLength = 12

    public let id: String
    public var text: String
    public var done: Bool
    public var owner: String?
    /// Milliseconds since 1970, as the record stores it.
    public var due: Int64?

    public init(id: String, text: String, done: Bool = false, owner: String? = nil, due: Int64? = nil) {
        self.id = id
        self.text = text
        self.done = done
        self.owner = owner
        self.due = due
    }
}

/// Every key of a Saved record that is a field with its own change time. Keys that are not here are kept
/// and merged all the same, so a record from a newer build loses nothing.
public enum SavedField: String, CaseIterable, Sendable {
    case name, keyword, group, deleted
    case text, renamed
    case address, title, readIndex, hasText
    case startedAt, endedAt, speakers, summary, decisions, todos, hasTranscript, hasAudio
    case kept
    case openedAt, dismissedAt, transcript
}

/// One Saved item that is a note, a page, a meeting or a file. Text and link items stay snippets and
/// quicklinks. The shape is `docs/SYNC-ITEMS.md`, "Saved items". Every field is kept as a JSON value with its
/// own change time, so unknown fields and unknown kinds survive a merge unchanged.
public struct SavedRecord: Equatable, Sendable, Identifiable {
    public enum Kind: String, CaseIterable, Sendable { case note, page, meeting, file, voice }

    /// The file a record can carry, by the name the envelope gives it.
    public enum FileName: String, Sendable { case text, transcript, content }

    public static let maxNoteBytes = 64 * 1_024
    public static let maxPageTextBytes = 2 * 1_024 * 1_024
    public static let maxTranscriptBytes = 8 * 1_024 * 1_024
    public static let maxNameCharacters = 80
    private static let maxDeviceNameBytes = 64

    public let id: UUID
    /// The kind as written. A kind this build does not know is kept and shown nowhere.
    public let kindName: String
    public private(set) var createdAt: Date
    public private(set) var fields: [String: LauncherField<ItemJSON>]
    /// Keys that never change: the origin, and a file's name, type, size, hash and origin.
    public private(set) var attributes: [String: ItemJSON]

    public var kind: Kind? { Kind(rawValue: kindName) }
    public var name: String { string(.name) ?? "" }
    public var keyword: String? { string(.keyword) }
    public var group: String? { string(.group) }
    public var isDeleted: Bool { bool(.deleted) ?? false }
    public var deviceOrigin: String? { attributeString("deviceOrigin") }
    public var deviceName: String? { attributeString("deviceName") }
    public var opened: Date? { integer(.openedAt).map(Self.date) }
    public var dismissed: Date? { integer(.dismissedAt).map(Self.date) }

    // Note
    public var text: String { string(.text) ?? "" }
    public var isRenamed: Bool { bool(.renamed) ?? false }

    // Page
    public var address: String? { string(.address) }
    /// The address as a link another app may open: only a web address, never `file:`, `smb:`, `ssh:` or an app's scheme.
    public var webAddress: URL? {
        guard let address, let url = URL(string: address), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", url.host?.isEmpty == false else { return nil }
        return url
    }
    static func normalizedWebAddress(_ text: String) -> String? {
        let maximumURLCharacters = 2_048
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.scalarCount <= maximumURLCharacters, !trimmed.contains(where: \.isWhitespace),
              var parts = URLComponents(string: trimmed), let scheme = parts.scheme?.lowercased(),
              scheme == "http" || scheme == "https", let host = parts.host?.lowercased(), !host.isEmpty else { return nil }
        parts.scheme = scheme
        parts.host = host
        parts.fragment = nil
        guard let address = parts.string, address.scalarCount <= maximumURLCharacters else { return nil }
        return address
    }
    public var title: String { string(.title) ?? "" }
    public var readIndex: Int { integer(.readIndex).flatMap { Int(exactly: $0) } ?? 0 }
    public var hasText: Bool { bool(.hasText) ?? false }

    // Meeting
    public var startedAt: Date? { integer(.startedAt).map(Self.date) }
    public var endedAt: Date? { integer(.endedAt).map(Self.date) }
    public var speakers: [SavedSpeaker] { decoded(.speakers) ?? [] }
    public var summary: String { string(.summary) ?? "" }
    public var decisions: [String] { decoded(.decisions) ?? [] }
    /// The to-dos that can be read. An element that cannot be read is left out; the others stay.
    public var todos: [SavedTodo] {
        guard case .array(let elements)? = field(.todos) else { return [] }
        return elements.compactMap { decode($0) }
    }
    public var hasTranscript: Bool { bool(.hasTranscript) ?? false }
    public var hasAudio: Bool { bool(.hasAudio) ?? false }
    public var durationMs: Int64? { attributeInteger("durationMs") }
    public var voiceMIME: String? { attributeString("mime") }
    public var voiceTranscript: String? { string(.transcript) }

    // File
    public var fileName: String? { attributeString("fileName") }
    public var mimeType: String? { attributeString("type") }
    public var size: UInt64? { attributeInteger("size").flatMap { UInt64(exactly: $0) } }
    public var sha256: String? { attributeString("sha256") }
    public var origin: String? { attributeString("origin") }
    /// A Saved file stays. A file clip is deleted by "Keep clips for".
    public var isKept: Bool { bool(.kept) ?? false }

    /// The files this record carries now. A deleted record names none.
    public var fileNames: Set<FileName> {
        guard !isDeleted else { return [] }
        switch kind {
        case .page: return hasText ? [.text] : []
        case .meeting:
            var names: Set<FileName> = []
            if hasTranscript { names.insert(.transcript) }
            if hasAudio { names.insert(.content) }
            return names
        case .file, .voice: return [.content]
        case .note, nil: return []
        }
    }

    public func deferringMeetingAudio() -> Self? {
        guard kind == .meeting, !isDeleted, hasAudio else { return nil }
        var copy = self
        copy.fields.removeValue(forKey: SavedField.hasAudio.rawValue)
        copy.attributes.removeValue(forKey: SavedField.hasAudio.rawValue)
        return copy
    }

    /// When the record last changed anywhere.
    public var newestChange: Date { fields.values.map(\.changedAt).reduce(createdAt, max) }

    /// Rebuilds a record from stored parts. Anything may be missing: absent fields carry no opinion.
    public init(id: UUID, kindName: String, createdAt: Date, fields: [String: LauncherField<ItemJSON>],
                attributes: [String: ItemJSON]) {
        self.id = id
        self.kindName = kindName
        self.createdAt = createdAt
        self.fields = fields
        self.attributes = attributes
        for (old, field) in [("opened", SavedField.openedAt), ("dismissed", .dismissedAt)] {
            if let previous = self.fields.removeValue(forKey: old) {
                let key = field.rawValue
                self.fields[key] = self.fields[key].map {
                    LauncherField.reconcile($0, previous, orderedBy: savedValuePrecedes)
                } ?? previous
            }
        }
        if kindName == Kind.voice.rawValue,
           case .string(let transcript)? = self.attributes.removeValue(forKey: SavedField.transcript.rawValue),
           self.fields[SavedField.transcript.rawValue] == nil {
            put(.transcript, isDeleted ? .null : .string(transcript), createdAt)
        }
    }

    private init(id: UUID, kind: Kind, name: String, group: String?, keyword: String?, now: Date,
                 deviceOrigin: String?, deviceName: String?) {
        var attributes: [String: ItemJSON] = [:]
        if let deviceOrigin { attributes["deviceOrigin"] = .string(deviceOrigin) }
        if let deviceName {
            var shortened = deviceName
            while shortened.utf8.count > Self.maxDeviceNameBytes { shortened.removeLast() }
            attributes["deviceName"] = .string(shortened)
        }
        self.init(id: id, kindName: kind.rawValue, createdAt: now, fields: [:], attributes: attributes)
        put(.name, .string(name), now)
        put(.keyword, keyword.map(ItemJSON.string) ?? .null, now)
        put(.group, SavedItem.normalizedGroup(group).map(ItemJSON.string) ?? .null, now)
        put(.deleted, .boolean(false), now)
    }

    public static func note(id: UUID = UUID(), text: String, name: String? = nil, group: String? = nil,
                            keyword: String? = nil, now: Date, deviceOrigin: String? = nil,
                            deviceName: String? = nil) -> Self {
        var record = Self(id: id, kind: .note, name: name ?? derivedName(from: text), group: group,
                          keyword: keyword, now: now, deviceOrigin: deviceOrigin, deviceName: deviceName)
        record.put(.text, .string(text), now)
        record.put(.renamed, .boolean(name != nil), now)
        return record
    }

    public static func page(id: UUID = UUID(), address: String, title: String, hasText: Bool,
                            group: String? = nil, keyword: String? = nil, now: Date,
                            deviceOrigin: String? = nil, deviceName: String? = nil) -> Self {
        var record = Self(id: id, kind: .page, name: title.isEmpty ? address : title, group: group,
                          keyword: keyword, now: now, deviceOrigin: deviceOrigin, deviceName: deviceName)
        record.put(.address, .string(address), now)
        record.put(.title, .string(title), now)
        record.put(.readIndex, .integer(0), now)
        record.put(.hasText, .boolean(hasText), now)
        return record
    }

    public static func meeting(id: UUID = UUID(), name: String, startedAt: Date, group: String? = nil,
                               now: Date, deviceOrigin: String? = nil, deviceName: String? = nil) -> Self {
        var record = Self(id: id, kind: .meeting, name: name, group: group, keyword: nil, now: now,
                          deviceOrigin: deviceOrigin, deviceName: deviceName)
        record.put(.startedAt, .integer(milliseconds(startedAt)), now)
        record.put(.endedAt, .null, now)
        record.put(.speakers, .array([]), now)
        record.put(.summary, .string(""), now)
        record.put(.decisions, .array([]), now)
        record.put(.todos, .array([]), now)
        record.put(.hasTranscript, .boolean(false), now)
        return record
    }

    /// `sha256` is 64 lowercase hex digits of the file. `kept` is true for a Saved file and false for a file
    /// clip.
    public static func file(id: UUID = UUID(), fileName: String, mimeType: String, size: UInt64, sha256: String,
                            origin: String, kept: Bool, group: String? = nil, now: Date,
                            deviceOrigin: String? = nil, deviceName: String? = nil) -> Self {
        var record = Self(id: id, kind: .file, name: fileName, group: group, keyword: nil, now: now,
                          deviceOrigin: deviceOrigin, deviceName: deviceName)
        record.attributes["fileName"] = .string(fileName.prefix(scalars: 255))
        record.attributes["type"] = .string(mimeType.isEmpty ? "application/octet-stream" : mimeType)
        record.attributes["size"] = .integer(Int64(clamping: size))
        record.attributes["sha256"] = .string(sha256)
        record.attributes["origin"] = .string(origin)
        record.put(.kept, .boolean(kept), now)
        return record
    }

    static func voice(name: String, durationMs: Int64, mime: String, transcript: String?, now: Date, deviceName: String) -> Self {
        var record = Self(id: UUID(), kind: .voice, name: name, group: nil, keyword: nil,
                          now: now, deviceOrigin: nil, deviceName: deviceName)
        record.attributes["durationMs"] = .integer(durationMs)
        record.attributes["mime"] = .string(mime)
        if let transcript, !transcript.isEmpty { record.put(.transcript, .string(transcript), now) }
        return record
    }

    /// The first non-empty line, cut to the name limit. A note with no text is called "Note".
    public static func derivedName(from text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty }
        return line.map { $0.prefix(scalars: maxNameCharacters) } ?? "Note"
    }

    // MARK: Changes

    /// Sets one field. The change time is `now`, or one millisecond after the field's last change when that
    /// is later, so a change always wins over what it replaces.
    public mutating func set(_ field: SavedField, _ value: ItemJSON, now: Date) {
        guard !isDeleted else { return }
        update(field.rawValue, value, now)
    }

    public mutating func setName(_ name: String, now: Date) {
        set(.name, .string(name), now: now)
        if kind == .note { set(.renamed, .boolean(true), now: now) }
    }

    /// Changes a note's text. While the person has not named the note, the name follows the first line.
    public mutating func setText(_ text: String, now: Date) {
        set(.text, .string(text), now: now)
        if !isRenamed { set(.name, .string(Self.derivedName(from: text)), now: now) }
    }

    public mutating func setKeyword(_ keyword: String?, now: Date) {
        set(.keyword, keyword.map(ItemJSON.string) ?? .null, now: now)
    }

    public mutating func setGroup(_ group: String?, now: Date) {
        set(.group, SavedItem.normalizedGroup(group).map(ItemJSON.string) ?? .null, now: now)
    }

    public mutating func setReadIndex(_ index: Int, now: Date) {
        set(.readIndex, .integer(Int64(max(index, 0))), now: now)
    }

    public mutating func markOpened(now: Date) {
        guard opened == nil else { return }
        set(.openedAt, .integer(Self.milliseconds(now)), now: now)
    }

    public mutating func markDismissed(now: Date) {
        guard dismissed == nil else { return }
        set(.dismissedAt, .integer(Self.milliseconds(now)), now: now)
    }

    public mutating func setEnded(_ date: Date?, now: Date) {
        set(.endedAt, date.map { .integer(Self.milliseconds($0)) } ?? .null, now: now)
    }

    public mutating func setSpeakers(_ speakers: [SavedSpeaker], now: Date) {
        if let value = Self.json(Array(speakers.prefix(16))) { set(.speakers, value, now: now) }
    }

    public mutating func setDecisions(_ decisions: [String], now: Date) {
        if let value = Self.json(Array(decisions.prefix(200).map { $0.prefix(scalars: 1_024) })) {
            set(.decisions, value, now: now)
        }
    }

    public mutating func setTodos(_ todos: [SavedTodo], now: Date) {
        let kept = todos.prefix(200).map { todo -> SavedTodo in
            var cut = todo
            cut.text = todo.text.prefix(scalars: 1_024)
            return cut
        }
        if let value = Self.json(kept) { set(.todos, value, now: now) }
    }

    /// Deleting keeps every change time and empties the values. A deleted record names no files.
    public mutating func delete(now: Date) {
        for key in fields.keys where key != SavedField.deleted.rawValue {
            fields[key]?.value = key == SavedField.name.rawValue ? .string("") : .null
        }
        fields[SavedField.deleted.rawValue] = .init(value: .boolean(true), changedAt: now)
    }

    /// Undo for a delete: puts back the fields the record had and starts a new generation.
    public mutating func restore(_ original: Self, now: Date) {
        fields = original.fields
        fields[SavedField.deleted.rawValue] = .init(value: .boolean(false), changedAt: now)
    }

    // MARK: Merging

    /// The record two devices agree on. A delete or an undo starts a new generation, and fields merge only
    /// within one generation: the larger change time wins, and an equal time takes the larger JSON text.
    public static func reconcile(_ a: Self, _ b: Self) -> Self {
        precondition(a.id == b.id)
        let aDeleted = a.fields[SavedField.deleted.rawValue] ?? .init(value: .boolean(false), changedAt: a.createdAt)
        let bDeleted = b.fields[SavedField.deleted.rawValue] ?? .init(value: .boolean(false), changedAt: b.createdAt)
        let winner = LauncherField.reconcile(aDeleted, bDeleted, orderedBy: savedValuePrecedes)
        var merged = winner == aDeleted ? a : b
        merged.createdAt = min(a.createdAt, b.createdAt)
        if aDeleted == bDeleted {
            for (key, field) in b.fields {
                merged.fields[key] = a.fields[key].map { LauncherField.reconcile($0, field, orderedBy: savedValuePrecedes) } ?? field
            }
            for (key, field) in a.fields where merged.fields[key] == nil { merged.fields[key] = field }
        }
        let attributes = a.attributes.merging(b.attributes) { x, y in savedValuePrecedes(x, y) ? y : x }
        for (key, value) in attributes { merged.attributes[key] = value }
        return merged
    }

    /// This record's local changes laid over a newer remote record, after the account's records were replaced.
    /// `changes` names the fields (by their keys) that changed here and the server has not seen.
    public func rebasing(onto remote: Self, changes: Set<String>) -> Self {
        let key = SavedField.deleted.rawValue
        guard let mine = fields[key], let theirs = remote.fields[key] else { return remote }
        if mine != theirs {
            let wins = mine.changedAt > theirs.changedAt
                || (mine.changedAt == theirs.changedAt && mine.value == .boolean(true))
            return changes.contains(key) && wins ? self : remote
        }
        guard !isDeleted else { return remote }
        var copy = remote
        for name in changes where name != key {
            guard let field = fields[name] else { continue }
            if let other = remote.fields[name], field.changedAt < other.changedAt { continue }
            copy.fields[name] = field
        }
        return copy
    }

    // MARK: Reading

    private func field(_ field: SavedField) -> ItemJSON? {
        guard let value = fields[field.rawValue]?.value, value != .null else { return nil }
        return value
    }

    private func string(_ key: SavedField) -> String? {
        if case .string(let value)? = field(key) { value } else { nil }
    }

    private func bool(_ key: SavedField) -> Bool? {
        if case .boolean(let value)? = field(key) { value } else { nil }
    }

    private func integer(_ key: SavedField) -> Int64? {
        switch field(key) {
        case .integer(let value)?: value
        case .unsigned(let value)?: Int64(exactly: value)
        default: nil
        }
    }

    private func decoded<T: Decodable>(_ key: SavedField) -> T? {
        field(key).flatMap { decode($0) }
    }

    private func decode<T: Decodable>(_ value: ItemJSON) -> T? {
        guard let data = try? JSONEncoder().encode(value) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    private func attributeString(_ key: String) -> String? {
        if case .string(let value)? = attributes[key] { value } else { nil }
    }

    private func attributeInteger(_ key: String) -> Int64? {
        switch attributes[key] {
        case .integer(let value)?: value
        case .unsigned(let value)?: Int64(exactly: value)
        default: nil
        }
    }

    private mutating func put(_ key: SavedField, _ value: ItemJSON, _ now: Date) {
        fields[key.rawValue] = .init(value: value, changedAt: now)
    }

    private mutating func update(_ key: String, _ value: ItemJSON, _ now: Date) {
        if var current = fields[key] {
            current.update(value, now: now, orderedBy: savedValuePrecedes)
            fields[key] = current
        } else {
            fields[key] = .init(value: value, changedAt: now)
        }
    }

    private static func json<T: Encodable>(_ value: T) -> ItemJSON? {
        guard let data = try? JSONEncoder().encode(value) else { return nil }
        return try? JSONDecoder().decode(ItemJSON.self, from: data)
    }

    private static func milliseconds(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1_000).rounded())
    }

    private static func date(_ milliseconds: Int64) -> Date {
        Date(timeIntervalSince1970: Double(milliseconds) / 1_000)
    }
}

/// Orders two JSON values by their UTF-8 text with sorted keys and no spaces. This is the tie-break the
/// record merge uses for equal change times, on every client.
func savedValuePrecedes(_ a: ItemJSON, _ b: ItemJSON) -> Bool {
    canonicalText(a).utf8.lexicographicallyPrecedes(canonicalText(b).utf8)
}

private func canonicalText(_ value: ItemJSON) -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    guard let data = try? encoder.encode(value) else { return "" }
    return String(decoding: data, as: UTF8.self)
}

/// A Saved record kept in a store the sync reads and replaces whole, as with the launcher library.
@MainActor
public protocol SavedSyncStore: AnyObject {
    var savedForSync: [SavedRecord] { get }
    func replaceSavedForSync(_ records: [SavedRecord]) throws
    /// Whether the store holds the unsealed file with exactly this length and hash. A large file is read off the
    /// main actor.
    func hasSavedFile(id: UUID, name: SavedRecord.FileName, length: UInt64, sha256: Data) async -> Bool
    /// Takes ownership of a downloaded, verified file.
    func receiveSavedFile(at file: URL, id: UUID, name: SavedRecord.FileName) throws
    /// The unsealed file to upload. Throws when the store does not have it.
    func savedFileForUpload(id: UUID, name: SavedRecord.FileName) throws -> URL
}

extension String {
    /// The length the sync format counts in "characters": Unicode scalar values (code points), not grapheme clusters.
    public var scalarCount: Int { unicodeScalars.count }

    /// The first `limit` Unicode scalar values, as the sync format counts characters.
    public func prefix(scalars limit: Int) -> String {
        String(String.UnicodeScalarView(unicodeScalars.prefix(limit)))
    }

    /// The start of the string that fits in `limit` UTF-8 bytes, cut between two characters.
    public func prefix(utf8Bytes limit: Int) -> String {
        var used = 0
        var kept = String.UnicodeScalarView()
        for scalar in unicodeScalars {
            used += UTF8.width(scalar)
            if used > limit { break }
            kept.append(scalar)
        }
        return String(kept)
    }
}
