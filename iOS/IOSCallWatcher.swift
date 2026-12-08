// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import CallKit
import Observation

/// Notices when a phone or FaceTime call connects, so Yank can offer to record it as a meeting. It reads only
/// that a call is on, never who is calling.
@MainActor
@Observable
final class IOSCallWatcher: NSObject, CXCallObserverDelegate {
    private(set) var offer = false
    @ObservationIgnored private let observer = CXCallObserver()
    @ObservationIgnored private var connected: Set<UUID> = []

    override init() {
        super.init()
        observer.setDelegate(self, queue: .main)
    }

    nonisolated func callObserver(_ callObserver: CXCallObserver, callChanged call: CXCall) {
        let id = call.uuid
        let isConnected = call.hasConnected
        let hasEnded = call.hasEnded
        Task { @MainActor in self.update(id, isConnected: isConnected, hasEnded: hasEnded) }
    }

    func dismissOffer() {
        offer = false
    }

    private func update(_ id: UUID, isConnected: Bool, hasEnded: Bool) {
        if hasEnded {
            connected.remove(id)
            if connected.isEmpty { offer = false }
        } else if isConnected, connected.insert(id).inserted {
            offer = true
        }
    }
}
