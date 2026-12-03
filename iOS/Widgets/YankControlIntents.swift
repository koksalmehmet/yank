// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppIntents
import Foundation

enum ExplicitClipboardSaveOutcome: Equatable, Sendable {
    case saved
    case alreadySaved
    case empty
    case ignored
    case deniedOrFailed

    var bannerMessage: String {
        switch self {
        case .saved: "Saved"
        case .alreadySaved: "Already in Yank"
        case .empty: "Clipboard is empty"
        case .ignored: "Private clipboard not saved"
        case .deniedOrFailed: "Couldn't read clipboard"
        }
    }

    var bannerSymbol: String {
        switch self {
        case .saved, .alreadySaved: "checkmark"
        case .empty, .ignored, .deniedOrFailed: "exclamationmark.triangle"
        }
    }

    var isError: Bool {
        switch self {
        case .saved, .alreadySaved: false
        case .empty, .ignored, .deniedOrFailed: true
        }
    }
}

enum SaveClipboardControlError: Error, LocalizedError {
    case empty
    case ignored
    case deniedOrFailed
    case unavailable

    var errorDescription: String? {
        switch self {
        case .empty:
            "Your clipboard doesn't contain text or an image to save."
        case .ignored:
            "Private or concealed clipboard items aren't saved."
        case .deniedOrFailed:
            "Yank couldn't read or save the clipboard. Check Paste from Other Apps in Settings."
        case .unavailable:
            "Yank wasn't ready to save the clipboard. Try again."
        }
    }
}

@MainActor
final class YankControlActionBridge {
    static let shared = YankControlActionBridge()

    private static let handlerWaitTimeout: Duration = .seconds(5)

    private var saveClipboardHandler: (@MainActor () async -> ExplicitClipboardSaveOutcome)?
    private var waitingContinuations: [UUID: CheckedContinuation<(@MainActor () async -> ExplicitClipboardSaveOutcome)?, Never>] = [:]

    func registerSaveClipboardHandler(_ handler: @escaping @MainActor () async -> ExplicitClipboardSaveOutcome) {
        saveClipboardHandler = handler
        let continuations = waitingContinuations.values
        waitingContinuations.removeAll()
        for continuation in continuations {
            continuation.resume(returning: handler)
        }
    }

    func performSaveClipboard() async -> ExplicitClipboardSaveOutcome? {
        if let handler = saveClipboardHandler {
            return await handler()
        }
        let handler = await awaitHandler()
        guard let handler else { return nil }
        return await handler()
    }

    private func awaitHandler() async -> (@MainActor () async -> ExplicitClipboardSaveOutcome)? {
        let token = UUID()
        return await withCheckedContinuation { continuation in
            if let handler = saveClipboardHandler {
                continuation.resume(returning: handler)
                return
            }
            waitingContinuations[token] = continuation
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: Self.handlerWaitTimeout)
                guard let self, let pending = self.waitingContinuations.removeValue(forKey: token) else { return }
                pending.resume(returning: nil)
            }
        }
    }
}

struct OpenYankControlIntent: AppIntent {
    static let title: LocalizedStringResource = "Open Yank"
    static let description = IntentDescription("Opens Yank clipboard history.")
    static let openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult {
        .result()
    }
}

struct SaveClipboardControlIntent: AppIntent {
    static let title: LocalizedStringResource = "Save Clipboard"
    static let description = IntentDescription("Opens Yank and saves the current clipboard.")
    static let openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult {
        guard let outcome = await YankControlActionBridge.shared.performSaveClipboard() else {
            throw SaveClipboardControlError.unavailable
        }
        switch outcome {
        case .saved, .alreadySaved:
            return .result()
        case .empty:
            throw SaveClipboardControlError.empty
        case .ignored:
            throw SaveClipboardControlError.ignored
        case .deniedOrFailed:
            throw SaveClipboardControlError.deniedOrFailed
        }
    }
}
