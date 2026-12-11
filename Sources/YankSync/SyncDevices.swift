// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

public enum SyncDevicePlatform: Hashable, Codable, Sendable {
    case macOS, iOS, windows, android, linux, web
    case other(String)

    public var rawValue: String {
        switch self {
        case .macOS: "macOS"
        case .iOS: "iOS"
        case .windows: "windows"
        case .android: "android"
        case .linux: "linux"
        case .web: "web"
        case .other(let value): value
        }
    }

    public init(rawValue: String) {
        switch rawValue {
        case "macOS": self = .macOS
        case "iOS": self = .iOS
        case "windows": self = .windows
        case "android": self = .android
        case "linux": self = .linux
        case "web": self = .web
        default: self = .other(rawValue)
        }
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        guard !raw.isEmpty else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Platform value is empty.")
        }
        self.init(rawValue: raw)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

public struct SyncDeviceProfile: Codable, Equatable, Sendable {
    public let name: String
    public let platform: SyncDevicePlatform
    public let pushHandle: Data?
    public let receivesClips: Bool?

    public init(name: String, platform: SyncDevicePlatform, pushHandle: Data? = nil,
                receivesClips: Bool? = nil) throws(SyncError) {
        guard pushHandle.map({ $0.count == Wire.keySize }) ?? true,
              platform == .iOS || pushHandle == nil else { throw .invalidRecord }
        self.name = name
        self.platform = platform
        self.pushHandle = pushHandle
        self.receivesClips = receivesClips
    }
}

public struct SyncDeviceField<Value: Codable & Equatable & Sendable>: Codable, Equatable, Sendable {
    public let value: Value
    public let changedAt: UInt64
    private var extraFields: [String: ItemJSON]

    /// A value below this is a time in seconds; every date in the format is milliseconds.
    private static var secondsLimit: UInt64 { 100_000_000_000 }

    private static func milliseconds(_ stored: UInt64) -> UInt64 {
        stored < secondsLimit ? stored * 1000 : stored
    }

    init(value: Value, changedAt: UInt64) {
        self.value = value
        self.changedAt = changedAt
        extraFields = [:]
    }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: DeviceFieldKey.self)
        value = try fields.decode(Value.self, forKey: .value)
        changedAt = Self.milliseconds(try fields.decode(UInt64.self, forKey: .changedAt))
        extraFields = try fields.extras(excluding: [.value, .changedAt])
    }

    public func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: DeviceFieldKey.self)
        try fields.encode(value, forKey: .value)
        try fields.encodeExtras(extraFields)
        try fields.encode(changedAt, forKey: .changedAt)
    }

    func merged(with other: Self, bytes: (Value) -> Data) -> Self {
        let otherWins = changedAt == other.changedAt
            ? !bytes(other.value).lexicographicallyPrecedes(bytes(value))
            : changedAt < other.changedAt
        var winner = otherWins ? other : self
        let remaining = otherWins ? extraFields : other.extraFields
        winner.extraFields.merge(remaining) { kept, _ in kept }
        return winner
    }

    func updating(to newValue: Value, at time: UInt64) -> Self {
        guard value != newValue else { return self }
        var next = Self(value: newValue, changedAt: max(time, changedAt == .max ? .max : changedAt + 1))
        next.extraFields = extraFields
        return next
    }

    func unaccepted(current: Self?, accepted: Self?) -> Self? {
        guard value == current?.value, changedAt == current?.changedAt else { return nil }
        return value == accepted?.value && changedAt == accepted?.changedAt ? nil : self
    }
}

public struct SyncDeviceRecord: Codable, Equatable, Sendable {
    fileprivate let v: Int
    public let id: Data
    public let name: SyncDeviceField<String>
    public let platform: SyncDeviceField<SyncDevicePlatform>
    public let pushHandle: SyncDeviceField<Data?>
    public let requestHash: SyncDeviceField<Data?>
    public let receivesClips: SyncDeviceField<Bool>?
    fileprivate var extraFields: [String: ItemJSON]

    init(id: Data, profile: SyncDeviceProfile, requestHash: Data?, time: UInt64) {
        self.init(v: Int(Wire.version), id: id, name: .init(value: profile.name, changedAt: time),
                  platform: .init(value: profile.platform, changedAt: time),
                  pushHandle: .init(value: profile.pushHandle, changedAt: time),
                  requestHash: .init(value: requestHash, changedAt: time),
                  receivesClips: profile.receivesClips.map { .init(value: $0, changedAt: time) })
    }

