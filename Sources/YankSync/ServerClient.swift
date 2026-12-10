// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct SyncRecordID: Hashable, Codable, Sendable {
    public let collection: RecordCollection
    public let id: Data

    public init(collection: RecordCollection, id: Data) throws(SyncError) {
        guard id.count == Wire.idSize else { throw .invalidRecord }
        self.collection = collection
        self.id = id
    }

    var path: String { "\(collection.rawValue)/\(Wire.hex(id))" }
}

extension RecordCollection: Codable, Hashable {}

public struct SyncServerInfo: Decodable, Equatable, Sendable {
    public let versions: [Int]
    public let maxRecordBytes: UInt64
    public let maxFileBytes: UInt64
    public let maxWaitSeconds: Int
    public let push: Bool
    public let resumableUpload: Bool?
    /// The address of the web client for this server, when its owner set one.
    public let web: String?
    /// What this server can do beyond the base protocol, such as `pairing-2`, `devices` and `enrol-invites`.
    /// Servers of draft 13 and earlier send none.
    public let features: [String]?

    public func supports(_ feature: String) -> Bool { features?.contains(feature) ?? false }
}

public struct SyncRecordEntry: Decodable, Equatable, Sendable {
    public let collection: String
    public let id: String
    public let position: UInt64

    public func recordID() throws(SyncError) -> SyncRecordID {
        guard let collection = RecordCollection(rawValue: collection), let id = Wire.readHexID(id) else {
            throw .invalidRecord
        }
        return try SyncRecordID(collection: collection, id: id)
    }
}

public struct SyncRemoteRecord: Decodable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let entry: SyncRecordEntry
    private let salt: String?
    private let ciphertext: String?

    private enum CodingKeys: String, CodingKey { case salt, ciphertext }

    public init(from decoder: any Decoder) throws {
        entry = try SyncRecordEntry(from: decoder)
        let values = try decoder.container(keyedBy: CodingKeys.self)
        salt = try? values.decode(String.self, forKey: .salt)
        ciphertext = try? values.decode(String.self, forKey: .ciphertext)
    }

    public func sealedRecord() throws(SyncError) -> SealedSyncRecord {
        guard let salt, let ciphertext, let writeSalt = Wire.readBase64URL(salt, count: Wire.keySize),
              let bytes = Wire.readBase64URL(ciphertext) else { throw .invalidRecord }
        return SealedSyncRecord(writeSalt: writeSalt, ciphertext: bytes)
    }

    public var description: String { "SyncRemoteRecord(position: \(entry.position))" }
    public var debugDescription: String { description }
}

public struct SyncChangePage: Decodable, Sendable {
    public let records: [SyncRemoteRecord]
    public let next: UInt64
    public let more: Bool
    public let inbox: Int
    public let libraries: UInt64

    public init(records: [SyncRemoteRecord], next: UInt64, more: Bool, inbox: Int = 0, libraries: UInt64 = 0) {
        self.records = records
        self.next = next
        self.more = more
        self.inbox = inbox
        self.libraries = libraries
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        records = try values.decode([SyncRemoteRecord].self, forKey: .records)
        next = try values.decode(UInt64.self, forKey: .next)
        more = try values.decode(Bool.self, forKey: .more)
        inbox = try values.decodeIfPresent(Int.self, forKey: .inbox) ?? 0
        libraries = try values.decodeIfPresent(UInt64.self, forKey: .libraries) ?? 0
        guard inbox >= 0 else {
            throw DecodingError.dataCorruptedError(forKey: .inbox, in: values, debugDescription: "Inbox count is negative.")
        }
    }

    private enum CodingKeys: String, CodingKey { case records, next, more, inbox, libraries }
}

public enum SyncInboxTokenKind: String, Codable, CaseIterable, Sendable {
    case webhook, agent, email

    public var label: String {
        switch self {
        case .webhook: "Webhook"
        case .agent: "Agent"
        case .email: "Email"
        }
    }
}

public struct SyncInboxToken: Decodable, Equatable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let kind: SyncInboxTokenKind
    public let created: Int64
    public let lastUsed: Int64?
}

public struct SyncCreatedInboxToken: Decodable, Equatable, Sendable {
    public let id: String
    public let token: String
}

public struct SyncIssuedInboxToken: Equatable, Sendable {
    public let id: String
    public let name: String
    public let kind: SyncInboxTokenKind
    public let token: String
    public let sendKey: String?

