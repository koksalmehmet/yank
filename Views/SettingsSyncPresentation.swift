// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import SwiftUI

extension YankSyncState {
    var sheetTitle: String? {
        if let pendingSyncRoute {
            return SyncSwitchRouteSheet.title(from: route, to: pendingSyncRoute)
        }
        if showChangeAccountKey { return SyncChangeAccountKeySheet.title }
        if headersAddress != nil { return "Headers" }
        if showNewToken { return "New token" }
        if showNewLibrary { return "New library" }
        if showJoinLibrary, let controller, case .active = controller.accountStatus { return "Join library" }
        if let invite = libraryInviteLink { return "Invite to \(invite.libraryName)" }
        if let library = pendingLeaveLibrary { return library.isLocalCopy ? "Delete library" : "Leave library" }
        if pendingRemoveMember != nil { return "Remove member" }
        #if DEBUG
        if !fixtureSheetDismissed, let title = DebugSyncSettings.fixture?.sheetTitle { return title }
        #endif
        guard route == .yourServer, let controller else { return nil }
        if recoveryKeyToShow != nil { return "Save your recovery key" }
        if startingKeyChange || controller.keyChange != nil { return "Changing the Account Key" }
        if controller.pairingConfirmation != nil { return "Add this Mac" }
        if controller.pairingOffer != nil { return "Add device" }
        return nil
    }
}

extension YankSyncSettings {
    @ViewBuilder
    var syncSheet: some View {
        if let pendingSyncRoute = state.pendingSyncRoute {
            SyncSwitchRouteSheet(
                source: syncRoute, destination: pendingSyncRoute,
                cancel: { if !state.syncRouteChanging { state.pendingSyncRoute = nil } },
                confirm: { applySyncRoute(pendingSyncRoute) }
            )
        } else if state.showChangeAccountKey {
            SyncChangeAccountKeySheet(cancel: { state.showChangeAccountKey = false }, confirm: beginKeyChange)
        } else if let address = state.headersAddress, let controller = syncController {
            SyncHeadersEditor(controller: controller, address: address, close: { state.headersAddress = nil })
        } else if state.showNewToken, let controller = syncController {
            SyncNewTokenSheet(
                serverAddress: displayAddress(controller.serverAddress),
                create: { name, kind in await controller.createInboxToken(name: name, kind: kind) },
                close: { state.showNewToken = false }
            )
        } else if state.showNewLibrary, let controller = syncController {
            SyncNewLibrarySheet(
                create: { name in await controller.createSharedLibrary(name: name) != nil },
                close: { state.showNewLibrary = false }
            )
        } else if state.showJoinLibrary, let controller = syncController {
            SyncJoinLibrarySheet(
                initialLink: state.pendingJoinLibraryLink ?? "",
                join: { link in await controller.joinSharedLibrary(inviteLink: link) != nil },
                close: {
                    state.showJoinLibrary = false
                    state.pendingJoinLibraryLink = nil
                }
            )
        } else if let invite = state.libraryInviteLink {
            SyncLibraryInviteSheet(
                libraryName: invite.libraryName,
                link: invite.url,
                close: { state.libraryInviteLink = nil }
            )
        } else if let library = state.pendingLeaveLibrary, let controller = syncController {
            let isOwner = library.owner == controller.accountIDHex
            let action = library.isLocalCopy || isOwner ? "Delete" : "Leave"
            let message = if library.isLocalCopy {
                "This removes the saved snippets from this Mac."
            } else if isOwner {
                "You created this library. Removing it deletes it for all members."
            } else {
                "You will stop seeing snippets from this library on your devices."
            }
            SyncConfirmLibraryActionSheet(
                title: "\(action) \(library.name)?",
                message: message,
                actionTitle: action,
                cancel: { state.pendingLeaveLibrary = nil },
                confirm: {
                    if library.isLocalCopy {
                        guard controller.sharedLibraryStore.removeLocalCopy(id: library.id) else {
                            return "Yank couldn’t delete this library from this Mac. Try again."
                        }
                    } else {
                        _ = await controller.leaveSharedLibrary(libraryID: library.id)
                    }
                    state.pendingLeaveLibrary = nil
                    return nil
                }
            )
        } else if let pending = state.pendingRemoveMember, let controller = syncController {
            let shortID = String(pending.member.accountId.prefix(8))
            SyncConfirmLibraryActionSheet(
                title: "Remove member \(shortID)?",
                message: "This rotates the library key so they can no longer read or change snippets.",
                actionTitle: "Remove",
                cancel: { state.pendingRemoveMember = nil },
                confirm: {
                    _ = await controller.removeSharedLibraryMember(
                        libraryID: pending.library.id,
                        memberAccountID: pending.member.accountId
                    )
                    state.pendingRemoveMember = nil
                    return nil
                }
            )
        } else {
            #if DEBUG
            if let fixture = DebugSyncSettings.fixture, fixture.sheetTitle != nil, !state.fixtureSheetDismissed {
                fixtureSheet(fixture)
            } else {
                liveServerSheet
            }
            #else
            liveServerSheet
            #endif
        }
    }

