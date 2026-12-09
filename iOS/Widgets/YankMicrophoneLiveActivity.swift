// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

/// The lock screen and Dynamic Island while the microphone is on, with a Stop button.
struct YankMicrophoneLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: MicrophoneActivityAttributes.self) { context in
            HStack(spacing: 12) {
                Image(systemName: "mic.fill")
                    .accessibilityHidden(true)
                VStack(alignment: .leading) {
                    Text(Self.title(context.attributes.purpose, context.state.stage)).font(.yank(.headline))
                    if let destination = context.state.destination {
                        Text("Typing on \(destination)").font(.yank(.footnote)).foregroundStyle(Color.yankTextTertiary)
                    }
                }
                Spacer()
                Button(intent: StopMicrophoneIntent()) { Text("Stop").font(.yank(.body, weight: .bold)) }
            }
            .padding()
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Image(systemName: "mic.fill").foregroundStyle(.red).accessibilityHidden(true)
                }
                DynamicIslandExpandedRegion(.center) {
                    Text(Self.title(context.attributes.purpose, context.state.stage)).font(.yank(.headline))
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Button(intent: StopMicrophoneIntent()) { Text("Stop").font(.yank(.body, weight: .bold)) }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    if let destination = context.state.destination {
                        Text("Typing on \(destination)").font(.yank(.footnote)).foregroundStyle(Color.yankTextTertiary)
                    }
                }
            } compactLeading: {
                Image(systemName: "mic.fill").foregroundStyle(.red).accessibilityLabel("Microphone on")
            } compactTrailing: {
                if context.state.stage == .listening {
                    switch context.attributes.purpose {
                    case .dictation:
                        Image(systemName: "waveform").foregroundStyle(.orange).accessibilityHidden(true)
                    case .meeting:
                        Text(context.state.startedAt, style: .timer).font(.yank(.footnote)).monospacedDigit().frame(maxWidth: 48)
                    }
                }
            } minimal: {
                Image(systemName: "mic.fill").foregroundStyle(.red).accessibilityLabel("Microphone on")
            }
        }
    }

    private static func title(_ purpose: MicrophoneActivityAttributes.Purpose,
                              _ stage: MicrophoneActivityAttributes.Stage) -> String {
        switch (purpose, stage) {
        case (.dictation, .ready): "Dictation is on"
        case (.dictation, .listening): "Listening"
        case (.dictation, .writing): "Writing it down"
        case (.meeting, .writing): "Writing notes"
        case (.meeting, _): "Recording"
        }
    }
}
