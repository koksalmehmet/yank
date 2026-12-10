// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import SwiftUI

/// Shown when the keyboard opens Yank to turn dictation on: says whether the microphone is on, and where to go
/// next.
struct IOSDictationReadyView: View {
    var session: IOSDictationSession
    @State private var downloads = IOSSpeechDownloads()
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: Space.xxl) {
            Image(systemName: session.phase == .off ? "mic.slash" : "mic.fill")
                .font(.system(size: IOSMetric.emptyIconSize))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            if session.phase == .off {
                Text(session.message ?? "Dictation is off.")
                    .multilineTextAlignment(.center)
                if let model = firstModel {
                    let size = ByteCountFormatter.string(fromByteCount: model.bytes, countStyle: .file)
                    if downloads.activeID == model.id {
                        ProgressView(value: Double(downloads.receivedBytes), total: Double(model.bytes))
                        Button("Cancel download", action: downloads.cancel)
                    } else {
                        Button("Download \(size)") {
                            downloads.start(model, store: IOSSpeechModels.store) { _ in
                                Task { await session.warmUp() }
                            }
                        }
                    }
                    if let problem = downloads.problem { Text(problem).foregroundStyle(Color.yankDanger) }
                }
            } else {
                Text("Dictation is on. Go back to what you were typing and tap the mic.")
                    .multilineTextAlignment(.center)
            }
            Button("Done") { dismiss() }
                .buttonStyle(.borderedProminent)
        }
        .padding(Space.xxxl)
        .presentationDetents([.medium])
    }

    private var firstModel: SpeechCatalogueEntry? {
        let store = IOSSpeechModels.store
        guard !store.installed().contains(where: \.transcribes), let catalogue = store.catalogue else { return nil }
        return catalogue.entry(catalogue.defaults.phone)
    }
}

struct IOSDictateToComputerView: View {
    let runtime: IOSAppRuntime
    @Environment(\.dismiss) private var dismiss
    @State private var selectedID = ""
    @State private var recordingHere = false
    @State private var starting = false
    @State private var startingTask: Task<Void, Never>?
    @State private var openedMicrophone = false

    private var computers: [SyncDeviceRecord] { runtime.serverSync?.computers ?? [] }
    private var session: IOSDictationSession { runtime.dictation }
    private var recording: Bool { recordingHere && session.phase == .recording }
    private var writing: Bool { recordingHere && session.phase == .writing }
    private var canDiscover: Bool { runtime.isForeground && !computers.isEmpty }

    var body: some View {
        Form {
            Picker("Type on", selection: $selectedID) {
                ForEach(computers, id: \.id) { device in
                    Text(device.name.value).tag(Wire.hex(device.id))
                }
            }
            .disabled(starting || recording || writing)
            if writing {
                ProgressView("Writing…")
            } else if recording {
                Button("Stop and send", action: session.stop)
            } else {
                Button("Record", action: record)
                    .disabled(starting || selectedID.isEmpty || session.phase == .recording || session.phase == .writing)
            }
            if let message = session.message {
                Text(message).foregroundStyle(.secondary)
            }
        }
        .scrollContentBackground(.hidden)
        .background(Color.yankSurface)
        .navigationTitle("Dictate to a computer")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() }.disabled(writing) }
        }
        .interactiveDismissDisabled(starting || recording || writing)
        .onChange(of: computers.map(\.id), initial: true) { _, devices in
            if !devices.contains(where: { Wire.hex($0) == selectedID }) {
                selectedID = devices.first.map(Wire.hex) ?? ""
            }
        }
        .onChange(of: canDiscover, initial: true) { _, active in
            runtime.updateTypingDiscovery(visible: active)
        }
        .onDisappear {
            runtime.updateTypingDiscovery(visible: false)
            startingTask?.cancel()
            if recording || writing { session.cancel() }
            if openedMicrophone { session.shutDown() }
        }
    }

    private func record() {
        starting = true
        let shouldOpenMicrophone = session.phase == .off
        let target = selectedID
        startingTask = Task {
            defer { starting = false }
            guard await session.warmUp() else { return }
            guard !Task.isCancelled else {
                if shouldOpenMicrophone { session.shutDown() }
                return
            }
            if shouldOpenMicrophone { openedMicrophone = true }
            recordingHere = true
            session.start(job: UUID(), to: target)
        }
    }
}
