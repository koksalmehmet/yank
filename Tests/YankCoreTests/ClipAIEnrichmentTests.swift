// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Testing
import Foundation
@testable import YankCore

@Suite struct ClipAIEnrichmentTests {

    @Test func roundTripsAIFields() throws {
        var item = ClipboardItem.text("hello")
        item.aiTags = ["swift", "auth"]
        item.aiTitle = "Login handler"
        item.aiEnrichedAt = Date(timeIntervalSince1970: 1000)
        let data = try JSONEncoder().encode(item)
        let decoded = try JSONDecoder().decode(ClipboardItem.self, from: data)
        #expect(decoded.aiTags == ["swift", "auth"])
        #expect(decoded.aiTitle == "Login handler")
        #expect(decoded.aiEnrichedAt == Date(timeIntervalSince1970: 1000))
    }

    @Test func decodesOldDataWithoutAIFields() throws {
        let data = try JSONEncoder().encode(ClipboardItem.text("hi"))
        var dict = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        for key in ["aiTags", "aiTitle", "aiEnrichedAt"] { dict.removeValue(forKey: key) }
        let stripped = try JSONSerialization.data(withJSONObject: dict)
        let decoded = try JSONDecoder().decode(ClipboardItem.self, from: stripped)
        #expect(decoded.aiTags.isEmpty)
        #expect(decoded.aiTitle == nil)
        #expect(decoded.aiEnrichedAt == nil)
    }

    @Test func aiTagsAreSearchableButLegacyTitleIsIgnored() {
        var item = ClipboardItem.text("nothing relevant here")
        item.aiTags = ["invoice"]
        item.aiTitle = "Quarterly budget summary"
        #expect(item.matches("invoice"))
        #expect(!item.matches("budget"))    // legacy titles are inactive metadata
        #expect(!item.isProtected)          // advisory — never blocks retention
    }
}
