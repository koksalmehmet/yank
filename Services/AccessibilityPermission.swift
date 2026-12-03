// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
import Observation
// `kAXTrustedCheckOptionPrompt` is a C global the compiler rejects from this @MainActor
// class without `@preconcurrency` (Swift 6 reports it as shared mutable state).
@preconcurrency import ApplicationServices

@MainActor
@Observable
final class AccessibilityPermission {
    static let trustDidChange = Notification.Name("yankAccessibilityTrustDidChange")
    private(set) var isTrusted: Bool
    private(set) var isWaitingForGrant = false

    @ObservationIgnored private var trustObserver: NSObjectProtocol?
    @ObservationIgnored private var pollTask: Task<Void, Never>?

    init() {
        isTrusted = AXIsProcessTrusted()

        // Menu-bar apps can miss activation callbacks. Recheck on the next run loop tick because TCC can lag its notification.
        trustObserver = DistributedNotificationCenter.default().addObserver(
            forName: Self.apiChangedNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    isolated deinit {
        pollTask?.cancel()
        if let trustObserver {
            DistributedNotificationCenter.default().removeObserver(trustObserver)
        }
    }

    func refresh() {
        let trusted = AXIsProcessTrusted()
        guard trusted != isTrusted else { return }
        isTrusted = trusted
        NotificationCenter.default.post(name: Self.trustDidChange, object: self)
    }

    /// Show the system grant prompt once and open Accessibility settings on subsequent requests.
    func grantAccess() {
        if Self.hasShownPrompt {
            Self.openSettings()
        } else {
            Self.markPromptShown()
            Self.requestPrompt()
        }
        awaitGrant()
    }

    func openSetupSettings() -> Bool {
        if !Self.hasShownPrompt {
            Self.markPromptShown()
            Self.requestPrompt()
        }
        return Self.openSettings()
    }

    /// Background flows may show the macOS prompt once without presenting a button.
    func promptIfFirstTime() {
        guard !Self.hasShownPrompt else { return }
        Self.markPromptShown()
        Self.requestPrompt()
        awaitGrant()
    }

    /// Use a bounded poll because the distributed grant notification can be missed.
    private func awaitGrant() {
        pollTask?.cancel()
        isWaitingForGrant = true
        pollTask = Task { @MainActor [weak self] in
            defer {
                if !Task.isCancelled { self?.isWaitingForGrant = false }
            }
            for _ in 0..<Self.grantPollSeconds {
                try? await Task.sleep(for: .seconds(1))
                if Task.isCancelled { return }
                self?.refresh()
                if self?.isTrusted == true { return }
            }
        }
    }

    private static let grantPollSeconds = 60

    /// The one-time grant prompt flag is device-local.
    private static let promptShownKey = "yankAccessibilityPromptShown"

    private static var hasShownPrompt: Bool {
        UserDefaults.standard.bool(forKey: promptShownKey)
    }

    private static func markPromptShown() {
        UserDefaults.standard.set(true, forKey: promptShownKey)
    }

    private static func requestPrompt() {
        let key = kAXTrustedCheckOptionPrompt.takeRetainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    private static let apiChangedNotification = Notification.Name("com.apple.accessibility.api")

    private static let settingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!

    @discardableResult
    static func openSettings() -> Bool {
        NSWorkspace.shared.open(settingsURL)
    }

    enum Copy {
        static let accessNeeded = "Accessibility access needed for auto-paste"
        static let openSettings = "Open System Settings"
    }
}
