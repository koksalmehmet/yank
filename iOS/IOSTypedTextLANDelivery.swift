// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import CryptoKit
import Foundation
import Network

@MainActor
final class IOSTypedTextLANDelivery {
    private static let connectTimeout: Duration = .milliseconds(400)
    private static let ackTimeout: Duration = .milliseconds(1_500)
    private let connection: NWConnection
    private let frame: Data
    private let key: SymmetricKey
    private let recordID: Data
    private var continuation: CheckedContinuation<Bool, Never>?
    private var deadline: Task<Void, Never>?
    private var connected = false

    init(endpoint: NWEndpoint, frame: Data, key: SymmetricKey, recordID: Data) {
        let parameters = NWParameters.tcp
        if case .service(_, _, _, let interface) = endpoint { parameters.requiredInterface = interface }
        connection = NWConnection(to: endpoint, using: parameters)
        self.frame = frame
        self.key = key
        self.recordID = recordID
    }

    func send() async -> Bool {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { continuation.resume(returning: false); return }
                self.continuation = continuation
                connection.stateUpdateHandler = { [weak self] state in
                    MainActor.assumeIsolated {
                        switch state {
                        case .ready: self?.sendFrame()
                        case .failed, .cancelled: self?.finish(false)
                        default: break
                        }
                    }
                }
                setDeadline(Self.connectTimeout)
                connection.start(queue: .main)
            }
        } onCancel: {
            Task { @MainActor in self.finish(false) }
        }
    }

    private func sendFrame() {
        guard continuation != nil, !connected else { return }
        connected = true
        setDeadline(Self.ackTimeout)
        connection.send(content: frame, completion: .contentProcessed { [weak self] error in
            MainActor.assumeIsolated {
                guard let self else { return }
                guard error == nil else { self.finish(false); return }
                self.receiveAck()
            }
        })
    }

    private func receiveAck() {
        guard continuation != nil else { return }
        let count = TypedTextLANWire.ackBytes
        connection.receive(minimumIncompleteLength: count + 1, maximumLength: count + 1) {
            [weak self] reply, _, complete, error in
            MainActor.assumeIsolated {
                guard let self else { return }
                let delivered = error == nil && complete && reply.map {
                    TypedTextLANWire.accepts($0, key: self.key, id: self.recordID)
                } == true
                self.finish(delivered)
            }
        }
    }

    private func setDeadline(_ duration: Duration) {
        deadline?.cancel()
        deadline = Task { [weak self] in
            do { try await Task.sleep(for: duration) } catch { return }
            self?.finish(false)
        }
    }

    private func finish(_ delivered: Bool) {
        guard let continuation else { return }
        self.continuation = nil
        deadline?.cancel()
        connection.cancel()
        continuation.resume(returning: delivered)
    }
}
