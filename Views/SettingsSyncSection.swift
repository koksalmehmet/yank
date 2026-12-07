// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
import SwiftUI

struct SyncSetupForm: Equatable {
    var way: SyncWay = .newAccount
    var address = ""
    var addressWasEdited = false
    var webClientAddress = ""
    var webClientWasEdited = false
    var webClientIssue: String?
    var credential = ""
    var confirmation = ""
    var readdingMac = false
    var recoveryOverSetup = false
    var issue: ServerSyncSetupIssue?
}

enum SyncSettingsFocus: Hashable {
    case route, account, address, credential, submit, server, webClient, status, syncNow, waiting, addDevice, removeDevice, web, inboxTokens, sharedLibraries
}

extension YankSyncSettings {
    var syncController: ServerSyncController? { state.controller }
    var syncRoute: SyncRoute { state.route }

    var syncSetupIssue: ServerSyncSetupIssue? { state.syncForm.issue ?? syncController?.setupIssue }

    @ViewBuilder
    var syncSection: some View {
        if syncRoute != .yourServer { thisMacSection }
        switch syncRoute {
        case .off: EmptyView()
        case .icloud: iCloudRoute
        case .yourServer: serverRoute
        }
    }

    func searchTarget(for name: String) -> SyncSettingsFocus {
        #if DEBUG
        let fixtureConnected = state.fixtureRoute == nil && DebugSyncSettings.fixture?.isConnected == true
        let fixtureRemoved = state.fixtureRoute == nil && DebugSyncSettings.fixture == .removed
        let fixtureWaiting = state.fixtureRoute == nil && DebugSyncSettings.fixture == .icloudWaiting
        #else
        let fixtureConnected = false
        let fixtureRemoved = false
        let fixtureWaiting = false
        #endif
        let accountRemoved = switch syncController?.accountStatus {
        case .needsPairingAgain: true
        default: false
        }
        let removed = !state.syncForm.readdingMac && (fixtureRemoved || accountRemoved)
        let connected = syncRoute == .yourServer && (isServerSetUp || fixtureConnected) && state.sheetTitle == nil
        let canEditSetup = syncRoute == .yourServer && state.sheetTitle == nil && !connected && !removed
        let canSyncICloud: Bool
        if case .localOnly = state.store.syncStatus {
            canSyncICloud = DebugSyncSettings.usesFixture
        } else {
            canSyncICloud = true
        }

        switch name.lowercased() {
        case "account" where canEditSetup: return .account
        case "server address" where canEditSetup: return .address
        case "server address" where connected || removed || fixtureConnected: return .server
        case "web client address" where connected || fixtureConnected: return .webClient
        case "status" where syncRoute != .off && !canEditSetup: return .status
        case "sync now", "try again":
            return (syncRoute == .icloud && canSyncICloud) || (connected || fixtureConnected) ? .syncNow : .route
        case "waiting clips":
            return syncRoute == .icloud && (!state.store.visibleWaitingClips.isEmpty || fixtureWaiting) ? .waiting : .route
        case "add device", "add a device": return connected || fixtureConnected ? .addDevice : .route
        case "change account key…", "change account key": return connected || fixtureConnected ? .removeDevice : .route
        case "open yank on the web": return connected || fixtureConnected ? .web : .route
        case "inbox tokens", "email tokens": return connected || fixtureConnected ? .inboxTokens : .route
        case "shared snippet libraries", "libraries": return connected || fixtureConnected ? .sharedLibraries : .route
        default:
            if canEditSetup, let way = SyncWay.allCases.first(where: {
                $0.fieldTitle.caseInsensitiveCompare(name) == .orderedSame
            }) {
                changeSyncWay(way)
                return .credential
            }
            return .route
        }
    }

    static var thisMacName: String { Host.current().localizedName ?? "This Mac" }

    @ViewBuilder
    private var thisMacSection: some View {
        Section {
            let status = state.store.syncStatus
            deviceRow(
                name: Self.thisMacName,
                detail: syncRoute == .off ? "Clips stay on this Mac" : status.devicesLine,
                isThisMac: true, busy: false
            )
        }
    }

