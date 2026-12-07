// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit

extension LauncherCommand.Action {
    private static let sendToPhonePrefix = "sendToPhone."
    private static let shareLinkPrefix = "shareLink."

    @MainActor
    static func sendToPhone(_ phone: SyncDeviceRecord) -> Self {
        Self(id: sendToPhonePrefix + Wire.base64URL(phone.id), title: ClipPhoneAction.title(for: phone))
    }

    static func shareLink(_ choice: ClipShareChoice) -> Self {
        Self(id: shareLinkPrefix + choice.rawValue, title: "Share link")
    }

    var phoneTarget: Data? {
        guard id.hasPrefix(Self.sendToPhonePrefix) else { return nil }
        return Wire.readBase64URL(String(id.dropFirst(Self.sendToPhonePrefix.count)), count: Wire.idSize)
    }

    var shareChoice: ClipShareChoice? {
        guard id.hasPrefix(Self.shareLinkPrefix) else { return nil }
        return ClipShareChoice(rawValue: String(id.dropFirst(Self.shareLinkPrefix.count)))
    }
}

/// What a Saved text item's placeholders fill with. Anything left nil stays as typed.
struct SavedTextContext: Sendable {
    var selection: String?
    var app: String?
    var fills: [String: String] = [:]
}

enum LauncherManagedAction {
    enum Failure {
        case couldNotRun
        case emptySnippet
        case clipboardUnavailable
        case sendFailed(String)

        func message(for action: LauncherCommand.Action) -> String {
            switch self {
            case .couldNotRun: "Could not run \(action.title)"
            case .emptySnippet: "This saved item has no text"
            case .clipboardUnavailable: "Could not load the clip’s text"
            case .sendFailed(let message): message
            }
        }
    }

    case transform(PasteTextTransform)
    case pasteClips([ClipboardItem])
    case copyResult(String)
    case pasteResult(String)
    case saved(SavedItem, paste: Bool)
    case sendToPhone(Data)
    case shareLink(ClipShareChoice)

    init?(_ action: LauncherCommand.Action, for item: LauncherItem) {
        switch action {
        case .paste:
            switch item.content {
            case let .aiResult(.ready(text)), let .translationResult(.ready(text)),
                 let .selectionTextResult(.some(text), _), let .replyDraft(.ready(text, _)):
                self = .pasteResult(text)
            case let .historyAnswer(text) where !text.isEmpty:
                self = .pasteResult(text)
            case let .memorySource(record):
                guard let text = record.text, !text.isEmpty else { return nil }
                self = .pasteResult(text)
            case let .saved(saved) where saved.kind == .text: self = .saved(saved, paste: true)
            default: return nil
            }
        case .copy:
            switch item.content {
            case let .aiResult(.ready(text)), let .translationResult(.ready(text)),
                 let .selectionTextResult(.some(text), _), let .replyDraft(.ready(text, _)):
                self = .copyResult(text)
            case let .historyAnswer(text) where !text.isEmpty:
                self = .copyResult(text)
            case let .memorySource(record):
                guard let text = record.text, !text.isEmpty else { return nil }
                self = .copyResult(text)
            case let .developerResult(result): self = .copyResult(result.value)
            case let .saved(saved) where saved.kind == .text: self = .saved(saved, paste: false)
            default: return nil
            }
        default:
            if case .clip = item.content, let target = action.phoneTarget {
                self = .sendToPhone(target)
                return
            }
            if case .clip = item.content, let choice = action.shareChoice {
                self = .shareLink(choice)
                return
            }
            guard let transform = PasteTextTransform(rawValue: action.id) else { return nil }
            self = .transform(transform)
        }
    }

    var hidesLauncher: Bool {
        switch self {
        case .transform, .pasteClips, .pasteResult: true
        case let .saved(_, paste): paste
        case .copyResult, .sendToPhone, .shareLink: false
        }
    }

    var dismissesLauncher: Bool {
        switch self {
        case .transform, .pasteClips, .copyResult, .pasteResult, .saved, .shareLink: true
        case .sendToPhone: false
        }
    }

