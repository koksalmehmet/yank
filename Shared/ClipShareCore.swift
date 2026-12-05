// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

enum ClipSharePost: Sendable {
    case created(Data)
    case exists
    case failed(String)
}

enum ClipShareChoice: String, CaseIterable, Identifiable {
    case oneView, day, week

    var id: Self { self }

    var title: String {
        switch self {
        case .oneView: "Share once · 7 days"
        case .day: "Share for 1 day"
        case .week: "Share for 7 days"
        }
    }

    var shortTitle: String {
        switch self {
        case .oneView: "One view"
        case .day: "1 day"
        case .week: "7 days"
        }
    }

    var linkLimits: String {
        switch self {
        case .oneView: "Opens once · expires in 7 days"
        case .day: "Multiple views · expires in 1 day"
        case .week: "Multiple views · expires in 7 days"
        }
    }

    var oneView: Bool { self == .oneView }

    func expires(at now: Date) -> UInt64? {
        let seconds = now.timeIntervalSince1970
        guard seconds >= 0, let base = UInt64(exactly: seconds.rounded(.down)) else { return nil }
        let lifetime: UInt64 = switch self {
        case .oneView: 7 * 24 * 60 * 60
        case .day: 24 * 60 * 60
        case .week: 7 * 24 * 60 * 60
        }
        let (sum, overflow) = base.addingReportingOverflow(lifetime)
        guard !overflow else { return nil }
        return sum
    }
}

enum ClipSharePayload: Sendable {
    case text(String)
    case imagePNG(Data)

    private struct Body: Encodable {
        let v = 1
        let kind: String
        let text: String?
        let name: String?
        let mime: String?
        let data: String?
    }

    func encodedJSON() throws -> Data {
        let body: Body
        switch self {
        case .text(let text):
            body = Body(kind: "text", text: text, name: nil, mime: nil, data: nil)
        case .imagePNG(let image):
            body = Body(kind: "image", text: nil, name: "image.png", mime: "image/png", data: Wire.base64URL(image))
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(body)
    }
}

enum ClipShareLink {
    static let missingWebClientMessage = "Set a web client address in Sync settings before sharing links."
    static let separateHostMessage = "Web client address must use a separate hostname outside your sync server’s domain."

    private static let unreserved = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
    )

    static func normalizedHost(of raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let withScheme = trimmed.contains("://") ? trimmed : "https://\(trimmed)"
        guard let host = URLComponents(string: withScheme)?.host?.lowercased() else { return nil }
        let stripped = host
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return stripped.isEmpty ? nil : stripped
    }

    static func apiHostCoveredByClient(webClientOrigin: String, serverAddress: String) -> Bool {
        guard let clientHost = normalizedHost(of: webClientOrigin),
              let apiHost = normalizedHost(of: serverAddress) else { return false }
        return apiHost == clientHost || apiHost.hasSuffix(".\(clientHost)")
    }

    static func canonicalOrigin(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let noSlash = trimmed.hasSuffix("/") ? String(trimmed.dropLast()) : trimmed
        guard let port = noSlash.lastIndex(of: ":") else { return noSlash }
        let suffix = noSlash[port...]
        if (noSlash.hasPrefix("https://") && suffix == ":443") || (noSlash.hasPrefix("http://") && suffix == ":80") {
            return String(noSlash[..<port])
        }
        return noSlash
    }

    static func build(webClientOrigin: String, serverAddress: String, id: Data, key: Data) -> String {
        let client = canonicalOrigin(webClientOrigin)
        let server = canonicalOrigin(serverAddress)
        let encodedServer = server.addingPercentEncoding(withAllowedCharacters: unreserved) ?? server
        return "\(client)/#/s/\(encodedServer)/\(Wire.hex(id))/\(Wire.base64URL(key))"
    }
}

@MainActor
enum ClipShareSealer {
    static let genericFailureMessage = "Yank couldn’t share this clip. Try again."
    static let lockedFailureMessage = "Unlock Yank to share clips."

    struct CreatedShareLink: Sendable {
        let id: Data
        let url: String
    }

    static func createLink(
        payload: ClipSharePayload,
        choice: ClipShareChoice,
        account: ServerSyncController,
        shouldContinue: @MainActor () -> Bool = { true }
    ) async -> Result<CreatedShareLink, ShareLinkFailure> {
        guard shouldContinue() else {
            return .failure(.init(message: lockedFailureMessage))
        }
        guard let clientOrigin = account.webClientOriginForLinks else {
            let reason = account.webClientAddress.isEmpty
                ? ClipShareLink.missingWebClientMessage
                : ClipShareLink.separateHostMessage
            return .failure(.init(message: reason))
        }
        let json: Data
        do {
            json = try payload.encodedJSON()
        } catch {
            return .failure(.init(message: genericFailureMessage))
        }
        guard let expiresAt = choice.expires(at: Date()) else {
            return .failure(.init(message: genericFailureMessage))
        }
        let sync = YankSync(primitives: AppleSyncPrimitives())
        for _ in 0..<2 {
            guard shouldContinue() else {
                return .failure(.init(message: lockedFailureMessage))
            }
            let id: Data
            let key: Data
            let ciphertext: Data
            do {
                id = try sync.makeDeviceID()
                key = try sync.crypto.randomBytes(count: Wire.keySize)
                ciphertext = try sync.sealShare(json, id: id, key: key)
            } catch {
                return .failure(.init(message: genericFailureMessage))
            }
            guard shouldContinue() else {
                return .failure(.init(message: lockedFailureMessage))
            }
            switch await account.postShare(id: id, ciphertext: ciphertext, expiresAt: expiresAt, oneView: choice.oneView) {
            case .created(let created):
                guard created == id else { return .failure(.init(message: genericFailureMessage)) }
                guard shouldContinue() else {
                    await account.deleteShare(id: created)
                    return .failure(.init(message: lockedFailureMessage))
                }
                let link = ClipShareLink.build(
                    webClientOrigin: clientOrigin,
                    serverAddress: account.serverAddress,
                    id: id,
                    key: key
                )
                return .success(CreatedShareLink(id: created, url: link))
            case .exists:
                continue
            case .failed(let message):
                return .failure(.init(message: message))
            }
        }
        return .failure(.init(message: genericFailureMessage))
    }

    struct ShareLinkFailure: Error {
        let message: String
    }
}
