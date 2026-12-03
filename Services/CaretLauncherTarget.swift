// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
@preconcurrency import ApplicationServices

@MainActor
struct CaretLauncherTarget {
    private static let messagingTimeout: Float = 0.025
    private static let textRoles = [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole]
    private static let eligibilityAttributes = [
        kAXRoleAttribute, kAXSubroleAttribute, "AXTextInputMarkedRange", kAXTextInputMarkedTextMarkerRangeAttribute
    ]
    let field: AXUIElement
    let pid: pid_t

    static func application(pid: pid_t) -> AXUIElement? {
        let application = AXUIElementCreateApplication(pid)
        guard setMessagingTimeout(for: application) else { return nil }
        return application
    }

    static func setMessagingTimeout(for element: AXUIElement) -> Bool {
        AXUIElementSetMessagingTimeout(element, messagingTimeout) == .success
    }

    static func systemFocus() -> AXUIElement? {
        let system = AXUIElementCreateSystemWide()
        guard setMessagingTimeout(for: system) else { return nil }
        defer {
            let reset = AXUIElementSetMessagingTimeout(system, 0)
            if reset != .success { Log.hotkey.error("Could not reset accessibility timeout: \(reset.rawValue)") }
        }
        return FocusedInputFrameProvider.elementAttribute(system, kAXFocusedUIElementAttribute as CFString)
    }

    init?(pid: pid_t, field: AXUIElement) {
        var fieldPID: pid_t = 0
        guard AXUIElementGetPid(field, &fieldPID) == .success, fieldPID == pid,
              Self.setMessagingTimeout(for: field),
              let role = FocusedInputFrameProvider.stringAttribute(field, kAXRoleAttribute as CFString),
              Self.textRoles.contains(role) else { return nil }
        var canSelect: DarwinBoolean = false
        guard AXUIElementIsAttributeSettable(field, kAXSelectedTextRangeAttribute as CFString, &canSelect) == .success,
              canSelect.boolValue else { return nil }
        self.field = field
        self.pid = pid
    }

    var permitsText: Bool {
        var attributes: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(field, Self.eligibilityAttributes as CFArray, [], &attributes)
                == .success,
              let values = attributes as? [AnyObject], values.count == Self.eligibilityAttributes.count else {
            return false
        }
        var attributesInOrder = values.makeIterator()
        guard let role = attributesInOrder.next() as? String, Self.textRoles.contains(role),
              let subrole = attributesInOrder.next() else { return false }
        if let name = subrole as? String {
            guard name != kAXSecureTextFieldSubrole else { return false }
        } else if !Self.isAbsent(subrole) {
            return false
        }
        return IteratorSequence(attributesInOrder).allSatisfy { markedRange in
            if Self.isAbsent(markedRange) { return true }
            guard CFGetTypeID(markedRange) == AXValueGetTypeID() else { return false }
            var range = CFRange()
            return AXValueGetValue(markedRange as! AXValue, .cfRange, &range) && range.length == 0
        }
    }

    private static func isAbsent(_ value: CFTypeRef) -> Bool {
        if CFGetTypeID(value) == CFNullGetTypeID() { return true }
        guard CFGetTypeID(value) == AXValueGetTypeID() else { return false }
        var error = AXError.success
        return AXValueGetValue(value as! AXValue, .axError, &error)
            && (error == .attributeUnsupported || error == .noValue)
    }

    func verifiedRange(for typedText: String, startingAt start: Int?) -> NSRange? {
        guard let selection, selection.length == 0,
              let range = CaretLauncherInput.range(for: typedText,
                    startingAt: start ?? selection.location - typedText.utf16.count, withCaretAt: selection.location),
              let actual = text(in: range), CaretLauncherInput.matchesTypedText(typedText, actual: actual) else { return nil }
        return range
    }

    var isEligibleFocus: Bool {
        guard let focused = Self.systemFocus(), CFEqual(focused, field) else { return false }
        return permitsText
    }

    func permitsTrigger(at offset: Int) -> Bool {
        guard offset > 0 else { return offset == 0 }
        guard let previous = text(in: NSRange(location: offset - 1, length: 1)) else { return false }
        if offset > 1, previous == "'" || previous == "\"" {
            return CaretLauncherInput.allowsTrigger(after: text(in: NSRange(location: offset - 2, length: 2)))
        }
        return CaretLauncherInput.allowsTrigger(after: previous)
    }

    func anchor(for range: NSRange) -> NSRect? {
        let end = NSRange(location: NSMaxRange(range), length: 0)
        guard let caret = bounds(of: end) else { return nil }
        return FocusedInputFrameProvider.appKitRect(fromTopLeftScreenRect: caret, mainScreenFrame: NSScreen.screens.first?.frame)
    }

    func select(_ range: NSRange) -> Bool {
        guard let value = Self.rangeValue(range) else { return false }
        return AXUIElementSetAttributeValue(field, kAXSelectedTextRangeAttribute as CFString, value) == .success
    }

    func hasSelection(_ range: NSRange) -> Bool { selection == range }

    func hasSelection(_ range: NSRange, containing typedText: String) -> Bool {
        guard hasSelection(range), let actual = text(in: range) else { return false }
        return CaretLauncherInput.matchesTypedText(typedText, actual: actual)
    }

    private var selection: NSRange? {
        guard let value = FocusedInputFrameProvider.axValueAttribute(
            field, kAXSelectedTextRangeAttribute as CFString, type: .cfRange
        ) else { return nil }
        var range = CFRange()
        guard AXValueGetValue(value, .cfRange, &range), range.location >= 0, range.length >= 0 else { return nil }
        return NSRange(location: range.location, length: range.length)
    }

    private func bounds(of range: NSRange) -> CGRect? {
        guard let value = Self.rangeValue(range),
              let bounds = FocusedInputFrameProvider.textBounds(value, in: field),
              bounds.height > 0, !bounds.isInfinite else { return nil }
        return bounds
    }

    private func text(in range: NSRange) -> String? {
        guard let value = Self.rangeValue(range) else { return nil }
        var text: CFTypeRef?
        let plain = AXUIElementCopyParameterizedAttributeValue(
            field, kAXStringForRangeParameterizedAttribute as CFString, value, &text
        )
        if plain == .success, let string = text as? String {
            return string
        }
        guard plain != .cannotComplete else { return nil }
        guard AXUIElementCopyParameterizedAttributeValue(
            field, kAXAttributedStringForRangeParameterizedAttribute as CFString, value, &text
        ) == .success else { return nil }
        return (text as? NSAttributedString)?.string
    }

    private static func rangeValue(_ range: NSRange) -> AXValue? {
        var range = CFRange(location: range.location, length: range.length)
        return AXValueCreate(.cfRange, &range)
    }
}
