// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation
import UserNotifications

/// The Keep awake for agents command: holds the Mac awake while an agent runs, optionally with the lid closed,
/// and tells the person on this Mac and on their phones when the work ends or goes quiet.
@MainActor
final class KeepAwakeForAgents {
    private static let notificationPrefix = "yank.agent."
    private static let millisecondsPerSecond = 1_000.0

    private let settings: SettingsManager
    private let notices: () -> NoticeStore?
    private let account: () -> ServerSyncController?
    private let lid: LidClosedAwake
    private let hud = YankActionHUD()
    private var watcher: AgentKeepAwake?

    init(settings: SettingsManager, lid: LidClosedAwake, notices: @escaping () -> NoticeStore?,
         account: @escaping () -> ServerSyncController?) {
        self.settings = settings
        self.lid = lid
        self.notices = notices
        self.account = account
    }

    var isOn: Bool { watcher?.isWatching == true }

    /// Starts watching, or stops when it is already on.
    func toggle() {
        if isOn {
            stop()
            say("Keep awake for agents is off")
            return
        }
        begin(.agents, announcing: "Keeping this Mac awake while an agent runs")
    }

    /// Keeps the Mac awake until the command with this process number ends, in place of any run in progress.
    func keepAwake(untilEnds pid: pid_t, named name: String) {
        if isOn { stop() }
        begin(.command(pid: pid), announcing: "Keeping this Mac awake until \(name) ends")
    }

    private func begin(_ target: AgentKeepAwake.Target, announcing message: String) {
        let watcher = AgentKeepAwake(target: target, onEvent: { [weak self] event in self?.handle(event) })
        self.watcher = watcher
        watcher.start()
        say(message)
        if settings.awakeLidClosed {
            Task { [weak self] in
                guard let self, await lid.begin() else {
                    // Nothing to report when the run ended while the password prompt was open.
                    if self?.isOn == true { self?.say("Could not keep working with the lid closed") }
                    return
                }
            }
        }
    }

    /// Ends the run without an alert, as when Yank quits.
    func stop() {
        watcher?.stop()
        watcher = nil
        lid.end()
    }

    private func handle(_ event: AgentKeepAwake.Event) {
        switch event {
        case let .finished(session, endedAt):
            lid.end()
            watcher = nil
            let minutes = max(1, Int((endedAt.timeIntervalSince(session.startedAt) / 60).rounded()))
            alert(title: "\(Self.names(session)) finished\(session.task.map { ": \($0)" } ?? "")", body: "Ran for \(minutes) min. This Mac can sleep again.",
                  state: "finished", session: session, endedAt: endedAt)
        case let .stalled(session):
            alert(title: "\(Self.names(session)) stopped answering\(session.folder.map { " in \($0)" } ?? "")",
                  body: "No activity for 10 minutes. This Mac is still awake.",
                  state: "stalled", session: session, endedAt: Date())
        case .noAgent:
            lid.end()
            watcher = nil
            say("Nothing to wait for, so nothing is kept awake")
        }
    }

    private static func names(_ session: AgentKeepAwake.Session) -> String {
        ListFormatter.localizedString(byJoining: session.agents)
    }

    private func say(_ message: String) {
        hud.show(.init(message: message), on: nil)
    }

    private func alert(title: String, body: String, state: String, session: AgentKeepAwake.Session, endedAt: Date) {
        say(title)
        Task { await showOnThisMac(title: title, body: body) }
        guard settings.awakeTellPhone, let account = account(), let notices = notices(),
              let device = account.deviceIDHex else { return }
        let detail = ItemJSON.object([
            "agent": .string(Self.names(session)), "state": .string(state),
            "startedAt": .integer(Self.milliseconds(session.startedAt)),
            "endedAt": .integer(Self.milliseconds(endedAt))
        ])
        let notice = Notice.alert(.keepAwake, from: device, to: nil, title: title, body: body, detail: detail,
                                  now: Date())
        do {
            try notices.add(notice)
        } catch {
            Log.app.warning("Could not write an agent alert for the other devices.")
            return
        }
        Task { await account.pushNoticeToPhones(type: .keepAwake, title: title, body: body, noticeID: notice.id) }
    }

    private static func milliseconds(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * millisecondsPerSecond).rounded())
    }

    private func showOnThisMac(title: String, body: String) async {
        guard await YankPermissions.shared.requestNotifications() else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        do {
            try await UNUserNotificationCenter.current().add(UNNotificationRequest(
                identifier: Self.notificationPrefix + UUID().uuidString, content: content, trigger: nil
            ))
        } catch {
            Log.app.warning("Could not show an agent alert on this Mac.")
        }
    }
}
