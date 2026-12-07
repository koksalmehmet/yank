// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Accessibility
import Observation
import SwiftUI

struct IOSSyncSettingsPage: View {
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @FocusState private var focusedField: ServerSyncSetupIssue.Field?

    let store: ClipStore
    let settings: IOSSettings
    let runtime: IOSAppRuntime?

    @State private var way = SyncWay.newAccount
    @State private var address = ""
    @State private var webClientAddress = ""
    @State private var savedWebClientAddress = ""
    @State private var webClientError: String?
    @State private var credential = ""
    @State private var issue: ServerSyncSetupIssue?
    @State private var rejoining = false
    @State private var initialized = false
    @State private var waitingExpanded = false
    @State private var editingAddress = false
    @State private var headersAddress: SyncServerAddress?
    @State private var dialog = IOSSyncDialog()
    @State private var appleDevices: [SyncAppleDevice] = []

    private static let unreachableAfter: TimeInterval = 3 * 24 * 60 * 60
    private static let upToDate = "Up to date"
    private static let removeMessage = "It stops syncing. Yank changes the account key, and your other devices keep working."

    private var server: ServerSyncController? { runtime?.serverSync }

    private var route: SyncRoute {
        #if DEBUG
        if let fixtureState = dialog.fixtureState { return fixtureState.route }
        #endif
        return settings.syncRoute
    }

    private var isActive: Bool {
        #if DEBUG
        if let fixtureState = dialog.fixtureState { return fixtureState.connected }
        #endif
        if case .active = server?.accountStatus { return true }
        if case .changingKey = server?.accountStatus { return true }
        return false
    }

    private var isRemoved: Bool {
        #if DEBUG
        if let fixtureState = dialog.fixtureState { return fixtureState.removed }
        #endif
        if case .needsPairingAgain = server?.accountStatus { return true }
        return false
    }

    private var busy: Bool { server?.isPerformingAction == true || runtime?.isChangingSyncRoute == true }

    private var accountBusy: Bool {
        busy || server?.isRestoring == true || (route == .yourServer && server?.acceptsActions == false)
    }

    private var serverRouteReady: Bool {
        server?.isRestoring != true && server?.acceptsActions != false
    }

    private var storageError: String? {
        if runtime?.serverSyncStorageError != nil ||
            (route == .yourServer && runtime?.push.isAvailable == true && runtime?.push.storageUnavailable == true) {
            return SyncCopy.secureStorageUnavailable
        }
        if settings.storageUnavailable && !DebugSyncSettings.usesFixture {
            return "Sync storage is unavailable. Try again."
        }
        return nil
    }

    private var flow: IOSSyncFlow? {
        #if DEBUG
        if let fixtureState = dialog.fixtureState { return fixtureState.flow }
        #endif
        guard let server, route == .yourServer || dialog.pendingRoute != nil else {
            return dialog.pendingRoute.map { .switchRoute(from: route, to: $0) }
        }
        if let key = server.recoveryKey {
            return .recovery(address: server.serverAddress, key: key.text, afterKeyChange: server.recoveryKeyFromKeyChange)
        }
        if let change = server.keyChange { return .changeKey(change) }
        if dialog.removing { return .removeDevice }
        if let offer = server.pairingOffer, !server.pairingMatchesDigits {
            return .addDevice(address: offer.address.text, code: offer.code,
                              expires: Date(timeIntervalSince1970: Double(offer.expires)), now: nil,
                              approved: server.pairingApproved)
        }
        if let pairing = server.pairingConfirmation {
            return .join(code: pairing.text, expires: Date(timeIntervalSince1970: Double(pairing.expires)), now: nil)
        }
        return dialog.pendingRoute.map { .switchRoute(from: route, to: $0) }
    }

