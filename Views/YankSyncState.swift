// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Accessibility
import Foundation
import Observation

@MainActor
@Observable
final class YankSyncState {
    let manager: SettingsManager
    let appStatus: AppStatus
    let store: ClipboardStore

    var syncForm = SyncSetupForm()
    var pendingSyncRoute: SyncRoute?
    var syncRouteChanging = false
    var showChangeAccountKey = false
    var showAddDevice = false
    var deferredRecoveryKeyAccount: Data?
    var headersAddress: SyncServerAddress?
    var showNewToken = false
    var showNewLibrary = false
    var showJoinLibrary = false
    var pendingJoinLibraryLink: String?
    var libraryInviteLink: (libraryName: String, url: String)?
    var pendingLeaveLibrary: SharedSnippetLibrary?
    var pendingRemoveMember: (library: SharedSnippetLibrary, member: SyncLibraryMember)?
    var startingKeyChange = false
    var waitingClipsExpanded = false
    @ObservationIgnored private var pendingDeleteCommit: Task<Void, Never>?
    @ObservationIgnored private var pendingDelete: PendingDeletion?

    #if DEBUG
    @ObservationIgnored var debugActions = YankDebugSyncActions()
    var fixtureRoute: SyncRoute?
    var fixtureDidLoad = false
    var fixtureSheetDismissed = false
    var fixturePairingMismatch = false
    var fixturePairingExpiry: Date?
    #endif

    init(manager: SettingsManager, appStatus: AppStatus, store: ClipboardStore) {
        self.manager = manager
        self.appStatus = appStatus
        self.store = store
    }

    var controller: ServerSyncController? { appStatus.serverSync }
    var recoveryKeyToShow: SyncRecoveryPresentation? {
        guard let key = controller?.recoveryKey, key.accountID != deferredRecoveryKeyAccount else { return nil }
        return key
    }

    var deviceIDs: [Data] { controller?.devices.map(\.id) ?? [] }

    func noticeArrival(_ added: Set<Data>, local: Bool = false) {
        guard let controller else { return }
        if local {
            AccessibilityNotification.Announcement("This Mac joined.").post()
            Feedback.emit(.capture, allowsSound: false)
        } else {
            for device in controller.devices where added.contains(device.id) {
                AccessibilityNotification.Announcement("\(device.name.value) joined.").post()
                Feedback.emit(.capture, allowsSound: false)
            }
        }
    }

    var route: SyncRoute {
        #if DEBUG
        if let fixture = DebugSyncSettings.fixture { return fixtureRoute ?? fixture.syncRoute }
        #endif
        return manager.syncRoute
    }

    func didClose() {
        syncForm.credential = ""
        syncForm.confirmation = ""
    }

    func closeWindow() {
        didClose()
        if !syncRouteChanging { pendingSyncRoute = nil }
        showChangeAccountKey = false
        showAddDevice = false
        deferredRecoveryKeyAccount = nil
        headersAddress = nil
        showNewToken = false
        showNewLibrary = false
        showJoinLibrary = false
        pendingJoinLibraryLink = nil
        libraryInviteLink = nil
        pendingLeaveLibrary = nil
        pendingRemoveMember = nil
        finishWaitingClipDelete()
    }

    func deleteWaitingClip(_ item: ClipboardItem) {
        pendingDeleteCommit?.cancel()
        store.delete(item)
        pendingDelete = store.pendingDeletion
        pendingDeleteCommit = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(PendingDeletePolicy.undoWindowSeconds))
            } catch {
                return
            }
            self?.finishWaitingClipDelete()
        }
    }

    private func finishWaitingClipDelete() {
        pendingDeleteCommit?.cancel()
        pendingDeleteCommit = nil
        if let pendingDelete, store.pendingDeletion == pendingDelete { store.commitPendingDeleteIfNeeded() }
        pendingDelete = nil
    }

    func undoWaitingClipDelete() {
        pendingDeleteCommit?.cancel()
        pendingDeleteCommit = nil
        pendingDelete = nil
        store.undoPendingDelete()
    }
}
