// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit

@MainActor
enum WindowKeyEventScope {
    static func shouldHandle(
        monitoredWindow: NSWindow?,
        keyWindow: NSWindow?
    ) -> Bool {
        guard let monitoredWindow else { return false }
        return monitoredWindow === keyWindow
    }
}
