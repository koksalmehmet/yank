// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

/// Each channel applies its own preference, so callers can emit a cue unconditionally.
@MainActor
enum Feedback {
    static func emit(
        _ cue: HapticCue,
        allowsSound: Bool = true,
        settings: FeedbackSettings = SettingsManager.shared.feedbackSettings
    ) {
        Haptics.fire(cue, isEnabled: settings.hapticFeedbackEnabled)
        if allowsSound {
            Sounds.play(
                cue,
                isEnabled: settings.soundEffectsEnabled,
                choice: settings.soundEffectChoice
            )
        }
    }
}

struct FeedbackSettings: Equatable, Sendable {
    var soundEffectsEnabled: Bool
    var hapticFeedbackEnabled: Bool
    var soundEffectChoice: SoundEffectChoice

    static let silent = FeedbackSettings(
        soundEffectsEnabled: false,
        hapticFeedbackEnabled: false,
        soundEffectChoice: .defaultChoice
    )
}
