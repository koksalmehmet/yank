// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import SwiftUI
import UIKit


enum IOSMetric {
    static let keyboardBarHeight: CGFloat = 52
    static let controlRadius = Radius.field
    static let primaryButtonHeight = ControlTarget.touch
    static let listIconSize = Space.xxl
    static let listRowHeight = rowMinHeight
    static let toastHeight: CGFloat = 44
    static let sheetRadius = Radius.card
    static let emptyIconSize: CGFloat = 38
    static let unlockIconSize: CGFloat = 52
    static let rowMinHeight: CGFloat = 56
    static let rowPreviewSize: CGFloat = 40
    static let rowPreviewRadius = Radius.inset
    static let rowHorizontalPadding: CGFloat = 16
    static let copiedCapsuleHeight: CGFloat = 36
}

enum IOSType {
    static let readingBody = TypeScale.body
}

// MARK: - Motion

enum IOSMotion {
    static let cardScale: CGFloat = 0.992

    private static func quartOut(duration: Double) -> Animation {
        let c = MotionCurve.quartOut
        return .timingCurve(c.x1, c.y1, c.x2, c.y2, duration: duration)
    }

    private static func expoOut(duration: Double) -> Animation {
        let c = MotionCurve.expoOut
        return .timingCurve(c.x1, c.y1, c.x2, c.y2, duration: duration)
    }

    static func quick(_ reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : quartOut(duration: MotionDuration.quick)
    }

    static func state(_ reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : quartOut(duration: MotionDuration.state)
    }

    static func present(_ reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : expoOut(duration: MotionDuration.present)
    }

    static func spring(_ reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .spring(response: 0.30, dampingFraction: 0.84)
    }

    static func snappy(_ reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .spring(response: 0.24, dampingFraction: 0.82)
    }

    @MainActor
    private static let selectionGenerator: UISelectionFeedbackGenerator = {
        let g = UISelectionFeedbackGenerator()
        g.prepare()
        return g
    }()

    @MainActor
    private static let lightImpactGenerator: UIImpactFeedbackGenerator = {
        let g = UIImpactFeedbackGenerator(style: .light)
        g.prepare()
        return g
    }()

    @MainActor
    static func lightImpact(enabled: Bool = true) {
        guard enabled else { return }
        lightImpactGenerator.impactOccurred()
        lightImpactGenerator.prepare()
    }

    @MainActor
    static func selectionFeedback(enabled: Bool = true) {
        guard enabled else { return }
        selectionGenerator.selectionChanged()
        selectionGenerator.prepare()
    }

    @MainActor
    static func successFeedback(enabled: Bool = true) {
        guard enabled else { return }
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }

    @MainActor
    static func warningFeedback(enabled: Bool = true) {
        guard enabled else { return }
        UINotificationFeedbackGenerator().notificationOccurred(.warning)
    }
}

extension UISegmentedControl {
    func applyYankStyle() {
        let radius = YankTile.smallSize / 2
        let size = CGSize(width: YankTile.smallSize + 1, height: YankTile.smallSize)
        let selected = UIGraphicsImageRenderer(size: size).image { _ in
            UIColor.yankHighlight.setFill()
            UIBezierPath(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: radius).fill()
        }.resizableImage(withCapInsets: UIEdgeInsets(top: 0, left: radius, bottom: 0, right: radius))
        let empty = UIGraphicsImageRenderer(size: CGSize(width: 1, height: 1)).image { _ in }
        setBackgroundImage(empty, for: .normal, barMetrics: .default)
        setBackgroundImage(selected, for: .selected, barMetrics: .default)
        setBackgroundImage(selected, for: [.selected, .highlighted], barMetrics: .default)
        setDividerImage(empty, forLeftSegmentState: .normal, rightSegmentState: .normal, barMetrics: .default)
        setDividerImage(empty, forLeftSegmentState: .selected, rightSegmentState: .normal, barMetrics: .default)
        setDividerImage(empty, forLeftSegmentState: .normal, rightSegmentState: .selected, barMetrics: .default)
        let font = UIFontMetrics(forTextStyle: .body).scaledFont(
            for: YankTypeface.strong.uiKit(TypeScale.body), compatibleWith: traitCollection
        )
        setTitleTextAttributes([.font: font, .foregroundColor: UIColor.yankSand], for: .normal)
        setTitleTextAttributes([.font: font, .foregroundColor: UIColor.yankInk], for: .selected)
    }
}

extension View {
    func yankHeaderButton() -> some View {
        font(.system(size: TypeScale.body, weight: .semibold))
            .foregroundStyle(Color.yankSand)
            .frame(width: ControlTarget.touch, height: ControlTarget.touch)
            .background(Color.yankWhiteWash, in: Circle())
    }
}

extension UIView {
    static func yankSmallTile() -> UIView {
        let image = UIView()
        image.backgroundColor = .yankHighlight
        image.layer.cornerRadius = YankTile.smallRadius
        image.isAccessibilityElement = false

        let mark = UIImageView(image: UIImage(named: "BrandGlyph")?.withRenderingMode(.alwaysTemplate))
        mark.tintColor = .yankGround
        mark.contentMode = .scaleAspectFit
        mark.translatesAutoresizingMaskIntoConstraints = false
        image.addSubview(mark)
        NSLayoutConstraint.activate([
            image.widthAnchor.constraint(equalToConstant: YankTile.smallSize),
            image.heightAnchor.constraint(equalToConstant: YankTile.smallSize),
            mark.centerXAnchor.constraint(equalTo: image.centerXAnchor),
            mark.centerYAnchor.constraint(equalTo: image.centerYAnchor),
            mark.widthAnchor.constraint(equalToConstant: YankTile.smallMark),
            mark.heightAnchor.constraint(equalToConstant: YankTile.smallMark)
        ])
        return image
    }
}

extension UIButton.Configuration {
    static func yankKey(title: String?, symbol: String?, inset: CGFloat) -> Self {
        var configuration = Self.plain()
        configuration.title = title
        configuration.image = symbol.flatMap { UIImage(systemName: $0) }
        configuration.baseForegroundColor = .yankText
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: inset, bottom: 0, trailing: inset)
        configuration.background.backgroundColor = .yankCard
        configuration.background.cornerRadius = Radius.inset
        configuration.cornerStyle = .fixed
        configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: TypeScale.body)
        return configuration
    }

    static func yankMicrophone() -> Self {
        var configuration = Self.plain()
        configuration.image = UIImage(systemName: "mic")
        configuration.baseForegroundColor = .yankSand
        configuration.background.backgroundColor = .yankWhiteWash
        configuration.cornerStyle = .capsule
        configuration.contentInsets = .zero
        return configuration
    }
}

extension UIButton {
    func applyYankKeyShadow() {
        layer.shadowColor = UIColor.yankKeyShadow.cgColor
        layer.shadowOpacity = 1
        layer.shadowRadius = 0
        layer.shadowOffset = CGSize(width: 0, height: 1)
    }
}

extension UIStackView {
    func applyYankKeyboardBar() {
        axis = .horizontal
        alignment = .center
        isLayoutMarginsRelativeArrangement = true
        directionalLayoutMargins = NSDirectionalEdgeInsets(top: 0, leading: Space.md, bottom: 0, trailing: Space.md)
        backgroundColor = .yankGround
        layer.cornerRadius = Radius.keyboardBar
    }
}
