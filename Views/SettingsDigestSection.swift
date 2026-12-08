// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import SwiftUI

/// The daily digest rows of the Commands page: whether the morning card shows, and from what time.
struct SettingsDigestSection: View {
    let settings: SettingsManager

    private static let minutesPerHour = 60

    private var digest: DigestSetting { settings.syncedFields.digest }

    var body: some View {
        Group {
            YankSettingsToggle("digest.enabled", title: "Daily digest", isOn: Binding(
                get: { digest.enabled },
                set: { settings.setDigest(DigestSetting(enabled: $0, minutes: digest.minutes)) }
            ))
            if digest.enabled {
                YankSettingsRow("digest.time", title: "Show it from") {
                    DatePicker("Show it from", selection: time, displayedComponents: .hourAndMinute)
                        .labelsHidden()
                }
            }
        }
    }

    private var time: Binding<Date> {
        Binding(
            get: {
                Calendar.current.date(
                    bySettingHour: digest.minutes / Self.minutesPerHour, minute: digest.minutes % Self.minutesPerHour,
                    second: 0, of: Date()
                ) ?? Date()
            },
            set: { date in
                let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
                let minutes = (parts.hour ?? 0) * Self.minutesPerHour + (parts.minute ?? 0)
                settings.setDigest(DigestSetting(enabled: digest.enabled, minutes: minutes))
            }
        )
    }
}
