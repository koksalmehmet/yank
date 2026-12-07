// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
import Carbon.HIToolbox
@preconcurrency import ApplicationServices
@preconcurrency import CoreGraphics

@MainActor
final class CaretLauncherWatcher {
    static let preferenceChanged = Notification.Name("yankCaretLauncherPreferenceChanged")
    private static let textSettleLimit: Duration = .milliseconds(125)
    private static let textRetryInterval: Duration = .milliseconds(15)
    private static let longestKeyword = 40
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
    private var typed: String?
    private var session = 0
    private var mouseButtons: Set<Int64> = []
    private var shortcutHeld = false
    private var interveningKey = false

    init(settings: SettingsManager, permission: AccessibilityPermission, store: ClipboardStore,
         library: @escaping () -> LauncherLibrary) {
        self.settings = settings
        self.permission = permission
        self.store = store
        self.library = library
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
        track(translated, code: code, target: target, composing: composing,
              isRepeat: event.getIntegerValueField(.keyboardEventAutorepeat) != 0)
        return false
    }

    /// Follows what is typed after the trigger. A keyword that matches a text Saved item is pasted over the typed
    /// letters as soon as nothing longer could still match. When a longer keyword starts with it, the match waits
    /// for a space, tab, return or punctuation mark, and that mark stays after the pasted text.
    private func track(
        _ key: CaretLauncherKeyboardLayout.Key, code: Int, target: CaretLauncherTarget, composing: Bool, isRepeat: Bool
    ) {
        if case let .text(text) = key, text == String(CaretLauncherInput.trigger) {
            typed = composing || isRepeat ? nil : text
            return
        }
        guard let current = typed else { return }
        if code == kVK_Delete, current.count > 1 {
            typed = String(current.dropLast())
            return
        }
        let character: String? = if case let .text(text) = key, !text.contains(where: \.isWhitespace) { text } else { nil }
        let saved = library()
        if let character, current.count < Self.longestKeyword {
            let next = current + character
            if saved.hasKeyword(startingWith: next) {
                typed = next
                if let item = saved.expandableSavedItem(typed: next) {
                    scheduleAcceptance(item, target: target, typed: next, delimiter: "")
                }
                return
            }
        }
        if let delimiter = Self.delimiter(key, code: code), let item = saved.savedItem(spelled: current) {
            scheduleAcceptance(item, target: target, typed: current, delimiter: delimiter)
            return
        }
        guard let character, current.count < Self.longestKeyword else {
            endSession()
            return
        }
        typed = current + character
    }

    /// The text a key leaves in the field when it ends a keyword: a space, tab, return or punctuation mark.
    private static func delimiter(_ key: CaretLauncherKeyboardLayout.Key, code: Int) -> String? {
        switch code {
        case kVK_Return, kVK_ANSI_KeypadEnter: return "\n"
        case kVK_Tab: return "\t"
        default: break
        }
        guard case let .text(text) = key, text.count == 1 else { return nil }
        let isSpace = text == " "
        let isPunctuation = text.unicodeScalars.allSatisfy { CharacterSet.punctuationCharacters.contains($0) }
        return isSpace || isPunctuation ? text : nil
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
        typed = nil
        interveningKey = false
        deadKeyPending = false
        session &+= 1
    }

    private func isPasteTarget(_ target: CaretLauncherTarget) -> Bool {
        guard settings.isToolEnabled(.launcher), settings.caretLauncherEnabled, permission.isTrusted,
              tapStatus == .enabled, !IsSecureEventInputEnabled(), keyboard?.isCurrent == true,
              let app = NSWorkspace.shared.frontmostApplication, let bundleID = app.bundleIdentifier,
              app.processIdentifier == target.pid, !settings.excludedBundleIDs.contains(bundleID) else { return false }
        return target.isEligibleFocus
    }

