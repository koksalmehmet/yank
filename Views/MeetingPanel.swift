// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
import SwiftUI

/// The call as it is recorded: its name, how long it has run, and who said what.
struct MeetingLiveView: View {
    var recorder: MeetingRecorder
    let stop: () -> Void

    let height: CGFloat
    private static let speakerWidth: CGFloat = 72
    private static let timeWidth: CGFloat = 48
    private static let dotSize: CGFloat = 8
    private static let secondsPerMinute = 60

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if recorder.phase == .writing {
                VStack(spacing: Space.md) {
                    ProgressView().controlSize(.small)
                    Text("Writing the notes…").foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                transcript
            }
        }
        .frame(height: height)
        .background(Color.yankSurface)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Recording a call")
    }

    private var header: some View {
        HStack(spacing: Space.md) {
            Circle().fill(Color.yankDanger).frame(width: Self.dotSize, height: Self.dotSize)
                .accessibilityHidden(true)
            Text(recorder.title).font(.yankHeading(TypeScale.title))
                .tracking(-TypeScale.title * 0.02)
                .lineLimit(1)
            Spacer(minLength: Space.md)
            Text(Self.clock(recorder.elapsed))
                .font(.yankBody(TypeScale.body).monospacedDigit())
                .foregroundStyle(.secondary)
                .accessibilityLabel("Recorded \(Self.spoken(recorder.elapsed))")
            Button(action: stop) { Label("Stop", systemImage: "stop.fill") }
                .buttonStyle(YankButtonStyle(role: .primary))
                .disabled(recorder.phase != .recording)
        }
        .padding(Space.lg)
    }

    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(recorder.lines) { line in
                        HStack(alignment: .firstTextBaseline, spacing: Space.lg) {
                            Text(line.speaker)
                                .font(.yankBody(TypeScale.caption, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .frame(width: Self.speakerWidth, alignment: .leading)
                            Text(line.text).font(.yankBody(TypeScale.body)).frame(maxWidth: .infinity, alignment: .leading)
                            Text(Self.clock(line.seconds))
                                .font(.yankBody(TypeScale.caption).monospacedDigit())
                                .foregroundStyle(.secondary)
                                .frame(width: Self.timeWidth, alignment: .trailing)
                        }
                        .padding(.horizontal, Space.lg)
                        .padding(.vertical, Space.sm)
                        .id(line.id)
                        .accessibilityElement(children: .combine)
                    }
                }
            }
            .onChange(of: recorder.lines.last?.id) { _, last in
                if let last { withAnimation { proxy.scrollTo(last, anchor: .bottom) } }
            }
        }
    }

    private static func clock(_ seconds: TimeInterval) -> String {
        let whole = Int(seconds)
        return String(format: "%d:%02d", whole / secondsPerMinute, whole % secondsPerMinute)
    }

    private static func spoken(_ seconds: TimeInterval) -> String {
        let whole = Int(seconds)
        return "\(whole / secondsPerMinute) minutes \(whole % secondsPerMinute) seconds"
    }
}

@MainActor
final class MeetingPanelPresenter {
    private static let callPoll = Duration.seconds(3)

    let recorder: MeetingRecorder
    private let saved: SavedPanelPresenter
    private let present: @MainActor () -> Void
    private let hud = YankActionHUD()
    private var callTask: Task<Void, Never>?

    init(recorder: MeetingRecorder, saved: SavedPanelPresenter, present: @escaping @MainActor () -> Void) {
        self.recorder = recorder
        self.saved = saved
        self.present = present
        if #available(macOS 14.2, *) { watchCalls() }
    }

    isolated deinit { callTask?.cancel() }

    @available(macOS 14.2, *)
    private func watchCalls() {
        callTask = Task { [weak self] in
            var offered: MeetingCallDetection.Call?
            while !Task.isCancelled {
                do { try await Task.sleep(for: Self.callPoll) } catch { return }
                guard let call = MeetingCallDetection.currentCall() else {
                    offered = nil
                    continue
                }
                guard let self, !isInProgress, !AppLockController.shared.isLocked, call != offered else { continue }
                offered = call
                let title = recorder.calendarTitle(at: .now) ?? call.name
                hud.show(.init(message: title, action: .init(title: "Record call", run: { [weak self] in
                    guard self?.isInProgress == false else { return }
                    self?.toggle()
                })), on: nil)
            }
        }
    }

    /// Starts recording a call, or stops it when one is being recorded.
    func toggle() {
        switch recorder.phase {
        case .idle: Task { await start() }
        case .recording: Task { await stop() }
        case .writing: break
        }
    }

    private func start() async {
        guard await recorder.start() else {
            if let message = recorder.message { hud.show(.init(message: message), on: nil) }
            return
        }
        present()
    }

    var isInProgress: Bool { recorder.isInProgress }

    /// Ends the call that is being recorded or finished because the app is quitting, and keeps it in Saved.
    func finishForQuit() async {
        await recorder.finishForQuit()
    }

    private func stop() async {
        let meeting = await recorder.stop()
        if let meeting {
            saved.open(meeting)
        } else if let message = recorder.message {
            hud.show(.init(message: message), on: nil)
        }
    }

}
