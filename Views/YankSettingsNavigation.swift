// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Observation

enum YankSettingsPlace: String, CaseIterable, Identifiable {
    case general, history, devices, commands

    var id: Self { self }
    var title: String { rawValue.capitalized }

    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .history: "clock.arrow.circlepath"
        case .devices: "laptopcomputer.and.iphone"
        case .commands: "bolt"
        }
    }
}

@MainActor
@Observable
final class YankSettingsNavigation {
    var place: YankSettingsPlace = .general
    private(set) var selectedRow: String?
    private(set) var request = 0

    func show(_ place: YankSettingsPlace, setting: String? = nil) {
        self.place = place
        selectedRow = setting
        request += 1
    }
}
