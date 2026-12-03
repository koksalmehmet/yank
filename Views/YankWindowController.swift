// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
import Carbon.HIToolbox
import SwiftUI

@MainActor
final class YankWindowController: NSWindowController, NSWindowDelegate {
    private static let setupSize = NSSize(width: 520, height: 392)
    private static let settingsSize = NSSize(width: 740, height: 480)

    private let model: YankWindowModel
    private let sync: YankSyncState
    private let keycapFeedback = KeycapFeedback()
    private let onFirstRunFinished: () -> Void
    private var menuItems: [NSMenuItem] = []
    private weak var practiceLauncher: LauncherWindowController?

    init(model: YankWindowModel, onFirstRunFinished: @escaping () -> Void) {
        self.model = model
        sync = YankSyncState(manager: model.settings, appStatus: model.status, store: model.store)
        self.onFirstRunFinished = onFirstRunFinished
        super.init(window: nil)
    }

    required init?(coder: NSCoder) { nil }

    func open(_ place: YankSettingsPlace = .general, setting: String? = nil, previewFirstRun: Bool = false) {
        YankActionHUD.dismissActive()
        PasteController.cancelPendingPaste()
        if previewFirstRun {
            model.openSetup(.fresh, preview: true)
        } else if !DebugSyncSettings.usesFixture, let setup = model.settings.pendingYankSetup {
            model.openSetup(setup)
        }

        let size = model.setup == nil ? Self.settingsSize : Self.setupSize
        if window == nil { createWindow(size: size) }
        guard let window else { return }
        if model.setup == nil, sync.sheetTitle == nil {
            model.cancelRecording()
            model.settingsNavigation.show(place, setting: setting)
        } else if model.setup == nil {
            model.settingsNavigation.show(.sync)
        }
        model.permissions.refresh()
        if window.contentViewController == nil {
            let host = NSHostingController(rootView: YankWindowRoot(model: model, sync: sync) { [weak window] in
                window?.performClose(nil)
            }.environment(\.keycapFeedback, keycapFeedback))
            host.sizingOptions = []
            window.contentViewController = host
        }
        if window.frame.size != size {
            window.setFrame(NSRect(origin: window.frame.origin, size: size), display: false)
            window.center()
        }
        installMenuItems()
        NSApp.setActivationPolicy(.regular)
        window.collectionBehavior.insert(.moveToActiveSpace)
        if NSApp.isHidden { NSApp.unhide(nil) }
        if window.isMiniaturized { window.deminiaturize(nil) }
        (window.attachedSheet ?? window).makeKeyAndOrderFront(nil)
        NSApp.activate()
        DispatchQueue.main.async { [weak window] in
            guard let window else { return }
            defer { window.collectionBehavior.remove(.moveToActiveSpace) }
            guard window.isVisible, NSApp.isActive else { return }
            (window.attachedSheet ?? window).makeKeyAndOrderFront(nil)
        }
    }

    func openJoinLibrary(link: String) {
        open(.sync)
        guard model.setup == nil else { return }
        sync.pendingJoinLibraryLink = link
        if case .active = sync.controller?.accountStatus {
            sync.showJoinLibrary = true
        }
    }

    func recordRegisteredShortcut(_ candidate: ShortcutCandidate) -> Bool {
        if window?.isVisible == true { keycapFeedback.press(Set(candidate.keycaps)) }
        guard window?.isKeyWindow == true || window?.attachedSheet?.isKeyWindow == true else { return false }
        if model.recordRegisteredShortcut(candidate) { return true }
        guard window?.isKeyWindow == true, model.setup == nil,
              candidate.modifiers == HotkeyModifiers(command: true),
              candidate.keyCode == UInt16(kVK_ANSI_F) else { return false }
        find()
        return true
    }

    func launcherDidPresent(_ launcher: LauncherWindowController) {
        guard model.isPracticing else { return }
        let pulse = model.finishPractice()
        practiceLauncher = launcher
        close()
        if pulse { onFirstRunFinished() }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sender.attachedSheet == nil && (model.setup != nil || sync.sheetTitle == nil)
    }

