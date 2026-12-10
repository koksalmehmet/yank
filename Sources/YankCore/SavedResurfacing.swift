import Foundation

enum SavedResurfacing {
    struct Entry: Equatable, Identifiable, Sendable {
        let record: SavedRecord
        let related: Bool
        var id: UUID { record.id }
    }

    private static let reminderDays = [1, 7]
    private static let minimumWords = 3
    private static let limit = 3

    static func entries(records: [SavedRecord], clips: [ClipboardItem], now: Date,
                        calendar: Calendar = .current) -> [Entry] {
        let today = calendar.startOfDay(for: now)
        let copied = clips.compactMap { clip -> String? in
            guard !clip.isDeleted, clip.deviceOrigin.isEmpty || clip.deviceOrigin == DeviceIdentity.current,
                  clip.timestamp >= today, clip.timestamp <= now,
                  clip.type == .text else { return nil }
            return clip.textContent
        }
        let hosts = Set(copied.compactMap(host))
        let vocabularies = copied.map(words).filter { $0.count >= minimumWords }
        return Array(records.compactMap { record -> Entry? in
            guard !record.isDeleted, record.kind != nil, record.kind != .file || record.isKept,
                  record.opened == nil, record.dismissed == nil, record.createdAt <= now,
                  record.kind != .page || record.readIndex == 0 else { return nil }
            let due = reminderDays.contains { days in
                guard let start = calendar.date(byAdding: .day, value: days, to: record.createdAt),
                      let end = calendar.date(byAdding: .day, value: 1, to: start) else { return false }
                return now >= start && now < end
            }
            let hostMatch = record.address.flatMap(host).map(hosts.contains) ?? false
            let title = words(record.name)
            let wordMatch = title.count >= minimumWords &&
                vocabularies.contains { $0.intersection(title).count >= minimumWords }
            let related = hostMatch || wordMatch
            guard related || due else { return nil }
            return Entry(record: record, related: related)
        }.sorted {
            if $0.related != $1.related { return $0.related }
            if $0.record.createdAt != $1.record.createdAt { return $0.record.createdAt < $1.record.createdAt }
            return $0.id.uuidString < $1.id.uuidString
        }.prefix(limit))
    }

    private static func host(_ address: String) -> String? {
        guard let url = URL(string: address.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return nil }
        return url.host?.lowercased()
    }

    private static func words(_ text: String) -> Set<Substring> {
        Set(text.lowercased().split { !$0.isLetter && !$0.isNumber })
    }
}
