// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
import SwiftUI

struct YankShortcutButton: View {
    let model: YankWindowModel

    @State private var settling = false
    @State private var settleTask: Task<Void, Never>?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let recording = model.recording
        let shortcut = model.shortcut
        let keys = recording ? model.held.displayString.map(String.init) : shortcut.keycaps
        let pressed = recording || (settling && !reduceMotion) ? Set(keys) : []
        Button(action: model.toggleRecording) {
            if !keys.isEmpty {
                LauncherKeycaps(keys: keys, held: pressed)
            } else {
                Text("Press keys…").font(.system(size: TypeScale.control))
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .accessibilityLabel(YankKey.title)
        .accessibilityValue(shortcut.displayString)
        .help("Record the \(YankKey.title)")
        .onChange(of: model.recordingSequence) { _, _ in
            guard !reduceMotion else { return }
            stopSettling()
            settling = true
            settleTask = Task {
                do {
                    try await Task.sleep(for: .seconds(MotionDuration.instant))
                    guard !Task.isCancelled else { return }
                    settling = false
                    settleTask = nil
                } catch is CancellationError {
                    return
                } catch {
                    stopSettling()
                    Log.app.error("Could not finish the shortcut key animation: \(error.localizedDescription)")
                }
            }
        }
        .onChange(of: model.recording) { _, recording in
            if recording { stopSettling() }
        }
        .onDisappear(perform: stopSettling)
    }

    private func stopSettling() {
        settleTask?.cancel()
        settleTask = nil
        settling = false
    }
}

struct YankSetupView: View {
    @Bindable var model: YankWindowModel
    let onStart: () -> Void
    @State private var trial = ""
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private static let headingSize: CGFloat = 22
    private static let keyHeight: CGFloat = 24
    private static let keyTextSize: CGFloat = 13
    private static let contentInset: CGFloat = 48
    private static let trialHeight: CGFloat = 64
    private static let trialLine = "Lunch at 12:30 by the canal?"

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            heading
            Button(model.recording ? "Cancel" : "Change key…", action: model.toggleRecording)
                .buttonStyle(.bordered)
                .padding(.top, Space.md)
            keyProblem
            Divider().padding(.top, Space.xxl)
            permissionRow
            Text("Try it: copy this line, press \(model.shortcut.keycaps.joined(separator: " ")), then ↵")
                .font(.system(size: TypeScale.caption, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.top, Space.xxl)
            Text(Self.trialLine)
                .font(.system(size: TypeScale.body))
                .textSelection(.enabled)
                .padding(.top, Space.xs)
            TextEditor(text: $trial)
                .font(.system(size: TypeScale.body))
                .scrollContentBackground(.hidden)
                .padding(.horizontal, Space.sm)
                .padding(.vertical, Space.xs)
                .frame(height: Self.trialHeight)
                .background(Color.yankSubtleFill, in: RoundedRectangle(cornerRadius: Radius.md))
                .overlay { RoundedRectangle(cornerRadius: Radius.md).strokeBorder(Color.yankHairline, lineWidth: Hairline.width) }
                .padding(.top, Space.xs)
                .accessibilityLabel("Try pasting here")
            Spacer(minLength: 0)
            HStack {
                Spacer()
                Button("Done", action: onStart)
                    .buttonStyle(.borderedProminent)
                    .tint(Color.yankAmber)
                    .foregroundStyle(Color.yankAmberInk)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.canStart)
            }
        }
        .padding(.horizontal, Self.contentInset)
        .padding(.top, Space.xl)
        .padding(.bottom, Space.xxl)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(reduceTransparency ? Color.yankRaised : Color.yankSurface)
        .font(.system(size: TypeScale.body))
    }

    private var heading: some View {
        HStack(spacing: Space.md) {
            Text("Yank opens with")
                .font(.system(size: Self.headingSize, weight: .semibold))
            if model.recording {
                Text("Press keys…")
                    .font(.system(size: Self.headingSize, weight: .semibold))
                    .foregroundStyle(.secondary)
            } else {
                HStack(spacing: Space.xxs) {
                    ForEach(Array(model.shortcut.keycaps.enumerated()), id: \.offset) { _, key in
                        Text(key)
                            .font(.system(size: Self.keyTextSize))
                            .padding(.horizontal, Space.sm)
                            .frame(minWidth: Self.keyHeight, minHeight: Self.keyHeight)
                            .background(Color.yankSubtleFill, in: RoundedRectangle(cornerRadius: Radius.xs))
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(model.shortcut.displayString)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder
    private var keyProblem: some View {
        if let message = model.error ?? model.settingsError ?? model.message(model.state, chord: model.shortcut) {
            HStack(spacing: Space.md) {
                Text(message).foregroundStyle(Color.yankDanger)
                if model.state == .spotlight {
                    Button("Open Settings", action: model.freeSpotlight)
                    if model.shortcut != YankKey.optionSpace {
                        Button("Use ⌥Space", action: model.useOptionSpace)
                    }
                }
            }
            .font(.system(size: TypeScale.control))
            .controlSize(.small)
            .padding(.top, Space.sm)
        }
    }

    private var permissionRow: some View {
        let trusted = model.permissions.accessibility.isTrusted
        return HStack(spacing: Space.md) {
            Text("Paste into the app you were in")
            Spacer()
            if trusted {
                Label("Allowed", systemImage: "checkmark")
                    .foregroundStyle(Color.yankSuccess)
            } else {
                if !model.accessibilityDeferred { Button("Not now", action: model.deferAccessibility) }
                Button("Allow", action: model.allowAccessibility)
            }
        }
        .controlSize(.small)
        .frame(minHeight: Self.keyHeight + Space.xl)
        .onChange(of: trusted) { _, allowed in
            if allowed { Feedback.emit(.capture, allowsSound: false, settings: model.settings.feedbackSettings) }
        }
    }
}