    @MainActor
    func run(
        for item: LauncherItem, store: ClipboardStore, settings: SettingsManager, axPermission: AccessibilityPermission,
        previousApp: NSRunningApplication?, pushAccount: ServerSyncController?, context: SavedTextContext,
        validateTarget: (@MainActor () -> Bool)? = nil,
        onConfirmation: (String) -> Void
    ) async -> Failure? {
        guard !Task.isCancelled else { return .couldNotRun }
        switch self {
        case let .sendToPhone(target):
            guard case let .clip(clip) = item.content else { return .couldNotRun }
            let result = await ClipPhoneAction.send(clip, to: target, store: store, account: pushAccount)
            guard result.sent else { return .sendFailed(result.message) }
            onConfirmation(result.message)
            return nil
        case let .shareLink(choice):
            guard case let .clip(clip) = item.content else { return .couldNotRun }
            let result = await ClipShareAction.share(clip, choice: choice, store: store, account: pushAccount)
            guard result.copied else { return .sendFailed(result.message) }
            return nil
        case let .transform(transform):
            guard let auth = AppLockController.shared.authorizePaste() else { return .couldNotRun }
            let pasteboard = NSPasteboard.general
            let intent = PasteController.deferredWriteCoordinator.begin(for: pasteboard)
            guard let input = await Self.textInput(for: item, context: context, store: store, settings: settings),
                  !Task.isCancelled, auth.isValid else { return .couldNotRun }
            let locale = Locale.current
            let text = await Task.detached(priority: .userInitiated) {
                transform.changedText(input.text, hasNonPlainContent: input.hasNonPlainContent, locale: locale)
                    ?? (transform == .plainText ? input.text : nil)
            }.value
            guard !Task.isCancelled, auth.isValid, let text, !text.isEmpty else { return .couldNotRun }
            return await Self.paste(text, pasteboard: pasteboard, intent: intent,
                                    axPermission: axPermission, previousApp: previousApp,
                                    validateTarget: { auth.isValid })
        case let .pasteClips(clips):
            guard let auth = AppLockController.shared.authorizePaste() else { return .couldNotRun }
            let pasteboard = NSPasteboard.general
            let intent = PasteController.deferredWriteCoordinator.begin(for: pasteboard)
            var texts: [String] = []
            for clip in clips {
                guard let text = await store.pasteAsTextContent(for: clip) else { return .couldNotRun }
                texts.append(text)
            }
            guard !Task.isCancelled, auth.isValid, !texts.isEmpty else { return .couldNotRun }
            return await Self.paste(texts.joined(separator: "\n"), pasteboard: pasteboard, intent: intent,
                                    axPermission: axPermission, previousApp: previousApp,
                                    validateTarget: { auth.isValid })
        case let .copyResult(text):
            return PasteController.copyTextToClipboard(text) != nil ? nil : .couldNotRun
        case let .pasteResult(text):
            guard let previousApp, !previousApp.isTerminated,
                  previousApp.processIdentifier != NSRunningApplication.current.processIdentifier
            else { return .couldNotRun }
            let pasteboard = NSPasteboard.general
            let intent = PasteController.deferredWriteCoordinator.begin(for: pasteboard)
            return await Self.paste(text, pasteboard: pasteboard, intent: intent,
                                    axPermission: axPermission, previousApp: previousApp, validateTarget: validateTarget)
        case let .saved(saved, paste):
            guard let auth = AppLockController.shared.authorizePaste() else { return .couldNotRun }
            let pasteboard = NSPasteboard.general
            let intent = PasteController.deferredWriteCoordinator.begin(for: pasteboard)
            let expansion = await Self.expand(saved.content, context: context, store: store, settings: settings)
            guard !Task.isCancelled, auth.isValid else { return .couldNotRun }
            guard let expansion else { return .clipboardUnavailable }
            guard !expansion.text.isEmpty else { return .emptySnippet }
            if !paste {
                guard auth.isValid,
                      PasteController.deferredWriteCoordinator.claim(intent, for: pasteboard),
                      PasteController.copyTextToClipboard(expansion.text, pasteboard: pasteboard) != nil
                else { return .couldNotRun }
                return nil
            }
            return await Self.paste(expansion.text, pasteboard: pasteboard, intent: intent,
                                    axPermission: axPermission, previousApp: previousApp,
                                    caretOffset: expansion.caretOffset, validateTarget: { auth.isValid })
        }
    }

