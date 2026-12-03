// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Cocoa
import Carbon.HIToolbox
@preconcurrency import ApplicationServices
import UniformTypeIdentifiers

enum PasteDispatchResult: Equatable {
    case dispatched(pasteboardGeneration: Int)
    case cancelled
    case missingPayload
    case pasteboardWriteFailed
    case accessibilityUnavailable
    case syntheticEventFailed
}

struct PasteboardWriteReceipt: Equatable, Sendable {
    let pasteboardName: String
    let generation: Int

    @MainActor
    func isCurrent(on pasteboard: NSPasteboard) -> Bool {
        pasteboardName == pasteboard.name.rawValue
            && generation == pasteboard.changeCount
    }
}

@MainActor
final class DeferredPasteboardWriteCoordinator {
    struct Intent: Equatable {
        fileprivate let id: UUID
        fileprivate let pasteboardName: String
        fileprivate let startingGeneration: Int
    }

    private var latestIntentIDByPasteboard: [String: UUID] = [:]
    private let onBegin: @MainActor () -> Void

    init(onBegin: @escaping @MainActor () -> Void = {}) {
        self.onBegin = onBegin
    }

    func begin(for pasteboard: NSPasteboard) -> Intent {
        onBegin()
        let intent = Intent(
            id: UUID(),
            pasteboardName: pasteboard.name.rawValue,
            startingGeneration: pasteboard.changeCount
        )
        latestIntentIDByPasteboard[intent.pasteboardName] = intent.id
        return intent
    }

    func claim(_ intent: Intent, for pasteboard: NSPasteboard) -> Bool {
        guard isPending(intent, for: pasteboard) else { return false }
        cancel(for: pasteboard)
        return pasteboard.changeCount == intent.startingGeneration
    }

    func isPending(_ intent: Intent, for pasteboard: NSPasteboard) -> Bool {
        let name = pasteboard.name.rawValue
        return name == intent.pasteboardName && latestIntentIDByPasteboard[name] == intent.id
    }

    func cancel(for pasteboard: NSPasteboard) {
        latestIntentIDByPasteboard[pasteboard.name.rawValue] = nil
    }
}

@MainActor
enum PasteController {
    nonisolated static let staleTempDirectoryAge: TimeInterval = 24 * 60 * 60
    nonisolated static let pasteFileCleanupDelay: TimeInterval = 60
    // Copy has no paste moment; keep file URLs briefly without waiting for stale cleanup.
    nonisolated static let copyFileCleanupDelay: TimeInterval = 10 * 60
    static let deferredWriteCoordinator = DeferredPasteboardWriteCoordinator(onBegin: cancelCaretMove)
    nonisolated private static let caretMoveDelay: Duration = .milliseconds(150)
    private static let maximumCaretOffset = 256
    private static let pasteboardRestoreDelay: Duration = .milliseconds(300)
    private static var caretMoveTask: Task<Void, Never>?
    private static var pasteboardRestoreTask: Task<Void, Never>?
    private static var temporaryPasteboard: (receipt: PasteboardWriteReceipt, items: [NSPasteboardItem])?
    private static let caretInterruptions: [CGEventType] = [
        .keyDown, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel
    ]

    @MainActor
    private final class CaretMoveInput {
        let pasteMarker: Int64
        var interrupted = false

        init(pasteMarker: Int64) {
            self.pasteMarker = pasteMarker
        }
    }

    typealias DispatchGuard = @MainActor (_ dispatch: (CGKeyCode?) -> Bool) -> Bool

    static func dispatchPaste(to target: NSRunningApplication?, around guardDispatch: DispatchGuard?) -> Bool {
        let dispatch: (CGKeyCode?) -> Bool = { (key: CGKeyCode?) -> Bool in
            guard NSApp.keyWindow == nil, target == nil || isFrontmostPasteTarget(target) else { return false }
            guard let key else { return simulatePaste(targetPID: target?.processIdentifier) }
            guard let post = preparePaste(caretOffset: 0, targetPID: target?.processIdentifier,
                                          pasteKey: key, canMoveCaret: nil) else { return false }
            return post(nil)
        }
        return guardDispatch?(dispatch) ?? dispatch(nil)
    }

