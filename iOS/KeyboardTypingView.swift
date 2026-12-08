// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import UIKit

/// The typing side of the keyboard: a strip with Recent, Saved, suggestions and the mic, and below it the keys.
@MainActor
final class KeyboardTypingView: UIView {
    struct Actions {
        let showRecent: () -> Void
        let showSaved: () -> Void
        let toggleDictation: () -> Void
        let stopDictation: () -> Void
        let chooseDestination: (String?) -> Void
    }

    private enum Metric {
        static let keyHeight: CGFloat = 44
        static let stripHeight: CGFloat = 40
        static let keySpacing: CGFloat = 5
        static let rowSpacing: CGFloat = 9
        static let keyRadius: CGFloat = 6
        static let letterFontSize: CGFloat = 22
        static let wideKeyScale: CGFloat = 1.35
        static let layerKeyScale: CGFloat = 1.3
        static let returnKeyScale: CGFloat = 2
        static let deleteRepeatDelay: TimeInterval = 0.36
        static let deleteRepeatInterval: TimeInterval = 0.08
        static let panelSpacing: CGFloat = 16
        static let panelInset: CGFloat = 16
        static let stopInset: CGFloat = 32
        static let rowCount: CGFloat = 4
        static let destinationFontSize: CGFloat = 17
    }

    private enum Palette {
        static let letterKey = UIColor { $0.userInterfaceStyle == .dark
            ? UIColor(white: 0.40, alpha: 1) : UIColor.white }
        static let functionKey = UIColor { $0.userInterfaceStyle == .dark
            ? UIColor(white: 0.26, alpha: 1) : UIColor(red: 0.675, green: 0.690, blue: 0.729, alpha: 1) }
        static let shadow = UIColor.black.withAlphaComponent(0.18)
    }

    /// Bars that rise and fall with how loud the microphone hears, newest on the right.
    private final class WaveformView: UIView {
        private enum Shape {
            static let barCount = 28
            static let barWidth: CGFloat = 2
            static let barGap: CGFloat = 2
            static let height: CGFloat = 40
            static let restingHeight: CGFloat = 4
        }

        private var levels = [Float](repeating: 0, count: Shape.barCount)

        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .clear
            isAccessibilityElement = false
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override var intrinsicContentSize: CGSize {
            CGSize(width: CGFloat(Shape.barCount) * (Shape.barWidth + Shape.barGap) - Shape.barGap, height: Shape.height)
        }

        func push(_ level: Float) {
            levels.removeFirst()
            levels.append(min(1, max(0, level)))
            setNeedsDisplay()
        }

        func reset() {
            levels = [Float](repeating: 0, count: Shape.barCount)
            setNeedsDisplay()
        }

        override func draw(_ rect: CGRect) {
            UIColor.label.setFill()
            let step = Shape.barWidth + Shape.barGap
            let originX = (bounds.width - intrinsicContentSize.width) / 2
            for (index, level) in levels.enumerated() {
                let barHeight = Shape.restingHeight + CGFloat(level) * (bounds.height - Shape.restingHeight)
                let bar = CGRect(x: originX + CGFloat(index) * step, y: (bounds.height - barHeight) / 2,
                                 width: Shape.barWidth, height: barHeight)
                UIBezierPath(roundedRect: bar, cornerRadius: Shape.barWidth / 2).fill()
            }
        }
    }

    private final class KeyButton: UIButton {
        var press: (() -> Void)?
        /// The character a letter or mark key types, in lower case.
        var output = ""

