// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

enum YankCommandID: String, Sendable {
    case clipboardHistory
    case settings
    case openYank
    case grabText
    case pickColour
    case translate
    case openShelf
    case fixWriting
    case changeTone
    case draftReplies
    case packContext
    case askScreen
    case newPrompt
    case awakeOneHour
    case awakeThreeHours
    case awakeIndefinitely
    case allowSleep
    case forgetMemoryApp
    case forgetMemoryToday
    case forgetMemoryLastWeek
    case forgetMemoryRange
    case makeTool
    case openApp
    case searchFiles
    case moveFiles
    case trashFiles
    case copyText
    case createReminder
    case runShortcut
    case webSearch
    case moveWindow
    case resizeWindow
    case snapWindow
    case runMenuItem
    case createEvent
    case listEvents
    case listReminders
    case expandSnippet
    case startTimer
    case listTimers
    case addToShelf
    case listShelf
    case openFile
    case openURL
}

struct YankCommand: Sendable, Identifiable {
    enum Start: Sendable {
        case leading
        case commands
    }

    enum Kind: Sendable {
        case yank
        case builtIn
        case tool
    }

    enum Shortcut: Sendable {
        case clipboard
        case fixed(String)
    }

    struct Row: Sendable {
        let provider: String
        let name: String
        let kind: Kind
        let start: Start?
        let subtitle: String?
        let action: LauncherCommand.Action
        let colourFormats: Bool
        let onlyWhileAwake: Bool

        init(
            provider: String,
            name: String,
            kind: Kind = .builtIn,
            start: Start? = .commands,
            subtitle: String? = nil,
            action: LauncherCommand.Action = .run,
            colourFormats: Bool = false,
            onlyWhileAwake: Bool = false
        ) {
            self.provider = provider
            self.name = name
            self.kind = kind
            self.start = start
            self.subtitle = subtitle
            self.action = action
            self.colourFormats = colourFormats
            self.onlyWhileAwake = onlyWhileAwake
        }
    }

    struct Menu: Sendable {
        var title: String?
        var key = ""
    }

    struct UserPlan: Sendable {
        let detail: String
        let inputs: [(key: String, type: String, optional: Bool)]
        let effect: YankActionEffect
    }

    let id: String
    let builtin: YankCommandID?
    let title: String
    let symbol: String
    let keywords: [String]
    let tool: YankTool.ID?
    let shortcut: Shortcut?
    let launcher: Row?
    let planID: String?
    let planAction: YankAction?
    let userPlan: UserPlan?
    let menu: Menu?
    let awake: LauncherKeepAwake.Interval?

    var menuTitle: String { menu?.title ?? title }
    var menuKey: String { menu?.key ?? "" }
    var agents: Bool { planAction != nil }

    var needsAgentApproval: Bool {
        guard let planAction else { return false }
        return planAction.effect.needsApproval
            || builtin == .openApp
            || builtin == .searchFiles
            || builtin == .grabText
            || builtin == .openFile
            || builtin == .pickColour
            || builtin == .listEvents
            || builtin == .listReminders
            || builtin == .expandSnippet
            || builtin == .listShelf
    }

    fileprivate init(
        _ builtin: YankCommandID?,
        _ title: String,
        _ symbol: String,
        keywords: [String] = [],
        tool: YankTool.ID? = nil,
        shortcut: Shortcut? = nil,
        launcher: Row? = nil,
        menu: Menu? = nil,
        awake: LauncherKeepAwake.Interval? = nil,
        plan: String? = nil,
        detail: String? = nil,
        inputs: [YankActionKey: YankActionInput] = [:],
        output: YankActionOutputKind = .none,
        effect: YankActionEffect = .reads,
        userPlan: UserPlan? = nil,
        id: String? = nil
    ) {
        self.id = id ?? builtin?.rawValue ?? ""
        self.builtin = builtin
        self.title = title
        self.symbol = symbol
        self.keywords = keywords
        self.tool = tool
        self.shortcut = shortcut
        self.launcher = launcher
        self.planID = if userPlan != nil {
            plan
        } else if detail == nil {
            nil
        } else {
            plan ?? (builtin == .translate ? "translateText" : builtin?.rawValue)
        }
        self.planAction = detail.map { description in
            YankAction(title, description, symbol, inputs, output: output, effect: effect)
        }
        self.userPlan = userPlan
        self.menu = menu
        self.awake = awake
    }

