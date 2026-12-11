// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
import SwiftUI

struct YankSyncHoldButton: View {
    private enum Input {
        case pointer, keyboard
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled
    @FocusState private var focused: Bool
    @State private var holdInput: Input?
    @State private var holdTask: Task<Void, Never>?
    @State private var progress: CGFloat = 0
    @State private var pointerCancelled = false
    @GestureState private var pointerDown = false

    private static let duration = 0.9
    let action: () -> Void

    var body: some View {
        Button("Hold: I saved it") {}
            .buttonStyle(.borderedProminent)
            .tint(AppTheme.active.color)
            .foregroundStyle(AppTheme.active.onAccent)
            .focused($focused)
            .overlay {
                GeometryReader { geometry in
                    Rectangle()
                        .fill(.primary.opacity(0.2))
                        .frame(width: geometry.size.width * progress)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .clipShape(.rect(cornerRadius: Radius.sm))
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .overlay { pointerTarget }
            .accessibilityHint("Hold Space or press and hold for 0.9 seconds to confirm you saved the recovery key. Choose Confirm saved to confirm without holding.")
            .accessibilityAction(named: "Confirm saved") { confirmSaved() }
            .onKeyPress(.return, phases: .all) { _ in .handled }
            .onKeyPress(.space, phases: .all) { press in
                if press.phase == .down { start(.keyboard) }
                if press.phase == .up, holdInput == .keyboard { reset() }
                return .handled
            }
            .onChange(of: pointerDown) { _, down in
                if !down {
                    if holdInput == .pointer { reset() }
                    pointerCancelled = false
                }
            }
            .onChange(of: focused) { _, focused in
                if !focused { cancel() }
            }
            .onChange(of: isEnabled) { _, enabled in
                if !enabled { cancel() }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
                cancel()
            }
            .onDisappear(perform: cancel)
    }

    private var pointerTarget: some View {
        GeometryReader { geometry in
            let bounds = CGRect(origin: .zero, size: geometry.size)
            Color.clear
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0)
                    .updating($pointerDown) { _, down, _ in down = true }
                    .onChanged { value in
                        if bounds.contains(value.location) {
                            if !pointerCancelled {
                                focused = true
                                start(.pointer)
                            }
                        } else {
                            pointerCancelled = true
                            if holdInput == .pointer { reset() }
                        }
                    }
                    .onEnded { _ in
                        if holdInput == .pointer { reset() }
                    })
                .accessibilityHidden(true)
        }
    }

    private func start(_ input: Input) {
        guard isEnabled, holdInput == nil else { return }
        holdInput = input
        withAnimation(reduceMotion ? nil : .linear(duration: Self.duration)) { progress = 1 }
        holdTask = Task {
            do {
                try await Task.sleep(for: .seconds(Self.duration))
            } catch is CancellationError {
                return
            } catch {
                Log.app.error("Could not time the recovery key confirmation: \(error.localizedDescription)")
                reset()
                return
            }
            guard !Task.isCancelled else { return }
            confirm()
        }
    }

    private func confirm() {
        guard isEnabled, holdInput != nil else { return }
        confirmSaved()
    }

    private func confirmSaved() {
        guard isEnabled else { return }
        cancel()
        Feedback.emit(.pin, allowsSound: false)
        action()
    }

    private func reset() {
        holdTask?.cancel()
        holdTask = nil
        holdInput = nil
        withAnimation(nil) { progress = 0 }
    }

    private func cancel() {
        pointerCancelled = pointerDown
        reset()
    }
}
