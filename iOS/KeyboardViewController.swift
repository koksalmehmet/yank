// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import SwiftUI
import UIKit
import os

private enum KeyboardTab: Int, CaseIterable {
    case recent
    case saved

    var title: String {
        switch self {
        case .recent: "Recent"
        case .saved:  "Saved"
        }
    }
}

private enum KeyboardMetrics {
    static let typingHeight: CGFloat = 336
    static let listHeight: CGFloat = 370
    static let maxHeightScale: CGFloat = 1.35
    static let outerHorizontalInset: CGFloat = 8
    static let outerTopInset = Space.md
    static let outerBottomInset: CGFloat = 6
    static let rowMinHeight = ControlTarget.touch
    static let rowHorizontalInset = Space.xl
    static let keyMinWidth: CGFloat = 50
    static let returnKeyMinWidth: CGFloat = 88
    static let keySpacing: CGFloat = 6
    static let sectionSpacing = Space.md
    static let pressDuration: TimeInterval = 0.10
    static let deleteRepeatDelay: TimeInterval = 0.36
    static let deleteRepeatInterval: TimeInterval = 0.09
    static let openNoticeDuration: TimeInterval = 5.0
}

final class KeyboardViewController: UIInputViewController {
    private static let log = Logger(subsystem: "com.thepatientzero.yank", category: "keyboard")
    private let appGroup = AppGroupContainer.live()
    private var items: [ClipboardItem] = []
    private var listableItems: [ClipboardItem] = []
    private var library: LauncherLibrary?
    private var clipsReadable = false
    private var libraryReadable = false
    private var isAppLocked = false
    private var selectedTab: KeyboardTab = .recent
    private var isShowingList = false
    private let dictation = KeyboardDictationClient()
    private let typingLAN = IOSTypedTextLANBrowser()
    private var keyboardIsVisible = false
    private lazy var typingEngine = KeyboardTypingEngine { [unowned self] in self.textDocumentProxy }
    private var typingView: KeyboardTypingView?

    private let rootStack = UIStackView()
    private let identityBar = UIStackView()
    private let tabControl = UISegmentedControl(items: KeyboardTab.allCases.map(\.title))
    private let listContainer = UIView()
    private let listScrollView = UIScrollView()
    private let listStack = UIStackView()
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

    private lazy var globeButton: KeyboardKeyButton = makeGlobeButton()
    private lazy var letterKeysButton: KeyboardKeyButton = makeLetterKeysButton()
    private lazy var deleteButton: KeyboardKeyButton = makeDeleteButton()
    private lazy var returnButton: KeyboardKeyButton = makeReturnButton()

