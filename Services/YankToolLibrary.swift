// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
import Darwin
import Foundation

struct YankToolKey: Codable, Equatable, Sendable {
    var keyCode: UInt16
    var modifiers: [String]
    var slot: UInt32

    var label: String {
        HotkeyModifiers(from: modifiers).displayString + (keyCodeNames[keyCode] ?? "?")
    }

    var candidate: ShortcutCandidate {
        ShortcutCandidate(keyCode: keyCode, modifiers: HotkeyModifiers(from: modifiers))
    }
}

struct YankLoadedTool: Identifiable, Equatable, Sendable {
    let manifest: YankToolManifest
    let directory: URL
    let manifestData: Data
    let source: String
    var isEnabled: Bool
    var approval: String?
    var key: YankToolKey?
    var alias: String?

    var id: String { manifest.id }
    var approvalHash: String { YankToolApproval.digest(manifest: manifestData, entry: Data(source.utf8)) }
    var isApproved: Bool {
        if manifest.requiresPerRunApproval { return false }
        return !manifest.needsReview || approval == approvalHash
    }
    var entryURL: URL { directory.appending(path: manifest.entry.file, directoryHint: .notDirectory) }
}

enum YankToolApprovalOutcome: Equatable, Sendable {
    case approved(YankLoadedTool)
    case denied
    case unavailable
    case changed(String)
}

struct YankToolReviewRequest: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let description: String
    let effect: YankActionEffect
    let touches: [String]
    let source: String
    let hash: String
    let isShortcutHandoff: Bool

    init(_ tool: YankLoadedTool) {
        self.init(id: tool.id, name: tool.manifest.name, description: tool.manifest.description,
                  effect: tool.manifest.effect, touches: tool.manifest.touches, source: tool.source,
                  hash: tool.approvalHash, isShortcutHandoff: tool.manifest.requiresPerRunApproval)
    }

    init(id: String, name: String, description: String, effect: YankActionEffect, touches: [String],
         source: String, hash: String, isShortcutHandoff: Bool = false) {
        self.id = id
        self.name = name
        self.description = description
        self.effect = effect
        self.touches = touches
        self.source = source
        self.hash = hash
        self.isShortcutHandoff = isShortcutHandoff
    }
}

struct YankToolDownloadRequest: Identifiable, Equatable, Sendable {
    let id = UUID()
    let destinationOrigin: String
    let configuredOrigin: String?
}

@MainActor
@Observable
final class YankToolDownloadSession {
    private(set) var pending: YankToolDownloadRequest?
    @ObservationIgnored private var continuation: CheckedContinuation<Bool, Never>?

    func ask(_ request: YankToolDownloadRequest) async -> Bool {
        if let continuation {
            self.continuation = nil
            continuation.resume(returning: false)
        }
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
            pending = request
        }
    }

    func allow() { finish(true) }

    func deny() { finish(false) }

    private func finish(_ allowed: Bool) {
        guard let continuation else { return }
        self.continuation = nil
        pending = nil
        continuation.resume(returning: allowed)
    }
}

@MainActor
@Observable
final class YankToolReviewSession {
    private(set) var pending: YankToolReviewRequest?
    @ObservationIgnored private var continuation: CheckedContinuation<Bool, Never>?

    func ask(_ request: YankToolReviewRequest) async -> Bool {
        if let continuation {
            self.continuation = nil
            continuation.resume(returning: false)
        }
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
            pending = request
        }
    }

    func allow() { finish(true) }

    func deny() { finish(false) }

    private func finish(_ allowed: Bool) {
        guard let continuation else { return }
        self.continuation = nil
        pending = nil
        continuation.resume(returning: allowed)
    }
}

struct YankToolState: Equatable, Sendable {
    var enabled: [String: Bool] = [:]
    var approvals: [String: String] = [:]
    var keys: [String: YankToolKey] = [:]
    var aliases: [String: String] = [:]
}

extension YankToolState: Codable {
    private enum CodingKeys: String, CodingKey { case enabled, approvals, keys, aliases }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try fields.decodeIfPresent([String: Bool].self, forKey: .enabled) ?? [:]
        approvals = try fields.decodeIfPresent([String: String].self, forKey: .approvals) ?? [:]
        keys = try fields.decodeIfPresent([String: YankToolKey].self, forKey: .keys) ?? [:]
        aliases = try fields.decodeIfPresent([String: String].self, forKey: .aliases) ?? [:]
    }
}

enum YankToolLocations {
    static func supportDirectory(home: URL) -> URL {
        home.appending(path: "Library/Application Support/Yank", directoryHint: .isDirectory)
    }

    static func directory(home: URL) -> URL {
        supportDirectory(home: home).appending(path: "Tools", directoryHint: .isDirectory)
    }

