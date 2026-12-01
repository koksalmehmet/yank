// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
import CryptoKit
import Foundation
import Observation
import Security

enum MCPAuthError: LocalizedError, Equatable, Sendable {
    case emptyName
    case randomGenerationFailed
    case keychainFailed

    var errorDescription: String? {
        switch self {
        case .emptyName: "Enter a name for the agent."
        case .randomGenerationFailed: "Could not create a token."
        case .keychainFailed: "Could not save the token in Keychain."
        }
    }
}

struct MCPAgentRecord: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let name: String
    let createdAt: Date
    var lastUsedAt: Date?
}

struct MCPAgentConnection: Identifiable, Equatable, Sendable {
    let agent: MCPAgentRecord
    let token: String

    var id: UUID { agent.id }

    func claudeCodeCommand(port: UInt16) -> String {
        "claude mcp add --transport http yank http://127.0.0.1:\(port)\(MCPProtocol.endpointPath) --header \"Authorization: Bearer \(token)\""
    }

    func clientConfigJSON(port: UInt16) -> String {
        """
        {
          "mcpServers": {
            "yank": {
              "type": "http",
              "url": "http://127.0.0.1:\(port)\(MCPProtocol.endpointPath)",
              "headers": {
                "Authorization": "Bearer \(token)"
              }
            }
          }
        }
        """
    }
}

protocol MCPTokenKeychain: Sendable {
    func storeHash(_ hash: Data, account: String) throws
    func loadHash(account: String) throws -> Data?
    func deleteHash(account: String) throws
}

struct SystemMCPTokenKeychain: MCPTokenKeychain {
    static let service = "com.thepatientzero.yank.mcp"
    private let keychain = SystemSyncKeychain()

    func storeHash(_ hash: Data, account: String) throws {
        try keychain.store(hash, service: Self.service, account: account)
    }

    func loadHash(account: String) throws -> Data? {
        try keychain.load(service: Self.service, account: account)
    }

    func deleteHash(account: String) throws {
        try keychain.delete(service: Self.service, account: account)
    }
}

enum MCPTokenHasher {
    static let tokenByteCount = 32
    static let sha256ByteCount = 32
    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)

    static func generateToken() throws(MCPAuthError) -> String {
        var bytes = [UInt8](repeating: 0, count: tokenByteCount)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard status == errSecSuccess else {
            Log.mcp.error("Could not generate random bytes for MCP token: status \(status)")
            throw .randomGenerationFailed
        }
        var encoded: [UInt8] = []
        encoded.reserveCapacity(bytes.count * 2)
        for byte in bytes {
            encoded.append(hexDigits[Int(byte >> 4)])
            encoded.append(hexDigits[Int(byte & 0x0F)])
        }
        return String(decoding: encoded, as: UTF8.self)
    }

    static func sha256(_ token: String) -> Data {
        Data(SHA256.hash(data: Data(token.utf8)))
    }

    static func constantTimeEqual(_ lhs: Data, _ rhs: Data) -> Bool {
        guard lhs.count == rhs.count, !lhs.isEmpty else { return false }
        var diff: UInt8 = 0
        for (a, b) in zip(lhs, rhs) {
            diff |= a ^ b
        }
        return diff == 0
    }

    static func bearerToken(from authorizationHeader: String?) -> String? {
        guard let authorizationHeader else { return nil }
        let parts = authorizationHeader.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0].lowercased() == "bearer" else { return nil }
        let token = String(parts[1])
        guard !token.isEmpty, !token.contains(where: { $0.isWhitespace || $0.isNewline }) else { return nil }
        return token
    }
}

@MainActor
@Observable
final class MCPAgentStore {
    static let defaultMetadataKey = "mcpConnectedAgents"

    private let defaults: UserDefaults
    private let metadataKey: String
    private let keychain: any MCPTokenKeychain
    private(set) var agents: [MCPAgentRecord] = []
    @ObservationIgnored private var hashesByID: [UUID: Data] = [:]