    isolated deinit {
        stopDeleteRepeat()
        clearOpenNotice()
        stopLockMonitoring()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .yankKeyboard
        configureLayout()
        configureTyping()
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (controller: KeyboardViewController, _) in
            controller.handleContentSizeChange()
        }
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (controller: KeyboardViewController, _) in
            controller.updateListShadow()
        }
        render()
    }

    private func updateListShadow() {
        listContainer.layer.shadowColor = UIColor.yankCardShadow.resolvedColor(with: traitCollection).cgColor
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        keyboardIsVisible = true
        AppGroupContainer.keyboardSeen = true
        dictation.reportFullAccess()
        dictation.resume()
        typingView?.fieldChanged()
        updateInputModeSwitchVisibility()
        startLockMonitoring()
        render()
    }

    override func textDidChange(_ textInput: (any UITextInput)?) {
        super.textDidChange(textInput)
        updateInputModeSwitchVisibility()
        typingView?.fieldChanged()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        keyboardIsVisible = false
        typingLAN.stop()
        typingView?.updateNearbyComputers([])
        dictation.pause()
        typingView?.stopDeleteRepeat()
        stopDeleteRepeat()
        clearOpenNotice()
        stopLockMonitoring()
        clearSensitiveContentForLock()
    }

    // MARK: - Layout

    private func configureLayout() {
        let constraint = view.heightAnchor.constraint(equalToConstant: KeyboardMetrics.typingHeight)
        constraint.priority = .defaultHigh
        constraint.isActive = true
        heightConstraint = constraint
        updateKeyboardHeight()

        rootStack.axis = .vertical
        rootStack.alignment = .fill
        rootStack.spacing = KeyboardMetrics.sectionSpacing
        rootStack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(rootStack)

        configureIdentityBar()
        listContainer.backgroundColor = .yankCard
        listContainer.layer.cornerRadius = Radius.card
        listContainer.layer.shadowOpacity = 1
        listContainer.layer.shadowRadius = 16
        listContainer.layer.shadowOffset = CGSize(width: 0, height: Space.lg)
        updateListShadow()
        listScrollView.layer.cornerRadius = Radius.card
        listScrollView.clipsToBounds = true

        listScrollView.showsVerticalScrollIndicator = true
        listScrollView.alwaysBounceVertical = false
        listScrollView.keyboardDismissMode = .none
        listScrollView.translatesAutoresizingMaskIntoConstraints = false
        if #available(iOS 26.0, *) {
            listScrollView.topEdgeEffect.isHidden = true
            listScrollView.bottomEdgeEffect.isHidden = true
        }
        listContainer.addSubview(listScrollView)

        listStack.axis = .vertical
        listStack.alignment = .fill
        listStack.spacing = 0
        listStack.translatesAutoresizingMaskIntoConstraints = false
        listScrollView.addSubview(listStack)

        bottomBar.axis = .horizontal
        bottomBar.alignment = .center
        bottomBar.spacing = KeyboardMetrics.keySpacing
        bottomBar.translatesAutoresizingMaskIntoConstraints = false

        let spacer = UIView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        spacer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        bottomBar.addArrangedSubview(globeButton)
        bottomBar.addArrangedSubview(letterKeysButton)
        bottomBar.addArrangedSubview(spacer)
        bottomBar.addArrangedSubview(deleteButton)
        bottomBar.addArrangedSubview(returnButton)
        updateInputModeSwitchVisibility()

        openNoticeLabel.font = UIFontMetrics(forTextStyle: .footnote)
            .scaledFont(for: YankTypeface.body.uiKit(TypeScale.caption))
        openNoticeLabel.adjustsFontForContentSizeCategory = true
        openNoticeLabel.textColor = .yankSecondary
        openNoticeLabel.textAlignment = .center
        openNoticeLabel.numberOfLines = 2
        openNoticeLabel.isHidden = true

        rootStack.addArrangedSubview(identityBar)
        rootStack.addArrangedSubview(listContainer)
        rootStack.addArrangedSubview(openNoticeLabel)
        rootStack.addArrangedSubview(bottomBar)

        NSLayoutConstraint.activate([
            rootStack.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: KeyboardMetrics.outerHorizontalInset),
            rootStack.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -KeyboardMetrics.outerHorizontalInset),
            rootStack.topAnchor.constraint(equalTo: view.topAnchor, constant: KeyboardMetrics.outerTopInset),
            rootStack.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -KeyboardMetrics.outerBottomInset),

            listScrollView.leadingAnchor.constraint(equalTo: listContainer.leadingAnchor),
            listScrollView.trailingAnchor.constraint(equalTo: listContainer.trailingAnchor),
            listScrollView.topAnchor.constraint(equalTo: listContainer.topAnchor),
            listScrollView.bottomAnchor.constraint(equalTo: listContainer.bottomAnchor),

            listStack.leadingAnchor.constraint(equalTo: listScrollView.contentLayoutGuide.leadingAnchor),
            listStack.trailingAnchor.constraint(equalTo: listScrollView.contentLayoutGuide.trailingAnchor),
            listStack.topAnchor.constraint(equalTo: listScrollView.contentLayoutGuide.topAnchor),
            listStack.bottomAnchor.constraint(equalTo: listScrollView.contentLayoutGuide.bottomAnchor),
            listStack.widthAnchor.constraint(equalTo: listScrollView.frameLayoutGuide.widthAnchor)
        ])
    }

    private func configureIdentityBar() {
        identityBar.applyYankKeyboardBar()
        identityBar.spacing = Space.md
        let barHeight = identityBar.heightAnchor.constraint(equalToConstant: IOSMetric.keyboardBarHeight)
        barHeight.priority = .defaultHigh
        barHeight.isActive = true

        let track = UIView()
        track.backgroundColor = .yankWhiteWash
        track.layer.cornerRadius = ControlTarget.touch / 2
        track.addSubview(tabControl)
        tabControl.translatesAutoresizingMaskIntoConstraints = false
        tabControl.selectedSegmentIndex = selectedTab.rawValue
        tabControl.applyYankStyle()
        tabControl.addAction(UIAction { [weak self] _ in self?.tabChanged() }, for: .valueChanged)
        tabControl.accessibilityLabel = "Show"

        let mic = UIButton(configuration: .yankMicrophone())
        mic.accessibilityLabel = "Dictate"
        mic.addAction(UIAction { [weak self] _ in
            self?.showTyping()
            self?.dictation.toggle()
        }, for: .touchUpInside)

        identityBar.addArrangedSubview(UIView.yankSmallTile())
        identityBar.addArrangedSubview(track)
        identityBar.addArrangedSubview(mic)
        NSLayoutConstraint.activate([
            track.heightAnchor.constraint(equalToConstant: ControlTarget.touch),
            tabControl.topAnchor.constraint(equalTo: track.topAnchor, constant: Space.xs),
            tabControl.bottomAnchor.constraint(equalTo: track.bottomAnchor, constant: -Space.xs),
            tabControl.leadingAnchor.constraint(equalTo: track.leadingAnchor, constant: Space.xs),
            tabControl.trailingAnchor.constraint(equalTo: track.trailingAnchor, constant: -Space.xs),
            mic.widthAnchor.constraint(equalToConstant: YankTile.smallSize),
            mic.heightAnchor.constraint(equalToConstant: YankTile.smallSize)
        ])
    }

    private func updateKeyboardHeight() {
        let base = isShowingList ? KeyboardMetrics.listHeight : KeyboardMetrics.typingHeight
        let scaled = min(
            UIFontMetrics.default.scaledValue(for: base, compatibleWith: traitCollection),
            base * KeyboardMetrics.maxHeightScale
        )
        heightConstraint?.constant = scaled
    }

    private func handleContentSizeChange() {
        updateKeyboardHeight()
        tabControl.applyYankStyle()
        globeButton.setNeedsUpdateConfiguration()
        letterKeysButton.setNeedsUpdateConfiguration()
        deleteButton.setNeedsUpdateConfiguration()
        returnButton.setNeedsUpdateConfiguration()
        showSelectedList()
    }

    private func updateInputModeSwitchVisibility() {
        globeButton.isHidden = !needsInputModeSwitchKey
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
            library = nil
            clipsReadable = false
            libraryReadable = false
        } else {
            scheduleLockExpiryTimer(for: lockState)
            clipsReadable = reloadHistory()
            libraryReadable = reloadLibrary()
            listableItems = KeyboardClipSearch.listableItems(from: items)
        }
        tabControl.selectedSegmentIndex = selectedTab.rawValue
        applyMode()
        showSelectedList()
    }

    // MARK: - Typing

    private func configureTyping() {
        let view = KeyboardTypingView(
            controller: self, engine: typingEngine,
            actions: KeyboardTypingView.Actions(
                showRecent: { [weak self] in self?.showList(.recent) },
                showSaved: { [weak self] in self?.showList(.saved) },
                toggleDictation: { [weak self] in self?.dictation.toggle() },
                stopDictation: { [weak self] in self?.dictation.stop() },
                chooseDestination: { [weak self] id in
                    self?.dictation.destinationID = id
                    self?.showDictationStatus()
                }
            )
        )
        typingView = view
        rootStack.insertArrangedSubview(view, at: 0)
        dictation.hasFullAccess = { [weak self] in self?.hasFullAccess ?? false }
        dictation.insert = { [weak self] text in
            self?.typingEngine.insertPhrase(text)
            self?.typingView?.reload()
        }
        dictation.openApp = { [weak self] url in self?.openYank(urlString: url.absoluteString) }
        dictation.onChange = { [weak self] _ in self?.showDictationStatus() }
        dictation.onLevel = { [weak self] level in self?.typingView?.showLevel(level) }
        applyMode()
    }

    private func showDictationStatus() {
        let destinations = dictation.destinations
        let chosen = dictation.destinationID
        typingView?.showDictation(
            dictation.status, destinations: destinations, destinationID: chosen,
            destinationName: destinations.first { $0.id == chosen }?.name
        )
    }

    private func showList(_ tab: KeyboardTab) {
        selectedTab = tab
        isShowingList = true
        tabControl.selectedSegmentIndex = tab.rawValue
        render()
    }

    private func showTyping() {
        isShowingList = false
        clearOpenNotice()
        applyMode()
        typingView?.fieldChanged()
    }

    private func applyMode() {
        if keyboardIsVisible, !isShowingList, !isAppLocked, hasFullAccess, !dictation.destinations.isEmpty {
            typingLAN.start { [weak self] sightings in
                do { try KeyboardDictationBridge().setLANSightings(sightings) }
                catch { Self.log.error("Could not share local-network typing destinations.") }
                guard let self else { return }
                let tags = Set(sightings.filter(\.isRecent).map(\.tag))
                let now = Date()
                let nearby = dictation.destinations.filter { $0.isNearby(sightedTags: tags, at: now) }
                typingView?.updateNearbyComputers(Set(nearby.map(\.id)))
            }
        } else {
            typingLAN.stop()
            typingView?.updateNearbyComputers([])
        }
        typingView?.isHidden = isShowingList
        identityBar.isHidden = !isShowingList || isAppLocked
        updateKeyboardHeight()
        listContainer.isHidden = !isShowingList
        bottomBar.isHidden = !isShowingList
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
        library = nil
        clipsReadable = false
        libraryReadable = false
        if checkAppLocked() {
            isAppLocked = true
            tabControl.isHidden = true
            showSelectedList()
        } else {
            listStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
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

    private func tabChanged() {
        guard let tab = KeyboardTab(rawValue: tabControl.selectedSegmentIndex), tab != selectedTab else { return }
        clearOpenNotice()
        selectedTab = tab
        let count = showSelectedList()
        UIAccessibility.post(notification: .announcement, argument: "\(count) \(count == 1 ? "item" : "items")")
    }

    @discardableResult
    private func showSelectedList() -> Int {
        teardownStatusCard()
        listStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        listScrollView.setContentOffset(.zero, animated: false)

        guard appGroup != nil else {
            presentStatusCard(.storageError)
            return 0
        }
        if isAppLocked {
            presentStatusCard(.locked)
            return 0
        }

        let rows: [KeyboardRow]
        switch selectedTab {
        case .recent:
            guard clipsReadable else {
                presentStatusCard(.storageError)
                return 0
            }
            rows = listableItems.map { clipRow(for: $0) }
            guard !rows.isEmpty else {
                presentStatusCard(.empty)
                return 0
            }
        case .saved:
            guard clipsReadable, libraryReadable else {
                presentStatusCard(.storageError)
                return 0
            }
            rows = (library?.savedItems ?? []).map { savedRow(for: $0) }
            guard !rows.isEmpty else {
                presentStatusCard(.noSaved)
                return 0
            }
        }
        for (index, row) in rows.enumerated() {
            listStack.addArrangedSubview(row)
            if index < rows.count - 1 { listStack.addArrangedSubview(KeyboardSeparator()) }
        }
        return rows.count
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

    private func reloadLibrary() -> Bool {
        guard let appGroup else { return false }
        do {
            library = try IOSLauncherLibraryReader.load(
                from: appGroup.launcherLibraryDirectory,
                maxBytes: IOSLauncherLibraryReader.keyboardMaxBytes
            )
            return true
        } catch {
            library = nil
            Self.log.error("Could not read keyboard saved items: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    private func presentStatusCard(_ mode: KeyboardStatusView.Mode) {
        let onOpen: (() -> Void)? = switch mode {
        case .locked: { [weak self] in self?.openYank(urlString: "yank://unlock") }
        case .noSaved: { [weak self] in self?.openYank(urlString: "yank://snippet/new") }
        default: nil
        }
        let host = UIHostingController(rootView: KeyboardStatusView(mode: mode, onOpenYank: onOpen))
        host.view.backgroundColor = .clear
        addChild(host)
        listStack.addArrangedSubview(host.view)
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

    // MARK: - Rows

    private func clipRow(for item: ClipboardItem) -> KeyboardRow {
        let kind = item.kind
        let title: String
        if case let .link(url) = kind {
            title = url.absoluteString
        } else {
            title = item.excerpt
        }
        let row = KeyboardRow(
            title: title,
            isCode: kind.isCode,
            meta: item.holdsOnlyPreview ? "Open Yank" : item.relativeAge,
            isDimmed: item.holdsOnlyPreview
        )
        if item.holdsOnlyPreview {
            row.accessibilityLabel = "Preview. \(title). \(Self.previewOnlyAnnouncement)"
            row.addAction(UIAction { [weak self] _ in
                self?.openYank(urlString: "yank://clip/\(item.id.uuidString)")
            }, for: .touchUpInside)
            return row
        }
        row.accessibilityLabel = item.accessibilityDescription(kindLabel: kind.label, excerpt: item.excerpt)
        row.accessibilityHint = "Inserts this clip"
        row.addAction(UIAction { [weak self, weak row] _ in
            guard let self else { return }
            if self.checkAppLocked() {
                self.render()
                return
            }
            guard let text = item.textContent, !text.isEmpty else { return }
            self.textDocumentProxy.insertText(text)
            row?.flashInserted()
        }, for: .touchUpInside)
        return row
    }

    private func savedRow(for item: SavedItem) -> KeyboardRow {
        switch item.kind {
        case .text:
            let row = KeyboardRow(
                title: item.name,
                isCode: ClipKind.classify(text: item.content).isCode,
                meta: item.keyword,
                isDimmed: false
            )
            row.accessibilityLabel = [item.name, item.keyword].compactMap { $0 }.joined(separator: ", ")
            row.accessibilityHint = "Inserts this saved text"
            row.addAction(UIAction { [weak self, weak row] _ in
                self?.insert(item.content, flashing: row)
            }, for: .touchUpInside)
            return row
        case .link:
            let row = KeyboardRow(title: item.name, isCode: false, meta: item.keyword, isDimmed: false)
            row.accessibilityLabel = [item.name, item.keyword].compactMap { $0 }.joined(separator: ", ")
            row.accessibilityHint = item.takesQuery ? "Needs a search term. Opens Yank." : "Inserts this link"
            row.addAction(UIAction { [weak self, weak row] _ in
                guard let self else { return }
                if self.checkAppLocked() {
                    self.render()
                    return
                }
                if item.takesQuery {
                    self.showOpenNotice("Add a search term in Yank to use this link.")
                } else {
                    self.textDocumentProxy.insertText(item.content)
                    row?.flashInserted()
                }
            }, for: .touchUpInside)
            return row
        }
    }

    private func insert(_ body: String, flashing row: KeyboardRow?) {
        if checkAppLocked() {
            render()
            return
        }
        let template = LauncherSnippetTemplate(body)
        let clipboard: String
        if template.usesClipboard {
            guard let text = latestInsertableText else {
                showOpenNotice("The latest clip isn’t available as text.")
                return
            }
            clipboard = text
        } else {
            clipboard = ""
        }
        let result = template.expand(clipboard: clipboard, now: .now, locale: .current, timeZone: .current)
        guard !result.text.isEmpty else { return }
        let document = textDocumentProxy
        document.insertText(result.text)
        if result.caretOffset > 0 {
            document.adjustTextPosition(byCharacterOffset: -result.caretOffset)
        }
        row?.flashInserted()
    }

    private static let previewOnlyAnnouncement = "Too large to insert. Open Yank to copy it."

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

    private func makeLetterKeysButton() -> KeyboardKeyButton {
        let button = KeyboardKeyButton(
            title: "ABC",
            symbol: nil,
            minWidth: KeyboardMetrics.keyMinWidth
        )
        button.accessibilityLabel = "Letter keys"
        button.addAction(UIAction { [weak self] _ in self?.showTyping() }, for: .touchUpInside)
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

// MARK: - List row

private final class KeyboardSeparator: UIView {
    init() {
        super.init(frame: .zero)
        backgroundColor = .yankDivider
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: Hairline.width).isActive = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// One line in the keyboard list: the text, and on the right the age, a keyword or "Open Yank".
private final class KeyboardRow: UIControl {
    private let titleLabel = UILabel()
    private let metaLabel = UILabel()

    init(title: String, isCode: Bool, meta: String?, isDimmed: Bool) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityLabel = title

        titleLabel.text = title
        titleLabel.numberOfLines = traitCollection.preferredContentSizeCategory.isAccessibilityCategory ? 3 : 1
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.textColor = isDimmed ? .yankSecondary : .yankText
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.font = isCode
            ? UIFontMetrics(forTextStyle: .body)
                .scaledFont(for: .monospacedSystemFont(ofSize: TypeScale.body, weight: .regular))
            : UIFontMetrics(forTextStyle: .body).scaledFont(for: YankTypeface.body.uiKit(TypeScale.body))
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        metaLabel.text = meta
        metaLabel.isHidden = meta == nil
        metaLabel.font = UIFontMetrics(forTextStyle: .footnote)
            .scaledFont(for: YankTypeface.body.uiKit(TypeScale.caption))
        metaLabel.adjustsFontForContentSizeCategory = true
        metaLabel.textColor = .yankSecondary
        metaLabel.numberOfLines = 1
        metaLabel.setContentHuggingPriority(.required, for: .horizontal)
        metaLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        let stack = UIStackView(arrangedSubviews: [titleLabel, metaLabel])
        stack.axis = .horizontal
        stack.alignment = .center
        stack.spacing = Space.lg
        stack.isUserInteractionEnabled = false
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(greaterThanOrEqualToConstant: KeyboardMetrics.rowMinHeight),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: KeyboardMetrics.rowHorizontalInset),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -KeyboardMetrics.rowHorizontalInset),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: Space.sm),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Space.sm)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func flashInserted() {
        if UIAccessibility.isReduceMotionEnabled {
            backgroundColor = UIColor(Color.yankTint)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak self] in
                self?.backgroundColor = nil
            }
            return
        }
        UIView.animate(withDuration: 0.08, delay: 0, options: [.allowUserInteraction, .beginFromCurrentState]) {
            self.backgroundColor = UIColor(Color.yankTint)
        } completion: { _ in
            UIView.animate(withDuration: 0.20, delay: 0.02, options: [.allowUserInteraction, .beginFromCurrentState]) {
                self.backgroundColor = nil
            }
        }
    }

    override var isHighlighted: Bool {
        didSet {
            guard isHighlighted != oldValue else { return }
            backgroundColor = isHighlighted ? UIColor(Color.yankSubtleFill) : nil
        }
    }
}

// MARK: - Bottom key cap

private final class KeyboardKeyButton: UIButton {
    var onAccessibilityActivate: (() -> Void)?

    init(title: String?, symbol: String?, minWidth: CGFloat) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        configuration = .yankKey(title: title, symbol: symbol, inset: Space.lg + Space.xxs)
        configurationUpdateHandler = { button in
            var updated = button.configuration
            updated?.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
                var outgoing = incoming
                outgoing.font = UIFontMetrics(forTextStyle: .subheadline)
                    .scaledFont(
                        for: YankTypeface.body.uiKit(TypeScale.body),
                        compatibleWith: button.traitCollection
                    )
                return outgoing
            }
            button.configuration = updated
        }
        titleLabel?.adjustsFontForContentSizeCategory = true

        applyYankKeyShadow()

        NSLayoutConstraint.activate([
            widthAnchor.constraint(greaterThanOrEqualToConstant: minWidth),
            heightAnchor.constraint(greaterThanOrEqualToConstant: ControlTarget.touch)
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
