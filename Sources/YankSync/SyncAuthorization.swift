// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

private let refreshWindow: UInt64 = 30
let syncRevocationTimeout: TimeInterval = 5
private let authorityGrantType = "urn:yank:params:oauth:grant-type:authority"
private let refreshGrantType = "refresh_token"
private let appKind = "app"

enum SyncTransfer: Sendable {
    case upload(URL)
    case download(URL)
}

func syncErrorCode(_ body: Data) -> String? {
    struct Failure: Decodable { let error: String }
    return (try? JSONDecoder().decode(Failure.self, from: body))?.error
}

func syncExchange(address: SyncServerAddress, transport: any SyncHTTPTransport, method: String, path: String,
                  query: [URLQueryItem] = [], headers: [String: String] = [:], body: Data? = nil,
                  timeout: TimeInterval = 60, token: String?, nonceRoute: Bool, transfer: SyncTransfer? = nil,
                  requestHeaders: (any SyncRequestHeaderStore)? = nil,
                  proof: @Sendable () async throws(SyncHTTPError) -> String,
                  observe: @Sendable (SyncHTTPResponse) async -> Void) async throws(SyncHTTPError) -> SyncHTTPResponse {
    let first = try await syncOnce(address: address, transport: transport, method: method, path: path, query: query,
                                   headers: headers, body: body, timeout: timeout, token: token, nonceRoute: nonceRoute,
                                   transfer: transfer, requestHeaders: requestHeaders, proof: proof)
    if nonceRoute { await observe(first) }
    guard nonceRoute, first.status == 400, syncErrorCode(first.body) == "use_dpop_nonce" else { return first }
    let second = try await syncOnce(address: address, transport: transport, method: method, path: path, query: query,
                                    headers: headers, body: body, timeout: timeout, token: token, nonceRoute: nonceRoute,
                                    transfer: transfer, requestHeaders: requestHeaders, proof: proof)
    await observe(second)
    return second
}

