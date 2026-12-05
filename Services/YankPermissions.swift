// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
import EventKit
import Observation
import UserNotifications

enum YankPermission: String, CaseIterable, Identifiable, Sendable {
    case accessibility, automation, fullDiskAccess, calendar, reminders, notifications

    var id: String { rawValue }

    var name: String {
        switch self {
        case .accessibility: "Accessibility"
        case .automation: "Automation"
        case .fullDiskAccess: "Full Disk Access"
        case .calendar: "Calendar"
        case .reminders: "Reminders"
        case .notifications: "Notifications"
        }
    }

    var settingsName: String {
        switch self {
        case .accessibility: "Accessibility for pasting"
        case .automation: "Automation for shortcuts and tabs"
        case .fullDiskAccess: "Full Disk Access for Safari bookmarks"
        case .calendar: "Calendar for meetings"
        case .reminders: "Reminders for new tasks"
        case .notifications: "Notifications for timers"
        }
    }
}

@MainActor
@Observable
final class YankPermissions {
    enum State: Equatable, Sendable {
        case allowed, needed, waiting, askedOnFirstUse
    }

    static let shared = YankPermissions()

    let accessibility = AccessibilityPermission()
    @ObservationIgnored lazy var eventStore = EKEventStore()
    private var automation: [LauncherAppleEvents.Target: State] = [:]
    private var automationRequests: [LauncherAppleEvents.Target: Int] = [:]
    private var waiting: Set<YankPermission> = []
    private var settingsRequests: Set<YankPermission> = []
    private var calendarAllowed = false
    private var remindersAllowed = false
    private var safariReadable = false
    private var notificationsAllowed = false
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var settingsObserver: NSObjectProtocol?
    @ObservationIgnored private var visitedSystemSettings = false
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var fullDiskAccessTask: Task<Void, Never>?
    @ObservationIgnored private var notificationRequest: Task<Bool, Never>?

