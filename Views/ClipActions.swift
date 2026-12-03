// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
import UniformTypeIdentifiers

@MainActor
enum ClipSourceAction {
    static let title = "Show Source"
    static let symbol = "arrow.up.right.square"

    static func action(
        for item: ClipboardItem, store: ClipboardStore, onNotice: @escaping (String) -> Void
    ) -> (@MainActor () -> Void)? {
        let id = item.id
        guard store.clipSource(for: id) != nil else { return nil }
        return {
            guard let source = store.clipSource(for: id) else { return }
            if let failure = open(source) { onNotice(failure) }
        }
    }

    static func open(_ source: ClipSource) -> String? {
        let metadata: ClipSourceOpening.FileMetadata?
        if source.url.isFileURL {
            let url = source.url.resolvingSymlinksInPath()
            do {
                let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
                let values: URLResourceValues
                do {
                    values = try url.resourceValues(forKeys: [.contentTypeKey, .isApplicationKey, .isAliasFileKey])
                } catch {
                    guard FileManager.default.fileExists(atPath: url.path) else { throw error }
                    Log.app.warning("Could not identify the clip source’s file type.")
                    values = URLResourceValues()
                }
                let contentType = values.contentType.flatMap { $0.isDynamic ? nil : $0 }
                metadata = .init(
                    url: url, contentType: contentType?.identifier,
                    contentTypeSupertypes: Set(contentType?.supertypes.map(\.identifier) ?? []),
                    permissions: attributes[.posixPermissions] as? Int,
                    isRegularFile: attributes[.type] as? FileAttributeType == .typeRegular,
                    isApplication: values.isApplication == true,
                    isAlias: values.isAliasFile == true
                )
            } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
                metadata = nil
            } catch {
                return "Could not open the source"
            }
        } else {
            metadata = nil
        }

        switch ClipSourceOpening.decide(for: source, file: metadata) {
        case let .open(url):
            return NSWorkspace.shared.open(url) ? nil : "Could not open the source"
        case let .reveal(url):
            NSWorkspace.shared.activateFileViewerSelecting([url])
            return nil
        case .missingFile:
            return "The source file is no longer there"
        }
    }
}
