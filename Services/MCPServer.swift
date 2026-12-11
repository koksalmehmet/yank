// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
import Foundation
import Network
import Observation

enum MCPServerState: Equatable, Sendable {
    case stopped
    case starting
    case listening(port: UInt16)
    case failed(String)
}

enum MCPActionApprovalResult: Sendable {
    case approved(YankActionOutput)
    case declined
    case timedOut
    case failed(String)
}

@MainActor
@Observable
final class MCPServerController {
    let agentStore: MCPAgentStore
    private(set) var state: MCPServerState = .stopped
    private(set) var activeAgentCalls: [UUID: Int] = [:]

    @ObservationIgnored private let store: ClipboardStore
    @ObservationIgnored private let settings: SettingsManager
    @ObservationIgnored private let hub: HubController
    @ObservationIgnored private let launcherModel: LauncherModel
    @ObservationIgnored private let launcherWindow: LauncherWindowController
    @ObservationIgnored private let serverSync: () -> ServerSyncController?
    @ObservationIgnored private let appLock: AppLockController
    @ObservationIgnored private let hud = YankActionHUD()
    @ObservationIgnored private let networkQueue = DispatchQueue(label: "com.thepatientzero.yank.mcp.network")
    @ObservationIgnored private var listener: NWListener?
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var activeSessions: [UUID: MCPHTTPConnectionSession] = [:]
    @ObservationIgnored private var sessionAgentIDs: [UUID: UUID] = [:]

    var activePort: UInt16? {
        guard case let .listening(port) = state else { return nil }
        return port
    }

    init(
        store: ClipboardStore,
        settings: SettingsManager,
        hub: HubController,
        launcherModel: LauncherModel,
        launcherWindow: LauncherWindowController,
        serverSync: @escaping () -> ServerSyncController?,
        agentStore: MCPAgentStore = MCPAgentStore(),
        appLock: AppLockController = .shared
    ) {
        self.store = store
        self.settings = settings
        self.hub = hub
        self.launcherModel = launcherModel
        self.launcherWindow = launcherWindow
        self.serverSync = serverSync
        self.agentStore = agentStore
        self.appLock = appLock
    }

    isolated deinit {
        stop()
    }

    func isAgentRunning(_ id: UUID) -> Bool {
        activeAgentCalls[id, default: 0] > 0
    }

    func removeAgent(id: UUID) throws(MCPAuthError) {
        try agentStore.removeAgent(id: id)
        let sessionIDs = sessionAgentIDs.compactMap { sessionID, agentID in
            agentID == id ? sessionID : nil
        }
        for sessionID in sessionIDs {
            sessionAgentIDs.removeValue(forKey: sessionID)
            activeSessions.removeValue(forKey: sessionID)?.cancel()
        }
        launcherWindow.cancelPendingAgentApprovals(for: id)
    }

    func start() {
        guard listener == nil else { return }
        generation &+= 1
        let currentGeneration = generation
        state = .starting
        bind(port: MCPProtocol.defaultPort, attempt: 0, generation: currentGeneration)
    }

    func stop() {
        generation &+= 1
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil
        let sessions = Array(activeSessions.values)
        activeSessions.removeAll()
        sessionAgentIDs.removeAll()
        for session in sessions {
            session.cancel()
        }
        launcherWindow.cancelPendingAgentApprovals()
        activeAgentCalls.removeAll()
        hud.dismiss()
        state = .stopped
    }

