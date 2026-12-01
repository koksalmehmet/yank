// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

enum MCPProtocol {
    static let protocolVersion = "2025-06-18"
    static let endpointPath = "/mcp"
    static let defaultPort: UInt16 = 47811
    static let maxPortAttempts: UInt16 = 64
    static let maxSearchLimit = 50
    static let defaultSearchLimit = 20
    static let maxPreviewCharacters = 500
    static let approvalTimeoutSeconds = 120
    static let maxOpenConnections = 16
    static let maxJSONDepth = 32
    static let maxHeaderBytes = 16_384
    static let maxBodyBytes = 2_097_152
    static let requestReadTimeoutSeconds = 15
    static let maxChunkedBodyBytes = maxBodyBytes
}

enum MCPJSONValue: Codable, Equatable, Sendable {
    case null
    case bool(Bool)
    case integer(Int)
    case number(Double)
    case string(String)
    case array([MCPJSONValue])
    case object([String: MCPJSONValue])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let bool = try? container.decode(Bool.self) {
            self = .bool(bool)
        } else if let integer = try? container.decode(Int.self) {
            self = .integer(integer)
        } else if let number = try? container.decode(Double.self) {
            self = .number(number)
        } else if let string = try? container.decode(String.self) {
            self = .string(string)
        } else if let array = try? container.decode([MCPJSONValue].self) {
            self = .array(array)
        } else if let object = try? container.decode([String: MCPJSONValue].self) {
            self = .object(object)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSON value.")
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case let .bool(value): try container.encode(value)
        case let .integer(value): try container.encode(value)
        case let .number(value): try container.encode(value)
        case let .string(value): try container.encode(value)
        case let .array(value): try container.encode(value)
        case let .object(value): try container.encode(value)
        }
    }

    var stringValue: String? {
        guard case let .string(value) = self else { return nil }
        return value
    }

    var intValue: Int? {
        switch self {
        case let .integer(value): value
        case let .number(value) where value.isFinite && value.rounded() == value: Int(exactly: value)
        default: nil
        }
    }

    var doubleValue: Double? {
        switch self {
        case let .integer(value): Double(value)
        case let .number(value) where value.isFinite: value
        default: nil
        }
    }

    var arrayValue: [MCPJSONValue]? {
        guard case let .array(value) = self else { return nil }
        return value
    }

    var objectValue: [String: MCPJSONValue]? {
        guard case let .object(value) = self else { return nil }
        return value
    }
}

enum MCPRequestID: Codable, Equatable, Hashable, Sendable {
    case string(String)
    case integer(Int)
    case null

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let integer = try? container.decode(Int.self) {
            self = .integer(integer)
        } else if let string = try? container.decode(String.self) {
            self = .string(string)
        } else {
            throw DecodingError.typeMismatch(
                MCPRequestID.self,
                .init(codingPath: decoder.codingPath, debugDescription: "JSON-RPC id must be a string, integer, or null.")
            )
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case let .string(value): try container.encode(value)
        case let .integer(value): try container.encode(value)
        case .null: try container.encodeNil()
        }
    }

    var jsonValue: MCPJSONValue {
        switch self {
        case let .string(value): .string(value)
        case let .integer(value): .integer(value)
        case .null: .null
        }
    }
}

struct MCPJSONRPCError: Error, Equatable, Sendable {
    let code: Int
    let message: String

    static let parseError = Self(code: -32700, message: "Parse error")
    static let invalidRequest = Self(code: -32600, message: "Invalid Request")
    static let methodNotFound = Self(code: -32601, message: "Method not found")
    static let internalError = Self(code: -32603, message: "Internal error")

    static func invalidParams(_ message: String = "Invalid params") -> Self {
        Self(code: -32602, message: message)
    }
}

struct MCPJSONRPCRequest: Equatable, Sendable {
    let id: MCPRequestID?
    let method: String
    let params: [String: MCPJSONValue]?

    var isNotification: Bool { id == nil }

