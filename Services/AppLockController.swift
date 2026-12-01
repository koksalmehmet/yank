// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
import Foundation
import LocalAuthentication
import Observation

@MainActor
@Observable
final class AppLockController {
    struct PasteAuthorization: Sendable {
        let hardLockGeneration: UInt64

        @MainActor
        var isValid: Bool {
            AppLockController.shared.isPasteAuthorized(self)
        }
    }

    struct ReadAuthorization: Equatable, Sendable {
        let lockGeneration: UInt64
    }

    static let shared = AppLockController()

    private static let screenLockedNotification = Notification.Name("com.apple.screenIsLocked")

    private(set) var isEnabled = false
    private(set) var timeout: AppLockTimeout = .defaultChoice
    private(set) var isLocked = false
    private(set) var isAuthenticating = false
    private(set) var errorMessage: String?
    private(set) var unlockSequence = 0
    private(set) var lockGeneration: UInt64 = 0
    private(set) var hardLockGeneration: UInt64 = 0

    @ObservationIgnored private var lastActivityAt: Date?
    @ObservationIgnored private var idleTask: Task<Void, Never>?
    @ObservationIgnored private var activeAuthContext: LAContext?
    @ObservationIgnored private var activeAuthID: UUID?
    @ObservationIgnored private var screenLockObserver: NSObjectProtocol?
    @ObservationIgnored private var workspaceObservers: [NSObjectProtocol] = []

    private init() {
        startObservingSystemLock()
    }

    isolated deinit {
        idleTask?.cancel()
        activeAuthContext?.invalidate()
        if let screenLockObserver {
            DistributedNotificationCenter.default().removeObserver(screenLockObserver)
        }
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        for observer in workspaceObservers {
            workspaceCenter.removeObserver(observer)
        }
    }

    func configure(enabled: Bool, timeout: AppLockTimeout) {
        self.isEnabled = enabled
        self.timeout = timeout
        self.errorMessage = nil
        idleTask?.cancel()
        idleTask = nil
        lastActivityAt = nil
        invalidatePendingAuthentication()
        hardLockGeneration &+= 1
        lockGeneration &+= 1
        isLocked = enabled
        SpotlightIndexer.setAppLockEnabled(enabled)
        if enabled {
            PasteController.cancelPendingPaste()
            NotificationCenter.default.post(name: .yankAppLockDidLock, object: nil)
        }
    }

    func applySettings(enabled: Bool, timeout: AppLockTimeout) {
        let wasEnabled = self.isEnabled
        self.isEnabled = enabled
        self.timeout = timeout
        self.errorMessage = nil
        SpotlightIndexer.setAppLockEnabled(enabled)

        guard enabled else {
            invalidatePendingAuthentication()
            hardLockGeneration &+= 1
            lockGeneration &+= 1
            isLocked = false
            lastActivityAt = nil
            idleTask?.cancel()
            idleTask = nil
            return
        }

        if !wasEnabled {
            isLocked = false
            lastActivityAt = Date()
            scheduleIdleRelock()
            return
        }

        if !isLocked {
            checkIdleExpiry()
            if !isLocked {
                scheduleIdleRelock()
            }
        }
    }

    func lockNow() {
        guard isEnabled else { return }
        hardLockGeneration &+= 1
        lockGeneration &+= 1
        invalidatePendingAuthentication()
        isLocked = true
        lastActivityAt = nil
        errorMessage = nil
        idleTask?.cancel()
        idleTask = nil
        PasteController.cancelPendingPaste()
        NotificationCenter.default.post(name: .yankAppLockDidLock, object: nil)
    }

    func lockIfImmediate(preservingAuthorizedPaste: Bool = false) {
        guard isEnabled, timeout == .immediately, !isAuthenticating else { return }
        if preservingAuthorizedPaste {
            lockGeneration &+= 1
            invalidatePendingAuthentication()
            isLocked = true
            lastActivityAt = nil
            errorMessage = nil
            idleTask?.cancel()
            idleTask = nil
            NotificationCenter.default.post(name: .yankAppLockDidLock, object: nil)
        } else {
            lockNow()
        }
    }

    func authorizePaste() -> PasteAuthorization? {
        checkIdleExpiry()
        guard !isLocked else { return nil }
        return PasteAuthorization(hardLockGeneration: hardLockGeneration)
    }

    func isPasteAuthorized(_ authorization: PasteAuthorization?) -> Bool {
        checkIdleExpiry()
        if let authorization {
            return hardLockGeneration == authorization.hardLockGeneration
        }
        return !isLocked
    }

    func authorizeRead() -> ReadAuthorization? {
        checkIdleExpiry()
        guard !isLocked else { return nil }
        return ReadAuthorization(lockGeneration: lockGeneration)
    }

    func isReadAuthorized(_ authorization: ReadAuthorization) -> Bool {
        checkIdleExpiry()
        return !isLocked && lockGeneration == authorization.lockGeneration
    }

    func checkIdleExpiry() {
        guard isEnabled, !isLocked, !isAuthenticating else { return }
        guard timeout != .immediately else { return }
        guard let lastActivityAt else {
            lockNow()
            return
        }
        if Date().timeIntervalSince(lastActivityAt) >= timeout.seconds {
            lockNow()
        }
    }

    func recordActivity() {
        guard isEnabled, !isLocked else { return }
        lastActivityAt = Date()
        scheduleIdleRelock()
    }

    @discardableResult
    func unlock(reason: String = "unlock your clipboard") async -> Bool {
        guard isEnabled else {
            isLocked = false
            return true
        }
        checkIdleExpiry()
        if !isLocked {
            recordActivity()
            return true
        }
        guard !isAuthenticating else { return false }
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
        guard isEnabled, lockGeneration == startGeneration, activeAuthID == requestID else {
            return false
        }
        switch outcome {
        case .verified:
            isLocked = false
            errorMessage = nil
            lastActivityAt = Date()
            unlockSequence &+= 1
            scheduleIdleRelock()
            return true
        case .cancelled:
            return false
        case .passcodeUnavailable:
            errorMessage = "Set a Mac password in System Settings to unlock Yank."
            return false
        case .failed(let code):
            Log.app.warning("App lock verification failed with code \(code, privacy: .public).")
            errorMessage = "Could not verify your identity."
            return false
        }
    }

    func authenticateToDisable() async -> Bool {
        checkIdleExpiry()
        if !isLocked { return true }
        return await unlock(reason: "turn off Lock Yank")
    }

    private func invalidatePendingAuthentication() {
        activeAuthContext?.invalidate()
        activeAuthContext = nil
        activeAuthID = nil
        isAuthenticating = false
    }

    private func scheduleIdleRelock() {
        idleTask?.cancel()
        idleTask = nil
        guard isEnabled, !isLocked, timeout != .immediately else { return }
        let deadline = (lastActivityAt ?? Date()).addingTimeInterval(timeout.seconds)
        let delay = max(0, deadline.timeIntervalSinceNow)
        idleTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .seconds(delay))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            self?.checkIdleExpiry()
        }
    }

    private func startObservingSystemLock() {
        screenLockObserver = DistributedNotificationCenter.default().addObserver(
            forName: Self.screenLockedNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.lockNow() }
        }

        let workspaceCenter = NSWorkspace.shared.notificationCenter
        let lockNames: [Notification.Name] = [
            NSWorkspace.screensDidSleepNotification,
            NSWorkspace.willSleepNotification,
            NSWorkspace.sessionDidResignActiveNotification
        ]
        workspaceObservers = lockNames.map { name in
            workspaceCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.lockNow() }
            }
        }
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