    private func bind(port: UInt16, attempt: UInt16, generation currentGeneration: UInt64) {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            state = .failed("Could not find a free local port.")
            return
        }
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: nwPort)

        let newListener: NWListener
        do {
            newListener = try NWListener(using: parameters)
        } catch {
            Log.mcp.error("Could not create MCP listener on port \(port): \(error.localizedDescription, privacy: .public)")
            if attempt + 1 < MCPProtocol.maxPortAttempts, port < UInt16.max {
                bind(port: port + 1, attempt: attempt + 1, generation: currentGeneration)
            } else {
                state = .failed("Could not start local MCP server.")
            }
            return
        }

        newListener.stateUpdateHandler = { [weak self, weak newListener] newState in
            Task { @MainActor [weak self, weak newListener] in
                guard let self, let activeListener = newListener else { return }
                self.handleListenerState(
                    newState,
                    listener: activeListener,
                    port: port,
                    attempt: attempt,
                    generation: currentGeneration
                )
            }
        }
        newListener.newConnectionHandler = { [weak self] connection in
            Task { @MainActor [weak self] in
                self?.accept(connection, generation: currentGeneration)
            }
        }
        listener = newListener
        newListener.start(queue: networkQueue)
    }

    private func handleListenerState(
        _ newState: NWListener.State,
        listener activeListener: NWListener,
        port: UInt16,
        attempt: UInt16,
        generation currentGeneration: UInt64
    ) {
        guard currentGeneration == generation, listener === activeListener else { return }
        switch newState {
        case .ready:
            let boundPort = activeListener.port?.rawValue ?? port
            state = .listening(port: boundPort)
            Log.mcp.info("Local MCP server listening on 127.0.0.1:\(boundPort)")
        case let .waiting(error):
            if case .posix(.EADDRINUSE) = error {
                retryNextPort(after: activeListener, port: port, attempt: attempt, generation: currentGeneration)
            } else {
                Log.mcp.warning("Local MCP listener waiting: \(error.localizedDescription, privacy: .public)")
            }
        case let .failed(error):
            if case .posix(.EADDRINUSE) = error {
                retryNextPort(after: activeListener, port: port, attempt: attempt, generation: currentGeneration)
            } else {
                Log.mcp.error("Local MCP listener failed on port \(port): \(error.localizedDescription, privacy: .public)")
                activeListener.stateUpdateHandler = nil
                activeListener.newConnectionHandler = nil
                activeListener.cancel()
                listener = nil
                state = .failed("Could not start local MCP server.")
            }
        case .cancelled:
            if listener === activeListener {
                listener = nil
                state = .stopped
            }
        default:
            break
        }
    }

    private func retryNextPort(after failedListener: NWListener, port: UInt16, attempt: UInt16, generation currentGeneration: UInt64) {
        failedListener.stateUpdateHandler = nil
        failedListener.newConnectionHandler = nil
        failedListener.cancel()
        listener = nil
        if attempt + 1 < MCPProtocol.maxPortAttempts, port < UInt16.max {
            bind(port: port + 1, attempt: attempt + 1, generation: currentGeneration)
        } else {
            Log.mcp.error("Could not find an available local port for the MCP server.")
            state = .failed("No free local port available.")
        }
    }

    private func accept(_ connection: NWConnection, generation currentGeneration: UInt64) {
        guard currentGeneration == generation else {
            connection.cancel()
            return
        }
        guard activeSessions.count < MCPProtocol.maxOpenConnections else {
            Log.mcp.warning("Refused MCP connection: maximum open connections reached.")
            connection.cancel()
            return
        }
        let sessionID = UUID()
        let session = MCPHTTPConnectionSession(
            connection: connection,
            queue: networkQueue,
            onRequest: { [weak self] request in
                await self?.handleHTTPRequest(request, sessionID: sessionID) ?? .empty(status: 503, reason: "Service Unavailable")
            },
            onClose: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.activeSessions.removeValue(forKey: sessionID)
                    self?.sessionAgentIDs.removeValue(forKey: sessionID)
                }
            }
        )
        activeSessions[sessionID] = session
        session.start()
    }

    func handleHTTPRequest(_ request: MCPHTTPRequest, sessionID: UUID? = nil) async -> MCPHTTPResponse {
        guard MCPHostOriginGuard.isAllowed(host: request.header("host"), origin: request.header("origin")) else {
            Log.mcp.warning("Rejected MCP request with disallowed Host or Origin.")
            return .empty(status: 403, reason: "Forbidden")
        }
        guard let agent = agentStore.authenticate(authorizationHeader: request.header("authorization")) else {
            return .empty(status: 401, reason: "Unauthorized")
        }
        if let sessionID, activeSessions[sessionID] != nil {
            sessionAgentIDs[sessionID] = agent.id
        }
        guard request.path == MCPProtocol.endpointPath else {
            return .empty(status: 404, reason: "Not Found")
        }
        guard request.method == "POST" else {
            return .empty(status: 405, reason: "Method Not Allowed", headers: [.init(name: "Allow", value: "POST")])
        }

        let rpc: MCPJSONRPCRequest
        switch MCPJSONRPCRequest.parse(request.body) {
        case let .success(parsed):
            rpc = parsed
        case let .failure(error):
            return .json(
                status: 400,
                reason: "Bad Request",
                body: MCPJSONRPCResponse.failure(id: .null, error: error).encodedData()
            )
        }

        guard let id = rpc.id else {
            return .empty(status: 202, reason: "Accepted")
        }

        activeAgentCalls[agent.id, default: 0] += 1
        defer {
            let remaining = activeAgentCalls[agent.id, default: 1] - 1
            if remaining <= 0 {
                activeAgentCalls.removeValue(forKey: agent.id)
            } else {
                activeAgentCalls[agent.id] = remaining
            }
        }

        let response = await handleRPC(rpc, id: id, agent: agent)
        return .json(body: response.encodedData())
    }

    private func handleRPC(_ request: MCPJSONRPCRequest, id: MCPRequestID, agent: MCPAgentRecord) async -> MCPJSONRPCResponse {
        switch request.method {
        case "initialize":
            let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
            return .success(id: id, result: .object([
                "protocolVersion": .string(MCPProtocol.protocolVersion),
                "capabilities": .object([
                    "tools": .object(["listChanged": .bool(false)])
                ]),
                "serverInfo": .object([
                    "name": .string("Yank"),
                    "version": .string(version)
                ])
            ]))
        case "ping":
            return .success(id: id, result: .object([:]))
        case "tools/list":
            return .success(id: id, result: .object(["tools": .array(Self.toolDefinitions)]))
        case "tools/call":
            guard let params = request.params, let name = params["name"]?.stringValue, !name.isEmpty else {
                return .failure(id: id, error: .invalidParams("Tool name is required."))
            }
            let arguments: [String: MCPJSONValue]
            if let rawArgs = params["arguments"] {
                guard let object = rawArgs.objectValue else {
                    return .failure(id: id, error: .invalidParams("Tool arguments must be an object."))
                }
                arguments = object
            } else {
                arguments = [:]
            }
            return await dispatchTool(name: name, arguments: arguments, id: id, agent: agent)
        default:
            return .failure(id: id, error: .methodNotFound)
        }
    }

    private func dispatchTool(
        name: String,
        arguments: [String: MCPJSONValue],
        id: MCPRequestID,
        agent: MCPAgentRecord
    ) async -> MCPJSONRPCResponse {
        switch name {
        case "search_clips":
            return searchClips(arguments: arguments, id: id)
        case "get_clip":
            return await getClip(arguments: arguments, id: id)
        case "put_on_clipboard":
            return await putOnClipboard(arguments: arguments, id: id, agent: agent)
        case "list_snippets":
            return listSnippets(arguments: arguments, id: id)
        case "run_action":
            return await runAction(arguments: arguments, id: id, agent: agent)
        default:
            return .failure(id: id, error: .invalidParams("Unknown tool: \(name)"))
        }
    }

    private static let lockedErrorMessage = "Yank is locked."

    private func makeClipFilter(candidates: [ClipboardItem]) -> MCPClipFilter {
        let exclusions = LauncherClipExclusions(settings.excludedBundleIDs)
        let pendingIDs = Set(store.pendingDeletion?.items.map(\.id) ?? [])
        let expiringIDs = Set(store.expiringClips.map(\.item.id))
        guard let sync = serverSync() else {
            return MCPClipFilter(
                excludedBundleIDs: exclusions.bundleIDs,
                excludedAppNames: exclusions.appNames,
                hasUnresolvedExclusions: exclusions.hasUnresolved,
                pendingDeletionIDs: pendingIDs,
                expiringClipIDs: expiringIDs,
                isLocalOnly: { _ in true }
            )
        }
        let isCloudLocalOnly = CloudKitSyncService.localOnlyChecker(
            containerIdentifier: ClipboardController.cloudContainerID
        )
        var localOnlyIDs: Set<UUID> = []
        for item in candidates {
            if isCloudLocalOnly(item) || !sync.allowsOffDeviceTransfer(of: item) {
                localOnlyIDs.insert(item.id)
            }
        }
        let blockedLocalIDs = localOnlyIDs
        return MCPClipFilter(
            excludedBundleIDs: exclusions.bundleIDs,
            excludedAppNames: exclusions.appNames,
            hasUnresolvedExclusions: exclusions.hasUnresolved,
            pendingDeletionIDs: pendingIDs,
            expiringClipIDs: expiringIDs,
            isLocalOnly: { clip in blockedLocalIDs.contains(clip.id) }
        )
    }

    private func searchClips(arguments: [String: MCPJSONValue], id: MCPRequestID) -> MCPJSONRPCResponse {
        guard appLock.authorizeRead() != nil else {
            return .success(id: id, result: toolError(Self.lockedErrorMessage))
        }
        let query: String?
        if let rawQuery = arguments["query"], rawQuery != .null {
            guard let string = rawQuery.stringValue else {
                return .failure(id: id, error: .invalidParams("query must be a string."))
            }
            query = string
        } else {
            query = nil
        }

        let limit: Int
        if let rawLimit = arguments["limit"], rawLimit != .null {
            guard let parsed = rawLimit.intValue, parsed >= 1 else {
                return .failure(id: id, error: .invalidParams("limit must be a positive integer up to \(MCPProtocol.maxSearchLimit)."))
            }
            limit = min(parsed, MCPProtocol.maxSearchLimit)
        } else {
            limit = MCPProtocol.defaultSearchLimit
        }

        let filter = makeClipFilter(candidates: store.items)
        let matches = MCPClipFilter.search(store.items, query: query, limit: limit, using: filter)
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]

        let results: [MCPJSONValue] = matches.map { clip in
            var entry: [String: MCPJSONValue] = [
                "id": .string(clip.id.uuidString),
                "preview": .string(MCPClipFilter.preview(for: clip.textContent ?? "")),
                "time": .string(formatter.string(from: clip.timestamp))
            ]
            if let sourceApp = clip.sourceApp, !sourceApp.isEmpty {
                entry["sourceApp"] = .string(sourceApp)
            }
            return .object(entry)
        }
        return .success(id: id, result: toolSuccess(.object(["clips": .array(results)])))
    }

    private func getClip(arguments: [String: MCPJSONValue], id: MCPRequestID) async -> MCPJSONRPCResponse {
        guard let lockAuth = appLock.authorizeRead() else {
            return .success(id: id, result: toolError(Self.lockedErrorMessage))
        }
        guard let rawID = arguments["id"]?.stringValue, let clipID = UUID(uuidString: rawID) else {
            return .failure(id: id, error: .invalidParams("id must be a valid clip UUID."))
        }
        guard let clip = store.items.first(where: { $0.id == clipID }),
              makeClipFilter(candidates: [clip]).allows(clip) else {
            return .success(id: id, result: toolError("Clip not found."))
        }
        let fullText: String
        do {
            fullText = try await ClipboardPayloadLoader.fullText(for: clip, blobURL: store.blobURL(for: clip))
        } catch {
            Log.mcp.warning("Could not load full text for clip \(clipID.uuidString, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return .success(id: id, result: toolError("Could not read clip text."))
        }
        guard appLock.isReadAuthorized(lockAuth) else {
            return .success(id: id, result: toolError(Self.lockedErrorMessage))
        }
        guard let freshClip = store.items.first(where: { $0.id == clipID }),
              makeClipFilter(candidates: [freshClip]).allows(freshClip) else {
            return .success(id: id, result: toolError("Clip not found."))
        }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        var payload: [String: MCPJSONValue] = [
            "id": .string(freshClip.id.uuidString),
            "text": .string(fullText),
            "time": .string(formatter.string(from: freshClip.timestamp))
        ]
        if let sourceApp = freshClip.sourceApp, !sourceApp.isEmpty {
            payload["sourceApp"] = .string(sourceApp)
        }
        return .success(id: id, result: toolSuccess(.object(payload)))
    }

    private func putOnClipboard(
        arguments: [String: MCPJSONValue],
        id: MCPRequestID,
        agent: MCPAgentRecord
    ) async -> MCPJSONRPCResponse {
        guard let text = arguments["text"]?.stringValue, !text.isEmpty else {
            return .failure(id: id, error: .invalidParams("text must be a non-empty string."))
        }
        let storage = await Task.detached(priority: .userInitiated) {
            TextCapturePlan.make(for: text).storage
        }.value
        guard !Task.isCancelled, agentStore.agents.contains(where: { $0.id == agent.id }) else {
            return .success(id: id, result: toolError("Agent removed."))
        }
        let item: ClipboardItem
        let primaryBlob: ClipboardCapturePrimaryBlob?
        switch storage {
        case let .inline(inlineText):
            item = ClipboardItem.text(inlineText, sourceApp: agent.name)
            primaryBlob = nil
        case let .fileBacked(preview, fullText, originalSizeBytes, searchIndex):
            item = ClipboardItem(
                type: .text,
                sourceApp: agent.name,
                textContent: preview,
                originalSizeBytes: originalSizeBytes,
                searchIndex: searchIndex
            )
            primaryBlob = .text(fullText)
        case let .truncated(preview, originalSizeBytes):
            item = ClipboardItem.truncatedText(
                preview: preview,
                originalSizeBytes: originalSizeBytes,
                sourceApp: agent.name
            )
            primaryBlob = nil
        }

        let targetScreen = hub.statusItemAnchorFrame().flatMap { rect in
            NSScreen.screens.first { $0.frame.contains(rect.origin) }
        } ?? NSScreen.main

        hub.showAgentCopyFeedback(text: text, on: targetScreen)
        guard PasteController.copyTextToClipboard(text) != nil else {
            Log.mcp.error("Could not write text to the pasteboard for agent \(agent.name, privacy: .private).")
            return .success(id: id, result: toolError("Could not write text to the clipboard."))
        }
        let saved = await store.addCaptured(item, primaryBlob: primaryBlob, richArchive: nil)
        if !saved {
            Log.mcp.warning("Could not save agent clip to clipboard history.")
        }
        hud.show(.init(message: "Added by \(agent.name)"), on: targetScreen)
        let savedID = store.items.first?.id ?? item.id
        return .success(id: id, result: toolSuccess(.object([
            "id": .string(savedID.uuidString),
            "added": .bool(saved)
        ])))
    }

    private func listSnippets(arguments: [String: MCPJSONValue], id: MCPRequestID) -> MCPJSONRPCResponse {
        guard appLock.authorizeRead() != nil else {
            return .success(id: id, result: toolError(Self.lockedErrorMessage))
        }
        let query: String
        if let rawQuery = arguments["query"], rawQuery != .null {
            guard let string = rawQuery.stringValue else {
                return .failure(id: id, error: .invalidParams("query must be a string."))
            }
            query = string.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            query = ""
        }
        let snippets = launcherModel.library.savedItems.filter { saved in
            guard saved.kind == .text else { return false }
            guard !query.isEmpty else { return true }
            return saved.name.localizedCaseInsensitiveContains(query)
                || saved.content.localizedCaseInsensitiveContains(query)
                || (saved.keyword?.localizedCaseInsensitiveContains(query) == true)
        }
        let entries: [MCPJSONValue] = snippets.map { snippet in
            var fields: [String: MCPJSONValue] = [
                "id": .string(snippet.id.uuidString),
                "name": .string(snippet.name),
                "text": .string(snippet.content)
            ]
            if let keyword = snippet.keyword, !keyword.isEmpty {
                fields["keyword"] = .string(keyword)
            }
            return .object(fields)
        }
        return .success(id: id, result: toolSuccess(.object(["snippets": .array(entries)])))
    }

    private func runAction(
        arguments: [String: MCPJSONValue],
        id: MCPRequestID,
        agent: MCPAgentRecord
    ) async -> MCPJSONRPCResponse {
        guard let actionName = arguments["action"]?.stringValue, !actionName.isEmpty else {
            return .failure(id: id, error: .invalidParams("action is required."))
        }
        let rawInputs: [String: MCPJSONValue]
        if let provided = arguments["inputs"], provided != .null {
            guard let object = provided.objectValue else {
                return .failure(id: id, error: .invalidParams("inputs must be an object."))
            }
            rawInputs = object
        } else {
            rawInputs = [:]
        }

        let plan: YankPlan
        do {
            plan = try MCPActionInputMapper.plan(action: actionName, inputs: rawInputs)
        } catch {
            return .failure(id: id, error: .invalidParams(error.localizedDescription))
        }
        guard let step = plan.steps.first else {
            return .failure(id: id, error: .invalidParams("Action could not be prepared."))
        }

        if !step.id.needsAgentApproval {
            do {
                let output = try await launcherModel.runMCPActionStep(step)
                return .success(id: id, result: toolSuccess(Self.encodeActionOutput(output)))
            } catch {
                Log.mcp.warning("MCP action \(actionName, privacy: .public) failed: \(error.localizedDescription, privacy: .private)")
                return .success(id: id, result: toolError(error.localizedDescription))
            }
        }

        let decision = await launcherWindow.requestAgentApproval(
            agentID: agent.id,
            agentName: agent.name,
            step: step,
            timeoutSeconds: MCPProtocol.approvalTimeoutSeconds
        )
        switch decision {
        case let .approved(output):
            return .success(id: id, result: toolSuccess(Self.encodeActionOutput(output)))
        case .declined:
            return .success(id: id, result: toolError("Action declined."))
        case .timedOut:
            return .success(id: id, result: toolError("Approval timed out."))
        case let .failed(message):
            return .success(id: id, result: toolError(message))
        }
    }

    private static func encodeActionOutput(_ output: YankActionOutput) -> MCPJSONValue {
        switch output {
        case .none:
            return .object(["ok": .bool(true)])
        case let .text(text):
            return .object(["ok": .bool(true), "text": .string(text)])
        case let .files(urls):
            return .object(["ok": .bool(true), "files": .array(urls.map { .string($0.path) })])
        }
    }

    private func toolSuccess(_ payload: MCPJSONValue) -> MCPJSONValue {
        let text = Self.encodeJSONText(payload)
        return .object([
            "content": .array([
                .object(["type": .string("text"), "text": .string(text)])
            ]),
            "isError": .bool(false)
        ])
    }

    private func toolError(_ message: String) -> MCPJSONValue {
        .object([
            "content": .array([
                .object(["type": .string("text"), "text": .string(message)])
            ]),
            "isError": .bool(true)
        ])
    }

    private static func encodeJSONText(_ value: MCPJSONValue) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        do {
            let data = try encoder.encode(value)
            return String(decoding: data, as: UTF8.self)
        } catch {
            Log.mcp.error("Could not encode MCP tool payload: \(error.localizedDescription, privacy: .public)")
            return "{}"
        }
    }

    private static var toolDefinitions: [MCPJSONValue] {
        let actionCatalogue = YankCommandCatalog.plans.filter(\.agents).map { $0.agentLine() }.joined(separator: "; ")

        return [
            .object([
                "name": .string("search_clips"),
                "description": .string("Search recent clipboard text clips in Yank, newest first."),
                "inputSchema": .object([
                    "type": .string("object"),
                    "properties": .object([
                        "query": .object([
                            "type": .string("string"),
                            "description": .string("Optional text query to filter clips.")
                        ]),
                        "limit": .object([
                            "type": .string("integer"),
                            "minimum": .integer(1),
                            "maximum": .integer(MCPProtocol.maxSearchLimit),
                            "description": .string("Maximum number of clips to return (up to 50).")
                        ])
                    ]),
                    "additionalProperties": .bool(false)
                ])
            ]),
            .object([
                "name": .string("get_clip"),
                "description": .string("Return the full text of a clipboard clip by its ID."),
                "inputSchema": .object([
                    "type": .string("object"),
                    "required": .array([.string("id")]),
                    "properties": .object([
                        "id": .object([
                            "type": .string("string"),
                            "description": .string("UUID of the clip.")
                        ])
                    ]),
                    "additionalProperties": .bool(false)
                ])
            ]),
            .object([
                "name": .string("put_on_clipboard"),
                "description": .string("Add text to Yank clipboard history and place it on the Mac pasteboard."),
                "inputSchema": .object([
                    "type": .string("object"),
                    "required": .array([.string("text")]),
                    "properties": .object([
                        "text": .object([
                            "type": .string("string"),
                            "description": .string("Text to place on the clipboard.")
                        ])
                    ]),
                    "additionalProperties": .bool(false)
                ])
            ]),
            .object([
                "name": .string("list_snippets"),
                "description": .string("List saved Yank snippets, optionally filtered by a query."),
                "inputSchema": .object([
                    "type": .string("object"),
                    "properties": .object([
                        "query": .object([
                            "type": .string("string"),
                            "description": .string("Optional query matching snippet name, keyword, or text.")
                        ])
                    ]),
                    "additionalProperties": .bool(false)
                ])
            ]),
            .object([
                "name": .string("run_action"),
                "description": .string("Run a Yank action. All actions except translateText require user approval in Yank. Actions: \(actionCatalogue)"),
                "inputSchema": .object([
                    "type": .string("object"),
                    "required": .array([.string("action"), .string("inputs")]),
                    "properties": .object([
                        "action": .object([
                            "type": .string("string"),
                            "enum": .array(YankCommandCatalog.plans.filter(\.agents).compactMap(\.planID).map { .string($0) })
                        ]),
                        "inputs": .object([
                            "type": .string("object"),
                            "description": .string("Key-value inputs for the chosen action.")
                        ])
                    ]),
                    "additionalProperties": .bool(false)
                ])
            ])
        ]
    }
}