    static func paste(_ item: ClipboardItem, store: ClipboardStore,
                      policy: CleanPastePolicy = .init(), flipDefault: Bool = false,
                      axPermission: AccessibilityPermission? = nil,
                      previousApp: NSRunningApplication? = nil,
                      aroundDispatch: DispatchGuard? = nil,
                      authorization: AppLockController.PasteAuthorization? = nil,
                      onCopied: (@MainActor () -> Void)? = nil) {
        let isAuthorized: @MainActor () -> Bool = { AppLockController.shared.isPasteAuthorized(authorization) }
        guard isAuthorized() else { return }
        let pasteboard = NSPasteboard.general
        let intent = deferredWriteCoordinator.begin(for: pasteboard)
        let frontApp = previousApp ?? NSWorkspace.shared.frontmostApplication
        let destination = !flipDefault && SettingsManager.shared.smartPaste ? smartPasteDestination(for: frontApp) : nil
        let target = destination == nil ? previousApp : frontApp
        let shouldClean = item.type == .text && policy.cleansByDefault(item) != flipDefault
        Task { @MainActor in
            guard isAuthorized() else { return }
            var prepared: PreparedSingleContent?
            var smart: PreparedSmartPaste?
            if let destination {
                let content = await prepareContents(of: item, store: store)
                prepared = content
                smart = await prepareSmartPaste(content, item: item, store: store, destination: destination)
            }
            if smart == nil, shouldClean {
                let original: String?
                if let prepared, case .text(let text) = prepared.fallback {
                    original = text
                } else {
                    original = await store.fullTextAsync(for: item)
                }
                guard let original, isAuthorized() else { return }
                let cleaned = await cleanText(original)
                if cleaned != original {
                    await dispatchCleanedPaste(cleaned, item: item, store: store, pasteboard: pasteboard, intent: intent,
                                               axPermission: axPermission, target: target, aroundDispatch: aroundDispatch,
                                               authorization: authorization, onCopied: onCopied)
                    return
                }
            }
            if prepared == nil { prepared = await prepareContents(of: item, store: store) }
            guard let prepared else { return }
            guard isAuthorized(), store.canPaste(item), deferredWriteCoordinator.claim(intent, for: pasteboard) else {
                if let url = smart?.imageURL {
                    removeTempFiles(for: [url])
                } else {
                    discardTempFiles(in: prepared.fallback)
                }
                return
            }
            let receipt: PasteboardWriteReceipt?
            if let smart {
                receipt = copyTextToClipboard(smart.adaptation.text, pasteboard: pasteboard)
                if let url = smart.imageURL {
                    if item.expiration != nil {
                        if receipt == nil { removeTempFiles(for: [url]) }
                    } else {
                        scheduleTempFileCleanup([url], afterPasteboardWrite: receipt != nil, delay: pasteFileCleanupDelay)
                    }
                }
            } else {
                receipt = writePreparedContents(prepared, to: pasteboard, temporaryFileCleanupDelay: pasteFileCleanupDelay)
            }
            guard let receipt else {
                Log.paste.error(
                    "Paste produced no pasteboard content for clip \(item.id, privacy: .public)"
                )
                return
            }
            store.trackPasteboardWrite(for: item, receipt: receipt)
            store.moveToTop(item)
            onCopied?()

            axPermission?.refresh()
            if let axPermission, !axPermission.isTrusted {
                showAccessibilityHUD(axPermission, previousApp: target)
                return
            }

            // Allow macOS to bring the target app forward before posting synthetic Command-V.
            target?.activate()
            simulatePasteWithCustomDelay(0.1, receipt: receipt, pasteboard: pasteboard, target: target,
                                         aroundDispatch: aroundDispatch, smartFormat: smart?.adaptation.format,
                                         authorization: authorization)
        }
    }

