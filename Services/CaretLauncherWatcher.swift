// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
import Carbon.HIToolbox
@preconcurrency import ApplicationServices
@preconcurrency import CoreGraphics

@MainActor
struct ClipboardCaretSession {
    let anchor: NSRect?
    let library: LauncherLibrary
    let makeDispatchGuard: () -> PasteController.DispatchGuard
    let accept: (ClipboardPanelRow, Bool, (@MainActor () -> Void)?) -> Void
}

@MainActor
final class CaretLauncherWatcher {
    static let preferenceChanged = Notification.Name("yankCaretLauncherPreferenceChanged")
    private static let textSettleLimit: Duration = .milliseconds(125)
    private static let triggerRetryInterval: Duration = .milliseconds(15)
    private static let focusSettleDelay: Duration = .milliseconds(40)
    private static let permissionCheckInterval: Duration = .milliseconds(250)
    private static let timeoutRetryDelay: Duration = .milliseconds(100)
    private static let focusNotification = kAXFocusedUIElementChangedNotification as CFString
    private static let windowNotification = kAXFocusedWindowChangedNotification as CFString
    private static let shortcutModifiers: CGEventFlags = [.maskCommand, .maskControl]
    private static let eventTypes: [CGEventType] = [
        .keyDown, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown,
        .leftMouseUp, .rightMouseUp, .otherMouseUp, .scrollWheel
    ]

    private enum TapStatus: Equatable {
        case enabled, suspendedByUser, waitingForSecureInputEnd
        case retryTimeout(after: ContinuousClock.Instant)
    }

    private let settings: SettingsManager
    private let permission: AccessibilityPermission
    private let store: ClipboardStore
    private let library: () -> LauncherLibrary
    private let showClipboard: (ClipboardCaretSession, NSRunningApplication) -> Void
    private var observers: [NSObjectProtocol] = []
    private var workspaceObservers: [NSObjectProtocol] = []
    private var keyboardObserver: NSObjectProtocol?
    private var tap: CFMachPort?
    private var tapSource: CFRunLoopSource?
    private var tapStatus = TapStatus.enabled
    private var timeouts = CaretLauncherTimeouts()
    private var disabledForRun = false
    private var keyboard: CaretLauncherKeyboardLayout?
    private var keyboardType = UInt32(LMGetKbdType())
    private var deadKeyPending = false
    private var frontPID: pid_t?
    private var focusObserver: AXObserver?
    private var target: CaretLauncherTarget?
    private var focusConfirmed = false
    private var excludedBundleIDs: Set<String> = []
    private let hud = YankActionHUD()
    private var monitorTask: Task<Void, Never>?
    private var keyboardTask: Task<Void, Never>?
    private var focusTask: Task<Void, Never>?
    private var commitTask: Task<Void, Never>?
    private var presentationTask: Task<Void, Never>?
    private var session = 0
    private var mouseButtons: Set<Int64> = []
    private var shortcutHeld = false
    private var interveningKey = false