private final class MCPHTTPConnectionSession: @unchecked Sendable {
    private let connection: NWConnection
    private let queue: DispatchQueue
    private let onRequest: @Sendable (MCPHTTPRequest) async -> MCPHTTPResponse
    private let onClose: @Sendable () -> Void
    private var buffer = Data()
    private var readTimeout: DispatchWorkItem?
    private var handlingTask: Task<Void, Never>?
    private var isReady = false
    private var isFinished = false

    init(
        connection: NWConnection,
        queue: DispatchQueue,
        onRequest: @escaping @Sendable (MCPHTTPRequest) async -> MCPHTTPResponse,
        onClose: @escaping @Sendable () -> Void
    ) {
        self.connection = connection
        self.queue = queue
        self.onRequest = onRequest
        self.onClose = onClose
    }

    func start() {
        queue.async { [weak self] in
            guard let self, !self.isFinished else { return }
            self.scheduleReadTimeout()
            self.connection.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    guard let self, !self.isFinished, !self.isReady else { return }
                    self.isReady = true
                    self.receiveNext()
                case .failed, .cancelled:
                    self?.finish()
                default:
                    break
                }
            }
            self.connection.start(queue: self.queue)
        }
    }

    func cancel() {
        queue.async { [weak self] in
            self?.finish()
        }
    }

    private func scheduleReadTimeout() {
        readTimeout?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, !self.isFinished else { return }
            if self.isReady {
                self.sendAndFinish(.empty(status: 408, reason: "Request Timeout"))
            } else {
                self.finish()
            }
        }
        readTimeout = item
        queue.asyncAfter(deadline: .now() + .seconds(MCPProtocol.requestReadTimeoutSeconds), execute: item)
    }

    private func receiveNext() {
        guard !isFinished else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self, !self.isFinished else { return }
            if let error {
                Log.mcp.debug("MCP connection read error: \(error.localizedDescription, privacy: .public)")
                self.finish()
                return
            }
            if let data, !data.isEmpty {
                self.buffer.append(data)
            }
            switch MCPHTTPParser.parse(self.buffer) {
            case .incomplete:
                if isComplete {
                    self.sendAndFinish(.empty(status: 400, reason: "Bad Request"))
                } else {
                    self.receiveNext()
                }
            case .malformed:
                self.sendAndFinish(.empty(status: 400, reason: "Bad Request"))
            case .tooLarge:
                self.sendAndFinish(.empty(status: 413, reason: "Payload Too Large"))
            case let .complete(request):
                self.readTimeout?.cancel()
                self.readTimeout = nil
                self.handlingTask = Task { [weak self] in
                    guard let self else { return }
                    let response = await self.onRequest(request)
                    guard !Task.isCancelled else { return }
                    self.queue.async { [weak self] in
                        self?.sendAndFinish(response)
                    }
                }
            }
        }
    }

    private func sendAndFinish(_ response: MCPHTTPResponse) {
        guard !isFinished else { return }
        readTimeout?.cancel()
        readTimeout = nil
        let payload = response.serialized()
        connection.send(content: payload, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] error in
            if let error {
                Log.mcp.debug("MCP connection write error: \(error.localizedDescription, privacy: .public)")
            }
            self?.finish()
        })
    }

    private func finish() {
        guard !isFinished else { return }
        isFinished = true
        readTimeout?.cancel()
        readTimeout = nil
        handlingTask?.cancel()
        handlingTask = nil
        connection.stateUpdateHandler = nil
        connection.cancel()
        onClose()
    }
}
