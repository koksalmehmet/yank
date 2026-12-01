// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation
import IOKit.pwr_mgt

@MainActor
final class LauncherKeepAwake {
    nonisolated enum Interval: Sendable {
        case oneHour
        case threeHours
        case indefinite

        func deadline(from start: ContinuousClock.Instant) -> ContinuousClock.Instant? {
            switch self {
            case .oneHour: start.advanced(by: .seconds(3_600))
            case .threeHours: start.advanced(by: .seconds(10_800))
            case .indefinite: nil
            }
        }
    }

    struct Running {
        let deadline: ContinuousClock.Instant?

        var countdown: String {
            Self.countdown(until: deadline, now: .now)
        }

        static func countdown(until deadline: ContinuousClock.Instant?, now: ContinuousClock.Instant) -> String {
            guard let deadline else { return "∞" }
            return LauncherTimers.Running.countdown(until: deadline, now: now)
        }
    }

    private let onChange: @MainActor (Running?) -> Void
    private let onExpiry: @MainActor () -> Void
    private var assertion: IOPMAssertionID?
    private var task: Task<Void, Never>?
    private(set) var running: Running?

    init(onChange: @escaping @MainActor (Running?) -> Void, onExpiry: @escaping @MainActor () -> Void) {
        self.onChange = onChange
        self.onExpiry = onExpiry
    }

    isolated deinit {
        task?.cancel()
        _ = releaseAssertion()
    }

    func start(_ interval: Interval) -> Bool {
        if assertion == nil {
            var newAssertion = IOPMAssertionID()
            let status = IOPMAssertionCreateWithName(
                kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn), "Yank: Keep Display Awake" as CFString, &newAssertion
            )
            guard status == kIOReturnSuccess else {
                Log.app.warning("Could not prevent the display from sleeping.")
                return false
            }
            assertion = newAssertion
        }
        task?.cancel()
        task = nil
        let deadline = interval.deadline(from: .now)
        let current = Running(deadline: deadline)
        running = current
        if let deadline {
            task = Task { [weak self] in
                do {
                    try await Task.sleep(until: deadline, clock: .continuous)
                    guard !Task.isCancelled else { return }
                    self?.expire()
                } catch is CancellationError {
                    return
                } catch {
                    Log.app.warning("Could not wait for Keep Awake to end.")
                    self?.expire()
                }
            }
        }
        onChange(current)
        return true
    }

    @discardableResult
    func stop() -> Bool {
        guard assertion != nil else { return true }
        guard releaseAssertion() else { return false }
        task?.cancel()
        task = nil
        running = nil
        onChange(nil)
        return true
    }

    private func expire() {
        task = nil
        guard releaseAssertion() else { return }
        running = nil
        onChange(nil)
        onExpiry()
    }

    private func releaseAssertion() -> Bool {
        guard let assertion else { return true }
        guard IOPMAssertionRelease(assertion) == kIOReturnSuccess else {
            Log.app.warning("Could not release the launcher display sleep assertion.")
            return false
        }
        self.assertion = nil
        return true
    }
}
