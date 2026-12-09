// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import UIKit

/// The "Type on" list: this iPhone and each computer the words can go to. A keyboard cannot present a sheet, so
/// the list is drawn inside the keyboard's own frame, in place of the keys.
@MainActor
final class KeyboardTypeOnPanel: UIView {
    private enum Metric {
        static let inset: CGFloat = 16
        static let headerSpacing: CGFloat = 8
        static let rowHeight: CGFloat = 44
        static let rowSpacing: CGFloat = 12
        static let iconSize: CGFloat = 24
        static let unreachableAlpha: CGFloat = 0.5
    }

    private static let thisPhoneSymbol = "iphone"
    private static let computerSymbol = "desktopcomputer"

    /// A row: icon, name, and on the right a check for the current choice or a short note.
    private final class Row: UIControl {
        init(symbol: String, title: String, note: String?, isCurrent: Bool, isReachable: Bool) {
            super.init(frame: .zero)
            let icon = UIImageView(image: UIImage(systemName: symbol))
            icon.tintColor = .yankText
            icon.contentMode = .scaleAspectFit
            icon.widthAnchor.constraint(equalToConstant: Metric.iconSize).isActive = true
            let name = UILabel()
            name.text = title
            name.font = UIFontMetrics(forTextStyle: .body).scaledFont(for: YankTypeface.body.uiKit(TypeScale.body))
            name.adjustsFontForContentSizeCategory = true
            name.textColor = isReachable ? .yankText : .yankSecondary
            name.setContentHuggingPriority(.defaultLow, for: .horizontal)
            var parts: [UIView] = [icon, name]
            if isCurrent {
                let check = UIImageView(image: UIImage(systemName: "checkmark"))
                check.tintColor = .yankText
                check.setContentHuggingPriority(.required, for: .horizontal)
                parts.append(check)
            } else if let note {
                let label = UILabel()
                label.text = note
                label.font = UIFontMetrics(forTextStyle: .footnote).scaledFont(for: YankTypeface.body.uiKit(TypeScale.caption))
                label.adjustsFontForContentSizeCategory = true
                label.textColor = .yankSecondary
                label.setContentHuggingPriority(.required, for: .horizontal)
                parts.append(label)
            }
            let stack = UIStackView(arrangedSubviews: parts)
            stack.axis = .horizontal
            stack.alignment = .center
            stack.spacing = Metric.rowSpacing
            stack.isUserInteractionEnabled = false
            stack.translatesAutoresizingMaskIntoConstraints = false
            addSubview(stack)
            NSLayoutConstraint.activate([
                stack.leadingAnchor.constraint(equalTo: leadingAnchor),
                stack.trailingAnchor.constraint(equalTo: trailingAnchor),
                stack.topAnchor.constraint(equalTo: topAnchor),
                stack.bottomAnchor.constraint(equalTo: bottomAnchor),
                heightAnchor.constraint(greaterThanOrEqualToConstant: Metric.rowHeight)
            ])
            icon.alpha = isReachable ? 1 : Metric.unreachableAlpha
            isEnabled = isReachable
            isAccessibilityElement = true
            accessibilityLabel = title
            accessibilityValue = isCurrent ? "Selected" : note
            accessibilityTraits = isCurrent ? [.button, .selected] : [.button]
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    }

    /// Called with the chosen computer's id, or nil for this iPhone.
    var choose: (String?) -> Void = { _ in }
    var done: () -> Void = {}

    private let rows = UIStackView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        let title = UILabel()
        title.text = "Type on"
        title.font = UIFontMetrics(forTextStyle: .title3)
            .scaledFont(for: YankTypeface.heading.uiKit(TypeScale.title))
        title.adjustsFontForContentSizeCategory = true
        title.accessibilityTraits = .header
        var finish = UIButton.Configuration.plain()
        finish.title = "Done"
        let doneButton = UIButton(configuration: finish)
        doneButton.addAction(UIAction { [weak self] _ in self?.done() }, for: .touchUpInside)
        doneButton.setContentHuggingPriority(.required, for: .horizontal)
        let header = UIStackView(arrangedSubviews: [title, doneButton])
        header.axis = .horizontal
        header.alignment = .center

        rows.axis = .vertical
        rows.spacing = 0
        let scroll = UIScrollView()
        scroll.alwaysBounceVertical = false
        rows.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(rows)
        NSLayoutConstraint.activate([
            rows.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
            rows.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
            rows.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            rows.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
            rows.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor)
        ])

        let root = UIStackView(arrangedSubviews: [header, scroll])
        root.axis = .vertical
        root.spacing = Metric.headerSpacing
        root.isLayoutMarginsRelativeArrangement = true
        root.layoutMargins = UIEdgeInsets(top: Metric.inset, left: Metric.inset, bottom: 0, right: Metric.inset)
        root.translatesAutoresizingMaskIntoConstraints = false
        addSubview(root)
        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: leadingAnchor),
            root.trailingAnchor.constraint(equalTo: trailingAnchor),
            root.topAnchor.constraint(equalTo: topAnchor),
            root.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Lists this iPhone and `destinations`, with a check on the one with `selectedID` (nil is this iPhone).
    func show(destinations: [DictationDestination], selectedID: String?) {
        rows.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let phone = Row(symbol: Self.thisPhoneSymbol, title: "This iPhone", note: nil,
                        isCurrent: selectedID == nil, isReachable: true)
        phone.addAction(UIAction { [weak self] _ in self?.choose(nil) }, for: .touchUpInside)
        rows.addArrangedSubview(phone)
        for destination in destinations {
            let row = Row(symbol: destination.symbol ?? Self.computerSymbol, title: destination.name,
                          note: destination.reachable ? nil : "Can’t reach it",
                          isCurrent: selectedID == destination.id, isReachable: destination.reachable)
            row.addAction(UIAction { [weak self] _ in self?.choose(destination.id) }, for: .touchUpInside)
            rows.addArrangedSubview(row)
        }
    }
}
