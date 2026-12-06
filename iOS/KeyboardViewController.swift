// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import SwiftUI
import UIKit
import os

private enum KeyboardFilter: CaseIterable {
    case all
    case pinned
    case bookmarked
    case links
    case snippets

    var title: String {
        switch self {
        case .all:        "All"
        case .pinned:     "Pinned"
        case .bookmarked: "Bookmarked"
        case .links:      "Links"
        case .snippets:   "Snippets"
        }
    }
}

private enum KeyboardMetrics {
    static let baseHeight: CGFloat = 282
    static let maxHeightScale: CGFloat = 1.35
    static let outerHorizontalInset: CGFloat = 10
    static let outerTopInset: CGFloat = 12
    static let outerBottomInset: CGFloat = 6
    static let chipSpacing: CGFloat = 6
    static let chipHeight: CGFloat = 28
    static let gridSpacing: CGFloat = 6
    static let tileMinHeight: CGFloat = 48
    static let tileCornerRadius: CGFloat = 9
    static let keyHeight: CGFloat = 42
    static let keyCornerRadius: CGFloat = 6
    static let keyMinWidth: CGFloat = 44
    static let returnKeyMinWidth: CGFloat = 66
    static let keySpacing: CGFloat = 8
    static let pressDuration: TimeInterval = 0.10
    static let deleteRepeatDelay: TimeInterval = 0.36
    static let deleteRepeatInterval: TimeInterval = 0.09
    static let openNoticeDuration: TimeInterval = 5.0
}

private enum KeyboardPalette {
    static let backdrop = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.17, green: 0.17, blue: 0.18, alpha: 1)
            : UIColor(red: 0.820, green: 0.827, blue: 0.851, alpha: 1)
    }

    static let chipBackground = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor.white.withAlphaComponent(0.14)
            : UIColor.white.withAlphaComponent(0.68)
    }

    static let chipSelectedBackground = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.984, green: 0.749, blue: 0.141, alpha: 0.24)
            : UIColor(red: 1.0, green: 0.949, blue: 0.812, alpha: 1)
    }

    static let chipSelectedInk = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.984, green: 0.749, blue: 0.141, alpha: 1)
            : UIColor(red: 0.510, green: 0.388, blue: 0.071, alpha: 1)
    }

    static let tileBackground = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.28, green: 0.28, blue: 0.29, alpha: 1)
            : .white
    }

    static let tileFlash = UIColor(red: 0.984, green: 0.749, blue: 0.141, alpha: 0.28)

    static let keyBackground = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.35, green: 0.35, blue: 0.36, alpha: 1)
            : UIColor(red: 0.953, green: 0.953, blue: 0.961, alpha: 1)
    }

    static let keyShadow = UIColor.black.withAlphaComponent(0.18)
}

final class KeyboardViewController: UIInputViewController {
    private static let log = Logger(subsystem: "com.thepatientzero.yank", category: "keyboard")
    private let appGroup = AppGroupContainer.live()
    private var items: [ClipboardItem] = []
    private var listableItems: [ClipboardItem] = []
    private var snippets: [LauncherSnippet] = []
    private var clipsReadable = false
    private var snippetsReadable = false
    private var snippetsLoaded = false
    private var isAppLocked = false
    private var selectedFilter: KeyboardFilter = .all
    private var chipButtons: [(filter: KeyboardFilter, button: KeyboardChipButton)] = []

    private let rootStack = UIStackView()
    private let chipScrollView = UIScrollView()
    private let chipStack = UIStackView()
    private let gridScrollView = UIScrollView()
    private let gridStack = UIStackView()
    private let openNoticeLabel = UILabel()
    private let bottomBar = UIStackView()
    private var heightConstraint: NSLayoutConstraint?
    private var statusHost: UIHostingController<KeyboardStatusView>?
    private var deleteRepeatTimer: Timer?
    private var deleteDelayWorkItem: DispatchWorkItem?
    private var openNoticeWorkItem: DispatchWorkItem?
    private var lockExpiryTimer: Timer?
    private var lockObservers: [NSObjectProtocol] = []
    private var isObservingDarwinLock = false
    private var renderedColumnCount = 2

    private lazy var globeButton: KeyboardKeyButton = makeGlobeButton()
    private lazy var deleteButton: KeyboardKeyButton = makeDeleteButton()
    private lazy var returnButton: KeyboardKeyButton = makeReturnButton()