    fileprivate init(v: Int, id: Data, name: SyncDeviceField<String>, platform: SyncDeviceField<SyncDevicePlatform>,
                 pushHandle: SyncDeviceField<Data?>, requestHash: SyncDeviceField<Data?>,
                 receivesClips: SyncDeviceField<Bool>?, extraFields: [String: ItemJSON] = [:]) {
        self.v = v
        self.id = id
        self.name = name
        self.platform = platform
        self.pushHandle = pushHandle
        self.requestHash = requestHash
        self.receivesClips = receivesClips
        self.extraFields = extraFields
    }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: DeviceFieldKey.self)
        v = try fields.decode(Int.self, forKey: .version)
        id = try fields.decode(Data.self, forKey: .id)
        name = try fields.decode(SyncDeviceField<String>.self, forKey: .name)
        platform = try fields.decode(SyncDeviceField<SyncDevicePlatform>.self, forKey: .platform)
        pushHandle = try fields.decode(SyncDeviceField<Data?>.self, forKey: .pushHandle)
        requestHash = try fields.decode(SyncDeviceField<Data?>.self, forKey: .requestHash)
        receivesClips = try fields.decodeIfPresent(SyncDeviceField<Bool>.self, forKey: .receivesClips)
        extraFields = try fields.extras(excluding: [
            .version, .id, .name, .platform, .pushHandle, .requestHash, .receivesClips
        ])
    }

    public func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: DeviceFieldKey.self)
        try fields.encodeExtras(extraFields)
        try fields.encode(v, forKey: .version)
        try fields.encode(id, forKey: .id)
        try fields.encode(name, forKey: .name)
        try fields.encode(platform, forKey: .platform)
        try fields.encode(pushHandle, forKey: .pushHandle)
        try fields.encode(requestHash, forKey: .requestHash)
        try fields.encodeIfPresent(receivesClips, forKey: .receivesClips)
    }

    private var newestChangeMilliseconds: UInt64 {
        max(name.changedAt, platform.changedAt, pushHandle.changedAt, requestHash.changedAt,
            receivesClips?.changedAt ?? 0)
    }

    var newestChange: Date { Date(timeIntervalSince1970: Double(newestChangeMilliseconds) / 1000) }
    var hasPushRegistration: Bool { pushHandle.value != nil || receivesClips?.value == true }

    func merged(with other: Self) -> Self {
        let keepOtherExtras = other.newestChangeMilliseconds >= newestChangeMilliseconds
        return Self(v: v, id: id, name: name.merged(with: other.name) { Data($0.utf8) },
             platform: platform.merged(with: other.platform) { Data($0.rawValue.utf8) },
             pushHandle: pushHandle.merged(with: other.pushHandle) { $0 ?? Data() },
             requestHash: requestHash.merged(with: other.requestHash) { $0 ?? Data() },
             receivesClips: Self.mergeReceivesClips(receivesClips, other.receivesClips),
             extraFields: extraFields.merging(other.extraFields) { local, remote in keepOtherExtras ? remote : local })
    }

    func updating(profile: SyncDeviceProfile, requestHash hash: Data?, time: UInt64) -> Self {
        Self(v: v, id: id, name: name.updating(to: profile.name, at: time),
             platform: platform.updating(to: profile.platform, at: time),
             pushHandle: pushHandle.updating(to: profile.pushHandle, at: time),
             requestHash: hash.map { requestHash.updating(to: $0, at: time) } ?? requestHash,
             receivesClips: profile.receivesClips.map {
                 receivesClips?.updating(to: $0, at: time) ?? .init(value: $0, changedAt: time)
             } ?? receivesClips, extraFields: extraFields)
    }

    fileprivate static func mergeReceivesClips(_ first: SyncDeviceField<Bool>?,
                                               _ second: SyncDeviceField<Bool>?) -> SyncDeviceField<Bool>? {
        guard let first, let second else { return first ?? second }
        return first.merged(with: second) { Data([$0 ? 1 : 0]) }
    }

    func localItem() throws(SyncError) -> SyncLocalItem {
        do { return try SyncLocalItem(id: id, json: JSONEncoder().encode(self), newestChange: newestChange) }
        catch { throw .invalidRecord }
    }

    func clearingPushRegistration(keepPreference: Bool = false) -> Self {
        guard hasPushRegistration else { return self }
        return Self(v: v, id: id, name: name, platform: platform,
                    pushHandle: pushHandle.updating(to: nil, at: newestChangeMilliseconds),
                    requestHash: requestHash,
                    receivesClips: keepPreference
                        ? receivesClips : receivesClips?.updating(to: false, at: newestChangeMilliseconds),
                    extraFields: extraFields)
    }

    static func decode(_ item: SyncIncomingItem) throws(SyncError) -> Self {
        do {
            let device = try JSONDecoder().decode(Self.self, from: item.json)
            guard device.v == Int(Wire.version) else { throw SyncError.invalidVersion }
            guard device.id == item.id, item.id.count == Wire.idSize, item.files.isEmpty,
                  device.requestHash.value.map({ $0.count == Wire.keySize }) ?? true,
                  device.pushHandle.value.map({ $0.count == Wire.keySize }) ?? true else {
                throw SyncError.invalidRecord
            }
            return device
        } catch let error as SyncError { throw error }
        catch { throw .invalidRecord }
    }
}

