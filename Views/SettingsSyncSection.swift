// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
import SwiftUI

enum SyncSettingsFocus: Hashable {
    case devices, addDevice, recoveryKey, server, status, syncNow, waiting, inboxTokens, sharedLibraries
}

extension YankSyncSettings {
    /// A device that has not reached the server for this long shows when it last did.
    private static let unreachableAfter: TimeInterval = 3 * 24 * 60 * 60

    var syncController: ServerSyncController? { state.controller }
    var syncRoute: SyncRoute { state.route }

    @ViewBuilder
    var syncSection: some View {
        switch syncRoute {
        case .off:
            localDevices(detail: "Clips stay on this Mac")
        case .icloud:
            iCloudDevices
        case .yourServer:
            serverDevices
        }
    }

    func searchTarget(for name: String) -> SyncSettingsFocus {
        switch name.lowercased() {
        case "add device", "add a device": .addDevice
        case "remove", "remove device": .devices
        case "waiting clips": .waiting
        case "recovery key": .recoveryKey
        case "server", "server address": .server
        case "send to yank by email", "inbox tokens", "email tokens": .inboxTokens
        case "shared snippet libraries", "libraries": .sharedLibraries
        default: .devices
        }
    }

    // MARK: Device lists

    private func localDevices(detail: String) -> some View {
        Section {
            deviceRow(name: ThisMac.name, detail: detail, isThisMac: true, device: nil, busy: false)
        }
    }

    @ViewBuilder
    private var iCloudDevices: some View {
        let store = state.store
        Section {
            deviceRow(name: ThisMac.name, detail: store.syncStatus.devicesLine, isThisMac: true, device: nil, busy: false)
            ForEach(otherAppleDevices(besides: [])) { appleDeviceRow($0) }
            if case .failed(let message) = store.syncStatus {
                syncStatusRow(SyncCopy.problemHeadline,
                              reason: [message, SyncCopy.pathHint(for: store.syncFailureKind)].compactMap { $0 }.joined(separator: "\n"),
                              symbol: "exclamationmark.circle", isProblem: true)
                iCloudRetry(store.syncFailureKind)
            }
        }
        waitingClipsSection(store)
    }

    @ViewBuilder
    private var serverDevices: some View {
        if let controller = syncController {
            switch controller.accountStatus {
            case .needsPairingAgain:
                removedAccount(onServer: controller.serverAddress)
            case .active, .changingKey:
                activeServer(controller)
            default:
                localDevices(detail: "Clips stay on this Mac")
            }
        } else {
            localDevices(detail: "Clips stay on this Mac")
        }
    }

    @ViewBuilder
    private func activeServer(_ controller: ServerSyncController) -> some View {
        let busy = controller.isBusy || controller.keyChange != nil
        let recoveryKeyUnconfirmed = switch controller.accountStatus {
        case .active(_, true): true
        default: false
        }
        Section {
            if let list = controller.serverDevices {
                ForEach(list.devices.sorted(by: Self.listOrder)) { device in
                    deviceRow(name: device.name, detail: serverDetail(device, controller: controller),
                              isThisMac: device.current, device: device, busy: busy)
                }
            } else {
                deviceRow(name: ThisMac.name, detail: thisMacDetail(controller), isThisMac: true, device: nil, busy: busy)
            }
            ForEach(otherAppleDevices(besides: controller.serverDevices?.devices ?? [])) { appleDeviceRow($0) }
            let sync = YankSyncPresentation.status(controller.status, lastSynced: controller.lastSynced, now: .now)
            if sync.isProblem {
                syncStatusRow(sync.headline, reason: controller.statusMessage ?? sync.reason,
                              symbol: "exclamationmark.circle", isProblem: true)
                syncRow(.syncNow) {
                    Button(SyncCopy.tryAgain, action: controller.retry)
                        .buttonStyle(.bordered)
                        .focused($syncFocus, equals: .syncNow)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .disabled(busy)
                }
            }
        }
        .task(id: controller.devices.map(\.id)) { await controller.refreshServerDevices() }
        Section {
            syncRow(.recoveryKey) {
                LabeledContent("Recovery key") {
                    HStack(spacing: Space.md) {
                        Text(recoveryKeyStatus(controller)).foregroundStyle(.secondary)
                        if recoveryKeyUnconfirmed {
                            Button("Save it…") { state.deferredRecoveryKeyAccount = nil }
                                .disabled(controller.recoveryKey == nil || busy)
                        } else {
                            Button("Make a new one…") { makeNewRecoveryKey(controller) }
                                .disabled(busy || controller.recoveryKey != nil)
                        }
                    }
                    .buttonStyle(.bordered)
                }
            }
            syncRow(.inboxTokens) {
                Toggle("Send to Yank by email", isOn: Binding(
                    get: { controller.emailSwitchIsOn },
                    set: { setEmailSwitch(controller, on: $0) }
                ))
                .focused($syncFocus, equals: .inboxTokens)
                .disabled(busy || state.emailSwitching || controller.inboxTokensLoading)
            }
            syncRow(.server) {
                LabeledContent("Server") {
                    Text(displayAddress(controller.serverAddress))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                        .help(controller.serverAddress)
                        .frame(maxWidth: 216, alignment: .trailing)
                }
            }
        }
        otherTokensSection(controller: controller, busy: busy)
        sharedLibrariesSection(controller: controller, busy: busy)
    }

