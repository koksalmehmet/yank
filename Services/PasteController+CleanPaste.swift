// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Cocoa

@MainActor
extension PasteController {
    static func dispatchCleanedPaste(
        _ text: String, item: ClipboardItem, store: ClipboardStore, pasteboard: NSPasteboard,
        intent: DeferredPasteboardWriteCoordinator.Intent, axPermission: AccessibilityPermission?,
        target: NSRunningApplication?, aroundDispatch: DispatchGuard?,
        authorization: AppLockController.PasteAuthorization? = nil,
        onCopied: (@MainActor () -> Void)?
    ) async {
        let canDispatch: @MainActor () -> Bool = {
            AppLockController.shared.isPasteAuthorized(authorization) && store.canPaste(item)
        }
        guard canDispatch() else { return }
        axPermission?.refresh()
        if let axPermission, !axPermission.isTrusted {
            guard canDispatch(), deferredWriteCoordinator.claim(intent, for: pasteboard) else { return }
            guard let receipt = copyTextToClipboard(text, pasteboard: pasteboard) else {
                Log.paste.error("Failed to write cleaned text to the pasteboard")
                return
            }
            store.trackPasteboardWrite(for: item, receipt: receipt)
            store.moveToTop(item)
            onCopied?()
            showAccessibilityHUD(axPermission, previousApp: target)
            return
        }
        let result = await pasteTextResult(
            text,
            pasteboard: pasteboard,
            isAccessibilityTrusted: true,
            previousApp: target,
            deferredWriteIntent: intent,
            requiresFrontmostTarget: target != nil,
            validateTarget: canDispatch,
            onWrite: { store.trackPasteboardWrite(for: item, receipt: $0) },
            eventDispatcher: {
                guard canDispatch() else { return false }
                return dispatchPaste(to: target, around: aroundDispatch)
            }
        )
        switch result {
        case .dispatched:
            store.moveToTop(item)
            onCopied?()
        case .pasteboardWriteFailed:
            Log.paste.error("Failed to write cleaned text to the pasteboard")
        case .syntheticEventFailed:
            Log.paste.error("Failed to create cleaned-text paste events")
        case .cancelled, .missingPayload, .accessibilityUnavailable:
            break
        }
    }

    static func cleanText(_ text: String) async -> String {
        await Task.detached(priority: .userInitiated) {
            TerminalTextCleaner.clean(text)
        }.value
    }
}
