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

/// What the Add device screen did once it closed.
enum IOSAddDeviceResult {
    case deviceAdded
    case accountCreated
}

/// Add device: scan the code (or paste the link) from the device that is already signed in.
struct IOSAddDeviceView: View {
    let runtime: IOSAppRuntime
    let settings: IOSSettings
    let close: () -> Void
    let finished: (IOSAddDeviceResult) -> Void

    private enum Step {
        case scanning
        case waiting(result: IOSAddDeviceResult)
    }

    @State private var step = Step.scanning
    @State private var notice: String?
    @State private var attempt = 0
    @State private var joining: Task<Void, Never>?
    @State private var cameraAvailable: Bool?

    private var server: ServerSyncController? { runtime.serverSync }

    private var isActive: Bool { server.map(IOSServerAccess.isActive) ?? false }

    var body: some View {
        Group {
            if case .waiting(let result) = step {
                IOSAddDeviceConfirm(state: confirmation(for: result), close: cancel)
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
        .onChange(of: isActive) { _, active in
            if active, case .waiting(let result) = step { complete(result) }
        }
        .onChange(of: server?.setupIssue) { _, issue in
            if let issue { fail(issue.message) }
        }
        .onChange(of: server?.actionError) { _, message in
            if let message { fail(message) }
        }
    }

    private func confirmation(for result: IOSAddDeviceResult) -> IOSAddDeviceConfirm.State {
        if result == .accountCreated { return .settingUp }
        if let check = server?.pairingCheck { return .check(check.display) }
        if let typed = server?.pairingConfirmation { return .typed(typed.text) }
        return .waiting
    }

    private func join(_ link: IOSScannedLink) {
        guard joining == nil else { return }
        guard let server else {
            fail("Sync storage is unavailable. Try again.")
            return
        }
        server.clearActionError()
        switch link {
        case .pairing: step = .waiting(result: .deviceAdded)
        case .invite: step = .waiting(result: .accountCreated)
        }
        joining = Task {
            defer { joining = nil }
            guard await IOSServerAccess.prepare(runtime: runtime, settings: settings) else {
                if !Task.isCancelled { fail(server.actionError ?? "Yank couldn’t switch to your server. Try again.") }
                return
            }
            switch link {
            case .pairing(let address, let code):
                await server.joinWithCode(address: address.text, code: code)
            case .invite(let invite):
                if !invite.headers.isEmpty { _ = await server.saveRequestHeaders(invite.headers, for: invite.address) }
                await server.createAccount(address: invite.address.text, enrollmentToken: invite.token)
            }
            guard !Task.isCancelled, case .waiting(let result) = step else { return }
            if isActive {
                complete(result)
            } else if let message = server.setupIssue?.message ?? server.actionError {
                fail(message)
            }
        }
    }

    private func complete(_ result: IOSAddDeviceResult) {
        guard case .waiting = step else { return }
        step = .scanning
        IOSMotion.successFeedback(enabled: settings.hapticsEnabled)
        finished(result)
    }

    private func fail(_ message: String) {
        guard case .waiting = step else { return }
        IOSMotion.warningFeedback(enabled: settings.hapticsEnabled)
        step = .scanning
        notice = message
        attempt &+= 1
        Task { await server?.cancelPairing() }
    }

    private func cancel() {
        joining?.cancel()
        Task { await server?.cancelPairing() }
        close()
    }
}

/// Shown while the other device approves: the number or code to compare there.
private struct IOSAddDeviceConfirm: View {
    enum State {
        case waiting
        case check(String)
        case typed(String)
        case settingUp
    }

    let state: State
    let close: () -> Void

    @ScaledMetric(relativeTo: .title) private var codeSize = 28.0
    @ScaledMetric(relativeTo: .largeTitle) private var checkSize = 48.0

    var body: some View {
        VStack(spacing: 0) {
            IOSAddDeviceHeader(close: close)
            Spacer()
            VStack(spacing: Space.md) {
                if case .settingUp = state {
                    ProgressView()
                } else {
                    Text("Confirm on your other device")
                        .font(.yank(.title3, weight: .semibold))
                    detail
                }
            }
            .multilineTextAlignment(.center)
            .padding(.horizontal, Space.xl)
            Spacer()
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemBackground).ignoresSafeArea())
    }

    @ViewBuilder private var detail: some View {
        switch state {
        case .waiting, .settingUp:
            ProgressView().padding(.top, Space.xl)
        case .check(let digits):
            Text("It shows the same number.")
                .font(.yank(.body))
                .foregroundStyle(.secondary)
            Text(digits)
                .font(.system(size: checkSize, weight: .semibold).monospacedDigit())
                .padding(.top, Space.xl)
                .accessibilityLabel(digits.map(String.init).joined(separator: " "))
        case .typed(let code):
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
        server.clearActionError()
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
