// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
import SwiftUI

/// The call as it is recorded: its name, how long it has run, and who said what.
struct MeetingLiveView: View {
    var recorder: MeetingRecorder
    let stop: () -> Void

    private static let width: CGFloat = 640
    private static let height: CGFloat = 420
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
        .frame(width: Self.width, height: Self.height)
        .background(Color.yankSurface)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Recording a call")
    }

    private var header: some View {
        HStack(spacing: Space.md) {
            Circle().fill(Color.yankDanger).frame(width: Self.dotSize, height: Self.dotSize)
                .accessibilityHidden(true)
            Text(recorder.title).font(.system(size: TypeScale.input, weight: .semibold)).lineLimit(1)
            Spacer(minLength: Space.md)
            Text(Self.clock(recorder.elapsed))
                .font(.system(size: TypeScale.body).monospacedDigit())
                .foregroundStyle(.secondary)
                .accessibilityLabel("Recorded \(Self.spoken(recorder.elapsed))")
            Button(action: stop) { Label("Stop", systemImage: "stop.fill") }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .tint(AppTheme.active.color)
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
                                .font(.system(size: TypeScale.caption, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .frame(width: Self.speakerWidth, alignment: .leading)
                            Text(line.text).font(.system(size: TypeScale.body)).frame(maxWidth: .infinity, alignment: .leading)
                            Text(Self.clock(line.seconds))
                                .font(.system(size: TypeScale.caption).monospacedDigit())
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

/// Starts and stops the recording of a call, and shows it in a panel in the middle of the screen while it runs.
@MainActor
final class MeetingPanelPresenter {
    private static let topShare: CGFloat = 0.64

    private let recorder: MeetingRecorder
    private let saved: SavedPanelPresenter
    private let hud = YankActionHUD()
    private var panel: LauncherPanel?

    init(recorder: MeetingRecorder, saved: SavedPanelPresenter) {
        self.recorder = recorder
        self.saved = saved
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
        show()
    }

    var isInProgress: Bool { recorder.isInProgress }

    /// Ends the call that is being recorded or finished because the app is quitting, and keeps it in Saved.
    func finishForQuit() async {
        await recorder.finishForQuit()
        close()
    }

    private func stop() async {
        let meeting = await recorder.stop()
        close()
        if let meeting {
            saved.open(meeting)
        } else if let message = recorder.message {
            hud.show(.init(message: message), on: nil)
        }
    }

    private func show() {
        let view = MeetingLiveView(recorder: recorder, stop: { [weak self] in self?.toggle() })
        let hosting = NSHostingView(rootView: view)
        let size = hosting.fittingSize
        let pointer = NSEvent.mouseLocation
        guard let frame = (NSScreen.screens.first { $0.frame.contains(pointer) } ?? NSScreen.main)?.visibleFrame else {
            return
        }
        let origin = NSPoint(x: frame.midX - size.width / 2, y: frame.minY + frame.height * Self.topShare - size.height)
        let panel = LauncherPanel(contentRect: NSRect(origin: origin, size: size),
                                  styleMask: [.borderless, .nonactivatingPanel], accessibilityTitle: "Recording a call")
        panel.installContent(hosting)
        panel.orderFrontRegardless()
        self.panel = panel
    }

    private func close() {
        panel?.orderOut(nil)
        panel = nil
    }
}