    static func user(_ manifest: YankToolManifest, shortcutLabel: String? = nil) -> Self {
        Self(
            nil,
            manifest.name,
            manifest.icon,
            keywords: manifest.keywords,
            shortcut: shortcutLabel.map { .fixed($0) },
            launcher: Row(
                provider: YankToolLibrary.provider,
                name: manifest.id,
                kind: .tool,
                subtitle: manifest.description
            ),
            plan: manifest.id,
            userPlan: UserPlan(
                detail: manifest.description,
                inputs: manifest.inputs.map { input in
                    (key: input.key, type: input.type.rawValue, optional: !input.required)
                },
                effect: manifest.effect
            ),
            id: manifest.id
        )
    }

    func launcherItem(clipboardShortcut: String = "", translationInput: String? = nil) -> LauncherItem {
        guard let launcher else { preconditionFailure("\(title) is not a launcher command.") }
        let typed = builtin == .translate ? translationInput : nil
        let label: String? = switch shortcut {
        case .clipboard:
            clipboardShortcut
        case let .fixed(text):
            text
        case nil:
            nil
        }
        let content: LauncherItem.Content = if launcher.kind == .builtIn, let builtin {
            .builtIn(builtin, translationInput: typed)
        } else {
            .command
        }
        let otherActions = launcher.colourFormats ? LauncherPickedColour.Format.allCases.map(\.action) : []
        return LauncherItem(
            command: LauncherCommand(
                id: .init(provider: launcher.provider, name: launcher.name),
                title: title,
                subtitle: typed ?? launcher.subtitle,
                keywords: keywords,
                defaultAction: launcher.action,
                otherActions: otherActions
            ),
            icon: .symbol(symbol),
            content: content,
            shortcutLabel: label
        )
    }

    func instructionLine() -> String {
        if let planAction, let planID {
            let fields = Self.fields(planAction, " (optional)")
            return "\(planID)(\(fields)) -> \(planAction.output.rawValue) [\(planAction.effect.rawValue)]. \(planAction.description)"
        }
        guard let userPlan, let planID else { return "" }
        let fields = userPlan.inputs.map { input in
            "\(input.key): \(input.type)\(input.optional ? " (optional)" : "")"
        }.joined(separator: ", ")
        return "\(planID)(\(fields)) -> text [\(userPlan.effect.rawValue)]. \(userPlan.detail)"
    }

    func agentLine() -> String {
        guard let planAction, let planID else { return "" }
        let effect = needsAgentApproval ? "approval" : planAction.effect.rawValue
        return "\(planID)(\(Self.fields(planAction, "?"))) [\(effect)]"
    }

    private static func fields(_ action: YankAction, _ optional: String) -> String {
        action.orderedKeys.compactMap { key in
            action.inputs[key].map { input in
                "\(key.rawValue): \(input.kind.rawValue)\(input.optional ? optional : "")"
            }
        }.joined(separator: ", ")
    }
}

enum YankCommandCatalog {
    static let yankProvider = "yank"
    static let memoryProvider = "memory"

    static let planOrder: [YankCommandID] = [
        .openApp,
        .searchFiles,
        .moveFiles,
        .trashFiles,
        .copyText,
        .grabText,
        .createReminder,
        .translate,
        .runShortcut,
        .webSearch,
        .moveWindow,
        .resizeWindow,
        .snapWindow,
        .runMenuItem,
        .createEvent,
        .listEvents,
        .listReminders,
        .expandSnippet,
        .startTimer,
        .listTimers,
        .addToShelf,
        .listShelf,
        .awakeOneHour,
        .awakeThreeHours,
        .awakeIndefinitely,
        .allowSleep,
        .pickColour,
        .openFile,
        .openURL,
    ]

    private static let awakeKeywords = [
        "caffeinate",
        "awake",
        "sleep",
        "amphetamine",
        "keep awake",
    ]

