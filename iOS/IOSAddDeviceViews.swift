// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import SwiftUI

/// Joining a server account and restoring from a recovery key both need this iPhone on the server route.
@MainActor
private enum IOSServerAccess {
    static func prepare(runtime: IOSAppRuntime, settings: IOSSettings) async -> Bool {
        if settings.syncRoute == .yourServer { return true }
        return await runtime.changeSyncRoute(to: .yourServer)
    }

    static func isActive(_ server: ServerSyncController) -> Bool {
        if case .active = server.accountStatus { return true }
        return false
    }
}

/// Add device: scan the code (or paste the link) from the device that is already signed in.
struct IOSAddDeviceView: View {
    let runtime: IOSAppRuntime
    let settings: IOSSettings
    let close: () -> Void
    let joined: () -> Void

    @State private var notice: String?
    @State private var attempt = 0
    @State private var joining: Task<Void, Never>?
    @State private var cameraAvailable: Bool?

    private var server: ServerSyncController? { runtime.serverSync }

    var body: some View {
        Group {
            if let confirmation = server?.pairingConfirmation {
                IOSAddDeviceConfirm(code: confirmation.text, close: cancel)
            } else if let cameraAvailable {
                IOSPairingScanner(
                    preview: !cameraAvailable,
                    initiallyInvalid: false,
                    notice: notice,
                    cancel: close,
                    unavailable: {
                        self.cameraAvailable = false
                        notice = IOSPairingCamera.unavailableMessage
                    },
                    scanned: join
                )
                .id(attempt)
            } else {
                Color.black.ignoresSafeArea()
            }
        }
        .task {
            let available = await IOSPairingCamera.requestAccess()
            if !available { notice = IOSPairingCamera.unavailableMessage }
            cameraAvailable = available
        }
    }

    private func join(_ address: SyncServerAddress, _ code: String) {
        guard joining == nil else { return }
        guard let server else {
            fail("Sync storage is unavailable. Try again.")
            return
        }
        joining = Task {
            defer { joining = nil }
            guard await IOSServerAccess.prepare(runtime: runtime, settings: settings) else {
                if !Task.isCancelled { fail(server.actionError ?? "Yank couldn’t switch to your server. Try again.") }
                return
            }
            await server.joinWithCode(address: address.text, code: code)
            guard !Task.isCancelled else { return }
            if IOSServerAccess.isActive(server) {
                IOSMotion.successFeedback(enabled: settings.hapticsEnabled)
                joined()
            } else {
                fail(server.setupIssue?.message ?? server.actionError ?? "Yank couldn’t add this device. Try again.")
            }
        }
    }

    private func fail(_ message: String) {
        IOSMotion.warningFeedback(enabled: settings.hapticsEnabled)
        notice = message
        attempt &+= 1
    }

    private func cancel() {
        joining?.cancel()
        Task { await server?.cancelPairing() }
        close()
    }
}

/// Shown while the other device approves: the code to compare or type there.
private struct IOSAddDeviceConfirm: View {
    let code: String
    let close: () -> Void

    @ScaledMetric(relativeTo: .title) private var codeSize = 28.0

    var body: some View {
        VStack(spacing: 0) {
            IOSAddDeviceHeader(close: close)
            Spacer()
            VStack(spacing: Space.md) {
                Text("Confirm on your other device")
                    .font(.yank(.title3, weight: .semibold))
                Text("Type this code there.")
                    .font(.yank(.body))
                    .foregroundStyle(.secondary)
                ViewThatFits(in: .horizontal) {
                    SyncCodeText(label: "Confirmation", code: code, groupsPerLine: 4,
                                 pointSize: codeSize, lineHeight: codeSize + Space.sm)
                        .fixedSize(horizontal: true, vertical: false)
                    SyncCodeText(label: "Confirmation", code: code, groupsPerLine: 1,
                                 pointSize: codeSize, lineHeight: codeSize + Space.sm)
                }
                .padding(.top, Space.xl)
            }
            .multilineTextAlignment(.center)
            .padding(.horizontal, Space.xl)
            Spacer()
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemBackground).ignoresSafeArea())
    }
}

