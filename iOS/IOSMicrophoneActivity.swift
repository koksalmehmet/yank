// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

// The Live Activity and its stop button follow the shape of Hex's HEXActivity
// (https://github.com/anomalyco/hex, MIT, see NOTICE).

import ActivityKit
import AppIntents
import Foundation

/// What the Live Activity shows while the microphone is on.
struct MicrophoneActivityAttributes: ActivityAttributes {
    enum Purpose: String, Codable, Hashable, Sendable {
        case dictation
        case meeting
    }

    enum Stage: String, Codable, Hashable, Sendable {
        /// The microphone is on and waiting.
        case ready
        case listening
        case writing
    }

    struct ContentState: Codable, Hashable, Sendable {
        var stage: Stage
        var startedAt: Date
        /// Where the words go, when that is not this phone.
        var destination: String?
    }

    var purpose: Purpose
}

enum MicrophoneCommand: Sendable {
    case stop
}

/// Carries the Live Activity's stop button to the session that owns the microphone. The button runs in the
/// app's process, so a session registers here when the microphone comes on.
actor MicrophoneCommandBus {
    static let shared = MicrophoneCommandBus()

    private var handler: (@MainActor @Sendable (MicrophoneCommand) async -> Void)?
    private var owner: ObjectIdentifier?

    /// Makes `owner` the one the stop button reaches. Dictation and meetings share the button, so only the one
    /// that registered last holds it.
    func register(owner: ObjectIdentifier, _ handler: @escaping @MainActor @Sendable (MicrophoneCommand) async -> Void) {
        self.owner = owner
        self.handler = handler
    }

    /// Lets go of the stop button, unless another owner has taken it since.
    func clear(owner: ObjectIdentifier) {
        guard self.owner == owner else { return }
        self.owner = nil
        handler = nil
    }

    func dispatch(_ command: MicrophoneCommand) async {
        await handler?(command)
    }
}

struct StopMicrophoneIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Stop"
    static let isDiscoverable = false

    init() {}

    func perform() async throws -> some IntentResult {
        await MicrophoneCommandBus.shared.dispatch(.stop)
        return .result()
    }
}
