// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import CoreHaptics
import OSLog

/// A crisp tap under the finger for each key, played straight through Core Haptics the way Hex's key ticks are
/// (Hex, MIT, see NOTICE). One transient pattern is built once and replayed. The system allows keyboard haptics
/// only with Full Access, so `isEnabled` is set only when the keyboard has it. Core Haptics calls its handlers on
/// its own queue, so each handler is `@Sendable` and hops to the main actor before it touches the engine state.
@MainActor
final class KeyboardKeyHaptics {
    static let shared = KeyboardKeyHaptics()

    private static let intensity: Float = 0.75
    private static let sharpness: Float = 0.85
    /// The pause after a failed rebuild before another try, so an unavailable haptic server never stalls typing.
    private static let failureCooldown: TimeInterval = 0.5

    private let log = Logger(subsystem: "com.thepatientzero.yank.keyboard", category: "haptics")
    private let supportsHaptics = CHHapticEngine.capabilitiesForHardware().supportsHaptics
    private var engine: CHHapticEngine?
    private var player: (any CHHapticPatternPlayer)?
    private var needsStart = true
    private var lastFailureAt: TimeInterval = -.infinity

    var isEnabled = false

    /// Warms the engine when the keyboard appears, so the first key is not late.
    func prepare() {
        guard isEnabled, supportsHaptics, buildIfNeeded(), needsStart, let engine else { return }
        needsStart = false
        engine.start { @Sendable [weak self] error in
            guard error != nil else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.needsStart = true } }
        }
    }

    func tick() {
        guard isEnabled, supportsHaptics else { return }
        if play() { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastFailureAt >= Self.failureCooldown else { return }
        tearDown()
        if !play() {
            lastFailureAt = now
            tearDown()
        }
    }

    /// Lets go of the engine, so a hidden keyboard costs nothing.
    func tearDown() {
        player = nil
        engine?.stop(completionHandler: nil)
        engine = nil
        needsStart = true
    }

    private func play() -> Bool {
        guard buildIfNeeded(), let engine, let player else { return false }
        do {
            if needsStart {
                try engine.start()
                needsStart = false
            }
            try player.start(atTime: CHHapticTimeImmediate)
            return true
        } catch {
            log.debug("A key haptic could not play.")
            needsStart = true
            return false
        }
    }

    private func buildIfNeeded() -> Bool {
        if engine != nil, player != nil { return true }
        do {
            let created = try CHHapticEngine()
            created.playsHapticsOnly = true
            created.isAutoShutdownEnabled = true
            created.stoppedHandler = { @Sendable [weak self] _ in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.needsStart = true } }
            }
            created.resetHandler = { @Sendable [weak self] in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.tearDown() } }
            }
            let event = CHHapticEvent(
                eventType: .hapticTransient,
                parameters: [
                    CHHapticEventParameter(parameterID: .hapticIntensity, value: Self.intensity),
                    CHHapticEventParameter(parameterID: .hapticSharpness, value: Self.sharpness)
                ],
                relativeTime: 0
            )
            player = try created.makePlayer(with: CHHapticPattern(events: [event], parameters: []))
            engine = created
            needsStart = true
            return true
        } catch {
            log.debug("The key haptic engine could not be built.")
            return false
        }
    }
}
