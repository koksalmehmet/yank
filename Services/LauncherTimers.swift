// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation
import UserNotifications

@MainActor
final class LauncherTimers: NSObject, UNUserNotificationCenterDelegate {
    struct Running {
        let id = UUID()
        let title: String
        let deadline: ContinuousClock.Instant

        var timeLeft: String { "\(countdown) left" }

        var countdown: String {
            Self.countdown(until: deadline, now: .now)
        }

        static func countdown(until deadline: ContinuousClock.Instant, now: ContinuousClock.Instant) -> String {
            let remaining = max(.zero, now.duration(to: deadline)).components
            let seconds = remaining.seconds + (remaining.attoseconds > 0 ? 1 : 0)
            return Duration.seconds(seconds).formatted(.time(pattern: seconds >= 3600 ? .hourMinuteSecond : .minuteSecond))
        }
    }

    private nonisolated static let notificationPrefix = "launcher.timer."
    private let onChange: @MainActor (Running?) -> Void
    private var active: [(timer: Running, task: Task<Void, Never>)] = []

    init(onChange: @escaping @MainActor (Running?) -> Void) {
        self.onChange = onChange
    }

    var running: [Running] { active.map(\.timer) }

    private func notifyChange() {
        onChange(running.min { $0.deadline < $1.deadline })
    }

    @discardableResult
    func start(_ request: LauncherTimer, onFinish: @escaping @MainActor () -> Void) -> UUID {
        let timer = Running(title: request.label ?? "Timer", deadline: .now.advanced(by: request.duration))
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        let task = Task { [weak self] in
            async let authorized = YankPermissions.shared.requestNotifications()
            do {
                try await Task.sleep(until: timer.deadline, clock: .continuous)
            } catch {
                return
            }
            guard let self, let index = active.firstIndex(where: { $0.timer.id == timer.id }) else { return }
            active.remove(at: index)
            notifyChange()
            onFinish()
            guard await authorized, !Task.isCancelled, SettingsManager.shared.isToolEnabled(.timers) else { return }
            let content = UNMutableNotificationContent()
            content.title = "Timer finished"
            content.body = request.label ?? ""
            do {
                try await center.add(UNNotificationRequest(
                    identifier: Self.notificationPrefix + timer.id.uuidString, content: content, trigger: nil
                ))
            } catch {
                Log.app.warning("Could not deliver the timer notification.")
            }
        }
        active.append((timer, task))
        notifyChange()
        return timer.id
    }

    func cancel(_ id: UUID) {
        guard let index = active.firstIndex(where: { $0.timer.id == id }) else { return }
        active.remove(at: index).task.cancel()
        notifyChange()
    }

    func stop() {
        for entry in active { entry.task.cancel() }
        active.removeAll()
        notifyChange()
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        notification.request.identifier.hasPrefix(Self.notificationPrefix) ? [.banner, .list] : []
    }
}
