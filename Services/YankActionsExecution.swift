// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
import Darwin

@MainActor
final class YankActionsExecution {
    private struct FileIdentity: Equatable {
        let device: dev_t
        let inode: ino_t
        let creationTime: timespec

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
            creationTime = info.st_birthtimespec
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.device == rhs.device && lhs.inode == rhs.inode &&
                lhs.creationTime.tv_sec == rhs.creationTime.tv_sec &&
                lhs.creationTime.tv_nsec == rhs.creationTime.tv_nsec
        }
    }

    private final class ClipboardReceipt {
        var write: PasteboardWriteReceipt

        init(_ write: PasteboardWriteReceipt) {
            self.write = write
        }
    }

    private let paths = YankPlanFiles()
    private let fileManager = FileManager.default
    private let shortcuts: LauncherShortcuts
    private let eventKit: LauncherEventKit
    private let applications: @MainActor () -> [LauncherApplication]
    private let translate: @MainActor (String) async throws -> String
    private let rememberGrabText: @MainActor (String) -> Void
    private let startKeepAwake: @MainActor (LauncherKeepAwake.Interval) -> Bool
    private let allowSleep: @MainActor () -> Bool
    private let startTimer: @MainActor (LauncherTimer) -> UUID?
    private let cancelTimer: @MainActor (UUID) -> Void
    private let timerLines: @MainActor () -> [String]
    private let expandSnippet: @MainActor (String) throws -> String
    private let hideForColour: @MainActor () -> Void
    private weak var clipboardReceipt: ClipboardReceipt?

    init(
        shortcuts: LauncherShortcuts, eventKit: LauncherEventKit,
        applications: @escaping @MainActor () -> [LauncherApplication],
        translate: @escaping @MainActor (String) async throws -> String,
        startKeepAwake: @escaping @MainActor (LauncherKeepAwake.Interval) -> Bool,
        allowSleep: @escaping @MainActor () -> Bool,
        startTimer: @escaping @MainActor (LauncherTimer) -> UUID?,
        cancelTimer: @escaping @MainActor (UUID) -> Void,
        timerLines: @escaping @MainActor () -> [String],
        expandSnippet: @escaping @MainActor (String) throws -> String,
        hideForColour: @escaping @MainActor () -> Void,
        rememberGrabText: @escaping @MainActor (String) -> Void = { _ in }
    ) {
        self.shortcuts = shortcuts
        self.eventKit = eventKit
        self.applications = applications
        self.translate = translate
        self.rememberGrabText = rememberGrabText
        self.startKeepAwake = startKeepAwake
        self.allowSleep = allowSleep
        self.startTimer = startTimer
        self.cancelTimer = cancelTimer
        self.timerLines = timerLines
        self.expandSnippet = expandSnippet
        self.hideForColour = hideForColour
    }

    func run(
        _ action: YankCommandID, values: YankActionValues, recordUndo: (YankUndoStep) -> Void
    ) async throws -> YankActionOutput {
        try Task.checkCancellation()
        try checkTools(for: action)
        switch action {
        case .openApp:
            try await openApp(values.app(.app))
        case .searchFiles:
            return .files(try await searchFiles(values))
        case .moveFiles:
            return .files(try moveFiles(values.files(.files), to: values.file(.folder), recordUndo: recordUndo))
        case .trashFiles:
            try trashFiles(values.files(.files), recordUndo: recordUndo)
        case .copyText:
            try copyText(values.text(.text), recordUndo: recordUndo)
        case .grabText:
            return .text(try await grabText(values.files(.files)))
        case .createReminder:
            let undo = try await eventKit.addReminder(title: values.text(.title), dueDate: values.date(.date))
            recordUndo(undo)
        case .translate:
            return .text(try await translate(values.text(.text)))
        case .runShortcut:
            try await shortcuts.run(named: values.text(.name))
        case .webSearch:
            let query = try values.text(.query)
            guard let url = LauncherTextResults.webSearchURL(for: query), NSWorkspace.shared.open(url) else {
                throw YankPlanError("Could not open the web search.")
            }
        case .moveWindow:
            let target = try LauncherWindows.captureFrontWindow()
            try LauncherWindows.move(target, x: try whole(.x, values, positive: false), y: try whole(.y, values, positive: false))
            recordUndo(YankUndoStep { try LauncherWindows.restorePosition(of: target) })
        case .resizeWindow:
            let target = try LauncherWindows.captureFrontWindow()
            try LauncherWindows.resize(
                target, width: try whole(.width, values, positive: true), height: try whole(.height, values, positive: true)
            )
            recordUndo(YankUndoStep { try LauncherWindows.restoreSize(of: target) })
        case .snapWindow:
            let target = try LauncherWindows.captureFrontWindow()
            let name = try values.text(.placement)
            guard let placement = LauncherWindows.placement(matching: name) else {
                throw YankPlanError("Use a place such as leftHalf or Left Half.")
            }
            try LauncherWindows.snap(target, to: placement)
            recordUndo(YankUndoStep { try LauncherWindows.restoreFrame(of: target) })
        case .runMenuItem:
            try await runMenuItem(values.text(.menu))
        case .createEvent:
            let undo = try await eventKit.addEvent(
                title: values.text(.title), start: try requiredDate(.start, values), end: values.date(.end)
            )
            recordUndo(undo)
        case .listEvents:
            return .text(try await eventKit.upcomingText(limit: try listedLimit(values)))
        case .listReminders:
            return .text(try await eventKit.remindersText(limit: try listedLimit(values)))
        case .expandSnippet:
            return .text(try expandSnippet(values.text(.name)))
        case .startTimer:
            guard let request = LauncherTimer(parsing: try values.text(.duration)) else {
                throw YankPlanError("Use a duration such as 5m or 1h 30m.")
            }
            guard let id = startTimer(request) else { throw YankPlanError("Could not start the timer.") }
            recordUndo(YankUndoStep { self.cancelTimer(id) })
        case .listTimers:
            let lines = timerLines()
            return .text(lines.isEmpty ? "No timers are running." : lines.joined(separator: "\n"))
        case .addToShelf:
            return .files(try addToShelf(values.files(.files), recordUndo: recordUndo))
        case .listShelf:
            return .files(try listShelf())
        case .awakeOneHour, .awakeThreeHours, .awakeIndefinitely:
            guard let interval = action.command.awake, startKeepAwake(interval) else {
                throw YankPlanError("Could not keep awake.")
            }
            recordUndo(YankUndoStep {
                guard self.allowSleep() else { throw YankPlanError("Could not allow sleep.") }
            })
        case .allowSleep:
            guard allowSleep() else { throw YankPlanError("Could not allow sleep.") }
        case .pickColour:
            return .text(try await pickColour())
        case .openFile:
            try openFile(values.text(.path))
        case .openURL:
            try openLink(values.text(.url))
        case .clipboardHistory, .settings, .openYank, .openShelf, .fixWriting, .changeTone, .draftReplies, .makeTool,
             .forgetMemoryApp, .forgetMemoryToday, .forgetMemoryLastWeek, .forgetMemoryRange,
             .packContext, .askScreen, .newPrompt:
            throw YankPlanError("The model requested an unknown action.")
        }
        return .none
    }

    private func whole(_ key: YankActionKey, _ values: YankActionValues, positive: Bool) throws -> CGFloat {
        guard let number = values.number(key), number.isFinite, let value = Int(exactly: number),
              !positive || value > 0 else {
            throw YankPlanError(positive
                ? "\(key.label) must be a whole number greater than zero."
                : "\(key.label) must be a whole number.")
        }
        return CGFloat(value)
    }

    private func requiredDate(_ key: YankActionKey, _ values: YankActionValues) throws -> Date {
        guard let date = values.date(key) else { throw YankPlanError("\(key.label) is missing.") }
        return date
    }

    private func listedLimit(_ values: YankActionValues) throws -> Int {
        guard let requested = values.number(.limit) else { return LauncherEventKit.maximumListed }
        guard let value = Int(exactly: requested) else {
            throw YankPlanError("Choose a whole number from 1 to \(LauncherEventKit.maximumListed).")
        }
        return try LauncherEventKit.cappedLimit(value)
    }

    private func runMenuItem(_ name: String) async throws {
        guard AXIsProcessTrusted() else { throw YankPlanError("Menu commands need Accessibility.") }
        guard let app = NSWorkspace.shared.frontmostApplication, !app.isTerminated,
              app.processIdentifier > 0,
              app.processIdentifier != NSRunningApplication.current.processIdentifier,
              app.bundleIdentifier != Bundle.main.bundleIdentifier else {
            throw YankPlanError("Bring the app forward, then run this again.")
        }
        let reader = LauncherMenuReader(pid: app.processIdentifier, launchDate: app.launchDate)
        let items = await reader.read()
        switch LauncherMenuSearch.match(in: items, named: name) {
        case let .one(item):
            guard await reader.press(item.name) else { throw YankPlanError("Could not run that menu item.") }
        case .none:
            throw YankPlanError("Could not find that menu item.")
        case .ambiguous:
            throw YankPlanError("More than one menu item has that name. Use the full path, such as File › Save.")
        }
    }

    private func addToShelf(_ files: [URL], recordUndo: (YankUndoStep) -> Void) throws -> [URL] {
        let sources = try paths.list(files)
        for url in sources where !fileManager.fileExists(atPath: url.path) {
            throw YankPlanError("A file no longer exists.")
        }
        let storage = try FileShelfStorage()
        var items = try storage.load()
        var known = Set(items.map { $0.url.standardizedFileURL.path })
        var added: [FileShelfItem] = []
        for url in sources where known.insert(url.standardizedFileURL.path).inserted {
            added.append(FileShelfItem(url: url, isOwned: false))
        }
        guard !added.isEmpty else { throw YankPlanError("Those files are already on the shelf.") }
        items.insert(contentsOf: added, at: 0)
        try storage.save(items)
        NotificationCenter.default.post(name: .yankShelfDidChange, object: nil)
        let ids = added.map(\.id)
        recordUndo(YankUndoStep {
            var current = try storage.load()
            let before = current.count
            current.removeAll { ids.contains($0.id) }
            guard current.count != before else { return }
            try storage.save(current)
            NotificationCenter.default.post(name: .yankShelfDidChange, object: nil)
        })
        return added.map(\.url)
    }

    private func listShelf() throws -> [URL] {
        try FileShelfStorage().load().map(\.url)
    }

    private func pickColour() async throws -> String {
        hideForColour()
        let sample = await NSColorSampler().sample()
        guard let sample else { throw YankPlanError("Colour picking was cancelled.") }
        guard let rgb = sample.usingColorSpace(.sRGB),
              let colour = LauncherPickedColour(.init(
                red: rgb.redComponent, green: rgb.greenComponent, blue: rgb.blueComponent, opacity: 1
              )),
              let text = colour.text(for: nil) else {
            throw YankPlanError("Could not read colour.")
        }
        return text
    }

    private func openFile(_ path: String) throws {
        let url = try paths.file(path)
        guard fileManager.fileExists(atPath: url.path) else { throw YankPlanError("That file no longer exists.") }
        guard NSWorkspace.shared.open(url) else { throw YankPlanError("Could not open that file.") }
    }

    private func openLink(_ text: String) throws {
        guard YankPlanStep.isWebLink(text), let url = URL(string: text) else {
            throw YankPlanError("Use an http or https link.")
        }
        guard NSWorkspace.shared.open(url) else { throw YankPlanError("Could not open that link.") }
    }

    private func checkTools(for action: YankCommandID) throws {
        guard SettingsManager.shared.isToolEnabled(.launcher) else {
            throw YankPlanError("Launcher is turned off in Yank Settings.")
        }
        if let tool = action.command.tool, !tool.isAvailable || !SettingsManager.shared.isToolEnabled(tool) {
            throw YankPlanError("\(YankTool.tool(tool).name) is unavailable or turned off in Yank Settings.")
        }
    }

    private func openApp(_ app: String) async throws {
        let matches = applications().filter { $0.title.localizedCaseInsensitiveCompare(app) == .orderedSame }
        let indexed = matches.count == 1 ? matches.first?.url : nil
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: app) ?? indexed,
              LauncherPaths.isLaunchableApplication(url, home: paths.home) else {
            throw YankPlanError(matches.count > 1 ? "More than one app has that name." : "Could not find that app.")
        }
        _ = try await NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }

    private func searchFiles(_ values: YankActionValues) async throws -> [URL] {
        let query = try values.text(.query)
        let limit: Int?
        if let requestedLimit = values.number(.limit) {
            guard let value = Int(exactly: requestedLimit), value >= 1 else {
                throw YankPlanError("Choose a whole number of at least 1 for the file limit.")
            }
            limit = value
        } else {
            limit = nil
        }
        if values.contains(.folder) {
            let matches = try YankFolderScan.files(
                named: query, in: try paths.checked(values.file(.folder)), paths: paths
            )
            return limit.map { Array(matches.prefix($0)) } ?? matches
        }
        let folder = paths.home
        guard try fileInfo(at: folder).st_mode & S_IFMT == S_IFDIR else {
            throw YankPlanError("Spotlight needs a folder to search.")
        }
        return try await LauncherFiles.searchForPlan(query, in: folder, limit: limit) { url in
            do {
                let checked = try self.paths.checked(url)
                guard checked.pathComponents.starts(with: folder.pathComponents) else { return false }
                return try self.isRegularFile(checked)
            } catch {
                Log.app.debug("Skipped a Spotlight result whose location or file type could not be verified.")
                return false
            }
        }
    }

    private func moveFiles(
        _ files: [URL], to folder: URL, recordUndo: (YankUndoStep) -> Void
    ) throws -> [URL] {
        let target = try paths.checked(folder)
        let sources = try checkedFiles(files)
        let names = sources.map { $0.url.lastPathComponent }
        guard Set(names.map { $0.precomposedStringWithCanonicalMapping.lowercased() }).count == names.count else {
            throw YankPlanError("Two or more files have the same name.")
        }
        let parent = try existingDirectory(for: target)
        let device = try fileInfo(at: parent).st_dev
        for source in sources {
            let destination = try paths.checked(target.appending(path: source.url.lastPathComponent))
            guard source.identity.device == device else {
                throw YankPlanError("Moving files between volumes cannot be undone safely.")
            }
            guard try itemInfo(at: destination) == nil else {
                throw YankPlanError("A file with that name already exists in the destination.")
            }
        }
        try createDirectories(from: parent, to: target, recordUndo: recordUndo)
        return try sources.map { source in
            try Task.checkCancellation()
            let destination = try paths.checked(target.appending(path: source.url.lastPathComponent))
            let original = try paths.checked(source.url)
            try move(original, to: destination, identity: source.identity)
            recordUndo(restore(original, from: destination, identity: source.identity))
            return destination
        }
    }

    private func trashFiles(_ files: [URL], recordUndo: (YankUndoStep) -> Void) throws {
        let sources = try checkedFiles(files)
        let device = try fileInfo(at: paths.home).st_dev
        guard sources.allSatisfy({ $0.identity.device == device }) else {
            throw YankPlanError("Files on another volume cannot be restored safely from Trash.")
        }
        for source in sources {
            try Task.checkCancellation()
            let original = try paths.checked(source.url)
            guard try FileIdentity(fileInfo(at: original)) == source.identity else {
                throw YankPlanError("A file changed before Yank could move it to Trash.")
            }
            var result: NSURL?
            try fileManager.trashItem(at: original, resultingItemURL: &result)
            guard let trashed = result as URL? else {
                throw YankPlanError("macOS moved the file to Trash without returning a location for Undo.")
            }
            recordUndo(restore(original, from: trashed, identity: source.identity))
        }
    }

    private func checkedFiles(_ files: [URL]) throws -> [(url: URL, identity: FileIdentity)] {
        guard !files.isEmpty else { throw YankPlanError("No files were supplied.") }
        return try paths.list(files).map { url in
            let info = try fileInfo(at: url)
            guard try isRegularFile(url, info: info) else {
                throw YankPlanError("This action requires regular files.")
            }
            return (url, FileIdentity(info))
        }
    }

    private func isRegularFile(_ url: URL, info: stat? = nil) throws -> Bool {
        let status = try info ?? fileInfo(at: url)
        guard status.st_mode & S_IFMT == S_IFREG else { return false }
        return try url.resourceValues(forKeys: [.isAliasFileKey]).isAliasFile != true
    }

    private func existingDirectory(for folder: URL) throws -> URL {
        var directory = folder
        while directory.path != paths.home.path {
            if let info = try itemInfo(at: directory) {
                guard info.st_mode & S_IFMT == S_IFDIR else {
                    throw YankPlanError("A file is blocking the destination folder.")
                }
                return directory
            }
            directory = directory.deletingLastPathComponent()
        }
        return directory
    }

    private func createDirectories(from parent: URL, to folder: URL, recordUndo: (YankUndoStep) -> Void) throws {
        var directory = parent
        for component in folder.pathComponents.dropFirst(parent.pathComponents.count) {
            try Task.checkCancellation()
            directory = try paths.checked(directory.appending(path: component, directoryHint: .isDirectory))
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: false)
            let created = directory
            let identity = try FileIdentity(fileInfo(at: created))
            recordUndo(YankUndoStep {
                let checked = try self.paths.checked(created)
                guard try FileIdentity(self.fileInfo(at: checked)) == identity,
                      try self.fileManager.contentsOfDirectory(atPath: checked.path).isEmpty else {
                    throw YankPlanError("A created folder has changed or contains files. It was left in place.")
                }
                try self.fileManager.trashItem(at: checked, resultingItemURL: nil)
            })
        }
    }

    private func restore(_ original: URL, from current: URL, identity: FileIdentity) -> YankUndoStep {
        YankUndoStep {
            let source = try self.paths.checked(current)
            try self.move(source, to: self.paths.checked(original), identity: identity)
        }
    }

    private func move(_ from: URL, to: URL, identity: FileIdentity) throws {
        guard try FileIdentity(fileInfo(at: from)) == identity else {
            throw YankPlanError("A file changed before Yank could move it.")
        }
        let status = from.path.withCString { source in
            to.path.withCString { destination in
                renamex_np(source, destination, UInt32(RENAME_EXCL))
            }
        }
        guard status == 0 else {
            if errno == EEXIST { throw YankPlanError("A file with that name already exists in the destination.") }
            throw YankPlanError("Could not move the file. Check the folder and its permissions.")
        }
    }

    private func fileInfo(at url: URL) throws -> stat {
        guard let info = try itemInfo(at: url) else {
            throw YankPlanError("A file or folder no longer exists.")
        }
        return info
    }

    private func itemInfo(at url: URL) throws -> stat? {
        var info = stat()
        if lstat(url.path, &info) == 0 { return info }
        if errno == ENOENT { return nil }
        throw YankPlanError("Could not read a file or folder. Check its permissions.")
    }

    private func grabText(_ files: [URL]) async throws -> String {
        let sources = try checkedFiles(files).map(\.url)
        let recognition = Task.detached(priority: .userInitiated) {
            try sources.map { file in
                try Task.checkCancellation()
                return try LauncherScreenText.recognizeText(in: file)
            }.filter { !$0.isEmpty }.joined(separator: "\n\n")
        }
        let text = try await withTaskCancellationHandler {
            try await recognition.value
        } onCancel: {
            recognition.cancel()
        }
        if !text.isEmpty { rememberGrabText(text) }
        return text
    }

    func copyPlannedText(_ text: String, recordUndo: (YankUndoStep) -> Void) throws {
        try copyText(text, recordUndo: recordUndo)
    }

    private func copyText(_ text: String, recordUndo: (YankUndoStep) -> Void) throws {
        let pasteboard = NSPasteboard.general
        let generation = pasteboard.changeCount
        guard !text.isEmpty, let snapshot = PasteController.snapshotContents(of: pasteboard, generation: generation),
              pasteboard.changeCount == generation else {
            throw YankPlanError("Could not save the current clipboard for Undo.")
        }
        let previous = clipboardReceipt.flatMap { $0.write.isCurrent(on: pasteboard) ? $0 : nil }
        var clearedGeneration: Int?
        let written = PasteController.performPasteboardWrite(to: pasteboard) {
            clearedGeneration = pasteboard.changeCount
            return pasteboard.setString(text, forType: .string)
        }
        guard let written else {
            if let clearedGeneration, pasteboard.changeCount == clearedGeneration {
                let restored = try restoreClipboard(snapshot, on: pasteboard)
                previous?.write = restored
            }
            throw YankPlanError("Could not copy the text to the clipboard.")
        }
        let receipt = ClipboardReceipt(written)
        clipboardReceipt = receipt
        recordUndo(YankUndoStep {
            guard receipt.write.isCurrent(on: pasteboard) else {
                throw YankPlanError("The clipboard has changed since Yank copied the text.")
            }
            let restored = try self.restoreClipboard(snapshot, on: pasteboard)
            previous?.write = restored
            self.clipboardReceipt = previous
        })
    }

    private func restoreClipboard(_ snapshot: [NSPasteboardItem], on pasteboard: NSPasteboard) throws -> PasteboardWriteReceipt {
        guard let copies = PasteController.copyPasteboardItems(snapshot),
              let receipt = PasteController.performPasteboardWrite(to: pasteboard, {
                  copies.isEmpty || pasteboard.writeObjects(copies)
              }) else {
            throw YankPlanError("Could not restore the previous clipboard.")
        }
        return receipt
    }
}
