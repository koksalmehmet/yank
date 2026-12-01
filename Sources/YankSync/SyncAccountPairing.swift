// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

public struct SyncPairingCodePresentation: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let address: SyncServerAddress
    public let code: String
    public let expires: UInt64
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
    case waitingForResponse
    case paired(accountID: Data)
}

struct OutgoingSyncPairing: Sendable {
    struct Approval: Sendable {
        let hash: Data
        let response: Data
        var sent = false
    }

    let offer: PairingOffer
    var approval: Approval?
}

struct IncomingSyncPairing: Sendable {
    let request: PairingRequest
    let profile: SyncDeviceProfile
    var sent = false
}

extension SyncAccountCoordinator {
    public func startAddingDevice() async throws(SyncAccountError) -> SyncPairingCodePresentation {
        try begin()
        defer { end() }
        do {
            let access = try await activeAccess()
            try await requireWritable(access)
            try prepareForPairing()
            let now = clock()
            let offer = try sync.makePairingOffer(address: access.client.address, now: now)
            guard await access.state.pairingCodeDeadline(offer.pairingID) ?? 0 <= now else {
                throw SyncAccountError.pairingAlreadyUsed
            }
            try save {
                $0.pairing = .init(id: offer.pairingID, expires: offer.expires)
                $0.completedOfferDeviceID = nil
            }
            outgoingPairing = OutgoingSyncPairing(offer: offer)
            return SyncPairingCodePresentation(address: offer.address, code: offer.code, expires: offer.expires)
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
            let access = try await activeAccess()
            try await requireWritable(access)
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

    public func startPairing(address: SyncServerAddress, code: String, profile: SyncDeviceProfile,
                             offerExpires: UInt64? = nil) async throws(SyncAccountError) -> SyncNewPairingProgress {
        try begin()
        defer { end() }
        do {
            try await finishRetirement()
            guard journal.setup == nil, journal.joining == nil else { throw SyncAccountError.accountOperationPending }
            if let old = journal.active {
                let state = try state(for: old.id)
                guard await state.retirement != nil, await state.pendingKeyChange == nil else {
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
            let request = try sync.makePairingRequest(code: code, address: address, now: now)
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
            return .confirmation(.init(text: request.confirmation, expires: saved.expires))
        }
        let responses = try await client.fetchPairing(.response, id: request.pairingID)
        try checkPairingDeadline(saved.expires)
        guard let message = responses.first else { return .waitingForResponse }
        guard responses.count == 1 else {
            try clearPairing()
            throw SyncAccountError.crypto(.responseMismatch)
        }
        let seed: Data
        do { seed = try sync.openPairingResponse(message, request: request, now: clock()) }
        catch {
            try clearPairing()
            throw SyncAccountError.crypto(error)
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
}
