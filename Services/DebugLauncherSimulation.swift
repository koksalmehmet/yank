// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

#if DEBUG
import AppKit

@MainActor
struct DebugLauncherSimulation {
    static let argument = "-YankDebugLauncherFixture"
    static let narrowArgument = "-YankDebugLauncherNarrow"
    static let provider = "fixture"
    static let clipboardText = "TR33 0006 1005 1978 6457 8413 26"

    static let openArgument = "-YankDebugLauncherOpen"
    private static let queryArgument = "-YankDebugLauncherQuery"

    static var isEnabled: Bool { ProcessInfo.processInfo.arguments.contains(argument) }

    static var opensAtLaunchAndStaysOpen: Bool {
        isEnabled || ProcessInfo.processInfo.arguments.contains(openArgument)
    }

    static var requestedQuery: String? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: queryArgument) else { return nil }
        return arguments.dropFirst(index + 1).first
    }

    static var usesNarrowWidth: Bool {
        isEnabled && ProcessInfo.processInfo.arguments.contains(narrowArgument)
    }

    private let opened: [LauncherItem]
    private let results: [LauncherItem]
    private let clips: [LauncherItem]
    private let snippets: [(snippet: LauncherSnippet, symbol: String)]
    private let quicklinks: [LauncherQuicklink]

    init() {
        let systemSettings = Self.app("System Settings", bundleID: "com.apple.systempreferences")
        let messages = Self.app("Messages", bundleID: "com.apple.MobileSMS")
        let console = Self.app("Console", bundleID: "com.apple.Console")
        let restart = Self.row("Restart", icon: .symbol("arrow.clockwise"))

        opened = [
            Self.row("Clipboard History", icon: .symbol("clipboard")),
            Self.app("Safari", bundleID: "com.apple.Safari"),
            Self.app("Terminal", bundleID: "com.apple.Terminal"),
            systemSettings,
            Self.app("Xcode", bundleID: "com.apple.dt.Xcode"),
            Self.app("Notes", bundleID: "com.apple.Notes"),
            messages,
            restart,
            Self.app("Calculator", bundleID: "com.apple.calculator"),
            console
        ]
        results = [
            systemSettings,
            Self.app("Script Editor", bundleID: "com.apple.ScriptEditor2"),
            Self.row("Sleep", icon: .symbol("moon")),
            Self.app("Screenshot", bundleID: "com.apple.screenshot.launcher"),
            Self.app("Screen Sharing", bundleID: "com.apple.ScreenSharing"),
            Self.app("System Information", bundleID: "com.apple.SystemProfiler"),
            restart,
            console,
            messages,
            Self.row("Server costs 2026.pdf", detail: "~/Documents/Finance", icon: .pdf)
        ]
        clips = [
            Self.clip("Notes from the supplier call, 26 November", source: "Notes · 2 min ago"),
            Self.clip("TR33 0006 1005 1978 6457 8413 26", source: "Mail · 9 min ago"),
            Self.clip("https://github.com/search?q=swift+concurrency", source: "Safari · 1 h ago", symbol: "link"),
            Self.clip("Best regards, Deniz Arslan", source: "Mail · 3 h ago"),
            Self.clip("Maslak Mah. No: 4, Sarıyer, İstanbul", source: "Messages · yesterday"),
            Self.clip("+90 212 555 01 42", source: "Contacts · yesterday", symbol: "phone"),
            Self.clip("https://meet.example.com/deniz", source: "Calendar · yesterday", symbol: "link"),
            Self.clip("Payment is due within 14 days of the invoice date.", source: "Pages · Monday"),
            Self.clip("Lumen Studio Ltd. · VKN 1234567890", source: "Numbers · Monday"),
            Self.clip("I am away until Monday and will reply then.", source: "Mail · 20 November")
        ]
        snippets = [
            Self.snippet("Email signature", keyword: ";sig", text: "Best regards,\nDeniz Arslan\nProduct, Lumen Studio\n+90 212 555 01 42"),
            Self.snippet("Company IBAN", keyword: ";iban", text: "TR33 0006 1005 1978 6457 8413 26"),
            Self.snippet("Office address", keyword: ";addr", text: "Lumen Studio\nMaslak Mah. No: 4\nSarıyer, İstanbul"),
            Self.snippet("Meeting link", keyword: ";meet", text: "https://meet.example.com/deniz", symbol: "link"),
            Self.snippet("Support email", keyword: ";help", text: "support@lumen.example", symbol: "envelope"),
            Self.snippet("Office phone", keyword: ";tel", text: "+90 212 555 01 42", symbol: "phone"),
            Self.snippet("Release command", keyword: ";rel", text: "git push origin main && make release", symbol: ClipKind.code.glyph),
            Self.snippet("Thanks reply", keyword: nil, text: "Thank you, I have received it and will reply by Friday."),
            Self.snippet("Out of office", keyword: ";ooo", text: "I am away until Monday and will reply then."),
            Self.snippet("Tax number", keyword: ";vkn", text: "Lumen Studio Ltd. · VKN 1234567890")
        ]
        quicklinks = [
            Self.quicklink("Search GitHub", address: "https://github.com/search?q={query}"),
            Self.quicklink("Translate to English", address: "https://translate.example.com/?to=en&text={query}"),
            Self.quicklink("Maps", address: "https://maps.example.com/search/{query}"),
            Self.quicklink("Search Wikipedia", address: "https://en.wikipedia.org/wiki/Special:Search?search={query}"),
            Self.quicklink("Team calendar", address: "https://calendar.example.com/team/lumen"),
            Self.quicklink("Invoices folder", address: "https://drive.example.com/folders/invoices-2026"),
            Self.quicklink("Server dashboard", address: "https://status.lumen.example/dashboard"),
            Self.quicklink("Design system", address: "https://design.lumen.example")
        ]
    }

    var items: [LauncherItem] { opened + results }

    func makeLibrary() -> LauncherLibrary {
        var library = LauncherLibrary()
        do {
            for (snippet, _) in snippets {
                try library.saveSnippet(
                    id: snippet.id, name: snippet.name, keyword: snippet.keyword, text: snippet.text, now: snippet.createdAt
                )
            }
            for link in quicklinks {
                try library.saveQuicklink(id: link.id, name: link.name, address: link.address, now: link.createdAt)
            }
        } catch {
            Log.app.warning("Could not load the launcher fixture library.")
        }
        return library
    }

    func symbol(for snippet: LauncherSnippet) -> String? {
        snippets.first { $0.snippet.id == snippet.id && $0.snippet.text == snippet.text }?.symbol
    }

    func rows(for query: String, scope: LauncherScope) -> [LauncherItem]? {
        let scopedItems: [LauncherItem]
        switch scope {
        case .all:
            switch query {
            case "": return opened
            case "se": return results
            default: return nil
            }
        case .clips: scopedItems = clips
        case .snippets, .quicklinks: return nil
        }
        guard !query.allSatisfy(\.isWhitespace) else { return scopedItems }

        var registry = LauncherCommandRegistry()
        registry.replaceCommands(of: Self.provider, with: scopedItems.map(\.command))
        let itemsByID = Dictionary(uniqueKeysWithValues: scopedItems.map { ($0.id, $0) })
        return LauncherSearch.commands(matching: query, in: registry, usage: LauncherUsage(),
                                       now: .now, limit: scopedItems.count).compactMap { itemsByID[$0.id] }
    }

    private static func app(_ title: String, bundleID: String) -> LauncherItem {
        let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
        return row(title, icon: .application(url),
                   otherActions: [LauncherAction.showInFinder.commandAction, LauncherAction.copyPath.commandAction])
    }

    private static func clip(_ title: String, source: String, symbol: String = ClipKind.note.glyph) -> LauncherItem {
        let clip = ClipboardItem(type: .text, textContent: title)
        return row(title, detail: source, icon: .symbol(symbol), scope: .clips, defaultAction: .paste,
                   otherActions: [.copy, .saveSnippet], content: .clip(clip))
    }

    private static func snippet(
        _ title: String, keyword: String?, text: String, symbol: String = ClipKind.note.glyph
    ) -> (LauncherSnippet, String) {
        let snippet = LauncherSnippet(id: UUID(), name: title, keyword: keyword, text: text, now: .now)
        return (snippet, symbol)
    }

    private static func quicklink(_ title: String, address: String) -> LauncherQuicklink {
        LauncherQuicklink(id: UUID(), name: title, address: address, now: .now)
    }

    private static func row(
        _ title: String, detail: String? = nil, icon: LauncherItem.Icon,
        scope: LauncherScope = .all,
        defaultAction: LauncherCommand.Action = LauncherAction.open.commandAction,
        otherActions: [LauncherCommand.Action] = [], content: LauncherItem.Content = .command
    ) -> LauncherItem {
        LauncherItem(
            command: LauncherCommand(
                id: .init(provider: provider, name: title),
                title: title,
                subtitle: detail,
                keywords: scope == .all ? [] : [detail].compactMap { $0 },
                defaultAction: defaultAction,
                otherActions: otherActions
            ),
            icon: icon,
            scope: scope,
            content: content
        )
    }
}
#endif