    public init(id: String, name: String, kind: SyncInboxTokenKind, token: String, sendKey: String?) {
        self.id = id
        self.name = name
        self.kind = kind
        self.token = token
        self.sendKey = sendKey
    }
}

public struct SyncInboxItem: Decodable, Sendable {
    public let id: String
    public let enc: String
    public let ciphertext: String
    public let receivedAt: Int64
    public let source: String?
    public let kind: String?
}

public struct SyncInboxPage: Decodable, Sendable {
    public let items: [SyncInboxItem]
    public let next: String
    public let more: Bool
}

public struct SyncRecordPage: Decodable, Sendable {
    public let records: [SyncRecordEntry]
    public let next: String
    public let more: Bool
}

public enum SyncHTTPError: Error, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case badRequest, unauthorized, forbidden, notFound, exists, inboxKeyChanged, inboxKeyDowngrade, rekeyRequired, tooLarge
    /// The account has used all the storage the server gives it.
    case quotaExceeded
    case invalidGrant, invalidDPoP, dpopNonce, oidcRequired, accountUnknown
    /// The account admits only devices that another device approved, and this device's key is not one of them.
    case deviceNotApproved
    /// The device to remove is the one that asked.
    case currentDevice
    /// The account is not at the key epoch the request is based on, or the request does not name exactly the
    /// approved devices. Read the device list again.
    case epochMismatch, devicesMismatch
    case conflict(current: SyncRemoteRecord?)
    case rateLimited(retryAfter: UInt64?)
    case rangeNotSatisfiable, internalServer, badGateway
    case unexpectedStatus(Int), redirect, invalidRequest, invalidResponse, network, unreachable, fileIO, cancelled

    public var description: String {
        switch self {
        case .badRequest: "badRequest"
        case .unauthorized: "unauthorized"
        case .forbidden: "forbidden"
        case .notFound: "notFound"
        case .exists: "exists"
        case .inboxKeyChanged: "inboxKeyChanged"
        case .inboxKeyDowngrade: "inboxKeyDowngrade"
        case .rekeyRequired: "rekeyRequired"
        case .tooLarge: "tooLarge"
        case .quotaExceeded: "quotaExceeded"
        case .invalidGrant: "invalidGrant"
        case .invalidDPoP: "invalidDPoP"
        case .dpopNonce: "dpopNonce"
        case .oidcRequired: "oidcRequired"
        case .accountUnknown: "accountUnknown"
        case .deviceNotApproved: "deviceNotApproved"
        case .currentDevice: "currentDevice"
        case .epochMismatch: "epochMismatch"
        case .devicesMismatch: "devicesMismatch"
        case .conflict: "conflict"
        case .rateLimited: "rateLimited"
        case .rangeNotSatisfiable: "rangeNotSatisfiable"
        case .internalServer: "internalServer"
        case .badGateway: "badGateway"
        case .unexpectedStatus(let status): "unexpectedStatus(\(status))"
        case .redirect: "redirect"
        case .invalidRequest: "invalidRequest"
        case .invalidResponse: "invalidResponse"
        case .network: "network"
        case .unreachable: "unreachable"
        case .fileIO: "fileIO"
        case .cancelled: "cancelled"
        }
    }

    public var debugDescription: String { description }
}

public enum SyncPairingKind: String, Encodable, Sendable { case request, response }

public enum SyncPushRequest: Sendable {
    case clip(handle: Data, payload: Data)
    case notice(handle: Data, payload: Data)
    case wake(handle: Data)
}

public enum SyncFileRange: Sendable {
    case bytes(ClosedRange<UInt64>)
    case from(UInt64)
    case suffix(UInt64)

    var header: String {
        switch self {
        case .bytes(let range): "bytes=\(range.lowerBound)-\(range.upperBound)"
        case .from(let offset): "bytes=\(offset)-"
        case .suffix(let length): "bytes=-\(length)"
        }
    }
}

public struct SyncServerClient: Sendable {
    public let address: SyncServerAddress
    private let transport: any SyncHTTPTransport
    private let sync: YankSync
    private let session: SyncCredentialSession
    private let requestHeaders: (any SyncRequestHeaderStore)?

