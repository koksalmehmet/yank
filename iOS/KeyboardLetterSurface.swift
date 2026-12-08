// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import UIKit

/// A clear layer over the letter keys that reads the fingers: a tap types the key under it, a hold offers the
/// key's accents, and a drag across the keys is a swipe. The keys under it only draw. It tracks each finger on its
/// own, so fast typing with two thumbs does not drop letters. The swipe and the held accents follow Hex's keyboard
/// (Hex, MIT, see NOTICE).
@MainActor
final class KeyboardLetterSurface: UIView {
    struct Letter {
        /// The key's letter in lower case.
        let output: String
        /// What the key shows now, in the case it will type.
        let title: String
        let frame: CGRect
    }

    private enum Metric {
        static let holdDelay: TimeInterval = 0.4
        static let swipeDistance: CGFloat = 26
        static let optionWidth: CGFloat = 34
        static let calloutHeight: CGFloat = 54
        static let calloutPadding: CGFloat = 4
        static let calloutGap: CGFloat = 6
        static let calloutRadius: CGFloat = 10
        static let previewFontSize: CGFloat = 32
        static let optionFontSize: CGFloat = 26
        static let trailWidth: CGFloat = 5
        static let trailAlpha: CGFloat = 0.45
        static let maxTrailPoints = 60
    }

    private final class Track {
        let letter: Letter?
        let start: CGPoint
        var points: [CGPoint]
        var isSwiping = false
        var accents: [String] = []
        var selection = 0
        var hold: Timer?

        init(letter: Letter?, start: CGPoint) {
            self.letter = letter
            self.start = start
            points = [start]
        }
    }

    /// The letter keys where they are now, in this view's coordinates.
    var letters: () -> [Letter] = { [] }
    var tap: (Letter) -> Void = { _ in }
    /// What holding a key offers, its own letter first; fewer than two means nothing.
    var accents: (Letter) -> [String] = { _ in [] }
    var chooseAccent: (String) -> Void = { _ in }
    var canSwipe: () -> Bool = { false }
    var swipe: ([CGPoint]) -> Void = { _ in }
    /// How far past a key's edge still counts as the key, which covers the gaps between keys.
    var slop = CGSize.zero

