// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

public struct SyncPairingCodePresentation: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let address: SyncServerAddress
    public let code: String
    public let expires: UInt64
    /// What a QR code or a shared link carries.
    public var link: String { SyncPairingLink(address: address, code: code).url }
    public var description: String { "SyncPairingCodePresentation" }
    public var debugDescription: String { description }
}

public struct SyncPairingConfirmationPresentation: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let text: String
    public let expires: UInt64
    public var description: String { "SyncPairingConfirmationPresentation" }
    public var debugDescription: String { description }
}

public enum SyncExistingPairingProgress: Sendable, Equatable {
    case waitingForRequests, waitingForConfirmation, waitingForDevice
    case paired(deviceID: Data)
}

public enum SyncNewPairingProgress: Sendable {
    case confirmation(SyncPairingConfirmationPresentation)
    /// Pairing 2: the host answered, and these digits must be the ones the host shows.
    case check(SyncPairingCheck)
    case waitingForResponse
    case paired(accountID: Data)
}

struct OutgoingSyncPairing: Sendable {
    struct Approval: Sendable {
        let hash: Data
        let response: Data
        var sent = false
    }

    /// The request the person picked in pairing 2, once the host has answered it.
    struct Chosen: Sendable {
        let hello: PairingHello
        let approval: ApprovedPairingRequest
        let ack: Data
        let check: SyncPairingCheck
    }

    let offer: PairingOffer
    var approval: Approval?
    var chosen: Chosen?
}

struct IncomingSyncPairing: Sendable {
    let request: PairingRequest
    let profile: SyncDeviceProfile
    var sent = false
}

extension SyncAccountCoordinator {
    /// Whether the account's server lists `feature`, such as `pairing-2`, in what it says it can do.
    public func serverSupports(_ feature: String) async throws(SyncAccountError) -> Bool {
        try begin()
        defer { end() }
        do {
            let access = try await activeAccess()
            return try await access.client.info().supports(feature)
        } catch { throw .wrap(error) }
    }

    /// `pairing2` makes a code and link for pairing 2 (see `pendingPairingRequests`). Without it the code is typed.
    public func startAddingDevice(pairing2: Bool = false) async throws(SyncAccountError) -> SyncPairingCodePresentation {
        try begin()
        defer { end() }
        do {
            let access = try await activeAccess()
            try await requireWritable(access)
            let offer = try sync.makePairingOffer(address: access.client.address, now: clock(), pairing2: pairing2)
            try await beginOutgoing(offer, access: access)
            return SyncPairingCodePresentation(address: offer.address, code: offer.code, expires: offer.expires)
        } catch { throw .wrap(error) }
    }

    /// Pairing 2, other direction: this device scanned the link a new device (a browser) shows. Continue with
    /// `pendingPairingRequests`, `acceptPairingRequest` and `confirmPairingCheck`.
    public func startApprovingScannedDevice(_ link: SyncPairingLink) async throws(SyncAccountError) {
        try begin()
        defer { end() }
        do {
            let access = try await activeAccess()
            try await requireWritable(access)
            guard link.address == access.client.address else { throw SyncAccountError.crypto(.invalidAddress) }
            let offer = try sync.makeScannerOffer(code: link.code, address: link.address, now: clock())
            try await beginOutgoing(offer, access: access)
        } catch { throw .wrap(error) }
    }

    public func pollAddingDevice() async throws(SyncAccountError) -> SyncExistingPairingProgress {
        try begin()
        defer { end() }
        do {
            if let completed = journal.completedOfferDeviceID, journal.pairing == nil {
                return .paired(deviceID: completed)
            }
            let pairing = try outgoing()
            let access = try await activeAccess()
            try await requireWritable(access)
            if pairing.approval == nil {
                let requests = try await access.client.fetchPairing(.request, id: pairing.offer.pairingID)
                try checkPairingDeadline(pairing.offer.expires)
                return requests.isEmpty ? .waitingForRequests : .waitingForConfirmation
            }
            return try await sendAndWatch(pairing, access: access)
        } catch { throw .wrap(error) }
    }

