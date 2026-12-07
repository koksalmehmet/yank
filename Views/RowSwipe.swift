// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import CoreGraphics

/// Tracks a horizontal swipe on a list row: left reveals Delete, and a long swipe commits it.
struct RowSwipe {
    enum Action: Equatable {
        case delete

        init?(offset: CGFloat) {
            guard offset < 0 else { return nil }
            self = .delete
        }

        var revealOffset: CGFloat { -RowSwipe.revealWidth }
    }

    enum End: Equatable {
        case close, reveal(Action), commit(Action)
    }

    private enum Axis { case undecided, horizontal, vertical }

    static let revealWidth: CGFloat = 84
    private static let revealThreshold: CGFloat = 38
    private static let commitThreshold: CGFloat = 148
    private static let maximumOffset: CGFloat = 168
    private static let axisThreshold: CGFloat = 8
    private static let horizontalRatio: CGFloat = 1.3

    private let initialOffset: CGFloat
    private var horizontalDistance: CGFloat = 0
    private var verticalDistance: CGFloat = 0
    private var axis = Axis.undecided

    init(initialOffset: CGFloat = 0) { self.initialOffset = initialOffset }

    private var isHorizontal: Bool { axis == .horizontal }
    private var isVertical: Bool { axis == .vertical }

    var offset: CGFloat {
        let proposed = initialOffset + horizontalDistance
        if initialOffset < 0 && proposed > 0 { return 0 }
        return min(max(proposed, -Self.maximumOffset), Self.maximumOffset)
    }

    mutating func advance(dx: CGFloat, dy: CGFloat) {
        guard !isVertical else { return }
        horizontalDistance += dx
        guard !isHorizontal else { return }
        verticalDistance += dy
        guard max(abs(horizontalDistance), abs(verticalDistance)) >= Self.axisThreshold else { return }
        axis = abs(horizontalDistance) >= abs(verticalDistance) * Self.horizontalRatio ? .horizontal : .vertical
    }

    func end() -> End {
        guard isHorizontal, let action = Action(offset: offset) else { return .close }
        if abs(offset) >= Self.commitThreshold { return .commit(action) }
        return abs(offset) >= Self.revealThreshold ? .reveal(action) : .close
    }
}
