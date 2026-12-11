// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import ActivityKit
import Foundation

/// Shows the Live Activity for as long as the microphone is on.
@MainActor
final class IOSMicrophoneActivityController {
    private var activity: Activity<MicrophoneActivityAttributes>?

    func show(_ purpose: MicrophoneActivityAttributes.Purpose, state: MicrophoneActivityAttributes.ContentState) {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        if let current = activity {
            nonisolated(unsafe) let activity = current
            Task { await activity.update(ActivityContent(state: state, staleDate: nil)) }
            return
        }
        do {
            activity = try Activity.request(
                attributes: MicrophoneActivityAttributes(purpose: purpose),
                content: ActivityContent(state: state, staleDate: nil)
            )
        } catch {
            clipStoreLog.error("Could not show the microphone Live Activity.")
        }
    }

    func end() {
        guard let current = activity else { return }
        nonisolated(unsafe) let activity = current
        self.activity = nil
        Task { await activity.end(nil, dismissalPolicy: .immediate) }
    }
}
