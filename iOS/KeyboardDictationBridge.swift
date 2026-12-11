// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

// The hand-off between the keyboard and the app's warm dictation session follows the design of Hex's
// KeyboardBridge (https://github.com/anomalyco/hex, MIT, see NOTICE): small JSON values in the App Group.

import Foundation

/// What the app's dictation session is doing, as the keyboard sees it.
enum DictationState: String, Codable, Sendable {
    case offline
    case ready
    case recording
    case transcribing
    case failed
}

enum DictationCommandKind: String, Codable, Sendable {
    case start
    case stop
    case cancel
}

/// One request from the keyboard to the app. A job id ties a command to the result it produces.
struct DictationCommand: Codable, Equatable, Sendable {
    let id: UUID
    let kind: DictationCommandKind
    let jobID: UUID
    let sentAt: TimeInterval
}

/// What the app publishes about its session. The text of a finished job stays until the keyboard has taken it
/// or `resultLifetime` has passed.
struct DictationSnapshot: Codable, Equatable, Sendable {
    static let offline = DictationSnapshot(state: .offline, jobID: nil, resultID: nil, text: nil, message: nil,
                                           startedAt: nil, updatedAt: 0)

    /// A session that has not published for this long is gone, as when iOS ended the app.
    static let heartbeatLifetime: TimeInterval = 4
    /// A finished dictation nobody took is dropped after this long.
    static let resultLifetime: TimeInterval = 60

    var state: DictationState
    var jobID: UUID?
    var resultID: UUID?
    var text: String?
    var message: String?
    var startedAt: TimeInterval?
    var updatedAt: TimeInterval
    /// How loud the microphone is while recording, 0 to 1, so the keyboard can draw the waveform.
    var level: Float?

    func isAlive(at now: TimeInterval) -> Bool {
        state != .offline && now - updatedAt <= Self.heartbeatLifetime
    }

    func hasResult(at now: TimeInterval) -> Bool {
        resultID != nil && text != nil && now - updatedAt <= Self.resultLifetime
    }
}

/// A place dictated words can go besides the field the keyboard is in: a computer the person has paired.
struct DictationDestination: Codable, Equatable, Identifiable, Sendable {
    struct LANTag: Codable, Equatable, Sendable {
        let value: String
        let validFrom: Date
        let validUntil: Date
    }

    let id: String
    let name: String
    /// The system symbol that stands for the computer in the "Type on" list.
    let symbol: String?
    let lanTags: [LANTag]?

    func isNearby(sightedTags: Set<String>, at now: Date) -> Bool {
        lanTags?.contains { $0.validFrom <= now && now < $0.validUntil && sightedTags.contains($0.value) } == true
    }
}

/// The App Group values the keyboard and the app share for dictation.
struct KeyboardDictationBridge: @unchecked Sendable {
    private enum Key {
        static let command = "yank.dictation.command"
        static let snapshot = "yank.dictation.snapshot"
        static let consumed = "yank.dictation.consumedResult"
        static let fullAccess = "yank.keyboard.fullAccess"
        static let fullAccessAt = "yank.keyboard.fullAccessAt"
        static let destinations = "yank.dictation.destinations"
        static let destination = "yank.dictation.destination"
        static let lanSightings = "yank.dictation.lanSightings"
    }

    private let defaults: UserDefaults?

    init() {
        defaults = UserDefaults(suiteName: AppGroupContainer.identifier)
    }

    func send(_ kind: DictationCommandKind, jobID: UUID, now: TimeInterval = Date().timeIntervalSince1970) throws {
        let command = DictationCommand(id: UUID(), kind: kind, jobID: jobID, sentAt: now)
        defaults?.set(try JSONEncoder().encode(command), forKey: Key.command)
    }

    func latestCommand() throws -> DictationCommand? {
        guard let data = defaults?.data(forKey: Key.command) else { return nil }
        return try JSONDecoder().decode(DictationCommand.self, from: data)
    }

    func publish(_ snapshot: DictationSnapshot) throws {
        defaults?.set(try JSONEncoder().encode(snapshot), forKey: Key.snapshot)
    }

    func snapshot() throws -> DictationSnapshot {
        guard let data = defaults?.data(forKey: Key.snapshot) else { return .offline }
        return try JSONDecoder().decode(DictationSnapshot.self, from: data)
    }

    /// The result the keyboard last put into a field, so it is inserted once.
    var consumedResultID: UUID? {
        get { defaults?.string(forKey: Key.consumed).flatMap(UUID.init(uuidString:)) }
        nonmutating set { defaults?.set(newValue?.uuidString, forKey: Key.consumed) }
    }

    func lanSightings() throws -> [TypedTextLANSighting] {
        guard let data = defaults?.data(forKey: Key.lanSightings) else { return [] }
        return try JSONDecoder().decode([TypedTextLANSighting].self, from: data)
    }

    func setLANSightings(_ sightings: [TypedTextLANSighting]) throws {
        defaults?.set(try JSONEncoder().encode(sightings), forKey: Key.lanSightings)
    }

    /// The computers the app offers, kept current by the app.
    func destinations() throws -> [DictationDestination] {
        guard let data = defaults?.data(forKey: Key.destinations) else { return [] }
        return try JSONDecoder().decode([DictationDestination].self, from: data)
    }

    func setDestinations(_ destinations: [DictationDestination]) throws {
        defaults?.set(try JSONEncoder().encode(destinations), forKey: Key.destinations)
    }

    /// The computer chosen to type on, or nil for the phone itself.
    var destinationID: String? {
        get { defaults?.string(forKey: Key.destination) }
        nonmutating set { defaults?.set(newValue, forKey: Key.destination) }
    }

    /// Whether Full Access was on the last time the keyboard looked, which only the keyboard can see.
    func recordFullAccess(_ isOn: Bool, now: TimeInterval = Date().timeIntervalSince1970) {
        defaults?.set(isOn, forKey: Key.fullAccess)
        defaults?.set(now, forKey: Key.fullAccessAt)
    }

    var keyboardHasFullAccess: Bool { defaults?.bool(forKey: Key.fullAccess) ?? false }
}
