// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Accessibility
import Observation
import SwiftUI

/// The Devices page: every device on the account, the recovery key, the email switch and the server.
struct IOSSyncSettingsPage: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    let store: ClipStore
    let settings: IOSSettings
    let runtime: IOSAppRuntime?
    /// Starts adding a device: this phone shows its own code, or scans one.
    let addDevice: () -> Void

    @State private var waitingExpanded = false
    @State private var dialog = IOSSyncDialog()
    @State private var appleDevices: [SyncAppleDevice] = []
    @State private var emailKeys: EmailSwitchKeys?
    @State private var browserSaveKey: String?

    private static let upToDate = "Up to date"
    private static let removeSummary = "It stops syncing. Your other devices keep working."
    private static let removeRecoveryKeyLine = "Yank also makes your recovery key. Save it when it appears."

    private var server: ServerSyncController? { runtime?.serverSync }

    private var route: SyncRoute { settings.syncRoute }

    private var isActive: Bool {
        if case .active = server?.accountStatus { return true }
        return false
    }

    private var isRemoved: Bool {
        if case .needsPairingAgain = server?.accountStatus { return true }
        return false
    }

    private var busy: Bool { server?.isPerformingAction == true || runtime?.isChangingSyncRoute == true }

    private var accountBusy: Bool {
        busy || server?.isRestoring == true || (route == .yourServer && server?.acceptsActions == false)
    }

    private var storageError: String? {
        if runtime?.serverSyncStorageError != nil ||
            (route == .yourServer && runtime?.push.isAvailable == true && runtime?.push.storageUnavailable == true) {
            return SyncCopy.secureStorageUnavailable
        }
        if settings.storageUnavailable {
            return "Sync storage is unavailable. Try again."
        }
        return nil
    }

    /// The full-screen step the server is waiting on: the recovery key, or the typed pairing of a server without
    /// pairing 2, which starts by itself and has no button of its own.
    private var flow: IOSSyncFlow? {
        guard let server, route == .yourServer else { return nil }
        if let key = server.recoveryKey {
            return .recovery(address: server.serverAddress, key: key.text)
        }
        if let offer = server.pairingOffer, !server.pairingMatchesDigits {
            return .addDevice(address: offer.address.text, code: offer.code,
                              expires: Date(timeIntervalSince1970: Double(offer.expires)), now: nil,
                              approved: server.pairingApproved)
        }
        if let pairing = server.pairingConfirmation {
            return .join(code: pairing.text, expires: Date(timeIntervalSince1970: Double(pairing.expires)), now: nil)
        }
        return nil
    }

    var body: some View {
        Form {
            switch route {
            case .off:
                localSection(detail: "Clips stay on \(IOSDeviceWords.onThisDevice)")
            case .icloud:
                iCloudSections
            case .yourServer:
                if isRemoved {
                    removedSections
                } else if isActive, let server {
                    activeSections(server)
                } else {
                    localSection(detail: "Clips stay on \(IOSDeviceWords.onThisDevice)")
                }
            }
            if let storageError, route == .yourServer {
                Section {
                    errorText(storageError)
                }
            }
            if let error = dialog.routeError ?? (flow == nil ? server?.actionError : nil), error != storageError {
                Section {
                    errorText(error)
                }
            }
        }
        .navigationTitle("Your devices")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !isRemoved {
                ToolbarItem(placement: .primaryAction) {
                    Button("Add device", action: addDevice)
                        .disabled(runtime == nil || accountBusy)
                }
            }
        }
        .fullScreenCover(isPresented: Binding(get: { flow != nil }, set: { _ in })) {
            IOSSyncFlowHost { flowPage }
        }
        .fullScreenCover(isPresented: Binding(get: { server?.pairingMatchesDigits == true }, set: { _ in })) {
            if let server { IOSAddDeviceHostView(server: server, settings: settings) }
        }
        .sheet(isPresented: Binding(get: { emailKeys != nil }, set: { if !$0 { emailKeys = nil } })) {
            if let emailKeys {
                IOSKeysSheet(
                    title: "Send to Yank by email",
                    footer: "Shown once. Save these before closing.",
                    keys: [
                        IOSKeysSheet.Key(label: "Email intake URL (POST message/rfc822)", value: emailKeys.address),
                        IOSKeysSheet.Key(label: "Email bearer token (YANK_EMAIL_TOKEN)", value: emailKeys.emailToken),
                        IOSKeysSheet.Key(label: "Webhook send key (YANK_SEND_KEY)", value: emailKeys.sendKey),
                    ],
                    close: { self.emailKeys = nil }
                )
            }
        }
        .sheet(isPresented: Binding(get: { browserSaveKey != nil }, set: { if !$0 { browserSaveKey = nil } })) {
            if let browserSaveKey {
                IOSKeysSheet(
                    title: "Save from the browser",
                    footer: "Shown once. Paste it into the extension’s options.",
                    keys: [IOSKeysSheet.Key(label: "Send key for the browser extension", value: browserSaveKey)],
                    close: { self.browserSaveKey = nil }
                )
            }
        }
        .confirmationDialog(
            dialog.removingDevice.map { "Remove \($0.name)?" } ?? "",
            isPresented: Binding(get: { dialog.removingDevice != nil }, set: { if !$0 { dialog.removingDevice = nil } }),
            titleVisibility: .visible,
            presenting: dialog.removingDevice
        ) { device in
            Button("Remove", role: .destructive) { remove(device) }
            Button("Cancel", role: .cancel) {}
        } message: { device in
            Text(removeMessage(for: device))
        }
        .confirmationDialog(
            hasSeparateRecoveryKey ? "Make a new recovery key?" : "Set up a separate recovery key?",
            isPresented: Binding(get: { dialog.makingRecoveryKey }, set: { dialog.makingRecoveryKey = $0 }),
            titleVisibility: .visible
        ) {
            Button(hasSeparateRecoveryKey ? "Make new key" : "Set up") { Task { await server?.makeNewRecoveryKey() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(hasSeparateRecoveryKey ? "The old one stops working." : "Your devices keep working. Yank shows the new key once.")
        }
        .confirmationDialog(
            "Turn off sync with your server?",
            isPresented: Binding(get: { dialog.confirmTurnOff }, set: { dialog.confirmTurnOff = $0 }),
            titleVisibility: .visible
        ) {
            Button("Turn off sync", role: .destructive, action: turnOff)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("\(IOSDeviceWords.thisDevice) leaves the account. Your clips and saved items stay on \(IOSDeviceWords.onThisDevice). To sync again, add it from another device.")
        }
        .confirmationDialog(
            "Turn off sending by email?",
            isPresented: Binding(get: { dialog.showTurnOffEmail }, set: { dialog.showTurnOffEmail = $0 }),
            titleVisibility: .visible
        ) {
            Button("Turn off", role: .destructive) { turnOffEmail() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The email address and the webhook address stop working straight away.")
        }
        .confirmationDialog(
            "Turn off saving from the browser?",
            isPresented: Binding(get: { dialog.showTurnOffBrowserSave }, set: { dialog.showTurnOffBrowserSave = $0 }),
            titleVisibility: .visible
        ) {
            Button("Turn off", role: .destructive) { turnOffBrowserSave() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The send key in the extension stops working straight away.")
        }
        .transaction { if reduceMotion { $0.disablesAnimations = true } }
        .onAppear(perform: refreshAppleDevices)
        .onChange(of: store.syncStatus) { _, _ in refreshAppleDevices() }
        .onChange(of: scenePhase) { _, phase in if phase == .active { refreshAppleDevices() } }
        .onChange(of: server?.pairingApproved) { wasApproved, approved in
            if approved == true && wasApproved != true {
                IOSMotion.successFeedback(enabled: settings.hapticsEnabled)
            }
        }
        .onChange(of: server?.pairingOffer?.code) { _, _ in dialog.confirmation = "" }
    }

    // MARK: - This device only

    /// Clips stay on this phone: one row, no account.
    private func localSection(detail: String) -> some View {
        Section {
            deviceRow(name: IOSDeviceWords.name, detail: detail, isThisDevice: true, device: nil)
        }
    }

    // MARK: - iCloud sections

    @ViewBuilder private var iCloudSections: some View {
        Section {
            deviceRow(name: IOSDeviceWords.name, detail: iCloudDetail, isThisDevice: true, device: nil)
            ForEach(appleDevices.filter { !$0.isCurrent }) { device in appleDeviceRow(device) }
            if case .localOnly(.notAuthenticated) = store.syncStatus {
                Text(IOSDeviceWords.iCloudSignInPath)
                    .font(.yank(.footnote))
                    .foregroundStyle(.secondary)
            }
            if case .failed(let message) = store.syncStatus {
                problemRow(message)
                if let hint = SyncCopy.pathHint(for: store.syncFailureKind) {
                    Text(hint).font(.yank(.footnote)).foregroundStyle(.secondary)
                }
                ForEach(SyncCopy.actions(for: store.syncFailureKind), id: \.self) { action in
                    switch action {
                    case .openSettings:
                        if SyncCopy.pathHint(for: store.syncFailureKind) == nil {
                            Text(IOSDeviceWords.iCloudSignInPath)
                                .font(.yank(.footnote))
                                .foregroundStyle(.secondary)
                        }
                    case .tryAgain:
                        Button(SyncCopy.title(for: action)) {
                            Task { await runtime?.retrySync() }
                        }
                    }
                }
            }
        } footer: {
            if let encryption = store.encryptionStatus {
                Text(SyncCopy.encryption(encryption))
            }
        }
        if hasWaitingClips {
            Section {
                waitingClipsRows
            }
        }
    }

    private var iCloudDetail: String {
        switch store.syncStatus {
        case .localOnly(let reason):
            switch reason {
            case .disabled: SyncCopy.disabled
            case .notProvisioned: SyncCopy.notProvisioned
            case .notAuthenticated: SyncCopy.signedOut
            }
        case .syncing: store.syncClipsReceived.map(SyncCopy.syncingWithCount) ?? SyncCopy.syncingHeadline
        case .healthy: Self.upToDate
        case .failed: SyncCopy.problemHeadline
        }
    }

    // MARK: - Server sections

    @ViewBuilder private func activeSections(_ server: ServerSyncController) -> some View {
        Section {
            if let list = server.serverDevices {
                ForEach(list.devices.sorted(by: Self.listOrder)) { device in
                    deviceRow(name: device.name, detail: serverDeviceDetail(device), isThisDevice: device.current, device: device)
                }
            } else {
                deviceRow(name: IOSDeviceWords.name, detail: thisDeviceDetail, isThisDevice: true, device: nil)
            }
            ForEach(otherAppleDevices(besides: server.serverDevices?.devices ?? [])) { device in appleDeviceRow(device) }
            if connectionStatus.isProblem {
                problemRow(connectionStatus.reason ?? connectionStatus.headline)
                Button(SyncCopy.tryAgain, action: server.retry)
                    .disabled(accountBusy)
            }
        } footer: {
            if let notice = dialog.removalNotice { Text(notice) }
        }
        .task(id: server.devices.map(\.id)) { await server.refreshServerDevices() }

        Section {
            LabeledContent("Recovery key", value: recoveryKeyStatus(server))
            Button(hasSeparateRecoveryKey ? "Make a new one…" : "Set up a separate one…") {
                dialog.makingRecoveryKey = true
            }
            .disabled(accountBusy || recoveryKeyIsUnsaved(server))
            Toggle("Send to Yank by email", isOn: Binding(
                get: { server.emailSwitchIsOn },
                set: { setEmailSwitch(server, on: $0) }
            ))
            .disabled(accountBusy || dialog.emailSwitching || server.inboxTokensLoading)
            Toggle("Save from the browser", isOn: Binding(
                get: { server.browserSaveSwitchIsOn },
                set: { setBrowserSaveSwitch(server, on: $0) }
            ))
            .disabled(accountBusy || dialog.browserSaveSwitching || server.inboxTokensLoading)
            LabeledContent("Server") {
                Text(ClipShareLink.canonicalOrigin(server.serverAddress))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(.secondary)
            }
        }
        .task(id: server.accountStatus) { await server.refreshInboxTokens() }

        let otherTokens = server.inboxTokens.filter { !EmailSwitch.owns($0) && !BrowserSaveSwitch.owns($0) }
        if !otherTokens.isEmpty {
            Section("Other tokens") {
                ForEach(otherTokens) { token in
                    HStack(spacing: Space.md) {
                        Text(token.name).lineLimit(1)
                        Spacer(minLength: Space.md)
                        Button("Revoke", role: .destructive) {
                            Task { _ = await server.deleteInboxToken(id: token.id, failure: SyncCopy.revokeFailure(token.name)) }
                        }
                        .buttonStyle(.borderless)
                        .disabled(accountBusy)
                        .accessibilityLabel("Revoke \(token.name)")
                    }
                }
            }
        }

        if let push = runtime?.push, push.isAvailable {
            Section {
                Toggle("Receive sent clips", isOn: Binding(
                    get: { push.receivesClips },
                    set: { enabled in Task { await push.setReceivesClips(enabled) } }
                ))
                .disabled(accountBusy || push.updatingPreference || !push.canReceiveClips)
                sentClipDelivery(push)
            }
        }

        if hasWaitingClips {
            Section {
                waitingClipsRows
            }
        }
    }

    /// This phone was removed from the account: its clips stay, and it can be added again or leave the server.
    @ViewBuilder private var removedSections: some View {
        Section {
            LabeledContent("Server") {
                Text(ClipShareLink.canonicalOrigin(server?.serverAddress ?? ""))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(.secondary)
            }
            LabeledContent("Status") {
                Label("\(IOSDeviceWords.thisDevice) is no longer in the account.", systemImage: "exclamationmark.circle")
                    .foregroundStyle(Color.yankDanger)
            }
        } footer: {
            Text("Your clips are still on \(IOSDeviceWords.onThisDevice).")
        }
        Section {
            Button("Add \(IOSDeviceWords.onThisDevice) again", action: addDevice)
                .disabled(accountBusy)
            Button("Turn off sync", role: .destructive) { dialog.confirmTurnOff = true }
                .disabled(busy)
        }
    }

    // MARK: - Waiting clips

    private var hasWaitingClips: Bool {
        if !store.visibleWaitingClips.isEmpty { return true }
        if let pending = store.pendingDeletion,
           pending.items.contains(where: { item in store.waitingClips.contains { $0.id == item.id } }) {
            return true
        }
        return false
    }

    @ViewBuilder private var waitingClipsRows: some View {
        let entries = store.visibleWaitingClips
        if !entries.isEmpty {
            DisclosureGroup(SyncCopy.waitingCount(entries.count), isExpanded: $waitingExpanded) {
                ForEach(entries) { entry in
                    waitingRow(entry.item.previewText, reason: SyncCopy.waitingReason(entry.clip.reason),
                               keep: { runtime?.keepLocalOnly([entry.id]) }, delete: { store.delete(entry.item) })
                }
                if entries.count > 1 {
                    Button(SyncCopy.keepAllOnDevice) { runtime?.keepLocalOnly(entries.map(\.id)) }
                }
            }
        }
        if let pending = store.pendingDeletion,
           pending.items.contains(where: { item in store.waitingClips.contains { $0.id == item.id } }) {
            HStack {
                Text(IOSDeletedClipWords.message(for: pending.items))
                Spacer()
                Button("Undo") { store.undoPendingDelete() }
            }
            .font(.yank(.footnote))
        }
    }

    private func waitingRow(
        _ name: String,
        reason: String,
        keep: @escaping () -> Void,
        delete: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: Space.sm) {
            Text(name).font(.yank(.body)).lineLimit(1)
            Text(reason).font(.yank(.footnote)).foregroundStyle(.secondary)
            HStack(spacing: Space.md) {
                Button(SyncCopy.keepOnDevice, action: keep)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                Button(SyncCopy.deleteWaitingClip, role: .destructive, action: delete)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
        .padding(.vertical, Space.xxs)
    }

    // MARK: - Flow page

    @ViewBuilder private var flowPage: some View {
        if let flow {
            IOSSyncFlowPage(
                flow: flow,
                theme: settings.theme,
                hapticsEnabled: settings.hapticsEnabled,
                confirmation: Binding(get: { dialog.confirmation }, set: { dialog.confirmation = $0 }),
                mismatch: server?.pairingMismatch == true,
                busy: accountBusy,
                actionError: dialog.routeError ?? server?.actionError,
                cancel: { cancel(flow) },
                primary: { perform(flow) },
                regenerate: regeneratePairing,
                confirmationEdited: { server?.clearPairingMismatch() }
            )
        }
    }

    // MARK: - Presentation helpers

    private var connectionStatus: YankSyncPresentation.Status {
        let status = YankSyncPresentation.status(server?.status ?? .idle, lastSynced: server?.lastSynced, now: .now)
        if let message = server?.statusMessage, message == SyncCopy.inboxNeedsAnotherDevice, !status.isProblem {
            return .init(status.headline, reason: message, isProblem: false)
        }
        if let message = server?.statusMessage, status.isProblem || message.hasPrefix("Some records") {
            return .init(SyncCopy.problemHeadline, reason: message, isProblem: true)
        }
        return status
    }

    private func errorText(_ message: String) -> some View {
        Text(message)
            .font(.yank(.footnote))
            .foregroundStyle(Color.yankDanger)
            .onAppear { AccessibilityNotification.Announcement(message).post() }
    }

    private func problemRow(_ message: String) -> some View {
        Label(message, systemImage: "exclamationmark.circle")
            .font(.yank(.footnote))
            .foregroundStyle(Color.yankDanger)
    }

    private func deviceRow(name: String, detail: String?, isThisDevice: Bool, device: SyncServerDevice?) -> some View {
        HStack(spacing: Space.md) {
            VStack(alignment: .leading, spacing: Space.xxs) {
                Text(name).lineLimit(1)
                if let detail {
                    Text(detail)
                        .font(.yank(.footnote))
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: Space.md)
            if isThisDevice {
                Text(IOSDeviceWords.thisDevice)
                    .font(.yank(.footnote))
                    .foregroundStyle(.secondary)
            } else if let device {
                Menu {
                    Button("Remove", role: .destructive) { dialog.removingDevice = device }
                } label: {
                    Image(systemName: "ellipsis")
                        .frame(minWidth: ControlTarget.touch, minHeight: ControlTarget.touch)
                        .contentShape(Rectangle())
                }
                .disabled(accountBusy)
                .accessibilityLabel("Actions for \(device.name)")
            }
        }
        .accessibilityElement(children: isThisDevice ? .combine : .contain)
    }

    private var thisDeviceDetail: String {
        server?.status == .syncing ? SyncCopy.syncingHeadline : Self.upToDate
    }

    private func serverDeviceDetail(_ device: SyncServerDevice) -> String {
        if device.current { return thisDeviceDetail }
        guard device.isUnreachable() else { return Self.upToDate }
        let since = device.lastSeen ?? Date(timeIntervalSince1970: TimeInterval(device.createdAt))
        return "Can’t reach it since \(since.formatted(.dateTime.day().month(.abbreviated)))"
    }

    /// Apple devices on this Apple Account that are not already listed as server devices.
    private func otherAppleDevices(besides server: [SyncServerDevice]) -> [SyncAppleDevice] {
        SyncDeviceRow.merged(server: server, apple: appleDevices).compactMap { row in
            guard case .apple(let device) = row, !device.isCurrent else { return nil }
            return device
        }
    }

    /// An Apple device cannot be removed from Yank, so its row says how it signed in where Remove would be.
    private func appleDeviceRow(_ device: SyncAppleDevice) -> some View {
        VStack(alignment: .leading, spacing: Space.xxs) {
            Text(device.name)
            Text(SyncAppleDevice.note)
                .font(.yank(.footnote))
                .foregroundStyle(.secondary)
        }
    }

    /// An older account uses its account key as the recovery key until this makes a separate one.
    private var hasSeparateRecoveryKey: Bool { server?.serverDevices?.recovery != false }

    private func recoveryKeyIsUnsaved(_ server: ServerSyncController) -> Bool {
        if case .active(_, true) = server.accountStatus { return true }
        return false
    }

    private func recoveryKeyStatus(_ server: ServerSyncController) -> String {
        if recoveryKeyIsUnsaved(server) { return "Not saved yet" }
        guard let setAt = server.serverDevices?.recoverySetAt else { return "Saved" }
        let date = Date(timeIntervalSince1970: TimeInterval(setAt)).formatted(.dateTime.day().month(.abbreviated))
        return "Saved \(date)"
    }

    private func refreshAppleDevices() {
        appleDevices = runtime?.syncController.appleDevices ?? []
    }

    /// Devices that cannot get the new key, so they pair again after this one is removed.
    private func devicesToPairAgain(removing removed: SyncServerDevice) -> [String] {
        (server?.serverDevices?.devices ?? [])
            .filter { $0.id != removed.id && SyncListedDevice($0, record: nil).needsToPairAgainAfterRemoval }
            .map(\.name)
    }

    private static func listOrder(_ first: SyncServerDevice, _ second: SyncServerDevice) -> Bool {
        if first.current != second.current { return first.current }
        return first.name.localizedStandardCompare(second.name) == .orderedAscending
    }

    /// The remove dialog's text, in the one order every platform uses.
    private func removeMessage(for device: SyncServerDevice) -> String {
        var lines = [Self.removeSummary]
        if server?.removalMakesRecoveryKey == true { lines.append(Self.removeRecoveryKeyLine) }
        let pairAgain = devicesToPairAgain(removing: device)
        if !pairAgain.isEmpty { lines.append("\(ListFormatter.localizedString(byJoining: pairAgain)) will need to pair again.") }
        return lines.joined(separator: " ")
    }

    // MARK: - Actions

    private func remove(_ device: SyncServerDevice) {
        guard let server else { return }
        dialog.removalNotice = nil
        Task {
            guard let mustPairAgain = await server.removeDevice(device.id) else { return }
            var notice = "\(device.name) removed."
            if !mustPairAgain.isEmpty {
                notice += " \(ListFormatter.localizedString(byJoining: mustPairAgain)) will need to pair again."
            }
            dialog.removalNotice = notice
        }
    }

    /// Leaves the server account: the clips stay on this phone.
    private func turnOff() {
        guard let runtime else { return }
        dialog.routeError = nil
        Task {
            if await runtime.changeSyncRoute(to: .off) {
                dialog.removalNotice = nil
            } else {
                dialog.routeError = runtime.serverSync?.actionError ?? storageError ?? "Yank couldn’t change sync. Try again."
            }
        }
    }

    private func setEmailSwitch(_ server: ServerSyncController, on: Bool) {
        guard !dialog.emailSwitching else { return }
        guard on else {
            dialog.showTurnOffEmail = true
            return
        }
        dialog.emailSwitching = true
        dialog.routeError = nil
        Task {
            let address = "\(ClipShareLink.canonicalOrigin(server.serverAddress))/v1/inbox/email"
            emailKeys = await server.turnOnEmailSwitch(address: address)
            dialog.emailSwitching = false
        }
    }

    private func turnOffEmail() {
        guard let server, !dialog.emailSwitching else { return }
        dialog.emailSwitching = true
        Task {
            _ = await server.turnOffEmailSwitch()
            dialog.emailSwitching = false
        }
    }

    private func setBrowserSaveSwitch(_ server: ServerSyncController, on: Bool) {
        guard !dialog.browserSaveSwitching else { return }
        guard on else {
            dialog.showTurnOffBrowserSave = true
            return
        }
        dialog.browserSaveSwitching = true
        dialog.routeError = nil
        Task {
            browserSaveKey = await server.turnOnBrowserSaveSwitch()
            dialog.browserSaveSwitching = false
        }
    }

    private func turnOffBrowserSave() {
        guard let server, !dialog.browserSaveSwitching else { return }
        dialog.browserSaveSwitching = true
        Task {
            _ = await server.turnOffBrowserSaveSwitch()
            dialog.browserSaveSwitching = false
        }
    }

    private func regeneratePairing() {
        dialog.confirmation = ""
        Task { await server?.startAddingDevice() }
    }

    private func perform(_ flow: IOSSyncFlow) {
        switch flow {
        case .addDevice:
            let confirmation = dialog.confirmation
            Task { await server?.confirmAddingDevice(confirmation) }
        case .recovery:
            Task {
                if await server?.confirmRecoveryKey() == true {
                    IOSMotion.successFeedback(enabled: settings.hapticsEnabled)
                    AccessibilityNotification.Announcement("Recovery key saved").post()
                }
            }
        case .join:
            break
        }
    }

    private func cancel(_ flow: IOSSyncFlow) {
        switch flow {
        case .addDevice, .join:
            Task { await server?.cancelPairing() }
        case .recovery:
            break
        }
    }

    @ViewBuilder private func sentClipDelivery(_ push: IOSServerPush) -> some View {
        if push.storageUnavailable {
            Text("Secure storage is unavailable, so sent clips can’t be received.")
                .font(.yank(.footnote))
                .foregroundStyle(.secondary)
            Button("Try again", action: push.retryDelivery)
        } else {
            sentClipDeliveryMessage(push)
        }
    }

    @ViewBuilder private func sentClipDeliveryMessage(_ push: IOSServerPush) -> some View {
        switch push.delivery {
        case .ready, .storageUnavailable:
            EmptyView()
        case .notificationsOff:
            Text("Notifications are off, so sent clips can’t arrive.")
                .font(.yank(.footnote))
                .foregroundStyle(.secondary)
            Button("Open settings", action: AppSettingsLink.openNotificationSettings)
        case .waitingForRegistration:
            Text("Waiting for notification registration.")
                .font(.yank(.footnote))
                .foregroundStyle(.secondary)
        case .registrationFailed:
            Text("Notification registration failed, so sent clips can’t arrive.")
                .font(.yank(.footnote))
                .foregroundStyle(.secondary)
            Button("Try again", action: push.retryDelivery)
        }
    }
}

@MainActor
@Observable
private final class IOSSyncDialog {
    var confirmation = ""
    var removingDevice: SyncServerDevice?
    var makingRecoveryKey = false
    var confirmTurnOff = false
    var showTurnOffEmail = false
    var emailSwitching = false
    var showTurnOffBrowserSave = false
    var browserSaveSwitching = false
    var removalNotice: String?
    var routeError: String?
}

private struct IOSSyncFlowHost<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View { content() }
}

/// What a switch made, shown once: each key with a Copy button.
private struct IOSKeysSheet: View {
    let title: String
    let footer: String
    struct Key: Identifiable {
        let label: String
        let value: String

        var id: String { label }
    }

    let keys: [Key]
    let close: () -> Void

    @State private var copiedLabel: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    ForEach(keys) { key in keyRow(key.label, value: key.value) }
                } footer: {
                    Text(footer)
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", action: close)
                }
            }
        }
        .interactiveDismissDisabled()
    }

    private func keyRow(_ label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: Space.sm) {
            Text(label)
                .font(.yank(.footnote, weight: .semibold))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(.footnote, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
            Button(copiedLabel == label ? "Copied" : "Copy") {
                IOSConcealedPasteboard.copy(value)
                copiedLabel = label
                AccessibilityNotification.Announcement("Copied").post()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .accessibilityLabel("Copy \(label)")
        }
        .padding(.vertical, Space.xxs)
    }
}