    static let builtin: [YankCommand] = [
        .init(
            .clipboardHistory,
            "Clipboard History",
            "clipboard",
            tool: .launcher,
            shortcut: .clipboard,
            launcher: YankCommand.Row(
                provider: yankProvider,
                name: "clipboardHistory",
                kind: .yank,
                start: .leading,
                action: .open
            ),
            menu: YankCommand.Menu()
        ),
        .init(
            .settings,
            "Settings",
            "slider.horizontal.3",
            tool: .launcher,
            shortcut: .fixed("⌘,"),
            launcher: YankCommand.Row(
                provider: yankProvider,
                name: "settings",
                kind: .yank,
                start: .leading,
                action: .open
            ),
            menu: YankCommand.Menu(title: "Settings…", key: ",")
        ),
        .init(
            .openYank,
            "Open Yank",
            "command",
            tool: .launcher,
            menu: YankCommand.Menu()
        ),
        .init(
            .grabText,
            "Grab Text",
            "text.viewfinder",
            keywords: ["ocr", "text", "screen", "capture", "copy text"],
            tool: .screenText,
            launcher: YankCommand.Row(provider: YankTool.ID.screenText.rawValue, name: "grabText"),
            detail: "Recognize text in image files on this Mac.",
            inputs: [.files: .init(.files)],
            output: .text
        ),
        .init(
            .pickColour,
            "Pick Colour",
            "eyedropper",
            keywords: ["color", "colour", "eyedropper", "hex", "picker"],
            tool: .colourPicker,
            launcher: YankCommand.Row(
                provider: YankTool.ID.colourPicker.rawValue,
                name: "pickColour",
                colourFormats: true
            ),
            detail: "Pick a colour from the screen and return its hex value.",
            output: .text
        ),
        .init(
            .translate,
            "Translate",
            "translate",
            keywords: ["translate", "language", "vertaal", "çeviri", "tr"],
            tool: .translate,
            launcher: YankCommand.Row(provider: YankTool.ID.translate.rawValue, name: "translate"),
            detail: "Translate text on this Mac into the language chosen in Yank Settings.",
            inputs: [.text: .init(.string)],
            output: .text
        ),
        .init(
            .openShelf,
            "Open Shelf",
            "tray",
            keywords: ["shelf", "file shelf", "drop", "staged files"],
            tool: .shelf,
            launcher: YankCommand.Row(provider: YankTool.ID.shelf.rawValue, name: "openShelf"),
            menu: YankCommand.Menu(title: "Shelf")
        ),
        .init(
            .fixWriting,
            "Fix",
            "text.badge.checkmark",
            keywords: ["fix", "spelling", "grammar", "proofread", "correct", "writing"],
            tool: .writing,
            launcher: YankCommand.Row(provider: YankTool.ID.writing.rawValue, name: "fixWriting")
        ),
        .init(
            .changeTone,
            "Change tone…",
            "slider.horizontal.3",
            keywords: [
                "tone",
                "change tone",
                "rewrite",
                "shorter",
                "friendlier",
                "formal",
                "longer",
                "writing",
            ],
            tool: .writing,
            launcher: YankCommand.Row(provider: YankTool.ID.writing.rawValue, name: "changeTone")
        ),
        .init(
            .draftReplies,
            "Draft replies",
            "arrowshape.turn.up.left",
            keywords: [
                "reply",
                "replies",
                "draft",
                "draft replies",
                "respond",
                "message",
                "writing",
            ],
            tool: .writing,
            launcher: YankCommand.Row(provider: YankTool.ID.writing.rawValue, name: "draftReplies")
        ),
        .init(
            .packContext,
            "Pack context",
            "square.stack.3d.up",
            keywords: ["context", "pack", "markdown", "selection", "files"],
            tool: .launcher,
            launcher: YankCommand.Row(provider: "context", name: "packContext")
        ),
        .init(
            .askScreen,
            "Ask about the screen",
            "camera.viewfinder",
            keywords: ["screen", "window", "ask", "capture", "image"],
            tool: .launcher,
            launcher: YankCommand.Row(provider: "screenAsk", name: "askScreen")
        ),
        .init(
            .newPrompt,
            "New prompt",
            "quote.bubble",
            keywords: ["prompt", "template", "variable", "saved prompt"],
            tool: .launcher,
            launcher: YankCommand.Row(provider: "prompts", name: "newPrompt")
        ),
        .init(
            .awakeOneHour,
            "Keep Awake for 1 hour",
            "cup.and.saucer",
            keywords: awakeKeywords,
            tool: .keepAwake,
            launcher: YankCommand.Row(provider: YankTool.ID.keepAwake.rawValue, name: "awakeOneHour"),
            awake: .oneHour,
            detail: "Keep the display awake for one hour.",
            effect: .changes
        ),
        .init(
            .awakeThreeHours,
            "Keep Awake for 3 hours",
            "cup.and.saucer",
            keywords: awakeKeywords,
            tool: .keepAwake,
            launcher: YankCommand.Row(
                provider: YankTool.ID.keepAwake.rawValue,
                name: "awakeThreeHours",
                start: nil
            ),
            awake: .threeHours,
            detail: "Keep the display awake for three hours.",
            effect: .changes
        ),
        .init(
            .awakeIndefinitely,
            "Keep Awake until turned off",
            "cup.and.saucer",
            keywords: awakeKeywords,
            tool: .keepAwake,
            launcher: YankCommand.Row(
                provider: YankTool.ID.keepAwake.rawValue,
                name: "awakeIndefinitely",
                start: nil
            ),
            awake: .indefinite,
            detail: "Keep the display awake until Allow Sleep runs.",
            effect: .changes
        ),
        .init(
            .allowSleep,
            "Allow Sleep",
            "moon",
            keywords: awakeKeywords,
            tool: .keepAwake,
            launcher: YankCommand.Row(
                provider: YankTool.ID.keepAwake.rawValue,
                name: "allowSleep",
                onlyWhileAwake: true
            ),
            menu: YankCommand.Menu(),
            detail: "Allow the display to sleep.",
            effect: .changes
        ),
        .init(
            .forgetMemoryApp,
            "Forget Memory from an App…",
            "eraser",
            keywords: ["forget", "memory", "history", "app", "privacy", "erase"],
            tool: .launcher,
            launcher: YankCommand.Row(provider: memoryProvider, name: "forgetMemoryApp", start: nil)
        ),
        .init(
            .forgetMemoryToday,
            "Forget Today’s Memory",
            "eraser",
            keywords: ["forget", "memory", "history", "today", "time", "range", "privacy", "erase"],
            tool: .launcher,
            launcher: YankCommand.Row(provider: memoryProvider, name: "forgetMemoryToday", start: nil)
        ),
        .init(
            .forgetMemoryLastWeek,
            "Forget Last 7 Days of Memory",
            "eraser",
            keywords: ["forget", "memory", "history", "week", "7 days", "seven days", "time", "range", "privacy", "erase"],
            tool: .launcher,
            launcher: YankCommand.Row(provider: memoryProvider, name: "forgetMemoryLastWeek", start: nil)
        ),
        .init(
            .forgetMemoryRange,
            "Forget Memory for a Time Range…",
            "eraser",
            keywords: ["forget", "memory", "history", "time", "range", "dates", "custom", "privacy", "erase"],
            tool: .launcher,
            launcher: YankCommand.Row(provider: memoryProvider, name: "forgetMemoryRange", start: nil)
        ),
        .init(
            .makeTool,
            "Make a Tool…",
            "wrench.and.screwdriver",
            keywords: ["tool", "script", "make"],
            launcher: YankCommand.Row(
                provider: YankToolLibrary.provider,
                name: YankToolLibrary.makeCommand,
                kind: .tool,
                subtitle: "Describe a tool and Yank writes it"
            )
        ),
        .init(
            .openApp,
            "Open App",
            "macwindow",
            tool: .applications,
            detail: "Open an installed Mac app by exact name or bundle identifier.",
            inputs: [.app: .init(.app)]
        ),
        .init(
            .searchFiles,
            "Search Files",
            "magnifyingglass",
            tool: .files,
            detail: "Find files whose names contain the query. A chosen folder is read directly; otherwise Spotlight searches the home folder.",
            inputs: [
                .query: .init(.string),
                .folder: .init(.string, optional: true),
                .limit: .init(.number, optional: true),
            ],
            output: .files
        ),
        .init(
            .moveFiles,
            "Move Files",
            "folder",
            tool: .files,
            detail: "Move files into a folder, creating the folder if needed.",
            inputs: [
                .files: .init(.files),
                .folder: .init(.string),
            ],
            output: .files,
            effect: .changes
        ),
        .init(
            .trashFiles,
            "Move Files to Trash",
            "trash",
            tool: .files,
            detail: "Move files to the Trash so they can be put back.",
            inputs: [.files: .init(.files)],
            effect: .changes
        ),
        .init(
            .copyText,
            "Copy Text",
            "document.on.document",
            detail: "Replace the text on the clipboard.",
            inputs: [.text: .init(.string)],
            effect: .changes
        ),
        .init(
            .createReminder,
            "Create Reminder",
            "checklist",
            tool: .reminders,
            detail: "Add a reminder to the default list, with an optional due date.",
            inputs: [
                .title: .init(.string),
                .date: .init(.date, optional: true),
            ],
            effect: .changes
        ),
        .init(
            .runShortcut,
            "Run Shortcut",
            "bolt",
            tool: .shortcuts,
            detail: "Run an installed Shortcuts workflow by exact name. Its own actions may make changes.",
            inputs: [.name: .init(.string)],
            effect: .sends
        ),
        .init(
            .webSearch,
            "Search the Web",
            "globe",
            detail: "Send the search query to the web in the default browser.",
            inputs: [.query: .init(.string)],
            effect: .sends
        ),
        .init(
            .moveWindow,
            "Move Window",
            "macwindow",
            tool: .windows,
            detail: "Move the front app’s focused window. x and y are whole points from the top left of the main display.",
            inputs: [.x: .init(.number), .y: .init(.number)],
            effect: .changes
        ),
        .init(
            .resizeWindow,
            "Resize Window",
            "macwindow",
            tool: .windows,
            detail: "Resize the front app’s focused window. Width and height are positive whole points.",
            inputs: [.width: .init(.number), .height: .init(.number)],
            effect: .changes
        ),
        .init(
            .snapWindow,
            "Snap Window",
            "macwindow",
            tool: .windows,
            detail: "Snap the front app’s focused window. Place is leftHalf, rightHalf, topHalf, bottomHalf, topLeft, topRight, bottomLeft, bottomRight, maximize, center, nextDisplay, or a title such as Left Half.",
            inputs: [.placement: .init(.string)],
            effect: .changes
        ),
        .init(
            .runMenuItem,
            "Run Menu Item",
            "menubar.rectangle",
            tool: .menus,
            detail: "Run a menu item of the front app. Use the title when it is unique, or the full path such as File › Save.",
            inputs: [.menu: .init(.string)],
            effect: .changes
        ),
        .init(
            .createEvent,
            "Create Event",
            "calendar",
            tool: .calendar,
            detail: "Add an event to the default calendar. End is optional and defaults to one hour after the start.",
            inputs: [
                .title: .init(.string),
                .start: .init(.date),
                .end: .init(.date, optional: true),
            ],
            effect: .changes
        ),
        .init(
            .listEvents,
            "List Events",
            "calendar",
            tool: .calendar,
            detail: "List upcoming events from the calendars on this Mac. Limit is optional and at most 50.",
            inputs: [.limit: .init(.number, optional: true)],
            output: .text
        ),
        .init(
            .listReminders,
            "List Reminders",
            "checklist",
            tool: .reminders,
            detail: "List incomplete reminders on this Mac. Limit is optional and at most 50.",
            inputs: [.limit: .init(.number, optional: true)],
            output: .text
        ),
        .init(
            .expandSnippet,
            "Expand Snippet",
            "text.badge.plus",
            tool: .snippets,
            detail: "Expand one snippet by its keyword or name. The clipboard fills {clipboard}.",
            inputs: [.name: .init(.string)],
            output: .text
        ),
        .init(
            .startTimer,
            "Start Timer",
            "timer",
            tool: .timers,
            detail: "Start a timer. Duration is text such as 5m or 1h 30m, with an optional label.",
            inputs: [.duration: .init(.string)],
            effect: .changes
        ),
        .init(
            .listTimers,
            "List Timers",
            "timer",
            tool: .timers,
            detail: "List the timers Yank is running.",
            output: .text
        ),
        .init(
            .addToShelf,
            "Add to Shelf",
            "tray",
            tool: .shelf,
            detail: "Add files from the home folder to the shelf.",
            inputs: [.files: .init(.files)],
            output: .files,
            effect: .changes
        ),
        .init(
            .listShelf,
            "List Shelf",
            "tray",
            tool: .shelf,
            detail: "List the files on the shelf.",
            output: .files
        ),
        .init(
            .openFile,
            "Open File",
            "doc",
            tool: .files,
            detail: "Open a file or folder inside the home folder.",
            inputs: [.path: .init(.string)]
        ),
        .init(
            .openURL,
            "Open Link",
            "link",
            detail: "Open an http or https link in the default browser.",
            inputs: [.url: .init(.string)],
            effect: .sends
        ),
    ]