/// Use recovery key: the server and the key, then Continue.
struct IOSRecoveryKeyView: View {
    let runtime: IOSAppRuntime
    let settings: IOSSettings
    let close: () -> Void
    let restored: () -> Void

    @State private var serverText = ""
    @State private var key = ""
    @State private var restoring: Task<Void, Never>?
    @State private var errorMessage: String?
    @FocusState private var focusedField: Field?

    private enum Field { case server, key }

    private static let sharedKeyHeader = "Yank recovery key for "
    private static let fieldHeight: CGFloat = 48

    private var canContinue: Bool {
        restoring == nil
            && !serverText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xl) {
            IOSAddDeviceHeader(title: "Use recovery key", close: cancel)
            VStack(alignment: .leading, spacing: Space.md) {
                field("Server") {
                    TextField("Paste server", text: $serverText)
                        .focused($focusedField, equals: .server)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.next)
                        .onSubmit { focusedField = .key }
                }
                field("Recovery key") {
                    TextField("Paste key", text: keyBinding)
                        .focused($focusedField, equals: .key)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                        .submitLabel(.go)
                        .onSubmit { if canContinue { restore() } }
                }
                if let errorMessage {
                    Text(errorMessage)
                        .font(.yank(.footnote))
                        .foregroundStyle(Color.yankDanger)
                }
            }
            .padding(.horizontal, Space.xl)
            Spacer(minLength: 0)
            Button(action: restore) {
                Text("Continue")
                    .font(.yank(.body, weight: .semibold))
                    .foregroundStyle(Color.yankAmberInk)
                    .frame(maxWidth: .infinity, minHeight: IOSMetric.primaryButtonHeight)
                    .background(Color.yankAmber, in: RoundedRectangle(cornerRadius: IOSMetric.controlRadius, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(!canContinue)
            .opacity(canContinue ? 1 : 0.5)
            .padding(.horizontal, Space.xl)
            .padding(.bottom, Space.xl)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemBackground).ignoresSafeArea())
        .onAppear { focusedField = .server }
    }

    private func field<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: Space.sm) {
            Text(title)
                .font(.yank(.footnote))
                .foregroundStyle(.secondary)
            content()
                .font(.yank(.body))
                .padding(.horizontal, Space.xl)
                .frame(minHeight: Self.fieldHeight)
                .background(Color.yankSubtleFill, in: RoundedRectangle(cornerRadius: IOSMetric.controlRadius, style: .continuous))
        }
    }

    /// A key copied from Yank carries its server on the first line; a long paste is grouped.
    private var keyBinding: Binding<String> {
        Binding(
            get: { key },
            set: { text in
                errorMessage = nil
                let lines = text.split(whereSeparator: \.isNewline)
                if lines.count == 2, lines[0].hasPrefix(Self.sharedKeyHeader) {
                    serverText = String(lines[0].dropFirst(Self.sharedKeyHeader.count))
                    key = YankSyncPresentation.groupedCode(String(lines[1]))
                } else if text.count - key.count > 1 {
                    key = YankSyncPresentation.groupedCode(text)
                } else {
                    key = text.uppercased()
                }
            }
        )
    }

    private func restore() {
        guard canContinue else { return }
        guard let server = runtime.serverSync else {
            errorMessage = "Sync storage is unavailable. Try again."
            return
        }
        focusedField = nil
        errorMessage = nil
        let address = serverText
        let recoveryKey = key
        restoring = Task {
            defer { restoring = nil }
            guard await IOSServerAccess.prepare(runtime: runtime, settings: settings) else {
                if !Task.isCancelled { errorMessage = server.actionError ?? "Yank couldn’t switch to your server. Try again." }
                return
            }
            await server.joinWithRecoveryKey(address: address, key: recoveryKey)
            guard !Task.isCancelled else { return }
            if IOSServerAccess.isActive(server) {
                IOSMotion.successFeedback(enabled: settings.hapticsEnabled)
                restored()
            } else {
                IOSMotion.warningFeedback(enabled: settings.hapticsEnabled)
                errorMessage = server.setupIssue?.message ?? server.actionError ?? "Yank couldn’t restore your clips. Try again."
            }
        }
    }

    private func cancel() {
        restoring?.cancel()
        close()
    }
}
