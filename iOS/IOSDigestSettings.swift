// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import SwiftUI

/// Turns the daily digest on or off and picks its time. The choice syncs to the other devices.
struct IOSDigestSettings: View {
    @Bindable var settings: IOSSettings
    var runtime: IOSAppRuntime?
    @State private var problem: String?

    private static let notificationsOff = "Notifications are off for Yank, so the card shows only in Saved. Allow them in Settings."

    private var digest: DigestSetting { settings.syncedFields.digest }

    var body: some View {
        Section {
            Toggle("Daily digest", isOn: Binding(get: { digest.enabled }, set: setEnabled))
            if digest.enabled {
                DatePicker("Time", selection: Binding(get: { date(for: digest.minutes) }, set: { setTime($0) }),
                           displayedComponents: .hourAndMinute)
            }
            if let problem { Text(problem).foregroundStyle(Color.yankDanger) }
        } footer: {
            Text("Agent runs that finished, open to-dos from meetings and a few saved things to come back to.")
        }
    }

    private func date(for minutes: Int) -> Date {
        Calendar.current.date(bySettingHour: minutes / 60, minute: minutes % 60, second: 0, of: Date()) ?? Date()
    }

    private func setTime(_ date: Date) {
        let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
        save(DigestSetting(enabled: digest.enabled, minutes: (parts.hour ?? 0) * 60 + (parts.minute ?? 0)))
    }

    private func setEnabled(_ enabled: Bool) {
        Task {
            let allowed = enabled ? await IOSDigestScheduler.requestPermission() : true
            save(DigestSetting(enabled: enabled, minutes: digest.minutes))
            if !allowed, problem == nil { problem = Self.notificationsOff }
        }
    }

    private func save(_ next: DigestSetting) {
        do {
            try settings.chooseFields { (fields, now) throws(SyncedSettingFieldsError) in try fields.setDigest(next, now: now) }
            problem = nil
            runtime?.refreshDigest()
        } catch {
            problem = "Yank couldn’t keep that choice."
        }
    }
}

/// The morning card at the top of Saved: what the phone knows that is worth a look today.
struct IOSDigestCard: View {
    let digest: IOSDailyDigest
    let hide: () -> Void
    let open: (SavedRecord) -> Void
    let dismiss: (SavedRecord) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Space.md) {
            HStack {
                Text("This morning").font(.yank(.headline, weight: .semibold))
                Spacer()
                Button("Hide for today", action: hide)
                    .font(.yank(.footnote))
                    .buttonStyle(.borderless)
            }
            ForEach(digest.lines, id: \.self) { line in
                Text(line).font(.yank(.subheadline)).foregroundStyle(.secondary)
            }
            ForEach(digest.revisit) { entry in
                Button { open(entry.record) } label: {
                    Label(entry.record.name, systemImage: entry.related ? "link" : "bookmark")
                }
                .buttonStyle(.borderless)
                .contextMenu {
                    Button("Dismiss") { dismiss(entry.record) }
                }
                .accessibilityHint(entry.related ? "Related" : "")
            }
        }
        .padding(Space.xl)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: Radius.lg, style: .continuous))
        .accessibilityElement(children: .contain)
    }
}