    static func parse(_ data: Data) -> Result<MCPJSONRPCRequest, MCPJSONRPCError> {
        guard isWithinMaxDepth(data, maxDepth: MCPProtocol.maxJSONDepth) else {
            return .failure(.parseError)
        }
        let decoded: MCPJSONValue
        do {
            decoded = try JSONDecoder().decode(MCPJSONValue.self, from: data)
        } catch {
            return .failure(.parseError)
        }
        guard case let .object(fields) = decoded else {
            return .failure(.invalidRequest)
        }
        guard fields["jsonrpc"] == .string("2.0") else {
            return .failure(.invalidRequest)
        }
        guard case let .string(method) = fields["method"], !method.isEmpty else {
            return .failure(.invalidRequest)
        }
        let id: MCPRequestID?
        if let rawID = fields["id"] {
            switch rawID {
            case let .string(value): id = .string(value)
            case let .integer(value): id = .integer(value)
            case .null: id = .null
            default: return .failure(.invalidRequest)
            }
        } else {
            id = nil
        }
        let params: [String: MCPJSONValue]?
        if let rawParams = fields["params"] {
            switch rawParams {
            case let .object(object): params = object
            case .null: params = nil
            default: return .failure(.invalidParams("Params must be an object."))
            }
        } else {
            params = nil
        }
        return .success(MCPJSONRPCRequest(id: id, method: method, params: params))
    }

    private static func isWithinMaxDepth(_ data: Data, maxDepth: Int) -> Bool {
        var depth = 0
        var inString = false
        var escaped = false
        for byte in data {
            if inString {
                if escaped {
                    escaped = false
                } else if byte == UInt8(ascii: "\\") {
                    escaped = true
                } else if byte == UInt8(ascii: "\"") {
                    inString = false
                }
            } else {
                switch byte {
                case UInt8(ascii: "\""):
                    inString = true
                case UInt8(ascii: "{"), UInt8(ascii: "["):
                    depth += 1
                    if depth > maxDepth {
                        return false
                    }
                case UInt8(ascii: "}"), UInt8(ascii: "]"):
                    guard depth > 0 else { return false }
                    depth -= 1
                default:
                    break
                }
            }
        }
        return true
    }
}

struct MCPJSONRPCResponse: Sendable {
    let id: MCPRequestID
    let result: MCPJSONValue?
    let error: MCPJSONRPCError?

    static func success(id: MCPRequestID, result: MCPJSONValue) -> Self {
        Self(id: id, result: result, error: nil)
    }

    static func failure(id: MCPRequestID, error: MCPJSONRPCError) -> Self {
        Self(id: id, result: nil, error: error)
    }

    func encodedData() -> Data {
        var payload: [String: MCPJSONValue] = [
            "jsonrpc": .string("2.0"),
            "id": id.jsonValue
        ]
        if let error {
            payload["error"] = .object([
                "code": .integer(error.code),
                "message": .string(error.message)
            ])
        } else if let result {
            payload["result"] = result
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        do {
            return try encoder.encode(MCPJSONValue.object(payload))
        } catch {
            Log.mcp.error("Could not encode MCP JSON-RPC response: \(error.localizedDescription, privacy: .public)")
            return Data("{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32603,\"message\":\"Internal error\"}}".utf8)
        }
    }
}

struct MCPHTTPRequest: Equatable, Sendable {
    let method: String
    let target: String
    let path: String
    let headers: [String: String]
    let body: Data

    func header(_ name: String) -> String? {
        headers[name.lowercased()]
    }
}

enum MCPHTTPParseResult: Equatable, Sendable {
    case incomplete
    case complete(MCPHTTPRequest)
    case malformed
    case tooLarge
}

enum MCPHTTPParser {
    private static let headerTerminator = Data([0x0D, 0x0A, 0x0D, 0x0A])
    private static let lineTerminator = Data([0x0D, 0x0A])