    var body: some View {
        Form {
            routeSection
            switch route {
            case .off:
                EmptyView()
            case .icloud:
                iCloudSections
            case .yourServer:
                if isActive || (isRemoved && !rejoining) {
                    connectedSections
                } else {
                    setupSections
                }
            }
            if let error = dialog.routeError ?? (flow == nil ? server?.actionError : nil), error != storageError {
                Section {
                    errorText(error)
                }
            }
        }
        .navigationTitle("Sync")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: Binding(
            get: { headersAddress != nil },
            set: { if !$0 { headersAddress = nil } }
        )) {
            if let server, let headersAddress {
                SyncHeadersEditor(controller: server, address: headersAddress, close: { self.headersAddress = nil })
            }
        }
        .fullScreenCover(isPresented: Binding(get: { flow != nil }, set: { _ in })) {
            IOSSyncFlowHost { flowPage }
        }
        .fullScreenCover(isPresented: Binding(get: { server?.pairingMatchesDigits == true }, set: { _ in })) {
            if let server { IOSAddDeviceHostView(server: server, settings: settings) }
        }
        .fullScreenCover(isPresented: Binding(get: { dialog.scanning }, set: { dialog.scanning = $0 })) {
            IOSPairingScanner(
                preview: DebugSyncSettings.usesFixture, initiallyInvalid: scannerFixtureIsInvalid,
                cancel: { dialog.scanning = false },
                unavailable: {
                    dialog.scanning = false
                    dialog.scanUnavailable = true
                },
                scanned: applyScannedCode
            )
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
            let pairAgain = devicesToPairAgain(removing: device)
            if pairAgain.isEmpty {
                Text(Self.removeMessage)
            } else {
                Text("\(Self.removeMessage) \(ListFormatter.localizedString(byJoining: pairAgain)) will need to pair again.")
            }
        }
        .confirmationDialog(
            "Make a new recovery key?",
            isPresented: Binding(get: { dialog.makingRecoveryKey }, set: { dialog.makingRecoveryKey = $0 }),
            titleVisibility: .visible
        ) {
            Button("Make new key") { Task { await server?.makeNewRecoveryKey() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The old one stops working.")
        }
        .transaction { if reduceMotion { $0.disablesAnimations = true } }
        .onAppear(perform: initializeForm)
        .onAppear(perform: refreshAppleDevices)
        .onChange(of: store.syncStatus) { _, _ in refreshAppleDevices() }
        .onChange(of: scenePhase) { _, phase in if phase == .active { refreshAppleDevices() } }
        .onChange(of: serverRouteReady) { _, ready in
            if ready, let queuedRoute = dialog.queuedRoute { selectRoute(queuedRoute) }
        }
        .onChange(of: server?.serverAddress) { _, restored in
            if let restored, !restored.isEmpty, !editingAddress, address.isEmpty { address = restored }
        }
        .onChange(of: server?.setupIssue) { _, next in
            issue = next
            if let next { focusedField = next.field }
        }
        .onChange(of: isActive) { wasActive, active in
            if active {
                credential = ""
                rejoining = false
                if !wasActive {
                    IOSMotion.successFeedback(enabled: settings.hapticsEnabled)
                }
                Task { await server?.refreshInboxTokens() }
            }
        }
        .onChange(of: server?.pairingApproved) { wasApproved, approved in
            if approved == true && wasApproved != true {
                IOSMotion.successFeedback(enabled: settings.hapticsEnabled)
            }
        }
        .onChange(of: server?.pairingOffer?.code) { _, _ in dialog.confirmation = "" }
        #if DEBUG
        .onChange(of: debugAvailability, initial: true) { _, _ in runDebugActions() }
        #endif
    }

    // MARK: - Route section

    private var routeSection: some View {
        Section {
            Picker("Sync", selection: Binding(get: { route }, set: { selectRoute($0) })) {
                ForEach(SyncRoute.allCases, id: \.self) { option in
                    Text(option.label).tag(option)
                }
            }
            .pickerStyle(.segmented)
            .disabled(busy)

            if let storageError, route == .yourServer || dialog.routeError == storageError {
                errorText(storageError)
            }
        } footer: {
            if route == .off {
                Text(SyncCopy.routeOff)
            }
        }
    }

    // MARK: - iCloud sections

    @ViewBuilder private var iCloudSections: some View {
        Section {
            switch iCloudStatus {
            case .localOnly(let reason):
                switch reason {
                case .disabled: LabeledContent("Status", value: SyncCopy.disabled)
                case .notProvisioned: LabeledContent("Status", value: SyncCopy.notProvisioned)
                case .notAuthenticated: LabeledContent("Status", value: SyncCopy.signedOut)
                }
            case .syncing:
                LabeledContent("Status", value: store.syncClipsReceived.map(SyncCopy.syncingWithCount) ?? SyncCopy.syncingHeadline)
            case .healthy(let date):
                TimelineView(.periodic(from: .now, by: 60)) { _ in
                    LabeledContent("Status") {
                        Label(iCloudSyncedText(date), systemImage: "checkmark.circle")
                            .foregroundStyle(.secondary)
                    }
                }
            case .failed(let message):
                LabeledContent("Status") {
                    Label(message, systemImage: "exclamationmark.circle")
                        .foregroundStyle(Color.yankDanger)
                }
                if let hint = SyncCopy.pathHint(for: store.syncFailureKind) {
                    Text(hint).font(.yank(.footnote)).foregroundStyle(.secondary)
                }
            }
            waitingClipsRows
        } footer: {
            if let encryption = iCloudEncryption {
                Text(SyncCopy.encryption(encryption))
            }
        }

        let others = appleDevices.filter { !$0.isCurrent }
        if !others.isEmpty {
            Section("Devices") {
                ForEach(others) { device in appleDeviceRow(device) }
            }
        }

        Section {
            switch iCloudStatus {
            case .localOnly(.notAuthenticated):
                Text(IOSDeviceWords.iCloudSignInPath)
                    .font(.yank(.footnote))
                    .foregroundStyle(.secondary)
            case .failed:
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
            default:
                Button(SyncCopy.syncNow, action: syncICloudNow)
                    .disabled(!canSyncICloudNow)
            }
        }
    }

    // MARK: - Server setup sections

    @ViewBuilder private var setupSections: some View {
        Section("Account") {
            Picker("Account", selection: Binding(get: { way }, set: { selectWay($0) })) {
                ForEach(SyncWay.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .disabled(busy)

            TextField("Server address", text: Binding(
                get: { address },
                set: { newValue in
                    address = newValue
                    persistAddressDraft()
                }
            ), prompt: Text("https://sync.example.com"))
            .focused($focusedField, equals: .address)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .keyboardType(.URL)
            .submitLabel(.go)
            .onSubmit(submitFromField)
            .disabled(busy)

            if issue?.field == .address, let message = issue?.message {
                errorText(message)
            }

            headersRow(for: address)

            HStack {
                if way == .newAccount {
                    SecureField(way.fieldTitle, text: credentialEntryBinding)
                        .focused($focusedField, equals: way.field)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.go)
                        .onSubmit(submitFromField)
                } else {
                    TextField(way.fieldTitle, text: credentialEntryBinding)
                        .focused($focusedField, equals: way.field)
                        .font(.system(.body, design: .monospaced))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.go)
                        .onSubmit(submitFromField)
                }
                if way == .joinWithCode {
                    Button { openScanner() } label: {
                        Image(systemName: "qrcode.viewfinder")
                            .font(.yank(.title3))
                            .frame(minWidth: ControlTarget.touch, minHeight: ControlTarget.touch)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.tint)
                    .accessibilityLabel("Scan QR Code")
                }
            }
            .disabled(busy)

            if way == .joinWithCode && dialog.scanUnavailable {
                Text(IOSPairingCamera.unavailableMessage)
                    .font(.yank(.footnote))
                    .foregroundStyle(.secondary)
            }

            if issue?.field == way.field, let message = issue?.message {
                errorText(message)
            }
        }

        Section {
            Button(way.action, action: submit)
                .frame(maxWidth: .infinity)
                .disabled(accountBusy || (server == nil && !DebugSyncSettings.usesFixture))

            if case .settingUp = server?.accountStatus {
                Button("Cancel Setup", role: .destructive) {
                    Task { _ = await server?.cancelSetup() }
                }
                .disabled(accountBusy)
            }
        }
    }

    private var credentialEntryBinding: Binding<String> {
        Binding(get: { credential }, set: { newText in
            guard newText != credential else { return }
            if way != .newAccount {
                let lines = newText.split(whereSeparator: \.isNewline)
                let pasted = way == .useRecoveryKey && lines.count == 2
                    && lines[0].hasPrefix("Yank recovery key for ") ? String(lines[1]) : newText
                let additions = pasted.difference(from: credential).insertions.count
                credential = additions > 1 || pasted != newText
                    ? YankSyncPresentation.groupedCode(pasted) : pasted.uppercased()
            } else {
                credential = newText
            }
            clearIssue(for: way.field)
        })
    }

    private func headersRow(for rawAddress: String) -> some View {
        let address = try? ServerSyncSetupIssue.parseAddress(rawAddress)
        return Button {
            headersAddress = address
        } label: {
            LabeledContent("Headers") {
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
        }
        .foregroundStyle(.primary)
            .disabled(address == nil || server?.canEditRequestHeaders != true || accountBusy || server?.keyChange != nil)
    }

    // MARK: - Server connected sections

    @ViewBuilder private var connectedSections: some View {
        let status = connectionStatus
        Section {
            LabeledContent("Server") {
                Text(displayedAddress)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(.secondary)
            }
            if !isRemoved {
                headersRow(for: displayedAddress)
                TextField("Web client address", text: $webClientAddress, prompt: Text("https://"))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .submitLabel(.done)
                .onSubmit(commitWebClientAddress)
                if webClientAddress.trimmingCharacters(in: .whitespacesAndNewlines) != savedWebClientAddress {
                    Text(savedWebClientAddress.isEmpty ? "No address is saved yet." : "Saved address: \(savedWebClientAddress)")
                        .font(.yank(.footnote))
                        .foregroundStyle(.secondary)
                }
                if let webClientError {
                    errorText(webClientError)
                }
            }
            if isRemoved {
                LabeledContent("Status") {
                    Label("Removed from account", systemImage: "exclamationmark.circle")
                        .foregroundStyle(Color.yankDanger)
                }
            } else {
                LabeledContent("Status") {
                    HStack(spacing: Space.xs) {
                        if status.isProblem {
                            Image(systemName: "exclamationmark.circle")
                        } else if status.headline.hasPrefix("Synced") {
                            Image(systemName: "checkmark.circle")
                        }
                        Text(status.reason ?? status.headline)
                    }
                    .foregroundStyle(status.isProblem ? Color.yankDanger : .secondary)
                }
            }
        } footer: {
            if isRemoved {
                Text("Your clips are still on \(IOSDeviceWords.onThisDevice).")
            }
        }

        if isRemoved {
            Section {
                Button("Add \(IOSDeviceWords.thisDevice) Again", action: rejoin)
                    .disabled(busy)
                Button("Turn Off Sync", role: .destructive, action: turnOff)
                    .disabled(busy)
            }
        } else {
            if let list = server?.serverDevices {
                Section {
                    ForEach(list.devices.sorted(by: Self.listOrder)) { device in
                        serverDeviceRow(device)
                    }
                    ForEach(otherAppleDevices(besides: list.devices)) { device in
                        appleDeviceRow(device)
                    }
                } header: {
                    Text("Devices")
                } footer: {
                    if let notice = dialog.removalNotice { Text(notice) }
                }
                .task(id: server?.devices.map(\.id)) { await server?.refreshServerDevices() }
            } else if !devices.isEmpty {
                Section("Devices") {
                    ForEach(devices) { device in
                        LabeledContent(device.name, value: device.kind)
                    }
                }
            }

            if let server {
                Section {
                    LabeledContent("Recovery key", value: recoveryKeyStatus(server))
                    Button("Make a new one…") { dialog.makingRecoveryKey = true }
                        .disabled(accountBusy || recoveryKeyIsUnsaved(server))
                }
            }

            if let push = runtime?.push, push.isAvailable {
                Section {
                    Toggle("Receive Sent Clips", isOn: Binding(
                        get: { push.receivesClips },
                        set: { enabled in Task { await push.setReceivesClips(enabled) } }
                    ))
                    .disabled(accountBusy || push.updatingPreference || !push.canReceiveClips)
                    sentClipDelivery(push)
                }
            }

            if let server, !server.inboxTokens.isEmpty {
                Section("Inbox") {
                    ForEach(server.inboxTokens, id: \.id) { token in
                        LabeledContent(token.name, value: token.kind.rawValue.capitalized)
                    }
                }
            }

            if hasWaitingClips {
                Section {
                    waitingClipsRows
                }
            }

            Section {
                Button(connectionStatus.isProblem ? SyncCopy.tryAgain : SyncCopy.syncNow, action: syncServerNow)
                    .disabled(accountBusy)
                Button("Add a Device", action: startPairing)
                    .disabled(accountBusy)
                Button("Change Account Key…", role: .destructive, action: removeDevice)
                    .disabled(accountBusy)
            }
        }
    }

    // MARK: - Waiting clips

    private var hasWaitingClips: Bool {
        if !store.visibleWaitingClips.isEmpty { return true }
        #if DEBUG
        if dialog.fixtureState?.fixture == .icloudWaiting { return true }
        #endif
        if let pending = store.pendingDeletion,
           pending.items.contains(where: { item in store.waitingClips.contains { $0.id == item.id } }) {
            return true
        }
        return false
    }

    @ViewBuilder private var waitingClipsRows: some View {
        let entries = store.visibleWaitingClips
        #if DEBUG
        if dialog.fixtureState?.fixture == .icloudWaiting {
            DisclosureGroup(SyncCopy.waitingCount(2), isExpanded: $waitingExpanded) {
                waitingRow("Meeting notes, Friday 14 Nov",
                           reason: "Its saved data is damaged and can’t be uploaded", keep: {}, delete: {})
                waitingRow("Image", reason: "Its saved file is missing on this device", keep: {}, delete: {})
                Button(SyncCopy.keepAllOnDevice) {}
            }
        }
        #endif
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
                Text(PendingDeletePolicy.deletedMessage(count: pending.items.count))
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
                mismatch: pairingMismatch,
                busy: accountBusy,
                actionError: dialog.routeError ?? server?.actionError,
                cancel: { cancel(flow) },
                primary: { perform(flow) },
                regenerate: regeneratePairing,
                confirmationEdited: clearPairingMismatch
            )
            #if DEBUG
            .onAppear { dialog.flowVisible = true }
            .onDisappear { dialog.flowVisible = false }
            #endif
        }
    }

