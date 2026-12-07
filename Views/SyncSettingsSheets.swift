// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Accessibility
import AppKit
import SwiftUI

enum SyncSheetWidth {
    static let standard: CGFloat = 520
    static let confirmation: CGFloat = 380
}

struct SyncSheet<Content: View>: View {
    let title: String
    var alignment: HorizontalAlignment = .leading
    var width: CGFloat = SyncSheetWidth.standard
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: alignment, spacing: Space.md) {
            Text(title)
                .font(.system(size: TypeScale.input, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            content
        }
        .padding(Space.xxl)
        .frame(width: width)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
        .accessibilityAddTraits(.isModal)
        .onAppear { AccessibilityNotification.ScreenChanged().post() }
    }
}

/// The six digits both devices show, as the confirmation boards draw them.
private struct SyncPairingNumber: View {
    private static let size: CGFloat = 22
    private static let tracking: CGFloat = 3.5
    private static let padding: CGFloat = 16

    let check: SyncPairingCheck

    var body: some View {
        Text(check.display)
            .font(.system(size: Self.size, weight: .semibold).monospacedDigit())
            .tracking(Self.tracking)
            .frame(maxWidth: .infinity)
            .padding(.vertical, Self.padding)
            .background(Color.yankSurface, in: RoundedRectangle(cornerRadius: Radius.md))
            .accessibilityLabel("Number to compare")
            .accessibilityValue(Text(check.digits).speechSpellsOutCharacters())
    }
}

/// Both devices ask for the same check, so the question reads the same on each.
private struct SyncPairingQuestion: View {
    var body: some View {
        Text("Check that it shows the same number.")
            .font(.system(size: TypeScale.body))
            .fixedSize(horizontal: false, vertical: true)
    }
}

struct SyncSwitchRouteSheet: View {
    let source: SyncRoute
    let destination: SyncRoute
    let cancel: () -> Void
    let confirm: () -> Void

    var body: some View {
        SyncSheet(title: Self.title(from: source, to: destination)) {
            Text(source == .icloud
                ? "This Mac stops syncing through iCloud, and its clips stay on this Mac."
                : "This Mac leaves the account. Your clips stay on this Mac. To sync again, add it with a pairing code or your recovery key.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                Button(actionTitle, action: confirm)
                    .buttonStyle(.borderedProminent)
                    .tint(AppTheme.active.color)
                    .foregroundStyle(AppTheme.active.onAccent)
                    .keyboardShortcut(.defaultAction)
            }
        }
    }

    static func title(from source: SyncRoute, to destination: SyncRoute) -> String {
        let current = source == .icloud ? "iCloud" : "your server"
        return switch destination {
        case .off: "Turn off sync with \(current)?"
        case .icloud: "Switch from \(current) to iCloud?"
        case .yourServer: "Switch from \(current) to your server?"
        }
    }

    private var actionTitle: String {
        switch destination {
        case .off: "Turn off sync"
        case .icloud: "Use iCloud"
        case .yourServer: "Use your server"
        }
    }
}