    public init(address: SyncServerAddress, transport: any SyncHTTPTransport = URLSessionSyncTransport(),
                deviceKeys: any SyncDeviceKeyStore, grants: any SyncGrantStore, sync: YankSync,
                requestHeaders: (any SyncRequestHeaderStore)? = nil,
                clock: @escaping @Sendable () -> UInt64 = { UInt64(max(0, Date().timeIntervalSince1970)) }) {
        self.address = address
        self.transport = transport
        self.sync = sync
        self.requestHeaders = requestHeaders
        session = SyncCredentialSession(address: address, deviceKeys: deviceKeys, grants: grants, sync: sync,
                                        requestHeaders: requestHeaders, clock: clock)
    }

    public func rememberDeviceName(_ name: String) async {
        await session.rememberDeviceName(name)
    }

    public func deviceName() async -> String? {
        await session.deviceName()
    }

    /// The SHA-256 thumbprint of this device's connection key, which an existing device approves.
    public func deviceThumbprint() async throws(SyncHTTPError) -> Data {
        try await session.thumbprint()
    }

    public func signIn(_ account: AccountKeys, name: String) async throws(SyncHTTPError) -> SyncGrant {
        try await session.establish(account: account, name: name, transport: transport)
    }

    /// Signs in on an account whose key chain this device has just unwrapped with the recovery key.
    func signIn(recovering account: AccountKeys, recoveryAuthorityKey: Data, name: String)
        async throws(SyncHTTPError) -> SyncGrant {
        try await session.establish(account: account, name: name, recoveryAuthorityKey: recoveryAuthorityKey,
                                    transport: transport)
    }

    func revokeOwnGrant(accountID: Data) async {
        let work = Task { await self.sendRevocation(accountID: accountID) }
        await withTaskCancellationHandler {
            let limit = Task {
                try? await Task.sleep(for: .seconds(syncRevocationTimeout))
                work.cancel()
            }
            await work.value
            limit.cancel()
        } onCancel: {
            work.cancel()
        }
    }

    public func info() async throws(SyncHTTPError) -> SyncServerInfo {
        let info = try decode(SyncServerInfo.self, await send("GET", "/v1/info", expecting: [200]))
        guard info.maxWaitSeconds >= 0 else { throw .invalidResponse }
        return info
    }