    static func parse(_ buffer: Data) -> MCPHTTPParseResult {
        guard let separator = buffer.range(of: headerTerminator) else {
            return buffer.count > MCPProtocol.maxHeaderBytes ? .tooLarge : .incomplete
        }
        let headerBytes = buffer.subdata(in: buffer.startIndex..<separator.lowerBound)
        guard headerBytes.count <= MCPProtocol.maxHeaderBytes else { return .tooLarge }
        guard let headerText = String(data: headerBytes, encoding: .utf8) else { return .malformed }

        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return .malformed }
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3, !parts[0].isEmpty, !parts[1].isEmpty,
              parts[2] == "HTTP/1.1" || parts[2] == "HTTP/1.0" else {
            return .malformed
        }
        let method = String(parts[0])
        let target = String(parts[1])
        let path = target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? target

        var headers: [String: String] = [:]
        var seenContentLength = false
        var seenHost = false
        for line in lines.dropFirst() {
            guard !line.isEmpty, let colon = line.firstIndex(of: ":") else { return .malformed }
            let rawName = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
            guard !rawName.isEmpty, rawName.allSatisfy(isTokenCharacter) else { return .malformed }
            let name = rawName.lowercased()
            let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            if name == "content-length" {
                if seenContentLength { return .malformed }
                seenContentLength = true
            }
            if name == "host" {
                if seenHost { return .malformed }
                seenHost = true
            }
            if let existing = headers[name] {
                headers[name] = existing + ", " + value
            } else {
                headers[name] = value
            }
        }

        let bodyStart = separator.upperBound
        let remaining = buffer.subdata(in: bodyStart..<buffer.endIndex)
        let transferEncoding = headers["transfer-encoding"]?.lowercased()
        if let transferEncoding {
            guard !seenContentLength, transferEncoding == "chunked" else { return .malformed }
            switch parseChunkedBody(remaining) {
            case .incomplete:
                return remaining.count > MCPProtocol.maxChunkedBodyBytes ? .tooLarge : .incomplete
            case .malformed:
                return .malformed
            case .tooLarge:
                return .tooLarge
            case let .complete(body):
                return .complete(MCPHTTPRequest(method: method, target: target, path: path, headers: headers, body: body))
            }
        }

        let contentLength: Int
        if let rawLength = headers["content-length"] {
            guard rawLength.allSatisfy(\.isASCII), rawLength.allSatisfy(\.isNumber),
                  let parsed = Int(rawLength), parsed >= 0 else {
                return .malformed
            }
            guard parsed <= MCPProtocol.maxBodyBytes else { return .tooLarge }
            contentLength = parsed
        } else {
            contentLength = 0
        }

        guard remaining.count >= contentLength else { return .incomplete }
        let body = remaining.prefix(contentLength)
        return .complete(MCPHTTPRequest(method: method, target: target, path: path, headers: headers, body: Data(body)))
    }

    private enum ChunkedBodyResult {
        case incomplete
        case complete(Data)
        case malformed
        case tooLarge
    }

    private static func parseChunkedBody(_ data: Data) -> ChunkedBodyResult {
        var output = Data()
        var cursor = data.startIndex
        while true {
            guard let lineEnd = data.range(of: lineTerminator, in: cursor..<data.endIndex) else {
                return .incomplete
            }
            let sizeBytes = data.subdata(in: cursor..<lineEnd.lowerBound)
            guard let sizeLine = String(data: sizeBytes, encoding: .ascii) else { return .malformed }
            let sizeToken = sizeLine.split(separator: ";", maxSplits: 1).first.map(String.init)?
                .trimmingCharacters(in: .whitespaces) ?? ""
            guard !sizeToken.isEmpty, sizeToken.count <= 8,
                  let chunkSize = Int(sizeToken, radix: 16), chunkSize >= 0 else {
                return .malformed
            }
            let chunkStart = lineEnd.upperBound
            if chunkSize == 0 {
                let trailerStart = chunkStart
                if data[trailerStart...].starts(with: lineTerminator) {
                    return .complete(output)
                }
                if data.range(of: headerTerminator, in: trailerStart..<data.endIndex) != nil {
                    return .complete(output)
                }
                return .incomplete
            }
            guard output.count + chunkSize <= MCPProtocol.maxChunkedBodyBytes else { return .tooLarge }
            guard let chunkEnd = data.index(chunkStart, offsetBy: chunkSize, limitedBy: data.endIndex),
                  let crlfEnd = data.index(chunkEnd, offsetBy: 2, limitedBy: data.endIndex) else {
                return .incomplete
            }
            guard data.subdata(in: chunkEnd..<crlfEnd) == lineTerminator else { return .malformed }
            output.append(data.subdata(in: chunkStart..<chunkEnd))
            cursor = crlfEnd
        }
    }