        init(title: String? = nil, symbol: String? = nil, isFunction: Bool, fontSize: CGFloat = Metric.letterFontSize) {
            super.init(frame: .zero)
            var configuration = UIButton.Configuration.plain()
            configuration.title = title
            configuration.image = symbol.flatMap { UIImage(systemName: $0) }
            configuration.baseForegroundColor = .label
            configuration.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 2, bottom: 0, trailing: 2)
            configuration.background.backgroundColor = isFunction ? Palette.functionKey : Palette.letterKey
            configuration.background.cornerRadius = Metric.keyRadius
            configuration.titleLineBreakMode = .byClipping
            configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
                var outgoing = incoming
                outgoing.font = UIFontMetrics(forTextStyle: .title3)
                    .scaledFont(for: .systemFont(ofSize: fontSize), maximumPointSize: fontSize * 1.3)
                return outgoing
            }
            self.configuration = configuration
            layer.shadowColor = Palette.shadow.cgColor
            layer.shadowOpacity = 1
            layer.shadowRadius = 0
            layer.shadowOffset = CGSize(width: 0, height: 1)
            heightAnchor.constraint(equalToConstant: Metric.keyHeight).isActive = true
            addAction(UIAction { _ in KeyboardKeyHaptics.shared.tick() }, for: .touchDown)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func accessibilityActivate() -> Bool {
            guard let press else { return super.accessibilityActivate() }
            press()
            return true
        }
    }

    private let controller: UIInputViewController
    private let engine: KeyboardTypingEngine
    private let actions: Actions

    private var activeLayer: KeyboardLayer = .letters
    private var letterKeys: [KeyButton] = []
    private var shiftKey: KeyButton?
    private var returnKey: KeyButton?
    private var referenceKey: KeyButton?
    private var deleteTimer: Timer?
    private var deleteDelay: DispatchWorkItem?

    private let strip = UIStackView()
    private let listPicker = UISegmentedControl(items: ["Recent", "Saved"])
    private let suggestionsStack = UIStackView()
    private let suggestionButtons = (0..<3).map { _ in UIButton(type: .system) }
    private let micButton = UIButton(type: .system)
    private let dictationBar = UIStackView()
    private let typeOnPanel = KeyboardTypeOnPanel()
    private let waveform = WaveformView()
    private let dictationLabel = UILabel()
    private let destinationButton = UIButton(type: .system)
    private let stopButton = UIButton(type: .system)
    private let planeStack = UIStackView()
    private let surface = KeyboardLetterSurface()

    init(controller: UIInputViewController, engine: KeyboardTypingEngine, actions: Actions) {
        self.controller = controller
        self.engine = engine
        self.actions = actions
        super.init(frame: .zero)
        buildStrip()
        buildPlane()
        let root = UIStackView(arrangedSubviews: [strip, dictationBar, typeOnPanel, planeStack])
        root.axis = .vertical
        root.spacing = Metric.rowSpacing
        root.translatesAutoresizingMaskIntoConstraints = false
        addSubview(root)
        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: leadingAnchor),
            root.trailingAnchor.constraint(equalTo: trailingAnchor),
            root.topAnchor.constraint(equalTo: topAnchor),
            root.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
        buildSurface()
        showDictation(.idle, destinationName: nil)
        configureHaptics()
        reload()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    isolated deinit {
        stopDeleteRepeat()
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil { KeyboardKeyHaptics.shared.tearDown() } else { configureHaptics() }
    }

    // MARK: Strip

    private func buildStrip() {
        strip.axis = .horizontal
        strip.spacing = Metric.keySpacing
        strip.alignment = .fill
        listPicker.selectedSegmentIndex = UISegmentedControl.noSegment
        listPicker.setTitleTextAttributes([.font: UIFont.systemFont(ofSize: 14, weight: .semibold)], for: .normal)
        listPicker.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            let index = self.listPicker.selectedSegmentIndex
            self.listPicker.selectedSegmentIndex = UISegmentedControl.noSegment
            if index == 0 { self.actions.showRecent() } else { self.actions.showSaved() }
        }, for: .valueChanged)
        listPicker.setContentHuggingPriority(.required, for: .horizontal)
        listPicker.setContentCompressionResistancePriority(.required, for: .horizontal)
        suggestionsStack.axis = .horizontal
        suggestionsStack.distribution = .fillEqually
        for button in suggestionButtons {
            button.titleLabel?.adjustsFontSizeToFitWidth = true
            button.titleLabel?.minimumScaleFactor = 0.7
            button.titleLabel?.font = .preferredFont(forTextStyle: .body)
            button.setTitleColor(.label, for: .normal)
            button.addAction(UIAction { [weak self, weak button] _ in
                guard let word = button?.title(for: .normal), !word.isEmpty else { return }
                self?.engine.apply(suggestion: word)
                self?.reload()
            }, for: .touchUpInside)
            suggestionsStack.addArrangedSubview(button)
        }
        var mic = UIButton.Configuration.plain()
        mic.image = UIImage(systemName: "mic.fill")
        mic.baseForegroundColor = .label
        micButton.configuration = mic
        micButton.accessibilityLabel = "Dictate"
        micButton.addAction(UIAction { [weak self] _ in self?.actions.toggleDictation() }, for: .touchUpInside)
        micButton.setContentHuggingPriority(.required, for: .horizontal)
        for view in [listPicker, suggestionsStack, micButton] { strip.addArrangedSubview(view) }
        strip.heightAnchor.constraint(equalToConstant: Metric.stripHeight).isActive = true

        dictationBar.axis = .vertical
        dictationBar.spacing = Metric.panelSpacing
        dictationBar.alignment = .fill
        dictationBar.isLayoutMarginsRelativeArrangement = true
        dictationBar.layoutMargins = UIEdgeInsets(top: Metric.panelInset, left: Metric.panelInset,
                                                  bottom: 0, right: Metric.panelInset)
        dictationLabel.font = .preferredFont(forTextStyle: .body)
        dictationLabel.adjustsFontForContentSizeCategory = true
        dictationLabel.textColor = .secondaryLabel
        dictationLabel.textAlignment = .center
        dictationLabel.numberOfLines = 0
        destinationButton.accessibilityLabel = "Type on"
        destinationButton.addAction(UIAction { [weak self] _ in self?.openTypeOn() }, for: .touchUpInside)
        typeOnPanel.choose = { [weak self] id in
            self?.typeOnShown = false
            self?.actions.chooseDestination(id)
        }
        typeOnPanel.done = { [weak self] in self?.closeTypeOn() }
        var stop = UIButton.Configuration.filled()
        stop.title = "Stop"
        stop.cornerStyle = .capsule
        stop.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: Metric.stopInset, bottom: 0, trailing: Metric.stopInset)
        stopButton.configuration = stop
        stopButton.addAction(UIAction { [weak self] _ in self?.actions.stopDictation() }, for: .touchUpInside)
        dictationBar.addArrangedSubview(placed(destinationButton, at: .leading))
        dictationBar.addArrangedSubview(placed(waveform, at: .center))
        dictationBar.addArrangedSubview(dictationLabel)
        dictationBar.addArrangedSubview(placed(stopButton, at: .center))
        let panelHeight = Metric.stripHeight + Metric.rowCount * Metric.keyHeight + Metric.rowCount * Metric.rowSpacing
        dictationBar.heightAnchor.constraint(equalToConstant: panelHeight).isActive = true
        typeOnPanel.heightAnchor.constraint(equalToConstant: panelHeight).isActive = true
    }

    private enum Placement { case leading, center }

    /// Holds `view` at its own size at the leading edge or the middle of a full-width row.
    private func placed(_ view: UIView, at placement: Placement) -> UIView {
        let row = UIView()
        view.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(view)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: row.topAnchor),
            view.bottomAnchor.constraint(equalTo: row.bottomAnchor),
            placement == .leading
                ? view.leadingAnchor.constraint(equalTo: row.leadingAnchor)
                : view.centerXAnchor.constraint(equalTo: row.centerXAnchor)
        ])
        return row
    }

    /// Shows what the mic is doing in place of the suggestions, and where the words will go.
    func showDictation(_ status: KeyboardDictationClient.Status, destinations: [DictationDestination] = [],
                       destinationID: String? = nil, destinationName: String?) {
        let (active, text): (Bool, String) = switch status {
        case .starting: (true, "Starting…")
        case .listening: (true, "Listening")
        case .writing: (true, "Writing it down…")
        case .needsFullAccess: (false, "Turn on Allow Full Access for Yank in Settings to dictate.")
        case .openingApp: (false, "Opening Yank. Come back when dictation is on.")
        case .message(let message): (false, message)
        case .idle: (false, "")
        }
        let showsNotice = !active && !text.isEmpty
        shown = (status, destinations, destinationID, destinationName)
        if !active { typeOnShown = false }
        dictationBar.isHidden = !active || typeOnShown
        typeOnPanel.isHidden = !typeOnShown
        typeOnPanel.show(destinations: destinations, selectedID: destinationID)
        strip.isHidden = active
        planeStack.isHidden = active
        surface.isHidden = active
        if status != .listening { waveform.reset() }
        dictationLabel.text = text
        stopButton.superview?.isHidden = status != .listening && status != .starting
        micButton.accessibilityValue = active ? "On" : "Off"
        var configuration = UIButton.Configuration.plain()
        var label = AttributedString("Typing on ")
        label.foregroundColor = UIColor.secondaryLabel
        var device = AttributedString("\(destinationName ?? "This iPhone") ›")
        device.foregroundColor = UIColor.label
        device.font = UIFont.systemFont(ofSize: Metric.destinationFontSize, weight: .semibold)
        label.append(device)
        configuration.attributedTitle = label
        configuration.contentInsets = .zero
        destinationButton.configuration = configuration
        if showsNotice {
            suggestionButtons.forEach { $0.isHidden = true }
            noticeLabelText = text
            reload()
        } else {
            noticeLabelText = nil
            reload()
        }
    }

    private var noticeLabelText: String?
    private var typeOnShown = false
    /// What the dictation panel was last told, so the "Type on" list can open and close without a new status.
    private var shown: (status: KeyboardDictationClient.Status, destinations: [DictationDestination],
                        destinationID: String?, destinationName: String?) = (.idle, [], nil, nil)

    private func openTypeOn() {
        typeOnShown = true
        showDictation(shown.status, destinations: shown.destinations, destinationID: shown.destinationID,
                      destinationName: shown.destinationName)
    }

    private func closeTypeOn() {
        typeOnShown = false
        showDictation(shown.status, destinations: shown.destinations, destinationID: shown.destinationID,
                      destinationName: shown.destinationName)
    }

    /// Moves the waveform with how loud the microphone hears, 0 to 1.
    func showLevel(_ level: Float) {
        waveform.push(level)
    }

    /// Refreshes everything that follows the text in the field: suggestions, capitals, the return key's label.
    func reload() {
        engine.refreshCapitalization()
        let words = engine.suggestions()
        for (index, button) in suggestionButtons.enumerated() {
            if let notice = noticeLabelText {
                button.isHidden = index != 1
                button.setTitle(index == 1 ? notice : nil, for: .normal)
                button.titleLabel?.numberOfLines = 2
                button.titleLabel?.font = .preferredFont(forTextStyle: .footnote)
                button.isUserInteractionEnabled = false
            } else {
                button.isHidden = false
                button.isUserInteractionEnabled = true
                button.titleLabel?.numberOfLines = 1
                button.titleLabel?.font = .preferredFont(forTextStyle: .body)
                button.setTitle(index < words.count ? words[index] : nil, for: .normal)
            }
        }
        refreshKeys()
    }

    /// The field changed under the keyboard, as when a different one took focus.
    func fieldChanged() {
        let type = controller.textDocumentProxy.keyboardType
        let wantsNumbers: Bool = switch type {
        case .numberPad?, .decimalPad?, .phonePad?, .asciiCapableNumberPad?, .numbersAndPunctuation?: true
        default: false
        }
        let wanted: KeyboardLayer = wantsNumbers ? .numbers : .letters
        if activeLayer != wanted {
            activeLayer = wanted
            buildPlane()
        }
        configureHaptics()
        reload()
    }

    // MARK: Haptics

    /// Key taps tick only when the keyboard has Full Access, which the system requires, and the person has
    /// not turned key haptics off in the app.
    private func configureHaptics() {
        let defaults = UserDefaults(suiteName: AppGroupContainer.identifier)
        let wanted = defaults?.object(forKey: SettingsKeys.hapticsEnabled) as? Bool ?? true
        KeyboardKeyHaptics.shared.isEnabled = controller.hasFullAccess && wanted
        KeyboardKeyHaptics.shared.prepare()
    }

    // MARK: Letters, holds and swipes

    private func buildSurface() {
        surface.translatesAutoresizingMaskIntoConstraints = false
        addSubview(surface)
        NSLayoutConstraint.activate([
            surface.leadingAnchor.constraint(equalTo: planeStack.leadingAnchor),
            surface.trailingAnchor.constraint(equalTo: planeStack.trailingAnchor),
            surface.topAnchor.constraint(equalTo: planeStack.topAnchor),
            surface.bottomAnchor.constraint(equalTo: planeStack.bottomAnchor)
        ])
        surface.slop = CGSize(width: Metric.keySpacing / 2, height: Metric.rowSpacing / 2)
        surface.letters = { [weak self] in self?.letterFrames() ?? [] }
        surface.tap = { [weak self] letter in
            self?.engine.type(letter.title, now: Date().timeIntervalSince1970)
            self?.reload()
        }
        surface.accents = { [weak self] letter in
            guard let self else { return [] }
            return KeyboardAccents.options(
                for: letter.output, uppercase: self.engine.shift.isUppercase,
                language: self.controller.textInputMode?.primaryLanguage
            )
        }
        surface.chooseAccent = { [weak self] accent in
            self?.engine.type(accent, now: Date().timeIntervalSince1970)
            self?.reload()
        }
        surface.canSwipe = { [weak self] in self?.engine.allowsSwipe ?? false }
        surface.swipe = { [weak self] points in self?.typeSwipe(points) }
    }

    private func letterFrames() -> [KeyboardLetterSurface.Letter] {
        letterKeys.map {
            KeyboardLetterSurface.Letter(
                output: $0.output, title: $0.configuration?.title ?? $0.output,
                frame: $0.convert($0.bounds, to: surface)
            )
        }
    }

    private func typeSwipe(_ points: [CGPoint]) {
        let letters = letterFrames()
        guard let sample = letters.first else { return }
        let keys = letters.compactMap { letter in
            letter.output.first.map {
                KeyboardSwipeDecoder.Key(letter: $0, center: CGPoint(x: letter.frame.midX, y: letter.frame.midY))
            }
        }
        let pitch = CGSize(width: sample.frame.width + Metric.keySpacing, height: sample.frame.height + Metric.rowSpacing)
        let words = KeyboardSwipeDecoder(keys: keys, pitch: pitch).decode(path: points) { engine.completions(for: $0) }
        engine.insertSwiped(words)
        reload()
    }

    // MARK: Keys

    private func buildPlane() {
        stopDeleteRepeat()
        planeStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        letterKeys = []
        shiftKey = nil
        planeStack.axis = .vertical
        planeStack.spacing = Metric.rowSpacing
        let rows: [[Character]]
        switch activeLayer {
        case .letters:
            rows = [Array("qwertyuiop"), Array("asdfghjkl"), Array("zxcvbnm")]
        case .numbers:
            rows = [Array("1234567890"), Array("-/:;()$&@\""), Array(".,?!'")]
        case .symbols:
            rows = [Array("[]{}#%^*+="), Array("_\\|~<>€£¥•"), Array(".,?!'")]
        }
        let first = row(rows[0])
        referenceKey = first.keys.first
        planeStack.addArrangedSubview(first.stack)
        planeStack.addArrangedSubview(secondRow(rows[1]))
        planeStack.addArrangedSubview(thirdRow(rows[2]))
        planeStack.addArrangedSubview(bottomRow())
    }

    private func characterKey(_ character: Character) -> KeyButton {
        let key = KeyButton(title: String(character), isFunction: false)
        key.output = String(character)
        key.accessibilityLabel = String(character)
        key.press = { [weak self, weak key] in
            guard let self, let title = key?.configuration?.title else { return }
            self.engine.type(title, now: Date().timeIntervalSince1970)
            self.reload()
        }
        key.addAction(UIAction { [weak key] _ in key?.press?() }, for: .touchDown)
        if activeLayer == .letters, character.isLetter {
            letterKeys.append(key)
            // The letter surface reads the touches on these keys; the keys only draw.
            key.isUserInteractionEnabled = false
        }
        return key
    }

    private func row(_ characters: [Character]) -> (stack: UIStackView, keys: [KeyButton]) {
        let keys = characters.map(characterKey)
        let stack = UIStackView(arrangedSubviews: keys)
        stack.axis = .horizontal
        stack.spacing = Metric.keySpacing
        stack.distribution = .fillEqually
        return (stack, keys)
    }

    private func secondRow(_ characters: [Character]) -> UIView {
        let keys = characters.map(characterKey)
        guard activeLayer == .letters, let reference = referenceKey else {
            let stack = UIStackView(arrangedSubviews: keys)
            stack.axis = .horizontal
            stack.spacing = Metric.keySpacing
            stack.distribution = .fillEqually
            return stack
        }
        let left = UIView()
        let right = UIView()
        let stack = UIStackView(arrangedSubviews: [left] + keys + [right])
        stack.axis = .horizontal
        stack.spacing = Metric.keySpacing
        for key in keys { key.widthAnchor.constraint(equalTo: reference.widthAnchor).isActive = true }
        // Half a key less half a gap, so the row ends where the one above it does.
        let inset = Metric.keySpacing / 2
        left.widthAnchor.constraint(equalTo: reference.widthAnchor, multiplier: 0.5, constant: -inset).isActive = true
        right.widthAnchor.constraint(equalTo: reference.widthAnchor, multiplier: 0.5, constant: -inset).isActive = true
        return stack
    }

    private func thirdRow(_ characters: [Character]) -> UIView {
        let keys = characters.map(characterKey)
        let leading: KeyButton
        switch activeLayer {
        case .letters:
            leading = KeyButton(symbol: "shift", isFunction: true)
            leading.accessibilityLabel = "Shift"
            leading.press = { [weak self] in
                guard let self else { return }
                self.engine.tapShift(now: Date().timeIntervalSince1970)
                self.refreshKeys()
            }
            shiftKey = leading
        case .numbers:
            leading = KeyButton(title: "#+=", isFunction: true, fontSize: 16)
            leading.press = { [weak self] in self?.switchLayer(.symbols) }
        case .symbols:
            leading = KeyButton(title: "123", isFunction: true, fontSize: 16)
            leading.press = { [weak self] in self?.switchLayer(.numbers) }
        }
        leading.addAction(UIAction { [weak leading] _ in leading?.press?() }, for: .touchUpInside)

        let delete = KeyButton(symbol: "delete.left", isFunction: true)
        delete.accessibilityLabel = "Delete"
        delete.press = { [weak self] in
            self?.engine.deleteBackward()
            self?.reload()
        }
        delete.addAction(UIAction { [weak self] _ in
            self?.engine.deleteBackward()
            self?.reload()
            self?.scheduleDeleteRepeat()
        }, for: .touchDown)
        delete.addAction(UIAction { [weak self] _ in self?.stopDeleteRepeat() },
                         for: [.touchUpInside, .touchUpOutside, .touchCancel, .touchDragExit])

        let stack = UIStackView(arrangedSubviews: [leading] + keys + [delete])
        stack.axis = .horizontal
        stack.spacing = Metric.keySpacing
        if let reference = referenceKey {
            let scale: CGFloat = activeLayer == .letters ? 1 : Metric.wideKeyScale
            for key in keys { key.widthAnchor.constraint(equalTo: reference.widthAnchor, multiplier: scale).isActive = true }
        }
        delete.widthAnchor.constraint(equalTo: leading.widthAnchor).isActive = true
        leading.setContentHuggingPriority(.defaultLow, for: .horizontal)
        delete.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return stack
    }

    private func bottomRow() -> UIView {
        let layerKey = KeyButton(title: activeLayer == .letters ? "123" : "ABC", isFunction: true, fontSize: 16)
        layerKey.accessibilityLabel = activeLayer == .letters ? "Numbers" : "Letters"
        layerKey.press = { [weak self] in
            guard let self else { return }
            self.switchLayer(self.activeLayer == .letters ? .numbers : .letters)
        }
        layerKey.addAction(UIAction { [weak layerKey] _ in layerKey?.press?() }, for: .touchUpInside)

        var views: [UIView] = [layerKey]
        if controller.needsInputModeSwitchKey {
            let globe = KeyButton(symbol: "globe", isFunction: true)
            globe.accessibilityLabel = "Next keyboard"
            globe.addTarget(controller, action: #selector(UIInputViewController.handleInputModeList(from:with:)),
                            for: .allTouchEvents)
            globe.press = { [weak self] in self?.controller.advanceToNextInputMode() }
            views.append(globe)
            if let reference = referenceKey { globe.widthAnchor.constraint(equalTo: reference.widthAnchor).isActive = true }
        }

        let space = KeyButton(title: "space", isFunction: false, fontSize: 16)
        space.accessibilityLabel = "Space"
        space.press = { [weak self] in
            self?.engine.space(now: Date().timeIntervalSince1970)
            self?.reload()
        }
        space.addAction(UIAction { [weak space] _ in space?.press?() }, for: .touchDown)
        space.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let enter = KeyButton(title: returnTitle, isFunction: true, fontSize: 16)
        enter.accessibilityLabel = "Return"
        enter.press = { [weak self] in
            self?.engine.returnKey()
            self?.reload()
        }
        enter.addAction(UIAction { [weak enter] _ in enter?.press?() }, for: .touchUpInside)
        returnKey = enter

        views += [space, enter]
        let stack = UIStackView(arrangedSubviews: views)
        stack.axis = .horizontal
        stack.spacing = Metric.keySpacing
        if let reference = referenceKey {
            layerKey.widthAnchor.constraint(equalTo: reference.widthAnchor, multiplier: Metric.layerKeyScale).isActive = true
            enter.widthAnchor.constraint(equalTo: reference.widthAnchor, multiplier: Metric.returnKeyScale).isActive = true
        }
        return stack
    }

    private var returnTitle: String {
        switch controller.textDocumentProxy.returnKeyType {
        case .go?: "go"
        case .search?, .google?, .yahoo?: "search"
        case .send?: "send"
        case .done?: "done"
        case .next?: "next"
        case .join?: "join"
        case .route?: "route"
        case .emergencyCall?: "call"
        default: "return"
        }
    }

    private func switchLayer(_ next: KeyboardLayer) {
        activeLayer = next
        buildPlane()
        reload()
    }

    private func refreshKeys() {
        let upper = engine.shift.isUppercase
        for key in letterKeys {
            key.configuration?.title = upper ? key.output.uppercased() : key.output.lowercased()
        }
        let symbol: String = switch engine.shift.state {
        case .off: "shift"
        case .on: "shift.fill"
        case .locked: "capslock.fill"
        }
        shiftKey?.configuration?.image = UIImage(systemName: symbol)
        shiftKey?.accessibilityValue = engine.shift.state == .off ? "Off" : engine.shift.state == .on ? "On" : "Locked"
        returnKey?.configuration?.title = returnTitle
    }

    // MARK: Delete repeat

    private func scheduleDeleteRepeat() {
        stopDeleteRepeat()
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.deleteTimer = Timer.scheduledTimer(withTimeInterval: Metric.deleteRepeatInterval, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.engine.deleteBackward()
                        self?.reload()
                    }
                }
            }
        }
        deleteDelay = item
        DispatchQueue.main.asyncAfter(deadline: .now() + Metric.deleteRepeatDelay, execute: item)
    }

    func stopDeleteRepeat() {
        deleteDelay?.cancel()
        deleteDelay = nil
        deleteTimer?.invalidate()
        deleteTimer = nil
    }
}
