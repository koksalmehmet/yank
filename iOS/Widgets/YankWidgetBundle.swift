// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import SwiftUI
import WidgetKit

@main
struct YankWidgetBundle: WidgetBundle {
    var body: some Widget {
        YankMicrophoneLiveActivity()
        if #available(iOS 18.0, *) {
            SaveClipboardControl()
            OpenYankControl()
        }
    }
}