struct SyncAddDeviceSheet: View {
    let link: String
    let expires: Date
    /// The device that asked to join, once one did.
    let candidate: SyncPairingCandidate?
    /// The six digits the other device shows too, once this device answered it.
    let check: SyncPairingCheck?
    let mismatch: Bool
    let busy: Bool
    let approved: Bool
    let cancel: () -> Void
    let regenerate: () -> Void
    let confirm: () -> Void

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let seconds = remainingSeconds(until: expires, at: context.date)
            let expired = seconds == 0 && !approved
            Group {
                if let check, let candidate, !approved, !expired {
                    confirmation(candidate: candidate, check: check)
                } else {
                    card(seconds: seconds, expired: expired)
                }
            }
            .onChange(of: expired) { _, expired in
                if expired { AccessibilityNotification.Announcement("Expired").post() }
            }
        }
    }

    private func card(seconds: Int, expired: Bool) -> some View {
        SyncSheet(title: "Add device", alignment: .center) {
            if !expired && !approved {
                SyncPairingQRCode(text: link)
                    .colorMultiply(.black)
                    .padding(Space.md)
                    .background(.white, in: RoundedRectangle(cornerRadius: Radius.sm))
                Text("Scan it with Yank on the other device, or open the link there.")
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                SyncPairingCopyButton(text: link, title: "Copy link")
            }
            Text(status(seconds: seconds, expired: expired))
                .font(.system(size: TypeScale.caption))
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel", action: cancel)
                    .keyboardShortcut(.cancelAction)
                    .disabled(busy)
                if expired {
                    Button("New code", action: regenerate)
                        .buttonStyle(.borderedProminent)
                        .tint(Color.yankAmber)
                        .foregroundStyle(Color.yankAmberInk)
                        .disabled(busy)
                }
            }
        }
    }

    private func confirmation(candidate: SyncPairingCandidate, check: SyncPairingCheck) -> some View {
        SyncSheet(title: "Add “\(candidate.name)”?", width: SyncSheetWidth.confirmation) {
            SyncPairingQuestion()
            SyncPairingNumber(check: check)
            if mismatch {
                Text("That didn’t match. Start again.").foregroundStyle(Color.yankDanger)
            }
            HStack {
                Spacer()
                Button("Don’t add", action: cancel)
                    .keyboardShortcut(.cancelAction)
                    .disabled(busy)
                Button("Add device", action: confirm)
                    .buttonStyle(.borderedProminent)
                    .tint(Color.yankAmber)
                    .foregroundStyle(Color.yankAmberInk)
                    .keyboardShortcut(.defaultAction)
                    .disabled(busy)
            }
        }
    }

    private func status(seconds: Int, expired: Bool) -> String {
        if approved { return "Waiting for the other device" }
        if expired { return "Expired" }
        return "Waiting for the other device · expires in \(minutesAndSeconds(seconds))"
    }
}

struct SyncJoinSheet: View {
    /// Pairing 1: the confirmation to type on the device that showed the code.
    var confirmation: String?
    /// Pairing 2: the digits the other device shows too.
    var check: SyncPairingCheck?
    var expires: Date?
    let cancel: () -> Void

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let seconds = expires.map { remainingSeconds(until: $0, at: context.date) }
            let noAnswer = seconds == 0
            SyncSheet(title: "Add this Mac", alignment: check == nil ? .center : .leading,
                      width: check == nil ? SyncSheetWidth.standard : SyncSheetWidth.confirmation) {
                if let check {
                    SyncPairingQuestion()
                    SyncPairingNumber(check: check)
                } else if let confirmation {
                    SyncCodeText(label: "Confirmation", code: confirmation, groupsPerLine: 4, pointSize: TypeScale.stat)
                    if !noAnswer {
                        SyncPairingCopyButton(text: confirmation, title: "Copy")
                        Text("Enter this confirmation on the device that showed the pairing code.")
                            .foregroundStyle(.secondary)
                    }
                }
                if let seconds {
                    Text(noAnswer ? "No answer from the other device." : "Waiting · expires in \(minutesAndSeconds(seconds))")
                        .font(.system(size: TypeScale.caption))
                        .foregroundStyle(.secondary)
                }
                Button(noAnswer ? "Close" : "Cancel", action: cancel)
                    .keyboardShortcut(.cancelAction)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .onChange(of: noAnswer) { _, noAnswer in
                if noAnswer { AccessibilityNotification.Announcement("No answer from the other device.").post() }
            }
        }
    }
}

private struct SyncPairingCopyButton: View {
    let text: String
    let title: String
    @State private var status: String?