    func beginKeyChange() {
        state.showChangeAccountKey = false
        guard let controller = syncController else { return }
        guard case .active(_, false) = controller.accountStatus else { return }
        state.startingKeyChange = true
        Task {
            await controller.changeKey()
            state.startingKeyChange = false
        }
    }

    @ViewBuilder
    private var liveServerSheet: some View {
        if syncRoute == .yourServer, let controller = syncController {
            if let key = state.recoveryKeyToShow {
                SyncRecoveryKeySheet(address: displayAddress(controller.serverAddress), key: key.text,
                                     busy: controller.isBusy,
                                     afterKeyChange: controller.recoveryKeyFromKeyChange,
                                     cancel: { state.deferredRecoveryKeyAccount = key.accountID },
                                     confirm: { Task { await controller.confirmRecoveryKey() } })
            } else if let change = controller.keyChange {
                switch change {
                case .progress(let status, let fraction):
                    SyncKeyChangeSheet(status: status, progress: fraction, action: .init(title: "Cancel") {
                        Task { await controller.cancelKeyChange() }
                    })
                case .cancelling:
                    SyncKeyChangeSheet(status: "Cancelling…", progress: 0)
                case .finishing:
                    SyncKeyChangeSheet(status: "Finishing…", progress: 1)
                case .failed:
                    SyncKeyChangeFailureSheet(close: controller.dismissKeyChangeFailure)
                }
            } else if state.startingKeyChange {
                SyncKeyChangeSheet(status: "Preparing…", progress: 0)
            } else if let join = controller.pairingConfirmation {
                SyncJoinSheet(confirmation: join.text, expires: Date(timeIntervalSince1970: Double(join.expires)),
                              cancel: { Task { await controller.cancelPairing() } })
            } else if let offer = controller.pairingOffer {
                SyncAddDeviceSheet(
                    address: offer.address.text, code: offer.code,
                    expires: Date(timeIntervalSince1970: Double(offer.expires)),
                    confirmation: $state.syncForm.confirmation,
                    mismatch: Binding(get: { controller.pairingMismatch }, set: { if !$0 { controller.clearPairingMismatch() } }),
                    busy: controller.isBusy, approved: controller.pairingApproved,
                    cancel: { Task { await controller.cancelPairing() } },
                    regenerate: { Task { await controller.startAddingDevice() } },
                    confirm: { Task { await controller.confirmAddingDevice(state.syncForm.confirmation) } }
                )
                .id(offer.expires)
            }
        }
    }
}

#if DEBUG
extension YankSyncSettings {
    func dismissFixtureSheet() {
        state.fixtureSheetDismissed = true
    }

