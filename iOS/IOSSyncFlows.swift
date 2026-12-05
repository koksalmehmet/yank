// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Accessibility
import SwiftUI
import UniformTypeIdentifiers

enum IOSSyncFlow: Equatable {
    case switchRoute(from: SyncRoute, to: SyncRoute)
    case addDevice(address: String, code: String, expires: Date, now: Date?, approved: Bool)
    case join(code: String, expires: Date, now: Date?)
    case removeDevice
    case changeKey(ServerSyncKeyChangePresentation)
    case recovery(address: String, key: String, afterKeyChange: Bool)

    func title(deviceName: String) -> String {
        switch self {
        case .switchRoute(_, let destination):
            switch destination {
            case .icloud: "Switch to iCloud?"
            case .yourServer: "Continue to server setup?"
            case .off: "Turn off sync?"
            }
        case .addDevice: "Add a Device"
        case .join: "Add \(IOSDeviceWords.thisDevice(named: deviceName))"
        case .removeDevice: "Change the account key for every device?"
        case .changeKey: "Changing the Account Key"
        case .recovery: "Recovery Key"
        }
    }
}

struct IOSSyncFlowPage: View {
    private static let recoveryKeyPasteboardExpiry: TimeInterval = 120
    private static let progressAnnouncementInterval: TimeInterval = 5
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @ScaledMetric(relativeTo: .title3) private var largeCodeSize = 24.0
    @ScaledMetric(relativeTo: .body) private var pairingCodeSize = 16.0
    private enum Field { case confirmation }
    @FocusState private var focusedField: Field?
    @State private var lastProgressAnnouncement: Date?
    @State private var copiedUntil: Date?

    let flow: IOSSyncFlow
    let theme: AppTheme
    var hapticsEnabled: Bool = true
    @Binding var confirmation: String
    let mismatch: Bool
    let busy: Bool
    let actionError: String?
    let cancel: () -> Void
    let primary: () -> Void
    let regenerate: () -> Void
    let confirmationEdited: () -> Void

    var body: some View {
        NavigationStack {
            content
                .navigationTitle(flow.title(deviceName: IOSDeviceWords.name))
                .navigationBarTitleDisplayMode(.inline)
                .toolbarBackground(Color.yankSurface, for: .navigationBar)
                .toolbarBackground(.visible, for: .navigationBar)
        }
        .interactiveDismissDisabled()
        .tint(IOSSyncColors.ink)
        .onChange(of: mismatch) { _, mismatch in
            if mismatch { focusedField = .confirmation }
        }
    }

    @ViewBuilder
    private var content: some View {
        switch flow {
        case .switchRoute(let leaving, let destination):
            IOSSyncPageLayout(centered: true) {
                note(Self.switchNote(from: leaving, to: destination, deviceName: IOSDeviceWords.name))
                errorLine
            } bar: {
                HStack(spacing: Space.sm) {
                    cancelButton
                    Button(Self.switchButton(destination), action: primary)
                        .buttonStyle(IOSSyncButtonStyle(kind: destination == .off ? .destructive : .primary, theme: theme))
                        .keyboardShortcut(.defaultAction)
                        .disabled(busy)
                }
            }
        case .addDevice(let address, let code, let expires, let fixedClock, let approved):
            TimelineView(.periodic(from: .now, by: 1)) { context in
                addDevice(address: address, code: code, expires: expires, now: fixedClock ?? context.date,
                          approved: approved)
            }
        case .join(let code, let expires, let fixedClock):
            TimelineView(.periodic(from: .now, by: 1)) { context in
                join(code: code, expires: expires, now: fixedClock ?? context.date)
            }
        case .removeDevice:
            IOSSyncPageLayout(centered: true) {
                note("This changes your account key. Your other devices stop syncing until you add them again, and you get a new recovery key.")
                errorLine
            } bar: {
                HStack(spacing: Space.sm) {
                    cancelButton
                    Button("Change Key", role: .destructive, action: primary)
                        .buttonStyle(IOSSyncButtonStyle(kind: .destructive, theme: theme))
                        .disabled(busy)
                }
            }
        case .changeKey(let change):
            keyChange(change)
        case .recovery(let address, let key, let afterKeyChange):
            recovery(address: address, key: key, afterKeyChange: afterKeyChange)
        }
    }

