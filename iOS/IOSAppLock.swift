// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation
import LocalAuthentication
import Observation
import SwiftUI
import UIKit
import UserNotifications
import WidgetKit

@MainActor
@Observable
final class IOSAppLock {
    static let shared = IOSAppLock()

    private static let widgetKind = "com.thepatientzero.yank.pinned-clips"

    private(set) var isEnabled = false
    private(set) var timeout: AppLockTimeout = .defaultChoice
    private(set) var isLocked = false
    private(set) var isAuthenticating = false
    private(set) var errorMessage: String?
    private(set) var unlockSequence = 0
    private(set) var lockGeneration: UInt64 = 0

    @ObservationIgnored private var unlockedAt: Date?
    @ObservationIgnored private var idleTask: Task<Void, Never>?
    @ObservationIgnored private var activeAuthContext: LAContext?
    @ObservationIgnored private var activeAuthID: UUID?
    @ObservationIgnored private var lockObserver: NSObjectProtocol?
    @ObservationIgnored private var configured = false
    @ObservationIgnored private var hasUnlockedInProcess = false

    private init() {
        lockObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.protectedDataWillBecomeUnavailableNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.lockNow() }
        }
    }

    isolated deinit {
        idleTask?.cancel()
        activeAuthContext?.invalidate()
        if let lockObserver {
            NotificationCenter.default.removeObserver(lockObserver)
        }
    }

    func deviceAuthenticationIsAvailable() -> Bool {
        var error: NSError?
        let context = LAContext()
        let available = context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error)
        if !available, let error {
            Log.app.warning("Lock Yank is unavailable. code=\(error.code, privacy: .public)")
        }
        return available
    }

    func configure(enabled: Bool, timeout: AppLockTimeout) {
        self.isEnabled = enabled
        self.timeout = timeout
        self.errorMessage = nil
        configured = true
        SpotlightIndexer.setAppLockEnabled(enabled)

        guard enabled else {
            invalidatePendingAuthentication()
            lockGeneration &+= 1
            isLocked = false
            unlockedAt = nil
            cancelIdleTimer()
            persistSharedState()
            return
        }

        if hasUnlockedInProcess && !isLocked {
            checkExpiry()
            if !isLocked {
                scheduleIdleRelock()
                persistSharedState()
                return
            }
        }

        // Cold starts always begin locked so a missed screen lock while the process was dead
        // cannot carry a prior unlock timestamp forward.
        invalidatePendingAuthentication()
        lockGeneration &+= 1
        isLocked = true
        unlockedAt = nil
        cancelIdleTimer()
        dismissPresentedViewControllers()
        removeDeliveredContentNotifications()
        persistSharedState()
    }

    func applySettings(enabled: Bool, timeout: AppLockTimeout) {
        let wasEnabled = self.isEnabled
        self.isEnabled = enabled
        self.timeout = timeout
        self.errorMessage = nil
        SpotlightIndexer.setAppLockEnabled(enabled)

        guard enabled else {
            invalidatePendingAuthentication()
            lockGeneration &+= 1
            isLocked = false
            unlockedAt = nil
            cancelIdleTimer()
            persistSharedState()
            return
        }

        removeDeliveredContentNotifications()

        if !wasEnabled {
            hasUnlockedInProcess = true
            isLocked = false
            unlockedAt = Date()
            scheduleIdleRelock()
            persistSharedState()
            return
        }

        if !isLocked {
            checkExpiry()
            if !isLocked {
                scheduleIdleRelock()
                persistSharedState()
            }
        } else {
            persistSharedState()
        }
    }

    func handleScenePhase(_ phase: ScenePhase) {
        guard configured, isEnabled else { return }
        switch phase {
        case .background:
            cancelIdleTimer()
            if isAuthenticating {
                lockGeneration &+= 1
                invalidatePendingAuthentication()
            }
            if timeout == .immediately {
                lockNow()
            }
        case .active:
            checkExpiry()
            if !isLocked {
                scheduleIdleRelock()
            }
        case .inactive:
            break
        @unknown default:
            break
        }
    }

    func lockNow() {
        guard isEnabled else { return }
        lockGeneration &+= 1
        invalidatePendingAuthentication()
        isLocked = true
        unlockedAt = nil
        errorMessage = nil
        cancelIdleTimer()
        dismissPresentedViewControllers()
        removeDeliveredContentNotifications()
        persistSharedState()
    }

    func checkExpiry() {
        guard isEnabled, !isLocked, !isAuthenticating else { return }
        guard timeout != .immediately else { return }
        guard let unlockedAt else {
            lockNow()
            return
        }
        let elapsed = Date().timeIntervalSince(unlockedAt)
        if elapsed < 0 || elapsed >= timeout.seconds {
            lockNow()
        }
    }

    func recordActivity() {
        guard isEnabled, !isLocked else { return }
        unlockedAt = Date()
        scheduleIdleRelock()
        persistSharedState()
    }

    @discardableResult
    func unlock(reason: String = "Unlock Yank") async -> Bool {
        guard isEnabled else {
            isLocked = false
            return true
        }
        checkExpiry()
        if !isLocked {
            recordActivity()
            return true
        }
        guard !isAuthenticating else { return false }
        guard UIApplication.shared.applicationState != .background,
              UIApplication.shared.isProtectedDataAvailable else {
            return false
        }
        let startGeneration = lockGeneration
        let requestID = UUID()
        let context = LAContext()
        activeAuthContext = context
        activeAuthID = requestID
        isAuthenticating = true
        errorMessage = nil
        defer {
            if activeAuthID == requestID {
                activeAuthContext = nil
                activeAuthID = nil
                isAuthenticating = false
            }
        }

        let outcome = await Self.evaluateDeviceOwner(context: context, reason: reason)
        guard isEnabled,
              lockGeneration == startGeneration,
              activeAuthID == requestID,
              UIApplication.shared.applicationState != .background,
              UIApplication.shared.isProtectedDataAvailable else {
            return false
        }
        switch outcome {
        case .verified:
            hasUnlockedInProcess = true
            isLocked = false
            errorMessage = nil
            unlockedAt = Date()
            unlockSequence &+= 1
            scheduleIdleRelock()
            persistSharedState()
            return true
        case .cancelled:
            return false
        case .passcodeUnavailable:
            errorMessage = "Set a passcode in Settings to unlock Yank."
            return false
        case .failed(let code):
            Log.app.warning("iOS app lock verification failed with code \(code, privacy: .public).")
            errorMessage = "Could not verify your identity."
            return false
        }
    }

    func authenticateToDisable() async -> Bool {
        checkExpiry()
        if !isLocked { return true }
        return await unlock(reason: "Turn off Lock Yank")
    }

    private func invalidatePendingAuthentication() {
        activeAuthContext?.invalidate()
        activeAuthContext = nil
        activeAuthID = nil
        isAuthenticating = false
    }

    private func dismissPresentedViewControllers() {
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            for window in windowScene.windows {
                if let root = window.rootViewController, root.presentedViewController != nil {
                    root.dismiss(animated: false)
                }
            }
        }
    }

    private func removeDeliveredContentNotifications() {
        Task { @MainActor in
            let center = UNUserNotificationCenter.current()
            let notifications = await center.deliveredNotifications()
            let identifiers = notifications.compactMap { notification -> String? in
                let content = notification.request.content
                guard content.userInfo[PushKeychain.openKey] != nil,
                      content.body != PushKeychain.fallback else {
                    return nil
                }
                return notification.request.identifier
            }
            guard !identifiers.isEmpty else { return }
            center.removeDeliveredNotifications(withIdentifiers: identifiers)
        }
    }

    private func scheduleIdleRelock() {
        cancelIdleTimer()
        guard isEnabled, !isLocked, timeout != .immediately else { return }
        let deadline = (unlockedAt ?? Date()).addingTimeInterval(timeout.seconds)
        let delay = max(0, deadline.timeIntervalSinceNow)
        idleTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .seconds(delay))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            self?.checkExpiry()
        }
    }

    private func cancelIdleTimer() {
        idleTask?.cancel()
        idleTask = nil
    }

    private func persistSharedState() {
        if let container = AppGroupContainer.live() {
            let state = AppLockSharedState(
                enabled: isEnabled,
                timeoutSeconds: timeout.rawValue,
                unlockedAt: isLocked ? nil : unlockedAt?.timeIntervalSince1970,
                bootSessionID: isLocked ? nil : AppLockBootSession.currentID()
            )
            do {
                try state.save(to: container.appLockStateURL)
            } catch {
                Log.app.error("Could not persist iOS app lock state: \(error.localizedDescription, privacy: .public)")
            }
            if isEnabled {
                do {
                    try PinnedWidgetProjection.clear(at: container.pinnedWidgetProjectionURL)
                } catch {
                    Log.app.error("Could not clear pinned widget projection while locked: \(error.localizedDescription, privacy: .public)")
                }
            }
        }
        do {
            try PushKeychain.shared().setAppLockEnabled(isEnabled)
        } catch {
            Log.app.error("Could not persist push app lock policy: \(error.localizedDescription, privacy: .public)")
        }
        let notificationName = CFNotificationName(AppLockSharedState.didChangeDarwinNotification as CFString)
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), notificationName, nil, nil, true)
        WidgetCenter.shared.reloadTimelines(ofKind: Self.widgetKind)
    }

    private enum VerificationOutcome: Sendable {
        case verified
        case cancelled
        case passcodeUnavailable
        case failed(Int)
    }

    private static func evaluateDeviceOwner(context: LAContext, reason: String) async -> VerificationOutcome {
        var availabilityError: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &availabilityError) else {
            let code = availabilityError?.code ?? LAError.passcodeNotSet.rawValue
            if code == LAError.passcodeNotSet.rawValue {
                return .passcodeUnavailable
            }
            return .failed(code)
        }
        do {
            let verified = try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
            return verified ? .verified : .failed(LAError.authenticationFailed.rawValue)
        } catch let error as LAError {
            switch error.code {
            case .userCancel, .appCancel, .systemCancel:
                return .cancelled
            case .passcodeNotSet:
                return .passcodeUnavailable
            default:
                return .failed(error.code.rawValue)
            }
        } catch {
            return .failed((error as NSError).code)
        }
    }
}

