// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import UIKit
import UserNotifications

/// Holds a UIKit background task open while the app checkpoints history after leaving the foreground.
@MainActor
final class IOSHistoryBackgroundFlushCoordinator {
    static let taskName = "Yank history flush"

    typealias BeginBackgroundTask = (
        _ name: String,
        _ expiration: @escaping @MainActor () -> Void
    ) -> (@MainActor () -> Void)?

    private final class Operation {
        let id = UUID()
        var endBackgroundTask: (@MainActor () -> Void)?
        var task: Task<Void, Never>?
        var expired = false
    }

    private var operation: Operation?

    /// Coalesce overlapping lifecycle callbacks into a single checkpoint.
    @discardableResult
    func flushWhenLeavingActive(
        beginBackgroundTask: BeginBackgroundTask,
        flush: @escaping @MainActor () async throws -> Void,
        onFailure: @escaping @MainActor (any Error) -> Void = { _ in }
    ) -> Bool {
        guard operation == nil else { return false }

        let operation = Operation()
        self.operation = operation
        guard let endBackgroundTask = beginBackgroundTask(Self.taskName, { [weak self] in
            self?.expire(operation.id)
        }) else {
            self.operation = nil
            return false
        }
        operation.endBackgroundTask = endBackgroundTask

        // Balance the background task even if its expiration callback runs before registration returns.
        guard !operation.expired else {
            finish(operation.id)
            return false
        }

        operation.task = Task { @MainActor [weak self] in
            do {
                try await flush()
            } catch is CancellationError {
                // Expiration cancels the flush and has already ended the background task.
            } catch {
                onFailure(error)
            }
            self?.finish(operation.id)
        }
        return true
    }

    private func expire(_ operationID: UUID) {
        guard let operation, operation.id == operationID else { return }
        operation.expired = true
        operation.task?.cancel()
        if operation.endBackgroundTask != nil {
            finish(operationID)
        }
    }

    private func finish(_ operationID: UUID) {
        guard let operation, operation.id == operationID else { return }
        self.operation = nil
        let endBackgroundTask = operation.endBackgroundTask
        operation.endBackgroundTask = nil
        endBackgroundTask?()
    }
}

