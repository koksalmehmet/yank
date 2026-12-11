// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

/// Tells a tap of the Yank key from a hold. A quick tap opens the panel as before, when the key comes up; a key
/// held for a moment starts dictation, which ends when the key is let go.
@MainActor
final class HoldToDictate {
    static let holdDelay: Duration = .milliseconds(300)

    private let dictation: Dictation
    private var keyIsDown = false
    private var tap: (time: TimeInterval, open: @MainActor (TimeInterval) -> Void)?
    private var timer: Task<Void, Never>?

    init(dictation: Dictation) {
        self.dictation = dictation
    }

    var isEnabled: Bool { dictation.holdsToDictate }

    func press(at time: TimeInterval, open: @escaping @MainActor (TimeInterval) -> Void) {
        timer?.cancel()
        keyIsDown = true
        tap = (time, open)
        timer = Task { [weak self] in
            do { try await Task.sleep(for: Self.holdDelay) } catch { return }
            await self?.startDictating()
        }
    }

    func release() {
        keyIsDown = false
        if let tap {
            self.tap = nil
            timer?.cancel()
            tap.open(tap.time)
        } else {
            dictation.finish()
        }
    }

    private func startDictating() async {
        tap = nil
        await dictation.begin()
        if !keyIsDown { dictation.finish() }
    }
}