    public func createAccount(_ account: AccountKeys, name: String, enrollmentToken: String) async throws(SyncHTTPError) {
        guard validDeviceName(name), account.accountID.count == Wire.idSize, account.authorityKey.count == Wire.keySize
        else { throw .invalidRequest }
        let publicKey: Data
        do { publicKey = try sync.crypto.x25519PublicKey(privateKey: account.authorityKey) }
        catch { throw .invalidRequest }
        guard publicKey.count == Wire.keySize else { throw .invalidRequest }
        let body = SyncForm.body([
            ("account", Wire.hex(account.accountID)),
            ("authority_key", Wire.base64URL(publicKey)),
            ("name", name)
        ])
        guard !enrollmentToken.isEmpty, enrollmentToken.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw .invalidRequest
        }
        let headers = ["Content-Type": SyncForm.contentType, "Yank-Enrol": enrollmentToken]
        let response = try await response(for: Call(method: "POST", path: "/v1/accounts", headers: headers, body: body,
                                                    account: nil, nonceRoute: true))
        try SyncHTTPStatus.reject(response, expecting: [200, 201])
        if response.status == 201 {
            _ = try await session.storeIssued(body: response.body, accountID: account.accountID, name: name, refresh: nil)
            return
        }
        _ = try await session.establish(account: account, name: name, transport: transport)
    }

    public func changes(_ account: AccountKeys, after: UInt64, limit: Int? = nil,
                        wait: Int = 0) async throws(SyncHTTPError) -> SyncChangePage {
        guard wait >= 0, limit.map({ $0 > 0 }) ?? true else { throw .invalidRequest }
        var query = [URLQueryItem(name: "after", value: String(after))]
        if let limit { query.append(URLQueryItem(name: "limit", value: String(limit))) }
        query.append(URLQueryItem(name: "wait", value: String(wait)))
        let body = try await send("GET", "/v1/changes", account: account, query: query,
                                  timeout: TimeInterval(wait) + 30, expecting: [200])
        return try decode(SyncChangePage.self, body)
    }

    public func listRecords(_ account: AccountKeys, after: String? = nil,
                            limit: Int? = nil) async throws(SyncHTTPError) -> SyncRecordPage {
        guard limit.map({ $0 > 0 }) ?? true else { throw .invalidRequest }
        var query: [URLQueryItem] = []
        if let after {
            guard Self.validCursor(after) else { throw .invalidRequest }
            query.append(URLQueryItem(name: "after", value: after))
        }
        if let limit { query.append(URLQueryItem(name: "limit", value: String(limit))) }
        return try decode(SyncRecordPage.self, await send("GET", "/v1/records", account: account,
                                                          query: query, expecting: [200]))
    }

    public func getRecord(_ account: AccountKeys, _ id: SyncRecordID) async throws(SyncHTTPError) -> SyncRemoteRecord {
        let path = try recordPath(id)
        let record = try decode(SyncRemoteRecord.self, await send("GET", path, account: account, expecting: [200]))
        guard record.entry.collection == id.collection.rawValue, record.entry.id == Wire.hex(id.id),
              record.entry.position > 0 else { throw .invalidResponse }
        return record
    }

    public func putRecord(_ account: AccountKeys, _ id: SyncRecordID, record: SealedSyncRecord,
                          basedOn position: UInt64?) async throws(SyncHTTPError) -> UInt64 {
        guard record.writeSalt.count == Wire.keySize, position != 0 else { throw .invalidRequest }
        var headers = ["Content-Type": "application/octet-stream", "Yank-Salt": Wire.base64URL(record.writeSalt)]
        if let position { headers["If-Match"] = tag(position) }
        else { headers["If-None-Match"] = "*" }
        let response = try decode(Position.self, await send("PUT", recordPath(id), account: account,
                                                             headers: headers, body: record.ciphertext, expecting: [200]))
        guard response.position > (position ?? 0) else { throw .invalidResponse }
        return response.position
    }

    public func putFile(_ account: AccountKeys, id: Data, from file: URL) async throws(SyncHTTPError) {
        let response = try await response(for: Call(method: "PUT", path: try filePath(id),
                                                    headers: ["Content-Type": "application/octet-stream"],
                                                    account: account, transfer: .upload(file)))
        try SyncHTTPStatus.reject(response, expecting: [200, 201])
    }

    func uploadFile(_ account: AccountKeys, descriptor: SyncFileDescriptor, from plaintext: URL, hashes: Data,
                    info: SyncServerInfo) async throws(SyncHTTPError) {
        let input: FileHandle
        do { input = try FileHandle(forReadingFrom: plaintext) }
        catch { throw .fileIO }
        try await uploadFile(account, descriptor: descriptor, info: info) { start, count throws(SyncError) in
            try sync.sealFileBatch(from: input, descriptor: descriptor, hashes: hashes, startingAt: start, maxChunks: count)
        }
    }

    func uploadFile(_ account: AccountKeys, descriptor: SyncFileDescriptor, bytes: Data,
                    info: SyncServerInfo) async throws(SyncHTTPError) {
        try await uploadFile(account, descriptor: descriptor, info: info) { start, count throws(SyncError) in
            try sync.sealFileBatch(bytes: bytes, descriptor: descriptor, startingAt: start, maxChunks: count)
        }
    }

    private func uploadFile(_ account: AccountKeys, descriptor: SyncFileDescriptor, info: SyncServerInfo,
                            sealBatch: (UInt64, UInt64) throws(SyncError) -> Data) async throws(SyncHTTPError) {
        guard let length = YankSync.sealedFileSize(length: descriptor.length), length <= info.maxFileBytes else {
            throw .tooLarge
        }
        let path = try filePath(descriptor.id) + "/upload"
        let registration = try encode(UploadLength(length: length))
        func resume() async throws(SyncHTTPError) -> UploadProgress {
            let response = try await sendRaw("POST", path, account: account,
                                             headers: ["Content-Type": "application/json"], body: registration)
            if response.status == 409 { throw .exists }
            try SyncHTTPStatus.reject(response, expecting: [200])
            let progress = try decode(UploadProgress.self, response.body)
            try progress.validate(length: length)
            return progress
        }

        var progress = try await resume()
        var retries = 0
        while !progress.done {
            guard !Task.isCancelled else { throw .cancelled }
            let bytes: Data
            do throws(SyncError) {
                bytes = try sealBatch(progress.chunk, UploadProgress.batchChunks)
            } catch .cancelled {
                throw .cancelled
            } catch { throw .fileIO }
            let end = progress.offset + UInt64(bytes.count)

            do throws(SyncHTTPError) {
                let response = try await sendRaw("PATCH", path, account: account,
                                                 headers: ["Content-Type": "application/octet-stream",
                                                           "Content-Length": String(bytes.count),
                                                           "Yank-Upload-Offset": String(progress.offset)], body: bytes)
                if response.status == 409 { throw SyncHTTPError.exists }
                try SyncHTTPStatus.reject(response, expecting: [end == length ? 201 : 200])
                let next = try decode(UploadProgress.self, response.body)
                try next.validate(length: length)
                guard next.offset == end else { throw SyncHTTPError.invalidResponse }
                progress = next
                retries = 0
            } catch {
                switch error {
                case .network, .unreachable, .exists, .internalServer, .badGateway, .invalidResponse:
                    guard retries < UploadProgress.retryLimit else { throw error }
                    retries += 1
                    progress = try await resume()
                default:
                    throw error
                }
            }
        }
    }

    func deleteFileUpload(_ account: AccountKeys, id: Data) async throws(SyncHTTPError) {
        _ = try await send("DELETE", filePath(id) + "/upload", account: account, expecting: [204])
    }

    private struct UploadLength: Encodable {
        let length: UInt64
    }

    private struct UploadProgress: Decodable {
        static let versionBytes: UInt64 = 1
        static let sealedChunkBytes = UInt64(YankSync.fileChunkSize + Wire.tagSize)
        static let maxPatchBytes: UInt64 = 4 << 20
        static let batchChunks = (maxPatchBytes - versionBytes) / sealedChunkBytes
        static let retryLimit = 2

        let offset: UInt64
        let done: Bool

        var chunk: UInt64 { offset == 0 ? 0 : (offset - Self.versionBytes) / Self.sealedChunkBytes }

        func validate(length: UInt64) throws(SyncHTTPError) {
            guard offset <= length, done == (offset == length),
                  done || offset == 0 ||
                    (offset > Self.versionBytes && (offset - Self.versionBytes).isMultiple(of: Self.sealedChunkBytes))
            else { throw .invalidResponse }
        }
    }

    public func getFile(_ account: AccountKeys, id: Data, to file: URL,
                        range: SyncFileRange? = nil) async throws(SyncHTTPError) {
        let headers = range.map { ["Range": $0.header] } ?? [:]
        let response = try await response(for: Call(method: "GET", path: try filePath(id), headers: headers,
                                                    account: account, transfer: .download(file)))
        try SyncHTTPStatus.reject(response, expecting: [range == nil ? 200 : 206])
    }

    public func deleteFile(_ account: AccountKeys, id: Data) async throws(SyncHTTPError) {
        _ = try await send("DELETE", filePath(id), account: account, expecting: [204])
    }

    public func postPairing(_ kind: SyncPairingKind, id: Data, message: Data) async throws(SyncHTTPError) {
        let body = try encode(PairingPost(id: pairingID(id), message: Wire.base64URL(message)))
        _ = try await send("POST", "/v1/pairing/\(kind.rawValue)", body: body, expecting: [204])
    }

    public func fetchPairing(_ kind: SyncPairingKind, id: Data) async throws(SyncHTTPError) -> [Data] {
        let body = try encode(PairingFetch(id: pairingID(id), kind: kind))
        let result = try decode(Messages.self, await send("POST", "/v1/pairing/fetch", body: body, expecting: [200]))
        return try result.messages.map { message throws(SyncHTTPError) in
            guard let bytes = Wire.readBase64URL(message) else { throw .invalidResponse }
            return bytes
        }
    }

    public func push(_ account: AccountKeys, _ push: SyncPushRequest) async throws(SyncHTTPError) {
        let value: Push
        switch push {
        case .clip(let handle, let payload):
            guard handle.count == Wire.keySize, !payload.isEmpty, payload.count <= 2048 else { throw .invalidRequest }
            value = Push(handle: Wire.base64URL(handle), kind: "clip", payload: Wire.base64URL(payload))
        case .notice(let handle, let payload):
            guard handle.count == Wire.keySize, !payload.isEmpty, payload.count <= YankSync.pushPayloadLimit
            else { throw .invalidRequest }
            value = Push(handle: Wire.base64URL(handle), kind: "notice", payload: Wire.base64URL(payload))
        case .wake(let handle):
            guard handle.count == Wire.keySize else { throw .invalidRequest }
            value = Push(handle: Wire.base64URL(handle), kind: "wake", payload: nil)
        }
        _ = try await send("POST", "/v1/push", account: account, body: encode(value), expecting: [202])
    }

    public func putInboxKey(_ account: AccountKeys, record: Data) async throws(SyncHTTPError) {
        guard (try? InboxKeyRecord.parse(record)) != nil else { throw .invalidRequest }
        _ = try await send("PUT", "/v1/inbox/key", account: account,
                           body: encode(InboxKeyBody(record: Wire.base64URL(record))), expecting: [204])
    }

    public func inbox(_ account: AccountKeys, after: String? = nil) async throws(SyncHTTPError) -> SyncInboxPage {
        var query: [URLQueryItem] = []
        if let after {
            guard Wire.readHexID(after) != nil else { throw .invalidRequest }
            query.append(URLQueryItem(name: "after", value: after))
        }
        let page = try decode(SyncInboxPage.self, await send("GET", "/v1/inbox", account: account,
                                                             query: query, expecting: [200]))
        try validate(page, after: after)
        return page
    }

    public func deleteInboxItem(_ account: AccountKeys, id: String) async throws(SyncHTTPError) {
        guard Wire.readHexID(id) != nil else { throw .invalidRequest }
        do { _ = try await send("DELETE", "/v1/inbox/" + id, account: account, expecting: [204]) }
        catch .notFound {} catch { throw error }
    }

    public func listInboxTokens(_ account: AccountKeys) async throws(SyncHTTPError) -> [SyncInboxToken] {
        try decode(InboxTokenList.self, await send("GET", "/v1/inbox/tokens", account: account, expecting: [200])).tokens
    }

    public func createInboxToken(_ account: AccountKeys, name: String,
                                 kind: SyncInboxTokenKind) async throws(SyncHTTPError) -> SyncCreatedInboxToken {
        let body = try encode(InboxTokenCreate(name: name, kind: kind.rawValue))
        return try decode(SyncCreatedInboxToken.self, await send("POST", "/v1/inbox/tokens", account: account,
                                                                 body: body, expecting: [201]))
    }

    public func deleteInboxToken(_ account: AccountKeys, id: String) async throws(SyncHTTPError) {
        guard Wire.readHexID(id) != nil else { throw .invalidRequest }
        do { _ = try await send("DELETE", "/v1/inbox/tokens/" + id, account: account, expecting: [204]) }
        catch .notFound {} catch { throw error }
    }

    public func createShare(_ account: AccountKeys, id: Data, ciphertext: Data, expiresAt: UInt64,
                            oneView: Bool) async throws(SyncHTTPError) -> Data {
        guard id.count == Wire.idSize, !ciphertext.isEmpty, expiresAt > 0 else { throw .invalidRequest }
        let body = try encode(ShareBody(id: Wire.hex(id), ciphertext: Wire.base64URL(ciphertext),
                                        expiresAt: expiresAt, oneView: oneView))
        let created = try decode(CreatedID.self, await send("POST", "/v1/shares", account: account,
                                                            body: body, expecting: [201]))
        guard let bytes = Wire.readHexID(created.id), bytes == id else { throw .invalidResponse }
        return bytes
    }

    public func deleteShare(_ account: AccountKeys, id: Data) async throws(SyncHTTPError) {
        guard id.count == Wire.idSize else { throw .invalidRequest }
        do { _ = try await send("DELETE", "/v1/shares/" + Wire.hex(id), account: account, expecting: [204]) }
        catch .notFound {} catch { throw error }
    }
}