    init(
        defaults: UserDefaults = .standard,
        metadataKey: String = MCPAgentStore.defaultMetadataKey,
        keychain: any MCPTokenKeychain = SystemMCPTokenKeychain()
    ) {
        self.defaults = defaults
        self.metadataKey = metadataKey
        self.keychain = keychain
        load()
    }

    func createAgent(named rawName: String, now: Date = .now) throws(MCPAuthError) -> MCPAgentConnection {
        let name = rawName
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw .emptyName }

        let token = try MCPTokenHasher.generateToken()
        let hash = MCPTokenHasher.sha256(token)
        let record = MCPAgentRecord(id: UUID(), name: name, createdAt: now, lastUsedAt: nil)
        do {
            try keychain.storeHash(hash, account: record.id.uuidString)
        } catch {
            Log.mcp.error("Could not store MCP token hash in Keychain: \(error.localizedDescription, privacy: .public)")
            throw .keychainFailed
        }
        hashesByID[record.id] = hash
        agents.insert(record, at: 0)
        persistMetadata()
        return MCPAgentConnection(agent: record, token: token)
    }

    func authenticate(authorizationHeader: String?, now: Date = .now) -> MCPAgentRecord? {
        guard let token = MCPTokenHasher.bearerToken(from: authorizationHeader) else { return nil }
        let candidateHash = MCPTokenHasher.sha256(token)
        var matchedID: UUID?
        for agent in agents {
            guard let storedHash = hashesByID[agent.id], storedHash.count == MCPTokenHasher.sha256ByteCount else {
                continue
            }
            if MCPTokenHasher.constantTimeEqual(candidateHash, storedHash) {
                matchedID = agent.id
            }
        }
        guard let matchedID, let index = agents.firstIndex(where: { $0.id == matchedID }) else { return nil }
        agents[index].lastUsedAt = now
        persistMetadata()
        return agents[index]
    }

    func removeAgent(id: UUID) throws(MCPAuthError) {
        do {
            try keychain.deleteHash(account: id.uuidString)
        } catch {
            Log.mcp.error("Could not delete MCP token hash from Keychain: \(error.localizedDescription, privacy: .public)")
            throw .keychainFailed
        }
        hashesByID.removeValue(forKey: id)
        agents.removeAll { $0.id == id }
        persistMetadata()
    }

    private func load() {
        guard let data = defaults.data(forKey: metadataKey) else { return }
        let records: [MCPAgentRecord]
        do {
            records = try JSONDecoder().decode([MCPAgentRecord].self, from: data)
        } catch {
            Log.mcp.warning("Could not decode saved MCP agents metadata: \(error.localizedDescription, privacy: .public)")
            return
        }
        agents = records
        for record in records {
            do {
                if let hash = try keychain.loadHash(account: record.id.uuidString),
                   hash.count == MCPTokenHasher.sha256ByteCount {
                    hashesByID[record.id] = hash
                }
            } catch {
                Log.mcp.warning("Could not load MCP token hash from Keychain: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func persistMetadata() {
        do {
            let data = try JSONEncoder().encode(agents)
            defaults.set(data, forKey: metadataKey)
        } catch {
            Log.mcp.error("Could not save MCP agents metadata: \(error.localizedDescription, privacy: .public)")
        }
    }
}

@MainActor
enum MCPTokenPasteboard {
    @discardableResult
    static func copy(_ text: String) -> Bool {
        let item = NSPasteboardItem()
        guard item.setString(text, forType: .string),
              item.setData(Data(), forType: .init(ConcealedPasteboardType.concealed)),
              item.setData(Data(), forType: .init(ConcealedPasteboardType.transient)) else {
            return false
        }
        let pasteboard = NSPasteboard.general
        pasteboard.prepareForNewContents(with: .currentHostOnly)
        return pasteboard.writeObjects([item])
    }
}