    @MainActor
    private static func paste(
        _ text: String, pasteboard: NSPasteboard, intent: DeferredPasteboardWriteCoordinator.Intent,
        axPermission: AccessibilityPermission, previousApp: NSRunningApplication?,
        caretOffset: Int = 0, validateTarget: (@MainActor () -> Bool)? = nil
    ) async -> Failure? {
        axPermission.refresh()
        if !axPermission.isTrusted {
            guard validateTarget == nil else { return .couldNotRun }
            guard PasteController.deferredWriteCoordinator.claim(intent, for: pasteboard),
                  PasteController.copyTextToClipboard(text, pasteboard: pasteboard) != nil else { return .couldNotRun }
            PasteController.showAccessibilityHUD(axPermission, previousApp: previousApp)
            return nil
        }
        guard let previousApp, !previousApp.isTerminated,
              previousApp.processIdentifier != NSRunningApplication.current.processIdentifier
        else { return .couldNotRun }
        let result = await PasteController.pasteTextResult(
            text, pasteboard: pasteboard, isAccessibilityTrusted: true, previousApp: previousApp,
            deferredWriteIntent: intent, requiresFrontmostTarget: true, validateTarget: validateTarget ?? { true },
            eventDispatcher: {
                PasteController.simulatePaste(caretOffset: caretOffset, targetPID: previousApp.processIdentifier)
            }
        )
        if case .dispatched = result { return nil }
        return .couldNotRun
    }

    @MainActor
    static func expand(
        _ text: String, context: SavedTextContext = SavedTextContext(),
        store: ClipboardStore, settings: SettingsManager
    ) async -> LauncherSnippetTemplate.Expansion? {
        let template = LauncherSnippetTemplate(text)
        let now = Date.now
        let locale = Locale.current
        let timeZone = TimeZone.current
        var clipboard = ""
        if template.usesClipboard {
            let exclusions = LauncherClipExclusions(settings.excludedBundleIDs)
            if let latest = store.filteredItems(search: "", activeTag: nil).lazy.filter(exclusions.allows)
                .max(by: { $0.timestamp < $1.timestamp }) {
                guard let text = await store.pasteAsTextContent(for: latest) else { return nil }
                let currentExclusions = settings.excludedBundleIDs
                if currentExclusions == exclusions.bundleIDs || LauncherClipExclusions(currentExclusions).allows(latest) {
                    clipboard = text
                }
            }
        }
        return template.expand(
            clipboard: clipboard, now: now, locale: locale, timeZone: timeZone,
            selection: context.selection, app: context.app, fills: context.fills
        )
    }

    struct TextInput: Sendable {
        let text: String
        let hasNonPlainContent: Bool
    }

    @MainActor
    static func textInput(
        for item: LauncherItem, context: SavedTextContext = SavedTextContext(),
        store: ClipboardStore, settings: SettingsManager
    ) async -> TextInput? {
        switch item.content {
        case let .clip(clip):
            guard let text = await store.pasteAsTextContent(for: clip) else { return nil }
            let hasNonPlainContent: Bool
            if clip.type == .image {
                hasNonPlainContent = true
            } else if clip.richContentState == .availableLocally {
                hasNonPlainContent = await store.richArchiveAsync(for: clip)?.isEmpty == false
            } else {
                hasNonPlainContent = false
            }
            return TextInput(text: text, hasNonPlainContent: hasNonPlainContent)
        case let .saved(saved) where saved.kind == .text:
            guard let expansion = await expand(saved.content, context: context, store: store, settings: settings) else {
                return nil
            }
            return TextInput(text: expansion.text, hasNonPlainContent: false)
        default:
            return nil
        }
    }
}