    private func scheduleAcceptance(_ item: SavedItem, target: CaretLauncherTarget, typed: String, delimiter: String) {
        endSession()
        let session = self.session
        let inputCounts = PasteController.caretInputCounts()
        commitTask = Task(priority: .userInitiated) { @MainActor [weak self] in
            guard let self, self.session == session else { return }
            defer { if self.session == session { self.commitTask = nil } }
            await self.accept(item, target: target, typed: typed, delimiter: delimiter, session: session,
                              inputCounts: inputCounts)
        }
    }

    private func settledRange(of typed: String, in target: CaretLauncherTarget) async -> NSRange? {
        let deadline = ContinuousClock.now + Self.textSettleLimit
        while !Task.isCancelled {
            if let range = target.verifiedRange(for: typed, startingAt: nil) { return range }
            guard ContinuousClock.now < deadline else { return nil }
            do { try await Task.sleep(for: Self.textRetryInterval) } catch { return nil }
        }
        return nil
    }

    private func accept(
        _ item: SavedItem, target: CaretLauncherTarget, typed typedKeyword: String, delimiter: String, session: Int,
        inputCounts: [UInt32]
    ) async {
        let typed = typedKeyword + delimiter
        func inputIsUnchanged() -> Bool {
            !Task.isCancelled && self.session == session && !interveningKey && PasteController.caretInputCounts() == inputCounts
        }
        guard inputIsUnchanged() else { return }
        let pasteboard = NSPasteboard.general
        let intent = PasteController.deferredWriteCoordinator.begin(for: pasteboard)
        let context = SavedTextContext(
            selection: "", app: NSRunningApplication(processIdentifier: target.pid)?.localizedName ?? ""
        )
        guard let expansion = await LauncherManagedAction.expand(
                item.content, context: context, store: store, settings: settings
              ),
              !expansion.text.isEmpty, inputIsUnchanged(), isPasteTarget(target),
              let range = await settledRange(of: typed, in: target), inputIsUnchanged(),
              target.permitsTrigger(at: range.location) else { return }
        let pasted = expansion.text + delimiter
        let caretOffset = expansion.caretOffset > 0 ? expansion.caretOffset + delimiter.utf16.count : 0
        let caretAfterInsertion = NSRange(location: range.location + pasted.utf16.count, length: 0)
        guard CGPreflightPostEventAccess(), let pasteKey = keyboard?.pasteKey,
              let dispatch = PasteController.preparePaste(
                caretOffset: caretOffset, targetPID: target.pid, pasteKey: pasteKey,
                canMoveCaret: { [weak self] in
                    self?.isPasteTarget(target) == true && target.hasSelection(caretAfterInsertion)
                }
              ) else {
            Log.paste.error("Could not prepare the caret launcher paste")
            return
        }
        guard let write = PasteController.prepareTemporaryTextWrite(pasted, to: pasteboard) else {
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

private extension LauncherLibrary {
    /// Every text Saved item with its keyword spelled as it is typed: with the trigger, in lower case.
    var spelledTextKeywords: [(item: SavedItem, keyword: String)] {
        let trigger = String(CaretLauncherInput.trigger)
        return savedItems.compactMap { item in
            guard item.kind == .text, let keyword = item.keyword else { return nil }
            return (item, (keyword.hasPrefix(trigger) ? keyword : trigger + keyword).lowercased())
        }
    }

    /// The text Saved item whose keyword is exactly what was typed.
    func savedItem(spelled typed: String) -> SavedItem? {
        let wanted = typed.lowercased()
        return spelledTextKeywords.first { $0.keyword == wanted }?.item
    }

    func hasKeyword(startingWith typed: String) -> Bool {
        let wanted = typed.lowercased()
        return spelledTextKeywords.contains { $0.keyword.hasPrefix(wanted) }
    }

    /// The exact match, when no other keyword continues it.
    func expandableSavedItem(typed: String) -> SavedItem? {
        let wanted = typed.lowercased()
        guard let item = savedItem(spelled: typed),
              !spelledTextKeywords.contains(where: { $0.keyword != wanted && $0.keyword.hasPrefix(wanted) }) else { return nil }
        return item
    }
}