    isolated deinit {
        stopDeleteRepeat()
        clearOpenNotice()
        stopLockMonitoring()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        if #available(iOS 26.0, *) {
            view.backgroundColor = .clear
        } else {
            view.backgroundColor = KeyboardPalette.backdrop
        }
        configureLayout()
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (controller: KeyboardViewController, _) in
            controller.handleContentSizeChange()
        }
        render()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        updateInputModeSwitchVisibility()
        startLockMonitoring()
        render()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let desiredColumns = preferredColumnCount()
        if desiredColumns != renderedColumnCount, statusHost == nil {
            showSelectedGrid()
        }
    }

    override func textDidChange(_ textInput: (any UITextInput)?) {
        super.textDidChange(textInput)
        updateInputModeSwitchVisibility()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        stopDeleteRepeat()
        clearOpenNotice()
        stopLockMonitoring()
        clearSensitiveContentForLock()
    }

    // MARK: - Layout

    private func configureLayout() {
        let constraint = view.heightAnchor.constraint(equalToConstant: KeyboardMetrics.baseHeight)
        constraint.priority = .defaultHigh
        constraint.isActive = true
        heightConstraint = constraint
        updateKeyboardHeight()

        rootStack.axis = .vertical
        rootStack.alignment = .fill
        rootStack.spacing = 8
        rootStack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(rootStack)

        chipScrollView.showsHorizontalScrollIndicator = false
        chipScrollView.alwaysBounceHorizontal = false
        chipScrollView.translatesAutoresizingMaskIntoConstraints = false
        if #available(iOS 26.0, *) {
            chipScrollView.topEdgeEffect.isHidden = true
            chipScrollView.bottomEdgeEffect.isHidden = true
            chipScrollView.leftEdgeEffect.isHidden = true
            chipScrollView.rightEdgeEffect.isHidden = true
        }

        chipStack.axis = .horizontal
        chipStack.alignment = .center
        chipStack.spacing = KeyboardMetrics.chipSpacing
        chipStack.translatesAutoresizingMaskIntoConstraints = false
        chipScrollView.addSubview(chipStack)

        for filter in KeyboardFilter.allCases {
            let chip = KeyboardChipButton(title: filter.title)
            chip.isSelected = filter == selectedFilter
            chip.addAction(UIAction { [weak self] _ in self?.select(filter) }, for: .touchUpInside)
            chipStack.addArrangedSubview(chip)
            chipButtons.append((filter, chip))
        }

        gridScrollView.showsVerticalScrollIndicator = true
        gridScrollView.alwaysBounceVertical = false
        gridScrollView.keyboardDismissMode = .none
        gridScrollView.translatesAutoresizingMaskIntoConstraints = false
        if #available(iOS 26.0, *) {
            gridScrollView.topEdgeEffect.isHidden = true
            gridScrollView.bottomEdgeEffect.isHidden = true
        }

        gridStack.axis = .vertical
        gridStack.alignment = .fill
        gridStack.spacing = KeyboardMetrics.gridSpacing
        gridStack.translatesAutoresizingMaskIntoConstraints = false
        gridScrollView.addSubview(gridStack)

        bottomBar.axis = .horizontal
        bottomBar.alignment = .center
        bottomBar.spacing = KeyboardMetrics.keySpacing
        bottomBar.translatesAutoresizingMaskIntoConstraints = false

        let spacer = UIView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        spacer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        bottomBar.addArrangedSubview(globeButton)
        bottomBar.addArrangedSubview(spacer)
        bottomBar.addArrangedSubview(deleteButton)
        bottomBar.addArrangedSubview(returnButton)
        updateInputModeSwitchVisibility()

        openNoticeLabel.font = .preferredFont(forTextStyle: .footnote)
        openNoticeLabel.adjustsFontForContentSizeCategory = true
        openNoticeLabel.textColor = .secondaryLabel
        openNoticeLabel.textAlignment = .center
        openNoticeLabel.numberOfLines = 2
        openNoticeLabel.isHidden = true

        rootStack.addArrangedSubview(chipScrollView)
        rootStack.addArrangedSubview(gridScrollView)
        rootStack.addArrangedSubview(openNoticeLabel)
        rootStack.addArrangedSubview(bottomBar)

        NSLayoutConstraint.activate([
            rootStack.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: KeyboardMetrics.outerHorizontalInset),
            rootStack.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -KeyboardMetrics.outerHorizontalInset),
            rootStack.topAnchor.constraint(equalTo: view.topAnchor, constant: KeyboardMetrics.outerTopInset),
            rootStack.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -KeyboardMetrics.outerBottomInset),

            chipStack.leadingAnchor.constraint(equalTo: chipScrollView.contentLayoutGuide.leadingAnchor),
            chipStack.trailingAnchor.constraint(equalTo: chipScrollView.contentLayoutGuide.trailingAnchor),
            chipStack.topAnchor.constraint(equalTo: chipScrollView.contentLayoutGuide.topAnchor),
            chipStack.bottomAnchor.constraint(equalTo: chipScrollView.contentLayoutGuide.bottomAnchor),
            chipScrollView.frameLayoutGuide.heightAnchor.constraint(equalTo: chipScrollView.contentLayoutGuide.heightAnchor),

            gridStack.leadingAnchor.constraint(equalTo: gridScrollView.contentLayoutGuide.leadingAnchor),
            gridStack.trailingAnchor.constraint(equalTo: gridScrollView.contentLayoutGuide.trailingAnchor),
            gridStack.topAnchor.constraint(equalTo: gridScrollView.contentLayoutGuide.topAnchor),
            gridStack.bottomAnchor.constraint(equalTo: gridScrollView.contentLayoutGuide.bottomAnchor),
            gridStack.widthAnchor.constraint(equalTo: gridScrollView.frameLayoutGuide.widthAnchor)
        ])
    }

    private func updateKeyboardHeight() {
        let scaled = min(
            UIFontMetrics.default.scaledValue(for: KeyboardMetrics.baseHeight, compatibleWith: traitCollection),
            KeyboardMetrics.baseHeight * KeyboardMetrics.maxHeightScale
        )
        heightConstraint?.constant = scaled
    }

    private func handleContentSizeChange() {
        updateKeyboardHeight()
        for entry in chipButtons {
            entry.button.setNeedsUpdateConfiguration()
        }
        globeButton.setNeedsUpdateConfiguration()
        deleteButton.setNeedsUpdateConfiguration()
        returnButton.setNeedsUpdateConfiguration()
        showSelectedGrid()
    }

    private func updateInputModeSwitchVisibility() {
        globeButton.isHidden = !needsInputModeSwitchKey
    }

    private func preferredColumnCount() -> Int {
        if traitCollection.preferredContentSizeCategory.isAccessibilityCategory {
            return 1
        }
        if traitCollection.preferredContentSizeCategory >= .extraExtraLarge,
           view.bounds.width > 0, view.bounds.width < 360 {
            return 1
        }
        return 2
    }

    // MARK: - Data & Render

    private func render() {
        clearOpenNotice()
        let lockState = loadLockState()
        isAppLocked = lockState.isLocked(at: Date())
        if isAppLocked {
            cancelLockExpiryTimer()
            items = []
            listableItems = []
            snippets = []
            clipsReadable = false
            snippetsReadable = false
            snippetsLoaded = false
        } else {
            scheduleLockExpiryTimer(for: lockState)
            clipsReadable = reloadHistory()
            snippets = []
            snippetsReadable = false
            snippetsLoaded = false
            if selectedFilter == .snippets {
                snippetsReadable = reloadSnippets()
                snippetsLoaded = true
            }
            listableItems = KeyboardClipSearch.listableItems(from: items)
        }
        chipScrollView.isHidden = isAppLocked
        updateChipSelection()
        showSelectedGrid()
    }

    private func loadLockState() -> AppLockSharedState {
        guard let appGroup else { return .failClosedLocked }
        let defaults = UserDefaults(suiteName: AppGroupContainer.identifier)
        let fallbackEnabled = defaults?.bool(forKey: AppLockSharedState.enabledDefaultsKey) ?? true
        return AppLockSharedState.load(from: appGroup.appLockStateURL, fallbackEnabled: fallbackEnabled)
    }

    private func checkAppLocked() -> Bool {
        loadLockState().isLocked(at: Date())
    }

    private func startLockMonitoring() {
        if !isObservingDarwinLock {
            let center = CFNotificationCenterGetDarwinNotifyCenter()
            let observer = Unmanaged.passUnretained(self).toOpaque()
            CFNotificationCenterAddObserver(
                center,
                observer,
                { _, observer, _, _, _ in
                    guard let observer else { return }
                    let controller = Unmanaged<KeyboardViewController>.fromOpaque(observer).takeUnretainedValue()
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated { controller.render() }
                    }
                },
                AppLockSharedState.didChangeDarwinNotification as CFString,
                nil,
                .deliverImmediately
            )
            isObservingDarwinLock = true
        }
        guard lockObservers.isEmpty else { return }
        let center = NotificationCenter.default
        let names: [Notification.Name] = [
            UIApplication.protectedDataWillBecomeUnavailableNotification,
            .NSExtensionHostWillResignActive,
            .NSExtensionHostDidEnterBackground,
            .NSExtensionHostDidBecomeActive
        ]
        lockObservers = names.map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    if name == .NSExtensionHostDidBecomeActive {
                        self.render()
                    } else if self.checkAppLocked() {
                        self.clearSensitiveContentForLock()
                    }
                }
            }
        }
    }

    private func stopLockMonitoring() {
        cancelLockExpiryTimer()
        if isObservingDarwinLock {
            let center = CFNotificationCenterGetDarwinNotifyCenter()
            CFNotificationCenterRemoveEveryObserver(center, Unmanaged.passUnretained(self).toOpaque())
            isObservingDarwinLock = false
        }
        for token in lockObservers {
            NotificationCenter.default.removeObserver(token)
        }
        lockObservers.removeAll()
    }

    private func scheduleLockExpiryTimer(for state: AppLockSharedState) {
        cancelLockExpiryTimer()
        guard state.enabled, let expiresAt = state.unlockExpiresAt else { return }
        let interval = max(0, expiresAt.timeIntervalSinceNow)
        lockExpiryTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.clearSensitiveContentForLock()
            }
        }
    }

    private func cancelLockExpiryTimer() {
        lockExpiryTimer?.invalidate()
        lockExpiryTimer = nil
    }

    private func clearSensitiveContentForLock() {
        clearOpenNotice()
        items = []
        listableItems = []
        snippets = []
        clipsReadable = false
        snippetsReadable = false
        if checkAppLocked() {
            isAppLocked = true
            chipScrollView.isHidden = true
            showSelectedGrid()
        } else {
            gridStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        }
    }

    private func openYank(urlString: String, failureMessage: String = "Open Yank to continue.") {
        guard let url = URL(string: urlString) else {
            showOpenNotice(failureMessage)
            return
        }
        var responder: UIResponder? = self
        while let current = responder {
            if let application = current as? UIApplication {
                application.open(url, options: [:]) { [weak self] opened in
                    guard !opened else { return }
                    Task { @MainActor [weak self] in
                        self?.openYankViaExtensionContext(url, failureMessage: failureMessage)
                    }
                }
                return
            }
            responder = current.next
        }
        openYankViaExtensionContext(url, failureMessage: failureMessage)
    }

    private func openYankViaExtensionContext(_ url: URL, failureMessage: String) {
        guard let extensionContext else {
            showOpenNotice(failureMessage)
            return
        }
        extensionContext.open(url) { [weak self] opened in
            guard !opened else { return }
            Task { @MainActor [weak self] in
                self?.showOpenNotice(failureMessage)
            }
        }
    }

    private func showOpenNotice(_ message: String) {
        openNoticeWorkItem?.cancel()
        openNoticeLabel.text = message
        openNoticeLabel.isHidden = false
        UIAccessibility.post(notification: .announcement, argument: message)
        let workItem = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.clearOpenNotice()
            }
        }
        openNoticeWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + KeyboardMetrics.openNoticeDuration, execute: workItem)
    }

    private func clearOpenNotice() {
        openNoticeWorkItem?.cancel()
        openNoticeWorkItem = nil
        openNoticeLabel.text = nil
        openNoticeLabel.isHidden = true
    }

    private func updateChipSelection() {
        for entry in chipButtons {
            entry.button.isSelected = entry.filter == selectedFilter
        }
    }

    private func select(_ filter: KeyboardFilter) {
        guard filter != selectedFilter else { return }
        clearOpenNotice()
        selectedFilter = filter
        if filter == .snippets, !isAppLocked, !snippetsLoaded {
            snippetsReadable = reloadSnippets()
            snippetsLoaded = true
        }
        updateChipSelection()
        let count = showSelectedGrid()
        let noun = filter == .snippets ? "snippet" : "clip"
        UIAccessibility.post(notification: .announcement, argument: "\(count) \(count == 1 ? noun : noun + "s")")
    }

    @discardableResult
    private func showSelectedGrid() -> Int {
        teardownStatusCard()
        gridStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        gridScrollView.setContentOffset(.zero, animated: false)

        guard appGroup != nil else {
            presentStatusCard(.storageError)
            return 0
        }

        if isAppLocked {
            presentStatusCard(.locked)
            return 0
        }

        if selectedFilter == .snippets {
            guard !snippets.isEmpty else {
                presentStatusCard(snippetsReadable ? .noSnippets : .storageError)
                return 0
            }
            let tiles = snippets.map { snippetTile(for: $0) }
            addGrid(tiles)
            return tiles.count
        }

        let clips = filteredClips()
        guard !clips.isEmpty else {
            let mode: KeyboardStatusView.Mode = if !clipsReadable {
                .storageError
            } else {
                switch selectedFilter {
                case .all: .empty
                case .pinned: .noPinned
                case .bookmarked: .noBookmarked
                case .links: .noLinks
                case .snippets: .noSnippets
                }
            }
            presentStatusCard(mode)
            return 0
        }

        let tiles = clips.map { clipTile(for: $0) }
        addGrid(tiles)
        return tiles.count
    }

    private func filteredClips() -> [ClipboardItem] {
        switch selectedFilter {
        case .all:
            listableItems
        case .pinned:
            listableItems.filter(\.isPinned)
        case .bookmarked:
            listableItems.filter(\.isBookmarked)
        case .links:
            listableItems.filter { $0.kind.isLink }
        case .snippets:
            []
        }
    }

    private func addGrid(_ tiles: [UIView]) {
        let columns = preferredColumnCount()
        renderedColumnCount = columns
        if columns == 1 {
            for tile in tiles {
                gridStack.addArrangedSubview(tile)
            }
            return
        }
        var index = 0
        while index < tiles.count {
            let row = UIStackView()
            row.axis = .horizontal
            row.alignment = .fill
            row.distribution = .fillEqually
            row.spacing = KeyboardMetrics.gridSpacing
            row.addArrangedSubview(tiles[index])
            if index + 1 < tiles.count {
                row.addArrangedSubview(tiles[index + 1])
            } else {
                let placeholder = UIView()
                placeholder.isUserInteractionEnabled = false
                row.addArrangedSubview(placeholder)
            }
            gridStack.addArrangedSubview(row)
            index += 2
        }
    }

    private func reloadHistory() -> Bool {
        guard let appGroup else {
            items = []
            Self.log.error("App Group container is unavailable; keyboard history cannot be read.")
            return false
        }
        do {
            let inbox = appGroup.shareInbox
            let log = Self.log
            items = try KeyboardHistoryReader(
                projectionURL: appGroup.keyboardProjectionURL,
                previewsURL: inbox.previewsURL,
                inboxEntriesURL: inbox.entriesURL,
                reportSkippedPreviews: { count in
                    log.error("Skipped \(count, privacy: .public) unreadable shared-text previews.")
                }
            ).load()
            return true
        } catch {
            items = []
            Self.log.error("Failed to read keyboard history: \(error.localizedDescription)")
            return false
        }
    }

    private func reloadSnippets() -> Bool {
        guard let appGroup else { return false }
        do {
            snippets = try IOSLauncherLibraryReader.load(
                from: appGroup.launcherLibraryDirectory,
                maxBytes: IOSLauncherLibraryReader.keyboardMaxBytes
            )?.snippets ?? []
            return true
        } catch {
            snippets = []
            Self.log.error("Could not read keyboard snippets: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    private func presentStatusCard(_ mode: KeyboardStatusView.Mode) {
        let onOpen: (() -> Void)? = switch mode {
        case .locked: { [weak self] in self?.openYank(urlString: "yank://unlock") }
        case .noSnippets: { [weak self] in self?.openYank(urlString: "yank://snippet/new") }
        default: nil
        }
        let host = UIHostingController(rootView: KeyboardStatusView(mode: mode, onOpenYank: onOpen))
        host.view.backgroundColor = .clear
        addChild(host)
        gridStack.addArrangedSubview(host.view)
        host.didMove(toParent: self)
        statusHost = host
    }

    private func teardownStatusCard() {
        guard let host = statusHost else { return }
        host.willMove(toParent: nil)
        host.view.removeFromSuperview()
        host.removeFromParent()
        statusHost = nil
    }

    // MARK: - Tiles

    private func clipTile(for item: ClipboardItem) -> KeyboardClipTile {
        let tile = KeyboardClipTile(item: item) { [weak self] in
            self?.openYank(urlString: "yank://clip/\(item.id.uuidString)")
        }
        guard !item.holdsOnlyPreview else { return tile }
        tile.addAction(UIAction { [weak self, weak tile] _ in
            guard let self else { return }
            if self.checkAppLocked() {
                self.render()
                return
            }
            guard let text = item.textContent, !text.isEmpty else { return }
            self.textDocumentProxy.insertText(text)
            tile?.flashInserted()
        }, for: .touchUpInside)
        return tile
    }

    private func snippetTile(for snippet: LauncherSnippet) -> KeyboardClipTile {
        let tile = KeyboardClipTile(snippet: snippet)
        tile.addAction(UIAction { [weak self, weak tile] _ in
            guard let self else { return }
            if self.checkAppLocked() {
                self.render()
                return
            }
            let template = LauncherSnippetTemplate(snippet.text)
            let clipboard: String
            if template.usesClipboard {
                guard let text = self.latestInsertableText else {
                    self.showOpenNotice("The latest clip isn’t available as text.")
                    return
                }
                clipboard = text
            } else {
                clipboard = ""
            }
            let result = template.expand(clipboard: clipboard, now: .now, locale: .current, timeZone: .current)
            guard !result.text.isEmpty else { return }
            let document = self.textDocumentProxy
            document.insertText(result.text)
            if result.caretOffset > 0 {
                document.adjustTextPosition(byCharacterOffset: -result.caretOffset)
            }
            tile?.flashInserted()
        }, for: .touchUpInside)
        return tile
    }

    private var latestInsertableText: String? {
        guard let appGroup else { return nil }
        let url = appGroup.keyboardProjectionURL
        guard FileManager.default.fileExists(atPath: url.path) else { return items.first?.snippetClipboardText }
        do {
            return try KeyboardHistoryProjection.load(from: url).snippetClipboardText(newestPreview: items.first)
        } catch {
            Self.log.error("Failed to read the latest clip for a keyboard snippet.")
            return nil
        }
    }

    // MARK: - Bottom keys

    private func makeGlobeButton() -> KeyboardKeyButton {
        let button = KeyboardKeyButton(
            title: nil,
            symbol: "globe",
            minWidth: KeyboardMetrics.keyMinWidth
        )
        button.accessibilityLabel = "Next keyboard"
        button.addTarget(self, action: #selector(handleInputModeList(from:with:)), for: .allTouchEvents)
        button.onAccessibilityActivate = { [weak self] in self?.advanceToNextInputMode() }
        return button
    }

    private func makeDeleteButton() -> KeyboardKeyButton {
        let button = KeyboardKeyButton(
            title: nil,
            symbol: "delete.left",
            minWidth: KeyboardMetrics.keyMinWidth
        )
        button.accessibilityLabel = "Delete"
        button.onAccessibilityActivate = { [weak self] in
            self?.textDocumentProxy.deleteBackward()
        }
        button.addAction(UIAction { [weak self] _ in
            self?.textDocumentProxy.deleteBackward()
            self?.scheduleDeleteRepeat()
        }, for: .touchDown)
        button.addAction(UIAction { [weak self] _ in
            self?.stopDeleteRepeat()
        }, for: [.touchUpInside, .touchUpOutside, .touchCancel, .touchDragExit])
        return button
    }

    private func makeReturnButton() -> KeyboardKeyButton {
        let button = KeyboardKeyButton(
            title: "return",
            symbol: nil,
            minWidth: KeyboardMetrics.returnKeyMinWidth
        )
        button.accessibilityLabel = "Return"
        button.addAction(UIAction { [weak self] _ in
            self?.textDocumentProxy.insertText("\n")
        }, for: .touchUpInside)
        return button
    }

    private func scheduleDeleteRepeat() {
        stopDeleteRepeat()
        let delayItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.deleteRepeatTimer = Timer.scheduledTimer(
                withTimeInterval: KeyboardMetrics.deleteRepeatInterval,
                repeats: true
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.textDocumentProxy.deleteBackward()
                }
            }
        }
        deleteDelayWorkItem = delayItem
        DispatchQueue.main.asyncAfter(deadline: .now() + KeyboardMetrics.deleteRepeatDelay, execute: delayItem)
    }

    private func stopDeleteRepeat() {
        deleteDelayWorkItem?.cancel()
        deleteDelayWorkItem = nil
        deleteRepeatTimer?.invalidate()
        deleteRepeatTimer = nil
    }
}

