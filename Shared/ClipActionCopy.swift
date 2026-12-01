import Foundation

enum ClipActionCopy {
    static func pin(isPinned: Bool) -> String {
        isPinned ? "Unpin" : "Pin to top"
    }

    static func bookmark(isBookmarked: Bool) -> String {
        isBookmarked ? "Remove Bookmark" : "Bookmark"
    }

    static func bookmarkHelp(isBookmarked: Bool) -> String {
        isBookmarked ? bookmark(isBookmarked: true) : "Bookmark — protect from deletion"
    }

    /// Use the same limit as capture so the notice matches the stored preview.
    static func tooLargeNote(sizeText: String) -> String {
        "Content was too large to store (\(sizeText)). Showing the first \(TextCapturePlan.previewLength) characters."
    }
}