private enum IOSAppLockMotion {
    static let unlockBlurRadius: CGFloat = 10
    static let unlockDuration: Double = 0.28
    static let unlockInitialOpacity: Double = 0.72
}

struct IOSAppLockOverlay: View {
    let theme: AppTheme
    let isAuthenticating: Bool
    let errorMessage: String?
    let onUnlock: () -> Void

    var body: some View {
        ZStack {
            Color.yankSurface
                .ignoresSafeArea()
            VStack(spacing: Space.xl) {
                Image(systemName: "lock.fill")
                    .font(.system(size: 32, weight: .medium))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)

                Text("Yank is locked")
                    .font(.yank(.title3, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)

                if let errorMessage {
                    Text(errorMessage)
                        .font(.yank(.footnote))
                        .foregroundStyle(Color.yankDanger)
                        .multilineTextAlignment(.center)
                }

                Button(action: onUnlock) {
                    Text(isAuthenticating ? "Unlocking…" : "Unlock")
                        .font(.yank(.body, weight: .semibold))
                        .foregroundStyle(theme.onAccent)
                        .frame(minWidth: 140, minHeight: ControlTarget.touch)
                        .padding(.horizontal, Space.xl)
                        .background(theme.color, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(isAuthenticating)
            }
            .padding(Space.xxxl)
        }
    }
}

struct IOSAppLockRevealModifier: ViewModifier {
    let unlockSequence: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var blurRadius: CGFloat = 0
    @State private var contentOpacity: Double = 1

    func body(content: Content) -> some View {
        content
            .blur(radius: reduceMotion ? 0 : blurRadius)
            .opacity(contentOpacity)
            .onChange(of: unlockSequence) { _, _ in
                if reduceMotion {
                    blurRadius = 0
                    contentOpacity = 1
                } else {
                    blurRadius = IOSAppLockMotion.unlockBlurRadius
                    contentOpacity = IOSAppLockMotion.unlockInitialOpacity
                    withAnimation(.easeOut(duration: IOSAppLockMotion.unlockDuration)) {
                        blurRadius = 0
                        contentOpacity = 1
                    }
                }
            }
    }
}

extension View {
    func iosAppLockReveal(sequence: Int) -> some View {
        modifier(IOSAppLockRevealModifier(unlockSequence: sequence))
    }
}