    private static func isTokenCharacter(_ character: Character) -> Bool {
        guard let scalar = character.unicodeScalars.first, character.unicodeScalars.count == 1 else { return false }
        let value = scalar.value
        return (value >= 0x21 && value <= 0x7E) && !"()<>@,;:\\\"/[]?={}".contains(character)
    }
}

struct MCPHTTPResponse: Equatable, Sendable {
    struct Header: Equatable, Sendable {
        let name: String
        let value: String
    }

    let statusCode: Int
    let reasonPhrase: String
    let headers: [Header]
    let body: Data

    static func json(status: Int = 200, reason: String = "OK", headers: [Header] = [], body: Data) -> Self {
        Self(
            statusCode: status,
            reasonPhrase: reason,
            headers: [Header(name: "Content-Type", value: "application/json")] + headers,
            body: body
        )
    }

    static func empty(status: Int, reason: String, headers: [Header] = []) -> Self {
        Self(statusCode: status, reasonPhrase: reason, headers: headers, body: Data())
    }

    func serialized() -> Data {
        var lines = ["HTTP/1.1 \(statusCode) \(reasonPhrase)"]
        for header in headers {
            lines.append("\(header.name): \(header.value)")
        }
        lines.append("Content-Length: \(body.count)")
        lines.append("Connection: close")
        let head = lines.joined(separator: "\r\n") + "\r\n\r\n"
        var data = Data(head.utf8)
        data.append(body)
        return data
    }
}

enum MCPHostOriginGuard {
    private static let allowedHosts: Set<String> = ["127.0.0.1", "localhost"]

    static func isAllowed(host: String?, origin: String?) -> Bool {
        isAllowedHost(host) && isAllowedOrigin(origin)
    }

    static func isAllowedHost(_ rawHost: String?) -> Bool {
        guard let rawHost, !rawHost.isEmpty else { return false }
        guard !rawHost.contains(where: { $0.isWhitespace || $0.isNewline }),
              !rawHost.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }),
              !rawHost.contains("@"), !rawHost.contains("/"), !rawHost.contains(",") else {
            return false
        }
        let parts = rawHost.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 1 || parts.count == 2 else { return false }
        let host = String(parts[0]).lowercased()
        guard allowedHosts.contains(host) else { return false }
        if parts.count == 2 {
            let portString = String(parts[1])
            guard !portString.isEmpty, portString.allSatisfy(\.isASCII), portString.allSatisfy(\.isNumber),
                  let port = UInt16(portString), port > 0 else {
                return false
            }
        }
        return true
    }

    static func isAllowedOrigin(_ rawOrigin: String?) -> Bool {
        guard let rawOrigin else { return true }
        guard !rawOrigin.isEmpty, rawOrigin.lowercased() != "null",
              !rawOrigin.contains(where: { $0.isWhitespace || $0.isNewline }),
              !rawOrigin.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }),
              let components = URLComponents(string: rawOrigin),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              components.user == nil, components.password == nil,
              components.path.isEmpty, components.query == nil, components.fragment == nil,
              let host = components.host?.lowercased(),
              allowedHosts.contains(host) else {
            return false
        }
        return true
    }
}

struct MCPClipFilter: Sendable {
    let excludedBundleIDs: Set<String>
    let excludedAppNames: Set<String>
    let hasUnresolvedExclusions: Bool
    let pendingDeletionIDs: Set<UUID>
    let expiringClipIDs: Set<UUID>
    let isLocalOnly: @Sendable (ClipboardItem) -> Bool