private extension SyncServerClient {
    struct Position: Decodable { let position: UInt64 }
    struct InboxKeyBody: Encodable { let record: String }
    struct InboxTokenList: Decodable { let tokens: [SyncInboxToken] }
    struct InboxTokenCreate: Encodable { let name: String; let kind: String }
    struct ShareBody: Encodable { let id: String; let ciphertext: String; let expiresAt: UInt64; let oneView: Bool }
    struct CreatedID: Decodable { let id: String }
    struct PairingPost: Encodable { let id: String; let message: String }
    struct PairingFetch: Encodable { let id: String; let kind: SyncPairingKind }
    struct Messages: Decodable { let messages: [String] }
    struct Push: Encodable { let handle: String; let kind: String; let payload: String? }
}

internal extension SyncServerClient {
    func send(_ method: String, _ path: String, account: AccountKeys? = nil, headers: [String: String] = [:],
              query: [URLQueryItem] = [], body: Data? = nil, timeout: TimeInterval = 60,
              expecting: Set<Int>) async throws(SyncHTTPError) -> Data {
        let response = try await response(for: Call(method: method, path: path, query: query, headers: headers,
                                                    body: body, timeout: timeout, account: account))
        try SyncHTTPStatus.reject(response, expecting: expecting)
        return response.body
    }

