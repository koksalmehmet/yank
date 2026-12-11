// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

/// An answer from the person's own agent, as a card. The shape is `docs/AGENT-CARDS.md`.
public struct AgentCard: Equatable, Sendable {
    public struct Action: Equatable, Sendable {
        public enum Effect: Equatable, Sendable {
            case copy(String)
            case review(String)
        }

        public let title: String
        public let effect: Effect
    }

    public struct Item: Equatable, Sendable {
        public let title: String
        public let detail: String?
    }

    public struct Point: Equatable, Sendable {
        public let label: String
        public let value: Double
    }

    public enum Body: Equatable, Sendable {
        case table(columns: [String], rows: [[String]])
        case list([Item])
        case chart(isLine: Bool, points: [Point])
        case text(String)
    }

    public static let maxTitle = 80
    public static let maxFooter = 120
    public static let maxActions = 3
    public static let maxActionTitle = 32
    private static let maxReviewRequest = 512
    public static let maxColumns = 6
    public static let maxRows = 50
    public static let maxItems = 50
    public static let maxPoints = 60

    public let title: String?
    public let footer: String?
    public let body: Body
    public let actions: [Action]

    /// The answer as plain text, for copying and for a reader that shows no cards.
    public var plainText: String {
        switch body {
        case let .text(text):
            text
        case let .table(columns, rows):
            ([columns] + rows).map { $0.joined(separator: "\t") }.joined(separator: "\n")
        case let .list(items):
            items.map { item in item.detail.map { detail in "\(item.title): \(detail)" } ?? item.title }.joined(separator: "\n")
        case let .chart(_, points):
            points.map { "\($0.label)\t\($0.value)" }.joined(separator: "\n")
        }
    }

    /// Reads an agent's answer. Anything that is not a valid card comes back as a text card, so the answer is
    /// never lost.
    public static func parse(_ answer: String) -> AgentCard {
        let trimmed = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let object = jsonObject(in: trimmed), let body = body(of: object) else {
            return AgentCard(title: nil, footer: nil, body: .text(trimmed), actions: [])
        }
        return AgentCard(
            title: string(object["title"], limit: maxTitle), footer: string(object["footer"], limit: maxFooter),
            body: body, actions: actions(object["actions"])
        )
    }

    private static func jsonObject(in text: String) -> [String: Any]? {
        var candidate = text
        if let open = text.range(of: "```json"), let close = text.range(of: "```", range: open.upperBound..<text.endIndex) {
            candidate = String(text[open.upperBound..<close.lowerBound])
        }
        guard let data = candidate.trimmingCharacters(in: .whitespacesAndNewlines).data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func body(of object: [String: Any]) -> Body? {
        switch object["card"] as? String {
        case "table":
            guard let columns = strings(object["columns"], limit: maxColumns), !columns.isEmpty,
                  let rows = object["rows"] as? [[Any]] else { return nil }
            let cells = rows.prefix(maxRows).map { row in
                (0..<columns.count).map { index in index < row.count ? text(row[index]) : "" }
            }
            return .table(columns: columns, rows: cells)
        case "list":
            guard let items = object["items"] as? [[String: Any]] else { return nil }
            let list = items.prefix(maxItems).compactMap { item -> Item? in
                guard let title = item["title"] as? String, !title.isEmpty else { return nil }
                return Item(title: title, detail: item["detail"] as? String)
            }
            return list.isEmpty ? nil : .list(list)
        case "chart":
            guard let points = object["points"] as? [[String: Any]] else { return nil }
            let values = points.prefix(maxPoints).compactMap { point -> Point? in
                guard let label = point["label"] as? String, let value = (point["value"] as? NSNumber)?.doubleValue,
                      value.isFinite else { return nil }
                return Point(label: label, value: value)
            }
            return values.isEmpty ? nil : .chart(isLine: object["kind"] as? String == "line", points: values)
        case "text":
            return (object["text"] as? String).map(Body.text)
        default:
            return nil
        }
    }

    private static func actions(_ value: Any?) -> [Action] {
        guard let list = value as? [[String: Any]] else { return [] }
        return list.prefix(maxActions).compactMap { entry in
            guard let title = string(entry["title"], limit: maxActionTitle) else { return nil }
            if let copy = entry["copy"] as? String {
                return Action(title: title, effect: .copy(copy))
            }
            if let request = entry["review"] as? String {
                let text = request.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty, text.count <= maxReviewRequest {
                    return Action(title: title, effect: .review(text))
                }
            }
            return nil
        }
    }

    private static func strings(_ value: Any?, limit: Int) -> [String]? {
        (value as? [Any]).map { Array($0.prefix(limit).map(text)) }
    }

    private static func string(_ value: Any?, limit: Int) -> String? {
        guard let text = value as? String, !text.isEmpty else { return nil }
        return String(text.prefix(limit))
    }

    private static func text(_ value: Any) -> String {
        switch value {
        case let string as String: string
        case let number as NSNumber: number.stringValue
        default: ""
        }
    }
}
