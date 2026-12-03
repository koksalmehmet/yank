// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

enum ClipSourceOpening: Equatable {
    case open(URL)
    case reveal(URL)
    case missingFile

    struct FileMetadata {
        let url: URL
        let contentType: String?
        let contentTypeSupertypes: Set<String>
        let permissions: Int?
        let isRegularFile: Bool
        let isApplication: Bool
        let isAlias: Bool
    }

    private static let executePermissionBits = 0o111
    private static let passiveDocumentTypes: Set<String> = [
        "public.plain-text", "net.daringfireball.markdown",
        "public.rtf", "com.apple.flat-rtfd", "com.adobe.pdf",
        "public.image", "public.audio", "public.movie", "public.video",
        "com.microsoft.word.doc", "org.openxmlformats.wordprocessingml.document",
        "com.microsoft.excel.xls", "org.openxmlformats.spreadsheetml.sheet",
        "com.microsoft.powerpoint.ppt", "org.openxmlformats.presentationml.presentation",
        "org.oasis-open.opendocument.text", "org.oasis-open.opendocument.spreadsheet",
        "org.oasis-open.opendocument.presentation",
        "com.apple.iwork.pages.sffpages", "com.apple.iwork.numbers.sffnumbers", "com.apple.iwork.keynote.sffkey"
    ]
    private static let codeTypes: Set<String> = ["public.source-code", "public.script", "public.executable"]

    static func decide(for source: ClipSource, file: FileMetadata? = nil) -> Self {
        guard source.url.isFileURL else { return .open(source.url) }
        guard let file else { return .missingFile }
        guard file.isRegularFile, !file.isApplication, !file.isAlias,
              let type = file.contentType, let permissions = file.permissions,
              permissions & executePermissionBits == 0 else {
            return .reveal(source.url)
        }
        let types = Set(file.contentTypeSupertypes.union([type]).map { $0.lowercased() })
        guard !types.isDisjoint(with: passiveDocumentTypes), types.isDisjoint(with: codeTypes) else {
            return .reveal(source.url)
        }
        return .open(file.url)
    }
}