private struct DeviceFieldKey: CodingKey, Hashable, Sendable {
    let stringValue: String
    let intValue: Int? = nil

    init(_ string: String) { stringValue = string }
    init(stringValue: String) { self.init(stringValue) }
    init?(intValue: Int) { return nil }

    static let version = Self("v")
    static let id = Self("id")
    static let name = Self("name")
    static let platform = Self("platform")
    static let pushHandle = Self("pushHandle")
    static let requestHash = Self("requestHash")
    static let receivesClips = Self("receivesClips")
    static let value = Self("value")
    static let changedAt = Self("changedAt")
}

private extension KeyedDecodingContainer where Key == DeviceFieldKey {
    func extras(excluding known: Set<Key>) throws -> [String: ItemJSON] {
        var extras: [String: ItemJSON] = [:]
        for key in allKeys where !known.contains(key) {
            extras[key.stringValue] = try decode(ItemJSON.self, forKey: key)
        }
        return extras
    }
}

private extension KeyedEncodingContainer where Key == DeviceFieldKey {
    mutating func encodeExtras(_ extras: [String: ItemJSON]) throws {
        for (key, value) in extras { try encode(value, forKey: Key(key)) }
    }
}

public struct SyncDevices: SyncCollectionAdapter {
    public let collection: RecordCollection = .devices
    let state: SyncState
    let deviceID: Data
    private let predecessor: SyncState?
    private let newProfile: SyncDeviceProfile?

    init(state: SyncState, deviceID: Data, predecessor: SyncState? = nil, newProfile: SyncDeviceProfile? = nil) {
        self.state = state
        self.deviceID = deviceID
        self.predecessor = predecessor
        self.newProfile = newProfile
    }

    public func list() async -> [SyncDeviceRecord] {
        await state.deviceRecords()
    }

    public func localItems() async throws(SyncError) -> [SyncLocalItem] {
        let snapshot = await state.snapshot()
        guard let own = snapshot.devices?[deviceID] else { return [] }
        let id = try SyncRecordID(collection: .devices, id: deviceID)
        guard own != snapshot.acknowledgedDevice || snapshot.records[id]?.agreement == nil else { return [] }
        return [try own.localItem()]
    }

    public func localItem(id: Data) async throws(SyncError) -> SyncLocalItem? {
        guard id == deviceID else { return nil }
        return try await state.snapshot().devices?[id]?.localItem()
    }

    public func newestChange(in item: SyncIncomingItem) throws(SyncError) -> Date {
        try SyncDeviceRecord.decode(item).newestChange
    }

    public func merge(_ items: [SyncIncomingItem]) async throws(SyncError) -> SyncMergeResult {
        let records = try items.map { item throws(SyncError) in try SyncDeviceRecord.decode(item) }
        let merged = try await state.mergeDevices(records, ownID: deviceID)
            .filter { $0.id == deviceID }.map { device throws(SyncError) in try device.localItem() }
        return SyncMergeResult(items: merged)
    }

    public func acknowledge(_ item: SyncIncomingItem, at position: UInt64) async throws(SyncError) {
        let record = try SyncDeviceRecord.decode(item)
        if record.id == deviceID { try await state.update { $0.acknowledgedDevice = record } }
    }

    public func hasFile(recordID: Data, name: String, content: SyncFileContent) -> Bool { false }

    public func receiveFile(at file: URL, recordID: Data, name: String, content: SyncFileContent) throws(SyncError) {
        throw .invalidRecord
    }

    public func fileForUpload(named name: String, in item: SyncLocalItem) throws(SyncError) -> URL {
        throw .invalidRecord
    }

    public func rebase(on items: [SyncIncomingItem], baselines: [Data: SyncRebaseBaseline]) async throws(SyncError) {
        let records = try items.map { item throws(SyncError) in try SyncDeviceRecord.decode(item) }
        let previous = await predecessor?.snapshot()
        let olderDevice = previous?.devices?[deviceID]
        var pending = previous?.authoredDeviceFields?.unaccepted(current: olderDevice,
                                                                 accepted: previous?.acknowledgedDevice)
        pending?.pushHandle = nil
        try await state.replaceDevices(records, ownID: deviceID, pending: pending, profile: newProfile)
    }