    // MARK: - Presentation helpers

    private var pairingMismatch: Bool {
        #if DEBUG
        if let fixtureState = dialog.fixtureState { return fixtureState.mismatch }
        #endif
        return server?.pairingMismatch == true
    }

    private var displayedAddress: String {
        #if DEBUG
        if let fixtureState = dialog.fixtureState { return fixtureState.connectedAddress }
        #endif
        return server?.serverAddress ?? ""
    }

    private var connectionStatus: YankSyncPresentation.Status {
        #if DEBUG
        if let fixtureState = dialog.fixtureState { return fixtureState.status }
        #endif
        let status = YankSyncPresentation.status(server?.status ?? .idle, lastSynced: server?.lastSynced, now: .now)
        if let message = server?.statusMessage, message == SyncCopy.inboxNeedsAnotherDevice, !status.isProblem {
            return .init(status.headline, reason: message, isProblem: false)
        }
        if let message = server?.statusMessage, status.isProblem || message.hasPrefix("Some records") {
            return .init(SyncCopy.problemHeadline, reason: message, isProblem: true)
        }
        return status
    }

    private struct Device: Identifiable {
        let id: Data
        let name: String
        let kind: String
    }

    private var devices: [Device] {
        #if DEBUG
        if let fixtureState = dialog.fixtureState {
            return [
                Device(id: Data([0]), name: "This Mac", kind: IOSDeviceWords.familyLabel(.macOS)),
                Device(id: Data([1]), name: "Deniz’s iPhone", kind: IOSDeviceWords.familyLabel(.iOS)),
                Device(id: Data([2]), name: fixtureState.otherDeviceName, kind: IOSDeviceWords.familyLabel(.windows))
            ]
        }
        #endif
        guard let server else { return [] }
        let deviceName = IOSDeviceWords.name
        return server.devices.sorted {
            if $0.id == server.deviceID { return $1.id != server.deviceID }
            if $1.id == server.deviceID { return false }
            return $0.name.value.localizedStandardCompare($1.name.value) == .orderedAscending
        }.map {
            let isCurrent = $0.id == server.deviceID
            return Device(
                id: $0.id,
                name: isCurrent ? IOSDeviceWords.thisDevice(named: deviceName) : $0.name.value,
                kind: isCurrent ? deviceName : IOSDeviceWords.familyLabel($0.platform.value)
            )
        }
    }

