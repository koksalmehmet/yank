// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import SwiftUI

enum CaptureSetupCopy {
    static func completionActionTitle(confirmedMethodCount: Int) -> String {
        confirmedMethodCount == 0 ? "Skip for Now" : "Continue"
    }
}

struct FirstRunSections: OptionSet, Equatable, Identifiable {
    let rawValue: Int
    var id: Int { rawValue }

    static let clipboard = FirstRunSections(rawValue: 1 << 0)
    static let methods = FirstRunSections(rawValue: 1 << 1)
    static let sync = FirstRunSections(rawValue: 1 << 2)
}

struct FirstRunSetupView: View {
    let sections: FirstRunSections
    @Bindable var settings: IOSSettings
    let onFinish: (_ finishedSetup: Bool) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var keyboardAdded = false
    @State private var openedKeyboardSettings = false

    private static let appIconSize: CGFloat = 68
    private static let appIconRadius: CGFloat = 16
    private static let wordmarkSize: CGFloat = 32
    private static let rowIconWidth: CGFloat = 28

    private var syncAvailable: Bool {
        CloudContainerProvisioning.isProvisioned(for: IOSCloudSyncController.containerID)
    }

    private var pasteEnabledBinding: Binding<Bool> {
        Binding(
            get: { settings.foregroundCaptureMode == .automatic },
            set: { enabled in
                IOSMotion.lightImpact(enabled: settings.hapticsEnabled)
                settings.setForegroundCaptureMode(enabled ? .automatic : .explicitOnly)
            }
        )
    }