    func windowWillClose(_ notification: Notification) {
        AppLockController.shared.lockIfImmediate()
        model.resetForClose()
        window?.contentViewController = nil
        sync.closeWindow()
        window?.collectionBehavior.remove(.moveToActiveSpace)
        NSApp.windowsMenu = nil
        for item in menuItems { item.menu?.removeItem(item) }
        menuItems.removeAll()
        let launcher = practiceLauncher
        practiceLauncher = nil
        DispatchQueue.main.async { [weak self, weak launcher] in
            guard self?.window?.isVisible != true, NSApp.activationPolicy() == .regular else { return }
            if let launcher { launcher.switchToAccessoryAfterPractice() }
            else if !NSApp.setActivationPolicy(.accessory) {
                Log.app.warning("Could not restore Yank’s menu bar activation policy.")
            }
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        model.cancelRecording()
    }

    private func createWindow(size: NSSize) {
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        window.title = "Yank"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isOpaque = false
        window.backgroundColor = .clear
        window.collectionBehavior = [.fullScreenAuxiliary]
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        window.delegate = self
        window.setFrame(NSRect(origin: .zero, size: size), display: false)
        window.center()
        self.window = window
    }

    @objc private func find() {
        guard window?.isKeyWindow == true, model.setup == nil, sync.sheetTitle == nil, model.recording == nil else { return }
        model.settingsNavigation.find()
    }

    @objc private func checkForUpdates() {
        UpdateService.shared.checkForUpdates(silent: false)
        open(.about, setting: LauncherSetting.updates.rawValue)
    }

    private func installMenuItems() {
        guard menuItems.isEmpty, let main = NSApp.mainMenu,
              let app = main.item(at: 0)?.submenu, let edit = main.item(at: 1)?.submenu else { return }
        let updates = NSMenuItem(title: "Check for Updates…", action: #selector(checkForUpdates), keyEquivalent: "")
        let find = NSMenuItem(title: "Find", action: #selector(find), keyEquivalent: "f")
        for item in [updates, find] { item.target = self }
        app.insertItem(updates, at: 1)
        let separator = NSMenuItem.separator()
        edit.addItem(separator)
        edit.addItem(find)
        let window = NSMenu(title: "Window")
        window.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        window.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        let windowItem = NSMenuItem(title: window.title, action: nil, keyEquivalent: "")
        main.addItem(windowItem)
        windowItem.submenu = window
        NSApp.windowsMenu = window
        menuItems = [updates, separator, find, windowItem]
    }
}

private struct YankWindowRoot: View {
    let model: YankWindowModel
    let sync: YankSyncState
    let close: () -> Void

    var body: some View {
        Group {
            if model.setup != nil {
                YankSetupView(model: model)
            } else {
                YankSettingsView(model: model, sync: sync)
            }
        }
        .ignoresSafeArea(.container)
        .tint(AppTheme.active.color)
        .background {
            KeyRecorder(
                isRecording: model.recording != nil,
                onRecord: { (keyCode: UInt16, modifiers: HotkeyModifiers) in
                    model.record(ShortcutCandidate(keyCode: keyCode, modifiers: modifiers))
                },
                onConflict: model.recordingConflict,
                onCancel: model.stopRecording,
                onModifiers: model.updateModifiers
            )
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
        }
        .onExitCommand {
            if !model.settingsNavigation.query.isEmpty, model.setup == nil {
                model.settingsNavigation.query = ""
            } else {
                close()
            }
        }
        .sheet(item: Binding(
            get: { model.launcher.toolLibrary.downloadApproval.pending },
            set: { if $0 == nil { model.launcher.toolLibrary.downloadApproval.deny() } }
        )) { request in
            YankToolDownloadSheet(request: request, onAllow: { model.launcher.toolLibrary.downloadApproval.allow() },
                                  onDeny: { model.launcher.toolLibrary.downloadApproval.deny() })
        }
        .sheet(item: Binding(
            get: { model.launcher.toolLibrary.review.pending },
            set: { if $0 == nil { model.launcher.toolLibrary.review.deny() } }
        )) { request in
            YankToolReviewSheet(request: request, onAllow: { model.launcher.toolLibrary.review.allow() },
                                onDeny: { model.launcher.toolLibrary.review.deny() })
        }
        .onChange(of: sync.sheetTitle) { _, title in
            if title != nil && model.setup == nil && model.settingsNavigation.place != .sync {
                model.settingsNavigation.show(.sync)
            }
        }
        .task {
            while !Task.isCancelled {
                model.refresh()
                do { try await Task.sleep(for: .seconds(1)) }
                catch { return }
            }
        }
    }
}