// MARK: - Filter chip

private final class KeyboardChipButton: UIButton {
    private static let baseFontSize: CGFloat = 13

    init(title: String) {
        super.init(frame: .zero)
        var configuration = UIButton.Configuration.plain()
        configuration.title = title
        configuration.cornerStyle = .capsule
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 5, leading: 12, bottom: 5, trailing: 12)
        self.configuration = configuration
        configurationUpdateHandler = { button in
            var updated = button.configuration
            let selected = button.isSelected
            updated?.baseForegroundColor = selected ? KeyboardPalette.chipSelectedInk : .label
            updated?.background.backgroundColor = selected
                ? KeyboardPalette.chipSelectedBackground
                : KeyboardPalette.chipBackground
            updated?.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
                var outgoing = incoming
                let base = UIFont.systemFont(
                    ofSize: Self.baseFontSize,
                    weight: selected ? .semibold : .regular
                )
                outgoing.font = UIFontMetrics(forTextStyle: .footnote)
                    .scaledFont(for: base, compatibleWith: button.traitCollection)
                return outgoing
            }
            button.configuration = updated
        }
        titleLabel?.adjustsFontForContentSizeCategory = true
        heightAnchor.constraint(greaterThanOrEqualToConstant: KeyboardMetrics.chipHeight).isActive = true
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var accessibilityTraits: UIAccessibilityTraits {
        get {
            var traits = super.accessibilityTraits.union(.button)
            if isSelected { traits.insert(.selected) }
            return traits
        }
        set { super.accessibilityTraits = newValue }
    }
}