    static func command(_ id: YankCommandID) -> YankCommand {
        guard let found = builtin.first(where: { $0.builtin == id }) else {
            preconditionFailure("Missing Yank command \(id.rawValue)")
        }
        return found
    }

    static var plans: [YankCommand] { planOrder.map(command) }

    static func planID(_ raw: String) -> YankCommandID? {
        planOrder.first { command($0).planID == raw }
    }

    static var reservedToolIDs: Set<String> {
        Set(plans.compactMap(\.planID)).union([YankToolLibrary.makeCommand])
    }

    static var commandTools: [YankTool] {
        YankTool.all.filter { $0.id.isAvailable && $0.storage == .tools && $0.id != .clipboard }
    }

    static func settingsTools(matching query: String) -> [YankTool] {
        YankTool.all.filter { tool in
            tool.id.isAvailable && tool.id != .clipboard && tool.name.localizedStandardContains(query)
        }
    }

    static func managesBuiltIn(_ tool: YankTool.ID) -> Bool {
        builtin.contains { $0.launcher?.kind == .builtIn && $0.tool == tool }
    }

    static func yankItems(clipboardShortcut: String) -> [LauncherItem] {
        builtin
            .filter { $0.launcher?.kind == .yank }
            .map { $0.launcherItem(clipboardShortcut: clipboardShortcut) }
    }

