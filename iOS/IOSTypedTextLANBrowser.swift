// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation
import Network

struct TypedTextLANSighting: Codable, Sendable {
    static let serviceType = "_yank._tcp"
    static let domain = "local."
    private static let lifetime: TimeInterval = 60

    let name: String
    let tag: String
    let seenAt: Date

    var isRecent: Bool {
        let age = Date().timeIntervalSince(seenAt)
        return (0...Self.lifetime).contains(age)
    }

    var endpoint: NWEndpoint {
        .service(name: name, type: Self.serviceType, domain: Self.domain, interface: nil)
    }
}

@MainActor
final class IOSTypedTextLANBrowser {
    private static let updateInterval: Duration = .seconds(15)
    private static let maximumSightings = 256
    private var browser: NWBrowser?
    private var heartbeat: Task<Void, Never>?
    private var visible: [Service] = []
    private(set) var sightings: [TypedTextLANSighting] = []

    private struct Service {
        let name: String
        let tag: String
    }

    isolated deinit {
        browser?.cancel()
        heartbeat?.cancel()
    }

    func start(publish: (@MainActor @Sendable ([TypedTextLANSighting]) -> Void)? = nil) {
        guard browser == nil else { return }
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: TypedTextLANSighting.serviceType,
                                                           domain: TypedTextLANSighting.domain), using: .tcp)
        self.browser = browser
        browser.browseResultsChangedHandler = { [weak self, weak browser] results, _ in
            MainActor.assumeIsolated {
                guard let self, let browser, self.browser === browser else { return }
                self.visible = results.lazy.compactMap { result -> Service? in
                    guard case .service(let name, _, _, _) = result.endpoint,
                          case .bonjour(let record) = result.metadata,
                          case .string("1")? = record.getEntry(for: "v"),
                          case .string(let tag)? = record.getEntry(for: "t"), tag.utf8.count == 22 else { return nil }
                    return Service(name: name, tag: tag)
                }.prefix(Self.maximumSightings).map { $0 }
                self.update(publish)
            }
        }
        browser.stateUpdateHandler = { [weak self, weak browser] state in
            MainActor.assumeIsolated {
                guard let self, let browser, self.browser === browser else { return }
                switch state {
                case .waiting, .failed:
                    self.visible = []
                    self.update(publish)
                default: break
                }
            }
        }
        browser.start(queue: .main)
        heartbeat = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: Self.updateInterval) } catch { return }
                self?.update(publish)
            }
        }
    }

    func stop() {
        browser?.cancel()
        browser = nil
        heartbeat?.cancel()
        heartbeat = nil
        visible = []
    }

    private func update(_ publish: (@MainActor @Sendable ([TypedTextLANSighting]) -> Void)?) {
        let now = Date()
        sightings = visible.map { TypedTextLANSighting(name: $0.name, tag: $0.tag, seenAt: now) }
        publish?(sightings)
    }
}
