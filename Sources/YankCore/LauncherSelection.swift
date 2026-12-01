// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

struct LauncherSelection: Equatable {
    private(set) var resultIndex: Int?
    private(set) var actionIndex: Int?

    mutating func reset(resultCount: Int) {
        resultIndex = resultCount > 0 ? 0 : nil
        actionIndex = nil
    }

    mutating func reconcile(resultIndex: Int?, resultCount: Int, actionCount: Int) {
        guard let resultIndex, (0..<resultCount).contains(resultIndex) else {
            reset(resultCount: resultCount)
            return
        }
        self.resultIndex = resultIndex
        if let actionIndex, actionCount <= 1 || actionIndex >= actionCount { self.actionIndex = nil }
    }

    mutating func openActions(actionCount: Int) {
        guard resultIndex != nil, actionCount > 1, actionIndex == nil else { return }
        actionIndex = 0
    }

    mutating func selectAction(at index: Int?) {
        actionIndex = index
    }

    @discardableResult
    mutating func closeActions() -> Bool {
        guard actionIndex != nil else { return false }
        actionIndex = nil
        return true
    }

    mutating func move(
        down: Bool, resultCount: Int, actionCount: Int, columns: Int = 1,
        horizontally: Bool = false, crossesRowBoundaries: Bool = false
    ) {
        let step = down ? 1 : -1
        if let actionIndex, actionCount > 0 {
            guard !horizontally else { return }
            self.actionIndex = min(max(0, actionIndex + step), actionCount - 1)
        } else if let resultIndex {
            var next = resultIndex + step * (horizontally ? 1 : columns)
            if down, !horizontally, resultIndex / columns < (resultCount - 1) / columns {
                next = min(next, resultCount - 1)
            }
            guard (0..<resultCount).contains(next) else { return }
            if horizontally, !crossesRowBoundaries, resultIndex / columns != next / columns { return }
            self.resultIndex = next
        }
    }
}
