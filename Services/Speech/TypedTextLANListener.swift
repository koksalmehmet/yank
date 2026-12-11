// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import CryptoKit
import Foundation
import Network

@MainActor
final class TypedTextLANListener {
    private static let serviceType = "_yank._tcp"
    private static let maximumConnections = 4
    private static let maximumFramesPerSource = 30
    private static let maximumSources = 256
    private static let rateWindow: Duration = .seconds(60)
    private static let receiveTimeout: Duration = .seconds(2)
    private static let headerBytes = MemoryLayout<UInt32>.size

    private let listener: NWListener
    private let account: TypedTextLANAccount
    private let key: SymmetricKey
    private let name: String
    private let accept: (Notice, TypedTextLANAccount) async -> Bool
    private let clock = ContinuousClock()
    private var windowTask: Task<Void, Never>?
    private var connections: [UUID: NWConnection] = [:]
    private var timers: [UUID: Task<Void, Never>] = [:]
    private var frames: [Data: [ContinuousClock.Instant]] = [:]

    init(account: TypedTextLANAccount, deviceID: Data, accept: @escaping (Notice, TypedTextLANAccount) async -> Bool) throws {
        self.account = account
        self.accept = accept
        key = account.key(for: deviceID)
        name = "Yank" + Wire.hex(try AppleSyncPrimitives().randomBytes(count: 3))
        let parameters = NWParameters.tcp
        parameters.acceptLocalOnly = true
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in
            MainActor.assumeIsolated {
                guard let self else { connection.cancel(); return }
                self.receive(connection)
            }
        }
        updateAdvertisement()
        listener.start(queue: .main)
        windowTask = Task { [weak self] in
            while !Task.isCancelled {
                let seconds = Date().timeIntervalSince1970
                let interval = TypedTextLANWire.tagWindow
                let nextWindow = (floor(seconds / interval) + 1) * interval
                do { try await Task.sleep(for: .seconds(nextWindow - seconds)) } catch { return }
                self?.updateAdvertisement()
            }
        }
    }

    isolated deinit {
        windowTask?.cancel()
        listener.cancel()
        for timer in timers.values { timer.cancel() }
        for connection in connections.values { connection.cancel() }
    }

    private func updateAdvertisement() {
        let tag = TypedTextLANWire.tag(key: key, window: TypedTextLANWire.window(at: .now))
        listener.service = NWListener.Service(name: name, type: Self.serviceType, domain: "local.",
                                              txtRecord: NWTXTRecord(["v": "1", "t": tag]))
    }

    private func receive(_ connection: NWConnection) {
        guard connections.count < Self.maximumConnections,
              case .hostPort(let host, _) = connection.endpoint,
              let address = Self.address(of: host) else {
            connection.cancel()
            return
        }
        let id = UUID()
        connections[id] = connection
        timers[id] = Task { [weak self] in
            do { try await Task.sleep(for: Self.receiveTimeout) } catch { return }
            self?.close(id)
        }
        connection.start(queue: .main)
        connection.receive(minimumIncompleteLength: Self.headerBytes, maximumLength: Self.headerBytes) {
            [weak self] data, _, complete, error in
            MainActor.assumeIsolated {
                guard let self else { return }
                guard self.connections[id] != nil, error == nil, !complete, let data,
                      data.count == Self.headerBytes, self.allowFrame(from: address) else { self.close(id); return }
                let length = Int(Wire.readInteger(data, as: UInt32.self))
                guard (1...TypedTextLANWire.maximumBody).contains(length) else { self.close(id); return }
                self.readBody(id, length: length)
            }
        }
    }

    private static func address(of host: NWEndpoint.Host) -> Data? {
        switch host {
        case .ipv4(let address): address.rawValue
        case .ipv6(let address): address.rawValue
        case .name: nil
        @unknown default: nil
        }
    }

    private func allowFrame(from address: Data) -> Bool {
        let now = clock.now
        let cutoff = now.advanced(by: .zero - Self.rateWindow)
        frames = frames.mapValues { $0.filter { $0 > cutoff } }.filter { !$0.value.isEmpty }
        guard frames[address] != nil || frames.count < Self.maximumSources else { return false }
        guard frames[address, default: []].count < Self.maximumFramesPerSource else { return false }
        frames[address, default: []].append(now)
        return true
    }

    private func readBody(_ id: UUID, length: Int) {
        connections[id]?.receive(minimumIncompleteLength: length, maximumLength: length) { [weak self] data, _, _, error in
            MainActor.assumeIsolated {
                guard let self else { return }
                guard error == nil, let data, data.count == length, self.connections[id] != nil else {
                    self.close(id)
                    return
                }
                self.handle(data, connection: id)
            }
        }
    }

    private func handle(_ data: Data, connection id: UUID) {
        let notice: Notice
        let recordID: Data
        do {
            let record = try TypedTextLANWire.record(in: data)
            recordID = record.id
            let item = try account.open(record.sealed, id: record.id)
            guard case .live(let received) = try NoticesCollectionAdapter.parse(item),
                  received.kind == .typedText else { close(id); return }
            notice = received
        } catch {
            close(id)
            return
        }
        Task { [weak self] in
            guard let self else { return }
            guard connections[id] != nil, await accept(notice, account), let connection = connections[id] else {
                close(id)
                return
            }
            connection.send(content: TypedTextLANWire.ack(key: key, id: recordID), contentContext: .finalMessage,
                            isComplete: true, completion: .contentProcessed { [weak self] _ in
                MainActor.assumeIsolated { self?.close(id) }
            })
        }
    }

    func stop() {
        windowTask?.cancel()
        listener.cancel()
        for id in Array(connections.keys) { close(id) }
    }

    private func close(_ id: UUID) {
        timers.removeValue(forKey: id)?.cancel()
        connections.removeValue(forKey: id)?.cancel()
    }
}