// MARK: - Clip tile

private final class KeyboardClipTile: UIControl {
    static let previewOnlyAnnouncement = "Too large to insert. Open Yank to copy it."

    private let titleLabel = UILabel()
    private let stack = UIStackView()

    convenience init(item: ClipboardItem, onOpen: @escaping () -> Void) {
        let kind = item.kind
        let text: String
        if case let .link(url) = kind {
            text = url.absoluteString
        } else {
            text = item.excerpt
        }
        self.init(
            text: text,
            isCode: kind.isCode,
            previewView: Self.makePreview(kind: kind, sourceApp: item.sourceApp),
            age: item.relativeAge,
            isPreviewOnly: item.holdsOnlyPreview,
            onOpen: item.holdsOnlyPreview ? onOpen : nil
        )
        if !item.holdsOnlyPreview {
            accessibilityLabel = item.accessibilityDescription(kindLabel: kind.label, excerpt: item.excerpt)
            accessibilityHint = "Inserts this clip"
        }
    }

    convenience init(snippet: LauncherSnippet) {
        let kind = ClipKind.classify(text: snippet.text)
        self.init(
            text: snippet.name,
            isCode: kind.isCode,
            previewView: Self.makeSymbolPreview(symbol: "text.quote"),
            age: nil,
            isPreviewOnly: false,
            onOpen: nil
        )
        accessibilityLabel = [snippet.name, snippet.keyword].compactMap { $0 }.joined(separator: ", ")
        accessibilityHint = "Inserts this snippet"
    }

