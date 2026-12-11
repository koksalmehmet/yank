// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

/// Saved notes, pages, files and meetings as launcher rows, so they are found by typing like everything else.
enum SavedLauncherItems {
    static let provider = "savedLibrary"
    private static let searchableCharacters = 400

    /// One row for each item. The same page or note that arrived by two routes shows once, as the oldest copy.
    /// `filesStayHere` is true when files do not sync, which Saved says plainly on each file. `fileIsHere` says
    /// whether a file record's content is on this Mac, and is asked only when that decides what a row says.
    static func items(_ records: [SavedRecord], filesStayHere: Bool, fileIsHere: (SavedRecord) -> Bool) -> [LauncherItem] {
        var seen: Set<String> = []
        return records.sorted { $0.createdAt < $1.createdAt }.compactMap { record in
            guard let kind = record.kind, seen.insert(sameness(of: record, kind: kind)).inserted else { return nil }
            // The disk is asked only for a file row whose detail shows whether its content is here.
            let asksDisk = (kind == .file || kind == .voice) && !filesStayHere
            let fileClip = kind == .file && !record.isKept
            let command = LauncherCommand(
                id: .init(provider: provider, name: record.id.uuidString),
                title: record.name.isEmpty ? kind.fallbackTitle : record.name,
                subtitle: SavedRowWords.detail(for: record, filesStayLocal: filesStayHere, fileIsHere: !asksDisk || fileIsHere(record)),
                keywords: keywords(for: record, kind: kind),
                defaultAction: .open,
                otherActions: fileClip ? [.save] : []
            )
            return LauncherItem(command: command, icon: .symbol(kind.symbol),
                                scope: fileClip ? .clips : .all, fileClipDate: fileClip ? record.createdAt : nil,
                                canDragFile: kind == .file)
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
        case .meeting, .voice: record.id.uuidString
        }
    }

    private static func keywords(for record: SavedRecord, kind: SavedRecord.Kind) -> [String] {
        var words = [kind.rawValue]
        if let group = record.group { words.append(group) }
        if let keyword = record.keyword { words.append(keyword) }
        switch kind {
        case .note: words.append(String(record.text.prefix(searchableCharacters)))
        case .page: words += [record.address, record.title].compactMap { $0 }
        case .meeting: words.append(record.notesText)
        case .file: words += [record.fileName].compactMap { $0 }
        case .voice: if let transcript = record.voiceTranscript { words.append(transcript) }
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
        case .voice: "mic"
        }
    }

    var fallbackTitle: String {
        switch self {
        case .note: "Note"
        case .page: "Page"
        case .meeting: "Meeting"
        case .file: "File"
        case .voice: "Voice memo"
        }
    }
}
