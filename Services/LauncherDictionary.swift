// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import CoreServices
import Foundation

actor LauncherDictionary {
    private static let maximumTermLength = 256
    private static let typingDelay: Duration = .milliseconds(200)
    private let queue = DispatchSerialQueue(label: "com.thepatientzero.yank.dictionary", qos: .userInitiated)
    private var definitions: [String: String?] = [:]

    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    func text(defining word: String) async -> String? {
        guard !Task.isCancelled, !word.isEmpty, word.utf16.count <= Self.maximumTermLength else { return nil }
        if let cached = definitions[word] { return cached }
        try? await Task.sleep(for: Self.typingDelay)
        guard !Task.isCancelled else { return nil }
        if let cached = definitions[word] { return cached }

        let text = Self.lookup(word)
        definitions.updateValue(text, forKey: word)
        return text
    }

    private static func lookup(_ word: String) -> String? {
        let term = word as CFString
        let whole = CFRange(location: 0, length: CFStringGetLength(term))
        guard let value = DCSCopyTextDefinition(nil, term, whole) else { return nil }
        let text = value.takeRetainedValue() as String
        return text.isEmpty ? nil : text
    }
}