    static func pasteText(_ text: String, axPermission: AccessibilityPermission? = nil,
                          previousApp: NSRunningApplication? = nil, aroundDispatch: DispatchGuard? = nil,
                          authorization: AppLockController.PasteAuthorization? = nil,
                          onCopied: (@MainActor () -> Void)? = nil,
                          expiring: (store: ClipboardStore, item: ClipboardItem)? = nil,
                          onSuccess: (@MainActor () -> Void)? = nil) {
        let canWrite: @MainActor @Sendable () -> Bool = {
            AppLockController.shared.isPasteAuthorized(authorization)
                && (expiring.map { $0.store.canPaste($0.item) } ?? true)
        }
        guard canWrite() else { return }
        let didWrite: @MainActor @Sendable (PasteboardWriteReceipt) -> Void = { receipt in
            if let expiring { expiring.store.trackPasteboardWrite(for: expiring.item, receipt: receipt) }
        }
        // Without Accessibility permission, text still lands on the clipboard for manual ⌘V
        // (Paste Sequence preflights permission and calls the result-bearing API directly instead).
        axPermission?.refresh()
        if let axPermission, !axPermission.isTrusted {
            guard canWrite() else { return }
            guard let receipt = copyTextToClipboard(text) else {
                Log.paste.error("Failed to write plain text to the pasteboard")
                return
            }
            didWrite(receipt)
            onCopied?()
            onSuccess?()
            showAccessibilityHUD(axPermission, previousApp: previousApp)
            return
        }

        let intent = deferredWriteCoordinator.begin(for: .general)
        Task { @MainActor in
            let result = await pasteTextResult(
                text,
                isAccessibilityTrusted: true,
                previousApp: previousApp,
                deferredWriteIntent: intent,
                requiresFrontmostTarget: previousApp != nil,
                validateTarget: canWrite,
                onWrite: didWrite,
                eventDispatcher: {
                    guard canWrite() else { return false }
                    return dispatchPaste(to: previousApp, around: aroundDispatch)
                }
            )
            switch result {
            case .pasteboardWriteFailed:
                Log.paste.error("Failed to write plain text to the pasteboard")
            case .syntheticEventFailed:
                Log.paste.error("Failed to create synthetic paste events")
            case .dispatched:
                onCopied?()
                onSuccess?()
            case .cancelled, .missingPayload, .accessibilityUnavailable:
                break
            }
        }
    }

    /// `.dispatched` means Yank wrote the pasteboard and posted the event. The target app's acceptance is unobservable.
    static func pasteTextResult(
        _ text: String,
        pasteboard: NSPasteboard = .general,
        isAccessibilityTrusted: Bool,
        previousApp: NSRunningApplication? = nil,
        deferredWriteIntent: DeferredPasteboardWriteCoordinator.Intent? = nil,
        requiresFrontmostTarget: Bool = false,
        validateTarget: @MainActor () -> Bool = { true },
        targetActivator: @escaping @MainActor (NSRunningApplication?) -> Void = { application in
            _ = application?.activate()
        },
        focusSettleDelay: Duration = .milliseconds(100),
        focusSettler: @escaping @MainActor (Duration) async throws -> Void = {
            try await Task<Never, Never>.sleep(for: $0)
        },
        pasteboardWriter: @escaping @MainActor (String, NSPasteboard) -> Bool = {
            $1.setString($0, forType: .string)
        },
        onWrite: (@MainActor (PasteboardWriteReceipt) -> Void)? = nil,
        eventDispatcher: @escaping @MainActor () -> Bool = { simulatePaste() }
    ) async -> PasteDispatchResult {
        guard !Task.isCancelled else { return .cancelled }
        guard !text.isEmpty else { return .missingPayload }
        guard isAccessibilityTrusted else { return .accessibilityUnavailable }
        let intent = deferredWriteIntent ?? deferredWriteCoordinator.begin(for: pasteboard)
        guard deferredWriteCoordinator.isPending(intent, for: pasteboard) else { return .cancelled }

        targetActivator(previousApp)
        do {
            try await focusSettler(focusSettleDelay)
        } catch {
            return .cancelled
        }
        guard !Task.isCancelled,
              !requiresFrontmostTarget || isFrontmostPasteTarget(previousApp),
              validateTarget(),
              deferredWriteCoordinator.claim(intent, for: pasteboard) else {
            return .cancelled
        }

        guard let receipt = performPasteboardWrite(
            to: pasteboard,
            { pasteboardWriter(text, pasteboard) }
        ) else {
            return .pasteboardWriteFailed
        }
        onWrite?(receipt)

        guard receipt.isCurrent(on: pasteboard),
              validateTarget(),
              !requiresFrontmostTarget || isFrontmostPasteTarget(previousApp) else { return .cancelled }
        guard eventDispatcher() else { return .syntheticEventFailed }
        return .dispatched(pasteboardGeneration: receipt.generation)
    }

