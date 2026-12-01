import Testing
@testable import YankCore

@Suite struct HistoryDismissalPolicyTests {
    @Test func outsideClickDismissesByDefault() {
        let policy = HistoryDismissalPolicy(keepsHistoryWindowOpen: false)

        #expect(policy.shouldDismissOnOutsideClick)
    }

    @Test func keepOpenPreferenceSuppressesOutsideClickDismissal() {
        let policy = HistoryDismissalPolicy(keepsHistoryWindowOpen: true)

        #expect(!policy.shouldDismissOnOutsideClick)
    }
}
