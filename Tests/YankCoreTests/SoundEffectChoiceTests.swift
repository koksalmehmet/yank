// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Testing
@testable import YankCore

@Suite struct SoundEffectChoiceTests {
    @Test func defaultChoicePreservesCurrentSound() {
        #expect(SoundEffectChoice.defaultChoice == .system)
    }

    @Test func rawValuesAreStableForStoredPreferences() {
        #expect(SoundEffectChoice.allCases.map(\.rawValue) == [
            "system",
            "tick",
            "click",
            "select"
        ])
    }
}