    private var iCloudStatus: SyncStatus {
        #if DEBUG
        if let fixtureState = dialog.fixtureState { return fixtureState.iCloudStatus }
        #endif
        return store.syncStatus
    }

    private var iCloudEncryption: SyncEncryptionStatus? {
        #if DEBUG
        if let sample = dialog.fixtureState {
            if case .healthy = sample.iCloudStatus { return .complete }
            return nil
        }
        #endif
        return store.encryptionStatus
    }

    private func iCloudSyncedText(_ date: Date) -> String {
        #if DEBUG
        if dialog.fixtureState != nil { return "Synced 2 minutes ago" }
        #endif
        return SyncCopy.syncedText(lastSynced: date)
    }

    private var canSyncICloudNow: Bool {
        switch iCloudStatus {
        case .localOnly(.notAuthenticated), .localOnly(.notProvisioned), .syncing, .failed: false
        default: true
        }
    }

    private func errorText(_ message: String) -> some View {
        Text(message)
            .font(.yank(.footnote))
            .foregroundStyle(Color.yankDanger)
            .onAppear { AccessibilityNotification.Announcement(message).post() }
    }

    // MARK: - Actions

    private func syncICloudNow() {
        Task { await runtime?.retrySync() }
    }

    private func syncServerNow() {
        server?.syncNow()
    }

