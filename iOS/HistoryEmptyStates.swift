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

    @State private var keyboardWorks = AppGroupContainer.keyboardSeen
    @State private var tryText = ""

    private static let stepNumberWidth: CGFloat = 20
    private static let stepSpacing: CGFloat = 14
    private static let tryFieldHeight: CGFloat = 48
    private static let keyboardPollInterval: Duration = .seconds(1)

    private let steps: [LocalizedStringKey] = [
        "Open Settings, then **Keyboards**",
        "Turn on **Yank** and **Allow Full Access**",
        "Come back and try it below"
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Paste from Yank in any app")
                .font(.yank(.title, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
                .padding(.top, Space.xxxl)
            VStack(alignment: .leading, spacing: Space.xxl) {
                ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                    HStack(alignment: .firstTextBaseline, spacing: Self.stepSpacing) {
                        Text("\(index + 1)")
                            .foregroundStyle(.secondary)
                            .frame(width: Self.stepNumberWidth, alignment: .leading)
                            .accessibilityHidden(true)
                        Text(step)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            .font(.yank(.body))
            .padding(.top, Space.xxxl + Space.md)
            tryField
                .padding(.top, Space.xxxl + Space.md)
            Spacer(minLength: Space.xxxl)
            buttons
        }
        .padding(.horizontal, Space.xxxl)
        .padding(.bottom, Space.xxxl)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(.systemBackground))
        .presentationDetents([.large])
        .task { await watchForKeyboard() }
    }

    private var tryField: some View {
        TextField("Try the Yank keyboard here", text: $tryText)
            .font(.yank(.body))
            .padding(.horizontal, Space.xl)
            .frame(minHeight: Self.tryFieldHeight)
            .background(Color.yankSubtleFill, in: RoundedRectangle(cornerRadius: IOSMetric.controlRadius, style: .continuous))
    }

    private var buttons: some View {
        VStack(spacing: Space.md) {
            if keyboardWorks {
                Button { finish(setupDone: true) } label: {
                    primaryLabel("Done")
                }
                .buttonStyle(.plain)
            } else {
                Button {
                    IOSMotion.lightImpact(enabled: settings.hapticsEnabled)
                    AppSettingsLink.openAppSettings()
                } label: {
                    primaryLabel("Open Settings")
                }
                .buttonStyle(.plain)
                Button { finish(setupDone: false) } label: {
                    Text("Later")
                        .font(.yank(.body, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(maxWidth: .infinity, minHeight: IOSMetric.primaryButtonHeight)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func primaryLabel(_ title: String) -> some View {
        Text(title)
            .font(.yank(.body, weight: .semibold))
            .foregroundStyle(Color.yankAmberInk)
            .frame(maxWidth: .infinity, minHeight: IOSMetric.primaryButtonHeight)
            .background(Color.yankAmber, in: RoundedRectangle(cornerRadius: IOSMetric.controlRadius, style: .continuous))
    }

    /// The keyboard cannot be listed from the app, so it marks the shared container the first time it appears.
    private func watchForKeyboard() async {
        while !keyboardWorks, !Task.isCancelled {
            try? await Task.sleep(for: Self.keyboardPollInterval)
            if AppGroupContainer.keyboardSeen {
                settings.setCaptureMethod(.keyboard, confirmed: true)
                keyboardWorks = true
                IOSMotion.successFeedback(enabled: settings.hapticsEnabled)
            }
        }
    }

    /// Clips are saved from the clipboard until the owner of the phone turns on Pause in Settings.
    private func finish(setupDone: Bool) {
        if sections.contains(.clipboard) && settings.foregroundCaptureMode == .undecided && !settings.storageUnavailable {
            settings.setForegroundCaptureMode(.automatic)
        }
        onFinish(setupDone && sections.contains(.methods))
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
                Button("Try again") {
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
            Text(emptyMessage)
                .font(.yank(.headline))
                .multilineTextAlignment(.center)
            if let onReviewCaptureMethods, settings.foregroundCaptureMode == .undecided {
                Button("Set up", action: onReviewCaptureMethods)
                    .buttonStyle(.bordered)
                    .padding(.top, Space.xs)
            }
        }
    }

    private var emptyMessage: String {
        switch settings.foregroundCaptureMode {
        case .automatic:
            "Copy something. It shows up here."
        case .explicitOnly:
            "Paused. New copies are not kept."
        case .undecided:
            "Set up how Yank saves clips."
        }
    }

    var noMatchesState: some View {
        EmptyStateView(glyphOpacity: 0.85) {
            Text("No clips match “\(appliedQuery)”.")
                .font(.yank(.headline))
                .multilineTextAlignment(.center)
        }
    }

    var pendingDeleteState: some View {
        EmptyStateView {
            Text(IOSDeletedClipWords.message(for: store.pendingDeletion?.items ?? []))
                .font(.yank(.headline))
        }
    }
}