    func sendRaw(_ method: String, _ path: String, account: AccountKeys? = nil, headers: [String: String] = [:],
                 query: [URLQueryItem] = [], body: Data? = nil, timeout: TimeInterval = 60) async throws(SyncHTTPError) -> SyncHTTPResponse {
        try await response(for: Call(method: method, path: path, query: query, headers: headers, body: body,
                                     timeout: timeout, account: account))
    }

    func decodeValue<Value: Decodable>(_ type: Value.Type, _ data: Data) throws(SyncHTTPError) -> Value {
        try decode(type, data)
    }

    func encodeValue(_ value: some Encodable) throws(SyncHTTPError) -> Data {
        try encode(value)
    }

    func checkResponse(_ response: SyncHTTPResponse, expecting: Set<Int>) throws(SyncHTTPError) {
        try SyncHTTPStatus.reject(response, expecting: expecting)
    }

    func positionTag(_ position: UInt64) -> String { tag(position) }
}

private extension SyncServerClient {
    struct Call: Sendable {
        var method: String
        var path: String
        var query: [URLQueryItem] = []
        var headers: [String: String] = [:]
        var body: Data?
        var timeout: TimeInterval = 60
        var account: AccountKeys?
        var nonceRoute = false
        var transfer: SyncTransfer?
    }

