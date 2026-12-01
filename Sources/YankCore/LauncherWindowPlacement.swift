// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

enum LauncherWindowPlacement: String, CaseIterable {
    case leftHalf, rightHalf, topHalf, bottomHalf
    case topLeft, topRight, bottomLeft, bottomRight
    case maximize, center, nextDisplay

    static func accessibilityFrame(_ frame: CGRect, primaryScreenTop: CGFloat) -> CGRect {
        CGRect(x: frame.minX, y: primaryScreenTop - frame.maxY, width: frame.width, height: frame.height)
    }

    static func screenIndex(for window: CGRect, in screens: [CGRect]) -> Int? {
        var bestIndex: Int?
        var bestOverlap: CGFloat = -1
        var bestDistance = CGFloat.infinity
        for (index, screen) in screens.enumerated() {
            let overlap = window.intersection(screen)
            let area = overlap.isNull ? 0 : overlap.width * overlap.height
            let dx = max(screen.minX - window.midX, window.midX - screen.maxX, 0)
            let dy = max(screen.minY - window.midY, window.midY - screen.maxY, 0)
            let distance = dx * dx + dy * dy
            if area > bestOverlap || (area == bestOverlap && distance < bestDistance) {
                bestIndex = index
                bestOverlap = area
                bestDistance = distance
            }
        }
        return bestIndex
    }

    func targetFrame(
        in screen: CGRect, nextScreen: CGRect?, window: CGRect, usingSize actualSize: CGSize? = nil
    ) -> CGRect? {
        if self == .nextDisplay {
            guard let nextScreen else { return nil }
            let size = actualSize ?? sizeToFit(window.size, in: nextScreen)
            let origin = CGPoint(x: nextScreen.minX + (window.minX - screen.minX),
                                 y: nextScreen.minY + (window.minY - screen.minY))
            return fit(origin, size: size, in: nextScreen)
        }

        let region = region(in: screen)
        let size = actualSize ?? (self == .center ? sizeToFit(window.size, in: screen) : region.size)
        let x: CGFloat
        switch self {
        case .rightHalf, .topRight, .bottomRight: x = region.maxX - size.width
        case .center: x = region.midX - size.width / 2
        default: x = region.minX
        }
        let y: CGFloat
        switch self {
        case .bottomHalf, .bottomLeft, .bottomRight: y = region.maxY - size.height
        case .center: y = region.midY - size.height / 2
        default: y = region.minY
        }
        return fit(CGPoint(x: x, y: y), size: size, in: screen)
    }

    private func region(in screen: CGRect) -> CGRect {
        let (left, right) = screen.divided(atDistance: screen.width / 2, from: .minXEdge)
        let (top, bottom) = screen.divided(atDistance: screen.height / 2, from: .minYEdge)
        switch self {
        case .leftHalf: return left
        case .rightHalf: return right
        case .topHalf: return top
        case .bottomHalf: return bottom
        case .topLeft: return left.intersection(top)
        case .topRight: return right.intersection(top)
        case .bottomLeft: return left.intersection(bottom)
        case .bottomRight: return right.intersection(bottom)
        case .maximize, .center, .nextDisplay: return screen
        }
    }

    private func sizeToFit(_ size: CGSize, in screen: CGRect) -> CGSize {
        CGSize(width: min(size.width, screen.width), height: min(size.height, screen.height))
    }

    private func fit(_ origin: CGPoint, size: CGSize, in screen: CGRect) -> CGRect {
        CGRect(
            x: max(screen.minX, min(origin.x, screen.maxX - size.width)),
            y: max(screen.minY, min(origin.y, screen.maxY - size.height)),
            width: size.width,
            height: size.height
        )
    }
}