    var body: some View {
        Button(status ?? title) {
            let copied = SyncRecoveryKeyPasteboard.copy(text) != nil
            status = copied ? "Copied" : "Could not copy"
            if let status { AccessibilityNotification.Announcement(status).post() }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .task(id: status) {
            guard status != nil else { return }
            do {
                try await Task.sleep(for: .seconds(SyncCopy.recoveryKeyCopiedDuration))
                status = nil
            } catch is CancellationError {
                return
            } catch {
                Log.app.error("Could not reset pairing copy feedback: \(error.localizedDescription)")
            }
        }
    }
}

struct SyncRecoveryKeySheet: View {
    private static let savedKeyPrefix = "Yank recovery key for "
    private static let groupsPerLine = 3
    @State private var copiedAt: Date?
    @State private var copyFailed = false

    let address: String
    let key: String
    var busy = false
    var afterKeyChange = false
    let cancel: () -> Void
    let confirm: () -> Void

    private var appLock: AppLockController { AppLockController.shared }

    var body: some View {
        SyncSheet(title: "Save your recovery key") {
            if appLock.isLocked {
                AppLockPromptView(
                    title: "Unlock to view recovery key",
                    isAuthenticating: appLock.isAuthenticating,
                    errorMessage: appLock.errorMessage
                ) {
                    Task { await appLock.unlock(reason: "unlock your recovery key") }
                }
                .frame(minHeight: 160)
                cancelButton.frame(maxWidth: .infinity, alignment: .trailing)
            } else {
                Group {
                    Text(afterKeyChange
                         ? "Your recovery key changed. Save the new one."
                         : "It is the only way back if you lose every device. Yank shows it once.")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    SyncCodeText(label: "Recovery key", code: key, groupsPerLine: Self.groupsPerLine, pointSize: 22, lineHeight: 32)
                        .padding(Space.sm)
                        .background(.background, in: RoundedRectangle(cornerRadius: Radius.sm))
                    if afterKeyChange {
                        Text(SyncCopy.keyChangeLibraries)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    HStack(alignment: .top, spacing: Space.sm) {
                        Button(copiedAt == nil ? "Copy" : "Copied", action: copy)
                            .onKeyPress(.return, phases: .all) { _ in .handled }
                        if copyFailed {
                            Text("Could not copy recovery key").foregroundStyle(Color.yankDanger)
                        }
                        Spacer()
                        cancelButton
                        YankSyncHoldButton(action: confirm)
                            .disabled(busy)
                    }
                    Text("Copying keeps it out of your history.")
                        .font(.system(size: TypeScale.caption))
                        .foregroundStyle(.secondary)
                }
                .appLockReveal(sequence: appLock.unlockSequence)
            }
        }
        .onAppear { appLock.checkIdleExpiry() }
        .task(id: copiedAt) {
            guard let copiedAt else { return }
            do {
                try await Task.sleep(for: .seconds(SyncCopy.recoveryKeyCopiedDuration))
            } catch {
                return
            }
            if self.copiedAt == copiedAt { self.copiedAt = nil }
        }
    }

    private var cancelButton: some View {
        Button("Cancel", action: cancel)
            .keyboardShortcut(.cancelAction)
            .disabled(busy)
    }

    static func savedKey(in text: String) -> (address: String, key: String)? {
        let lines = text.split(maxSplits: 1, whereSeparator: \.isNewline)
        guard lines.count == 2, lines[0].hasPrefix(savedKeyPrefix) else { return nil }
        let address = String(lines[0].dropFirst(savedKeyPrefix.count))
        return (address, String(lines[1]))
    }

    private func copy() {
        let text = "\(Self.savedKeyPrefix)\(address)\n\(YankSyncPresentation.groupedCode(key))"
        copiedAt = SyncRecoveryKeyPasteboard.copy(text)
        copyFailed = copiedAt == nil
        if copyFailed {
            if SettingsManager.shared.soundEffectsEnabled { NSSound.beep() }
            AccessibilityNotification.Announcement("Could not copy recovery key").post()
        } else {
            Feedback.emit(.capture, allowsSound: false)
            AccessibilityNotification.Announcement("Recovery key copied").post()
        }
    }
}

struct SyncChangeAccountKeySheet: View {
    let cancel: () -> Void
    let confirm: () -> Void
    static let title = "Change the key for the whole account?"

