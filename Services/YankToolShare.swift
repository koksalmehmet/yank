// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Darwin
import Foundation

enum YankToolShareLink {
    static let payloadLimit = 200_000
    static let responseByteLimit = 512_000
    static let localHostErrorMessage = "Shared tools on a local or private network can only be opened from your configured sync server."
    private static let shareIDLength = 32

    struct Page {
        let address: URL
        let id: Data
        let key: Data
    }

    static func page(in text: String) -> Page? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.query == nil, components.user == nil, components.password == nil,
              let scheme = components.scheme?.lowercased(), allowed(scheme: scheme, host: components.host),
              let host = components.host, let fragment = components.fragment, !fragment.isEmpty else { return nil }

        if let fragmentPage = parseFragmentShare(fragment) {
            return fragmentPage
        }

        guard let key = Wire.readBase64URL(fragment, count: Wire.keySize) else { return nil }
        let parts = components.path.split(separator: "/").map(String.init)
        guard parts.count == 2, parts[0] == "s", parts[1].count == shareIDLength,
              parts[1].allSatisfy(\.isHexDigit), let id = hexData(parts[1]) else { return nil }
        var origin = URLComponents()
        origin.scheme = scheme
        origin.host = host.lowercased()
        origin.port = components.port
        guard let address = origin.url else { return nil }
        return Page(address: address, id: id, key: key)
    }

    private static func parseFragmentShare(_ fragment: String) -> Page? {
        var body = fragment
        if body.hasPrefix("/s/") {
            body = String(body.dropFirst("/s/".count))
        } else if body.hasPrefix("s/") {
            body = String(body.dropFirst("s/".count))
        }
        guard let lastSlash = body.lastIndex(of: "/") else { return nil }
        let keyPart = String(body[body.index(after: lastSlash)...])
        let beforeKey = body[..<lastSlash]
        guard let secondLastSlash = beforeKey.lastIndex(of: "/") else { return nil }
        let idPart = String(beforeKey[beforeKey.index(after: secondLastSlash)...])
        let rawServer = String(beforeKey[..<secondLastSlash])
        guard idPart.count == shareIDLength, idPart.allSatisfy(\.isHexDigit),
              let id = hexData(idPart),
              let key = Wire.readBase64URL(keyPart, count: Wire.keySize),
              let decodedServer = rawServer.removingPercentEncoding,
              let serverURL = URL(string: decodedServer),
              let serverComponents = URLComponents(url: serverURL, resolvingAgainstBaseURL: false),
              serverComponents.query == nil, serverComponents.user == nil, serverComponents.password == nil,
              serverComponents.fragment == nil,
              serverComponents.path.isEmpty || serverComponents.path == "/",
              let serverScheme = serverComponents.scheme?.lowercased(),
              allowed(scheme: serverScheme, host: serverComponents.host),
              let serverHost = serverComponents.host else { return nil }
        var origin = URLComponents()
        origin.scheme = serverScheme
        origin.host = serverHost.lowercased()
        origin.port = serverComponents.port
        guard let address = origin.url else { return nil }
        return Page(address: address, id: id, key: key)
    }

    static func importRequest(in text: String) -> ImportRequest? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if page(in: trimmed) != nil { return .link(trimmed) }
        guard let url = URL(string: trimmed), url.scheme?.lowercased() == "yank",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.host?.lowercased() == "import", components.path.isEmpty else { return nil }
        let items = components.queryItems ?? []
        if let link = items.first(where: { $0.name == "link" })?.value, page(in: link) != nil {
            return .link(link)
        }
        if let payload = items.first(where: { $0.name == "payload" })?.value,
           let data = decodeBase64URL(payload), data.count <= payloadLimit {
            return .payload(data)
        }
        return nil
    }

    private static func allowed(scheme: String, host: String?) -> Bool {
        guard let host else { return false }
        if scheme == "https" { return true }
        guard scheme == "http" else { return false }
        let normalized = normalizeHost(host)
        return normalized == "localhost" || normalized == "127.0.0.1" || normalized == "::1"
    }

    static func normalizeHost(_ host: String) -> String {
        host.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
    }

    static func isLoopbackOrPrivateHost(_ rawHost: String?) -> Bool {
        guard let rawHost else { return true }
        let host = normalizeHost(rawHost)
        if host.isEmpty { return true }
        if host == "localhost" || host.hasSuffix(".localhost") || host.hasSuffix(".local") ||
            host.hasSuffix(".internal") || host.hasSuffix(".home.arpa") {
            return true
        }
        var ipv4 = in_addr()
        if inet_pton(AF_INET, host, &ipv4) == 1 {
            return isNonPublicIPv4(UInt32(bigEndian: ipv4.s_addr))
        }
        var ipv6 = in6_addr()
        if inet_pton(AF_INET6, host, &ipv6) == 1 {
            return isNonPublicIPv6(ipv6)
        }
        return !host.contains(".")
    }

    private static func isNonPublicIPv4(_ address: UInt32) -> Bool {
        let a = (address >> 24) & 0xFF
        let b = (address >> 16) & 0xFF
        if a == 0 || a == 10 || a == 127 || a >= 224 { return true }
        if a == 100 && (b & 0xC0) == 64 { return true }
        if a == 169 && b == 254 { return true }
        if a == 172 && (b >= 16 && b <= 31) { return true }
        if a == 192 && b == 168 { return true }
        return false
    }

    private static func isNonPublicIPv6(_ address: in6_addr) -> Bool {
        let bytes = withUnsafeBytes(of: address) { Array($0) }
        guard bytes.count == 16 else { return true }
        let allZero = bytes.allSatisfy { $0 == 0 }
        if allZero { return true }
        let isLoopback = bytes[0..<15].allSatisfy { $0 == 0 } && bytes[15] == 1
        if isLoopback { return true }
        let isIPv4Mapped = bytes[0..<10].allSatisfy { $0 == 0 } && bytes[10] == 0xFF && bytes[11] == 0xFF
        if isIPv4Mapped {
            let v4 = (UInt32(bytes[12]) << 24) | (UInt32(bytes[13]) << 16) | (UInt32(bytes[14]) << 8) | UInt32(bytes[15])
            return isNonPublicIPv4(v4)
        }
        if (bytes[0] & 0xFE) == 0xFC { return true }
        if bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80 { return true }
        if bytes[0] == 0xFF { return true }
        return false
    }

    private static func hexData(_ text: String) -> Data? {
        var bytes = Data()
        bytes.reserveCapacity(text.count / 2)
        var index = text.startIndex
        while index < text.endIndex {
            let next = text.index(index, offsetBy: 2)
            guard next <= text.endIndex, let byte = UInt8(text[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        return bytes
    }

    static func decodeBase64URL(_ text: String) -> Data? {
        let base64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let padded = base64 + String(repeating: "=", count: (4 - base64.utf8.count % 4) % 4)
        guard let bytes = Data(base64Encoded: padded), Wire.base64URL(bytes) == text else { return nil }
        return bytes
    }
}

enum YankToolImportRequest: Equatable, Sendable {
    case link(String)
    case payload(Data)
}

extension YankToolShareLink {
    typealias ImportRequest = YankToolImportRequest
}

struct YankToolShareBody: Equatable, Sendable {
    let name: String
    let touches: [String]
    let manifest: String
    let entry: String

    var json: Data {
        get throws {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            return try encoder.encode(Wire(name: name, touches: touches, manifest: manifest, entry: entry))
        }
    }

    static func decode(_ data: Data) throws -> YankToolShareBody {
        try JSONDecoder().decode(Wire.self, from: data).body
    }

    private struct Wire: Codable {
        let body: YankToolShareBody

        init(name: String, touches: [String], manifest: String, entry: String) {
            body = YankToolShareBody(name: name, touches: touches, manifest: manifest, entry: entry)
        }

        private enum CodingKeys: String, CodingKey, CaseIterable {
            case v, kind, name, touches, manifest, entry
        }

        init(from decoder: Decoder) throws {
            let fields = try decoder.strictContainer(keyedBy: CodingKeys.self)
            let version = try fields.decode(Int.self, forKey: .v)
            let kind = try fields.decode(String.self, forKey: .kind)
            guard version == 1, kind == "tool" else { throw YankToolFormatError("This link is not a Yank tool.") }
            let touches = try fields.decodeIfPresent([String].self, forKey: .touches) ?? []
            body = YankToolShareBody(
                name: try fields.decode(String.self, forKey: .name),
                touches: touches,
                manifest: try fields.decode(String.self, forKey: .manifest),
                entry: try fields.decode(String.self, forKey: .entry)
            )
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(1, forKey: .v)
            try container.encode("tool", forKey: .kind)
            try container.encode(body.name, forKey: .name)
            if !body.touches.isEmpty { try container.encode(body.touches, forKey: .touches) }
            try container.encode(body.manifest, forKey: .manifest)
            try container.encode(body.entry, forKey: .entry)
        }
    }
}

@MainActor
enum YankToolShare {
    static func share(
        _ tool: YankLoadedTool, choice: ClipShareChoice, account: ServerSyncController?
    ) async -> (copied: Bool, message: String) {
        guard let account, case .active = account.accountStatus, account.keyChange == nil,
              !account.serverAddress.isEmpty else {
            return (false, "Sign in to Yank sync before sharing a tool.")
        }
        guard let clientOrigin = account.webClientOriginForLinks else {
            let reason = account.webClientAddress.isEmpty
                ? ClipShareLink.missingWebClientMessage
                : ClipShareLink.separateHostMessage
            return (false, reason)
        }
        guard let manifest = String(data: tool.manifestData, encoding: .utf8) else {
            return (false, "Could not read \(tool.manifest.name).")
        }
        let payload = YankToolShareBody(
            name: tool.manifest.name, touches: tool.manifest.touches, manifest: manifest, entry: tool.source
        )
        guard let expiresAt = choice.expires(at: Date()) else {
            return (false, "Yank couldn’t share this tool. Try again.")
        }
        let json: Data
        do { json = try payload.json } catch {
            Log.app.error("Could not seal a tool: \(error.localizedDescription, privacy: .private)")
            return (false, "Yank couldn’t share this tool. Try again.")
        }
        let sync = YankSync(primitives: AppleSyncPrimitives())
        for _ in 0..<2 {
            let id: Data
            let key: Data
            let ciphertext: Data
            do {
                id = try sync.makeDeviceID()
                key = try sync.crypto.randomBytes(count: Wire.keySize)
                ciphertext = try sync.sealShare(json, id: id, key: key)
            } catch {
                Log.app.error("Could not seal a tool share: \(error.localizedDescription, privacy: .public)")
                return (false, "Yank couldn’t share this tool. Try again.")
            }
            switch await account.postShare(id: id, ciphertext: ciphertext, expiresAt: expiresAt, oneView: choice.oneView) {
            case .created(let created):
                guard created == id else { return (false, "Yank couldn’t share this tool. Try again.") }
                let link = ClipShareLink.build(
                    webClientOrigin: clientOrigin,
                    serverAddress: account.serverAddress,
                    id: id,
                    key: key
                )
                guard PasteController.copyTextToClipboard(link) != nil else { return (false, "Could not copy the link") }
                return (true, "Link copied")
            case .exists:
                continue
            case .failed(let message):
                return (false, message)
            }
        }
        return (false, "Yank couldn’t share this tool. Try again.")
    }

    private final class RefuseRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession, task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }

    private static let fetchSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: configuration, delegate: RefuseRedirects(), delegateQueue: nil)
    }()

    static func open(
        _ request: YankToolImportRequest,
        allowedConfiguredOrigin: String? = nil,
        configuredHeaders: [SyncRequestHeader] = []
    ) async throws -> YankToolShareBody {
        switch request {
        case let .payload(data):
            return try YankToolShareBody.decode(data)
        case let .link(text):
            guard let page = YankToolShareLink.page(in: text) else {
                throw YankToolFormatError("This is not a Yank share link.")
            }
            let targetOrigin = ClipShareLink.canonicalOrigin(page.address.absoluteString)
            let configuredOrigin = allowedConfiguredOrigin.map(ClipShareLink.canonicalOrigin)
            if YankToolShareLink.isLoopbackOrPrivateHost(page.address.host) && targetOrigin != configuredOrigin {
                throw YankToolFormatError(YankToolShareLink.localHostErrorMessage)
            }
            let headers = targetOrigin == configuredOrigin ? configuredHeaders : []
            let ciphertext = try await ciphertext(for: page, headers: headers)
            let sync = YankSync(primitives: AppleSyncPrimitives())
            let json: Data
            do { json = try sync.openShare(ciphertext, id: page.id, key: page.key) } catch {
                Log.app.error("Could not open a tool share: \(error.localizedDescription, privacy: .public)")
                throw YankToolFormatError("Could not open the shared tool.")
            }
            return try YankToolShareBody.decode(json)
        }
    }

    private static func ciphertext(for page: YankToolShareLink.Page, headers: [SyncRequestHeader]) async throws -> Data {
        let hex = Wire.hex(page.id)
        let info = page.address.appending(path: "v1/shares/\(hex)")
        var request = URLRequest(url: info)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.cachePolicy = .reloadIgnoringLocalCacheData
        for header in headers {
            request.addValue(header.value, forHTTPHeaderField: header.name)
        }
        let (data, response) = try await fetchSession.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw YankToolFormatError("Could not open the shared tool.") }
        if isGatewayResponse(http, body: data) {
            throw YankToolFormatError("Could not reach the server.")
        }
        guard http.statusCode == 200 else {
            throw YankToolFormatError(http.statusCode == 404 ? "This link is no longer available." : "Could not open the shared tool.")
        }
        guard data.count <= YankToolShareLink.responseByteLimit else {
            throw YankToolFormatError("The shared tool response is too large.")
        }
        if let finalURL = http.url,
           finalURL.scheme?.lowercased() != page.address.scheme?.lowercased() ||
            finalURL.host?.lowercased() != page.address.host?.lowercased() ||
            finalURL.port != page.address.port {
            throw YankToolFormatError("The server redirected the shared tool request.")
        }
        let body: PublicShare
        do {
            body = try JSONDecoder().decode(PublicShare.self, from: data)
        } catch {
            Log.app.error("Could not read a tool share: \(error.localizedDescription, privacy: .public)")
            throw YankToolFormatError("Could not open the shared tool.")
        }
        let encoded: String
        if let ciphertext = body.ciphertext {
            encoded = ciphertext
        } else if body.oneView {
            throw YankToolFormatError("Open this one-time link in your browser first, then choose Open in Yank.")
        } else {
            throw YankToolFormatError("Could not open the shared tool.")
        }
        guard let ciphertext = YankToolShareLink.decodeBase64URL(encoded) else {
            throw YankToolFormatError("Could not open the shared tool.")
        }
        return ciphertext
    }

    private static func isGatewayResponse(_ response: HTTPURLResponse, body: Data) -> Bool {
        let mediaType = response.value(forHTTPHeaderField: "Content-Type")?
            .split(separator: ";", maxSplits: 1).first?
            .trimmingCharacters(in: .whitespaces).lowercased()
        let utf8BOM: [UInt8] = [0xef, 0xbb, 0xbf]
        let text = body.starts(with: utf8BOM) ? body.dropFirst(utf8BOM.count) : body[...]
        let first = text.first { !(9...13).contains($0) && $0 != 32 }
        return (300..<400).contains(response.statusCode) || response.statusCode == 401 || response.statusCode == 403
            || mediaType == "text/html" || mediaType == "application/xhtml+xml" || first == UInt8(ascii: "<")
    }

    private struct PublicShare: Decodable {
        let ciphertext: String?
        let oneView: Bool
    }
}
