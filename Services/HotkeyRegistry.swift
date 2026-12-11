// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Cocoa
import Carbon

/// Sole owner of the process-wide Carbon hot-key event tap: macOS allows only one application
@MainActor
private final class CarbonHotkeyTap {
    static let shared = CarbonHotkeyTap()

    private struct Registration {
        let ref: EventHotKeyRef
        let onFire: @MainActor (TimeInterval) -> Void
        let onRelease: (@MainActor (TimeInterval) -> Void)?
    }

    private var handlerRef: EventHandlerRef?
    private var registrations: [UInt32: Registration] = [:]
    private var launcherLatch = LauncherHotkeyLatch()

    private static let signature = OSType(0x5941_4E4B) // "YANK"
    private init() {}

    @discardableResult
    func bind(identifier: UInt32, keyCode: UInt32, modifierMask: UInt32,
              onRelease: (@MainActor (TimeInterval) -> Void)? = nil,
              onFire: @escaping @MainActor (TimeInterval) -> Void) -> Bool {
        unbind(identifier: identifier)
        guard installHandlerIfNeeded() else { return false }

        let hotKeyID = EventHotKeyID(signature: Self.signature, id: identifier)
        var ref: EventHotKeyRef?
        let options = UInt32(kEventHotKeyExclusive)
        let status = RegisterEventHotKey(keyCode, modifierMask, hotKeyID, GetApplicationEventTarget(), options, &ref)
        guard status == noErr, let ref else {
            Log.hotkey.error("RegisterEventHotKey failed: \(status)")
            return false
        }
        registrations[identifier] = Registration(ref: ref, onFire: onFire, onRelease: onRelease)
        return true
    }

    func canBind(keyCode: UInt32, modifierMask: UInt32) -> Bool {
        let identifier = HotkeyRegistry.Slot.setupProbe.rawValue
        var ref: EventHotKeyRef?
        let id = EventHotKeyID(signature: Self.signature, id: identifier)
        let status = RegisterEventHotKey(
            keyCode, modifierMask, id, GetApplicationEventTarget(), UInt32(kEventHotKeyExclusive), &ref
        )
        guard status == noErr, let ref else { return false }
        let releaseStatus = UnregisterEventHotKey(ref)
        if releaseStatus != noErr { Log.hotkey.error("Could not release shortcut probe: \(releaseStatus)") }
        return releaseStatus == noErr
    }

    func unbind(identifier: UInt32) {
        if identifier == HotkeyRegistry.Slot.launcher.rawValue { launcherLatch.release() }
        guard let registration = registrations.removeValue(forKey: identifier) else { return }
        let status = UnregisterEventHotKey(registration.ref)
        if status != noErr { Log.hotkey.error("Could not unregister shortcut: \(status)") }
    }

    func isBound(identifier: UInt32) -> Bool { registrations[identifier] != nil }

    fileprivate func deliver(identifier: UInt32, isPress: Bool, at time: TimeInterval) {
        guard let registration = registrations[identifier] else { return }
        if identifier == HotkeyRegistry.Slot.launcher.rawValue {
            if !isPress {
                launcherLatch.release()
                registration.onRelease?(time)
                return
            }
            guard launcherLatch.press(at: time) else { return }
        }
        if isPress { registration.onFire(time) }
    }

    private func installHandlerIfNeeded() -> Bool {
        guard handlerRef == nil else { return true }

        let events = [kEventHotKeyPressed, kEventHotKeyReleased].map {
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32($0))
        }
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, _ -> OSStatus in
                var firedID = EventHotKeyID()
                let status = GetEventParameter(
                    event,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &firedID
                )
                guard status == noErr, firedID.signature == CarbonHotkeyTap.signature else { return OSStatus(eventNotHandledErr) }
                let identifier = firedID.id
                let isPress = GetEventKind(event) == UInt32(kEventHotKeyPressed)
                let time = GetEventTime(event)
                DispatchQueue.main.async { CarbonHotkeyTap.shared.deliver(identifier: identifier, isPress: isPress, at: time) }
                return noErr
            },
            events.count,
            events,
            nil,
            &handlerRef
        )

        guard status == noErr else {
            Log.hotkey.error("InstallEventHandler failed: \(status)")
            return false
        }
        return true
    }
}

