// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

#if DEBUG
import SwiftUI

enum IOSLibraryFixture: String {
    case snippets
    case empty = "snippets.empty"
    case edit = "snippet.edit"
    case editError = "snippet.edit.error"
    case quicklinks
    case query = "quicklink.query"

    static let current: Self? = {
        let arguments = ProcessInfo.processInfo.arguments
        guard let flag = arguments.firstIndex(of: "-YankDebugLibraryFixture"),
              let value = arguments.dropFirst(flag + 1).first else { return nil }
        return Self(rawValue: value)
    }()

    private static let sampleSnippets: [(name: String, keyword: String?, text: String)] = [
        ("Email signature", ";sig", "Best regards,\nDeniz Arslan\nProduct, Lumen Studio\n+90 212 555 01 42"),
        ("Company IBAN", ";iban", "TR33 0006 1005 1978 6457 8413 26"),
        ("Office address", ";addr", "Lumen Studio\nMaslak Mah. No: 4\nSarıyer, İstanbul"),
        ("Meeting link", ";meet", "https://meet.example.com/deniz"),
        ("Support email", ";help", "support@lumen.example"),
        ("Office phone", ";tel", "+90 212 555 01 42"),
        ("Release command", ";rel", "git push origin main && make release"),
        ("Thanks reply", nil, "Thank you, I have received it and will reply by Friday."),
        ("Out of office", ";ooo", "I am away until Monday and will reply then."),
        ("Tax number", ";vkn", "Lumen Studio Ltd. · VKN 1234567890")
    ]

    private static let sampleLinks = [
        ("Search docs", "https://docs.lumen.example/search?q={query}"),
        ("Translate to English", "https://translate.example.com/?to=en&text={query}"),
        ("Maps", "https://maps.example.com/search/{query}"),
        ("Search Wikipedia", "https://en.wikipedia.org/wiki/Special:Search?search={query}"),
        ("Team calendar", "https://calendar.example.com/team/lumen"),
        ("Invoices folder", "https://drive.example.com/folders/invoices-2026"),
        ("Server dashboard", "https://status.lumen.example/dashboard"),
        ("Design system", "https://design.lumen.example")
    ]

    @MainActor
    func view() -> some View {
        let snippets = self == .empty ? [] : Self.sampleSnippets.enumerated().map { index, sample in
            LauncherSnippet(
                id: UUID(), name: sample.name, keyword: self == .editError && index == 0 ? nil : sample.keyword,
                text: sample.text, now: Date(timeIntervalSinceReferenceDate: Double(index))
            )
        }
        let links = Self.sampleLinks.enumerated().map { index, pair in
            LauncherQuicklink(id: UUID(), name: pair.0, address: pair.1,
                              now: Date(timeIntervalSinceReferenceDate: Double(index)))
        }
        var editor: LauncherLibraryDraft?
        if let signature = snippets.first, self == .edit || self == .editError {
            editor = LauncherLibraryDraft(signature, keyword: signature.keyword)
            editor?.keyword = ";sig"
        }
        var library = LauncherLibrary(allSnippets: snippets, allQuicklinks: links)
        if self == .editError {
            let team = LauncherSnippet(id: UUID(), name: "Team signature", keyword: ";sig",
                                       text: "Lumen Studio", now: .now)
            library = LauncherLibrary(allSnippets: snippets + [team], allQuicklinks: links)
        }
        let query = self == .query ? links.first.map { IOSQuicklinkQuery(link: $0, text: "release checklist") } : nil
        return NavigationStack {
            IOSLauncherLibraryView(
                store: IOSLauncherLibraryStore(fixture: library), theme: .amber,
                scope: self == .quicklinks || self == .query ? .quicklinks : .snippets,
                editor: editor, quicklinkQuery: query, fixtureClipboard: Self.sampleSnippets[1].text
            )
        }
        .tint(AppTheme.amber.foreground)
    }
}
#endif
