/// Pure outside-click dismissal rules for the history surface. AppKit supplies the
/// live window events; this type keeps the product behaviour explicit and testable.
struct HistoryDismissalPolicy: Equatable {
    var keepsHistoryWindowOpen: Bool

    var shouldDismissOnOutsideClick: Bool {
        !keepsHistoryWindowOpen
    }
}