    public func confirmAddingDevice(_ confirmation: String) async throws(SyncAccountError) -> SyncExistingPairingProgress {
        try begin()
        defer { end() }
        do {
            var pairing = try outgoing()
            guard pairing.approval == nil else { throw SyncAccountError.pairingAlreadyUsed }
            let access = try await currentAccessForApproval()
            guard try await !access.client.listDevices(access.keys).gated else { throw SyncAccountError.newDeviceNeedsUpdate }
            let messages = try await access.client.fetchPairing(.request, id: pairing.offer.pairingID)
            try checkPairingDeadline(pairing.offer.expires)
            let approval = try sync.approvePairingRequest(messages, confirmation: confirmation, offer: pairing.offer,
                                                         now: clock())
            let response = try sync.makePairingResponse(seed: access.seed, approval: approval, now: clock())
            guard try await access.state.claimPairingCode(pairing.offer.pairingID,
                                                         deadline: pairing.offer.expires, now: clock()) else {
                try checkPairingDeadline(pairing.offer.expires)
                throw SyncAccountError.pairingAlreadyUsed
            }
            pairing.approval = .init(hash: approval.requestHash, response: response)
            outgoingPairing = pairing
            return try await sendAndWatch(pairing, access: access)
        } catch { throw .wrap(error) }
    }

    private func beginOutgoing(_ offer: PairingOffer, access: SyncAccountAccess) async throws {
        try prepareForPairing()
        guard await access.state.pairingCodeDeadline(offer.pairingID) ?? 0 <= clock() else {
            throw SyncAccountError.pairingAlreadyUsed
        }
        try save {
            $0.pairing = .init(id: offer.pairingID, expires: offer.expires)
            $0.completedOfferDeviceID = nil
        }
        outgoingPairing = OutgoingSyncPairing(offer: offer)
    }

    /// Pairing 2: the devices that asked to join through the current code.
    public func pendingPairingRequests() async throws(SyncAccountError) -> [SyncPairingCandidate] {
        try begin()
        defer { end() }
        do {
            let pairing = try outgoing()
            let access = try await activeAccess()
            try await requireWritable(access)
            return try await hellos(for: pairing, access: access).map(\.candidate)
        } catch { throw .wrap(error) }
    }

    /// Pairing 2: answers the picked request. The returned digits are the ones the other device shows.
    public func acceptPairingRequest(_ id: Data) async throws(SyncAccountError) -> SyncPairingCheck {
        try begin()
        defer { end() }
        do {
            var pairing = try outgoing()
            guard pairing.approval == nil else { throw SyncAccountError.pairingAlreadyUsed }
            let access = try await activeAccess()
            try await requireWritable(access)
            if let chosen = pairing.chosen {
                guard chosen.hello.requestHash == id else { throw SyncAccountError.pairingAlreadyUsed }
                try await access.client.postPairing(.response, id: pairing.offer.pairingID, message: chosen.ack)
                return chosen.check
            }
            guard let hello = try await hellos(for: pairing, access: access).first(where: { $0.requestHash == id }) else {
                throw SyncAccountError.crypto(.wrongConfirmation)
            }
            let ack = try sync.makePairingAck(for: hello, offer: pairing.offer, now: clock())
            pairing.chosen = .init(hello: hello, approval: ack.approval, ack: ack.message, check: ack.check)
            outgoingPairing = pairing
            try await access.client.postPairing(.response, id: pairing.offer.pairingID, message: ack.message)
            return ack.check
        } catch { throw .wrap(error) }
    }

    /// The access to approve a device with: any newer key is collected first, and this device's own entry must carry
    /// the mac of the newest key. A device with an old chain would send the new device a chain the account no longer
    /// accepts.
    private func currentAccessForApproval() async throws -> SyncAccountAccess {
        var access = try await activeAccess()
        try await requireWritable(access)
        guard try await serverRotatesKeys(access.client) else { return access }
        if let refreshed = try await maintainKeys(access) { access = refreshed }
        let registered = try await registerWrapKey(access)
        guard try await ownMacMatches(access.keys, list: registered.list, pair: registered.pair,
                                      client: access.client) else {
            throw SyncAccountError.syncCatchingUp
        }
        return access
    }

    /// Pairing 2: the person saw the same digits on both devices. Admits the device and sends it the account.
    public func confirmPairingCheck() async throws(SyncAccountError) -> SyncExistingPairingProgress {
        try begin()
        defer { end() }
        do {
            var pairing = try outgoing()
            guard pairing.approval == nil, let chosen = pairing.chosen else { throw SyncAccountError.pairingNotStarted }
            let access = try await currentAccessForApproval()
            let response = try sync.makePairingResponse(seed: access.seed, approval: chosen.approval, now: clock())
            // The code is spent before the device is admitted, so a second confirmation cannot admit another device.
            guard try await access.state.claimPairingCode(pairing.offer.pairingID,
                                                         deadline: pairing.offer.expires, now: clock()) else {
                try checkPairingDeadline(pairing.offer.expires)
                throw SyncAccountError.pairingAlreadyUsed
            }
            let kind: SyncDeviceKind = chosen.hello.platform == .web ? .browser : .app
            let mac = try sync.deviceMac(dataKey: access.keys.dataKey, accountID: access.keys.accountID,
                                         thumbprint: chosen.hello.thumbprint, wrapKey: chosen.hello.wrapKey,
                                         name: chosen.hello.name, kind: kind)
            try await access.client.approveDevice(access.keys, thumbprint: chosen.hello.thumbprint,
                                                  name: chosen.hello.name, kind: kind,
                                                  requestHash: chosen.hello.requestHash,
                                                  wrapKey: chosen.hello.wrapKey, mac: mac)
            pairing.approval = .init(hash: chosen.hello.requestHash, response: response)
            outgoingPairing = pairing
            return try await sendAndWatch(pairing, access: access)
        } catch { throw .wrap(error) }
    }