    func loadFixtureForm(_ fixture: DebugSyncFixture) {
        guard let codes = fixture.codes else { return }
        state.syncForm.address = switch fixture {
        case .addressWithoutScheme: "sync.example.org"
        case .addressError: "http://sync.example.org"
        case .invalidAddressError: "sync.example.org/path"
        default: DebugSyncFixture.server
        }
        switch fixture {
        case .routeJoin, .pairingCodeError, .join, .joinNoAnswer, .settingsNarrow, .joinNarrow:
            state.syncForm.way = .joinWithCode
            state.syncForm.credential = fixture == .pairingCodeError ? DebugSyncCodes.mistyped(codes.pairing) : codes.pairing
        case .routeRecovery, .recoveryKeyError, .noAccountError:
            state.syncForm.way = .useRecoveryKey
            state.syncForm.credential = fixture == .recoveryKeyError ? DebugSyncCodes.mistyped(codes.recovery) : codes.recovery
        default:
            state.syncForm.credential = "enrol-8f31c2d7"
        }
        switch fixture {
        case .addressError:
            state.syncForm.issue = .httpsRequired
        case .invalidAddressError:
            state.syncForm.issue = .invalidAddress
        case .offlineError:
            state.syncForm.issue = .offline
        case .unreachableError:
            state.syncForm.issue = .unreachable
        case .tokenError:
            state.syncForm.issue = .init(field: .token, message: "That enrolment token was not accepted.")
        case .pairingCodeError:
            state.syncForm.issue = .init(field: .pairingCode, message: "That pairing code has a mistyped character.")
        case .recoveryKeyError:
            state.syncForm.issue = .init(field: .recoveryKey, message: "That recovery key has a mistyped character.")
        case .noAccountError:
            state.syncForm.issue = .init(field: .recoveryKey, message: "No account found for this key on this server.")
        case .addDevice, .addDeviceExpired:
            state.syncForm.confirmation = codes.confirmation
        case .addDeviceExpiring:
            state.fixturePairingExpiry = .now.addingTimeInterval(15)
        case .addDeviceMismatch:
            state.syncForm.confirmation = DebugSyncCodes.mistyped(codes.confirmation)
            state.fixturePairingMismatch = true
        case .icloudWaiting:
            state.waitingClipsExpanded = true
        default:
            break
        }
    }

    func validateFixtureForm() {
        let sync = YankSync(primitives: AppleSyncPrimitives())
        do { _ = try ServerSyncSetupIssue.parseAddress(state.syncForm.address) }
        catch {
            state.syncForm.issue = error
            return
        }
        switch DebugSyncSettings.fixture {
        case .offlineError:
            state.syncForm.issue = .offline
            return
        case .unreachableError:
            state.syncForm.issue = .unreachable
            return
        default:
            break
        }
        switch state.syncForm.way {
        case .newAccount:
            state.syncForm.issue = .init(field: .token, message: "That enrolment token was not accepted.")
        case .joinWithCode:
            do {
                _ = try sync.readPairingCode(state.syncForm.credential)
                state.syncForm.issue = .unreachable
            } catch {
                state.syncForm.issue = .init(field: .pairingCode, message: "That pairing code has a mistyped character.")
            }
        case .useRecoveryKey:
            do {
                _ = try sync.readRecoveryKey(state.syncForm.credential)
                state.syncForm.issue = .init(field: .recoveryKey, message: "No account found for this key on this server.")
            } catch {
                state.syncForm.issue = .init(field: .recoveryKey, message: "That recovery key has a mistyped character.")
            }
        }
    }

    func fixtureConnectedSection(_ fixture: DebugSyncFixture) -> some View {
        connectedServer(
            address: fixture == .longValues
                ? "https://clipboard-sync-for-the-long-text-layout.internal.example.org:8443" : DebugSyncFixture.server,
            status: { _ in YankSyncPresentation.status(
                fixture == .problem ? .failed(.http(.badGateway)) : .waiting,
                lastSynced: DebugSyncFixture.now.addingTimeInterval(-120), now: DebugSyncFixture.now,
                locale: Locale(identifier: "en_US")
            ) },
            devices: [
                (Data([0]), "This Mac", nil),
                (Data([1]), "Deniz’s iPhone", .iOS),
                (Data([2]), fixture == .longValues
                    ? "Rotterdam Studio Shared Workstation at the Reception and Shipping Desk" : "Office PC", .windows)
            ]
        )
    }

    var fixtureWaitingClips: some View {
        waitingDisclosure(2) {
            waitingClipRow(name: "Meeting notes, Friday 14 Nov", reason: "Its saved data is damaged and can’t be uploaded",
                           keep: {}, delete: {})
            waitingClipRow(name: "Image", reason: "Its saved file is missing on this device", keep: {}, delete: {})
            Button(SyncCopy.keepAllOnDevice) {}
                .buttonStyle(.bordered)
        }
    }

