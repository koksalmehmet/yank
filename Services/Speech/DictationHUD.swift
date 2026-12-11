// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
import Observation
import SwiftUI

/// What the dictation pill shows: that Yank is listening, how loud, and what to do next.
@MainActor
@Observable
final class DictationHUDModel {
    enum Phase: Equatable {
        /// `holding` is true while the Yank key is held down, false when dictation was started from the Dictate command.
        case listening(holding: Bool)
        case writing
        case message(String)
    }

    static let barCount = 20

    var phase: Phase = .listening(holding: false)
    var levels = [Float](repeating: 0, count: DictationHUDModel.barCount)

    func push(level: Float) {
        levels.removeFirst()
        levels.append(level)
    }
}

struct DictationHUDView: View {
    var model: DictationHUDModel

    private static let barWidth: CGFloat = 2
    private static let barSpacing: CGFloat = 2
    private static let barHeight: CGFloat = 16
    private static let minimumBar: CGFloat = 3
    private static let dotSize: CGFloat = 8
    private static let hintOpacity = 0.6

    var body: some View {
        HStack(spacing: Space.md) {
            switch model.phase {
            case let .listening(holding):
                Circle().fill(Color.yankDanger).frame(width: Self.dotSize, height: Self.dotSize)
                    .accessibilityHidden(true)
                bars
                Text("Listening")
                Text(holding ? "Release to insert · esc cancels" : "Run Dictate again to insert · esc cancels")
                    .opacity(Self.hintOpacity)
            case .writing:
                ProgressView().controlSize(.small).accessibilityHidden(true)
                Text("Writing…")
            case let .message(text):
                Text(text)
            }
        }
        .font(.system(size: TypeScale.body, weight: .medium))
        .foregroundStyle(.white)
        .padding(.horizontal, Space.xl)
        .frame(height: 40)
        .background(Color.black.opacity(0.85), in: Capsule())
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityText)
    }

    private var bars: some View {
        HStack(spacing: Self.barSpacing) {
            ForEach(Array(model.levels.enumerated()), id: \.offset) { _, level in
                RoundedRectangle(cornerRadius: Self.barWidth / 2)
                    .frame(width: Self.barWidth, height: max(Self.minimumBar, CGFloat(level) * Self.barHeight))
            }
        }
        .frame(height: Self.barHeight)
        .accessibilityHidden(true)
    }

    private var accessibilityText: String {
        switch model.phase {
        case .listening(holding: true): "Listening. Release to insert. Escape cancels."
        case .listening(holding: false): "Listening. Run Dictate again to insert. Escape cancels."
        case .writing: "Writing"
        case let .message(text): text
        }
    }
}

/// The pill at the bottom of the screen while Yank listens for dictation.
@MainActor
final class DictationHUD {
    private static let bottomInset: CGFloat = 40
    private static let messageTime: Duration = .seconds(3)

    private let model = DictationHUDModel()
    private var panel: NSPanel?
    private var hideTask: Task<Void, Never>?

    func show(_ phase: DictationHUDModel.Phase) {
        hideTask?.cancel()
        model.phase = phase
        if case .listening = phase { model.levels = [Float](repeating: 0, count: DictationHUDModel.barCount) }
        if panel == nil { makePanel() }
        place()
        panel?.orderFrontRegardless()
        if case .message = phase {
            hideTask = Task { [weak self] in
                do { try await Task.sleep(for: Self.messageTime) } catch { return }
                self?.hide()
            }
        }
    }

    func push(level: Float) {
        model.push(level: level)
    }

    func hide() {
        hideTask?.cancel()
        panel?.orderOut(nil)
        panel = nil
    }

    private func makePanel() {
        let host = NSHostingView(rootView: DictationHUDView(model: model))
        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.contentView = host
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .statusBar
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        self.panel = panel
    }

    private func place() {
        guard let panel, let host = panel.contentView else { return }
        let size = host.fittingSize
        let pointer = NSEvent.mouseLocation
        guard let frame = (NSScreen.screens.first { $0.frame.contains(pointer) } ?? NSScreen.main)?.visibleFrame else {
            return
        }
        panel.setFrame(NSRect(x: frame.midX - size.width / 2, y: frame.minY + Self.bottomInset,
                              width: size.width, height: size.height), display: true)
    }
}
