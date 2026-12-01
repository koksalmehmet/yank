// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

enum AppLockBootSession {
    static func currentID() -> String? {
        var size = 0
        guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 1 else {
            return nil
        }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctlbyname("kern.bootsessionuuid", &buffer, &size, nil, 0) == 0 else {
            return nil
        }
        let trimmed = buffer.prefix { $0 != 0 }
        let value = String(decoding: trimmed, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }
}

enum AppLockTimeout: Int, CaseIterable, Identifiable, Codable, Sendable {
    case immediately = 0
    case oneMinute = 60
    case fifteenMinutes = 900
    case oneHour = 3600

    static let defaultChoice: Self = .fifteenMinutes

    var id: Int { rawValue }
    var seconds: TimeInterval { TimeInterval(rawValue) }

    var label: String {
        switch self {
        case .immediately: "Immediately"
        case .oneMinute: "1 minute"
        case .fifteenMinutes: "15 minutes"
        case .oneHour: "1 hour"
        }
    }

    init(storedSeconds: Int?) {
        guard let storedSeconds, let matched = Self(rawValue: storedSeconds) else {
            self = Self.defaultChoice
            return
        }
        self = matched
    }
}

struct AppLockSharedState: Codable, Equatable, Sendable {
    static let filename = "app-lock-v1.json"
    static let enabledDefaultsKey = "appLockEnabled"
    static let didChangeDarwinNotification = "com.thepatientzero.yank.appLockDidChange"

    let enabled: Bool
    let timeoutSeconds: Int
    let unlockedAt: TimeInterval?
    let bootSessionID: String?

    init(
        enabled: Bool,
        timeoutSeconds: Int,
        unlockedAt: TimeInterval?,
        bootSessionID: String? = nil
    ) {
        self.enabled = enabled
        self.timeoutSeconds = timeoutSeconds
        self.unlockedAt = unlockedAt
        self.bootSessionID = bootSessionID
    }

    static let disabled = Self(
        enabled: false,
        timeoutSeconds: AppLockTimeout.defaultChoice.rawValue,
        unlockedAt: nil,
        bootSessionID: nil
    )

    static let failClosedLocked = Self(
        enabled: true,
        timeoutSeconds: AppLockTimeout.immediately.rawValue,
        unlockedAt: nil,
        bootSessionID: nil
    )

    var timeout: AppLockTimeout {
        AppLockTimeout(storedSeconds: timeoutSeconds)
    }

    var unlockExpiresAt: Date? {
        guard enabled, timeoutSeconds > 0, let unlockedAt else { return nil }
        return Date(timeIntervalSince1970: unlockedAt + TimeInterval(timeoutSeconds))
    }

    func isLocked(
        at now: Date = Date(),
        currentBootSessionID: String? = AppLockBootSession.currentID()
    ) -> Bool {
        guard enabled else { return false }
        guard let unlockedAt else { return true }
        guard let bootSessionID, let currentBootSessionID, bootSessionID == currentBootSessionID else {
            return true
        }
        let elapsed = now.timeIntervalSince1970 - unlockedAt
        if elapsed < 0 { return true }
        if timeoutSeconds <= 0 { return true }
        return elapsed >= TimeInterval(timeoutSeconds)
    }

    static func load(from url: URL, fallbackEnabled: Bool = false) -> Self {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as NSError where
            (error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError)
            || (error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT))
        {
            return fallbackEnabled ? .failClosedLocked : .disabled
        } catch {
            return .failClosedLocked
        }
        do {
            let decoded = try JSONDecoder().decode(Self.self, from: data)
            if fallbackEnabled && !decoded.enabled {
                return .failClosedLocked
            }
            return decoded
        } catch {
            return .failClosedLocked
        }
    }

    func save(to url: URL) throws {
        let data = try JSONEncoder().encode(self)
        #if os(iOS)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: url, options: [.atomic])
        #endif
    }
}