    private var tracks: [ObjectIdentifier: Track] = [:]
    private let callout = UIView()
    private var optionLabels: [UILabel] = []
    private let trail = CAShapeLayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        isMultipleTouchEnabled = true
        backgroundColor = .clear
        callout.isUserInteractionEnabled = false
        callout.isHidden = true
        callout.layer.cornerRadius = Metric.calloutRadius
        callout.layer.shadowOpacity = 0.25
        callout.layer.shadowRadius = 3
        callout.layer.shadowOffset = CGSize(width: 0, height: 1)
        addSubview(callout)
        trail.fillColor = nil
        trail.lineWidth = Metric.trailWidth
        trail.lineCap = .round
        trail.lineJoin = .round
        layer.addSublayer(trail)
        updateColors()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (surface: KeyboardLetterSurface, _) in
            surface.updateColors()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func updateColors() {
        callout.backgroundColor = UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.40, alpha: 1) : .white }
        trail.strokeColor = tintColor.withAlphaComponent(Metric.trailAlpha).cgColor
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        letter(at: point, in: letters()) == nil ? nil : self
    }

    private func letter(at point: CGPoint, in letters: [Letter]) -> Letter? {
        letters.first { $0.frame.insetBy(dx: -slop.width, dy: -slop.height).contains(point) }
    }

    // MARK: Touches

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        let all = letters()
        for touch in touches {
            let point = touch.location(in: self)
            let track = Track(letter: letter(at: point, in: all), start: point)
            let id = ObjectIdentifier(touch)
            tracks[id] = track
            KeyboardKeyHaptics.shared.tick()
            guard let letter = track.letter else { continue }
            showCallout(above: letter, options: [letter.title], selection: 0, fontSize: Metric.previewFontSize)
            track.hold = Timer.scheduledTimer(withTimeInterval: Metric.holdDelay, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.offerAccents(for: id) }
            }
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            guard let track = tracks[ObjectIdentifier(touch)] else { continue }
            let point = touch.location(in: self)
            track.points.append(point)
            if !track.accents.isEmpty {
                select(at: point, in: track)
            } else if track.isSwiping {
                drawTrail(track.points)
            } else if track.letter != nil, canSwipe(),
                      hypot(point.x - track.start.x, point.y - track.start.y) > Metric.swipeDistance {
                track.isSwiping = true
                track.hold?.invalidate()
                track.hold = nil
                callout.isHidden = true
                drawTrail(track.points)
            }
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            guard let track = tracks.removeValue(forKey: ObjectIdentifier(touch)) else { continue }
            track.hold?.invalidate()
            callout.isHidden = true
            clearTrail()
            if !track.accents.isEmpty {
                chooseAccent(track.accents[track.selection])
            } else if track.isSwiping {
                swipe(track.points)
            } else if let letter = track.letter {
                tap(letter)
            }
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            tracks.removeValue(forKey: ObjectIdentifier(touch))?.hold?.invalidate()
        }
        callout.isHidden = true
        clearTrail()
    }

    // MARK: Accents

    private func offerAccents(for id: ObjectIdentifier) {
        guard let track = tracks[id], !track.isSwiping, let letter = track.letter else { return }
        let options = accents(letter)
        guard options.count > 1 else { return }
        track.accents = options
        track.selection = 0
        showCallout(above: letter, options: options, selection: 0, fontSize: Metric.optionFontSize)
    }

    private func select(at point: CGPoint, in track: Track) {
        guard !track.accents.isEmpty else { return }
        let index = Int((point.x - callout.frame.minX - Metric.calloutPadding) / Metric.optionWidth)
        let selection = min(max(index, 0), track.accents.count - 1)
        guard selection != track.selection else { return }
        track.selection = selection
        highlight(selection)
        KeyboardKeyHaptics.shared.tick()
    }

    // MARK: Callout

    private func showCallout(above letter: Letter, options: [String], selection: Int, fontSize: CGFloat) {
        optionLabels.forEach { $0.removeFromSuperview() }
        optionLabels = options.map { option in
            let label = UILabel()
            label.text = option
            label.textAlignment = .center
            label.font = .systemFont(ofSize: fontSize)
            label.textColor = .label
            label.layer.cornerRadius = Metric.calloutRadius - Metric.calloutPadding
            label.layer.masksToBounds = true
            callout.addSubview(label)
            return label
        }
        let width = CGFloat(options.count) * Metric.optionWidth + Metric.calloutPadding * 2
        let x = min(max(letter.frame.midX - width / 2, 0), max(bounds.width - width, 0))
        callout.frame = CGRect(x: x, y: letter.frame.minY - Metric.calloutHeight - Metric.calloutGap,
                               width: width, height: Metric.calloutHeight)
        for (index, label) in optionLabels.enumerated() {
            label.frame = CGRect(x: Metric.calloutPadding + CGFloat(index) * Metric.optionWidth,
                                 y: Metric.calloutPadding, width: Metric.optionWidth,
                                 height: Metric.calloutHeight - Metric.calloutPadding * 2)
        }
        highlight(options.count > 1 ? selection : nil)
        callout.isHidden = false
        bringSubviewToFront(callout)
    }

    private func highlight(_ selection: Int?) {
        for (index, label) in optionLabels.enumerated() {
            let selected = index == selection
            label.backgroundColor = selected ? tintColor : .clear
            label.textColor = selected ? .white : .label
        }
    }

    // MARK: Trail

    private func drawTrail(_ points: [CGPoint]) {
        let path = UIBezierPath()
        for (index, point) in points.suffix(Metric.maxTrailPoints).enumerated() {
            if index == 0 { path.move(to: point) } else { path.addLine(to: point) }
        }
        trail.path = path.cgPath
    }

    private func clearTrail() {
        trail.path = nil
    }
}