    /// Complete the on-device rewrite before starting the pasteboard and focus sequence. The rewrite is never stored.
    static func pasteTransformed(_ item: ClipboardItem, as transform: TextTransform,
                                 store: ClipboardStore,
                                 transformer: TextTransformer = FoundationModelTransformer(),
                                 axPermission: AccessibilityPermission? = nil,
                                 previousApp: NSRunningApplication? = nil,
                                 aroundDispatch: DispatchGuard? = nil,
                                 authorization: AppLockController.PasteAuthorization? = nil,
                                 onCopied: (@MainActor () -> Void)? = nil) {
        let isAuthorized: @MainActor () -> Bool = { AppLockController.shared.isPasteAuthorized(authorization) }
        guard isAuthorized() else { return }
        let pasteboard = NSPasteboard.general
        let intent = deferredWriteCoordinator.begin(for: pasteboard)
        Task { @MainActor in
            guard isAuthorized(), let original = await store.fullTextAsync(for: item), !original.isEmpty else { return }
            let result = await transformer.transform(original, as: transform) ?? original
            guard isAuthorized() else { return }
            axPermission?.refresh()
            if let axPermission, !axPermission.isTrusted {
                guard isAuthorized(),
                      deferredWriteCoordinator.claim(intent, for: pasteboard),
                      copyTextToClipboard(result, pasteboard: pasteboard) != nil else {
                    return
                }
                store.moveToTop(item)
                onCopied?()
                showAccessibilityHUD(axPermission, previousApp: previousApp)
                return
            }

            let dispatchResult = await pasteTextResult(
                result,
                pasteboard: pasteboard,
                isAccessibilityTrusted: true,
                previousApp: previousApp,
                deferredWriteIntent: intent,
                requiresFrontmostTarget: previousApp != nil,
                validateTarget: isAuthorized,
                eventDispatcher: {
                    guard isAuthorized() else { return false }
                    return dispatchPaste(to: previousApp, around: aroundDispatch)
                }
            )
            switch dispatchResult {
            case .dispatched:
                store.moveToTop(item)
                onCopied?()
            case .pasteboardWriteFailed:
                Log.paste.error("Failed to write transformed text to the pasteboard")
            case .syntheticEventFailed:
                Log.paste.error("Failed to create transformed-text paste events")
            case .cancelled, .missingPayload, .accessibilityUnavailable:
                break
            }
        }
    }

    @discardableResult
    static func simulatePaste(
        caretOffset: Int = 0, targetPID: pid_t? = nil,
        canMoveCaret: (@MainActor @Sendable () -> Bool)? = nil
    ) -> Bool {
        guard let dispatch = preparePaste(caretOffset: caretOffset, targetPID: targetPID,
                                          canMoveCaret: canMoveCaret) else {
            cancelCaretMove()
            return false
        }
        return dispatch(nil)
    }

    static func isFrontmostPasteTarget(_ app: NSRunningApplication?) -> Bool {
        guard let app, !app.isTerminated, app.processIdentifier != NSRunningApplication.current.processIdentifier else {
            return false
        }
        return NSWorkspace.shared.frontmostApplication?.isEqual(app) == true
    }

    static func preparePaste(
        caretOffset: Int, targetPID: pid_t?, pasteKey: CGKeyCode = CGKeyCode(kVK_ANSI_V),
        canMoveCaret: (@MainActor @Sendable () -> Bool)?
    ) -> (@MainActor ((() -> Bool)?) -> Bool)? {
        let movesCaret = (1...maximumCaretOffset).contains(caretOffset)
        let source = CGEventSource(stateID: movesCaret ? .privateState : .hidSystemState)
        if movesCaret { source?.localEventsSuppressionInterval = 0 }

        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: pasteKey, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: pasteKey, keyDown: false) else {
            return nil
        }

        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand

        return { canDispatch in
            cancelCaretMove()
            let timestamp = DispatchTime.now().uptimeNanoseconds
            if movesCaret, source != nil, let target = NSWorkspace.shared.frontmostApplication,
               targetPID == nil || target.processIdentifier == targetPID {
                let marker = Int64(bitPattern: timestamp)
                keyDown.setIntegerValueField(.eventSourceUserData, value: marker)
                scheduleCaretMove(caretOffset, in: target, pasteMarker: marker, canMoveCaret: canMoveCaret)
            }
            guard canDispatch?() ?? true else {
                cancelCaretMove()
                return false
            }
            let dispatchTime = DispatchTime.now().uptimeNanoseconds
            keyDown.timestamp = dispatchTime
            keyUp.timestamp = dispatchTime
            if let targetPID {
                keyDown.postToPid(targetPID)
                keyUp.postToPid(targetPID)
            } else {
                keyDown.post(tap: .cgAnnotatedSessionEventTap)
                keyUp.post(tap: .cgAnnotatedSessionEventTap)
            }
            Feedback.emit(.paste)
            return true
        }
    }

    static func prepareTemporaryTextWrite(
        _ text: String, to pasteboard: NSPasteboard
    ) -> (@MainActor () -> PasteboardWriteReceipt?)? {
        let generation = pasteboard.changeCount
        guard let items = snapshotContents(of: pasteboard, generation: generation) else { return nil }
        return {
            guard pasteboard.changeCount == generation else { return nil }
            let item = NSPasteboardItem()
            guard item.setString(text, forType: .string),
                  item.setData(Data(), forType: .init(ConcealedPasteboardType.transient)) else {
                return nil
            }
            var clearedGeneration: Int?
            let receipt = performPasteboardWrite(to: pasteboard, options: .currentHostOnly) {
                clearedGeneration = pasteboard.changeCount
                return pasteboard.writeObjects([item])
            }
            guard let receipt else {
                if let clearedGeneration, pasteboard.changeCount == clearedGeneration {
                    restore(items, to: pasteboard)
                }
                return nil
            }
            pasteboardRestoreTask?.cancel()
            temporaryPasteboard = (receipt, items)
            pasteboardRestoreTask = Task { @MainActor in
                do { try await Task.sleep(for: pasteboardRestoreDelay) } catch { return }
                restoreTemporaryText(receipt, on: pasteboard)
            }
            return receipt
        }
    }

    static func snapshotContents(of pasteboard: NSPasteboard, generation: Int) -> [NSPasteboardItem]? {
        guard pasteboard.changeCount == generation else { return nil }
        if let temporaryPasteboard, temporaryPasteboard.receipt.isCurrent(on: pasteboard) {
            return copyPasteboardItems(temporaryPasteboard.items)
        }
        let originals = pasteboard.pasteboardItems ?? []
        guard let items = copyPasteboardItems(originals), pasteboard.changeCount == generation else { return nil }
        return items
    }

    static func copyPasteboardItems(_ originals: [NSPasteboardItem]) -> [NSPasteboardItem]? {
        var copies: [NSPasteboardItem] = []
        for item in originals {
            let copy = NSPasteboardItem()
            for type in item.types {
                guard let data = item.data(forType: type), copy.setData(data, forType: type) else { return nil }
            }
            copies.append(copy)
        }
        return copies
    }

    static func restoreTemporaryText(_ receipt: PasteboardWriteReceipt, on pasteboard: NSPasteboard) {
        guard let temporaryPasteboard, temporaryPasteboard.receipt == receipt else { return }
        Self.temporaryPasteboard = nil
        pasteboardRestoreTask?.cancel()
        pasteboardRestoreTask = nil
        if receipt.isCurrent(on: pasteboard) { restore(temporaryPasteboard.items, to: pasteboard) }
    }

    static func restorePendingTemporaryText(on pasteboard: NSPasteboard) {
        guard let receipt = temporaryPasteboard?.receipt else { return }
        restoreTemporaryText(receipt, on: pasteboard)
    }

    private static func restore(_ items: [NSPasteboardItem], to pasteboard: NSPasteboard) {
        let isLocalOnly = items.contains { item in
            item.types.contains { ConcealedPasteboardType.all.contains($0.rawValue) }
        }
        if performPasteboardWrite(
            to: pasteboard,
            options: isLocalOnly ? .currentHostOnly : [],
            { items.isEmpty || pasteboard.writeObjects(items) }
        ) == nil {
            Log.paste.error("Could not restore the clipboard after the caret launcher paste")
        }
    }

    static func cancelCaretMove() {
        caretMoveTask?.cancel()
        caretMoveTask = nil
    }

    private static func scheduleCaretMove(
        _ offset: Int, in target: NSRunningApplication, pasteMarker: Int64,
        canMoveCaret: (@MainActor @Sendable () -> Bool)?
    ) {
        guard CGPreflightListenEventAccess(),
              let application = CaretLauncherTarget.application(pid: target.processIdentifier),
              let field = focusedElement(in: target, application: application) else { return }
        let input = CaretMoveInput(pasteMarker: pasteMarker)
        let mask = caretInterruptions.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly, eventsOfInterest: mask,
            callback: { _, type, event, context in
                if let context {
                    let input = Unmanaged<CaretMoveInput>.fromOpaque(context).takeUnretainedValue()
                    MainActor.assumeIsolated {
                        if type != .keyDown || event.getIntegerValueField(.eventSourceUserData) != input.pasteMarker {
                            input.interrupted = true
                        }
                    }
                }
                return Unmanaged.passUnretained(event)
            },
            userInfo: Unmanaged.passUnretained(input).toOpaque()
        ), let listener = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else { return }
        let hardwareInput = caretInputCounts()
        CFRunLoopAddSource(CFRunLoopGetMain(), listener, .commonModes)
        caretMoveTask = Task { @MainActor in
            defer {
                CFRunLoopRemoveSource(CFRunLoopGetMain(), listener, .commonModes)
                CFMachPortInvalidate(tap)
                if !Task.isCancelled { caretMoveTask = nil }
            }
            do { try await Task.sleep(for: caretMoveDelay) } catch { return }
            guard !Task.isCancelled, !input.interrupted, CGEvent.tapIsEnabled(tap: tap),
                  let current = focusedElement(in: target, application: application), CFEqual(current, field),
                  canMoveCaret?() ?? true, !Task.isCancelled, !input.interrupted,
                  hardwareInput == caretInputCounts() else { return }
            moveCaretLeft(offset, in: target.processIdentifier)
        }
    }

    static func caretInputCounts() -> [UInt32] {
        caretInterruptions.map { CGEventSource.counterForEventType(.hidSystemState, eventType: $0) }
    }

    private static func focusedElement(in target: NSRunningApplication, application: AXUIElement) -> AXUIElement? {
        guard !IsSecureEventInputEnabled(), !target.isTerminated,
              NSWorkspace.shared.frontmostApplication == target,
              NSApp.keyWindow == nil || target.processIdentifier == NSRunningApplication.current.processIdentifier
        else { return nil }
        return FocusedInputFrameProvider.elementAttribute(application, kAXFocusedUIElementAttribute as CFString)
    }

    private static func moveCaretLeft(_ offset: Int, in pid: pid_t) {
        let source = CGEventSource(stateID: .hidSystemState)
        source?.localEventsSuppressionInterval = 0
        let key = CGKeyCode(kVK_LeftArrow)
        for _ in 0..<offset {
            guard !Task.isCancelled else { return }
            guard let down = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: true),
                  let up = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: false) else {
                Log.paste.error("Failed to create synthetic caret events")
                return
            }
            down.flags = []
            up.flags = []
            down.timestamp = DispatchTime.now().uptimeNanoseconds
            down.postToPid(pid)
            up.timestamp = DispatchTime.now().uptimeNanoseconds
            up.postToPid(pid)
        }
    }
}
