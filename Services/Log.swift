// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import os

/// Logging categories for the macOS app.
enum Log {
    private static let subsystem = "com.thepatientzero.yank"
    static let store   = Logger(subsystem: subsystem, category: "store")
    static let capture = Logger(subsystem: subsystem, category: "capture")
    static let hotkey  = Logger(subsystem: subsystem, category: "hotkey")
    static let update  = Logger(subsystem: subsystem, category: "update")
    static let ocr     = Logger(subsystem: subsystem, category: "ocr")
    static let paste   = Logger(subsystem: subsystem, category: "paste")
    static let app     = Logger(subsystem: subsystem, category: "app")
    static let mcp     = Logger(subsystem: subsystem, category: "mcp")
}