@MainActor
struct HotkeyRegistry {
    enum Slot: UInt32 {
        case launcher = 2
        case setupProbe = 4
    }

    private let slot: Slot

    init(slot: Slot = .launcher) {
        self.slot = slot
    }

    @discardableResult
    func register(keyCode: UInt16, modifiers: HotkeyModifiers, onFire: @escaping @MainActor () -> Void) -> Bool {
        register(keyCode: keyCode, modifiers: modifiers, onTimedFire: { _ in onFire() })
    }

    @discardableResult
    func register(keyCode: UInt16, modifiers: HotkeyModifiers, onTimedFire: @escaping @MainActor (TimeInterval) -> Void) -> Bool {
        registerHeld(keyCode: keyCode, modifiers: modifiers, onPress: onTimedFire, onRelease: nil)
    }

    /// Like `register`, and also told when the key comes up again, so a key can be held.
    @discardableResult
    func registerHeld(keyCode: UInt16, modifiers: HotkeyModifiers, onPress: @escaping @MainActor (TimeInterval) -> Void,
                      onRelease: (@MainActor (TimeInterval) -> Void)?) -> Bool {
        CarbonHotkeyTap.shared.bind(
            identifier: slot.rawValue,
            keyCode: UInt32(keyCode),
            modifierMask: Self.carbonModifierMask(for: modifiers),
            onRelease: onRelease,
            onFire: onPress
        )
    }

    func unregister() {
        CarbonHotkeyTap.shared.unbind(identifier: slot.rawValue)
    }

    func isRegistered() -> Bool {
        CarbonHotkeyTap.shared.isBound(identifier: slot.rawValue)
    }

    static let toolSlotBase: UInt32 = 64
    static let toolSlotCount: UInt32 = 256

    static func isToolSlot(_ slot: UInt32) -> Bool {
        slot >= toolSlotBase && slot < toolSlotBase + toolSlotCount
    }

    @discardableResult
    static func registerTool(
        slot: UInt32, keyCode: UInt16, modifiers: HotkeyModifiers, onFire: @escaping @MainActor () -> Void
    ) -> Bool {
        guard isToolSlot(slot) else { return false }
        return CarbonHotkeyTap.shared.bind(
            identifier: slot, keyCode: UInt32(keyCode), modifierMask: carbonModifierMask(for: modifiers),
            onFire: { _ in onFire() }
        )
    }

    static func unregisterTool(slot: UInt32) {
        guard isToolSlot(slot) else { return }
        CarbonHotkeyTap.shared.unbind(identifier: slot)
    }

    /// Slots after the tool slots, for the keys Yank itself gives its commands.
    static let commandSlotBase: UInt32 = toolSlotBase + toolSlotCount
    static let commandSlotCount: UInt32 = 64

    @discardableResult
    static func registerCommand(
        slot: UInt32, keyCode: UInt16, modifiers: HotkeyModifiers, onFire: @escaping @MainActor () -> Void
    ) -> Bool {
        guard slot >= commandSlotBase, slot < commandSlotBase + commandSlotCount else { return false }
        return CarbonHotkeyTap.shared.bind(
            identifier: slot, keyCode: UInt32(keyCode), modifierMask: carbonModifierMask(for: modifiers),
            onFire: { _ in onFire() }
        )
    }

    static func unregisterCommand(slot: UInt32) {
        guard slot >= commandSlotBase, slot < commandSlotBase + commandSlotCount else { return }
        CarbonHotkeyTap.shared.unbind(identifier: slot)
    }

    static func canRegister(_ candidate: ShortcutCandidate) -> Bool {
        CarbonHotkeyTap.shared.canBind(
            keyCode: UInt32(candidate.keyCode), modifierMask: carbonModifierMask(for: candidate.modifiers)
        )
    }

    nonisolated static func carbonModifierMask(for modifiers: HotkeyModifiers) -> UInt32 {
        var mask: UInt32 = 0
        if modifiers.shift { mask |= UInt32(shiftKey) }
        if modifiers.command { mask |= UInt32(cmdKey) }
        if modifiers.option { mask |= UInt32(optionKey) }
        if modifiers.control { mask |= UInt32(controlKey) }
        return mask
    }
}
