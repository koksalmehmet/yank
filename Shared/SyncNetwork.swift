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

    static let clientIDKey = "sync.cloudflare.deviceClientID"

    static var cloudflareID: String {
        UserDefaults.standard.string(forKey: clientIDKey)
            ?? Bundle.main.object(forInfoDictionaryKey: "YankCloudflareClientID") as? String ?? ""
    }

    static func workerHost(_ host: String) -> Bool {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts[0] == "yank-sync" && !parts[1].isEmpty
            && parts[2] == "workers" && parts[3] == "dev"
    }

    static func suggested(for address: SyncServerAddress, hint: String? = nil) -> Self? {
        guard let url = URL(string: address.text), url.scheme == "https", url.port == 443,
              let host = url.host else { return nil }
        if privateHost(host) {
            if hint == "tailscale" { return .tailscale }
            if hint == "netbird" { return .netbird }
            if host.hasSuffix(".ts.net") { return .tailscale }
            if host.hasSuffix(".netbird.cloud") { return .netbird }
        } else if hint == "cloudflare" || workerHost(host) {
            return .cloudflare
        }
        return nil
    }

    static func privateHost(_ host: String) -> Bool {
        guard let label = host.split(separator: ".").first else { return false }
        return label.hasPrefix("yank-sync-") && label.count == 42 && label.suffix(32).allSatisfy(\.isHexDigit)
    }
}

struct SyncNetworkPicker: View {
    @Bindable var network: SyncNetwork
    var scanChoice: Binding<SyncNetworkChoice?>? = nil
    var onChoose: () -> Void = {}
    @State private var editingRegistration = false
    @AppStorage(SyncNetworkChoice.clientIDKey) private var customID = ""

    private var selection: Binding<SyncNetworkChoice?> {
        scanChoice ?? Binding(get: { network.choice }, set: { value in
            guard let value else { return }
            network.choice = value
            onChoose()
        })
    }

    var body: some View {
        HStack {
            Text("Connect via")
            Spacer()
            if selection.wrappedValue == .cloudflare {
                Button(customID.isEmpty ? "Options…" : "Custom ID…") { editingRegistration = true }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Cloudflare options")
                    .sheet(isPresented: $editingRegistration) {
                        CloudflareRegistrationEditor(clientID: customID)
                    }
            }
            Picker("Connect via", selection: selection) {
                if scanChoice != nil { Text("Automatic").tag(nil as SyncNetworkChoice?) }
                ForEach(SyncNetworkChoice.allCases, id: \.self) { item in
                    Text(item.title).tag(Optional(item))
                }
            }
            .labelsHidden()
            .fixedSize()
        }
        .disabled(network.connecting)
    }
}

private struct CloudflareRegistrationEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State var clientID: String

    private var trimmed: String { clientID.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var valid: Bool {
        trimmed.isEmpty || (trimmed.utf8.count == 32 && trimmed.allSatisfy { $0.isASCII && $0.isHexDigit })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.md) {
            Text("Cloudflare options").font(.headline).accessibilityAddTraits(.isHeader)
            Text("Device client ID").font(.subheadline)
            TextField("Device client ID", text: $clientID, prompt: Text("Use Yank’s registration"))
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .keyboardType(.asciiCapable)
                #endif
            Text(valid
                 ? "Only enter an ID if you registered your own device app. Clear it to use Yank’s registration."
                 : "Enter 32 hexadecimal characters (0–9, A–F) or clear the field.")
                .font(.callout)
                .foregroundStyle(valid ? Color.secondary : Color.yankDanger)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: Space.md) {
                Spacer()
                Button("Cancel") { dismiss() }
                    .buttonStyle(YankButtonStyle())
                    .keyboardShortcut(.cancelAction)
                Button("Save") {
                    guard valid else { return }
                    UserDefaults.standard.set(trimmed.isEmpty ? nil : trimmed.lowercased(), forKey: SyncNetworkChoice.clientIDKey)
                    dismiss()
                }
                .buttonStyle(YankButtonStyle(role: .primary))
                .keyboardShortcut(.defaultAction)
                .disabled(!valid)
            }
        }
        .padding(Space.xxl)
        #if os(macOS)
        .frame(width: 440)
        #else
        .presentationDetents([.medium, .large])
        #endif
    }
}

private struct NetworkEvent: Decodable, Sendable {
    let signIn: String?
    let invite: String?
    let host: String?
    let local: String?
    let session: String?
    let leaf: Data?
    let error: String?
}

private final class NetworkListener: NSObject, YanknetListenerProtocol {
    let events: AsyncThrowingStream<NetworkEvent, Error>.Continuation

    init(_ events: AsyncThrowingStream<NetworkEvent, Error>.Continuation) { self.events = events }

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