    private func addDevice(address: String, code: String, expires: Date, now: Date,
                           approved: Bool) -> some View {
        let expired = now >= expires
        let validToSubmit = !expired && !approved && !busy && !confirmation.isEmpty
        return IOSSyncPageLayout(centered: false) {
            VStack(spacing: Space.sm) {
                Text("Pairing code").font(.yank(.footnote))
                codeText("Pairing code", code: code, groupsPerLine: 6, size: pairingCodeSize)
                SyncPairingQRCode(text: YankSyncPresentation.qrText(address: address, code: code))
                Text(expired ? "Expired" : "Expires in \(countdown(to: expires, from: now))")
                    .font(.yank(.footnote))
                    .foregroundStyle(secondary)
                    .onChange(of: expired) { _, expired in
                        if expired {
                            focusedField = nil
                            AccessibilityNotification.Announcement("Expired").post()
                        }
                    }
            }
            IOSSyncField(title: "Confirmation from the new device", text: $confirmation, code: true,
                         issue: mismatch && !expired ? "That confirmation does not match." : nil,
                         focus: $focusedField, field: .confirmation,
                         submit: { if validToSubmit { primary() } }, edited: confirmationEdited)
                .disabled(expired || approved)
            if approved { note("Waiting for the new device…") }
            errorLine
        } bar: {
            HStack(spacing: Space.sm) {
                cancelButton
                if expired {
                    Button("New Code", action: regenerate)
                        .buttonStyle(IOSSyncButtonStyle())
                        .disabled(busy)
                } else {
                    Button("Add Device", action: primary)
                        .buttonStyle(IOSSyncButtonStyle(kind: .primary, theme: theme))
                        .disabled(!validToSubmit)
                }
            }
        }
    }

    private func join(code: String, expires: Date, now: Date) -> some View {
        let expired = now >= expires
        let message = "No answer from the other device."
        return IOSSyncPageLayout(centered: true) {
            VStack(spacing: Space.sm) {
                Text("Confirmation").font(.yank(.footnote))
                codeText("Confirmation", code: code, groupsPerLine: 4, size: largeCodeSize)
                HStack(spacing: Space.xs) {
                    if !expired {
                        if reduceMotion {
                            Image(systemName: "circle.dotted").accessibilityHidden(true)
                        } else {
                            ProgressView().controlSize(.small).accessibilityHidden(true)
                        }
                    }
                    Text(expired ? message : "Waiting · expires in \(countdown(to: expires, from: now))")
                        .font(.yank(.footnote))
                        .foregroundStyle(secondary)
                }
                .onChange(of: expired) { _, expired in
                    if expired { AccessibilityNotification.Announcement(message).post() }
                }
            }
            note("Type it on the device that showed the pairing code.")
            errorLine
        } bar: {
            Button(expired ? "Close" : "Cancel", action: cancel)
                .buttonStyle(IOSSyncButtonStyle())
                .keyboardShortcut(.cancelAction)
                .disabled(busy)
        }
    }

