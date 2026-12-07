// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import SwiftUI

/// One row of Saved: a text or link item, or a note, page, meeting or file.
enum SavedEntry: Identifiable {
    case item(SavedItem)
    case record(SavedRecord)

    var id: UUID {
        switch self {
        case .item(let item): item.id
        case .record(let record): record.id
        }
    }

    var name: String {
        switch self {
        case .item(let item): item.name
        case .record(let record): record.name
        }
    }

    var group: String? {
        switch self {
        case .item(let item): item.group
        case .record(let record): record.group
        }
    }

    /// When the entry was made or last changed, for ordering.
    var activity: Date {
        switch self {
        case .item(let item): item.createdAt
        case .record(let record): record.newestChange
        }
    }

    func matches(_ needle: String) -> Bool {
        switch self {
        case .item(let item):
            return item.name.localizedCaseInsensitiveContains(needle)
                || item.keyword?.localizedCaseInsensitiveContains(needle) == true
                || item.content.localizedCaseInsensitiveContains(needle)
        case .record(let record):
            return record.name.localizedCaseInsensitiveContains(needle)
                || record.keyword?.localizedCaseInsensitiveContains(needle) == true
                || record.text.localizedCaseInsensitiveContains(needle)
                || record.address?.localizedCaseInsensitiveContains(needle) == true
                || record.fileName?.localizedCaseInsensitiveContains(needle) == true
        }
    }
}

/// The entries that share a group, or the ones in no group.
struct SavedSection: Identifiable {
    let group: String?
    let entries: [SavedEntry]

    var id: String { group ?? "" }

    /// Entries in no group first, then each group by name, newest entry first within each.
    static func sections(items: [SavedItem], records: [SavedRecord], query: String) -> [SavedSection] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let all = (items.map(SavedEntry.item) + records.map(SavedEntry.record))
            .filter { needle.isEmpty || $0.matches(needle) }
            .sorted { $0.activity > $1.activity }
        let grouped = Dictionary(grouping: all, by: \.group)
        let names = grouped.keys.compactMap { $0 }
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        return ([nil] + names.map(Optional.some)).compactMap { name in
            grouped[name].map { SavedSection(group: name, entries: $0) }
        }
    }
}

/// The words under a Saved row's name.
enum SavedRowWords {
    private static let abbreviatedDay = Date.FormatStyle().day().month(.abbreviated)

    static func detail(for record: SavedRecord, filesStayLocal: Bool, fileIsHere: Bool) -> String? {
        switch record.kind {
        case .note:
            return "note"
        case .page:
            let host = record.address.flatMap { URL(string: $0)?.host() }
            return [host, "saved \(record.createdAt.formatted(abbreviatedDay))"].compactMap { $0 }.joined(separator: " · ")
        case .meeting:
            guard let started = record.startedAt else { return "meeting" }
            guard let ended = record.endedAt else { return "meeting · \(started.formatted(abbreviatedDay))" }
            let minutes = max(1, Int(ended.timeIntervalSince(started) / 60))
            return "meeting · \(minutes) min"
        case .file:
            var parts: [String] = []
            if let size = record.size {
                parts.append(ByteCountFormatter.string(fromByteCount: Int64(clamping: size), countStyle: .file))
            }
            if filesStayLocal {
                parts.append("Kept on this device")
            } else if !fileIsHere {
                parts.append("Not downloaded")
            }
            return parts.joined(separator: " · ")
        case nil:
            return nil
        }
    }

    static func symbol(for record: SavedRecord) -> String {
        switch record.kind {
        case .note: "note.text"
        case .page: "doc.text"
        case .meeting: "person.2.wave.2"
        case .file: "doc"
        case nil: "questionmark"
        }
    }
}

/// Pick the group an entry belongs to, or make one.
struct SavedGroupPicker: View {
    let groups: [String]
    let current: String?
    let choose: (String?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var newGroup = ""

    var body: some View {
        List {
            Section {
                TextField("New group", text: $newGroup)
                    .submitLabel(.done)
                    .onSubmit(addNewGroup)
                if !newGroup.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Button("Add to “\(newGroup.trimmingCharacters(in: .whitespacesAndNewlines))”", action: addNewGroup)
                }
            }
            Section {
                row(title: "No group", group: nil)
                ForEach(groups, id: \.self) { row(title: $0, group: $0) }
            }
        }
        .navigationTitle("Group")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
        }
    }

    private func row(title: String, group: String?) -> some View {
        Button {
            choose(group)
            dismiss()
        } label: {
            HStack {
                Text(title)
                Spacer()
                if current == group { Image(systemName: "checkmark").accessibilityHidden(true) }
            }
            .contentShape(Rectangle())
        }
        .foregroundStyle(.primary)
        .accessibilityAddTraits(current == group ? .isSelected : [])
    }

    private func addNewGroup() {
        guard let name = SavedItem.normalizedGroup(newGroup) else { return }
        choose(name)
        dismiss()
    }
}
