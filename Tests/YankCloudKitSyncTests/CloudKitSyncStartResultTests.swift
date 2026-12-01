// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Testing
@testable import YankCloudKitSync

@Suite struct CloudKitSyncStartResultTests {
    @Test func startResultCarriesFailureReason() {
        #expect(CloudKitSyncStartResult.started == .started)
        #expect(
            CloudKitSyncStartResult.failed(message: "Missing entitlement") == .failed(message: "Missing entitlement")
        )
    }
}