private func syncOnce(address: SyncServerAddress, transport: any SyncHTTPTransport, method: String, path: String,
                      query: [URLQueryItem], headers: [String: String], body: Data?, timeout: TimeInterval,
                      token: String?, nonceRoute: Bool, transfer: SyncTransfer?,
                      requestHeaders: (any SyncRequestHeaderStore)?,
                      proof: @Sendable () async throws(SyncHTTPError) -> String) async throws(SyncHTTPError) -> SyncHTTPResponse {
    guard var components = URLComponents(string: address.text) else { throw .invalidRequest }
    components.path = path
    if !query.isEmpty { components.queryItems = query }
    guard let url = components.url else { throw .invalidRequest }
    var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
    request.httpMethod = method
    for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
    if token != nil || nonceRoute {
        request.setValue(try await proof(), forHTTPHeaderField: "DPoP")
    }
    if let token {
        guard token.utf8.allSatisfy({ (0x21...0x7e).contains($0) }) else { throw .invalidRequest }
        request.setValue("DPoP \(token)", forHTTPHeaderField: "Authorization")
    }
    if let body {
        if request.value(forHTTPHeaderField: "Content-Type") == nil {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        request.httpBody = body
    }
    if let requestHeaders {
        let custom: [SyncRequestHeader]
        do { custom = try await requestHeaders.load(for: address) }
        catch { throw .fileIO }
        for header in custom where headers.keys.allSatisfy({ $0.caseInsensitiveCompare(header.name) != .orderedSame }) {
            request.addValue(header.value, forHTTPHeaderField: header.name)
        }
    }
    let response: SyncHTTPResponse
    switch transfer {
    case .upload(let file): response = try await transport.upload(request, from: file)
    case .download(let file): response = try await transport.download(request, to: file)
    case nil: response = try await transport.send(request)
    }
    try rejectGatewayResponse(response, nonceRoute: nonceRoute)
    return response
}

private func rejectGatewayResponse(_ response: SyncHTTPResponse, nonceRoute: Bool) throws(SyncHTTPError) {
    let utf8BOM: [UInt8] = [0xef, 0xbb, 0xbf]
    let body = response.body.starts(with: utf8BOM) ? response.body.dropFirst(utf8BOM.count) : response.body[...]
    let first = body.first { !(9...13).contains($0) && $0 != 32 }
    if response.isHTML || first == UInt8(ascii: "<") || (300..<400).contains(response.status) { throw .unreachable }
    guard response.status == 401 || response.status == 403 else { return }
    guard response.mediaType == "application/json",
          !nonceRoute || response.header("DPoP-Nonce") != nil else { throw .unreachable }
    switch (response.status, syncErrorCode(response.body)) {
    case (401, "unauthorized"), (401, "invalid_dpop_proof"), (401, "oidc-required"), (403, "forbidden"):
        return
    default:
        throw .unreachable
    }
}

actor SyncCredentialSession {
    private let address: SyncServerAddress
    private let deviceKeys: any SyncDeviceKeyStore
    private let grants: any SyncGrantStore
    private let sync: YankSync
    private let requestHeaders: (any SyncRequestHeaderStore)?
    private let clock: @Sendable () -> UInt64
    private var deviceKey: (any SyncDeviceKey)?
    private var deviceKeyReplaced = false
    private var nonce: String?
    private var rememberedName: String?
    private var inflight: [Data: (id: UUID, task: Task<SyncGrant, any Error>)] = [:]

    init(address: SyncServerAddress, deviceKeys: any SyncDeviceKeyStore, grants: any SyncGrantStore, sync: YankSync,
         requestHeaders: (any SyncRequestHeaderStore)? = nil,
         clock: @escaping @Sendable () -> UInt64) {
        self.address = address
        self.deviceKeys = deviceKeys
        self.grants = grants
        self.sync = sync
        self.requestHeaders = requestHeaders
        self.clock = clock
    }

    func rememberDeviceName(_ name: String) {
        guard validDeviceName(name) else { return }
        rememberedName = name
    }

    func deviceName() -> String? { rememberedName }

    func accessTokenForRevocation(accountID: Data, transport: any SyncHTTPTransport) async throws(SyncHTTPError) -> (token: String, grantID: String)? {
        _ = try await key()
        if deviceKeyReplaced { return nil }
        guard let grant = try await load(accountID) else { return nil }
        if let recorded = grant.server, recorded != address.text { return nil }
        if !due(grant) { return (grant.accessToken, grant.grantID) }
        let refreshed = try await refresh(grant, transport: transport, timeout: syncRevocationTimeout)
        return (refreshed.accessToken, refreshed.grantID)
    }

    func observe(_ response: SyncHTTPResponse) {
        if let value = response.header("DPoP-Nonce"), Wire.readBase64URL(value, count: Wire.keySize) != nil {
            nonce = value
        }
    }

    func proof(method: String, path: String, token: String?, nonceRoute: Bool) async throws(SyncHTTPError) -> String {
        let signingKey = try await key()
        let jti: Data
        do { jti = try sync.crypto.randomBytes(count: 16) }
        catch { throw Self.http(error) }
        let claim = nonceRoute ? nonce : nil
        do {
            return try SyncDPoP.proof(key: signingKey, sync: sync, method: method, htu: address.text + path,
                                      iat: clock(), jti: jti, accessToken: token, nonce: claim)
        } catch {
            throw Self.http(error)
        }
    }

    private func key() async throws(SyncHTTPError) -> any SyncDeviceKey {
        if let deviceKey { return deviceKey }
        do {
            let loaded = try await deviceKeys.loadOrCreate(for: address)
            if loaded.replaced { deviceKeyReplaced = true }
            deviceKey = loaded.key
            return loaded.key
        } catch {
            throw Self.http(error)
        }
    }

    func accessToken(for account: AccountKeys, replacing failedToken: String?, transport: any SyncHTTPTransport) async throws(SyncHTTPError) -> String {
        if !deviceKeyReplaced, let existing = inflight[account.accountID] {
            let grant = try await wait(existing.task)
            if !deviceKeyReplaced, grant.accessToken != failedToken, !due(grant) { return grant.accessToken }
        }
        _ = try await key()
        if !deviceKeyReplaced, let grant = try await load(account.accountID), grant.accessToken != failedToken, !due(grant) {
            return grant.accessToken
        }
        let grant = try await singleFlight(account.accountID) {
            try await self.renew(account, replacing: failedToken, transport: transport)
        }
        return grant.accessToken
    }

    /// `recoveryAuthorityKey` signs in with the recovery key's authority key instead of the account's.
    func establish(account: AccountKeys, name: String, recoveryAuthorityKey: Data? = nil,
                   transport: any SyncHTTPTransport) async throws(SyncHTTPError) -> SyncGrant {
        guard validDeviceName(name) else { throw .invalidRequest }
        rememberDeviceName(name)
        return try await singleFlight(account.accountID) {
            try await self.performSignIn(account, name: name, recoveryAuthorityKey: recoveryAuthorityKey,
                                         transport: transport)
        }
    }

    func storeIssued(body: Data, accountID: Data, name: String, refresh: String?) async throws(SyncHTTPError) -> SyncGrant {
        let grant = try issued(body, accountID: accountID, name: name, refresh: refresh)
        try await save(grant)
        return grant
    }

    private func renew(_ account: AccountKeys, replacing failedToken: String?, transport: any SyncHTTPTransport) async throws(SyncHTTPError) -> SyncGrant {
        _ = try await key()
        if deviceKeyReplaced {
            let existing = try await load(account.accountID)
            let storedName = existing?.name
            do { try await grants.delete(forServer: address.text) }
            catch { throw Self.http(error) }
            deviceKeyReplaced = false
            let name = storedName.flatMap { validDeviceName($0) ? $0 : nil } ?? rememberedName
            guard let name, validDeviceName(name) else { throw SyncHTTPError.invalidRequest }
            return try await signInOrUnknown(account, name: name, transport: transport)
        }
        if let grant = try await load(account.accountID) {
            if grant.accessToken != failedToken, !due(grant) { return grant }
            do { return try await refresh(grant, transport: transport) }
            catch SyncHTTPError.invalidGrant {
                try await delete(account.accountID)
                guard validDeviceName(grant.name) else { throw SyncHTTPError.invalidRequest }
                return try await signInOrUnknown(account, name: grant.name, transport: transport)
            } catch { throw error }
        }
        guard let name = rememberedName, validDeviceName(name) else { throw SyncHTTPError.invalidRequest }
        return try await signInOrUnknown(account, name: name, transport: transport)
    }

    private func signInOrUnknown(_ account: AccountKeys, name: String, transport: any SyncHTTPTransport) async throws(SyncHTTPError) -> SyncGrant {
        do { return try await performSignIn(account, name: name, transport: transport) }
        catch SyncHTTPError.invalidGrant {
            do { return try await performSignIn(account, name: name, transport: transport) }
            catch SyncHTTPError.invalidGrant { throw SyncHTTPError.accountUnknown } catch { throw error }
        } catch { throw error }
    }

    private func refresh(_ grant: SyncGrant, transport: any SyncHTTPTransport, timeout: TimeInterval = 60) async throws(SyncHTTPError) -> SyncGrant {
        let body = SyncForm.body([
            ("grant_type", refreshGrantType),
            ("refresh_token", grant.refreshToken)
        ])
        let response = try await post("/v1/oauth/token", body: body, token: nil, transport: transport, timeout: timeout)
        try SyncHTTPStatus.reject(response, expecting: [200])
        let issued = try issued(response.body, accountID: grant.accountID, name: grant.name, refresh: grant.refreshToken)
        try await save(issued)
        return issued
    }

    private func performSignIn(_ account: AccountKeys, name: String, recoveryAuthorityKey: Data? = nil,
                               transport: any SyncHTTPTransport) async throws(SyncHTTPError) -> SyncGrant {
        guard validDeviceName(name) else { throw SyncHTTPError.invalidRequest }
        rememberedName = name
        let challengeBody = SyncForm.body([("account", Wire.hex(account.accountID))])
        let challenge = try await post("/v1/oauth/challenge", body: challengeBody, token: nil, transport: transport)
        try SyncHTTPStatus.reject(challenge, expecting: [200])
        let parsed = try decode(ChallengeResponse.self, challenge.body)
        guard let challengeID = Wire.readBase64URL(parsed.challengeId, count: Wire.idSize),
              let serverKey = Wire.readBase64URL(parsed.serverKey, count: Wire.keySize),
              parsed.expiresAt >= 0 else { throw SyncHTTPError.invalidResponse }
        let thumbprint = try await thumbprint()
        let proofBytes = try await authorityProof(authorityKey: recoveryAuthorityKey ?? account.authorityKey,
                                                  accountID: account.accountID, serverKey: serverKey,
                                                  challengeID: challengeID, thumbprint: thumbprint)
        var fields = [
            ("grant_type", authorityGrantType),
            ("challenge_id", Wire.base64URL(challengeID)),
            ("proof", Wire.base64URL(proofBytes)),
            ("name", name),
            ("kind", appKind)
        ]
        if recoveryAuthorityKey != nil { fields.append(("recovery", "1")) }
        let tokenBody = SyncForm.body(fields)
        let token = try await post("/v1/oauth/token", body: tokenBody, token: nil, transport: transport)
        try SyncHTTPStatus.reject(token, expecting: [200])
        let issued = try issued(token.body, accountID: account.accountID, name: name, refresh: nil)
        try await save(issued)
        return issued
    }

    private func post(_ path: String, body: Data, token: String?, transport: any SyncHTTPTransport,
                      timeout: TimeInterval = 60) async throws(SyncHTTPError) -> SyncHTTPResponse {
        try await syncExchange(address: address, transport: transport, method: "POST", path: path,
                               headers: ["Content-Type": SyncForm.contentType], body: body, timeout: timeout,
                               token: token, nonceRoute: true, requestHeaders: requestHeaders,
                               proof: { () async throws(SyncHTTPError) -> String in
                                   try await self.proof(method: "POST", path: path, token: token, nonceRoute: true)
                               },
                               observe: { await self.observe($0) })
    }

    func thumbprint() async throws(SyncHTTPError) -> Data {
        let signingKey = try await key()
        do { return try sync.crypto.sha256(Data(SyncDPoP.jwkJSON(x: signingKey.x, y: signingKey.y).utf8)) }
        catch { throw Self.http(error) }
    }

    private func authorityProof(authorityKey: Data, accountID: Data, serverKey: Data, challengeID: Data,
                                thumbprint: Data) async throws(SyncHTTPError) -> Data {
        do {
            return try sync.authorityProof(authorityKey: authorityKey, serverPublicKey: serverKey,
                                           accountID: accountID, challengeID: challengeID, thumbprint: thumbprint,
                                           serverAddress: address.bytes)
        } catch {
            throw Self.http(error)
        }
    }

    private func issued(_ body: Data, accountID: Data, name: String, refresh existing: String?) throws(SyncHTTPError) -> SyncGrant {
        guard validDeviceName(name), accountID.count == Wire.idSize else { throw SyncHTTPError.invalidResponse }
        let parsed = try decode(IssuedToken.self, body)
        guard parsed.tokenType == "DPoP", (1...86_400).contains(parsed.expiresIn),
              Wire.readBase64URL(parsed.accessToken, count: Wire.keySize) != nil,
              let grantID = Wire.readHexID(parsed.grantID), Wire.hex(grantID) == parsed.grantID else {
            throw SyncHTTPError.invalidResponse
        }
        let refresh = parsed.refreshToken ?? existing
        guard let refresh, Wire.readBase64URL(refresh, count: Wire.keySize) != nil else { throw SyncHTTPError.invalidResponse }
        let (expiresAt, overflow) = clock().addingReportingOverflow(UInt64(parsed.expiresIn))
        guard !overflow else { throw SyncHTTPError.invalidResponse }
        return SyncGrant(accountID: accountID, accessToken: parsed.accessToken, expiresAt: expiresAt,
                         refreshToken: refresh, grantID: parsed.grantID, name: name, server: address.text)
    }

    private func due(_ grant: SyncGrant) -> Bool {
        let (limit, overflow) = clock().addingReportingOverflow(refreshWindow)
        if overflow { return true }
        return grant.expiresAt <= limit
    }

    private func load(_ accountID: Data) async throws(SyncHTTPError) -> SyncGrant? {
        do { return try await grants.load(for: accountID) }
        catch SyncError.invalidPayload {
            try await delete(accountID)
            return nil
        } catch {
            throw Self.http(error)
        }
    }

    private func save(_ grant: SyncGrant) async throws(SyncHTTPError) {
        do { try await grants.save(grant) }
        catch { throw Self.http(error) }
    }

    private func delete(_ accountID: Data) async throws(SyncHTTPError) {
        do { try await grants.delete(for: accountID) }
        catch { throw Self.http(error) }
    }

    private func singleFlight(_ accountID: Data, _ operation: @escaping @Sendable () async throws -> SyncGrant)
        async throws(SyncHTTPError) -> SyncGrant {
        if let existing = inflight[accountID] { return try await wait(existing.task) }
        let id = UUID()
        let task = Task.detached {
            let result: Result<SyncGrant, any Error>
            do { result = .success(try await operation()) }
            catch { result = .failure(error) }
            await self.clear(accountID, id)
            return try result.get()
        }
        inflight[accountID] = (id, task)
        return try await wait(task)
    }

    private func clear(_ accountID: Data, _ id: UUID) {
        if inflight[accountID]?.id == id { inflight[accountID] = nil }
    }

    private func wait(_ task: Task<SyncGrant, any Error>) async throws(SyncHTTPError) -> SyncGrant {
        let gate = GrantWait()
        do {
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<SyncGrant, any Error>) in
                    gate.attach(continuation)
                    Task {
                        do { gate.resume(with: .success(try await task.value)) }
                        catch { gate.resume(with: .failure(error)) }
                    }
                }
            } onCancel: {
                gate.resume(with: .failure(CancellationError()))
            }
        } catch {
            throw Self.http(error)
        }
    }

    private static func http(_ error: any Error) -> SyncHTTPError {
        switch error {
        case let typed as SyncHTTPError: typed
        case let typed as SyncError:
            switch typed {
            case .cancelled: .cancelled
            case .inputOutput: .fileIO
            default: .invalidRequest
            }
        case is CancellationError: .cancelled
        default: .invalidResponse
        }
    }

    private func decode<Value: Decodable>(_ type: Value.Type, _ data: Data) throws(SyncHTTPError) -> Value {
        do { return try JSONDecoder().decode(type, from: data) }
        catch { throw .invalidResponse }
    }
}

private final class GrantWait: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<SyncGrant, any Error>?
    private var result: Result<SyncGrant, any Error>?

    func attach(_ continuation: CheckedContinuation<SyncGrant, any Error>) {
        lock.lock()
        if let result {
            lock.unlock()
            continuation.resume(with: result)
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    func resume(with result: Result<SyncGrant, any Error>) {
        lock.lock()
        if self.result != nil {
            lock.unlock()
            return
        }
        self.result = result
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(with: result)
    }
}

private struct ChallengeResponse: Decodable {
    let challengeId: String
    let serverKey: String
    let expiresAt: Int64
}

private struct IssuedToken: Decodable {
    let accessToken: String
    let tokenType: String
    let expiresIn: Int
    let refreshToken: String?
    let grantID: String

    private enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case tokenType = "token_type"
        case expiresIn = "expires_in"
        case refreshToken = "refresh_token"
        case grantID = "grant_id"
    }
}