    private static func listOrder(_ first: SyncServerDevice, _ second: SyncServerDevice) -> Bool {
        if first.current != second.current { return first.current }
        return first.name.localizedStandardCompare(second.name) == .orderedAscending
    }

    private func thisMacDetail(_ controller: ServerSyncController) -> String {
        controller.status == .syncing ? SyncCopy.syncingHeadline : "Up to date"
    }

    private func serverDetail(_ device: SyncServerDevice, controller: ServerSyncController) -> String {
        if device.current { return thisMacDetail(controller) }
        let lastSeen = Date(timeIntervalSince1970: TimeInterval(device.lastUsedAt))
        guard Date.now.timeIntervalSince(lastSeen) > Self.unreachableAfter else { return "Up to date" }
        return "Can’t reach it since \(lastSeen.formatted(.dateTime.day().month(.abbreviated)))"
    }

    private func deviceRow(name: String, detail: String?, isThisMac: Bool, device: SyncServerDevice?,
                           busy: Bool) -> some View {
        syncRow(isThisMac ? SyncSettingsFocus.devices : nil) {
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
                } else if let device {
                    Menu {
                        Button("Remove", role: .destructive) { state.removingDevice = device }
                    } label: {
                        Image(systemName: "ellipsis")
                    }
                    .menuStyle(.borderedButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .disabled(busy)
                    .accessibilityLabel("Actions for \(name)")
                }
            }
        }
    }

    /// Apple devices that sync through this Apple Account and are not already listed as server devices.
    private func otherAppleDevices(besides server: [SyncServerDevice]) -> [SyncAppleDevice] {
        SyncDeviceRow.merged(server: server, apple: state.appStatus.appleDevices).compactMap { row in
            guard case .apple(let device) = row, !device.isCurrent else { return nil }
            return device
        }
    }

    /// An Apple device cannot be removed from Yank, so its row says how it signed in where Remove would be.
    private func appleDeviceRow(_ device: SyncAppleDevice) -> some View {
        syncRow {
            VStack(alignment: .leading, spacing: Space.xxs) {
                Text(device.name).lineLimit(1).help(device.name)
                Text(SyncAppleDevice.note)
                    .font(.system(size: TypeScale.caption))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }

    private func removedAccount(onServer address: String) -> some View {
        Section {
            syncRow(.server) {
                LabeledContent("Server") { Text(displayAddress(address)).lineLimit(1).truncationMode(.middle) }
            }
            syncStatusRow(YankSyncPresentation.removed, reason: YankSyncPresentation.removedDetail, isProblem: true)
            syncRow {
                HStack {
                    Button("Add this Mac again") { state.showConnect = true }
                    Button("Turn off sync") { applySyncRoute(.off) }
                }
                .buttonStyle(.bordered)
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
    }

    // MARK: Add device

    func continueAddingDevice(_ choice: YankAddDeviceChoice) {
        state.showAddDevice = false
        switch choice {
        case .icloud:
            if syncRoute == .icloud {
                state.showICloudAdd = true
            } else {
                state.afterRoute = .icloud
                chooseSyncRoute(.icloud)
            }
        case .server:
            if syncRoute != .yourServer {
                state.afterRoute = .server
                chooseSyncRoute(.yourServer)
            } else {
                openServerAdd()
            }
        }
    }

    private func openServerAdd() {
        guard let controller = syncController else { return }
        if case .active = controller.accountStatus {
            Task { await controller.startAddingDevice() }
        } else {
            state.showConnect = true
        }
    }

    private func finishRouteChange() {
        guard let next = state.afterRoute else { return }
        state.afterRoute = nil
        switch next {
        case .icloud: state.showICloudAdd = true
        case .server: openServerAdd()
        }
    }

    /// An invite link, a pairing link or a saved recovery key: whichever the person pastes.
    func connect() {
        guard let controller = syncController, !controller.isBusy else { return }
        let text = state.connectText.trimmingCharacters(in: .whitespacesAndNewlines)
        state.connectProblem = nil
        Task {
            if let invite = SyncInviteLink(parsing: text) {
                await controller.connect(invite: invite)
            } else if let pairing = SyncPairingLink(parsing: text) {
                await controller.joinWithCode(address: pairing.address.text, code: pairing.code)
            } else if let saved = SyncRecoveryKeySheet.savedKey(in: text) {
                await controller.joinWithRecoveryKey(address: saved.address, key: saved.key)
            } else {
                state.connectProblem = "That is not an invite link, a pairing link or a saved recovery key."
                return
            }
            if controller.setupIssue == nil, controller.actionError == nil { state.showConnect = false }
        }
    }

    // MARK: Route

    func chooseSyncRoute(_ route: SyncRoute) {
        guard route != syncRoute else { return finishRouteChange() }
        let leavingServer = syncRoute == .yourServer && isServerSetUp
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
        guard let change = state.appStatus.changeSyncRoute else {
            if route != .yourServer { state.manager.setSyncEnabled(route == .icloud) }
            state.pendingSyncRoute = nil
            finishRouteChange()
            return
        }
        state.syncRouteChanging = true
        Task {
            let changed = await change(route)
            state.syncRouteChanging = false
            state.pendingSyncRoute = nil
            if changed { finishRouteChange() } else { state.afterRoute = nil }
        }
    }

    /// The new key shows in the save sheet; the old one stops working as soon as it is made.
    private func makeNewRecoveryKey(_ controller: ServerSyncController) {
        state.deferredRecoveryKeyAccount = nil
        Task { await controller.makeNewRecoveryKey() }
    }

    private func recoveryKeyStatus(_ controller: ServerSyncController) -> String {
        if recoveryKeyUnconfirmed { return "Not saved yet" }
        guard let saved = controller.serverDevices?.recoverySetAt else { return "Saved" }
        let date = Date(timeIntervalSince1970: TimeInterval(saved)).formatted(.dateTime.day().month(.abbreviated))
        return "Saved \(date)"
    }

    private func setEmailSwitch(_ controller: ServerSyncController, on: Bool) {
        guard !state.emailSwitching else { return }
        guard on else {
            state.showTurnOffEmail = true
            return
        }
        state.emailSwitching = true
        Task {
            let address = "\(displayAddress(controller.serverAddress))/v1/inbox/email"
            state.emailKeys = await controller.turnOnEmailSwitch(address: address)
            state.emailSwitching = false
        }
    }

    func turnOffEmail(_ controller: ServerSyncController) {
        guard !state.emailSwitching else { return }
        state.emailSwitching = true
        Task {
            _ = await controller.turnOffEmailSwitch()
            state.emailSwitching = false
            state.showTurnOffEmail = false
        }
    }

    func displayAddress(_ address: String) -> String {
        guard let port = address.lastIndex(of: ":") else { return address }
        let suffix = address[port...]
        if (address.hasPrefix("https://") && suffix == ":443") || (address.hasPrefix("http://") && suffix == ":80") {
            return String(address[..<port])
        }
        return address
    }

    // MARK: Pieces

    @ViewBuilder
    private func otherTokensSection(controller: ServerSyncController, busy: Bool) -> some View {
        Section {
            ForEach(controller.inboxTokens.filter { !EmailSwitch.owns($0) }) { token in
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
            syncRow {
                Button("New token…") { state.showNewToken = true }
                    .buttonStyle(.bordered)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .disabled(busy)
            }
        } header: {
            Text("Other tokens").font(.system(size: TypeScale.caption, weight: .semibold))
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
    private func iCloudRetry(_ failureKind: SyncFailureKind?) -> some View {
        syncRow(.syncNow) {
            HStack {
                if SyncCopy.actions(for: failureKind).contains(.openSettings) {
                    Button(SyncCopy.title(for: .openSettings)) { SyncSystemSettings.openAppleIDPane() }
                }
                Button(SyncCopy.tryAgain) {
                    NotificationCenter.default.post(name: .yankSyncNowRequested, object: nil)
                }
                .focused($syncFocus, equals: .syncNow)
            }
            .buttonStyle(.bordered)
            .frame(maxWidth: .infinity, alignment: .trailing)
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
