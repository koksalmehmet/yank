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
            let openYank = item(YankCommandID.openYank.command.menuTitle, shortcut: panel.launcherShortcut, action: nil)
            if let onOpenLauncher = panel.onOpenLauncher {
                MenuAction.bind(to: openYank) { onOpenLauncher(pasteTarget) }
            }
            menu.addItem(openYank)
            menu.addItem(item(YankCommandID.clipboardHistory.command.menuTitle, shortcut: panel.clipboardShortcut) {
                panel.onOpenHistory(pasteTarget)
            })
            if let shelfCount {
                let shelf = YankCommandID.openShelf.command
                menu.addItem(item("\(shelf.menuTitle) (\(shelfCount))", action: shelfCount > 0 ? onOpenShelf : nil))
            }
            menu.addItem(.separator())

            let pause = item(panel.isPaused ? "Resume capture" : "Pause capture", action: panel.onTogglePause)
            let pauseTitle = NSMutableAttributedString(string: pause.title)
            pauseTitle.append(NSAttributedString(string: "    ⌥-click", attributes: [
                .foregroundColor: NSColor.secondaryLabelColor
            ]))
            pause.attributedTitle = pauseTitle
            pause.toolTip = "Option-click the menu bar icon"
            menu.addItem(pause)

            let ignore = item("Ignore next copy", action: panel.onIgnoreNextCopy)
            ignore.state = panel.ignoreNextCopyArmed ? .on : .off
            menu.addItem(ignore)
            menu.addItem(.separator())

            let sequence = item(panel.isPasteSequenceActive ? "Cancel paste sequence" : "Paste sequence…",
                                action: panel.onTogglePasteSequence)
            menu.addItem(sequence)
            if panel.isPasteSequenceActive && panel.canRepeatPasteSequence {
                menu.addItem(item("Repeat previous") { panel.onRepeatPasteSequence(pasteTarget) })
            }

            if panel.sync.isActive {
                menu.addItem(.separator())
                addSync(panel, to: menu)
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

    private static func addSync(_ panel: HubPrimaryPanel, to menu: NSMenu) {
        let sync = panel.sync
        switch sync.status {
        case .syncing:
            menu.addItem(item(sync.clipsReceived.map(SyncCopy.syncingWithCount) ?? SyncCopy.syncingHeadline))
        case .healthy(let lastSynced):
            let synced = item(SyncCopy.syncedText(lastSynced: lastSynced, now: .now), action: panel.onSyncNow)
            synced.attributedTitle = NSAttributedString(string: synced.title, attributes: [
                .foregroundColor: NSColor.secondaryLabelColor
            ])
            synced.toolTip = SyncCopy.syncNow
            menu.addItem(synced)
        case .failed(let message):
            let problem = item(SyncCopy.problemHeadline)
            problem.toolTip = [message, SyncCopy.pathHint(for: sync.failureKind)].compactMap { $0 }.joined(separator: "\n")
            menu.addItem(problem)
        case .localOnly:
            break
        }
        if sync.waitingCount > 0 { menu.addItem(item(SyncCopy.waitingCount(sync.waitingCount))) }
        if sync.offersOpenSettings {
            menu.addItem(item("Open Devices", action: panel.onSyncOpenSettings))
        }
        if sync.isFailed {
            menu.addItem(item(SyncCopy.tryAgain, action: panel.onSyncNow))
        }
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