/// iOS counterpart to macOS `AppDelegate`: registers for remote notifications and bridges
/// CloudKit silent pushes into the sync engine. Push delivery also needs the Push Notifications
/// capability on the provisioning profile; without it the app still pulls on launch/foreground/local changes.
@MainActor
final class YankAppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    private static let cloudContainerID = "iCloud.com.thepatientzero.yank"
    private static let serverWakeDeadline: Duration = .seconds(20)
    static var usesFixture: Bool {
        #if DEBUG
        if IOSLibraryFixture.current != nil { return true }
        #endif
        return DebugSyncSettings.usesFixture
    }
    private let syncEnabledProvider: @MainActor () -> Bool
    private let historyFlushCoordinator = IOSHistoryBackgroundFlushCoordinator()
    private let privacyCover = IOSPrivacyCover()
    /// The runtime supplies this handler even when iOS launches the app for a push without opening a window.
    var remoteChangeHandler: (() async -> IOSSyncRunOutcome)?
    private var pendingRemoteChange: PendingRemoteChange?
    private var isHandlingServerWake = false

    private struct PendingRemoteChange {
        let id: UUID
        let task: Task<Void, Never>
        let completion: (UIBackgroundFetchResult) -> Void
    }

    override init() {
        self.syncEnabledProvider = Self.syncEnabledFromDefaults
        super.init()
    }

    init(syncEnabledProvider: @escaping @MainActor () -> Bool) {
        self.syncEnabledProvider = syncEnabledProvider
        super.init()
    }

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        guard !Self.usesFixture else { return true }
        privacyCover.startObserving()
        UNUserNotificationCenter.current().delegate = self
        remoteChangeHandler = IOSAppRuntime.shared.remoteChangeHandler
        if syncEnabledProvider()
            && CloudContainerProvisioning.isProvisioned(for: Self.cloudContainerID) {
            application.registerForRemoteNotifications()
        }
        return true
    }

    func application(
        _ application: UIApplication,
        didReceiveRemoteNotification userInfo: [AnyHashable: Any],
        fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void
    ) {
        guard !Self.usesFixture else {
            completionHandler(.noData)
            return
        }
        if !syncEnabledProvider(), let aps = userInfo["aps"] as? [String: Int],
           aps == ["content-available": 1], userInfo[PushKeychain.payloadKey] == nil, userInfo["ck"] == nil {
            handleServerWake(completionHandler)
            return
        }
        cancelPendingRemoteChange()
        guard syncEnabledProvider() else {
            completionHandler(.noData)
            return
        }
        let requestID = UUID()
        let task = Task { @MainActor [weak self] in
            guard let self else {
                completionHandler(.noData)
                return
            }
            guard !Task.isCancelled,
                  self.syncEnabledProvider(),
                  self.pendingRemoteChange?.id == requestID else {
                self.finishRemoteChange(requestID, result: .noData)
                return
            }
            guard let remoteChangeHandler else {
                // Fail-safe: the handler is set at launch. iOS expects the completion handler promptly.
                self.finishRemoteChange(requestID, result: .noData)
                return
            }
            let outcome = await remoteChangeHandler()
            guard !Task.isCancelled,
                  self.syncEnabledProvider(),
                  self.pendingRemoteChange?.id == requestID else {
                self.finishRemoteChange(requestID, result: .noData)
                return
            }
            clipStoreLog.notice("Remote change outcome: \(outcome.logDescription, privacy: .public)")
            self.finishRemoteChange(requestID, result: outcome.backgroundFetchResult)
        }
        pendingRemoteChange = PendingRemoteChange(
            id: requestID,
            task: task,
            completion: completionHandler
        )
    }

    private func handleServerWake(_ completion: @escaping (UIBackgroundFetchResult) -> Void) {
        guard pendingRemoteChange == nil, !isHandlingServerWake else { completion(.noData); return }
        isHandlingServerWake = true
        Task { @MainActor [weak self] in
            let outcome = await withTaskGroup(of: IOSSyncRunOutcome.self) { group in
                group.addTask { await IOSAppRuntime.shared.handleServerWake() }
                group.addTask {
                    do { try await Task.sleep(for: Self.serverWakeDeadline) }
                    catch { return .noData }
                    return .failed
                }
                let outcome = await group.next() ?? .failed
                group.cancelAll()
                await group.waitForAll()
                return outcome
            }
            self?.isHandlingServerWake = false
            completion(outcome.backgroundFetchResult)
        }
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        guard !Self.usesFixture else { return }
        IOSAppRuntime.shared.push.receivedDeviceToken(deviceToken)
    }

    func application(
        _ application: UIApplication,
        didFailToRegisterForRemoteNotificationsWithError error: any Error
    ) {
        clipStoreLog.error("Could not register for remote notifications: \(error.localizedDescription, privacy: .public)")
        guard !Self.usesFixture else { return }
        IOSAppRuntime.shared.push.registrationFailed(error)
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        guard await !Self.usesFixture, response.actionIdentifier == UNNotificationDefaultActionIdentifier,
              let id = response.notification.request.content.userInfo[PushKeychain.openKey] as? String else { return }
        await IOSAppRuntime.shared.openSentClip(id)
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        let content = notification.request.content
        let isFallbackBody = content.body == PushKeychain.fallback
        guard content.userInfo[PushKeychain.openKey] != nil || isFallbackBody else { return [] }
        return await MainActor.run {
            guard !Self.usesFixture else { return [] }
            let runtime = IOSAppRuntime.shared
            guard runtime.settings.syncRoute == .yourServer, runtime.push.receivesClips else { return [] }
            if (IOSAppLock.shared.isEnabled || IOSAppLock.shared.isLocked), !isFallbackBody {
                return []
            }
            return [.banner, .list]
        }
    }

    func disableRemoteChanges() {
        cancelPendingRemoteChange()
    }

    func flushHistoryWhenLeavingActive(
        _ flush: @escaping @MainActor () async throws -> Void
    ) {
        historyFlushCoordinator.flushWhenLeavingActive(
            beginBackgroundTask: { name, expiration in
                let identifier = UIApplication.shared.beginBackgroundTask(
                    withName: name,
                    expirationHandler: expiration
                )
                guard identifier != .invalid else { return nil }
                return {
                    UIApplication.shared.endBackgroundTask(identifier)
                }
            },
            flush: flush,
            onFailure: { error in
                clipStoreLog.error(
                    "Failed to flush iOS history before suspension: \(error.localizedDescription)"
                )
            }
        )
    }

    private func cancelPendingRemoteChange() {
        guard let pendingRemoteChange else { return }
        self.pendingRemoteChange = nil
        pendingRemoteChange.task.cancel()
        pendingRemoteChange.completion(.noData)
    }

    private func finishRemoteChange(
        _ requestID: UUID,
        result: UIBackgroundFetchResult
    ) {
        guard let pendingRemoteChange, pendingRemoteChange.id == requestID else { return }
        self.pendingRemoteChange = nil
        pendingRemoteChange.completion(result)
    }

    private static func syncEnabledFromDefaults() -> Bool {
        guard !usesFixture, let defaults = AppGroupContext.live()?.defaults else { return false }
        return IOSSettings.storedSyncRoute(in: defaults) == .icloud
    }
}

private extension IOSSyncRunOutcome {
    var backgroundFetchResult: UIBackgroundFetchResult {
        switch self {
        case .newData: .newData
        case .noData: .noData
        case .failed: .failed
        }
    }

    var logDescription: String {
        switch self {
        case .newData: "new data"
        case .noData: "no new data"
        case .failed: "failed"
        }
    }
}
