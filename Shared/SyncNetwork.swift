// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import SwiftUI
import Yanknet
#if os(macOS)
import AppKit
#else
import SafariServices
#endif

enum SyncNetworkChoice: String, CaseIterable {
    case direct, tailscale, netbird, cloudflare

    var title: String {
        switch self {
        case .direct: "Direct"
        case .tailscale: "Tailscale"
        case .netbird: "NetBird"
        case .cloudflare: "Cloudflare"
        }
    }

    static var cloudflareID: String {
        Bundle.main.object(forInfoDictionaryKey: "YankCloudflareClientID") as? String ?? ""
    }

    static func privateHost(_ host: String) -> Bool {
        guard let label = host.split(separator: ".").first else { return false }
        return label.hasPrefix("yank-sync-") && label.count == 42 && label.suffix(32).allSatisfy(\.isHexDigit)
    }
}

struct SyncNetworkPicker: View {
    @Bindable var network: SyncNetwork

    var body: some View {
        HStack {
            Text("Connect via")
            Spacer()
            Picker("Connect via", selection: $network.choice) {
                ForEach(SyncNetworkChoice.allCases, id: \.self) { item in
                    if item != .cloudflare || !SyncNetworkChoice.cloudflareID.isEmpty {
                        Text(item.title).tag(item)
                    }
                }
            }
            .labelsHidden()
            .fixedSize()
        }
        .disabled(network.connecting)
    }
}

private struct NetworkEvent: Decodable, Sendable {
    let signIn: String?
    let host: String?
    let local: String?
    let session: String?
    let leaf: Data?
    let error: String?
}

private final class NetworkListener: NSObject, YanknetListenerProtocol {
    let events: AsyncStream<NetworkEvent>.Continuation

    init(_ events: AsyncStream<NetworkEvent>.Continuation) { self.events = events }

    func onEvent(_ message: String?) {
        guard let message, let event = try? JSONDecoder().decode(NetworkEvent.self, from: Data(message.utf8)) else {
            events.finish()
            return
        }
        events.yield(event)
        if event.error != nil || event.host != nil { events.finish() }
    }
}

/// Keep signed URLs and the account's server address stable across network restarts.
@Observable @MainActor
final class SyncNetwork: SyncHTTPTransport {
    var choice: SyncNetworkChoice = .direct
    private(set) var connecting = false
    private(set) var signInRequired: SyncNetworkChoice?

    var retryTitle: String {
        signInRequired.map { "Sign in to \($0.title)" } ?? SyncCopy.tryAgain
    }

    func reconnect(_ address: SyncServerAddress) async throws {
        guard let provider = signInRequired, let host = URL(string: address.text)?.host,
              UserDefaults.standard.string(forKey: Self.preference + host) == provider.rawValue else {
            throw SyncHTTPError.unreachable
        }
        stop()
        _ = try await start(provider, host: host, interactive: true)
    }
    private let direct = URLSessionSyncTransport()
    private var current: Route?
    private var connection: YanknetConnection?
    private var pending: Task<Route, Error>?
    private var generation = 0
    private static let preference = "YankSyncNetwork."
    #if os(iOS)
    var browser: SignInPage?
    struct SignInPage: Identifiable {
        let id = UUID()
        let url: URL
    }
    #endif

    private struct Route: Sendable {
        let host: String
        let localPort: Int
        let token: String
        let transport: URLSessionSyncTransport
    }

    func stop() {
        generation += 1
        pending?.cancel()
        pending = nil
        connection?.close()
        connection = nil
        current = nil
        connecting = false
        #if os(iOS)
        browser = nil
        #endif
    }

    func prepare(_ address: SyncServerAddress) async throws {
        guard let url = URL(string: address.text), let host = url.host else { throw SyncHTTPError.badRequest }
        stop()
        signInRequired = nil
        let provider = choice
        let mesh = provider == .tailscale || provider == .netbird
        guard mesh == SyncNetworkChoice.privateHost(host) else {
            throw Failure(message: mesh ? "Use a link from your \(provider.title) server." : "Choose Tailscale or NetBird for this private link.")
        }
        if provider != .direct {
            guard url.scheme == "https", url.port == 443 else {
                throw Failure(message: "This network needs a secure server link on port 443.")
            }
            _ = try await start(provider, host: host, interactive: true)
            if mesh { UserDefaults.standard.set(provider.rawValue, forKey: Self.preference + host) }
        }
    }

    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private func start(_ provider: SyncNetworkChoice, host: String, interactive: Bool) async throws -> Route {
        if let current, current.host == host { return current }
        if let pending {
            let route = try await pending.value
            guard route.host == host else { throw SyncHTTPError.unreachable }
            return route
        }
        let id = generation
        connecting = true
        let task = Task {
            try await self.open(provider, host: host, interactive: interactive)
        }
        pending = task
        defer {
            if id == generation {
                connecting = false
                pending = nil
                #if os(iOS)
                browser = nil
                #endif
            }
        }
        do {
            let route = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: { task.cancel() }
            guard generation == id else { throw CancellationError() }
            signInRequired = nil
            current = route
            return route
        } catch {
            if generation == id { connection?.close(); connection = nil }
            throw error
        }
    }