    @ViewBuilder
    private func fixtureSheet(_ fixture: DebugSyncFixture) -> some View {
        if let codes = fixture.codes {
            let now = DebugSyncFixture.now
            switch fixture {
            case .switchICloud, .switchServer:
                SyncSwitchRouteSheet(source: fixture == .switchICloud ? .icloud : .yourServer, destination: .off,
                                     cancel: dismissFixtureSheet, confirm: { applySyncRoute(.off) })
            case .addDevice, .addDeviceExpired, .addDeviceExpiring, .addDeviceMismatch:
                let clock = fixture == .addDeviceExpiring || state.fixturePairingExpiry != nil ? nil : now
                SyncAddDeviceSheet(
                    address: DebugSyncFixture.server, code: codes.pairing,
                    expires: state.fixturePairingExpiry ?? now.addingTimeInterval(fixture == .addDeviceExpired ? 0 : 582),
                    now: clock,
                    confirmation: $state.syncForm.confirmation, mismatch: $state.fixturePairingMismatch, busy: false,
                    cancel: dismissFixtureSheet, regenerate: {
                        state.syncForm.confirmation = ""
                        state.fixturePairingMismatch = false
                        state.fixturePairingExpiry = .now.addingTimeInterval(582)
                    },
                    confirm: {
                        let sync = YankSync(primitives: AppleSyncPrimitives())
                        do {
                            let entered = try sync.readCode(state.syncForm.confirmation, characters: 12,
                                                            checkLabel: "confirm-check", checkCount: 1)
                            let expected = try sync.readCode(codes.confirmation, characters: 12,
                                                             checkLabel: "confirm-check", checkCount: 1)
                            state.fixturePairingMismatch = entered != expected
                        } catch {
                            state.fixturePairingMismatch = true
                        }
                        if !state.fixturePairingMismatch { dismissFixtureSheet() }
                    }
                )
            case .join, .joinNarrow, .joinNoAnswer:
                SyncJoinSheet(confirmation: codes.confirmation,
                              expires: now.addingTimeInterval(fixture == .joinNoAnswer ? 0 : 552), now: now,
                              cancel: dismissFixtureSheet)
            case .recoveryKey, .recoveryReopened, .recoveryNarrow:
                SyncRecoveryKeySheet(address: DebugSyncFixture.server, key: codes.recovery,
                                     cancel: dismissFixtureSheet, confirm: dismissFixtureSheet)
            case .removeDevice:
                SyncChangeAccountKeySheet(cancel: dismissFixtureSheet, confirm: dismissFixtureSheet)
            case .keyProgress:
                SyncKeyChangeSheet(status: "Encrypting 1,204 of 3,870 items", progress: 1204.0 / 3870,
                                   action: .init(title: "Cancel", perform: dismissFixtureSheet))
            case .keyRetired:
                SyncKeyChangeSheet(status: "Finishing…", progress: 1)
            case .keyFailed:
                SyncKeyChangeFailureSheet(close: dismissFixtureSheet)
            default:
                EmptyView()
            }
        }
    }
}

private extension DebugSyncFixture {
    var sheetTitle: String? {
        switch self {
        case .switchICloud: SyncSwitchRouteSheet.title(from: .icloud, to: .off)
        case .switchServer: SyncSwitchRouteSheet.title(from: .yourServer, to: .off)
        case .addDevice, .addDeviceExpired, .addDeviceExpiring, .addDeviceMismatch: "Add device"
        case .join, .joinNarrow, .joinNoAnswer: "Add this Mac"
        case .recoveryKey, .recoveryReopened, .recoveryNarrow: "Save your recovery key"
        case .removeDevice: SyncChangeAccountKeySheet.title
        case .keyProgress, .keyRetired, .keyFailed: "Changing the Account Key"
        default: nil
        }
    }
}
#endif

#if DEBUG
struct YankDebugSyncActions {
    struct Setup {
        let way: SyncWay
        let address: String
        let credential: String
    }

    enum Press: String {
        case syncNow, addDevice, removeDevice, changeKey, savedIt, rejoin, turnOff
    }

    var setup: Setup?
    var press: Press?
    var confirmation: String?