    init(settings: SettingsManager, permission: AccessibilityPermission, store: ClipboardStore,
         library: @escaping () -> LauncherLibrary,
         showClipboard: @escaping (ClipboardCaretSession, NSRunningApplication) -> Void) {
        self.settings = settings
        self.permission = permission
        self.store = store
        self.library = library
        self.showClipboard = showClipboard
        let center = NotificationCenter.default
        observers = [(Self.preferenceChanged, settings as AnyObject),
                     (AccessibilityPermission.trustDidChange, permission as AnyObject)].map { name, sender in
            center.addObserver(forName: name, object: sender, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateTap() }
            }
        }
        observers.append(center.addObserver(forName: .yankCaptureSettingsChanged, object: nil, queue: .main) {
            [weak self] _ in MainActor.assumeIsolated { self?.exclusionsChanged() }
        })
        observers.append(center.addObserver(forName: SettingsManager.toolDidChange, object: nil, queue: .main) {
            [weak self] notification in
            guard let id = notification.object as? YankTool.ID else { return }
            MainActor.assumeIsolated {
                if id == .launcher { self?.updateTap() }
            }
        })
        updateTap()
    }

    isolated deinit { stop() }

    func stop() {
        tearDownTap()
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
    }

    private func updateTap() {
        guard settings.isToolEnabled(.launcher), settings.caretLauncherEnabled, permission.isTrusted, !disabledForRun else {
            tearDownTap()
            return
        }
        guard tap == nil, CGPreflightPostEventAccess() else { return }
        loadExclusions()
        keyboard = CaretLauncherKeyboardLayout(keyboardType: keyboardType)
        let mask = Self.eventTypes.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: mask, callback: { _, type, event, context in
                guard let context else { return Unmanaged.passUnretained(event) }
                let watcher = Unmanaged<CaretLauncherWatcher>.fromOpaque(context).takeUnretainedValue()
                let consumed = MainActor.assumeIsolated { watcher.handle(type, event: event) }
                return consumed ? nil : Unmanaged.passUnretained(event)
            }, userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            Log.hotkey.error("Could not start the caret launcher event tap")
            return
        }
        CGEvent.tapEnable(tap: tap, enable: false)
        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            CFMachPortInvalidate(tap)
            Log.hotkey.error("Could not create the caret launcher run loop source")
            return
        }
        self.tap = tap
        tapSource = source
        let workspace = NSWorkspace.shared.notificationCenter
        workspaceObservers = [NSWorkspace.didActivateApplicationNotification, NSWorkspace.didDeactivateApplicationNotification]
            .map { name in
                workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.invalidateFocus() }
                }
            }
        keyboardObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String), object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateKeyboard() }
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        monitorTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                self?.monitor()
                do { try await Task.sleep(for: Self.permissionCheckInterval) } catch { return }
            }
        }
    }

    private func tearDownTap() {
        if let tap { CFMachPortInvalidate(tap) }
        tap = nil
        endSession()
        hud.dismiss()
        monitorTask?.cancel()
        monitorTask = nil
        keyboardTask?.cancel()
        keyboardTask = nil
        presentationTask?.cancel()
        presentationTask = nil
        focusTask?.cancel()
        focusTask = nil
        focusConfirmed = false
        stopObservingFocus()
        keyboard = nil
        mouseButtons.removeAll()
        shortcutHeld = false
        if let tapSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), tapSource, .commonModes) }
        tapSource = nil
        tapStatus = .enabled
        for observer in workspaceObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        workspaceObservers.removeAll()
        if let keyboardObserver { DistributedNotificationCenter.default().removeObserver(keyboardObserver) }
        keyboardObserver = nil
    }

    private func monitor() {
        permission.refresh()
        guard let tap else { return }
        if disabledForRun {
            disableAfterTimeouts()
            return
        }
        let secureInput = IsSecureEventInputEnabled()
        if secureInput {
            if tapStatus == .suspendedByUser { tapStatus = .waitingForSecureInputEnd }
            if focusConfirmed { invalidateFocus() }
            return
        }
        switch tapStatus {
        case .suspendedByUser:
            return
        case .waitingForSecureInputEnd:
            tapStatus = .enabled
            CGEvent.tapEnable(tap: tap, enable: true)
        case let .retryTimeout(deadline):
            guard ContinuousClock.now >= deadline else { return }
            tapStatus = .enabled
            CGEvent.tapEnable(tap: tap, enable: true)
        case .enabled:
            break
        }
        let shortcutReleased = shortcutHeld && Self.activeShortcutModifiers.isEmpty
        let mouseReleased = !mouseButtons.isEmpty && NSEvent.pressedMouseButtons == 0
        if shortcutReleased || mouseReleased {
            if shortcutReleased { shortcutHeld = false }
            if mouseReleased { mouseButtons.removeAll() }
            invalidateFocus(after: Self.focusSettleDelay)
            return
        }
        if focusTask == nil, !focusConfirmed || eligiblePID() != frontPID {
            if focusConfirmed { endSession() }
            refreshFocus()
        }
    }

    private func exclusionsChanged() {
        guard tap != nil, excludedBundleIDs != settings.excludedBundleIDs else { return }
        invalidateFocus()
        loadExclusions()
    }

    private func loadExclusions() {
        guard excludedBundleIDs != settings.excludedBundleIDs else { return }
        excludedBundleIDs = settings.excludedBundleIDs
    }

    private func updateKeyboard() {
        guard tap != nil else { return }
        invalidateFocus()
        keyboard = CaretLauncherKeyboardLayout(keyboardType: keyboardType)
    }

    private func eligiblePID() -> pid_t? {
        guard settings.isToolEnabled(.launcher), settings.caretLauncherEnabled, permission.isTrusted, tapStatus == .enabled,
              !IsSecureEventInputEnabled(), keyboard != nil, NSApp.keyWindow == nil,
              mouseButtons.isEmpty, !shortcutHeld,
              Self.activeShortcutModifiers.isEmpty,
              let app = NSWorkspace.shared.frontmostApplication, let bundleID = app.bundleIdentifier,
              app.processIdentifier != NSRunningApplication.current.processIdentifier,
              !excludedBundleIDs.contains(bundleID) else { return nil }
        return app.processIdentifier
    }

    private static var activeShortcutModifiers: CGEventFlags {
        CGEventSource.flagsState(.combinedSessionState).intersection(shortcutModifiers)
    }

    private func invalidateFocus(after delay: Duration = .zero) {
        focusConfirmed = false
        endSession()
        focusTask?.cancel()
        focusTask = nil
        guard tap != nil, mouseButtons.isEmpty, !shortcutHeld else { return }
        focusTask = Task { @MainActor [weak self] in
            if delay > .zero {
                do { try await Task.sleep(for: delay) } catch { return }
            }
            guard let self, !Task.isCancelled else { return }
            self.focusTask = nil
            self.refreshFocus()
        }
    }

    private func refreshFocus() {
        focusConfirmed = false
        guard let pid = eligiblePID() else {
            stopObservingFocus()
            return
        }
        if frontPID != pid {
            stopObservingFocus()
            observeFocus(in: pid)
        }
        guard focusObserver != nil, let field = CaretLauncherTarget.systemFocus(),
              let focused = CaretLauncherTarget(pid: pid, field: field) else {
            endSession()
            stopObservingField()
            return
        }
        if let target, CFEqual(target.field, focused.field) {
            focusConfirmed = focused.permitsText
            return
        }
        endSession()
        stopObservingField()
        target = focused
        focusConfirmed = focused.permitsText
    }

    private func observeFocus(in pid: pid_t) {
        guard let application = CaretLauncherTarget.application(pid: pid) else { return }
        var observer: AXObserver?
        guard AXObserverCreate(pid, { _, _, name, context in
            guard let context else { return }
            let watcher = Unmanaged<CaretLauncherWatcher>.fromOpaque(context).takeUnretainedValue()
            MainActor.assumeIsolated {
                watcher.accessibilityChanged(notification: name)
            }
        }, &observer) == .success, let observer else { return }
        let context = Unmanaged.passUnretained(self).toOpaque()
        guard AXObserverAddNotification(observer, application, Self.focusNotification, context) == .success else { return }
        let windowRegistration = AXObserverAddNotification(observer, application, Self.windowNotification, context)
        if windowRegistration != .success {
            Log.hotkey.error("Could not observe caret launcher window changes: \(windowRegistration.rawValue)")
        }
        focusObserver = observer
        frontPID = pid
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
    }

    private func stopObservingField() {
        target = nil
    }

    private func stopObservingFocus() {
        if let focusObserver {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(focusObserver), .commonModes)
        }
        target = nil
        focusObserver = nil
        frontPID = nil
    }

    private func accessibilityChanged(notification: CFString) {
        if CFEqual(notification, Self.focusNotification) || CFEqual(notification, Self.windowNotification) {
            invalidateFocus()
        }
    }

    private func handle(_ type: CGEventType, event: CGEvent) -> Bool {
        switch type {
        case .tapDisabledByTimeout:
            endSession()
            focusConfirmed = false
            shortcutHeld = false
            mouseButtons.removeAll()
            tapStatus = .retryTimeout(after: .now + Self.timeoutRetryDelay)
            if !timeouts.shouldRetry(at: .now) { disabledForRun = true }
            return false
        case .tapDisabledByUserInput:
            tapStatus = IsSecureEventInputEnabled() ? .waitingForSecureInputEnd : .suspendedByUser
            focusConfirmed = false
            shortcutHeld = false
            mouseButtons.removeAll()
            endSession()
            return false
        case .flagsChanged:
            let held = !event.flags.intersection(Self.shortcutModifiers).isEmpty
            if shortcutHeld != held {
                shortcutHeld = held
                if commitTask == nil { invalidateFocus(after: Self.focusSettleDelay) }
            }
            return false
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            mouseButtons.insert(event.getIntegerValueField(.mouseEventButtonNumber))
            invalidateFocus()
            return false
        case .leftMouseUp, .rightMouseUp, .otherMouseUp:
            mouseButtons.remove(event.getIntegerValueField(.mouseEventButtonNumber))
            invalidateFocus(after: Self.focusSettleDelay)
            return false
        case .scrollWheel:
            invalidateFocus(after: Self.focusSettleDelay)
            return false
        case .keyDown:
            break
        default:
            return false
        }
        let flags = event.flags
        if !flags.intersection(Self.shortcutModifiers).isEmpty {
            invalidateFocus(after: Self.focusSettleDelay)
            return false
        }
        guard !disabledForRun, tapStatus == .enabled, focusConfirmed, NSApp.keyWindow == nil,
              !IsSecureEventInputEnabled(), let keyboard, let target else { return false }
        let eventPID = event.getIntegerValueField(.eventTargetUnixProcessID)
        guard eventPID == 0 || eventPID == frontPID.map(Int64.init) else {
            invalidateFocus()
            return false
        }
        if commitTask != nil {
            interveningKey = true
            return false
        }
        let keyboardType = UInt32(clamping: event.getIntegerValueField(.keyboardEventKeyboardType))
        if keyboardType != 0, self.keyboardType != keyboardType {
            self.keyboardType = keyboardType
            queueKeyboardUpdate()
            return false
        }

        let code = Int(event.getIntegerValueField(.keyboardEventKeycode))
        let translated = keyboard.key(code: code, flags: flags)
        let canMoveFocus = Self.canMoveFocus(code: code, flags: flags, translated: translated)
        let composing = deadKeyPending
        deadKeyPending = false
        if case .dead = translated {
            endSession()
            deadKeyPending = true
            return false
        }
        if canMoveFocus { invalidateFocus(after: Self.focusSettleDelay) }
        if case let .text(text) = translated, text == String(CaretLauncherInput.trigger),
           !composing, event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
            queuePresentation(for: target)
        } else if presentationTask != nil {
            endSession()
        }
        return false
    }

    private func disableAfterTimeouts() {
        tearDownTap()
        Log.hotkey.error("Stopped the caret launcher after repeated event tap timeouts")
        showNotice("Caret launcher paused until Yank restarts.")
    }

    private func queueKeyboardUpdate() {
        focusConfirmed = false
        endSession()
        guard keyboardTask == nil else { return }
        keyboardTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled else { return }
            self.keyboardTask = nil
            self.updateKeyboard()
        }
    }

    private func endSession() {
        commitTask?.cancel()
        commitTask = nil
        presentationTask?.cancel()
        presentationTask = nil
        interveningKey = false
        deadKeyPending = false
        session &+= 1
    }

    private func queuePresentation(for target: CaretLauncherTarget) {
        presentationTask?.cancel()
        presentationTask = Task { @MainActor [weak self] in
            let deadline = ContinuousClock.now + Self.textSettleLimit
            let trigger = String(CaretLauncherInput.trigger)
            while !Task.isCancelled {
                guard let self else { return }
                guard isCurrent(target) else {
                    presentationTask = nil
                    return
                }
                if let range = target.verifiedRange(for: trigger, startingAt: nil),
                   let application = NSWorkspace.shared.frontmostApplication {
                    presentationTask = nil
                    guard target.permitsTrigger(at: range.location) else { return }
                    present(target, trigger: trigger, range: range, application: application)
                    return
                }
                if ContinuousClock.now >= deadline {
                    presentationTask = nil
                    return
                }
                do { try await Task.sleep(for: Self.triggerRetryInterval) }
                catch is CancellationError { return }
                catch {
                    Log.hotkey.error("Could not wait for the caret trigger: \(error.localizedDescription)")
                    presentationTask = nil
                    return
                }
            }
        }
    }

    private func present(_ target: CaretLauncherTarget, trigger: String, range: NSRange,
                         application: NSRunningApplication) {
        let makeDispatchGuard: () -> PasteController.DispatchGuard = { [weak self] in
            let inputCounts = PasteController.caretInputCounts()
            return { [weak self] (run: (CGKeyCode?) -> Bool) -> Bool in
                guard let self, isPasteTarget(target), let pasteKey = keyboard?.pasteKey,
                      PasteController.caretInputCounts() == inputCounts,
                      target.verifiedRange(for: trigger, startingAt: range.location) == range,
                      target.permitsTrigger(at: range.location),
                      target.select(range) else {
                    self?.showNotice("The insertion point changed.")
                    return false
                }
                if target.hasSelection(range, containing: trigger), run(pasteKey) { return true }
                if isPasteTarget(target), target.hasSelection(range, containing: trigger),
                   !target.select(NSRange(location: NSMaxRange(range), length: 0)) {
                    Log.paste.error("Could not restore the insertion point after a failed paste.")
                }
                showNotice("Could not paste at the insertion point.")
                return false
            }
        }
        let accept: (ClipboardPanelRow, Bool, (@MainActor () -> Void)?) -> Void = { [weak self] row, copy, onCopied in
            self?.scheduleAcceptance(row, action: copy ? .copy : .paste, target: target,
                                     start: range.location, typed: trigger, onCopied: onCopied)
        }
        showClipboard(.init(anchor: target.anchor(for: range), library: library(), makeDispatchGuard: makeDispatchGuard, accept: accept),
                      application)
    }

    private func isCurrent(_ target: CaretLauncherTarget) -> Bool {
        focusConfirmed && eligiblePID() == target.pid && isPasteTarget(target)
    }

    private func isPasteTarget(_ target: CaretLauncherTarget) -> Bool {
        guard settings.isToolEnabled(.launcher), settings.caretLauncherEnabled, permission.isTrusted,
              tapStatus == .enabled, !IsSecureEventInputEnabled(), keyboard?.isCurrent == true,
              let app = NSWorkspace.shared.frontmostApplication, let bundleID = app.bundleIdentifier,
              app.processIdentifier == target.pid, !settings.excludedBundleIDs.contains(bundleID) else { return false }
        return target.isEligibleFocus
    }

    private func scheduleAcceptance(
        _ payload: ClipboardPanelRow, action: LauncherCommand.Action, target: CaretLauncherTarget, start: Int,
        typed: String, onCopied: (@MainActor () -> Void)?
    ) {
        endSession()
        let session = self.session
        let inputCounts = PasteController.caretInputCounts()
        commitTask = Task(priority: .userInitiated) { @MainActor [weak self] in
            guard let self, self.session == session else { return }
            defer { if self.session == session { self.commitTask = nil } }
            await self.accept(payload, action: action, target: target, start: start, typed: typed,
                              session: session, inputCounts: inputCounts, onCopied: onCopied)
        }
    }

    private func accept(
        _ payload: ClipboardPanelRow, action: LauncherCommand.Action, target: CaretLauncherTarget,
        start: Int, typed: String, session: Int, inputCounts: [UInt32], onCopied: (@MainActor () -> Void)?
    ) async {
        func inputIsUnchanged() -> Bool {
            !Task.isCancelled && self.session == session && !interveningKey && PasteController.caretInputCounts() == inputCounts
        }
        guard inputIsUnchanged() else { return }
        let pasteboard = NSPasteboard.general
        let intent = PasteController.deferredWriteCoordinator.begin(for: pasteboard)
        guard let expansion = await expand(payload), !expansion.text.isEmpty, inputIsUnchanged(),
              isPasteTarget(target), let range = target.verifiedRange(for: typed, startingAt: start),
              target.permitsTrigger(at: start) else { return }
        if action == .copy {
            guard PasteController.deferredWriteCoordinator.claim(intent, for: pasteboard) else { return }
            if PasteController.copyTextToClipboard(expansion.text, pasteboard: pasteboard) != nil {
                onCopied?()
            } else {
                Log.paste.error("Could not copy the caret launcher result")
                showNotice("Could not copy the result.")
            }
            return
        }
        let caretAfterInsertion = NSRange(location: range.location + expansion.text.utf16.count, length: 0)
        guard CGPreflightPostEventAccess(), let pasteKey = keyboard?.pasteKey,
              let dispatch = PasteController.preparePaste(
                caretOffset: expansion.caretOffset, targetPID: target.pid, pasteKey: pasteKey,
                canMoveCaret: { [weak self] in
                    self?.isPasteTarget(target) == true && target.hasSelection(caretAfterInsertion)
                }
              ) else {
            Log.paste.error("Could not prepare the caret launcher paste")
            return
        }
        guard let write = PasteController.prepareTemporaryTextWrite(expansion.text, to: pasteboard) else {
            Log.paste.error("Could not preserve the clipboard for the caret launcher paste")
            showNotice("Could not preserve the clipboard.")
            return
        }
        let originalCaret = NSRange(location: NSMaxRange(range), length: 0)
        var selected = false
        var dispatched = false
        defer {
            if selected, !dispatched, isPasteTarget(target), target.hasSelection(range, containing: typed) {
                if !target.select(originalCaret) || !target.hasSelection(originalCaret) {
                    Log.paste.error("Could not restore the caret after refusing the launcher paste")
                }
            }
        }
        guard isPasteTarget(target), target.hasSelection(originalCaret), inputIsUnchanged(),
              PasteController.deferredWriteCoordinator.claim(intent, for: pasteboard),
              target.select(range) else { return }
        selected = true
        guard target.hasSelection(range, containing: typed), inputIsUnchanged() else { return }
        guard let receipt = write() else {
            Log.paste.error("Could not write the caret launcher result")
            showNotice("Could not paste the result.")
            return
        }
        dispatched = dispatch {
            self.isPasteTarget(target) && target.hasSelection(range) && inputIsUnchanged() && receipt.isCurrent(on: pasteboard)
        }
        guard dispatched else {
            PasteController.restoreTemporaryText(receipt, on: pasteboard)
            return
        }
        onCopied?()
    }

    private func expand(_ payload: ClipboardPanelRow) async -> LauncherSnippetTemplate.Expansion? {
        switch payload {
        case let .snippet(snippet):
            return await LauncherManagedAction.expand(snippet, store: store, settings: settings)
        case .clip:
            return nil
        case let .value(value):
            return .init(text: value.title, caretOffset: 0)
        }
    }

    private func showNotice(_ message: String) {
        let pointer = NSEvent.mouseLocation
        hud.show(.init(message: message), on: NSScreen.screens.first { $0.frame.contains(pointer) })
    }

    private static func canMoveFocus(
        code: Int, flags: CGEventFlags, translated: CaretLauncherKeyboardLayout.Key
    ) -> Bool {
        if flags.intersection([.maskShift, .maskAlternate]).isEmpty {
            switch code {
            case kVK_UpArrow, kVK_DownArrow, kVK_RightArrow, kVK_Return, kVK_ANSI_KeypadEnter, kVK_Tab, kVK_Escape:
                return true
            case kVK_Delete:
                return false
            default:
                break
            }
        }
        if case .text = translated { return false }
        return true
    }
}