    public func startPairing(address: SyncServerAddress, code: String, profile: SyncDeviceProfile,
                             offerExpires: UInt64? = nil) async throws(SyncAccountError) -> SyncNewPairingProgress {
        try begin()
        defer { end() }
        do {
            try await finishRetirement()
            guard journal.setup == nil, journal.joining == nil else { throw SyncAccountError.accountOperationPending }
            if let old = journal.active {
                let state = try state(for: old.id)
                guard await state.retirement != nil else {
                    throw SyncAccountError.accountAlreadyActive
                }
            }
            let now = clock()
            if let incoming = incomingPairing, !incoming.sent,
               let saved = journal.pairing, saved.expires > now,
               incoming.request.address == address,
               try sync.readPairingCode(code) == incoming.request.commitment {
                return try await advanceIncomingPairing()
            }
            try prepareForPairing()
            let request: PairingRequest
            if try sync.isPairing2Code(code) {
                let pairingClient = client(at: address)
                let thumbprint = try await pairingClient.deviceThumbprint()
                let wrapKey = try await wrapKeyPair(pairingClient).publicKey
                request = try sync.makePairing2Request(code: code, address: address, now: now, profile: profile,
                                                       thumbprint: thumbprint, wrapKey: wrapKey)
            } else {
                request = try sync.makePairingRequest(code: code, address: address, now: now)
            }
            let deadline = min(offerExpires ?? request.expires, request.expires)
            guard deadline > now else { throw SyncAccountError.pairingExpired }
            var used = (journal.receivedPairingCodes ?? [:]).filter { $0.value > now }
            guard used[request.pairingID] == nil else { throw SyncAccountError.pairingAlreadyUsed }
            used[request.pairingID] = deadline
            try save {
                $0.pairing = .init(id: request.pairingID, expires: deadline)
                $0.receivedPairingCodes = used
                $0.completedJoinAccountID = nil
            }
            incomingPairing = IncomingSyncPairing(request: request, profile: profile)
            return try await advanceIncomingPairing()
        } catch { throw .wrap(error) }
    }

    public func pollPairing() async throws(SyncAccountError) -> SyncNewPairingProgress {
        try begin()
        defer { end() }
        do {
            if let joining = journal.joining, joining.requestHash != nil {
                if incomingPairing != nil, try await vault.load(for: joining.account.id) == nil {
                    return try await advanceIncomingPairing()
                }
                return try await .paired(accountID: completeJoin())
            }
            if let completed = journal.completedJoinAccountID, journal.pairing == nil {
                try await finishRetirement()
                return .paired(accountID: completed)
            }
            return try await advanceIncomingPairing()
        } catch { throw .wrap(error) }
    }

    public func cancelPairing() throws(SyncAccountError) {
        guard !performingOperation else { throw .busy }
        guard journal.joining == nil else { throw .accountOperationPending }
        try save {
            $0.pairing = nil
            $0.completedOfferDeviceID = nil
            $0.completedJoinAccountID = nil
        }
        outgoingPairing = nil
        incomingPairing = nil
    }

    private func prepareForPairing() throws(SyncAccountError) {
        if let saved = journal.pairing, saved.expires <= clock() { try clearPairing() }
        guard incomingPairing == nil, outgoingPairing == nil else { throw .pairingAlreadyStarted }
        if journal.pairing != nil { try clearPairing() }
    }

    private func hellos(for pairing: OutgoingSyncPairing, access: SyncAccountAccess) async throws -> [PairingHello] {
        let messages = try await access.client.fetchPairing(.request, id: pairing.offer.pairingID)
        try checkPairingDeadline(pairing.offer.expires)
        return try sync.pairingHellos(messages, offer: pairing.offer, now: clock())
    }

    private func outgoing() throws(SyncAccountError) -> OutgoingSyncPairing {
        guard let outgoingPairing else { try unavailablePairing() }
        try checkPairingDeadline(outgoingPairing.offer.expires)
        return outgoingPairing
    }

    private func unavailablePairing() throws(SyncAccountError) -> Never {
        if let saved = journal.pairing {
            try checkPairingDeadline(saved.expires)
            try clearPairing()
            throw .pairingAbandoned
        }
        throw .pairingNotStarted
    }

