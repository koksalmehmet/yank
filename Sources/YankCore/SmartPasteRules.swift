// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

enum SmartPasteRules {
    static let terminalApps: Set<String> = [
        "com.apple.Terminal", "com.googlecode.iterm2", "dev.warp.Warp-Stable", "com.mitchellh.ghostty"
    ]
    static let markdownApps: Set<String> = [
        "md.obsidian", "net.shinyfrog.bear", "abnerworks.Typora", "pro.writer.mac"
    ]
    static let visualStudioCode = "com.microsoft.VSCode"
    static let codeEditors: Set<String> = [
        visualStudioCode, "com.apple.dt.Xcode", "com.todesktop.230313mzl4w4u92",
        "com.sublimetext.4", "dev.zed.Zed", "com.panic.Nova"
    ]
    private static let inputRoles: Set<String> = [
        "AXTextField", "AXTextArea", "AXWebArea", "AXGroup", "AXScrollArea", "AXUnknown"
    ]
    private static let excludedSubroles: Set<String> = ["AXSearchField", "AXSecureTextField"]
    private static let shellPathCharacters = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789/._-"
    )

    enum Destination: Sendable {
        case terminal, markdown, markdownCodeEditor, codeEditor

        var readsTables: Bool { self != .codeEditor }
    }

    enum Format: Hashable, Sendable {
        case markdownLink, markdownTable, csv, plainText, imagePath

        var message: String {
            switch self {
            case .markdownLink: "Pasted as Markdown link"
            case .markdownTable: "Pasted as Markdown table"
            case .csv: "Pasted as CSV"
            case .plainText: "Pasted as plain text"
            case .imagePath: "Pasted as image path"
            }
        }
    }

    struct Adaptation: Equatable, Sendable {
        let text: String
        let format: Format
    }

    struct Table: Sendable {
        let rows: [[String]]

        init?(_ rows: [[String]]) {
            guard let width = rows.first?.count, width > 0,
                  rows.allSatisfy({ $0.count == width }) else { return nil }
            self.rows = rows
        }

        init?(tsv: String) {
            guard tsv.contains("\t") else { return nil }
            var lines = tsv.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            while lines.last?.isEmpty == true { lines.removeLast() }
            let rows = lines.map { $0.components(separatedBy: "\t") }
            guard rows.count >= 2, let width = rows.first?.count, width >= 2 else { return nil }
            self.init(rows)
        }

        var csv: String {
            rows.map { row in
                row.map { field in
                    guard field.contains(",") || field.contains("\"") || field.contains(where: \.isNewline) else {
                        return field
                    }
                    return "\"" + field.replacingOccurrences(of: "\"", with: "\"\"") + "\""
                }.joined(separator: ",")
            }.joined(separator: "\n")
        }

        var markdown: String {
            var lines = rows.map { row in
                let fields = row.map { field in
                    field.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
                        .map { SmartPasteRules.markdownLiteral(String($0)) }
                        .joined(separator: "<br>")
                }
                return "| " + fields.joined(separator: " | ") + " |"
            }
            let divider = Array(repeating: "---", count: rows[0].count).joined(separator: " | ")
            lines.insert("| " + divider + " |", at: 1)
            return lines.joined(separator: "\n")
        }
    }

    static func supports(_ bundleID: String) -> Bool {
        terminalApps.contains(bundleID) || markdownApps.contains(bundleID) || codeEditors.contains(bundleID)
    }

    static func isVSCodeEditorInput(classes: [String]) -> Bool {
        classes.contains("inputarea") || classes.contains("native-edit-context")
    }

    static func destination(
        bundleID: String, role: String?, subrole: String?, document: String?, isVSCodeEditor: Bool = false
    ) -> Destination? {
        guard let role, inputRoles.contains(role) else { return nil }
        if let subrole, excludedSubroles.contains(subrole) { return nil }
        if terminalApps.contains(bundleID) { return .terminal }
        if markdownApps.contains(bundleID) { return .markdown }
        if bundleID == visualStudioCode {
            guard role == "AXTextArea", isVSCodeEditor else { return nil }
            if let document, isMarkdownDocument(document) { return .markdownCodeEditor }
        }
        return codeEditors.contains(bundleID) ? .codeEditor : nil
    }

    static func isMarkdownDocument(_ document: String) -> Bool {
        let url = URL(string: document)
        let path = url?.scheme == nil ? document : (url?.path ?? document)
        return (path as NSString).pathExtension.lowercased() == "md"
    }

    static func terminalPath(_ path: String) -> String {
        guard !path.unicodeScalars.allSatisfy(shellPathCharacters.contains) else { return path }
        return "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func adaptText(
        _ text: String, title: String?, richTable: Table?, isRich: Bool, destination: Destination
    ) -> Adaptation? {
        if destination.readsTables, let table = richTable ?? Table(tsv: text) {
            return destination == .terminal ? .init(text: table.csv, format: .csv)
                : .init(text: table.markdown, format: .markdownTable)
        }
        if destination == .markdown || destination == .markdownCodeEditor,
           let link = ContentClassifier.linkURL(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
            if let title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let label = markdownLiteral(title.split(whereSeparator: \.isWhitespace).joined(separator: " "))
                let address = link.absoluteString.replacingOccurrences(of: "(", with: "\\(")
                    .replacingOccurrences(of: ")", with: "\\)")
                return .init(text: "[\(label)](\(address))", format: .markdownLink)
            }
            return isRich ? .init(text: link.absoluteString, format: .plainText) : nil
        }
        if isRich, !text.isEmpty, destination != .markdown {
            return .init(text: text, format: .plainText)
        }
        return nil
    }

    private static func markdownLiteral(_ text: String) -> String {
        let special: Set<Character> = ["\\", "`", "*", "_", "[", "]", "<", ">", "~", "|", "&"]
        var result = ""
        for character in text {
            if special.contains(character) { result.append("\\") }
            result.append(character)
        }
        return result
    }
}