    func response(for call: Call) async throws(SyncHTTPError) -> SyncHTTPResponse {
        let token = try await accessToken(call.account, replacing: nil)
        var result = try await exchange(call, token: token)
        if let account = call.account, let token, result.status == 401, syncErrorCode(result.body) != "invalid_dpop_proof" {
            result = try await exchange(call, token: try await accessToken(account, replacing: token))
        }
        return result
    }

    func accessToken(_ account: AccountKeys?, replacing failedToken: String?) async throws(SyncHTTPError) -> String? {
        guard let account else { return nil }
        return try await session.accessToken(for: account, replacing: failedToken, transport: transport)
    }

    func sendRevocation(accountID: Data) async {
        do {
            guard accountID.count == Wire.idSize else { return }
            guard let issued = try await session.accessTokenForRevocation(accountID: accountID, transport: transport) else { return }
            guard Wire.readHexID(issued.grantID) != nil, Task.isCancelled == false else { return }
            _ = try await exchange(
                Call(method: "DELETE", path: "/v1/grants/" + issued.grantID, timeout: syncRevocationTimeout),
                token: issued.token
            )
        } catch {
            return
        }
    }

    func exchange(_ call: Call, token: String?) async throws(SyncHTTPError) -> SyncHTTPResponse {
        try await syncExchange(address: address, transport: transport, method: call.method, path: call.path,
                               query: call.query, headers: call.headers, body: call.body, timeout: call.timeout,
                               token: token, nonceRoute: call.nonceRoute, transfer: call.transfer, requestHeaders: requestHeaders,
                               proof: { () async throws(SyncHTTPError) -> String in
                                   try await self.session.proof(method: call.method, path: call.path, token: token,
                                                                nonceRoute: call.nonceRoute)
                               },
                               observe: { await self.session.observe($0) })
    }
}

enum SyncHTTPStatus {
    static func reject(_ response: SyncHTTPResponse, expecting: Set<Int>) throws(SyncHTTPError) {
        if expecting.contains(response.status) { return }
        if (300..<400).contains(response.status) { throw .redirect }
        let code = syncErrorCode(response.body)
        switch (response.status, code) {
        case (400, "bad-request"): throw .badRequest
        case (400, "invalid_grant"): throw .invalidGrant
        case (400, "invalid_dpop_proof"), (401, "invalid_dpop_proof"): throw .invalidDPoP
        case (400, "use_dpop_nonce"): throw .dpopNonce
        case (401, "oidc-required"): throw .oidcRequired
        case (401, _): throw .unauthorized
        case (403, "forbidden"): throw .forbidden
        case (403, "device-not-approved"): throw .deviceNotApproved
        case (404, "not-found"): throw .notFound
        case (409, "exists"): throw .exists
        case (409, "current-device"): throw .currentDevice
        case (409, "epoch-mismatch"): throw .epochMismatch
        case (409, "devices-mismatch"): throw .devicesMismatch
        case (409, "inbox-key-changed"): throw .inboxKeyChanged
        case (409, "inbox-key-downgrade"): throw .inboxKeyDowngrade
        case (409, "rekey-required"): throw .rekeyRequired
        case (412, "conflict"):
            throw .conflict(current: try decode(ConflictBody.self, response.body).record)
        case (413, "too-large"), (413, "file-too-large"): throw .tooLarge
        case (413, "quota-exceeded"): throw .quotaExceeded
        case (416, "bad-request"): throw .rangeNotSatisfiable
        case (429, _): throw .rateLimited(retryAfter: response.header("Retry-After").flatMap(UInt64.init))
        case (500, "internal"): throw .internalServer
        case (502, "bad-gateway"): throw .badGateway
        default: throw .unexpectedStatus(response.status)
        }
    }