    static func stateFile(home: URL) -> URL {
        supportDirectory(home: home).appending(path: "tool-state.json")
    }
}

@MainActor
@Observable
final class YankToolLibrary {
    nonisolated static let provider = "yankTools"
    static let resultProvider = "yankToolResult"
    nonisolated static let makeCommand = "make"

    let review = YankToolReviewSession()
    let downloadApproval = YankToolDownloadSession()
    private(set) var tools: [YankLoadedTool] = []
    private(set) var notice: String?
    private let home: URL
    private var state = YankToolState()
    private var onChange: (@MainActor () -> Void)?
    @ObservationIgnored private var sources: [DispatchSourceFileSystemObject] = []
    @ObservationIgnored private var reloadTask: Task<Void, Never>?
    @ObservationIgnored private var started = false
    @ObservationIgnored private var generation = 0

    init(home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.home = home
    }

    var directory: URL { YankToolLocations.directory(home: home) }
    var catalogue: [YankToolManifest] {
        tools.filter(\.isEnabled).map(\.manifest).sorted { $0.id < $1.id }
    }

    var keyMap: [String: YankToolKey] {
        tools.reduce(into: [:]) { map, tool in
            if let key = tool.key { map[tool.id] = key }
        }
    }

    func tool(_ id: String) -> YankLoadedTool? { tools.first { $0.id == id } }

    func start(onChange: @escaping @MainActor () -> Void) {
        self.onChange = onChange
        guard !started else {
            onChange()
            return
        }
        started = true
        reload()
    }

    func stop() {
        started = false
        reloadTask?.cancel()
        reloadTask = nil
        cancelWatches()
    }

    func clearNotice() { notice = nil }

    func report(_ message: String) { notice = message }

    func setEnabled(_ id: String, _ enabled: Bool) {
        guard let index = tools.firstIndex(where: { $0.id == id }) else { return }
        tools[index].isEnabled = enabled
        state.enabled[id] = enabled
        persistState()
        onChange?()
    }

    func approve(id: String, hash: String) {
        state.approvals[id] = hash
        if let index = tools.firstIndex(where: { $0.id == id }) {
            tools[index].approval = hash
        }
        persistState()
    }

    func reveal(_ id: String) {
        guard let tool = tool(id) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([tool.directory])
    }

    func delete(_ id: String) {
        guard let tool = tool(id) else { return }
        do {
            try FileManager.default.trashItem(at: tool.directory, resultingItemURL: nil)
        } catch {
            Log.app.error("Could not move a tool to the Trash: \(error.localizedDescription, privacy: .private)")
            notice = "Could not move \(tool.manifest.name) to the Trash."
            return
        }
        if let slot = state.keys[id]?.slot { HotkeyRegistry.unregisterTool(slot: slot) }
        state.enabled[id] = nil
        state.approvals[id] = nil
        state.keys[id] = nil
        state.aliases[id] = nil
        persistState()
        reload()
    }

    func assignKey(
        _ id: String, _ candidate: ShortcutCandidate, rejection: (ShortcutCandidate) -> String?
    ) -> String? {
        guard tool(id) != nil else { return "That tool is no longer available." }
        let previous = state.keys[id]
        if let previous { HotkeyRegistry.unregisterTool(slot: previous.slot) }
        if let message = rejection(candidate) {
            onChange?()
            return message
        }
        guard HotkeyRegistry.canRegister(candidate) else {
            onChange?()
            return "\(candidate.displayString) is already in use."
        }
        guard let slot = previous?.slot ?? nextKeySlot() else {
            onChange?()
            return "Yank can’t hold another tool shortcut."
        }
        let key = YankToolKey(keyCode: candidate.keyCode, modifiers: candidate.modifiers.toArray(), slot: slot)
        state.keys[id] = key
        if let index = tools.firstIndex(where: { $0.id == id }) { tools[index].key = key }
        persistState()
        onChange?()
        return nil
    }

    func clearKey(_ id: String) {
        guard let key = state.keys.removeValue(forKey: id) else { return }
        HotkeyRegistry.unregisterTool(slot: key.slot)
        if let index = tools.firstIndex(where: { $0.id == id }) { tools[index].key = nil }
        persistState()
        onChange?()
    }

    func assignAlias(_ id: String, _ alias: String?) -> String? {
        guard tool(id) != nil else { return "That tool is no longer available." }
        if let alias {
            let folded = LauncherSearchText(alias).characters
            if let owner = state.aliases.first(where: {
                $0.key != id && LauncherSearchText($0.value).characters == folded
            }) {
                let name = tool(owner.key)?.manifest.name ?? "Another tool"
                return "\(name) already uses \(alias)."
            }
        }
        state.aliases[id] = alias
        if let index = tools.firstIndex(where: { $0.id == id }) { tools[index].alias = alias }
        persistState()
        onChange?()
        return nil
    }

