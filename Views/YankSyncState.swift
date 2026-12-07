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

    var showAddDevice = false
    var showConnect = false
    var connectText = ""
    var connectProblem: String?
    var showICloudAdd = false
    /// What to open once a route change from the Add device step has finished.
    var afterRoute: YankAddDeviceChoice?
    var pendingSyncRoute: SyncRoute?
    var syncRouteChanging = false
    var showMakeNewRecoveryKey = false
    var showSeparateRecoveryKey = false
    var removingDevice: SyncServerDevice?
    var deferredRecoveryKeyAccount: Data?
    var showNewToken = false
    var showTurnOffEmail = false
    var emailSwitching = false
    var emailKeys: EmailSwitchKeys?
    var showNewLibrary = false
    var showJoinLibrary = false
    var pendingJoinLibraryLink: String?
    var libraryInviteLink: (libraryName: String, url: String)?
    var pendingLeaveLibrary: SharedSnippetLibrary?
    var pendingRemoveMember: (library: SharedSnippetLibrary, member: SyncLibraryMember)?
    var waitingClipsExpanded = false
    @ObservationIgnored let hud = YankActionHUD()
    @ObservationIgnored private var pendingDeleteCommit: Task<Void, Never>?
    @ObservationIgnored private var pendingDelete: PendingDeletion?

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

    var route: SyncRoute { manager.syncRoute }

    func didClose() {
        connectText = ""
        connectProblem = nil
    }

    func closeWindow() {
        didClose()
        if !syncRouteChanging { pendingSyncRoute = nil }
        showAddDevice = false
        showConnect = false
        showICloudAdd = false
        afterRoute = nil
        showMakeNewRecoveryKey = false
        showSeparateRecoveryKey = false
        removingDevice = nil
        deferredRecoveryKeyAccount = nil
        showNewToken = false
        showTurnOffEmail = false
        emailKeys = nil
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
