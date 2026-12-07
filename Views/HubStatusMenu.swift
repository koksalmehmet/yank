// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
import SwiftUI

@MainActor
enum HubStatusMenu {
    static func make(
        panel: HubPrimaryPanel?, footer: HubAppFooter, pasteTarget: NSRunningApplication?,
        shelfCount: Int?, onOpenShelf: @escaping @MainActor () -> Void
    ) -> NSMenu {
        let menu = NSMenu(title: "Yank")
        menu.autoenablesItems = false
        if let panel {
            if let onAllowSleep = panel.onAllowSleep {
                menu.addItem(item(YankCommandID.allowSleep.command.menuTitle, action: onAllowSleep))
                menu.addItem(.separator())
            }
            let openYank = item(YankCommandID.openYank.command.menuTitle, shortcut: panel.openShortcut, action: nil)
            MenuAction.bind(to: openYank) { panel.onOpen(pasteTarget) }
            menu.addItem(openYank)
            if let shelfCount {
                let shelf = YankCommandID.openShelf.command
                menu.addItem(item("\(shelf.menuTitle) (\(shelfCount))", action: onOpenShelf))
            }
            menu.addItem(.separator())
            menu.addItem(item(panel.isPaused ? "Resume" : "Pause", action: panel.onTogglePause))
            if panel.sync.isActive {
                menu.addItem(.separator())
                addDevices(panel, to: menu)
            }
            menu.addItem(.separator())
            let settings = YankCommandID.settings.command
            menu.addItem(item(settings.menuTitle, key: settings.menuKey, action: panel.onSettings))
            if let onFixShortcut = panel.onFixShortcut {
                menu.addItem(item("Fix keyboard shortcut…", action: onFixShortcut))
            }
        }

        addUpdate(footer, to: menu)
        menu.addItem(.separator())
        menu.addItem(item("Quit Yank", key: "q", action: footer.onQuit))
        return menu
    }

    private static func addDevices(_ panel: HubPrimaryPanel, to menu: NSMenu) {
        let sync = panel.sync
        let status = item(Self.devicesStatus(sync))
        status.attributedTitle = NSAttributedString(string: status.title, attributes: [
            .foregroundColor: NSColor.secondaryLabelColor
        ])
        if sync.isFailed { status.toolTip = SyncCopy.pathHint(for: sync.failureKind) }
        menu.addItem(status)
        if sync.isFailed {
            menu.addItem(item(SyncCopy.tryAgain, action: panel.onSyncNow))
        }
    }

    private static func devicesStatus(_ sync: HubSyncSummary) -> String {
        if sync.isSyncing { return "Devices: syncing" }
        if sync.hasProblem { return "Devices: needs attention" }
        return "Devices: up to date"
    }

    private static func addUpdate(_ footer: HubAppFooter, to menu: NSMenu) {
        let update = footer.updateMenu()
        let isReady = update.action == .relaunch
        let row = item(isReady ? "Update ready – Restart to update" : update.title)
        if let action = update.action {
            MenuAction.bind(to: row) { footer.onUpdateAction(action) }
        }
        if isReady {
            let size = NSSize(width: 5, height: 5)
            row.image = NSImage(size: size, flipped: false) { (rect: NSRect) -> Bool in
                NSColor(AppTheme.amber.color).setFill()
                NSBezierPath(ovalIn: rect).fill()
                return true
            }
        } else if !update.trailing.isEmpty {
            row.title += " · \(update.trailing)"
        }
        row.toolTip = update.detail.isEmpty ? update.accessibilityHint : update.detail
        menu.addItem(row)
    }

    private static func item(_ title: String, key: String = "", action: (@MainActor () -> Void)? = nil) -> NSMenuItem {
        let row = NSMenuItem(title: title, action: nil, keyEquivalent: key)
        row.isEnabled = false
        if let action { MenuAction.bind(to: row, action: action) }
        return row
    }

    private static func item(_ title: String, shortcut: ShortcutCandidate?, action: (@MainActor () -> Void)?) -> NSMenuItem {
        let row = item(title, action: action)
        guard let shortcut, let key = shortcut.menuKeyEquivalent else { return row }
        row.keyEquivalent = key
        let modifiers = shortcut.modifiers
        var mask: NSEvent.ModifierFlags = []
        if modifiers.control { mask.insert(.control) }
        if modifiers.option { mask.insert(.option) }
        if modifiers.shift { mask.insert(.shift) }
        if modifiers.command { mask.insert(.command) }
        row.keyEquivalentModifierMask = mask
        return row
    }
}

@MainActor
private final class MenuAction: NSObject {
    private let action: @MainActor () -> Void

    private init(_ action: @escaping @MainActor () -> Void) {
        self.action = action
    }

    static func bind(to item: NSMenuItem, action: @escaping @MainActor () -> Void) {
        let target = MenuAction(action)
        item.representedObject = target
        item.target = target
        item.action = #selector(run(_:))
        item.isEnabled = true
    }

    @objc private func run(_ sender: NSMenuItem) {
        action()
    }
}