    func importShared(manifestText: String, source: String) throws -> YankLoadedTool {
        guard manifestText.utf8.count <= YankToolManifest.maximumSourceLength,
              source.utf8.count <= YankToolManifest.maximumSourceLength,
              !source.isEmpty else {
            throw YankToolFormatError("The shared tool is empty or too long.")
        }
        guard let manifestData = manifestText.data(using: .utf8) else {
            throw YankToolFormatError("The shared tool could not be read.")
        }
        let manifest = try YankToolManifest.decodeShared(manifestData)
        try manifest.entry.kind.validateSource(source)
        if tool(manifest.id) != nil {
            throw YankToolFormatError("A tool named \(manifest.id) already exists.")
        }
        let saved = try manifest.encoded()
        let draft = YankToolDraft(manifest: manifest, manifestData: saved, source: source)
        try save(draft)
        guard let loaded = tool(manifest.id) else {
            throw YankToolFormatError("Could not save the shared tool.")
        }
        return loaded
    }

    private func nextKeySlot() -> UInt32? {
        let used = Set(state.keys.values.map(\.slot))
        for offset in 0..<HotkeyRegistry.toolSlotCount {
            let slot = HotkeyRegistry.toolSlotBase + offset
            if !used.contains(slot) { return slot }
        }
        return nil
    }

    func save(_ draft: YankToolDraft) throws {
        let folder = directory.appending(path: draft.manifest.id, directoryHint: .isDirectory)
        let manager = FileManager.default
        if manager.fileExists(atPath: folder.path) {
            throw YankToolFormatError("A tool named \(draft.manifest.id) already exists.")
        }
        do {
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            try draft.manifestData.write(to: folder.appending(path: "tool.json"), options: .atomic)
            try Data(draft.source.utf8).write(to: folder.appending(path: draft.manifest.entry.file), options: .atomic)
        } catch {
            do { try manager.removeItem(at: folder) } catch {
                Log.app.error("Could not remove an incomplete tool folder: \(error.localizedDescription, privacy: .private)")
            }
            Log.app.error("Could not save a tool: \(error.localizedDescription, privacy: .private)")
            throw YankToolFormatError("Could not save the tool.")
        }
        reload()
    }

