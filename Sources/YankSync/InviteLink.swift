// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

/// The single-use link a server owner sends to the first device: `<server address>/invite#<payload>`.
/// The payload is base64url JSON with the enrolment token, the web client address and the request
/// headers the server needs, so nobody types any of them.
public struct SyncInviteLink: Equatable, Sendable {
    public static let path = "/invite"
    private static let supportedVersion = 1

    public let address: SyncServerAddress
    /// Pass to `SyncAccountCoordinator.setUp(enrollmentToken:)`.
    public let token: String
    /// A suggestion for the connection picker, never proof of a server’s identity.
    public let network: String?
    /// The address of the web client for this server, when the owner set one.
    public let webClientAddress: String?
    public let headers: [SyncRequestHeader]

    public init?(parsing text: String) {
        guard let components = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              components.path == Self.path, let fragment = components.fragment,
              let scheme = components.scheme, let host = components.host,
              components.user == nil, components.password == nil, components.query == nil,
              let payload = Wire.readBase64URL(fragment),
              let invite = try? JSONDecoder().decode(Payload.self, from: payload),
              invite.version == Self.supportedVersion,
              !invite.token.isEmpty, invite.token.utf8.allSatisfy({ (33...126).contains($0) }),
              (invite.headers?.count ?? 0) <= SyncRequestHeader.limit
        else { return nil }
        let bracketed = host.contains(":") ? "[\(host)]" : host
        let port = components.port.map { ":\($0)" } ?? ""
        guard let address = try? SyncServerAddress("\(scheme)://\(bracketed)\(port)") else { return nil }
        var headers: [SyncRequestHeader] = []
        for (name, value) in (invite.headers ?? [:]).sorted(by: { $0.key < $1.key }) {
            guard let header = try? SyncRequestHeader(name: name, value: value) else { return nil }
            headers.append(header)
        }
        self.address = address
        token = invite.token
        network = invite.network
        webClientAddress = invite.web
        self.headers = headers
    }

    private struct Payload: Decodable {
        let version: Int
        let token: String
        let network: String?
        let web: String?
        let headers: [String: String]?

        private enum CodingKeys: String, CodingKey {
            case version = "v", token = "t", network = "n", web = "w", headers = "h"
        }
    }
}
