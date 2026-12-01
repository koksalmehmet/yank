// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

public struct LauncherUsage: Codable, Equatable, Sendable {
    struct Entry: Codable, Equatable, Sendable {
        var weight: Double
        var lastUsed: Date
    }

    struct ApplicationLaunch: Codable, Equatable, Sendable {
        let count: Int
        let lastUsed: Date
    }

    static func actionID(_ action: LauncherCommand.Action, for command: LauncherCommand.ID) -> LauncherCommand.ID {
        .init(provider: "actions", name: "\(command.storageKey)/\(action.id)")
    }

    func rankedActions(
        _ actions: [LauncherCommand.Action], for command: LauncherCommand.ID, at now: Date
    ) -> [LauncherCommand.Action] {
        actions.enumerated().sorted { lhs, rhs in
            let left = weight(of: Self.actionID(lhs.element, for: command), at: now)
            let right = weight(of: Self.actionID(rhs.element, for: command), at: now)
            return left == right ? lhs.offset < rhs.offset : left > right
        }.map(\.element)
    }

    static let halfLife: TimeInterval = 30 * 24 * 60 * 60
    static let forgottenBelow = 1.0 / 256

    private(set) var entries: [String: Entry] = [:]
    private var applicationLaunches: [String: ApplicationLaunch]?

    public init() {}

    subscript(id: LauncherCommand.ID) -> Entry? {
        get { entries[id.storageKey] }
        set { entries[id.storageKey] = newValue }
    }

    public func lastUsed(_ id: LauncherCommand.ID) -> Date? { entries[id.storageKey]?.lastUsed }

    func applicationLaunch(_ id: LauncherCommand.ID) -> ApplicationLaunch? {
        applicationLaunches?[id.storageKey] ?? lastUsed(Self.actionID(.open, for: id)).map {
            ApplicationLaunch(count: 1, lastUsed: $0)
        }
    }

    mutating func recordApplicationLaunch(of id: LauncherCommand.ID, at now: Date) {
        let previous = max(0, applicationLaunch(id)?.count ?? 0)
        let count = previous == .max ? previous : previous + 1
        var launches = applicationLaunches ?? [:]
        launches[id.storageKey] = ApplicationLaunch(count: count, lastUsed: now)
        applicationLaunches = launches
    }

    public var hasValidWeights: Bool {
        entries.values.allSatisfy { $0.weight.isFinite && $0.weight >= 0 }
    }

    public func weight(of id: LauncherCommand.ID, at now: Date) -> Double {
        guard let entry = entries[id.storageKey] else { return 0 }
        return Self.faded(entry, at: now)
    }

    public mutating func recordUse(of id: LauncherCommand.ID, at now: Date) {
        let earlier = entries[id.storageKey].map { Self.faded($0, at: now) } ?? 0
        entries[id.storageKey] = Entry(weight: earlier + 1, lastUsed: now)
    }

    public mutating func forgetFaded(at now: Date) {
        entries = entries.filter { Self.faded($0.value, at: now) >= Self.forgottenBelow }
    }

    private static func faded(_ entry: Entry, at now: Date) -> Double {
        // A clock set back must not make an old use count for more than it did.
        let elapsed = max(0, now.timeIntervalSince(entry.lastUsed))
        return entry.weight * pow(0.5, elapsed / halfLife)
    }
}