    init(arguments: [String] = ProcessInfo.processInfo.arguments) {
        if let index = arguments.firstIndex(of: "-YankDebugSyncSetup"), arguments.count - index >= 4 {
            let way: SyncWay? = switch arguments[index + 1] {
            case "new": .newAccount
            case "join": .joinWithCode
            case "recovery": .useRecoveryKey
            default: nil
            }
            if let way { setup = Setup(way: way, address: arguments[index + 2], credential: arguments[index + 3]) }
        }
        if let index = arguments.firstIndex(of: "-YankDebugSyncPress"), arguments.indices.contains(index + 1) {
            press = Press(rawValue: arguments[index + 1])
        }
        if let index = arguments.firstIndex(of: "-YankDebugSyncConfirm"), arguments.indices.contains(index + 1) {
            confirmation = arguments[index + 1]
        }
    }
}

extension YankSyncSettings {
    struct DebugSyncAvailability: Equatable {
        let route: SyncRoute
        let account: SyncAccountStatus?
        let busy: Bool
        let sheet: String?
        let offerExpiry: UInt64?
    }

    var debugSyncAvailability: DebugSyncAvailability {
        DebugSyncAvailability(route: syncRoute, account: syncController?.accountStatus,
                              busy: state.syncRouteChanging || syncController?.isBusy == true,
                              sheet: state.sheetTitle, offerExpiry: syncController?.pairingOffer?.expires)
    }

    func runDebugSyncActions() {
        let availability = debugSyncAvailability
        guard !DebugSyncSettings.usesFixture, !availability.busy else { return }
        if let setup = state.debugActions.setup, let controller = syncController {
            if availability.sheet == nil && syncRoute != .yourServer {
                chooseSyncRoute(.yourServer)
                return
            }
            if state.pendingSyncRoute == .yourServer {
                applySyncRoute(.yourServer)
                return
            }
            if availability.sheet == nil && syncRoute == .yourServer, !state.appStatus.hasServerSyncAccount {
                state.debugActions.setup = nil
                if case .needsPairingAgain = controller.accountStatus { rejoinServer(address: controller.serverAddress) }
                changeSyncWay(setup.way)
                state.syncForm.address = setup.address
                state.syncForm.addressWasEdited = true
                state.syncForm.credential = setup.credential
                submitSyncForm()
                return
            }
        }

        if let controller = syncController, let offer = controller.pairingOffer,
           let confirmation = state.debugActions.confirmation,
           !confirmation.isEmpty, Date(timeIntervalSince1970: Double(offer.expires)) > .now {
            state.debugActions.confirmation = nil
            state.syncForm.confirmation = confirmation
            controller.clearPairingMismatch()
            Task { await controller.confirmAddingDevice(confirmation) }
            return
        }

        guard let press = state.debugActions.press, let action = debugSyncAction(for: press) else { return }
        state.debugActions.press = nil
        Task {
            do {
                try await Task.sleep(for: .milliseconds(300))
            } catch {
                return
            }
            action()
        }
    }

    private func debugSyncAction(for press: YankDebugSyncActions.Press) -> (() -> Void)? {
        if state.sheetTitle != nil {
            if press == .turnOff, let route = state.pendingSyncRoute { return { applySyncRoute(route) } }
            if press == .changeKey, state.showChangeAccountKey { return beginKeyChange }
            if press == .savedIt, let controller = syncController, controller.recoveryKey != nil {
                return { Task { await controller.confirmRecoveryKey() } }
            }
            return nil
        }

        if press == .syncNow && syncRoute == .icloud {
            return { NotificationCenter.default.post(name: .yankSyncNowRequested, object: nil) }
        }
        guard syncRoute == .yourServer, let controller = syncController else { return nil }
        switch (press, controller.accountStatus) {
        case (.syncNow, .active): return controller.syncNow
        case (.addDevice, .active): return { Task { await controller.startAddingDevice() } }
        case (.removeDevice, .active): return { state.showChangeAccountKey = true }
        case (.rejoin, .needsPairingAgain): return { rejoinServer(address: controller.serverAddress) }
        case (.turnOff, .needsPairingAgain): return { applySyncRoute(.off) }
        default: return nil
        }
    }
}
#endif
