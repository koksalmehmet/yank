// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Observation

enum YankSettingsPlace: String, CaseIterable, Identifiable {
    case general, clipboard, launcher, sync, tools, about

    var id: Self { self }
    var title: String { rawValue.capitalized }

    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .clipboard: "clipboard"
        case .launcher: "command"
        case .sync: "arrow.triangle.2.circlepath"
        case .tools: "wrench.and.screwdriver"
        case .about: "info.circle"
        }
    }
}

@MainActor
@Observable
final class YankSettingsNavigation {
    var place: YankSettingsPlace = .general
    var query = ""
    private(set) var selectedRow: String?
    private(set) var request = 0
    private(set) var focusSearchRequest = 0

    func show(_ place: YankSettingsPlace, setting: String? = nil) {
        self.place = place
        query = ""
        selectedRow = setting
        request += 1
    }

    func find() {
        focusSearchRequest += 1
    }
}