    @MainActor
    static func builtInItems(
        launcherEnabled: Bool,
        toolEnabled: @MainActor (YankTool.ID) -> Bool,
        keepingAwake: Bool
    ) -> [String: [LauncherItem]] {
        let grouped = Dictionary(grouping: builtin.filter { $0.launcher?.kind == .builtIn }) { command in
            command.launcher!.provider
        }
        return grouped.mapValues { commands in
            guard launcherEnabled, let tool = commands.first?.tool, toolEnabled(tool) else { return [] }
            return commands.compactMap { command in
                if command.launcher?.onlyWhileAwake == true, !keepingAwake { return nil }
                return command.launcherItem()
            }
        }
    }

    @MainActor
    static func startItems(
        clipboardShortcut: String,
        launcherEnabled: Bool,
        toolEnabled: @MainActor (YankTool.ID) -> Bool,
        keepingAwake: Bool,
        userTools: [YankToolManifest],
        toolShortcuts: [String: String] = [:],
        lastUsed: @MainActor (LauncherCommand.ID) -> Date?
    ) -> [LauncherItem] {
        var rows = builtin.compactMap { command -> LauncherItem? in
            guard command.launcher?.start == .commands else { return nil }
            if command.launcher?.kind == .builtIn,
               !(launcherEnabled
                 && command.tool.map(toolEnabled) == true
                 && (command.launcher?.onlyWhileAwake != true || keepingAwake)) {
                return nil
            }
            return command.launcherItem()
        }
        rows += userTools.map { YankCommand.user($0, shortcutLabel: toolShortcuts[$0.id]).launcherItem() }
        rows.sort { lhs, rhs in
            let left = lastUsed(lhs.id) ?? .distantPast
            let right = lastUsed(rhs.id) ?? .distantPast
            if left != right { return left > right }
            return lhs.command.title.localizedStandardCompare(rhs.command.title) == .orderedAscending
        }
        let yank = launcherEnabled ? yankItems(clipboardShortcut: clipboardShortcut) : []
        return yank + rows
    }
}

extension YankCommandID {
    var command: YankCommand { YankCommandCatalog.command(self) }
    var wireID: String { command.planID ?? rawValue }
    var needsAgentApproval: Bool { command.needsAgentApproval }

    var action: YankAction {
        guard let action = command.planAction else {
            preconditionFailure("\(rawValue) is not a plan action.")
        }
        return action
    }
}
