import Foundation

enum SavedQuestionContext {
    private static let blockSize = 2_000
    private static let blockLimit = 3
    private static let minimumWordLength = 3

    private struct Transcript: Decodable {
        struct Segment: Decodable {
            let speaker: String
            let text: String
        }
        let segments: [Segment]
    }

    static func transcript(_ data: Data, record: SavedRecord) throws -> String {
        let transcript = try JSONDecoder().decode(Transcript.self, from: data)
        let names = Dictionary(record.speakers.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        return transcript.segments.map { "\(names[$0.speaker] ?? $0.speaker): \($0.text)" }.joined(separator: "\n")
    }

    static func text(for record: SavedRecord, read: (SavedRecord.FileName) -> Data?) throws -> String {
        switch record.kind {
        case .note: return record.text
        case .page: return read(.text).map { String(decoding: $0, as: UTF8.self) } ?? record.address ?? ""
        case .meeting:
            let spoken = try read(.transcript).map { try transcript($0, record: record) } ?? ""
            return [record.notesText, spoken].filter { !$0.isEmpty }.joined(separator: "\n\n")
        case .voice: return record.voiceTranscript ?? ""
        case .file, nil: return ""
        }
    }

    static func select(question: String, material: [(name: String, text: String)]) -> String {
        let wanted = words(question)
        var best: [(score: Int, text: String)] = []
        for entry in material where !entry.text.isEmpty {
            var rest = entry.text[...]
            let title = words(entry.name)
            while !rest.isEmpty {
                let part = rest.prefix(blockSize)
                rest = rest.dropFirst(part.count)
                let score = words(part).union(title).intersection(wanted).count
                if best.count < blockLimit || score > (best.last?.score ?? 0) {
                    let index = best.firstIndex { $0.score < score } ?? best.endIndex
                    best.insert((score, "\(entry.name)\n\(part)"), at: index)
                    if best.count > blockLimit { best.removeLast() }
                }
            }
        }
        return best.map(\.text).joined(separator: "\n\n")
    }

    private static func words(_ text: some StringProtocol) -> Set<Substring> {
        Set(text.lowercased().split { !$0.isLetter && !$0.isNumber }.filter { $0.count >= minimumWordLength })
    }
}