    private func open(_ provider: SyncNetworkChoice, host: String, interactive: Bool) async throws -> Route {
        let base = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                               appropriateFor: nil, create: true)
        var directory = base.appending(path: (Bundle.main.bundleIdentifier ?? "Yank") + "/Networks/" + provider.rawValue)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        var attributes = URLResourceValues()
        attributes.isExcludedFromBackup = true
        try directory.setResourceValues(attributes)
        let (stream, events) = AsyncStream.makeStream(of: NetworkEvent.self)
        let listener = NetworkListener(events)
        connection = YanknetConnect(provider.rawValue, directory.path, host, SyncNetworkChoice.cloudflareID, listener)
        guard connection != nil else { throw SyncHTTPError.unreachable }
        for await event in stream {
            try Task.checkCancellation()
            if let link = event.signIn {
                signInRequired = provider
                guard interactive, let url = URL(string: link), url.scheme == "https", url.host != nil, url.user == nil else {
                    throw Failure(message: "Sign in to \(provider.title) again.")
                }
                #if os(macOS)
                guard NSWorkspace.shared.open(url) else { throw Failure(message: "Couldn’t open the sign-in page.") }
                #else
                browser = SignInPage(url: url)
                #endif
                continue
            }
            if event.error == "notFound" {
                throw Failure(message: "This server wasn’t found in your \(provider.title) account. Check the account and try again.")
            }
            guard event.host == host else { break }
            if provider == .cloudflare {
                return Route(host: host, localPort: 0, token: "", transport: direct)
            }
            guard let local = event.local, let target = URL(string: "https://" + local),
                  let port = target.port, local == "127.0.0.1:\(port)", (1...65535).contains(port),
                  let leaf = event.leaf, !leaf.isEmpty, let token = event.session, !token.isEmpty else { break }
            return Route(host: host, localPort: port, token: token, transport: URLSessionSyncTransport(localCertificate: leaf))
        }
        try Task.checkCancellation()
        throw Failure(message: "Couldn’t connect through \(provider.title). Check your sign-in and try again.")
    }

    private func route(_ request: URLRequest) async throws(SyncHTTPError) -> (URLSessionSyncTransport, URLRequest) {
        guard let url = request.url, let host = url.host else { throw .badRequest }
        guard SyncNetworkChoice.privateHost(host) else { return (direct, request) }
        guard url.scheme == "https", (url.port ?? 443) == 443,
              let raw = UserDefaults.standard.string(forKey: Self.preference + host),
              let provider = SyncNetworkChoice(rawValue: raw), provider == .tailscale || provider == .netbird,
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { throw .unreachable }
        let route: Route
        do { route = try await start(provider, host: host, interactive: false) }
        catch { throw Task.isCancelled ? .cancelled : .unreachable }
        guard route.localPort > 0 else { throw .unreachable }
        parts.host = "127.0.0.1"
        parts.port = route.localPort
        var routed = request
        routed.url = parts.url
        routed.setValue(route.token, forHTTPHeaderField: "Yank-Local-Session")
        return (route.transport, routed)
    }

    func send(_ request: URLRequest) async throws(SyncHTTPError) -> SyncHTTPResponse {
        let (session, routed) = try await route(request)
        return try await session.send(routed)
    }

    func upload(_ request: URLRequest, from file: URL) async throws(SyncHTTPError) -> SyncHTTPResponse {
        let (session, routed) = try await route(request)
        return try await session.upload(routed, from: file)
    }

    func download(_ request: URLRequest, to file: URL) async throws(SyncHTTPError) -> SyncHTTPResponse {
        let (session, routed) = try await route(request)
        return try await session.download(routed, to: file)
    }
}

#if os(iOS)
extension View {
    @ViewBuilder func networkSignIn(_ network: SyncNetwork?) -> some View {
        if let network {
            sheet(item: Binding(get: { network.browser }, set: { value in
                if value == nil, network.browser != nil { network.stop() }
            })) { page in NetworkSignInBrowser(page: page) }
        } else {
            self
        }
    }
}

struct NetworkSignInBrowser: UIViewControllerRepresentable {
    let page: SyncNetwork.SignInPage
    func makeUIViewController(context: Context) -> SFSafariViewController { SFSafariViewController(url: page.url) }
    func updateUIViewController(_ controller: SFSafariViewController, context: Context) {}
}
#endif