    private init() {
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: AccessibilityPermission.trustDidChange, object: accessibility, queue: .main) {
                [weak self] _ in MainActor.assumeIsolated { self?.refresh() }
            },
            center.addObserver(forName: SettingsManager.toolDidChange, object: nil, queue: .main) {
                [weak self] notification in
                guard (notification.object as? YankTool.ID) == .bookmarks else { return }
                MainActor.assumeIsolated { self?.refreshFullDiskAccess() }
            }
        ]
        settingsObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.bundleIdentifier == "com.apple.systempreferences" else { return }
            MainActor.assumeIsolated { self?.visitedSystemSettings = true }
        }
        refresh()
    }

    isolated deinit {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        if let settingsObserver { NSWorkspace.shared.notificationCenter.removeObserver(settingsObserver) }
        refreshTask?.cancel()
        fullDiskAccessTask?.cancel()
    }

    func state(for permission: YankPermission, tool: YankTool.ID? = nil) -> State {
        if waiting.contains(permission) || settingsRequests.contains(permission) { return .waiting }
        let allowed: Bool
        switch permission {
        case .accessibility:
            if !accessibility.isTrusted, accessibility.isWaitingForGrant { return .waiting }
            allowed = accessibility.isTrusted
        case .automation:
            let settings = SettingsManager.shared
            let applies: (LauncherAppleEvents.Target) -> Bool = {
                (tool == nil || $0.tool == tool) && settings.isToolEnabled($0.tool)
            }
            if automationRequests.keys.contains(where: applies) { return .waiting }
            let states = automation.filter { applies($0.key) }.values
            if states.contains(.needed) { return .needed }
            return states.isEmpty ? .askedOnFirstUse : .allowed
        case .fullDiskAccess: allowed = safariReadable
        case .calendar: allowed = calendarAllowed
        case .reminders: allowed = remindersAllowed
        case .notifications: allowed = notificationsAllowed
        }
        return allowed ? .allowed : .needed
    }

    func waitingMessage(for permission: YankPermission) -> String {
        if settingsRequests.contains(permission) { return "Finish in System Settings." }
        if permission == .accessibility { return "Allow access in System Settings." }
        return "Respond to the macOS prompt."
    }

    func applicationDidBecomeActive() {
        if visitedSystemSettings || settingsRequests.contains(.automation) {
            automation = automation.filter { target, _ in
                !NSRunningApplication.runningApplications(withBundleIdentifier: target.bundleID).isEmpty
            }
            visitedSystemSettings = false
        }
        settingsRequests.removeAll()
        refresh()
    }

    func refresh() {
        accessibility.refresh()
        calendarAllowed = EKEventStore.authorizationStatus(for: .event) == .fullAccess
        remindersAllowed = EKEventStore.authorizationStatus(for: .reminder) == .fullAccess
        refreshFullDiskAccess()
        let targets = automation.keys.filter { SettingsManager.shared.isToolEnabled($0.tool) }
        refreshTask?.cancel()
        refreshTask = Task {
            let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
            guard !Task.isCancelled else { return }
            notificationsAllowed = status == .authorized || status == .provisional
            await LauncherAppleEvents.refreshAuthorization(for: targets)
        }
    }

    private func refreshFullDiskAccess() {
        fullDiskAccessTask?.cancel()
        guard SettingsManager.shared.isToolEnabled(.bookmarks) else { return }
        fullDiskAccessTask = Task {
            let readable = await Task.detached { LauncherBookmarks.canReadSafariBookmarks() }.value
            if !Task.isCancelled { safariReadable = readable }
        }
    }

    func request(_ permission: YankPermission) async -> Bool {
        switch permission {
        case .accessibility: requestAccessibility()
        case .automation: requestAutomation()
        case .fullDiskAccess: requestFullDiskAccess()
        case .calendar: await requestCalendar()
        case .reminders: await requestReminders()
        case .notifications: await requestNotifications(openSettingsIfDenied: true)
        }
    }

    @discardableResult
    func requestAccessibility() -> Bool {
        guard canRequest(.accessibility) else { return false }
        if !accessibility.isTrusted { accessibility.grantAccess() }
        return true
    }

    func requestClipboardPaste() {
        if !accessibility.isTrusted { accessibility.grantAccess() }
    }

    @discardableResult
    func requestAutomation() -> Bool {
        canRequest(.automation) && openPrivacyPane("Privacy_Automation", for: .automation)
    }

    @discardableResult
    func requestFullDiskAccess() -> Bool {
        canRequest(.fullDiskAccess) && openPrivacyPane("Privacy_AllFiles", for: .fullDiskAccess)
    }

    func requestCalendar() async -> Bool {
        await requestEventKit(.event, permission: .calendar, anchor: "Privacy_Calendars")
    }

    func requestReminders(openSettingsIfDenied: Bool = true) async -> Bool {
        await requestEventKit(.reminder, permission: .reminders,
                              anchor: openSettingsIfDenied ? "Privacy_Reminders" : nil)
    }

    func requestNotifications(openSettingsIfDenied: Bool = false) async -> Bool {
        guard SettingsManager.shared.isToolEnabled(.timers) else { return false }
        if let notificationRequest { return await notificationRequest.value }
        let center = UNUserNotificationCenter.current()
        let status = await center.notificationSettings().authorizationStatus
        guard !Task.isCancelled, SettingsManager.shared.isToolEnabled(.timers) else { return false }
        if let notificationRequest { return await notificationRequest.value }
        if status == .authorized || status == .provisional {
            notificationsAllowed = true
            return true
        }
        if status == .denied, openSettingsIfDenied,
           let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
            return openSettings(url, for: .notifications)
        }
        guard status == .notDetermined else { return false }
        waiting.insert(.notifications)
        let request = Task {
            defer {
                waiting.remove(.notifications)
                notificationRequest = nil
            }
            guard SettingsManager.shared.isToolEnabled(.timers) else { return false }
            do {
                notificationsAllowed = try await center.requestAuthorization(options: [.alert])
                return notificationsAllowed
            } catch {
                Log.app.warning("Could not request timer notification permission.")
                return false
            }
        }
        notificationRequest = request
        return await request.value
    }

    func isAutomationDenied(for target: LauncherAppleEvents.Target) -> Bool {
        automation[target] == .needed
    }

    func beginAutomationRequest(target: LauncherAppleEvents.Target) {
        automationRequests[target, default: 0] += 1
    }

    func updateAutomation(target: LauncherAppleEvents.Target, state: State?, requested: Bool) {
        if requested {
            let count = automationRequests[target, default: 0]
            automationRequests[target] = count > 1 ? count - 1 : nil
        }
        automation[target] = state
    }

    private func canRequest(_ permission: YankPermission) -> Bool {
        let settings = SettingsManager.shared
        return !waiting.contains(permission) && YankTool.all.contains {
            $0.activePermissions(in: settings).contains(permission)
        }
    }

    private func requestEventKit(_ entity: EKEntityType, permission: YankPermission, anchor: String?) async -> Bool {
        guard canRequest(permission) else { return false }
        switch EKEventStore.authorizationStatus(for: entity) {
        case .fullAccess: return true
        case .notDetermined:
            waiting.insert(permission)
            defer {
                waiting.remove(permission)
                refresh()
            }
            do {
                if entity == .event { return try await eventStore.requestFullAccessToEvents() }
                return try await eventStore.requestFullAccessToReminders()
            } catch {
                Log.app.warning("Could not request access to Calendar or Reminders.")
                return false
            }
        default: return anchor.map { openPrivacyPane($0, for: permission) } ?? false
        }
    }

    private func openPrivacyPane(_ anchor: String, for permission: YankPermission) -> Bool {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?\(anchor)") else {
            return false
        }
        return openSettings(url, for: permission)
    }

    private func openSettings(_ url: URL, for permission: YankPermission) -> Bool {
        guard NSWorkspace.shared.open(url) else { return false }
        settingsRequests.insert(permission)
        return true
    }
}