    private struct ConflictBody: Decodable {
        let record: SyncRemoteRecord?
        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            guard values.contains(.record) else { throw SyncHTTPError.invalidResponse }
            record = try values.decodeIfPresent(SyncRemoteRecord.self, forKey: .record)
        }
        private enum CodingKeys: String, CodingKey { case record }
    }

    private static func decode<Value: Decodable>(_ type: Value.Type, _ data: Data) throws(SyncHTTPError) -> Value {
        do { return try JSONDecoder().decode(type, from: data) }
        catch let error as SyncHTTPError { throw error }
        catch { throw .invalidResponse }
    }
}

private extension SyncServerClient {

    func recordPath(_ id: SyncRecordID) throws(SyncHTTPError) -> String {
        guard id.id.count == Wire.idSize else { throw .invalidRequest }
        return "/v1/records/" + id.path
    }

    func filePath(_ id: Data) throws(SyncHTTPError) -> String {
        guard id.count == Wire.idSize else { throw .invalidRequest }
        return "/v1/files/" + Wire.hex(id)
    }

    func pairingID(_ id: Data) throws(SyncHTTPError) -> String {
        guard id.count == Wire.idSize else { throw .invalidRequest }
        return Wire.hex(id)
    }

    func validate(_ page: SyncInboxPage, after: String?) throws(SyncHTTPError) {
        var previous = after ?? ""
        for item in page.items {
            let validAttribution: Bool
            switch (item.source, item.kind) {
            case let (source?, kind?):
                validAttribution = YankSync.validInboxName(source)
                    && (kind == "webhook" || kind == "agent" || kind == "email")
            case (nil, nil):
                validAttribution = true
            default:
                validAttribution = false
            }
            guard item.id > previous, Wire.readHexID(item.id) != nil,
                  let encapsulated = Wire.readBase64URL(item.enc),
                  encapsulated.count == Wire.keySize || encapsulated.count == PostQuantum.xwingEncapsulatedSize,
                  let ciphertext = Wire.readBase64URL(item.ciphertext), !ciphertext.isEmpty,
                  item.receivedAt >= 0,
                  validAttribution else { throw .invalidResponse }
            previous = item.id
        }
        if page.more {
            guard let last = page.items.last?.id, page.next == last, page.next != after else { throw .invalidResponse }
        }
    }

    static func validCursor(_ cursor: String) -> Bool {
        if cursor.isEmpty { return true }
        let parts = cursor.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, let collection = parts.first, let id = parts.last else { return false }
        return (1...32).contains(collection.utf8.count)
            && collection.utf8.allSatisfy { (97...122).contains($0) || $0 == 45 }
            && Wire.readHexID(String(id)) != nil
    }

    func tag(_ position: UInt64) -> String { "\"\(position)\"" }

    func decode<Value: Decodable>(_ type: Value.Type, _ data: Data) throws(SyncHTTPError) -> Value {
        do { return try JSONDecoder().decode(type, from: data) }
        catch { throw .invalidResponse }
    }

    func encode(_ value: some Encodable) throws(SyncHTTPError) -> Data {
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            return try encoder.encode(value)
        } catch { throw .invalidRequest }
    }
}

extension Wire {
    static func readHexID(_ text: String) -> Data? {
        guard text.utf8.count == idSize * 2,
              text.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        var bytes = Data()
        var iterator = text.utf8.makeIterator()
        while let high = iterator.next(), let low = iterator.next() {
            let first = high < 97 ? high - 48 : high - 87
            let second = low < 97 ? low - 48 : low - 87
            bytes.append(first << 4 | second)
        }
        return bytes
    }
}
