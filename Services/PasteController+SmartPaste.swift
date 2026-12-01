// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
@preconcurrency import ApplicationServices

@MainActor
extension PasteController {
    struct PreparedSmartPaste {
        let adaptation: SmartPasteRules.Adaptation
        var imageURL: URL? = nil
    }

    static func smartPasteDestination(for app: NSRunningApplication?) -> SmartPasteRules.Destination? {
        guard let app, !app.isTerminated, let bundleID = app.bundleIdentifier,
              SmartPasteRules.supports(bundleID), AXIsProcessTrusted(),
              let application = CaretLauncherTarget.application(pid: app.processIdentifier) else { return nil }
        guard let field = FocusedInputFrameProvider.elementAttribute(application, kAXFocusedUIElementAttribute as CFString),
              CaretLauncherTarget.setMessagingTimeout(for: field),
              let role = FocusedInputFrameProvider.stringAttribute(field, kAXRoleAttribute as CFString) else { return nil }
        let subrole = FocusedInputFrameProvider.stringAttribute(field, kAXSubroleAttribute as CFString)
        let isVSCodeEditor = bundleID == SmartPasteRules.visualStudioCode && role == kAXTextAreaRole
            && SmartPasteRules.isVSCodeEditorInput(classes: FocusedInputFrameProvider.domClasses(of: field))
        let document = isVSCodeEditor
            ? focusedDocument(in: application, field: field) : nil
        return SmartPasteRules.destination(bundleID: bundleID, role: role, subrole: subrole,
                                           document: document, isVSCodeEditor: isVSCodeEditor)
    }

    private static func focusedDocument(in application: AXUIElement, field: AXUIElement) -> String? {
        let attribute = kAXDocumentAttribute as CFString
        if let document = FocusedInputFrameProvider.stringAttribute(field, attribute) { return document }
        guard let window = FocusedInputFrameProvider.elementAttribute(application, kAXFocusedWindowAttribute as CFString),
              CaretLauncherTarget.setMessagingTimeout(for: window) else {
            return nil
        }
        if let document = FocusedInputFrameProvider.stringAttribute(window, attribute) { return document }
        guard let title = FocusedInputFrameProvider.stringAttribute(window, kAXTitleAttribute as CFString) else { return nil }
        for separator in [" — ", " - "] {
            if let range = title.range(of: separator) { return String(title[..<range.lowerBound]) }
        }
        return title
    }

    static func prepareSmartPaste(
        _ prepared: PreparedSingleContent, item: ClipboardItem, store: ClipboardStore, destination: SmartPasteRules.Destination
    ) async -> PreparedSmartPaste? {
        switch prepared.fallback {
        case .text(let text):
            return await smartPasteText(text, item: item, archive: prepared.richArchive, destination: destination)
                .map { PreparedSmartPaste(adaptation: $0) }
        case .imageFile(let url, _) where destination == .terminal:
            return imagePathPaste(for: url)
        case .imageData(let data) where destination == .terminal:
            guard store.canPaste(item), let directory = getTempDirectory() else { return nil }
            let url = directory.appendingPathComponent("image-0001.png")
            if item.expiration != nil {
                guard writeSmartPasteImage(data, to: url) else { return nil }
                store.trackTemporaryImage(url, for: item)
            } else {
                let written = await Task.detached(priority: .utility) { writeSmartPasteImage(data, to: url) }.value
                guard written else { return nil }
            }
            return imagePathPaste(for: url)
        case .none, .imageFile, .imageData:
            return nil
        }
    }

    private static func imagePathPaste(for url: URL) -> PreparedSmartPaste {
        let text = SmartPasteRules.terminalPath(url.path)
        return PreparedSmartPaste(adaptation: .init(text: text, format: .imagePath), imageURL: url)
    }

    static func smartPasteText(
        _ text: String, item: ClipboardItem, archive: PasteboardArchive?, destination: SmartPasteRules.Destination
    ) async -> SmartPasteRules.Adaptation? {
        let richTable: SmartPasteRules.Table?
        if destination.readsTables, let archive {
            richTable = await archivedTable(in: archive)
        } else {
            richTable = nil
        }
        let title = archive?.capturedLinkTitle ?? item.aiTitle
        return SmartPasteRules.adaptText(
            text, title: title, richTable: richTable, isRich: archive?.isEmpty == false, destination: destination
        )
    }

    private static func archivedTable(in archive: PasteboardArchive) async -> SmartPasteRules.Table? {
        if let html = archive.representations.first(where: { $0.uti == NSPasteboard.PasteboardType.html.rawValue }),
           let table = await Task.detached(priority: .userInitiated, operation: { htmlTable(data: html.data) }).value {
            return table
        }
        guard !Task.isCancelled else { return nil }
        for representation in archive.representations {
            let documentType: NSAttributedString.DocumentType
            switch representation.uti {
            case NSPasteboard.PasteboardType.rtf.rawValue: documentType = .rtf
            case NSPasteboard.PasteboardType.rtfd.rawValue: documentType = .rtfd
            default: continue
            }
            if let table = richTextTable(data: representation.data, documentType: documentType) { return table }
        }
        return nil
    }