    func detect(_ text: String) {
        if let invite = SyncInviteLink(parsing: text) {
            select(for: invite.address, hint: invite.network)
        } else if let pairing = SyncPairingLink(parsing: text) {
            select(for: pairing.address)
        }
    }

    func select(for address: SyncServerAddress, hint: String? = nil) {
        if let suggested = SyncNetworkChoice.suggested(for: address, hint: hint) {
            choice = suggested
        } else if let host = URL(string: address.text)?.host, SyncNetworkChoice.privateHost(host),
                  let raw = UserDefaults.standard.string(forKey: Self.preference + host),
                  let saved = SyncNetworkChoice(rawValue: raw), saved == .tailscale || saved == .netbird {
            choice = saved
        } else {
            choice = .direct
        }
    }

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
        var invite: SyncInviteLink? = nil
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

    func firstDevice() async throws -> SyncInviteLink {
        stop()
        signInRequired = nil
        let route = try await start(.cloudflare, host: "", interactive: true)
        guard let invite = route.invite else { throw SyncHTTPError.badRequest }
        return invite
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
            let id = generation
            let route = try await pending.value
            guard id == generation, route.host == host else { throw SyncHTTPError.unreachable }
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
            if route.localPort > 0 { current = route }
            return route
        } catch {
            if generation == id { connection?.close(); connection = nil }
            throw error
        }
    }

    private func open(_ provider: SyncNetworkChoice, host: String, interactive: Bool) async throws -> Route {
        try Task.checkCancellation()
        let base = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                               appropriateFor: nil, create: true)
        var directory = base.appending(path: (Bundle.main.bundleIdentifier ?? "Yank") + "/Networks/" + provider.rawValue)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        var attributes = URLResourceValues()
        attributes.isExcludedFromBackup = true
        try directory.setResourceValues(attributes)
        let (stream, events) = AsyncThrowingStream.makeStream(of: NetworkEvent.self)
        let timeout = Task {
            // Allow three minutes for browser approval, plus discovery.
            do { try await Task.sleep(for: .seconds(interactive ? 240 : 60)) }
            catch { return }
            events.finish(throwing: Failure(message: "Connecting to \(provider.title) timed out. Try again."))
        }
        defer { timeout.cancel() }
        let listener = NetworkListener(events)
        connection = YanknetConnect(provider.rawValue, directory.path, host, SyncNetworkChoice.cloudflareID, listener)
        guard connection != nil else { throw SyncHTTPError.unreachable }
        for try await event in stream {
            try Task.checkCancellation()
            if let link = event.signIn {
                if !interactive { signInRequired = provider }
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
            if event.error == "multiple" {
                throw Failure(message: "Choose just one Cloudflare account when signing in.")
            }
            if event.error == "noInvite" {
                throw Failure(message: "No first-device invitation is available. Use a pairing link from a connected device.")
            }
            if event.error == "notFound" {
                if host.isEmpty { throw Failure(message: "No Yank Worker was found in this Cloudflare account.") }
                throw Failure(message: "This server wasn’t found in your \(provider.title) account. Check the account and try again.")
            }
            if provider == .cloudflare, host.isEmpty {
                guard let found = event.host, SyncNetworkChoice.workerHost(found),
                      let link = event.invite, let invite = SyncInviteLink(parsing: link),
                      invite.address.text == "https://\(found):443",
                      invite.headers.isEmpty, invite.webClientAddress == nil else { break }
                return Route(host: found, localPort: 0, token: "", transport: direct, invite: invite)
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

    // A dead bridge must not stay cached. Let sync retry with fresh signed
    // requests, never replay a write whose result may have been lost.
    private func perform(_ request: URLRequest,
                         _ operation: (URLSessionSyncTransport, URLRequest) async throws(SyncHTTPError) -> SyncHTTPResponse)
        async throws(SyncHTTPError) -> SyncHTTPResponse {
        let (session, routed) = try await route(request)
        do {
            let response = try await operation(session, routed)
            if response.status == 502, current?.transport === session { stop() }
            return response
        } catch {
            if current?.transport === session {
                switch error {
                case .network, .unreachable: stop()
                default: break
                }
            }
            throw error
        }
    }

    func send(_ request: URLRequest) async throws(SyncHTTPError) -> SyncHTTPResponse {
        try await perform(request) { (session, routed) async throws(SyncHTTPError) in
            try await session.send(routed)
        }
    }

    func upload(_ request: URLRequest, from file: URL) async throws(SyncHTTPError) -> SyncHTTPResponse {
        try await perform(request) { (session, routed) async throws(SyncHTTPError) in
            try await session.upload(routed, from: file)
        }
    }

    func download(_ request: URLRequest, to file: URL) async throws(SyncHTTPError) -> SyncHTTPResponse {
        try await perform(request) { (session, routed) async throws(SyncHTTPError) in
            try await session.download(routed, to: file)
        }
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
