// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

/// Saved notes, pages, files and meetings as launcher rows, so they are found by typing like everything else.
enum SavedLauncherItems {
    static let provider = "savedLibrary"
    private static let searchableCharacters = 400

    /// One row for each item. The same page or note that arrived by two routes shows once, as the oldest copy.
    /// `filesStayHere` is true when files do not sync, which Saved says plainly on each file.
    static func items(_ records: [SavedRecord], filesStayHere: Bool) -> [LauncherItem] {
        var seen: Set<String> = []
        return records.sorted { $0.createdAt < $1.createdAt }.compactMap { record in
            guard let kind = record.kind, seen.insert(sameness(of: record, kind: kind)).inserted else { return nil }
            let command = LauncherCommand(
                id: .init(provider: provider, name: record.id.uuidString),
                title: record.name.isEmpty ? kind.fallbackTitle : record.name,
                subtitle: subtitle(for: record, kind: kind, filesStayHere: filesStayHere),
                keywords: keywords(for: record, kind: kind),
                defaultAction: .open
            )
            return LauncherItem(command: command, icon: .symbol(kind.symbol))
        }
    }

    static func recordID(of item: LauncherCommand.ID) -> UUID? {
        item.provider == provider ? UUID(uuidString: item.name) : nil
    }

    private static func sameness(of record: SavedRecord, kind: SavedRecord.Kind) -> String {
        switch kind {
        case .page: "page \(record.address ?? record.id.uuidString)"
        case .note: "note \(record.text)"
        case .file: "file \(record.sha256 ?? record.id.uuidString)"
        case .meeting: record.id.uuidString
        }
    }

    private static func subtitle(for record: SavedRecord, kind: SavedRecord.Kind, filesStayHere: Bool) -> String {
        let when = record.newestChange.formatted(.dateTime.day().month(.abbreviated))
        switch kind {
        case .note: return "Note · \(when)"
        case .page: return [record.address.flatMap { URL(string: $0)?.host }, when].compactMap { $0 }.joined(separator: " · ")
        case .meeting: return "Meeting · \(when)"
        case .file: return [record.isKept ? (filesStayHere ? "Kept on this device" : nil) : "File clip", record.size.map { ByteCountFormatter.string(fromByteCount: Int64(clamping: $0), countStyle: .file) }, when]
                .compactMap { $0 }.joined(separator: " · ")
        }
    }

    private static func keywords(for record: SavedRecord, kind: SavedRecord.Kind) -> [String] {
        var words = [kind.rawValue]
        if let group = record.group { words.append(group) }
        if let keyword = record.keyword { words.append(keyword) }
        switch kind {
        case .note: words.append(String(record.text.prefix(searchableCharacters)))
        case .page: words += [record.address, record.title].compactMap { $0 }
        case .meeting: words.append(record.summary)
        case .file: words += [record.fileName].compactMap { $0 }
        }
        return words.filter { !$0.isEmpty }
    }
}

extension SavedRecord.Kind {
    var symbol: String {
        switch self {
        case .note: "text.alignleft"
        case .page: "link"
        case .meeting: "person.2"
        case .file: "doc"
        }
    }

    var fallbackTitle: String {
        switch self {
        case .note: "Note"
        case .page: "Page"
        case .meeting: "Meeting"
        case .file: "File"
        }
    }
}