@MainActor
private struct CaretLauncherKeyboardLayout {
    private static let virtualKeyCount = 128
    private static let maximumTranslationLength = 255
    nonisolated private static let carbonModifierShift = 8
    private static let modifiers: [(event: CGEventFlags, carbon: Int)] = [
        (.maskShift, shiftKey), (.maskAlternate, optionKey), (.maskAlphaShift, alphaLock)
    ]
    private static let modifierMask = modifiers.reduce(into: CGEventFlags()) { $0.insert($1.event) }

    enum Key {
        case text(String), dead, other
    }

    private let keys: [UInt64: [Key]]
    private let sourceID: CFTypeRef
    let pasteKey: CGKeyCode?

    init?(keyboardType: UInt32) {
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              let sourceType = Self.property(kTISPropertyInputSourceType, of: source),
              CFGetTypeID(sourceType) == CFStringGetTypeID(), CFEqual(sourceType, kTISTypeKeyboardLayout),
              let sourceID = Self.property(kTISPropertyInputSourceID, of: source),
              CFGetTypeID(sourceID) == CFStringGetTypeID(),
              let data = Self.property(kTISPropertyUnicodeKeyLayoutData, of: source),
              CFGetTypeID(data) == CFDataGetTypeID() else { return nil }
        let layoutData = data as! CFData
        guard CFDataGetLength(layoutData) >= MemoryLayout<UCKeyboardLayout>.size,
              let layout = CFDataGetBytePtr(layoutData),
              UInt(bitPattern: layout).isMultiple(of: UInt(MemoryLayout<UCKeyboardLayout>.alignment)) else { return nil }
        defer { withExtendedLifetime(layoutData) {} }
        let modifierSets = Self.modifiers.reduce([(CGEventFlags(), 0)]) { sets, modifier in
            sets + sets.map { ($0.0.union(modifier.event), $0.1 | modifier.carbon) }
        }
        self.sourceID = sourceID
        (keys, pasteKey) = layout.withMemoryRebound(to: UCKeyboardLayout.self, capacity: 1) { pointer in
            var characters = [UniChar](repeating: 0, count: Self.maximumTranslationLength)
            var translationError: OSStatus?
            func translate(_ code: Int, modifiers: Int) -> Key {
                var deadState: UInt32 = 0
                var length = 0
                let status = UCKeyTranslate(pointer, UInt16(code), UInt16(kUCKeyActionDown),
                    UInt32(modifiers >> Self.carbonModifierShift), keyboardType, 0, &deadState,
                    characters.count, &length, &characters)
                guard status == noErr else {
                    translationError = status
                    return .other
                }
                if deadState != 0 { return .dead }
                let text = String(decoding: characters.prefix(length), as: UTF16.self)
                guard !text.isEmpty, !text.unicodeScalars.contains(where: {
                    CharacterSet.controlCharacters.contains($0) || $0.properties.generalCategory == .privateUse
                }) else { return .other }
                return .text(text)
            }
            let codes = 0..<Self.virtualKeyCount
            var keys: [UInt64: [Key]] = [:]
            for (flags, carbonFlags) in modifierSets {
                keys[flags.rawValue] = codes.map { translate($0, modifiers: carbonFlags) }
            }
            let pasteKey = ([Int(kVK_ANSI_V)] + codes).first { code in
                if case let .text(text) = translate(code, modifiers: cmdKey) { return text.lowercased() == "v" }
                return false
            }.map { CGKeyCode($0) }
            if let translationError { Log.hotkey.error("Could not translate a caret launcher key: \(translationError)") }
            return (keys, pasteKey)
        }
    }

    var isCurrent: Bool {
        guard let current = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              let currentID = Self.property(kTISPropertyInputSourceID, of: current) else { return false }
        return CFEqual(sourceID, currentID)
    }

    private static func property(_ name: CFString, of source: TISInputSource) -> CFTypeRef? {
        TISGetInputSourceProperty(source, name).map { Unmanaged<CFTypeRef>.fromOpaque($0).takeUnretainedValue() }
    }

    func key(code: Int, flags: CGEventFlags) -> Key {
        guard (0..<Self.virtualKeyCount).contains(code) else { return .other }
        return keys[flags.intersection(Self.modifierMask).rawValue]?[code] ?? .other
    }
}