    private func deviceRow(name: String, detail: String?, isThisMac: Bool, busy: Bool) -> some View {
        syncRow {
            HStack(spacing: Space.md) {
                VStack(alignment: .leading, spacing: Space.xxs) {
                    Text(name).lineLimit(1).help(name)
                    if let detail {
                        Text(detail)
                            .font(.system(size: TypeScale.caption))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: Space.md)
                if isThisMac {
                    Text("This Mac")
                        .font(.system(size: TypeScale.caption))
                        .foregroundStyle(.secondary)
                } else {
                    Menu {
                        Button("Remove", role: .destructive) { state.showChangeAccountKey = true }
                    } label: {
                        Image(systemName: "ellipsis")
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .disabled(busy)
                    .accessibilityLabel("Actions for \(name)")
                }
            }
        }
    }

    func continueAddingDevice(_ choice: YankAddDeviceChoice) {
        state.showAddDevice = false
        switch choice {
        case .icloud:
            if syncRoute != .icloud { chooseSyncRoute(.icloud) }
        case .server:
            if syncRoute != .yourServer {
                chooseSyncRoute(.yourServer)
            } else if let controller = syncController, case .active = controller.accountStatus {
                Task { await controller.startAddingDevice() }
            }
        }
    }

    func chooseSyncRoute(_ route: SyncRoute) {
        guard route != syncRoute else { return }
        #if DEBUG
        let fixtureConnected = state.fixtureRoute == nil && DebugSyncSettings.fixture?.isConnected == true
        #else
        let fixtureConnected = false
        #endif
        let leavingServer = syncRoute == .yourServer && (fixtureConnected || isServerSetUp)
        if syncRoute == .icloud || leavingServer {
            state.pendingSyncRoute = route
        } else {
            applySyncRoute(route)
        }
    }

    private var isServerSetUp: Bool {
        switch syncController?.accountStatus {
        case .active, .changingKey, .joining: true
        default: false
        }
    }

    func applySyncRoute(_ route: SyncRoute) {
        guard !state.syncRouteChanging else { return }
        #if DEBUG
        if DebugSyncSettings.usesFixture {
            state.fixtureRoute = route
            dismissFixtureSheet()
            state.syncForm = SyncSetupForm()
            state.pendingSyncRoute = nil
            return
        }
        #endif
        guard let change = state.appStatus.changeSyncRoute else {
            if route != .yourServer { state.manager.setSyncEnabled(route == .icloud) }
            state.pendingSyncRoute = nil
            return
        }
        state.syncRouteChanging = true
        Task {
            let changed = await change(route)
            state.syncRouteChanging = false
            state.pendingSyncRoute = nil
            if changed {
                state.syncForm = SyncSetupForm()
                syncFocus = .route
            }
        }
    }

    @ViewBuilder
    private var serverRoute: some View {
        #if DEBUG
        if state.fixtureRoute == nil, let fixture = DebugSyncSettings.fixture, fixture == .removed, !state.syncForm.readdingMac {
            removedAccount(onServer: DebugSyncFixture.server)
        } else if state.fixtureRoute == nil, let fixture = DebugSyncSettings.fixture, fixture.isConnected {
            fixtureConnectedSection(fixture)
        } else {
            liveServerRoute
        }
        #else
        liveServerRoute
        #endif
    }

    @ViewBuilder
    private var liveServerRoute: some View {
        if let controller = syncController {
            switch controller.accountStatus {
            case .needsPairingAgain where !state.syncForm.readdingMac:
                removedAccount(onServer: controller.serverAddress)
            case .active where state.syncForm.recoveryOverSetup && state.recoveryKeyToShow != nil:
                setupServerForm
            case .active, .changingKey:
                connectedServer(
                    address: displayAddress(controller.serverAddress),
                    status: { YankSyncPresentation.status(controller.status, lastSynced: controller.lastSynced, now: $0) },
                    problemReason: controller.statusMessage,
                    devices: controller.devices.sorted { first, second in
                        if first.id == controller.deviceID { return second.id != controller.deviceID }
                        if second.id == controller.deviceID { return false }
                        return first.name.value.localizedStandardCompare(second.name.value) == .orderedAscending
                    }.map {
                        ($0.id, $0.id == controller.deviceID ? Self.thisMacName : $0.name.value,
                         $0.id == controller.deviceID ? nil : $0.platform.value)
                    },
                    busy: controller.isBusy || controller.keyChange != nil,
                    syncing: controller.status == .syncing,
                    retry: controller.retry
                )
            default:
                setupServerForm
            }
        } else {
            setupServerForm
        }
    }

    private var setupServerForm: some View {
        Section {
            syncRow(.account) {
                Picker("Account", selection: Binding(get: { state.syncForm.way }, set: { changeSyncWay($0) })) {
                    ForEach(SyncWay.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.menu)
                .focused($syncFocus, equals: .account)
            }
            syncRow(.address) {
                VStack(alignment: .leading, spacing: Space.xs) {
                    LabeledContent("Server address") {
                        TextField("Server address", text: serverAddress, prompt: Text("https://"))
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .disableAutocorrection(true)
                            .frame(width: 216)
                            .focused($syncFocus, equals: .address)
                            .onSubmit(submitFilledSyncForm)
                    }
                    setupError(for: .address)
                }
            }
            syncRow(.credential) {
                VStack(alignment: .leading, spacing: Space.xs) {
                    LabeledContent(state.syncForm.way.fieldTitle) {
                        Group {
                            if state.syncForm.way == .newAccount || state.syncForm.way == .useRecoveryKey {
                                SecureField(state.syncForm.way.fieldTitle, text: serverCredential)
                            } else {
                                TextField(state.syncForm.way.fieldTitle, text: serverCredential)
                            }
                        }
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .disableAutocorrection(true)
                        .frame(width: 216)
                        .focused($syncFocus, equals: .credential)
                        .onSubmit(submitFilledSyncForm)
                    }
                    if state.syncForm.way == .useRecoveryKey {
                        Button("Paste key") {
                            guard let saved = NSPasteboard.general.string(forType: .string), !saved.isEmpty else {
                                state.syncForm.issue = .init(field: .recoveryKey, message: "Nothing to paste. Copy your saved key first.")
                                return
                            }
                            serverCredential.wrappedValue = saved
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    syncNote(credentialHint)
                    setupError(for: state.syncForm.way.field)
                }
            }
            if syncController?.canEditRequestHeaders == true {
                advancedHeaders(for: state.syncForm.address)
            }
            syncRow(.submit) {
                Button(state.syncForm.way.action, action: submitSyncForm)
                    .buttonStyle(.borderedProminent)
                    .focused($syncFocus, equals: .submit)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .disabled(syncController?.isBusy == true)
    }

    private var serverAddress: Binding<String> {
        Binding(get: { state.syncForm.address }, set: {
            state.syncForm.address = $0
            state.syncForm.addressWasEdited = true
            clearSyncIssue(.address)
        })
    }

    private var credentialHint: String {
        switch state.syncForm.way {
        case .newAccount: "Use the enrolment token from your server setup."
        case .joinWithCode: "On your other device, open Sync and choose Add device."
        case .useRecoveryKey: "Paste the key you saved when you created the account."
        }
    }

    private func advancedHeaders(for rawAddress: String, busy: Bool = false) -> some View {
        let address = try? ServerSyncSetupIssue.parseAddress(rawAddress)
        return syncRow {
            DisclosureGroup("Advanced") {
                LabeledContent("Optional server headers") {
                    Button("Edit headers") { state.headersAddress = address }
                        .disabled(address == nil || syncController?.canEditRequestHeaders != true || busy)
                }
            }
        }
    }

    private var serverCredential: Binding<String> {
        Binding(get: { state.syncForm.credential }, set: {
            if state.syncForm.way == .useRecoveryKey, let saved = SyncRecoveryKeySheet.savedKey(in: $0) {
                state.syncForm.credential = saved.key
                if state.syncForm.address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    serverAddress.wrappedValue = saved.address
                }
            } else {
                state.syncForm.credential = $0
            }
            clearSyncIssue(state.syncForm.way.field)
        })
    }

    @ViewBuilder
    private func setupError(for field: ServerSyncSetupIssue.Field) -> some View {
        if let issue = syncSetupIssue, issue.field == field {
            Text(issue.message)
                .foregroundStyle(Color.yankDanger)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    func changeSyncWay(_ way: SyncWay) {
        guard way != state.syncForm.way else { return }
        let apply = {
            for field in [ServerSyncSetupIssue.Field.address, .token, .pairingCode, .recoveryKey] {
                clearSyncIssue(field)
            }
            state.syncForm.way = way
            state.syncForm.credential = ""
        }
        if let controller = syncController, case .settingUp = controller.accountStatus {
            Task { if await controller.cancelSetup() { apply() } }
        } else {
            apply()
        }
    }

    private func clearSyncIssue(_ field: ServerSyncSetupIssue.Field) {
        if state.syncForm.issue?.field == field { state.syncForm.issue = nil }
        syncController?.clearSetupIssue(for: field)
    }

    private func submitFilledSyncForm() {
        guard !state.syncForm.address.isEmpty, !state.syncForm.credential.isEmpty else { return }
        submitSyncForm()
    }

    func submitSyncForm() {
        #if DEBUG
        if DebugSyncSettings.usesFixture {
            validateFixtureForm()
            if let issue = state.syncForm.issue { focusSetupIssue(issue) }
            return
        }
        #endif
        guard let controller = syncController, !controller.isBusy else { return }
        state.syncForm.recoveryOverSetup = state.syncForm.way == .newAccount
        let form = state.syncForm
        Task {
            switch form.way {
            case .newAccount: await controller.createAccount(address: form.address, enrollmentToken: form.credential)
            case .joinWithCode: await controller.joinWithCode(address: form.address, code: form.credential)
            case .useRecoveryKey: await controller.joinWithRecoveryKey(address: form.address, key: form.credential)
            }
            if let issue = controller.setupIssue { focusSetupIssue(issue) }
        }
    }

    func focusSetupIssue(_ issue: ServerSyncSetupIssue) {
        syncFocus = issue.field == .address ? .address : .credential
    }

    func populateSyncForm() {
        #if DEBUG
        if let fixture = DebugSyncSettings.fixture, !state.fixtureDidLoad {
            loadFixtureForm(fixture)
            state.fixtureDidLoad = true
        }
        #endif
        fillKnownServerAddress(syncController?.serverAddress)
        if !state.syncForm.webClientWasEdited {
            state.syncForm.webClientAddress = syncController?.webClientAddress ?? ""
        }
        if let issue = syncSetupIssue { focusSetupIssue(issue) }
    }

    func fillKnownServerAddress(_ address: String?) {
        guard !state.syncForm.addressWasEdited, state.syncForm.address.isEmpty, let address else { return }
        state.syncForm.address = displayAddress(address)
    }

    func displayAddress(_ address: String) -> String {
        guard let port = address.lastIndex(of: ":") else { return address }
        let suffix = address[port...]
        if (address.hasPrefix("https://") && suffix == ":443") || (address.hasPrefix("http://") && suffix == ":80") {
            return String(address[..<port])
        }
        return address
    }

    private func removedAccount(onServer address: String) -> some View {
        Section {
            serverAddressRow(displayAddress(address))
            syncStatusRow(YankSyncPresentation.removed, reason: YankSyncPresentation.removedDetail, isProblem: true)
            syncRow {
                HStack {
                    Button("Add this Mac again") { rejoinServer(address: address) }
                    Button("Turn off sync") { applySyncRoute(.off) }
                }
                .buttonStyle(.bordered)
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
    }

    func rejoinServer(address: String) {
        state.syncForm = SyncSetupForm(way: .joinWithCode, address: displayAddress(address), readdingMac: true)
        syncFocus = .route
    }

    @ViewBuilder
    func connectedServer(address: String, status: @escaping (Date) -> YankSyncPresentation.Status,
                         problemReason: String? = nil, devices: [(id: Data, name: String, kind: SyncDevicePlatform?)],
                         busy: Bool = false, syncing: Bool = false, retry: @escaping () -> Void = {}) -> some View {
        let recoveryKeyUnconfirmed = switch syncController?.accountStatus {
        case .active(_, true): true
        default: false
        }
        Section {
            serverAddressRow(address)
            webClientAddressRow
            syncRow(.web) {
                Button("Open Yank on the web") {
                    guard let clientOrigin = syncController?.webClientOriginForLinks,
                          var components = URLComponents(string: clientOrigin) else { return }
                    let server = displayAddress(syncController?.serverAddress ?? address)
                    if !server.isEmpty {
                        components.queryItems = [URLQueryItem(name: "server", value: server)]
                    }
                    guard let url = components.url else { return }
                    NSWorkspace.shared.open(url)
                }
                .buttonStyle(.bordered)
                .focused($syncFocus, equals: .web)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .disabled(syncController?.webClientOriginForLinks == nil)
            }
        }
        Section {
            ForEach(devices, id: \.id) { device in
                deviceRow(name: device.name, detail: device.kind?.label,
                          isThisMac: device.id == syncController?.deviceID, busy: busy)
            }
        }
        Section {
            syncRow(.status) {
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    let sync = status(context.date)
                    let inboxNotice = problemReason == SyncCopy.inboxNeedsAnotherDevice ? problemReason : nil
                    syncStatusContent(sync.headline,
                                      reason: sync.isProblem ? problemReason ?? sync.reason : inboxNotice,
                                      symbol: sync.isProblem ? "exclamationmark.circle" : nil,
                                      isProblem: sync.isProblem)
                }
            }
            if status(.now).isProblem {
                syncRow(.syncNow) {
                    Button(SyncCopy.tryAgain, action: retry)
                        .buttonStyle(.bordered)
                        .focused($syncFocus, equals: .syncNow)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .disabled(busy || syncing)
                }
            }
            if let key = syncController?.recoveryKey, key.accountID == state.deferredRecoveryKeyAccount {
                syncRow {
                    Button("Save recovery key") { state.deferredRecoveryKeyAccount = nil }
                        .buttonStyle(.bordered)
                }
            }
            if syncController?.canEditRequestHeaders == true {
                advancedHeaders(for: address, busy: busy)
            }
            if recoveryKeyUnconfirmed {
                syncNote("Save recovery key before removing a device.")
            }
        }
        if let controller = syncController, case .active = controller.accountStatus {
            inboxTokensSection(controller: controller, busy: busy)
            sharedLibrariesSection(controller: controller, busy: busy)
        }
    }

    @ViewBuilder
    private func inboxTokensSection(controller: ServerSyncController, busy: Bool) -> some View {
        Section {
            ForEach(controller.inboxTokens) { token in
                syncRow {
                    HStack(spacing: Space.md) {
                        VStack(alignment: .leading, spacing: Space.xxs) {
                            Text(token.name)
                                .lineLimit(1)
                            Text(inboxTokenMeta(token))
                                .font(.system(size: TypeScale.caption))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: Space.sm)
                        Button("Revoke", role: .destructive) {
                            Task { _ = await controller.deleteInboxToken(id: token.id) }
                        }
                        .buttonStyle(.bordered)
                        .disabled(busy)
                    }
                }
            }
            syncRow(.inboxTokens) {
                Button("New token…") { state.showNewToken = true }
                    .buttonStyle(.bordered)
                    .focused($syncFocus, equals: .inboxTokens)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .disabled(busy)
            }
        } header: {
            Text("Inbox tokens").font(.system(size: TypeScale.caption, weight: .semibold))
        }
        .task(id: controller.accountStatus) {
            await controller.refreshInboxTokens()
        }
    }

    @ViewBuilder
    private func sharedLibrariesSection(controller: ServerSyncController, busy: Bool) -> some View {
        let openedIDs = Set(controller.sharedLibraries.map(\.idHex))
        let unopenedIssues = controller.librarySyncIssues
            .filter { !openedIDs.contains($0.key) }
            .sorted { $0.key < $1.key }
        Section {
            ForEach(controller.sharedLibraries) { library in
                let isOwner = library.owner == controller.accountIDHex
                let otherMembers = library.members.filter { $0.accountId != controller.accountIDHex }
                let issue = controller.librarySyncIssues[library.idHex]
                let canChangeMembership = library.syncsWithAccount && !library.closed
                syncRow {
                    HStack(spacing: Space.sm) {
                        VStack(alignment: .leading, spacing: Space.xxs) {
                            Text(library.name)
                                .lineLimit(1)
                            Text(librarySummaryText(library, isOwner: isOwner))
                                .font(.system(size: TypeScale.caption))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            if library.closed {
                                Text(library.closesAt.map { SyncCopy.closedLibraryNotice(closesAt: $0, locale: locale) }
                                    ?? SyncCopy.libraryClosed)
                                    .font(.system(size: TypeScale.caption))
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            if let issue {
                                Text(issue)
                                    .font(.system(size: TypeScale.caption))
                                    .foregroundStyle(.orange)
                                    .lineLimit(2)
                            }
                        }
                        Spacer(minLength: Space.sm)
                        if issue != nil {
                            Button("Retry") {
                                controller.scheduleLibrarySync()
                            }
                            .buttonStyle(.bordered)
                            .disabled(busy)
                        }
                        if canChangeMembership && isOwner {
                            Button("Invite") {
                                Task {
                                    if let url = await controller.createSharedLibraryInvite(libraryID: library.id) {
                                        state.libraryInviteLink = (library.name, url)
                                    }
                                }
                            }
                            .buttonStyle(.bordered)
                            .disabled(busy)
                        }
                        if library.isLocalCopy || (library.syncsWithAccount && (!library.closed || !isOwner)) {
                            Button(library.isLocalCopy ? "Delete" : "Leave", role: .destructive) {
                                state.pendingLeaveLibrary = library
                            }
                            .buttonStyle(.bordered)
                            .disabled(busy)
                        }
                    }
                }
                if canChangeMembership && isOwner {
                    ForEach(otherMembers) { member in
                        syncRow {
                            HStack(spacing: Space.sm) {
                                Text("Member \(String(member.accountId.prefix(8)))")
                                    .font(.system(size: TypeScale.caption))
                                    .foregroundStyle(.secondary)
                                    .help(member.accountId)
                                    .padding(.leading, Space.md)
                                Spacer(minLength: Space.sm)
                                Button("Remove member", role: .destructive) {
                                    state.pendingRemoveMember = (library, member)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .disabled(busy)
                            }
                        }
                    }
                }
            }
            ForEach(unopenedIssues, id: \.key) { libraryID, message in
                syncRow {
                    HStack(spacing: Space.sm) {
                        VStack(alignment: .leading, spacing: Space.xxs) {
                            Text("Shared library \(String(libraryID.prefix(8)))")
                                .lineLimit(1)
                            Text(message)
                                .font(.system(size: TypeScale.caption))
                                .foregroundStyle(.orange)
                                .lineLimit(2)
                        }
                        Spacer(minLength: Space.sm)
                        Button("Retry") {
                            controller.scheduleLibrarySync()
                        }
                        .buttonStyle(.bordered)
                        .disabled(busy)
                    }
                }
            }
            syncRow(.sharedLibraries) {
                HStack(spacing: Space.sm) {
                    Spacer()
                    Button("Join library…") { state.showJoinLibrary = true }
                        .buttonStyle(.bordered)
                        .disabled(busy)
                    Button("New library…") { state.showNewLibrary = true }
                        .buttonStyle(.bordered)
                        .focused($syncFocus, equals: .sharedLibraries)
                        .disabled(busy)
                }
            }
        } header: {
            Text("Shared snippet libraries").font(.system(size: TypeScale.caption, weight: .semibold))
        }
        .task(id: controller.accountStatus) {
            if case .active = controller.accountStatus, state.pendingJoinLibraryLink != nil {
                state.showJoinLibrary = true
            }
            await controller.syncSharedLibraries()
        }
    }

    private func inboxTokenMeta(_ token: SyncInboxToken) -> String {
        let used: String
        if let lastUsed = token.lastUsed {
            let date = Date(timeIntervalSince1970: Double(lastUsed))
            used = "Last used \(date.formatted(date: .abbreviated, time: .shortened))"
        } else {
            used = "Never used"
        }
        return "\(token.kind.label) · \(used)"
    }

    private func librarySummaryText(_ library: SharedSnippetLibrary, isOwner: Bool) -> String {
        let snippets = library.liveSnippets.count
        let members = max(1, library.members.count)
        let snippetWord = snippets == 1 ? "1 snippet" : "\(snippets) snippets"
        if library.isLocalCopy { return snippetWord }
        let memberWord = members == 1 ? "1 member" : "\(members) members"
        return isOwner ? "\(snippetWord) · \(memberWord) · Creator" : "\(snippetWord) · \(memberWord)"
    }

    @ViewBuilder
    private var iCloudRoute: some View {
        #if DEBUG
        if DebugSyncSettings.usesFixture {
            Section {
                syncStatusRow("Synced 2 minutes ago", symbol: "checkmark.circle")
                syncRow(.syncNow) {
                    Button(SyncCopy.syncNow) {}
                        .buttonStyle(.bordered)
                        .focused($syncFocus, equals: .syncNow)
                }
            } footer: {
                syncNote(SyncCopy.encryption(.complete))
            }
            if DebugSyncSettings.fixture == .icloudWaiting, state.fixtureRoute == nil {
                fixtureWaitingClips
            }
        } else {
            liveICloudRoute
        }
        #else
        liveICloudRoute
        #endif
    }

    @ViewBuilder
    private var liveICloudRoute: some View {
        let store = state.store
        Section {
            switch store.syncStatus {
            case .localOnly(let reason):
                let text = switch reason {
                case .disabled: SyncCopy.disabled
                case .notProvisioned: SyncCopy.notProvisioned
                case .notAuthenticated: SyncCopy.signedOut
                }
                syncStatusRow(text)
            case .syncing:
                syncStatusRow(store.syncClipsReceived.map(SyncCopy.syncingWithCount) ?? SyncCopy.syncingHeadline,
                              symbol: SyncCopy.Symbol.syncing)
            case .healthy(let lastSynced):
                syncRow(.status) {
                    TimelineView(.periodic(from: .now, by: 30)) { context in
                        syncStatusContent(SyncCopy.syncedText(lastSynced: lastSynced, now: context.date),
                                          symbol: "checkmark.circle")
                    }
                }
            case .failed(let message):
                syncStatusRow(SyncCopy.problemHeadline,
                              reason: [message, SyncCopy.pathHint(for: store.syncFailureKind)].compactMap { $0 }.joined(separator: "\n"),
                              symbol: "exclamationmark.circle", isProblem: true)
            }
            iCloudActions(store.syncStatus, failureKind: store.syncFailureKind)
        } footer: {
            if case .localOnly = store.syncStatus {} else if let encryption = store.encryptionStatus {
                syncNote(SyncCopy.encryption(encryption))
            }
        }
        waitingClipsSection(store)
    }

    @ViewBuilder
    private func iCloudActions(_ status: SyncStatus, failureKind: SyncFailureKind?) -> some View {
        if case .localOnly = status {} else {
            let failed = status.isFailure
            syncRow(.syncNow) {
                HStack {
                    if failed, SyncCopy.actions(for: failureKind).contains(.openSettings) {
                        Button(SyncCopy.title(for: .openSettings)) { SyncSystemSettings.openAppleIDPane() }
                    }
                    Button(failed ? SyncCopy.tryAgain : SyncCopy.syncNow) {
                        NotificationCenter.default.post(name: .yankSyncNowRequested, object: nil)
                    }
                    .focused($syncFocus, equals: .syncNow)
                    .disabled(status == .syncing)
                }
                .buttonStyle(.bordered)
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
    }

    private func syncNote(_ text: String) -> some View {
        Text(text)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func serverAddressRow(_ address: String) -> some View {
        syncRow(.server) {
            LabeledContent("Server address") {
                Text(address)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .help(address)
                    .frame(maxWidth: 216, alignment: .trailing)
            }
        }
    }

    private var webClientAddressRow: some View {
        syncRow(.webClient) {
            VStack(alignment: .leading, spacing: Space.xs) {
                LabeledContent("Web client address") {
                    TextField("Web client address", text: webClientAddressBinding, prompt: Text("https://"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .disableAutocorrection(true)
                        .frame(width: 216)
                        .focused($syncFocus, equals: .webClient)
                        .onSubmit(saveWebClientAddress)
                }
                if let issue = state.syncForm.webClientIssue {
                    Text(issue)
                        .foregroundStyle(Color.yankDanger)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .onChange(of: syncFocus) { oldFocus, newFocus in
                if oldFocus == .webClient, newFocus != .webClient {
                    saveWebClientAddress()
                }
            }
        }
    }

    private var webClientAddressBinding: Binding<String> {
        Binding(get: { state.syncForm.webClientAddress }, set: { newValue in
            state.syncForm.webClientAddress = newValue
            state.syncForm.webClientWasEdited = true
            state.syncForm.webClientIssue = nil
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                _ = syncController?.setWebClientAddress("")
            } else if syncController?.setWebClientAddress(trimmed) == nil {
                state.syncForm.webClientIssue = nil
            }
        })
    }

    private func saveWebClientAddress() {
        let error = syncController?.setWebClientAddress(state.syncForm.webClientAddress)
        state.syncForm.webClientIssue = error
        if error == nil, let saved = syncController?.webClientAddress {
            state.syncForm.webClientAddress = saved
        }
    }

    private func syncStatusRow(_ text: String, reason: String? = nil, symbol: String? = nil,
                               isProblem: Bool = false) -> some View {
        syncRow(.status) {
            syncStatusContent(text, reason: reason, symbol: symbol, isProblem: isProblem)
        }
    }

    private func syncStatusContent(_ text: String, reason: String? = nil, symbol: String? = nil,
                                   isProblem: Bool = false) -> some View {
        LabeledContent("Status") {
            VStack(alignment: .trailing, spacing: Space.xxs) {
                HStack(spacing: Space.xs) {
                    if let symbol { Image(systemName: symbol).accessibilityHidden(true) }
                    Text(text)
                }
                if let reason { Text(reason).fixedSize(horizontal: false, vertical: true) }
            }
            .multilineTextAlignment(.trailing)
            .foregroundStyle(isProblem ? Color.yankDanger : Color.secondary)
        }
    }
}

private extension SyncStatus {
    var isFailure: Bool {
        if case .failed = self { return true }
        return false
    }

    var devicesLine: String {
        switch self {
        case .localOnly(let reason):
            switch reason {
            case .disabled: SyncCopy.disabled
            case .notProvisioned: SyncCopy.notProvisioned
            case .notAuthenticated: SyncCopy.signedOut
            }
        case .syncing: SyncCopy.syncingHeadline
        case .healthy: "Up to date"
        case .failed: SyncCopy.problemHeadline
        }
    }
}

private extension SyncDevicePlatform {
    var label: String {
        switch self {
        case .macOS: "Mac"
        case .iOS: "iPhone"
        case .windows: "Windows"
        case .android: "Android"
        case .linux: "Linux"
        case .web: "Browser"
        case .other(let raw): raw.isEmpty ? "Device" : raw
        }
    }
}
