// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import SwiftUI
import Translation

struct LauncherToneCardView: View {
    let state: ToneCardState
    let maxHeight: CGFloat
    let onSelectTone: (WritingTone) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: Space.md) {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: TypeScale.title))
                    .foregroundStyle(Color.yankTextTertiarySelected)
                    .accessibilityHidden(true)
                Text("Change tone")
                    .font(.system(size: TypeScale.input, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                Text(LauncherSelectionText.preview(state.selection.text))
                    .font(.system(size: TypeScale.control))
                    .foregroundStyle(Color.yankTextTertiarySelected)
                    .lineLimit(1)
                LauncherHiddenLabel(count: state.hiddenCount)
            }
            .padding(.horizontal, Space.xl)
            .padding(.top, Space.lg)
            .padding(.bottom, Space.md)

            Picker("Tone", selection: Binding(
                get: { state.selectedTone },
                set: { onSelectTone($0) }
            )) {
                ForEach(WritingTone.allCases) { tone in
                    Text(tone.title).tag(tone)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, Space.xl)
            .padding(.bottom, Space.lg)

            LauncherRule()

            ScrollView {
                ZStack(alignment: .topLeading) {
                    switch state.phase {
                    case .working:
                        HStack(spacing: Space.sm) {
                            ProgressView().controlSize(.small).accessibilityHidden(true)
                            Text("Rewriting…")
                                .font(.system(size: TypeScale.body))
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .id("working")
                        .transition(.opacity)
                    case let .ready(text):
                        Text(text)
                            .font(.system(size: TypeScale.body))
                            .lineSpacing(LauncherLayout.fullTextLineSpacing)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .id("ready-\(state.selectedTone.rawValue)-\(state.transitionVersion)")
                            .transition(.opacity)
                    case let .failed(message):
                        Label(message, systemImage: "exclamationmark.circle")
                            .font(.system(size: TypeScale.body))
                            .foregroundStyle(Color.yankDanger)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .id("failed-\(message)")
                            .transition(.opacity)
                    }
                }
                .animation(
                    reduceMotion ? nil : .easeInOut(duration: MotionDuration.state),
                    value: state.phase
                )
                .padding(.horizontal, Space.xl)
                .padding(.vertical, Space.lg)
            }
            .frame(minHeight: 88, maxHeight: min(maxHeight, 220))
            if let meter = state.meter {
                LauncherTokenMeter(input: meter)
                    .padding(.horizontal, Space.xl)
                    .padding(.bottom, Space.sm)
            }
        }
    }
}