    var body: some View {
        SyncSheet(title: Self.title) {
            Text("Every other device stops syncing until you pair it again. You’ll get a new recovery key.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                Button("Change account key", role: .destructive, action: confirm)
                    .onKeyPress(.return, phases: .all) { _ in .handled }
            }
        }
    }
}

extension SyncServerDevice {
    /// A device with no wrap key cannot receive a new account key, so removing another device leaves it behind.
    var needsPairingAfterKeyChange: Bool { wrapKey == nil || mac == nil }
}

struct SyncRemoveDeviceSheet: View {
    let name: String
    /// Devices on an old version, which cannot get the new key and must pair again afterwards.
    let pairAgain: [String]
    let busy: Bool
    let cancel: () -> Void
    let confirm: () -> Void

    var body: some View {
        SyncSheet(title: "Remove \(name)?") {
            Text("It stops syncing. Yank changes the account key, and your other devices keep working.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if !pairAgain.isEmpty {
                Text("\(ListFormatter.localizedString(byJoining: pairAgain)) \(pairAgain.count == 1 ? "is" : "are") on an old version and must pair again.")
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Cancel", action: cancel)
                    .keyboardShortcut(.cancelAction)
                    .disabled(busy)
                Button("Remove", role: .destructive, action: confirm)
                    .keyboardShortcut(.defaultAction)
                    .disabled(busy)
            }
        }
    }
}

struct SyncConnectSheet: View {
    @Binding var text: String
    let problem: String?
    let busy: Bool
    let back: () -> Void
    let connect: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        SyncSheet(title: "Connect to your Yank server") {
            VStack(alignment: .leading, spacing: Space.xs) {
                Text("Invite link").font(.system(size: TypeScale.caption)).foregroundStyle(.secondary)
                TextField("Invite link", text: $text, prompt: Text("https://"))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .disableAutocorrection(true)
                    .focused($focused)
                    .onSubmit(connect)
                Text("Whoever runs the server sends this link. It works once.")
                    .font(.system(size: TypeScale.caption))
                    .foregroundStyle(.secondary)
                if let problem {
                    Text(problem).foregroundStyle(Color.yankDanger).fixedSize(horizontal: false, vertical: true)
                }
            }
            .disabled(busy)
            HStack {
                Spacer()
                Button("Back", action: back)
                    .keyboardShortcut(.cancelAction)
                    .disabled(busy)
                Button("Connect", action: connect)
                    .buttonStyle(.borderedProminent)
                    .tint(Color.yankAmber)
                    .foregroundStyle(Color.yankAmberInk)
                    .keyboardShortcut(.defaultAction)
                    .disabled(busy || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .task { focused = true }
    }
}

struct SyncICloudAddSheet: View {
    let done: () -> Void

    var body: some View {
        SyncSheet(title: "iPhone, iPad or another Mac") {
            Text("On the other device, sign in with the same Apple Account and open Yank. It joins on its own.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button("Done", action: done)
                .buttonStyle(.borderedProminent)
                .tint(Color.yankAmber)
                .foregroundStyle(Color.yankAmberInk)
                .keyboardShortcut(.defaultAction)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }
}

struct SyncKeyChangeSheet: View {
    let status: String
    let progress: Double
    var action: Action? = nil

    struct Action {
        let title: String
        let perform: () -> Void
    }

    var body: some View {
        SyncSheet(title: "Changing the Account Key") {
            ProgressView(value: progress) { Text(status) }
                .accessibilityLabel("Changing the account key")
                .accessibilityValue("\(progress.formatted(.percent.precision(.fractionLength(0)))), \(status)")
            if let action {
                Button(action.title, action: action.perform)
                    .keyboardShortcut(.cancelAction)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
    }
}

struct SyncKeyChangeFailureSheet: View {
    let close: () -> Void

    var body: some View {
        SyncSheet(title: "Changing the Account Key") {
            Text("The account key was not changed.").foregroundStyle(.secondary)
            Button("Close", action: close)
                .keyboardShortcut(.cancelAction)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }
}

/// A value shown once, with a button that copies it.
struct SyncCopyRow: View {
    let label: String
    let value: String
    var primary = true
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xxs) {
            Text(label)
                .font(.system(size: TypeScale.caption, weight: .semibold))
                .foregroundStyle(.secondary)
            HStack(spacing: Space.sm) {
                Text(value)
                    .font(.system(size: TypeScale.caption, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, Space.sm)
                    .padding(.vertical, Space.xs)
                    .background(Color.yankSubtleFill, in: RoundedRectangle(cornerRadius: Radius.sm))
                if primary {
                    Button(copied ? "Copied" : "Copy", action: copy)
                        .buttonStyle(.borderedProminent)
                        .accessibilityLabel("Copy \(label)")
                } else {
                    Button(copied ? "Copied" : "Copy", action: copy)
                        .buttonStyle(.bordered)
                        .accessibilityLabel("Copy \(label)")
                }
            }
        }
    }

    private func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
        copied = true
        Feedback.emit(.capture, allowsSound: false)
    }
}

struct SyncNewTokenSheet: View {
    let serverAddress: String
    let create: (String, SyncInboxTokenKind) async -> SyncIssuedInboxToken?
    let close: () -> Void

    @FocusState private var nameFocused: Bool
    @State private var name = ""
    @State private var kind: SyncInboxTokenKind = .webhook
    @State private var creating = false
    @State private var created: SyncIssuedInboxToken?

    private var sendKeyHelp: String {
        switch kind {
        case .webhook: "Use with yank-send to encrypt and send text from webhooks or scripts."
        case .agent: "Use with yank-send mcp so an agent can encrypt and send text to your clipboard."
        case .email: ""
        }
    }

    var body: some View {
        if let created {
            if let sendKey = created.sendKey {
                SyncSheet(title: "Send key created") {
                    Text("Shown once. Save it before closing.")
                        .foregroundStyle(.secondary)
                    SyncCopyRow(label: "Send key", value: sendKey)
                    Text(sendKeyHelp)
                        .font(.system(size: TypeScale.caption))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Spacer()
                        Button("Done", action: close)
                            .keyboardShortcut(.defaultAction)
                    }
                }
            } else {
                SyncSheet(title: "Token created") {
                    Text("Shown once. Save it before closing.")
                        .foregroundStyle(.secondary)
                    SyncCopyRow(label: "Token", value: created.token)
                    SyncCopyRow(label: "Email address", value: "\(serverAddress)/v1/inbox/email", primary: false)
                    HStack {
                        Spacer()
                        Button("Done", action: close)
                            .keyboardShortcut(.defaultAction)
                    }
                }
            }
        } else {
            SyncSheet(title: "New token") {
                LabeledContent("Name") {
                    TextField("Name", text: $name)
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 240)
                        .focused($nameFocused)
                        .onSubmit(submit)
                }
                LabeledContent("Type") {
                    Picker("Type", selection: $kind) {
                        ForEach(SyncInboxTokenKind.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 240)
                }
                HStack {
                    Spacer()
                    Button("Cancel", action: close)
                        .keyboardShortcut(.cancelAction)
                        .disabled(creating)
                    Button(creating ? "Creating…" : "Create", action: submit)
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .disabled(creating || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .onAppear { nameFocused = true }
        }
    }

    private func submit() {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !creating else { return }
        creating = true
        Task {
            let result = await create(trimmed, kind)
            creating = false
            if let result { created = result }
        }
    }
}

struct SyncNewLibrarySheet: View {
    let create: (String) async -> Bool
    let close: () -> Void

    @FocusState private var nameFocused: Bool
    @State private var name = ""
    @State private var creating = false

    var body: some View {
        SyncSheet(title: "New library") {
            LabeledContent("Name") {
                TextField("Name", text: $name)
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 240)
                    .focused($nameFocused)
                    .onSubmit(submit)
            }
            HStack {
                Spacer()
                Button("Cancel", action: close)
                    .keyboardShortcut(.cancelAction)
                    .disabled(creating)
                Button(creating ? "Creating…" : "Create", action: submit)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(creating || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .onAppear { nameFocused = true }
    }

    private func submit() {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !creating else { return }
        creating = true
        Task {
            let ok = await create(trimmed)
            creating = false
            if ok { close() }
        }
    }
}

struct SyncJoinLibrarySheet: View {
    let initialLink: String
    let join: (String) async -> Bool
    let close: () -> Void

    @FocusState private var linkFocused: Bool
    @State private var link: String
    @State private var joining = false

    init(initialLink: String = "", join: @escaping (String) async -> Bool, close: @escaping () -> Void) {
        self.initialLink = initialLink
        self.join = join
        self.close = close
        _link = State(initialValue: initialLink)
    }

    var body: some View {
        SyncSheet(title: "Join library") {
            LabeledContent("Invite link") {
                TextField("Invite link", text: $link)
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 280)
                    .focused($linkFocused)
                    .onSubmit(submit)
            }
            HStack {
                Spacer()
                Button("Cancel", action: close)
                    .keyboardShortcut(.cancelAction)
                    .disabled(joining)
                Button(joining ? "Joining…" : "Join", action: submit)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(joining || link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .onAppear { linkFocused = true }
        .onChange(of: initialLink) { _, next in
            if !next.isEmpty { link = next }
        }
    }

    private func submit() {
        let trimmed = link.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !joining else { return }
        joining = true
        Task {
            let ok = await join(trimmed)
            joining = false
            if ok { close() }
        }
    }
}

struct SyncLibraryInviteSheet: View {
    let libraryName: String
    let link: String
    let close: () -> Void

    @State private var copied = false

    var body: some View {
        SyncSheet(title: "Invite to \(libraryName)") {
            Text("One-time link. Expires in 7 days.")
                .foregroundStyle(.secondary)
            HStack(spacing: Space.sm) {
                Text(link)
                    .font(.system(size: TypeScale.caption, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, Space.sm)
                    .padding(.vertical, Space.xs)
                    .background(Color.yankSubtleFill, in: RoundedRectangle(cornerRadius: Radius.sm))
                Button(copied ? "Copied" : "Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(link, forType: .string)
                    copied = true
                    Feedback.emit(.capture, allowsSound: false)
                }
                .buttonStyle(.borderedProminent)
            }
            HStack {
                Spacer()
                Button("Done", action: close)
                    .keyboardShortcut(.defaultAction)
            }
        }
    }
}

struct SyncConfirmLibraryActionSheet: View {
    let title: String
    let message: String
    let actionTitle: String
    let cancel: () -> Void
    let confirm: () async -> String?

    @State private var working = false
    @State private var error: String?

    var body: some View {
        SyncSheet(title: title) {
            Text(message)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let error {
                Text(error)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Cancel", action: cancel)
                    .keyboardShortcut(.cancelAction)
                    .disabled(working)
                Button(working ? "Working…" : actionTitle, role: .destructive) {
                    guard !working else { return }
                    working = true
                    Task {
                        error = await confirm()
                        working = false
                    }
                }
                .disabled(working)
            }
        }
    }
}

private func remainingSeconds(until expiry: Date, at date: Date) -> Int {
    max(0, Int(ceil(expiry.timeIntervalSince(date))))
}

private func minutesAndSeconds(_ seconds: Int) -> String {
    String(format: "%d:%02d", seconds / 60, seconds % 60)
}