    @discardableResult
    func register(_ profile: SyncDeviceProfile, requestHash: Data?, now: UInt64) async throws(SyncError)
        -> SyncDeviceRecord {
        try await state.updateOwnDevice(id: deviceID, profile: profile, requestHash: requestHash, now: now)
    }
}

struct SyncAuthoredDeviceFields: Codable, Sendable {
    var name: SyncDeviceField<String>?
    var platform: SyncDeviceField<SyncDevicePlatform>?
    var pushHandle: SyncDeviceField<Data?>?
    var receivesClips: SyncDeviceField<Bool>?

    var isEmpty: Bool { name == nil && platform == nil && pushHandle == nil && receivesClips == nil }

    mutating func track(_ current: SyncDeviceRecord, comparedTo prior: SyncDeviceRecord?) {
        if current.name != prior?.name { name = current.name }
        if current.platform != prior?.platform { platform = current.platform }
        if current.pushHandle != prior?.pushHandle { pushHandle = current.pushHandle }
        if current.receivesClips != prior?.receivesClips { receivesClips = current.receivesClips }
    }

    func unaccepted(current: SyncDeviceRecord?, accepted: SyncDeviceRecord?) -> Self {
        Self(name: name?.unaccepted(current: current?.name, accepted: accepted?.name),
             platform: platform?.unaccepted(current: current?.platform, accepted: accepted?.platform),
             pushHandle: pushHandle?.unaccepted(current: current?.pushHandle, accepted: accepted?.pushHandle),
             receivesClips: receivesClips?.unaccepted(current: current?.receivesClips, accepted: accepted?.receivesClips))
    }

    func apply(to device: SyncDeviceRecord) -> SyncDeviceRecord {
        SyncDeviceRecord(v: device.v, id: device.id,
                         name: name.map { $0.merged(with: device.name) { Data($0.utf8) } } ?? device.name,
                         platform: platform.map {
                             $0.merged(with: device.platform) { Data($0.rawValue.utf8) }
                         } ?? device.platform,
                         pushHandle: pushHandle.map {
                             $0.merged(with: device.pushHandle) { $0 ?? Data() }
                         } ?? device.pushHandle,
                         requestHash: device.requestHash,
                         receivesClips: SyncDeviceRecord.mergeReceivesClips(receivesClips, device.receivesClips),
                         extraFields: device.extraFields)
    }
}

extension SyncState {
    private static let millisecondsPerSecond: UInt64 = 1000

    func deviceRecords() -> [SyncDeviceRecord] {
        (snapshot().devices ?? [:]).values.sorted { $0.id.lexicographicallyPrecedes($1.id) }
    }

    func updateOwnDevice(id: Data, profile: SyncDeviceProfile, requestHash: Data?, now: UInt64) throws(SyncError)
        -> SyncDeviceRecord {
        let prior = snapshot().devices?[id]
        let time = now * Self.millisecondsPerSecond
        let record = prior?.updating(profile: profile, requestHash: requestHash, time: time)
            ?? SyncDeviceRecord(id: id, profile: profile, requestHash: requestHash, time: time)
        try update {
            $0.devices = ($0.devices ?? [:]).merging([id: record]) { _, new in new }
            var authored = $0.authoredDeviceFields ?? SyncAuthoredDeviceFields()
            authored.track(record, comparedTo: prior)
            $0.authoredDeviceFields = authored
        }
        return record
    }

    func mergeDevices(_ records: [SyncDeviceRecord], ownID: Data? = nil) throws(SyncError) -> [SyncDeviceRecord] {
        var next = snapshot().devices ?? [:]
        var merged: [SyncDeviceRecord] = []
        for record in records {
            let value = next[record.id]?.merged(with: record) ?? record
            next[record.id] = value
            merged.append(value)
        }
        let saved = next
        let incumbent = records.last { $0.id == ownID }
        try update {
            $0.devices = saved
            if let incumbent { $0.acknowledgedDevice = incumbent }
        }
        return merged
    }

    func replaceDevices(_ records: [SyncDeviceRecord], ownID: Data, pending: SyncAuthoredDeviceFields?,
                        profile: SyncDeviceProfile?) throws(SyncError) {
        try update {
            var devices = Dictionary(records.map { ($0.id, $0) }, uniquingKeysWith: { $0.merged(with: $1) })
            let own = devices[ownID]
            if let pending, !pending.isEmpty, let profile {
                let base = own ?? SyncDeviceRecord(id: ownID, profile: profile, requestHash: nil, time: 0)
                    .clearingPushRegistration(keepPreference: true)
                devices[ownID] = pending.apply(to: base)
            }
            $0.devices = devices
            $0.authoredDeviceFields = pending
            $0.acknowledgedDevice = own
        }
    }
}