    nonisolated static func htmlTable(data: Data) -> SmartPasteRules.Table? {
        do {
            let document = try XMLDocument(data: data, options: [.documentTidyHTML, .nodeLoadExternalEntitiesNever])
            let tables = try document.nodes(forXPath: "//*[local-name()='table']")
            guard tables.count == 1, let table = tables.first else { return nil }
            let rows = try table.nodes(forXPath: "./*[local-name()='tr'] | ./*/*[local-name()='tr']")
            var grid = RichTableGrid()
            for (rowIndex, row) in rows.enumerated() {
                let cells = try row.nodes(forXPath: "./*[local-name()='th' or local-name()='td']")
                var column = 0
                for cell in cells {
                    guard let element = cell as? XMLElement else { return nil }
                    while grid.contains(row: rowIndex, column: column) { column += 1 }
                    let remainingRows = rows.count - rowIndex
                    let rowSpan = htmlSpan(element, attribute: "rowspan")
                    let height = rowSpan == 0 ? remainingRows : min(rowSpan, remainingRows)
                    let width = max(1, htmlSpan(element, attribute: "colspan"))
                    let text = htmlCellText(element).trimmingCharacters(in: .whitespacesAndNewlines)
                    guard grid.place(text, row: rowIndex, column: column, height: height, width: width) else { return nil }
                    column += width
                }
            }
            return grid.table(minimumRows: rows.count)
        } catch {
            Log.paste.warning("Could not read a pasted HTML table.")
            return nil
        }
    }

    private nonisolated static func htmlSpan(_ cell: XMLElement, attribute: String) -> Int {
        guard let value = cell.attribute(forName: attribute)?.stringValue, let span = Int(value), span >= 0 else {
            return 1
        }
        return span
    }

    private nonisolated static func htmlCellText(_ node: XMLNode) -> String {
        switch node.kind {
        case .text: return node.stringValue ?? ""
        case .element:
            switch node.localName {
            case "br": return "\n"
            case "script", "style": return ""
            default: return (node.children ?? []).map(htmlCellText).joined()
            }
        default: return ""
        }
    }

    static func richTextTable(
        data: Data, documentType: NSAttributedString.DocumentType
    ) -> SmartPasteRules.Table? {
        let attributed: NSAttributedString
        do {
            attributed = try NSAttributedString(data: data, options: [.documentType: documentType], documentAttributes: nil)
        } catch {
            Log.paste.warning("Could not read a pasted rich-text table.")
            return nil
        }
        let text = attributed.string as NSString
        var table: NSTextTable?
        var contents: [NSTextTableBlock: String] = [:]
        var supported = true
        attributed.enumerateAttribute(.paragraphStyle, in: NSRange(location: 0, length: attributed.length)) { value, range, stop in
            guard let style = value as? NSParagraphStyle,
                  let cell = style.textBlocks.first as? NSTextTableBlock else { return }
            guard style.textBlocks.count == 1,
                  table == nil || table === cell.table else {
                supported = false
                stop.pointee = true
                return
            }
            table = cell.table
            contents[cell, default: ""] += text.substring(with: range)
        }
        guard supported, let table, table.numberOfColumns > 0 else { return nil }
        var grid = RichTableGrid()
        for (cell, content) in contents {
            guard grid.place(content.trimmingCharacters(in: .newlines),
                             row: cell.startingRow, column: cell.startingColumn,
                             height: cell.rowSpan, width: cell.columnSpan) else { return nil }
        }
        return grid.table(minimumColumns: table.numberOfColumns)
    }

    private nonisolated static func writeSmartPasteImage(_ data: Data, to url: URL) -> Bool {
        do {
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            Log.paste.error("Failed to write the temporary PNG for Smart Paste.")
            removeTempFiles(for: [url])
            return false
        }
    }
}

private struct RichTableGrid {
    private static let maximumCells = 100_000
    private var cells: [Int: [Int: String]] = [:]
    private var rowCount = 0
    private var columnCount = 0

    func contains(row: Int, column: Int) -> Bool { cells[row]?[column] != nil }

    mutating func place(_ value: String, row: Int, column: Int, height: Int, width: Int) -> Bool {
        guard row >= 0, column >= 0, height > 0, width > 0,
              height <= Self.maximumCells - row, width <= Self.maximumCells - column else { return false }
        let endRow = row + height
        let endColumn = column + width
        let newRowCount = max(rowCount, endRow)
        let newColumnCount = max(columnCount, endColumn)
        guard newRowCount <= Self.maximumCells / newColumnCount else { return false }
        for rowIndex in row..<endRow {
            for columnIndex in column..<endColumn {
                guard !contains(row: rowIndex, column: columnIndex) else { return false }
                cells[rowIndex, default: [:]][columnIndex] = rowIndex == row && columnIndex == column ? value : ""
            }
        }
        rowCount = newRowCount
        columnCount = newColumnCount
        return true
    }

    func table(minimumRows: Int = 0, minimumColumns: Int = 0) -> SmartPasteRules.Table? {
        let rows = max(rowCount, minimumRows)
        let columns = max(columnCount, minimumColumns)
        guard rowCount > 0, columnCount > 0, rows <= Self.maximumCells / columns else { return nil }
        return SmartPasteRules.Table((0..<rows).map { row in
            (0..<columns).map { column in cells[row]?[column] ?? "" }
        })
    }
}