    private init(text: String, isCode: Bool, previewView: UIView, age: String?, isPreviewOnly: Bool, onOpen: (() -> Void)?) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        backgroundColor = KeyboardPalette.tileBackground
        layer.cornerRadius = KeyboardMetrics.tileCornerRadius
        layer.shadowColor = KeyboardPalette.keyShadow.cgColor
        layer.shadowOpacity = 1
        layer.shadowRadius = 0.5
        layer.shadowOffset = CGSize(width: 0, height: 1)

        titleLabel.text = text
        titleLabel.numberOfLines = traitCollection.preferredContentSizeCategory.isAccessibilityCategory ? 3 : 2
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.textColor = isPreviewOnly ? .secondaryLabel : .label
        titleLabel.adjustsFontForContentSizeCategory = true
        let baseFont: UIFont = isCode
            ? .monospacedSystemFont(ofSize: 13, weight: .regular)
            : .systemFont(ofSize: 13, weight: .regular)
        titleLabel.font = UIFontMetrics(forTextStyle: .footnote).scaledFont(for: baseFont)
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        stack.axis = .horizontal
        stack.alignment = .center
        stack.spacing = 6
        stack.isUserInteractionEnabled = isPreviewOnly
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(previewView)
        var labels = [titleLabel]
        if let age {
            let ageLabel = UILabel()
            ageLabel.text = "Copied \(age)"
            ageLabel.font = .preferredFont(forTextStyle: .caption2)
            ageLabel.adjustsFontForContentSizeCategory = true
            ageLabel.textColor = .secondaryLabel
            ageLabel.numberOfLines = 1
            labels.append(ageLabel)
        }
        if isPreviewOnly {
            let caption = UILabel()
            caption.text = "Preview"
            caption.font = .preferredFont(forTextStyle: .caption2)
            caption.adjustsFontForContentSizeCategory = true
            caption.textColor = .secondaryLabel
            labels.append(caption)
            titleLabel.accessibilityLabel = "Preview. \(text). Copied \(age ?? "")"
        }
        let labelStack = UIStackView(arrangedSubviews: labels)
        labelStack.axis = .vertical
        labelStack.spacing = Space.xxs
        labelStack.isUserInteractionEnabled = false
        stack.addArrangedSubview(labelStack)
        if isPreviewOnly, let onOpen {
            let button = UIButton(type: .system)
            button.setTitle("Open Yank", for: .normal)
            button.titleLabel?.font = .preferredFont(forTextStyle: .caption1)
            button.titleLabel?.adjustsFontForContentSizeCategory = true
            button.addAction(UIAction { _ in onOpen() }, for: .touchUpInside)
            button.accessibilityHint = Self.previewOnlyAnnouncement
            button.setContentHuggingPriority(.required, for: .horizontal)
            stack.addArrangedSubview(button)
        }
        addSubview(stack)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(greaterThanOrEqualToConstant: KeyboardMetrics.tileMinHeight),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6)
        ])

        isAccessibilityElement = !isPreviewOnly
        if !isPreviewOnly { accessibilityTraits = .button }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func flashInserted() {
        if UIAccessibility.isReduceMotionEnabled {
            backgroundColor = KeyboardPalette.tileFlash
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak self] in
                self?.backgroundColor = KeyboardPalette.tileBackground
            }
            return
        }
        UIView.animate(withDuration: 0.08, delay: 0, options: [.allowUserInteraction, .beginFromCurrentState]) {
            self.backgroundColor = KeyboardPalette.tileFlash
        } completion: { _ in
            UIView.animate(withDuration: 0.20, delay: 0.02, options: [.allowUserInteraction, .beginFromCurrentState]) {
                self.backgroundColor = KeyboardPalette.tileBackground
            }
        }
    }

    override var isHighlighted: Bool {
        didSet {
            guard isHighlighted != oldValue else { return }
            if UIAccessibility.isReduceMotionEnabled {
                alpha = isHighlighted ? 0.85 : 1
                return
            }
            UIView.animate(withDuration: KeyboardMetrics.pressDuration, delay: 0,
                           options: [.allowUserInteraction, .beginFromCurrentState]) {
                self.transform = self.isHighlighted ? CGAffineTransform(scaleX: 0.97, y: 0.97) : .identity
                self.alpha = self.isHighlighted ? 0.90 : 1
            }
        }
    }

    private static func makePreview(kind: ClipKind, sourceApp: String?) -> UIView {
        switch kind {
        case let .color(color, _):
            let swatch = UIView()
            swatch.backgroundColor = UIColor(color)
            swatch.layer.cornerRadius = 4
            swatch.layer.borderWidth = 0.5
            swatch.layer.borderColor = UIColor.label.withAlphaComponent(0.15).cgColor
            swatch.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                swatch.widthAnchor.constraint(equalToConstant: 16),
                swatch.heightAnchor.constraint(equalToConstant: 16)
            ])
            return swatch
        case .link:
            return makeSymbolPreview(symbol: "globe")
        case .code:
            let label = UILabel()
            label.text = "$_"
            label.font = UIFontMetrics(forTextStyle: .caption1)
                .scaledFont(for: .monospacedSystemFont(ofSize: 12, weight: .regular))
            label.adjustsFontForContentSizeCategory = true
            label.textColor = .secondaryLabel
            label.textAlignment = .center
            label.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                label.widthAnchor.constraint(greaterThanOrEqualToConstant: 18)
            ])
            return label
        default:
            if let style = ClipSourceStyle.resolve(sourceApp: sourceApp) {
                return makeSourceBadge(style)
            }
            return makeSymbolPreview(symbol: kind.glyph)
        }
    }

    private static func makeSourceBadge(_ style: ClipSourceStyle) -> UIView {
        let container = UIView()
        container.backgroundColor = UIColor(style.background)
        container.layer.cornerRadius = 4.5
        container.translatesAutoresizingMaskIntoConstraints = false

        let icon = UIImageView(image: UIImage(systemName: style.symbol))
        icon.tintColor = UIColor(style.foreground)
        icon.contentMode = .scaleAspectFit
        icon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 10, weight: .semibold)
        icon.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(icon)

        NSLayoutConstraint.activate([
            container.widthAnchor.constraint(equalToConstant: 18),
            container.heightAnchor.constraint(equalToConstant: 18),
            icon.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            icon.centerYAnchor.constraint(equalTo: container.centerYAnchor)
        ])
        return container
    }

    private static func makeSymbolPreview(symbol: String) -> UIView {
        let imageView = UIImageView(image: UIImage(systemName: symbol))
        imageView.tintColor = .secondaryLabel
        imageView.contentMode = .scaleAspectFit
        imageView.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 14, weight: .regular)
        imageView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            imageView.widthAnchor.constraint(equalToConstant: 18),
            imageView.heightAnchor.constraint(equalToConstant: 18)
        ])
        return imageView
    }
}