    func freshTool(_ id: String) -> YankLoadedTool? {
        let folder = directory.appending(path: id, directoryHint: .isDirectory)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            removeCachedTool(id)
            return nil
        }
        do {
            let loaded = try Self.readTool(in: folder, state: state)
            if let index = tools.firstIndex(where: { $0.id == id }) {
                if tools[index] != loaded {
                    tools[index] = loaded
                    onChange?()
                }
            } else {
                tools.append(loaded)
                tools.sort { $0.manifest.name.localizedStandardCompare($1.manifest.name) == .orderedAscending }
                watch()
                onChange?()
            }
            return loaded
        } catch {
            Log.app.error("Could not read tool \(id, privacy: .public): \(error.localizedDescription, privacy: .private)")
            removeCachedTool(id)
            return nil
        }
    }

    private func removeCachedTool(_ id: String) {
        let before = tools.count
        tools.removeAll { $0.id == id }
        if tools.count != before { onChange?() }
    }

    func approveForRun(_ id: String, present: @MainActor () -> Void) async -> YankToolApprovalOutcome {
        guard let fresh = freshTool(id), fresh.isEnabled else { return .unavailable }
        if !fresh.manifest.needsReview { return .approved(fresh) }
        if !fresh.manifest.requiresPerRunApproval && fresh.approval == fresh.approvalHash {
            return .approved(fresh)
        }
        let allowed = await approve(
            YankToolReviewRequest(fresh), persist: !fresh.manifest.requiresPerRunApproval, present: present
        )
        guard allowed else { return .denied }
        guard let current = freshTool(id), current.isEnabled else { return .unavailable }
        guard current.approvalHash == fresh.approvalHash else { return .changed(current.manifest.name) }
        return .approved(fresh)
    }

    func confirmDownload(
        from destinationOrigin: String,
        configuredOrigin: String?,
        present: @MainActor () -> Void
    ) async -> Bool {
        present()
        await Task.yield()
        return await downloadApproval.ask(
            YankToolDownloadRequest(destinationOrigin: destinationOrigin, configuredOrigin: configuredOrigin)
        )
    }

    func approveIfNeeded(_ tool: YankLoadedTool, present: @MainActor () -> Void) async -> Bool {
        guard tool.manifest.needsReview else { return true }
        let current = freshTool(tool.id) ?? tool
        if !current.manifest.requiresPerRunApproval && current.approval == current.approvalHash {
            return true
        }
        return await approve(
            YankToolReviewRequest(current), persist: !current.manifest.requiresPerRunApproval, present: present
        )
    }

    func approveIfNeeded(_ request: YankToolReviewRequest, present: @MainActor () -> Void) async -> Bool {
        if !request.isShortcutHandoff && state.approvals[request.id] == request.hash {
            return true
        }
        return await approve(request, persist: !request.isShortcutHandoff, present: present)
    }

    func reload() {
        generation += 1
        let generation = generation
        let manager = FileManager.default
        do {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            Log.app.error("Could not open the tools folder: \(error.localizedDescription, privacy: .private)")
            notice = "Could not open the tools folder."
            return
        }
        state = Self.loadState(YankToolLocations.stateFile(home: home))
        let loaded = Self.read(directory: directory, state: state)
        guard generation == self.generation else { return }
        tools = loaded
        watch()
        onChange?()
    }

    private func approve(_ request: YankToolReviewRequest, persist: Bool, present: @MainActor () -> Void) async -> Bool {
        present()
        await Task.yield()
        let allowed = await review.ask(request)
        if allowed && persist { approve(id: request.id, hash: request.hash) }
        return allowed
    }

    private func scheduleReload() {
        reloadTask?.cancel()
        reloadTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(200))
            } catch is CancellationError {
                return
            } catch {
                Log.app.debug("Could not wait to reload tools.")
                return
            }
            guard let self, !Task.isCancelled else { return }
            reload()
        }
    }

    private func watch() {
        cancelWatches()
        for url in [directory] + tools.map(\.directory) {
            let fd = open(url.path, O_EVTONLY)
            guard fd >= 0 else {
                Log.app.error("Could not watch a tool folder.")
                continue
            }
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd, eventMask: [.write, .rename, .delete, .link], queue: .main
            )
            source.setEventHandler { [weak self] in
                Task { @MainActor in self?.scheduleReload() }
            }
            source.setCancelHandler { close(fd) }
            source.resume()
            sources.append(source)
        }
    }

    private func cancelWatches() {
        for source in sources { source.cancel() }
        sources.removeAll()
    }

    private func persistState() {
        let url = YankToolLocations.stateFile(home: home)
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(state).write(to: url, options: .atomic)
        } catch {
            Log.app.error("Could not save tool settings: \(error.localizedDescription, privacy: .private)")
            notice = "Could not save tool settings."
        }
    }

    private static func loadState(_ url: URL) -> YankToolState {
        guard FileManager.default.fileExists(atPath: url.path) else { return YankToolState() }
        do {
            return try JSONDecoder().decode(YankToolState.self, from: Data(contentsOf: url))
        } catch {
            Log.app.error("Could not read tool settings: \(error.localizedDescription, privacy: .private)")
            return YankToolState()
        }
    }

    static func read(directory: URL, state: YankToolState) -> [YankLoadedTool] {
        let manager = FileManager.default
        let folders: [URL]
        do {
            folders = try manager.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
            )
        } catch {
            Log.app.error("Could not list tools: \(error.localizedDescription, privacy: .private)")
            return []
        }
        var loaded: [YankLoadedTool] = []
        for folder in folders {
            let isDirectory: Bool
            do {
                isDirectory = try folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
            } catch {
                Log.app.error("Could not inspect a tool folder: \(error.localizedDescription, privacy: .private)")
                continue
            }
            guard isDirectory else { continue }
            do {
                loaded.append(try readTool(in: folder, state: state))
            } catch {
                Log.app.error("Skipped a tool in \(folder.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .private)")
            }
        }
        return loaded.sorted { $0.manifest.name.localizedStandardCompare($1.manifest.name) == .orderedAscending }
    }

    private static func readTool(in folder: URL, state: YankToolState) throws -> YankLoadedTool {
        let manifestURL = folder.appending(path: "tool.json")
        let manifestData = try Data(contentsOf: manifestURL)
        guard manifestData.count <= YankToolManifest.maximumSourceLength else {
            throw YankToolFormatError("The tool file is too long.")
        }
        let manifest = try YankToolManifest.decode(manifestData, folderName: folder.lastPathComponent)
        let entryURL = folder.appending(path: manifest.entry.file)
        let entryData = try Data(contentsOf: entryURL)
        guard entryData.count <= YankToolManifest.maximumSourceLength,
              let source = String(data: entryData, encoding: .utf8) else {
            throw YankToolFormatError("The tool’s script is missing or too long.")
        }
        try manifest.entry.kind.validateSource(source)
        return YankLoadedTool(
            manifest: manifest, directory: folder, manifestData: manifestData, source: source,
            isEnabled: state.enabled[manifest.id] != false, approval: state.approvals[manifest.id],
            key: state.keys[manifest.id], alias: state.aliases[manifest.id]
        )
    }
}
