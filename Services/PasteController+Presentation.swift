// SPDX-FileCopyrightText: 2026 Samir Patil and the Buffer contributors
// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only AND MIT

import Cocoa
import UniformTypeIdentifiers

@MainActor
extension PasteController {
    private static let accessibilityCardDuration: Duration = .seconds(6)
    private static let smartPasteHUD = YankActionHUD()
    private static let smartPasteHUDDuration: Duration = .seconds(3)
    private static var delayedPaste: Task<Void, Never>?
    private static var pasteGeneration = 0

    /// Restore the prior app for manual paste only while Yank still has focus.
    static func showAccessibilityHUD(_ permission: AccessibilityPermission,
                                     previousApp: NSRunningApplication? = nil) {
        if NSApp.isActive {
            previousApp?.activate()
        }

        PasteControllerHUDOpener.shared.pendingPanel?.close()

        let (panel, content) = YankPanelFactory.makePanel(
            size: YankPanelTokens.compactToastPanelSize,
            title: accessibilityCardTitle,
            anchorApp: previousApp
        )
        panel.setAccessibilityTitle(accessibilityCardAnnouncement)
        content.setAccessibilityLabel(accessibilityCardAnnouncement)

        PasteControllerHUDOpener.shared.permission = permission
        PasteControllerHUDOpener.shared.pendingPanel = panel

        let enableButton = YankPanelFactory.makeButton(
            title: "Enable auto-paste",
            target: PasteControllerHUDOpener.shared,
            action: #selector(PasteControllerHUDOpener.grantAccess(_:)),
            accessibilityLabel: "Enable auto-paste",
            accessibilityHelp: "Opens Accessibility settings so Yank can paste for you."
        )

        YankPanelFactory.populateCard(
            content: content,
            configuration: YankPanelCardConfiguration(
                symbolName: "doc.on.clipboard",
                accentColor: YankPanelTokens.infoGlyph,
                title: accessibilityCardTitle,
                message: "Press ⌘V to paste.",
                detail: "Turn on Accessibility access to paste automatically.",
                actions: [enableButton]
            )
        )

        panel.orderFrontRegardless()
        // A non-key panel is not announced by itself.
        NSAccessibility.post(
            element: NSApp as Any,
            notification: .announcementRequested,
            userInfo: [
                .announcement: accessibilityCardAnnouncement,
                .priority: NSAccessibilityPriorityLevel.high.rawValue
            ]
        )
        Task { @MainActor in
            do {
                try await Task.sleep(for: accessibilityCardDuration)
            } catch is CancellationError {
                return
            } catch {
                Log.paste.warning("Could not wait to dismiss the paste permission card: \(error.localizedDescription)")
            }
            guard PasteControllerHUDOpener.shared.pendingPanel === panel else { return }
            PasteControllerHUDOpener.shared.pendingPanel = nil
            PasteControllerHUDOpener.shared.permission = nil
            panel.close()
        }
    }

    private static let accessibilityCardTitle = "Copied"
    private static let accessibilityCardAnnouncement = "Copied. Press Command V to paste."

    /// Check the pasteboard generation after waiting for focus so Command-V cannot paste a newer external copy.
    static func dispatchPasteIfCurrent(
        receipt: PasteboardWriteReceipt,
        pasteboard: NSPasteboard = .general,
        delay: Duration,
        sleeper: @escaping @MainActor (Duration) async throws -> Void = {
            try await Task<Never, Never>.sleep(for: $0)
        },
        eventDispatcher: @escaping @MainActor () -> Bool = { simulatePaste() }
    ) async -> Bool {
        do {
            try await sleeper(delay)
        } catch is CancellationError {
            return false
        } catch {
            Log.paste.warning("Could not wait to dispatch paste: \(error.localizedDescription)")
            return false
        }
        guard !Task.isCancelled, receipt.isCurrent(on: pasteboard) else { return false }
        return eventDispatcher()
    }

    /// Let macOS activate the target and process any preceding Command-V before sending another.
    static func simulatePasteWithCustomDelay(
        _ delay: TimeInterval,
        receipt: PasteboardWriteReceipt,
        pasteboard: NSPasteboard,
        target: NSRunningApplication? = nil,
        aroundDispatch: DispatchGuard? = nil,
        smartFormat: SmartPasteRules.Format? = nil,
        authorization: AppLockController.PasteAuthorization? = nil
    ) {
        delayedPaste?.cancel()
        delayedPaste = Task { @MainActor in
            let dispatched = await dispatchPasteIfCurrent(
                receipt: receipt,
                pasteboard: pasteboard,
                delay: .seconds(delay),
                eventDispatcher: {
                    guard AppLockController.shared.isPasteAuthorized(authorization) else { return false }
                    return dispatchPaste(to: target, around: aroundDispatch)
                }
            )
            guard !Task.isCancelled else { return }
            delayedPaste = nil
            if dispatched, let smartFormat { showSmartPasteHUD(smartFormat.message) }
        }
    }

    static func cancelPendingPaste() {
        pasteGeneration &+= 1
        delayedPaste?.cancel()
        delayedPaste = nil
        deferredWriteCoordinator.cancel(for: .general)
        cancelCaretMove()
    }

    static func pasteAfterClosing(_ paste: @escaping @MainActor () -> Void) -> @MainActor () -> Void {
        let generation = pasteGeneration
        return {
            guard generation == pasteGeneration else { return }
            paste()
        }
    }

    static func showSmartPasteHUD(_ message: String) {
        smartPasteHUD.show(.init(message: "\(message) · ⇧↵ for the other version"), on: NSScreen.main,
                           holdTime: smartPasteHUDDuration)
    }

    static func saveImageToDisk(_ image: NSImage) {
        // Defer the modal panel so it cannot interrupt the caller's menu or button action.
        Task { @MainActor in
            let panel = NSSavePanel()
            panel.allowedContentTypes = [.png]

            let formatter = DateFormatter()
            formatter.dateFormat = "yyyyMMdd-HHmmss"
            let timestamp = formatter.string(from: Date())

            panel.nameFieldStringValue = "Image-\(timestamp)"
            panel.canCreateDirectories = true

            if panel.runModal() == .OK, let url = panel.url {
                guard let pngData = image.pngData() else {
                    Log.paste.error("Failed to create PNG data from image")
                    return
                }

                Task.detached(priority: .utility) {
                    do {
                        try pngData.write(to: url, options: .atomic)
                    } catch {
                        Log.paste.error("Failed to save image to disk: \(error.localizedDescription)")
                    }
                }
            }
        }
    }
}

@MainActor
final class PasteControllerHUDOpener: NSObject {
    static let shared = PasteControllerHUDOpener()
    var permission: AccessibilityPermission?
    var pendingPanel: NSPanel?

    @objc func grantAccess(_ sender: Any?) {
        permission?.grantAccess()
        pendingPanel?.close()
        pendingPanel = nil
        permission = nil
    }
}