    private func recovery(address: String, key: String, afterKeyChange: Bool) -> some View {
        ZStack {
            IOSSyncPageLayout(centered: true) {
                codeText("Recovery key", code: key, groupsPerLine: 3, size: largeCodeSize)
                note("Save it now: it is not shown again. Anyone who has it can read everything you sync, and a new device can join with it alone.")
                if afterKeyChange {
                    note("Save this key. On a Mac signed in to this account, shared libraries need a new invite and passkeys need to be added again.")
                }
                errorLine
            } bar: {
                HStack(spacing: Space.sm) {
                    Button(copiedUntil == nil ? "Copy Key" : "Copied") {
                        UIPasteboard.general.setItems([[
                            UTType.plainText.identifier: "Yank recovery key for \(address)\n\(YankSyncPresentation.groupedCode(key))",
                            ConcealedPasteboardType.concealed: "",
                            ConcealedPasteboardType.transient: ""
                        ]], options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(Self.recoveryKeyPasteboardExpiry)])
                        copiedUntil = Date().addingTimeInterval(SyncCopy.recoveryKeyCopiedDuration)
                        AccessibilityNotification.Announcement("Copied").post()
                    }
                    .buttonStyle(IOSSyncButtonStyle())
                    .task(id: copiedUntil) {
                        guard let deadline = copiedUntil else { return }
                        do {
                            try await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow)))
                            if copiedUntil == deadline { copiedUntil = nil }
                        } catch is CancellationError {
                            return
                        } catch {
                            copiedUntil = nil
                        }
                    }
                    IOSHoldConfirmButton(title: "Hold to Confirm", theme: theme, hapticsEnabled: hapticsEnabled, action: primary)
                        .disabled(busy)
                }
            }
            .iosAppLockReveal(sequence: IOSAppLock.shared.unlockSequence)
            .accessibilityHidden(IOSAppLock.shared.isLocked)

            if IOSAppLock.shared.isLocked {
                IOSAppLockOverlay(
                    theme: theme,
                    isAuthenticating: IOSAppLock.shared.isAuthenticating,
                    errorMessage: IOSAppLock.shared.errorMessage
                ) {
                    Task { await IOSAppLock.shared.unlock(reason: "Unlock Yank to view your recovery key") }
                }
            }
        }
    }

    private func keyChange(_ change: ServerSyncKeyChangePresentation) -> some View {
        IOSSyncPageLayout(centered: true) {
            switch change {
            case .progress(let message, let fraction):
                progress(message, fraction: fraction)
            case .finishing:
                progress("Finishing…", fraction: 1)
            case .cancelling:
                note("Cancelling…")
            case .failed:
                note("The account key was not changed.")
            }
            errorLine
        } bar: {
            switch change {
            case .progress:
                cancelButton
            case .failed:
                Button("Close", action: cancel).buttonStyle(IOSSyncButtonStyle())
            case .finishing, .cancelling:
                EmptyView()
            }
        }
    }

    private func progress(_ message: String, fraction: Double) -> some View {
        VStack(spacing: Space.sm) {
            note(message).accessibilityHidden(true)
            GeometryReader { geometry in
                Capsule()
                    .fill(contrast == .increased ? IOSSyncColors.edge(contrast) : .yankSubtleFill)
                    .overlay(alignment: .leading) {
                        Capsule()
                            .fill(secondary)
                            .frame(width: geometry.size.width * min(1, max(0, fraction)))
                    }
            }
            .frame(height: Space.xs)
        }
        .accessibilityRepresentation {
            ProgressView(value: fraction) { Text("Changing the account key") }
                .accessibilityValue("\(message), \(fraction.formatted(.percent.precision(.fractionLength(0))))")
        }
        .onChange(of: message) { _, value in
            let now = Date()
            if lastProgressAnnouncement.map({ now.timeIntervalSince($0) >= Self.progressAnnouncementInterval }) ?? true {
                AccessibilityNotification.Announcement(value).post()
                lastProgressAnnouncement = now
            }
        }
    }

    private func countdown(to expires: Date, from now: Date) -> String {
        let seconds = max(0, Int(ceil(expires.timeIntervalSince(now))))
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    private func codeText(_ label: String, code: String, groupsPerLine: Int, size: CGFloat) -> some View {
        ViewThatFits(in: .horizontal) {
            SyncCodeText(label: label, code: code, groupsPerLine: groupsPerLine,
                         pointSize: size, lineHeight: size + Space.sm)
                .fixedSize(horizontal: true, vertical: false)
            SyncCodeText(label: label, code: code, groupsPerLine: 1,
                         pointSize: size, lineHeight: size + Space.sm)
        }
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.yank(.footnote))
            .foregroundStyle(secondary)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var errorLine: some View {
        if let actionError {
            Text(actionError)
                .font(.yank(.footnote))
                .foregroundStyle(Color.yankDanger)
                .multilineTextAlignment(.center)
        }
    }

    private var secondary: Color { contrast == .increased ? IOSSyncColors.ink : IOSSyncColors.secondary }

    private static func switchButton(_ destination: SyncRoute) -> String {
        switch destination {
        case .icloud: "Switch to iCloud"
        case .yourServer: "Continue to Server Setup"
        case .off: "Turn Off Sync"
        }
    }

    private static func switchNote(from leaving: SyncRoute, to destination: SyncRoute, deviceName: String) -> String {
        let device = IOSDeviceWords.onThisDevice(named: deviceName)
        switch (leaving, destination) {
        case (.icloud, .off):
            return "Sync turns off. Clips stay on \(device). They stop updating on your other devices."
        case (.icloud, .yourServer):
            return "Sync moves from iCloud to your server. Clips stay on \(device) until the server account is set up."
        case (.yourServer, .off):
            return "This \(deviceName) leaves the server account. Clips stay on \(device). Other devices keep syncing until you change the account key."
        case (.yourServer, .icloud):
            return "Sync moves from your server to iCloud. This \(deviceName) leaves the server account. Clips stay on \(device)."
        default:
            return "Sync changes from \(leaving.label) to \(destination.label). Clips stay on \(device)."
        }
    }

    private var cancelButton: some View {
        Button("Cancel", action: cancel)
            .buttonStyle(IOSSyncButtonStyle())
            .keyboardShortcut(.cancelAction)
            .disabled(busy)
    }
}