    private func removeDevice() {
        dialog.removing = true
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

    private func serverDeviceRow(_ device: SyncServerDevice) -> some View {
        HStack(spacing: Space.md) {
            VStack(alignment: .leading, spacing: Space.xxs) {
                Text(device.current ? IOSDeviceWords.thisDevice : device.name)
                Text(serverDeviceDetail(device))
                    .font(.yank(.footnote))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: Space.md)
            if !device.current {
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
    }

    private func serverDeviceDetail(_ device: SyncServerDevice) -> String {
        if device.current { return server?.status == .syncing ? SyncCopy.syncingHeadline : Self.upToDate }
        let lastSeen = Date(timeIntervalSince1970: TimeInterval(device.lastUsedAt))
        guard Date.now.timeIntervalSince(lastSeen) > Self.unreachableAfter else { return Self.upToDate }
        return "Can’t reach it since \(lastSeen.formatted(.dateTime.day().month(.abbreviated)))"
    }

    private func remove(_ device: SyncServerDevice) {
        guard let server else { return }
        dialog.removalNotice = nil
        Task {
            guard let mustPairAgain = await server.removeDevice(device.id) else { return }
            var notice = "\(device.name) removed"
            if !mustPairAgain.isEmpty {
                notice += ". \(ListFormatter.localizedString(byJoining: mustPairAgain)) will need to pair again."
            }
            dialog.removalNotice = notice
        }
    }

    private func turnOff() {
        applyRoute(.off)
    }

    private func initializeForm() {
        guard !initialized else { return }
        initialized = true
        #if DEBUG
        if let fixture = DebugSyncSettings.fixture, let sample = IOSSyncFixtureState(fixture) {
            dialog.fixtureState = sample
            way = sample.way
            address = sample.address
            credential = sample.credential
            dialog.confirmation = sample.confirmation
            issue = sample.issue
            waitingExpanded = fixture == .icloudWaiting
            dialog.scanning = fixture == .scan || fixture == .scanInvalid
            dialog.scanUnavailable = fixture == .scanDenied
            return
        }
        #endif
        address = settings.serverAddressDraft
        if address.isEmpty { address = server?.serverAddress ?? "" }
        webClientAddress = server?.webClientAddress ?? ""
        savedWebClientAddress = webClientAddress
        if let issue = server?.setupIssue { server?.clearSetupIssue(for: issue.field) }
        if isActive {
            Task { await server?.refreshInboxTokens() }
        }
    }

    private func selectRoute(_ next: SyncRoute) {
        guard !busy else { return }
        dialog.queuedRoute = nil
        guard next != route else { return }
        dialog.routeError = nil
        server?.clearActionError()
        #if DEBUG
        if dialog.fixtureState != nil {
            dialog.fixtureState?.selectRoute(next)
            return
        }
        #endif
        if let storageError, next == .yourServer || settings.storageUnavailable {
            dialog.routeError = storageError
            return
        }
        if route == .yourServer && !serverRouteReady {
            dialog.queuedRoute = next
            return
        }
        if route == .icloud || (route == .yourServer && isActive) {
            focusedField = nil
            dialog.pendingRoute = next
        } else {
            applyRoute(next)
        }
    }

    private func applyRoute(_ next: SyncRoute) {
        guard let runtime else { return }
        Task {
            if await runtime.changeSyncRoute(to: next) {
                dialog.pendingRoute = nil
                credential = ""
                focusedField = nil
                issue = nil
                rejoining = false
            } else {
                dialog.routeError = runtime.serverSync?.actionError ?? storageError ?? "Yank couldn’t change sync. Try again."
            }
        }
    }

    private func selectWay(_ next: SyncWay) {
        guard next != way else { return }
        if let issue { server?.clearSetupIssue(for: issue.field) }
        issue = nil
        credential = ""
        focusedField = nil
        way = next
        server?.clearActionError()
    }

    private func persistAddressDraft() {
        editingAddress = true
        #if DEBUG
        if dialog.fixtureState == nil { settings.serverAddressDraft = address }
        #else
        settings.serverAddressDraft = address
        #endif
        clearIssue(for: .address)
    }

    private func clearPairingMismatch() {
        #if DEBUG
        dialog.fixtureState?.clearMismatch()
        #endif
        server?.clearPairingMismatch()
    }

    private func clearIssue(for field: ServerSyncSetupIssue.Field) {
        if issue?.field == field { issue = nil }
        server?.clearSetupIssue(for: field)
        server?.clearActionError()
        dialog.routeError = nil
    }

    private func submitFromField() {
        if !address.isEmpty && !credential.isEmpty { submit() }
    }

    private func submit() {
        guard !accountBusy else { return }
        dialog.routeError = nil
        #if DEBUG
        if let sample = dialog.fixtureState {
            let next = sample.validationIssue(way: way, address: address, credential: credential)
            issue = next
            focusedField = next.field
            return
        }
        #endif
        guard let server else { return }
        issue = nil
        let address = address
        let credential = credential
        let way = way
        Task {
            switch way {
            case .newAccount: await server.createAccount(address: address, enrollmentToken: credential)
            case .joinWithCode: await server.joinWithCode(address: address, code: credential)
            case .useRecoveryKey: await server.joinWithRecoveryKey(address: address, key: credential)
            }
            if let next = server.setupIssue {
                issue = next
                focusedField = next.field
            } else {
                focusedField = nil
            }
        }
    }

    private func rejoin() {
        rejoining = true
        way = .joinWithCode
        address = displayedAddress
        persistAddressDraft()
        credential = ""
    }

    private func startPairing() {
        focusedField = nil
        #if DEBUG
        if dialog.fixtureState != nil {
            dialog.fixtureState?.regeneratePairing()
            return
        }
        #endif
        Task { await server?.startAddingDevice() }
    }

    private func regeneratePairing() {
        dialog.confirmation = ""
        startPairing()
    }

    private func perform(_ flow: IOSSyncFlow) {
        #if DEBUG
        if dialog.fixtureState != nil {
            dialog.fixtureState?.perform(flow, confirmation: dialog.confirmation)
            return
        }
        #endif
        switch flow {
        case .switchRoute(_, let destination):
            applyRoute(destination)
        case .addDevice:
            let confirmation = dialog.confirmation
            Task { await server?.confirmAddingDevice(confirmation) }
        case .removeDevice:
            Task {
                if await server?.changeKey() == true { dialog.removing = false }
            }
        case .recovery:
            Task {
                if await server?.confirmRecoveryKey() == true {
                    IOSMotion.successFeedback(enabled: settings.hapticsEnabled)
                    AccessibilityNotification.Announcement("Recovery key saved").post()
                }
            }
        case .join, .changeKey:
            break
        }
    }

    private func cancel(_ flow: IOSSyncFlow) {
        #if DEBUG
        if dialog.fixtureState != nil {
            dialog.fixtureState?.dismiss()
            return
        }
        #endif
        switch flow {
        case .switchRoute:
            dialog.pendingRoute = nil
            dialog.routeError = nil
        case .addDevice, .join:
            Task { await server?.cancelPairing() }
        case .removeDevice:
            dialog.removing = false
        case .changeKey(.failed):
            server?.dismissKeyChangeFailure()
        case .changeKey(.progress):
            Task { await server?.cancelKeyChange() }
        case .changeKey(.finishing), .changeKey(.cancelling), .recovery:
            break
        }
    }

    private var scannerFixtureIsInvalid: Bool {
        #if DEBUG
        dialog.fixtureState?.fixture == .scanInvalid
        #else
        false
        #endif
    }

    private func openScanner() {
        guard !dialog.checkingCamera, !dialog.scanning else { return }
        #if DEBUG
        if let fixture = dialog.fixtureState?.fixture {
            dialog.scanUnavailable = fixture == .scanDenied
            dialog.scanning = !dialog.scanUnavailable
            return
        }
        #endif
        dialog.checkingCamera = true
        Task {
            defer { dialog.checkingCamera = false }
            let available = await IOSPairingCamera.requestAccess()
            guard way == .joinWithCode, route == .yourServer else { return }
            dialog.scanUnavailable = !available
            if available {
                focusedField = nil
                dialog.scanning = true
            }
        }
    }

    private func applyScannedCode(_ link: IOSScannedLink) {
        switch link {
        case .pairing(let scannedAddress, let code):
            address = scannedAddress.text
            credential = code
            clearIssue(for: .pairingCode)
        case .invite(let invite):
            selectWay(.newAccount)
            address = invite.address.text
            credential = invite.token
            clearIssue(for: .token)
            if !invite.headers.isEmpty {
                Task { _ = await server?.saveRequestHeaders(invite.headers, for: invite.address) }
            }
        }
        persistAddressDraft()
        dialog.scanning = false
        IOSMotion.lightImpact(enabled: settings.hapticsEnabled)
    }

    #if DEBUG
    private struct DebugAvailability: Equatable {
        let ready: Bool
        let busy: Bool
        let accountBusy: Bool
        let route: SyncRoute
        let active: Bool
        let removed: Bool
        let rejoining: Bool
        let flow: IOSSyncFlow?
        let flowVisible: Bool
        let syncICloud: Bool
        let canReceiveClips: Bool
    }

    private var debugAvailability: DebugAvailability {
        DebugAvailability(ready: initialized && runtime?.isForeground == true,
                          busy: busy, accountBusy: accountBusy, route: route,
                          active: isActive, removed: isRemoved, rejoining: rejoining, flow: flow,
                          flowVisible: dialog.flowVisible, syncICloud: canSyncICloudNow,
                          canReceiveClips: runtime?.push.canReceiveClips == true)
    }

    private func runDebugActions() {
        guard initialized, runtime?.isForeground == true, !busy else { return }
        let commands = IOSDebugSyncActions.shared
        if let setup = commands.setup {
            if route != .yourServer, flow == nil, !commands.selectedServer {
                commands.selectedServer = true
                selectRoute(.yourServer)
                return
            }
            if let flow, case .switchRoute = flow, dialog.pendingRoute == .yourServer,
               dialog.flowVisible, !accountBusy {
                perform(flow)
                return
            }
            if route == .yourServer, flow == nil, !isActive, !accountBusy, server != nil {
                commands.setup = nil
                if isRemoved && !rejoining { rejoin() }
                selectWay(setup.way)
                address = setup.address
                persistAddressDraft()
                credential = setup.credential
                clearIssue(for: way.field)
                submit()
                return
            }
        }
        guard !accountBusy else { return }
        if let press = commands.press, debugAction(for: press) != nil {
            commands.press = nil
            Task {
                try? await Task.sleep(for: IOSDebugSyncActions.pressDelay)
                debugAction(for: press)?()
            }
        }
        if let confirmation = commands.confirmation, !confirmation.isEmpty, dialog.flowVisible,
           let flow, case .addDevice(_, _, let expires, let now, false) = flow, (now ?? .now) < expires {
            commands.confirmation = nil
            dialog.confirmation = confirmation
            clearPairingMismatch()
            perform(flow)
        }
    }

    private func debugAction(for press: IOSDebugSyncActions.Press) -> (() -> Void)? {
        if let flow {
            guard dialog.flowVisible else { return nil }
            switch (press, flow) {
            case (.changeKey, .removeDevice), (.savedIt, .recovery), (.turnOff, .switchRoute):
                return { perform(flow) }
            default:
                return nil
            }
        }
        switch press {
        case .syncNow where route == .icloud && canSyncICloudNow: return syncICloudNow
        case .syncNow where route == .yourServer && isActive: return syncServerNow
        case .receiveClips where route == .yourServer && isActive && runtime?.push.canReceiveClips == true:
            return { Task { await runtime?.push.setReceivesClips(true) } }
        case .addDevice where route == .yourServer && isActive: return startPairing
        case .removeDevice where route == .yourServer && isActive: return removeDevice
        case .rejoin where route == .yourServer && isRemoved && !rejoining: return rejoin
        case .turnOff where route == .yourServer && isRemoved && !rejoining: return turnOff
        default: return nil
        }
    }
    #endif

    private func commitWebClientAddress() {
        let trimmed = webClientAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        webClientError = server?.setWebClientAddress(trimmed)
        guard webClientError == nil else { return }
        let saved = server?.webClientAddress ?? ""
        savedWebClientAddress = saved
        webClientAddress = saved
    }

    @ViewBuilder private func sentClipDelivery(_ push: IOSServerPush) -> some View {
        if push.storageUnavailable {
            Text("Secure storage is unavailable, so sent clips can’t be received.")
                .font(.yank(.footnote))
                .foregroundStyle(.secondary)
            Button("Try Again", action: push.retryDelivery)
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
            Button("Open Settings", action: AppSettingsLink.openNotificationSettings)
        case .waitingForRegistration:
            Text("Waiting for notification registration.")
                .font(.yank(.footnote))
                .foregroundStyle(.secondary)
        case .registrationFailed:
            Text("Notification registration failed, so sent clips can’t arrive.")
                .font(.yank(.footnote))
                .foregroundStyle(.secondary)
            Button("Try Again", action: push.retryDelivery)
        }
    }
}

@MainActor
@Observable
private final class IOSSyncDialog {
    var confirmation = ""
    var pendingRoute: SyncRoute?
    var queuedRoute: SyncRoute?
    var removing = false
    var removingDevice: SyncServerDevice?
    var makingRecoveryKey = false
    var removalNotice: String?
    var routeError: String?
    var scanning = false
    var scanUnavailable = false
    var checkingCamera = false

    #if DEBUG
    var fixtureState: IOSSyncFixtureState?
    var flowVisible = false
    #endif
}

private struct IOSSyncFlowHost<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View { content() }
}