    init(
        excludedBundleIDs: Set<String> = [],
        excludedAppNames: Set<String> = [],
        hasUnresolvedExclusions: Bool = false,
        pendingDeletionIDs: Set<UUID> = [],
        expiringClipIDs: Set<UUID> = [],
        isLocalOnly: @escaping @Sendable (ClipboardItem) -> Bool = { _ in false }
    ) {
        self.excludedBundleIDs = Set(excludedBundleIDs.map { $0.lowercased() })
        self.excludedAppNames = Set(excludedAppNames.map(Self.fold))
        self.hasUnresolvedExclusions = hasUnresolvedExclusions
        self.pendingDeletionIDs = pendingDeletionIDs
        self.expiringClipIDs = expiringClipIDs
        self.isLocalOnly = isLocalOnly
    }

    func allows(_ clip: ClipboardItem) -> Bool {
        guard clip.type == .text,
              !clip.isDeleted,
              clip.expiration == nil,
              !expiringClipIDs.contains(clip.id),
              !pendingDeletionIDs.contains(clip.id),
              !isLocalOnly(clip),
              !hasUnresolvedExclusions else {
            return false
        }
        guard let source = clip.sourceApp, !source.isEmpty else {
            return excludedBundleIDs.isEmpty && excludedAppNames.isEmpty
        }
        return !excludedBundleIDs.contains(source.lowercased()) && !excludedAppNames.contains(Self.fold(source))
    }

    static func preview(for text: String, maxCharacters: Int = MCPProtocol.maxPreviewCharacters) -> String {
        guard maxCharacters > 0 else { return "" }
        guard text.count > maxCharacters else { return text }
        guard maxCharacters > 1 else { return String(text.prefix(1)) }
        return String(text.prefix(maxCharacters - 1)) + "…"
    }

    static func search(
        _ items: [ClipboardItem],
        query: String?,
        limit: Int = MCPProtocol.defaultSearchLimit,
        using filter: MCPClipFilter
    ) -> [ClipboardItem] {
        let clampedLimit = min(max(1, limit), MCPProtocol.maxSearchLimit)
        let term = query?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return items
            .filter { clip in
                guard filter.allows(clip) else { return false }
                return term.isEmpty || clip.matches(term)
            }
            .sorted { lhs, rhs in
                if lhs.timestamp != rhs.timestamp { return lhs.timestamp > rhs.timestamp }
                return lhs.id.uuidString < rhs.id.uuidString
            }
            .prefix(clampedLimit)
            .map { $0 }
    }

    private static func fold(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }
}

enum MCPActionInputMapper {
    static func plan(
        action rawAction: String,
        inputs rawInputs: [String: MCPJSONValue],
        paths: YankPlanFiles = YankPlanFiles()
    ) throws -> YankPlan {
        guard let actionID = YankCommandCatalog.planID(rawAction) else {
            throw YankPlanError("Unknown action: \(rawAction)")
        }
        let action = actionID.action
        var draftInputs: [YankPlanDraft.Input] = []
        for (rawKey, rawValue) in rawInputs {
            guard let key = YankActionKey(rawValue: rawKey), let spec = action.inputs[key] else {
                throw YankPlanError("Unexpected input '\(rawKey)' for \(action.title).")
            }
            let binding: YankPlanDraft.Input.Binding
            switch (spec.kind, rawValue) {
            case (.string, .string(let text)), (.app, .string(let text)), (.date, .string(let text)):
                binding = .text(text)
            case (.number, .integer(let number)):
                binding = .number(Double(number))
            case (.number, .number(let number)):
                binding = .number(number)
            case (.files, .array(let array)):
                var pathsList: [String] = []
                pathsList.reserveCapacity(array.count)
                for element in array {
                    guard case let .string(path) = element else {
                        throw YankPlanError("\(key.label) must be an array of file paths.")
                    }
                    pathsList.append(path)
                }
                binding = .files(pathsList)
            default:
                throw YankPlanError("Invalid value for \(key.label).")
            }
            draftInputs.append(.init(key: key.rawValue, binding: binding))
        }
        let sentence = summarySentence(for: actionID, rawInputs: rawInputs)
        let step = YankPlanDraft.Step(action: actionID.wireID, sentence: sentence, inputs: draftInputs)
        return try YankPlan(.init(steps: [step]), paths: paths)
    }

