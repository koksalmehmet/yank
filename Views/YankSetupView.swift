// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
import SwiftUI

struct YankShortcutButton: View {
    let model: YankWindowModel
    let slot: YankSetupShortcut

    @State private var settling = false
    @State private var settleTask: Task<Void, Never>?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let recording = model.recording == slot
        let shortcut = model.shortcut(slot)
        let keys = recording ? model.held.displayString.map(String.init) : shortcut?.keycaps ?? []
        let pressed = recording || (settling && !reduceMotion) ? Set(keys) : []
        Button { model.toggleRecording(slot) } label: {
            if !keys.isEmpty {
                LauncherKeycaps(keys: keys, held: pressed)
            } else if recording {
                Text("Press keys…").font(.system(size: TypeScale.control))
            } else {
                Text("Record…")
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .accessibilityLabel(slot.title)
        .accessibilityValue(shortcut?.displayString ?? "No shortcut")
        .help("Record the \(slot.title.lowercased())")
        .contextMenu {
            if slot == .launcher, model.setup == nil, shortcut != nil {
                Button("Remove shortcut", action: model.removeLauncherShortcut)
            }
        }
        .onChange(of: model.recordingSequence) { _, _ in
            guard model.lastRecorded == slot, !reduceMotion else { return }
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
            if recording != nil { stopSettling() }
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
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private static let iconSize: CGFloat = 64
    private static let setupRowHeight: CGFloat = 44

    var body: some View {
        setup
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(reduceTransparency ? Color.yankRaised : Color.yankSurface)
    }

    private var appIcon: some View {
        Image(nsImage: NSApplication.shared.applicationIconImage)
            .resizable()
            .scaledToFit()
            .frame(width: Self.iconSize, height: Self.iconSize)
            .accessibilityHidden(true)
    }

    private var setup: some View {
        VStack(spacing: 0) {
            appIcon
            YankWordmark(size: LauncherLayout.fieldType)
                .tint(AppTheme.active.foreground)
                .padding(.top, Space.xl)
            if model.setup == .updating {
                Text("Your clips, snippets, quicklinks and sync came with you.")
                    .foregroundStyle(.secondary)
                    .padding(.top, Space.xs)
            }

            VStack(spacing: 0) {
                shortcutRow(.clipboard)
                Divider()
                shortcutRow(.launcher)
                Divider()
                permissionRow
                if model.canEnableICloud || model.enableICloud {
                    Divider()
                    Toggle("Sync with iCloud", isOn: $model.enableICloud)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .disabled(!model.canEnableICloud)
                        .frame(minHeight: Self.setupRowHeight)
                }
            }
            .padding(.horizontal, Space.xl)
            .background(Color.yankRaised, in: .rect(cornerRadius: Radius.md))
            .padding(.top, Space.xl)

            if let error = model.error ?? model.settingsError {
                Text(error)
                    .font(.system(size: TypeScale.control))
                    .foregroundStyle(Color.yankDanger)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, Space.xs)
            }

            Button("Start", action: onStart)
                .buttonStyle(.borderedProminent)
                .foregroundStyle(model.canStart ? AppTheme.active.onAccent : Color.secondary)
                .keyboardShortcut(.defaultAction)
                .disabled(!model.canStart)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.top, Space.xl)
        }
        .frame(maxHeight: .infinity)
        .font(.system(size: TypeScale.body))
        .padding(Space.xxxl)
    }

    private func shortcutRow(_ slot: YankSetupShortcut) -> some View {
        let state = model.state(slot)
        return VStack(alignment: .leading, spacing: Space.xxs) {
            HStack(spacing: Space.md) {
                Text(slot.title)
                if slot == .launcher {
                    Text("Optional").font(.system(size: TypeScale.control)).foregroundStyle(.secondary)
                }
                Spacer()
                if slot == .launcher, model.shortcut(slot) == nil {
                    Button("Use ⌥Space") { model.useAlternate(slot) }
                        .controlSize(.small)
                }
                YankShortcutButton(model: model, slot: slot)
                YankSetupTick(ready: state == .ready)
            }
            if slot == .launcher, model.shortcut(slot) == nil,
               SpotlightShortcut.current() == YankSetupShortcut.defaultLauncher {
                Text("Spotlight uses ⌘Space.")
                    .font(.system(size: TypeScale.control))
                    .foregroundStyle(.secondary)
            }
            if let candidate = model.shortcut(slot), let message = model.message(state, chord: candidate) {
                HStack(spacing: Space.md) {
                    Text(message).foregroundStyle(Color.yankDanger)
                    Spacer()
                    if state == .spotlight {
                        Button("Open Settings", action: model.freeSpotlight)
                        if candidate != YankSetupShortcut.alternateLauncher {
                            Button("Use ⌥Space") { model.useAlternate(slot) }
                        }
                    }
                }
                .font(.system(size: TypeScale.control))
                .controlSize(.small)
            }
        }
        .padding(.vertical, state == .ready ? 0 : Space.xs)
        .frame(minHeight: Self.setupRowHeight)
    }

    private var permissionRow: some View {
        let trusted = model.permissions.accessibility.isTrusted
        return HStack {
            VStack(alignment: .leading, spacing: Space.xxs) {
                Text("Paste automatically")
                if !trusted {
                    Text("Without access, press ⌘V to paste.")
                        .font(.system(size: TypeScale.control))
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            if !trusted {
                if !model.accessibilityDeferred { Button("Not now", action: model.deferAccessibility) }
                Button("Allow", action: model.allowAccessibility)
            }
            YankSetupTick(ready: trusted)
        }
        .controlSize(.small)
        .frame(minHeight: Self.setupRowHeight)
        .onChange(of: trusted) { _, allowed in
            if allowed { Feedback.emit(.capture, allowsSound: false, settings: model.settings.feedbackSettings) }
        }
    }
}

private struct YankSetupTick: View {
    let ready: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var progress = 0.0

    var body: some View {
        Path { path in
            path.move(to: CGPoint(x: 1, y: 6))
            path.addLine(to: CGPoint(x: 4.5, y: 9.5))
            path.addLine(to: CGPoint(x: 11, y: 2))
        }
        .trim(from: 0, to: progress)
        .stroke(Color.yankSuccess, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
        .frame(width: 12, height: 12)
        .accessibilityLabel("Ready")
        .accessibilityHidden(!ready)
        .onChange(of: ready, initial: true) { _, current in
            withAnimation(current ? YankMotion.navigation(reduceMotion) : nil) {
                progress = current ? 1 : 0
            }
        }
    }
}