    private func checkPairingDeadline(_ expires: UInt64) throws(SyncAccountError) {
        guard clock() < expires else {
            try clearPairing()
            throw .pairingExpired
        }
    }

    private func clearPairing() throws(SyncAccountError) {
        outgoingPairing = nil
        incomingPairing = nil
        try save { $0.pairing = nil }
    }

    private func sendAndWatch(_ pairing: OutgoingSyncPairing, access: SyncAccountAccess)
        async throws -> SyncExistingPairingProgress {
        guard var approval = pairing.approval else { throw SyncAccountError.pairingNotStarted }
        if !approval.sent {
            try checkPairingDeadline(pairing.offer.expires)
            try await access.client.postPairing(.response, id: pairing.offer.pairingID, message: approval.response)
            approval.sent = true
            outgoingPairing?.approval = approval
            return .waitingForDevice
        }
        let engine = try SyncEngine(client: access.client, keys: access.keys, sync: sync, state: access.state,
                                    adapters: [access.devices])
        do { try await engine.pollDevices() }
        catch {
            let typed = SyncAccountError.wrap(error)
            guard let retirement = Self.retirementReported(by: typed) else { throw typed }
            try await access.state.markRetired(retirement)
            try clearPairing()
            throw SyncAccountError.needsPairingAgain(retirement)
        }
        try checkPairingDeadline(pairing.offer.expires)
        let matches = await access.devices.list().filter {
            $0.id != deviceID && $0.requestHash.value == approval.hash
        }
        guard matches.count == 1, let device = matches.first else { return .waitingForDevice }
        try save {
            $0.pairing = nil
            $0.completedOfferDeviceID = device.id
        }
        outgoingPairing = nil
        return .paired(deviceID: device.id)
    }

    private func advanceIncomingPairing() async throws -> SyncNewPairingProgress {
        guard var current = incomingPairing, let saved = journal.pairing else { try unavailablePairing() }
        let request = current.request
        let client = client(at: request.address)
        await client.rememberDeviceName(current.profile.name)
        try checkPairingDeadline(saved.expires)
        if !current.sent {
            try await client.postPairing(.request, id: request.pairingID, message: request.message)
            try checkPairingDeadline(saved.expires)
            current.sent = true
            incomingPairing = current
            return request.isPairing2 ? .waitingForResponse
                : .confirmation(.init(text: request.confirmation, expires: saved.expires))
        }
        let responses = try await client.fetchPairing(.response, id: request.pairingID)
        try checkPairingDeadline(saved.expires)
        let seed: Data
        if request.isPairing2 {
            guard let opened = try openPairing2Seed(responses, request: request) else {
                return try pairing2Check(responses, request: request)
            }
            seed = opened
        } else {
            guard let message = responses.first else { return .waitingForResponse }
            guard responses.count == 1 else {
                try clearPairing()
                throw SyncAccountError.crypto(.responseMismatch)
            }
            do { seed = try sync.openPairingResponse(message, request: request, now: clock()) }
            catch {
                try clearPairing()
                throw SyncAccountError.crypto(error)
            }
        }
        let keys = try sync.accountKeys(seed: seed)
        guard journal.active?.id != keys.accountID else {
            try clearPairing()
            throw SyncAccountError.accountAlreadyActive
        }
        try await checkMarker(keys, client: client)
        try checkPairingDeadline(saved.expires)
        let pending = SyncAccountJournal.Join(account: .init(id: keys.accountID, address: request.address.text),
                                              profile: current.profile, requestHash: request.requestHash)
        try save { $0.joining = pending }
        try await vault.store(seed, for: keys.accountID)
        incomingPairing = nil
        return try await .paired(accountID: completeJoin(markerAlreadyVerified: true))
    }

    /// The account seed among the host's answers, or nil while only the proof of its key has arrived.
    private func openPairing2Seed(_ responses: [Data], request: PairingRequest) throws -> Data? {
        for message in responses {
            do { return try sync.openPairingResponse(message, request: request, now: clock()) }
            catch SyncError.responseMismatch { continue }
            catch {
                try clearPairing()
                throw SyncAccountError.crypto(error)
            }
        }
        return nil
    }

    private func pairing2Check(_ responses: [Data], request: PairingRequest) throws -> SyncNewPairingProgress {
        let check: SyncPairingCheck?
        do { check = try sync.openPairingAck(responses, request: request, now: clock()) }
        catch {
            try clearPairing()
            throw SyncAccountError.crypto(error)
        }
        return check.map { SyncNewPairingProgress.check($0) } ?? .waitingForResponse
    }
}