    private static func summarySentence(for actionID: YankCommandID, rawInputs: [String: MCPJSONValue]) -> String {
        switch actionID {
        case .openApp:
            if let app = rawInputs[YankActionKey.app.rawValue]?.stringValue { return sanitized("Open \(app).") }
        case .searchFiles:
            if let query = rawInputs[YankActionKey.query.rawValue]?.stringValue { return sanitized("Search files for \(query).") }
        case .moveFiles:
            if let folder = rawInputs[YankActionKey.folder.rawValue]?.stringValue { return sanitized("Move files to \(folder).") }
        case .trashFiles:
            let count = rawInputs[YankActionKey.files.rawValue]?.arrayValue?.count ?? 0
            if count > 0 { return "Move \(count) \(count == 1 ? "file" : "files") to Trash." }
        case .copyText:
            return "Copy text to the clipboard."
        case .grabText:
            return "Recognize text in image files."
        case .createReminder:
            if let title = rawInputs[YankActionKey.title.rawValue]?.stringValue { return sanitized("Create reminder: \(title).") }
        case .translate:
            return "Translate text."
        case .runShortcut:
            if let name = rawInputs[YankActionKey.name.rawValue]?.stringValue { return sanitized("Run shortcut \(name).") }
        case .webSearch:
            if let query = rawInputs[YankActionKey.query.rawValue]?.stringValue { return sanitized("Search the web for \(query).") }
        case .moveWindow:
            return "Move the front window."
        case .resizeWindow:
            return "Resize the front window."
        case .snapWindow:
            if let place = rawInputs[YankActionKey.placement.rawValue]?.stringValue { return sanitized("Snap the front window \(place).") }
        case .runMenuItem:
            if let menu = rawInputs[YankActionKey.menu.rawValue]?.stringValue { return sanitized("Run menu item \(menu).") }
        case .createEvent:
            if let title = rawInputs[YankActionKey.title.rawValue]?.stringValue { return sanitized("Create event: \(title).") }
        case .listEvents:
            return "List upcoming events."
        case .listReminders:
            return "List reminders."
        case .expandSnippet:
            if let name = rawInputs[YankActionKey.name.rawValue]?.stringValue { return sanitized("Expand snippet \(name).") }
        case .startTimer:
            if let duration = rawInputs[YankActionKey.duration.rawValue]?.stringValue { return sanitized("Start a timer for \(duration).") }
        case .listTimers:
            return "List running timers."
        case .addToShelf:
            return "Add files to the shelf."
        case .listShelf:
            return "List the shelf."
        case .awakeOneHour, .awakeThreeHours, .awakeIndefinitely:
            return "Keep the display awake."
        case .allowSleep:
            return "Allow the display to sleep."
        case .pickColour:
            return "Pick a colour from the screen."
        case .openFile:
            if let path = rawInputs[YankActionKey.path.rawValue]?.stringValue { return sanitized("Open \(path).") }
        case .openURL:
            if let link = rawInputs[YankActionKey.url.rawValue]?.stringValue { return sanitized("Open \(link).") }
        default:
            break
        }
        return actionID.action.title + "."
    }

    private static func sanitized(_ text: String) -> String {
        let collapsed = text
            .unicodeScalars
            .filter { scalar in
                switch scalar.value {
                case 0x061C, 0x200E...0x200F, 0x2028...0x202E, 0x2066...0x2069: false
                default: scalar.properties.generalCategory != .control
                }
            }
            .map(String.init)
            .joined()
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        guard collapsed.count > 180 else { return collapsed.isEmpty ? "Run action." : collapsed }
        return String(collapsed.prefix(179)) + "…"
    }
}
