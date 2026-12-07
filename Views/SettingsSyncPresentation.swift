// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import SwiftUI

extension YankSyncState {
    var sheetTitle: String? {
        if let pendingSyncRoute {
            return SyncSwitchRouteSheet.title(from: route, to: pendingSyncRoute)
        }
        if let removingDevice { return "Remove \(removingDevice.name)?" }
        if showChangeAccountKey { return SyncChangeAccountKeySheet.title }
        if showAddDevice { return "What are you adding?" }
        if showConnect { return "Connect to your Yank server" }
        if showICloudAdd { return "iPhone, iPad or another Mac" }
        if showNewToken { return "New token" }
        if showTurnOffEmail { return SyncTurnOffEmailSheet.title }
        if emailKeys != nil { return "Send to Yank by email" }
        if showNewLibrary { return "New library" }
        if showJoinLibrary, let controller, case .active = controller.accountStatus { return "Join library" }
        if let invite = libraryInviteLink { return "Invite to \(invite.libraryName)" }
        if let library = pendingLeaveLibrary { return library.isLocalCopy ? "Delete library" : "Leave library" }
        if pendingRemoveMember != nil { return "Remove member" }
        guard route == .yourServer, let controller else { return nil }
        if recoveryKeyToShow != nil { return "Save your recovery key" }
        if startingKeyChange || controller.keyChange != nil { return "Changing the Account Key" }
        if controller.pairingConfirmation != nil || controller.pairingCheck != nil { return "Add this Mac" }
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
                cancel: { if !state.syncRouteChanging { state.pendingSyncRoute = nil; state.afterRoute = nil } },
                confirm: { applySyncRoute(pendingSyncRoute) }
            )
        } else if let device = state.removingDevice {
            SyncRemoveDeviceSheet(
                name: device.name, pairAgain: devicesToPairAgain(removing: device),
                busy: syncController?.isBusy == true,
                cancel: { state.removingDevice = nil },
                confirm: { remove(device) }
            )
        } else if state.showChangeAccountKey {
            SyncChangeAccountKeySheet(cancel: { state.showChangeAccountKey = false }, confirm: beginKeyChange)
        } else if state.showAddDevice {
            YankAddDeviceSheet(
                onCancel: { state.showAddDevice = false },
                onContinue: { continueAddingDevice($0) }
            )
        } else if state.showConnect {
            SyncConnectSheet(
                text: $state.connectText, problem: state.connectProblem ?? syncController?.setupIssue?.message,
                busy: syncController?.isBusy == true,
                back: { state.showConnect = false; state.showAddDevice = true },
                connect: connect
            )
        } else if state.showICloudAdd {
            SyncICloudAddSheet(done: { state.showICloudAdd = false })
        } else if state.showNewToken, let controller = syncController {
            SyncNewTokenSheet(
                serverAddress: displayAddress(controller.serverAddress),
                create: { name, kind in await controller.createInboxToken(name: name, kind: kind) },
                close: { state.showNewToken = false }
            )
        } else if state.showTurnOffEmail, let controller = syncController {
            SyncTurnOffEmailSheet(
                busy: state.emailSwitching,
                cancel: { state.showTurnOffEmail = false },
                confirm: { turnOffEmail(controller) }
            )
        } else if let keys = state.emailKeys {
            SyncEmailKeysSheet(keys: keys, close: { state.emailKeys = nil })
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
            serverSheet
        }
    }

    private var canChangeAccountKey: Bool {
        if case .active(_, false) = syncController?.accountStatus { return true }
        return false
    }

    func beginKeyChange() {
        state.showChangeAccountKey = false
        guard let controller = syncController, canChangeAccountKey else { return }
        state.startingKeyChange = true
        Task {
            await controller.changeKey()
            state.startingKeyChange = false
        }
    }

    private func devicesToPairAgain(removing removed: SyncServerDevice) -> [String] {
        (syncController?.serverDevices?.devices ?? [])
            .filter { $0.id != removed.id && SyncListedDevice($0, record: nil).needsToPairAgainAfterRemoval }
            .map(\.name)
    }

    private func remove(_ device: SyncServerDevice) {
        guard let controller = syncController else { return }
        Task {
            let mustPairAgain = await controller.removeDevice(device.id)
            state.removingDevice = nil
            guard let mustPairAgain else { return }
            let message = mustPairAgain.isEmpty
                ? "\(device.name) removed"
                : "\(device.name) removed · \(ListFormatter.localizedString(byJoining: mustPairAgain)) will need to pair again"
            state.hud.show(.init(message: message), on: NSApp.keyWindow?.screen)
        }
    }

    @ViewBuilder
    private var serverSheet: some View {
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
            } else if controller.pairingConfirmation != nil || controller.pairingCheck != nil {
                SyncJoinSheet(
                    confirmation: controller.pairingConfirmation?.text,
                    check: controller.pairingCheck,
                    expires: controller.pairingConfirmation.map { Date(timeIntervalSince1970: Double($0.expires)) },
                    cancel: { Task { await controller.cancelPairing() } }
                )
            } else if let offer = controller.pairingOffer {
                SyncAddDeviceSheet(
                    link: offer.link,
                    expires: Date(timeIntervalSince1970: Double(offer.expires)),
                    candidate: controller.pairingChosen,
                    check: controller.pairingCheck,
                    mismatch: controller.pairingMismatch,
                    busy: controller.isBusy, approved: controller.pairingApproved,
                    cancel: { Task { await controller.cancelPairing() } },
                    regenerate: { Task { await controller.startAddingDevice() } },
                    confirm: { Task { await controller.confirmPairingCheck() } }
                )
                .id(offer.expires)
                .task(id: controller.pairingCandidates.first?.id) { await answerFirstRequest(controller) }
            }
        }
    }

    /// The same six digits on both devices are what protects the pairing, so answering the first request is safe.
    private func answerFirstRequest(_ controller: ServerSyncController) async {
        guard controller.pairingCheck == nil, let candidate = controller.pairingCandidates.first else { return }
        await controller.acceptPairingCandidate(candidate)
    }
}