    private var syncEnabledBinding: Binding<Bool> {
        Binding(
            get: { settings.syncEnabled },
            set: { enabled in
                IOSMotion.lightImpact(enabled: settings.hapticsEnabled)
                settings.syncEnabled = enabled
            }
        )
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    header
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: Space.lg, leading: 0, bottom: Space.sm, trailing: 0))
                }

                Section {
                    if sections.contains(.methods) {
                        keyboardRow
                    }
                    if sections.contains(.clipboard) {
                        pasteRow
                    }
                    if sections.contains(.sync) {
                        syncRow
                    }
                }
            }
            .listStyle(.insetGrouped)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                continueBar
            }
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                keyboardAdded = settings.confirmedCaptureMethods.contains(.keyboard)
            }
        }
        .presentationDragIndicator(.visible)
    }

    private var header: some View {
        VStack(spacing: Space.md) {
            AppIconMark(size: Self.appIconSize, cornerRadius: Self.appIconRadius)
            YankWordmark(size: Self.wordmarkSize, dotColor: settings.theme.color)
        }
        .frame(maxWidth: .infinity)
    }

    private var keyboardRow: some View {
        VStack(alignment: .leading, spacing: Space.sm) {
            HStack(spacing: Space.md) {
                Image(systemName: "keyboard")
                    .font(.yank(.title3))
                    .foregroundStyle(.tint)
                    .frame(width: Self.rowIconWidth)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: Space.xxs) {
                    Text("Add the keyboard")
                        .font(.yank(.body))
                    Text(openedKeyboardSettings && !keyboardAdded ? "Settings → Keyboards → Yank" : "Paste saved clips in any app")
                        .font(.yank(.footnote))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if keyboardAdded {
                    Menu {
                        Button("Open Settings") {
                            AppSettingsLink.open()
                        }
                        Button("Mark as Not Added", role: .destructive) {
                            IOSMotion.lightImpact(enabled: settings.hapticsEnabled)
                            settings.setCaptureMethod(.keyboard, confirmed: false)
                            withAnimation(IOSMotion.snappy(reduceMotion)) {
                                keyboardAdded = false
                                openedKeyboardSettings = false
                            }
                        }
                    } label: {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.yank(.title3))
                            .foregroundStyle(Color.yankSuccess)
                            .frame(minWidth: ControlTarget.touch, minHeight: ControlTarget.touch)
                    }
                    .transition(reduceMotion ? .opacity : .scale(scale: 0.7).combined(with: .opacity))
                    .accessibilityLabel("Added")
                    .accessibilityHint("Open Settings or change keyboard status")
                } else if !openedKeyboardSettings {
                    Button("Add") {
                        IOSMotion.lightImpact(enabled: settings.hapticsEnabled)
                        withAnimation(IOSMotion.snappy(reduceMotion)) {
                            openedKeyboardSettings = true
                        }
                        AppSettingsLink.open()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }

            if openedKeyboardSettings && !keyboardAdded {
                HStack(spacing: Space.sm) {
                    Button("Open Settings") {
                        AppSettingsLink.open()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .lineLimit(1)

                    Button("I Added It") {
                        IOSMotion.lightImpact(enabled: settings.hapticsEnabled)
                        settings.setCaptureMethod(.keyboard, confirmed: true)
                        withAnimation(IOSMotion.snappy(reduceMotion)) {
                            keyboardAdded = true
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .lineLimit(1)
                }
                .padding(.leading, Self.rowIconWidth + Space.md)
            }
        }
        .padding(.vertical, Space.xs)
        .animation(IOSMotion.snappy(reduceMotion), value: keyboardAdded)
        .animation(IOSMotion.snappy(reduceMotion), value: openedKeyboardSettings)
    }

    private var pasteRow: some View {
        HStack(spacing: Space.md) {
            Image(systemName: "doc.on.clipboard")
                .font(.yank(.title3))
                .foregroundStyle(.tint)
                .frame(width: Self.rowIconWidth)
                .accessibilityHidden(true)

            Toggle(isOn: pasteEnabledBinding) {
                VStack(alignment: .leading, spacing: Space.xxs) {
                    Text("Check clipboard on open")
                        .font(.yank(.body))
                    Text("iOS asks for paste permission")
                        .font(.yank(.footnote))
                        .foregroundStyle(.secondary)
                }
            }
            .disabled(settings.storageUnavailable)
        }
        .padding(.vertical, Space.xs)
    }

    private var syncRow: some View {
        HStack(spacing: Space.md) {
            Image(systemName: "icloud")
                .font(.yank(.title3))
                .foregroundStyle(.tint)
                .frame(width: Self.rowIconWidth)
                .accessibilityHidden(true)

            Toggle(isOn: syncEnabledBinding) {
                VStack(alignment: .leading, spacing: Space.xxs) {
                    Text("iCloud Sync")
                        .font(.yank(.body))
                    Text(syncAvailable ? "Keep clips across your devices" : "Available on signed-in devices")
                        .font(.yank(.footnote))
                        .foregroundStyle(.secondary)
                }
            }
            .disabled(settings.storageUnavailable || !syncAvailable || settings.syncRoute == .yourServer)
        }
        .padding(.vertical, Space.xs)
    }

    private var continueBar: some View {
        Button {
            IOSMotion.lightImpact(enabled: settings.hapticsEnabled)
            if sections.contains(.clipboard) && settings.foregroundCaptureMode == .undecided && !settings.storageUnavailable {
                settings.setForegroundCaptureMode(.explicitOnly)
            }
            onFinish(sections.contains(.methods))
        } label: {
            Text("Continue")
                .font(.yank(.headline))
                .foregroundStyle(settings.theme.onAccent)
                .frame(maxWidth: .infinity, minHeight: ControlTarget.touch)
                .background(settings.theme.color, in: Capsule())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, Space.xl)
        .padding(.top, Space.md)
        .padding(.bottom, Space.xl)
    }
}

struct AppIconMark: View {
    let size: CGFloat
    var cornerRadius: CGFloat = 14

    var body: some View {
        if let icon = Self.appIconImage {
            Image(uiImage: icon)
                .resizable()
                .scaledToFit()
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .strokeBorder(Color.yankSubtleBorder, lineWidth: Hairline.width)
                )
                .accessibilityHidden(true)
        } else {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(AppTheme.amber.color.gradient)
                .frame(width: size, height: size)
                .overlay {
                    YankBrandGlyph(size: size * 0.56)
                }
                .accessibilityHidden(true)
        }
    }

    private static var appIconImage: UIImage? {
        if let icons = Bundle.main.infoDictionary?["CFBundleIcons"] as? [String: Any],
           let primary = icons["CFBundlePrimaryIcon"] as? [String: Any],
           let files = primary["CFBundleIconFiles"] as? [String],
           let last = files.last,
           let image = UIImage(named: last) {
            return image
        }
        return UIImage(named: "AppIcon60x60") ?? UIImage(named: "AppIcon")
    }
}

extension HistoryView {
    var loadingState: some View {
        Color.clear
            .accessibilityElement()
            .accessibilityLabel("Loading clips")
    }

    var syncingState: some View {
        EmptyStateView(glyphOpacity: 0.85) {
            ProgressView()
            Text(store.syncClipsReceived.map(SyncCopy.receivedSoFar) ?? "Syncing your clips…")
                .font(.yank(.subheadline))
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Syncing your clips…")
        .accessibilityValue(store.syncClipsReceived.map(SyncCopy.receivedCount) ?? "")
    }

    func syncFailedState(message: String) -> some View {
        EmptyStateView(glyphOpacity: 0.85) {
            Text("Sync paused")
                .font(.yank(.headline))
            Text(message)
                .font(.yank(.footnote))
                .foregroundStyle(.secondary)
            if let onRetrySync {
                Button("Try Again") {
                    Task { await onRetrySync() }
                }
                .buttonStyle(.borderedProminent)
                .padding(.top, Space.xs)
            }
        }
        .accessibilityElement(children: .contain)
    }

    var readyEmptyState: some View {
        EmptyStateView(glyphOpacity: 0.85) {
            Text("No clips yet")
                .font(.yank(.headline))
            Text("Copy something or share to Yank.")
                .font(.yank(.subheadline))
                .foregroundStyle(.secondary)
            if let onReviewCaptureMethods {
                Button("Set Up", action: onReviewCaptureMethods)
                    .buttonStyle(.bordered)
                    .padding(.top, Space.xs)
            }
        }
    }

    var noMatchesState: some View {
        ContentUnavailableView.search(text: query)
    }

    var pendingDeleteState: some View {
        EmptyStateView {
            Text("Clip deleted")
                .font(.yank(.headline))
        }
    }
}