private struct IOSHOLDConfig {
    static let holdDuration = 0.9
}

private struct IOSHOLDProgressFill: View {
    let progress: CGFloat

    var body: some View {
        GeometryReader { geometry in
            Rectangle()
                .fill(.primary.opacity(0.18))
                .frame(width: geometry.size.width * progress)
                .frame(maxWidth: .infinity, alignment: .leading)
                .clipShape(Capsule())
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

private struct IOSHoldConfirmButton: View {
    let title: String
    let theme: AppTheme
    let hapticsEnabled: Bool
    let action: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled
    @State private var holding = false
    @State private var progress: CGFloat = 0
    @State private var holdTask: Task<Void, Never>?

    var body: some View {
        Button(title, action: confirmNow)
            .buttonStyle(IOSSyncButtonStyle(kind: .primary, theme: theme))
            .overlay { IOSHOLDProgressFill(progress: progress) }
            .overlay { holdTarget }
            .accessibilityHint("Hold to confirm you saved the recovery key.")
            .onChange(of: isEnabled) { _, enabled in
                if !enabled { reset() }
            }
            .onDisappear(perform: reset)
    }

    private var holdTarget: some View {
        GeometryReader { geometry in
            let bounds = CGRect(origin: .zero, size: geometry.size)
            Color.clear
                .contentShape(Capsule())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            if bounds.contains(value.location) {
                                startHold()
                            } else {
                                reset()
                            }
                        }
                        .onEnded { _ in
                            reset()
                        }
                )
                .accessibilityHidden(true)
        }
    }

    private func startHold() {
        guard isEnabled, !holding else { return }
        holding = true
        IOSMotion.lightImpact(enabled: hapticsEnabled)
        withAnimation(reduceMotion ? nil : .linear(duration: IOSHOLDConfig.holdDuration)) {
            progress = 1
        }
        holdTask = Task { @MainActor in
            do {
                try await Task.sleep(for: .seconds(IOSHOLDConfig.holdDuration))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            confirmNow()
        }
    }

    private func confirmNow() {
        guard isEnabled else { return }
        reset()
        action()
    }

    private func reset() {
        holdTask?.cancel()
        holdTask = nil
        holding = false
        withAnimation(nil) { progress = 0 }
    }
}