// MARK: - Bottom key cap

private final class KeyboardKeyButton: UIButton {
    private static let baseFontSize: CGFloat = 15

    var onAccessibilityActivate: (() -> Void)?

    init(title: String?, symbol: String?, minWidth: CGFloat) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        var configuration = UIButton.Configuration.plain()
        configuration.title = title
        configuration.image = symbol.flatMap { UIImage(systemName: $0) }
        configuration.baseForegroundColor = .label
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 10, bottom: 6, trailing: 10)
        configuration.background.backgroundColor = KeyboardPalette.keyBackground
        configuration.background.cornerRadius = KeyboardMetrics.keyCornerRadius
        configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .body)
        self.configuration = configuration
        configurationUpdateHandler = { button in
            var updated = button.configuration
            updated?.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
                var outgoing = incoming
                outgoing.font = UIFontMetrics(forTextStyle: .subheadline)
                    .scaledFont(
                        for: .systemFont(ofSize: Self.baseFontSize, weight: .regular),
                        compatibleWith: button.traitCollection
                    )
                return outgoing
            }
            button.configuration = updated
        }
        titleLabel?.adjustsFontForContentSizeCategory = true

        layer.shadowColor = KeyboardPalette.keyShadow.cgColor
        layer.shadowOpacity = 1
        layer.shadowRadius = 0.5
        layer.shadowOffset = CGSize(width: 0, height: 1)

        NSLayoutConstraint.activate([
            widthAnchor.constraint(greaterThanOrEqualToConstant: minWidth),
            heightAnchor.constraint(greaterThanOrEqualToConstant: KeyboardMetrics.keyHeight)
        ])
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isHighlighted: Bool {
        didSet {
            guard isHighlighted != oldValue else { return }
            if UIAccessibility.isReduceMotionEnabled {
                alpha = isHighlighted ? 0.78 : 1
                return
            }
            UIView.animate(withDuration: KeyboardMetrics.pressDuration, delay: 0,
                           options: [.allowUserInteraction, .beginFromCurrentState]) {
                self.transform = self.isHighlighted ? CGAffineTransform(scaleX: 0.94, y: 0.94) : .identity
                self.alpha = self.isHighlighted ? 0.85 : 1
            }
        }
    }

    override func accessibilityActivate() -> Bool {
        guard let onAccessibilityActivate else { return super.accessibilityActivate() }
        onAccessibilityActivate()
        return true
    }
}
