// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
import Carbon.HIToolbox
import SwiftUI

@MainActor
final class ClipboardPanelController: NSWindowController, NSWindowDelegate {
    enum PasteStyle { case standard, plain, alternate }

    let model: ClipboardPanelModel
    let detail: ClipDetailModel
    let permission: AccessibilityPermission
    let appStatus: AppStatus
    let openSettings: () -> Void
    let startSequence: () -> Void
    let isSequenceActive: () -> Bool
    let statusAnchor: () -> NSRect?
    let hub: HubController
    var previousApp: NSRunningApplication?
    var work: Task<Void, Never>?
    var deleteCommit: Task<Void, Never>?
    let hud = YankActionHUD()

    private let eventMonitor = PanelEventMonitor()
    private var previewPanel: LauncherPanel?
    private var actionsPanel: LauncherPanel?
    private var actionsModel: ClipboardPanelActionsModel?
    private var rowRects: [ClipboardPanelRow.ID: CGRect] = [:]
    var resultsViewport = CGRect.zero
    private var activeSwipe: (id: UUID, gesture: ClipboardPanelSwipe, previous: ClipboardPanelSwipeReveal?, canDelete: Bool)?
    private var consumesSwipeMomentum = false
    private var anchor: NSPoint = .zero
    private var aboveCaret: CGFloat?
    private var screen: NSScreen?
    private var cycling = false
    private var cycleReleaseTask: Task<Void, Never>?
    private static let modifierPollInterval: Duration = .milliseconds(20)
    private static let previewOpeningDuration: TimeInterval = 0.18
    private static let previewOpeningDistance: CGFloat = 8
    private static let openingAnimationKey = "clipboardOpening"
    private var opening = false
    private var isPresented = false
    private var presentation = 0
    private var afterDismissal: (@MainActor () -> Void)?
    var controlHasFocus = false

    var store: ClipboardStore { model.store }
    var settings: SettingsManager { model.settings }
    private var ownedKeyWindow: NSWindow? {
        let panels: [NSWindow?] = [window, previewPanel, actionsPanel]
        for panel in panels {
            if let sheet = panel?.attachedSheet, sheet.isKeyWindow { return sheet }
            if let panel, panel.isKeyWindow { return panel }
        }
        return nil
    }

    private var shouldDismissOnOutsideClick: Bool {
        HistoryDismissalPolicy(keepsHistoryWindowOpen: model.tall && settings.keepHistoryWindowOpen)
            .shouldDismissOnOutsideClick
    }

    init(store: ClipboardStore, settings: SettingsManager, permission: AccessibilityPermission, appStatus: AppStatus,
         statusAnchor: @escaping () -> NSRect?, hub: HubController, openSettings: @escaping () -> Void,
         startSequence: @escaping () -> Void, isSequenceActive: @escaping () -> Bool) {
        model = ClipboardPanelModel(store: store, settings: settings)
        detail = ClipDetailModel(store: store)
        self.permission = permission
        self.appStatus = appStatus
        self.statusAnchor = statusAnchor
        self.hub = hub
        self.openSettings = openSettings
        self.startSequence = startSequence
        self.isSequenceActive = isSequenceActive
        let panel = LauncherPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                  accessibilityTitle: "Yank Clipboard")
        super.init(window: panel)
        panel.delegate = self
        panel.becomesKeyOnlyIfNeeded = false
        let host = NSHostingView(rootView: ClipboardPanelView(model: model, controller: self)
            .environment(\.keycapFeedback, eventMonitor.keycapFeedback))
        host.safeAreaRegions = []
        host.sizingOptions = []
        host.wantsLayer = true
        panel.contentView = host
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    isolated deinit {
        eventMonitor.stop()
        work?.cancel()
        cycleReleaseTask?.cancel()
        deleteCommit?.cancel()
        hud.dismiss()
        store.commitPendingDeleteIfNeeded()
    }

    func show(tall: Bool = false, statusItem: Bool = false, focus clipID: UUID? = nil,
              caret: ClipboardCaretSession? = nil, from app: NSRunningApplication? = nil) {
        guard let window else { return }
        AppLockController.shared.checkIdleExpiry()
        YankActionHUD.dismissActive()
        PasteController.cancelPendingPaste()
        let front = app ?? NSWorkspace.shared.frontmostApplication
        let target = front?.processIdentifier == NSRunningApplication.current.processIdentifier ? previousApp : front
        if isPresented { dismiss() }
        afterDismissal = nil
        previousApp = target
        opening = true
        isPresented = true
        presentation &+= 1
        let request = presentation
        let status = statusAnchor()
        let point = NSEvent.mouseLocation
        let pointer = FocusedInputFrameProvider.pointerFrame(at: point, screenFrames: NSScreen.screens.map(\.frame))
        let input = caret?.anchor ?? (statusItem || previousApp == nil ? nil : FocusedInputFrameProvider.caretFrame(preferredApp: previousApp))
        let topOfPanel: CGPoint
        let screenPoint: CGPoint
        if let input {
            topOfPanel = CGPoint(x: input.minX - ClipboardPanelLayout.caretLeadingOffset,
                                 y: input.minY - ClipboardPanelLayout.gap)
            screenPoint = CGPoint(x: input.midX, y: input.midY)
        } else if let status, statusItem || pointer == nil {
            topOfPanel = CGPoint(x: status.midX - ClipboardPanelLayout.width / 2,
                                 y: status.minY - ClipboardPanelLayout.gap)
            screenPoint = CGPoint(x: status.midX, y: status.midY)
        } else if pointer != nil {
            topOfPanel = CGPoint(x: point.x, y: point.y - ClipboardPanelLayout.gap)
            screenPoint = point
        } else {
            topOfPanel = CGPoint(x: NSScreen.main?.visibleFrame.midX ?? 0, y: NSScreen.main?.visibleFrame.maxY ?? 0)
            screenPoint = topOfPanel
        }
        screen = NSScreen.screens.first { $0.frame.contains(screenPoint) } ?? NSScreen.main
        anchor = topOfPanel
        aboveCaret = input.map { $0.maxY + ClipboardPanelLayout.gap }
        model.open(tall: tall, clipID: clipID, caret: caret)
        placePanels()
        if caret == nil { NSApp.activate() }
        window.ignoresMouseEvents = false
        window.alphaValue = 0
        window.makeKeyAndOrderFront(nil)
        animateOpen(window, duration: LauncherLayout.openingDuration) {
            YankPanelMotion.centeredScale(MotionScale.summon, in: $0)
        }
        eventMonitor.start(for: window, additionalEvents: .scrollWheel) { [weak self] event in
            self?.handle(event) == true
        } dismiss: { [weak self] in
            guard let self, !hud.contains(NSApp.currentEvent?.window),
                  !AppLockController.shared.isAuthenticating, shouldDismissOnOutsideClick else { return }
            dismiss()
        }
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, let window, window.isVisible, presentation == request else { return }
            if ownedKeyWindow == nil { window.makeKeyAndOrderFront(nil) }
            opening = false
            if AppLockController.shared.isLocked {
                self.requestUnlock()
            } else {
                AppLockController.shared.recordActivity()
            }
        }
    }

    override func close() {
        close(preservingAuthorizedPaste: false, afterHidden: nil)
    }

    func close(preservingAuthorizedPaste: Bool = false, afterHidden: (@MainActor () -> Void)?) {
        let target = NSApp.isActive ? previousApp : nil
        dismiss(preservingAuthorizedPaste: preservingAuthorizedPaste, onHidden: afterHidden)
        target?.activate()
    }

    func dismiss(preservingAuthorizedPaste: Bool = false, onHidden: (@MainActor () -> Void)? = nil) {
        guard isPresented else { return }
        isPresented = false
        eventMonitor.stop()
        presentation &+= 1
        let request = presentation
        opening = false
        controlHasFocus = false
        cycling = false
        cycleReleaseTask?.cancel()
        cycleReleaseTask = nil
        work?.cancel()
        work = nil
        dismissActions(restoreFocus: false)
        dismissPreview(restoreFocus: false)
        model.smartSearch.queryDidChange()
        model.caret = nil
        closeSwipe()
        consumesSwipeMomentum = false
        AppLockController.shared.lockIfImmediate(preservingAuthorizedPaste: preservingAuthorizedPaste)
        guard let window, window.isVisible else {
            previousApp = nil
            onHidden?()
            return
        }
        afterDismissal = onHidden
        window.ignoresMouseEvents = true
        _ = window.makeFirstResponder(nil)
        YankPanelMotion.fade(window, to: 0, duration: LauncherLayout.closingDuration) { [weak self, weak window] in
            guard let window else { return }
            guard let self, self.presentation == request else { return }
            self.finishDismissal(of: window)
        }
    }

    private func finishDismissal(of window: NSWindow) {
        window.orderOut(nil)
        window.contentView?.layer?.removeAnimation(forKey: Self.openingAnimationKey)
        window.ignoresMouseEvents = false
        previousApp = nil
        let completion = afterDismissal
        afterDismissal = nil
        completion?()
    }

    func windowDidResignKey(_ notification: Notification) {
        guard isPresented, !opening, !AppLockController.shared.isAuthenticating else { return }
        let request = presentation
        DispatchQueue.main.async { [weak self] in
            guard let self, window?.isVisible == true, presentation == request, ownedKeyWindow == nil,
                  !AppLockController.shared.isAuthenticating, shouldDismissOnOutsideClick else { return }
            dismiss()
        }
    }

    func requestUnlock() {
        let request = presentation
        Task { @MainActor [weak self] in
            let unlocked = await AppLockController.shared.unlock(reason: "unlock your clipboard history")
            guard let self, isPresented, presentation == request else { return }
            NSApp.activate()
            window?.makeKeyAndOrderFront(nil)
            if unlocked {
                placePanels()
                focusFilter()
            }
        }
    }

    func handleAppLockChanged(locked: Bool) {
        if locked {
            cycling = false
            cycleReleaseTask?.cancel()
            cycleReleaseTask = nil
            work?.cancel()
            work = nil
            dismissActions(restoreFocus: false)
            dismissPreview(restoreFocus: false)
            closeSwipe()
        }
    }

    func clipboardShortcut(canCycle: Bool) {
        guard isPresented else {
            show()
            return
        }
        guard !AppLockController.shared.isLocked else {
            close()
            return
        }
        if canCycle && actionsPanel == nil && !model.isEditing {
            model.move(1, wraps: true)
            beginCycling()
        } else {
            close()
        }
    }

    private func beginCycling() {
        guard !cycling else { return }
        cycling = true
        cycleReleaseTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: Self.modifierPollInterval)
                } catch is CancellationError {
                    return
                } catch {
                    Log.hotkey.error("Could not monitor clipboard shortcut modifiers: \(error.localizedDescription)")
                    self?.close()
                    return
                }
                guard let self else { return }
                guard NSEvent.modifierFlags.isSuperset(of: [.command, .shift]) else {
                    finishCycling()
                    return
                }
            }
        }
    }

    private func finishCycling() {
        guard cycling else { return }
        cycling = false
        cycleReleaseTask?.cancel()
        cycleReleaseTask = nil
        AppLockController.shared.checkIdleExpiry()
        guard !AppLockController.shared.isLocked else { return }
        pasteSelection()
    }

    func expand() {
        model.tall = true
        placePanels()
    }

    func resumeCapture() { settings.setCapturePaused(false) }

    func trackRow(_ id: ClipboardPanelRow.ID, rect: CGRect) {
        rowRects[id] = rect
        if model.focusedID == id { positionActions() }
    }

    func forgetRow(_ id: ClipboardPanelRow.ID) {
        rowRects[id] = nil
        if let reveal = model.swipeReveal, id == .clip(reveal.id) { closeSwipe() }
    }

    func visibleRowRect(_ id: ClipboardPanelRow.ID) -> CGRect? {
        guard let rect = rowRects[id] else { return nil }
        let visible = rect.intersection(resultsViewport)
        return visible.isEmpty ? nil : visible
    }

    @discardableResult
    func closeSwipe() -> Bool {
        let wasRevealed = model.swipeReveal != nil
        activeSwipe = nil
        model.swipeReveal = nil
        return wasRevealed
    }

    private func panelPoint(for event: NSEvent) -> CGPoint? {
        guard let window, event.window === window, let view = window.contentView else { return nil }
        let point = view.convert(event.locationInWindow, from: nil)
        return CGPoint(x: point.x, y: view.isFlipped ? point.y : view.bounds.height - point.y)
    }

    private func handleSwipe(_ event: NSEvent) -> Bool {
        guard isPresented, event.window === window else { return false }
        if !event.momentumPhase.isEmpty {
            let consumed = consumesSwipeMomentum
            if event.momentumPhase.contains(.ended) || event.momentumPhase.contains(.cancelled) {
                consumesSwipeMomentum = false
            }
            return consumed
        }
        guard event.hasPreciseScrollingDeltas, !model.grid, actionsPanel == nil, !model.isEditing else {
            closeSwipe()
            return false
        }
        if event.phase.contains(.began) {
            consumesSwipeMomentum = false
            guard let point = panelPoint(for: event), resultsViewport.contains(point),
                  let row = rowRects.first(where: { id, rect in
                      if case .clip = id { return rect.contains(point) }
                      return false
                  }), case let .clip(id) = row.key,
                  let item = model.clips.first(where: { $0.id == id }) else {
                closeSwipe()
                return false
            }
            if model.swipeReveal?.id != id { closeSwipe() }
            let previous = model.swipeReveal
            activeSwipe = (id, ClipboardPanelSwipe(initialOffset: previous?.offset ?? 0), previous, item.expiration == nil)
        }
        guard var swipe = activeSwipe else { return false }
        if event.phase.contains(.cancelled) {
            activeSwipe = nil
            model.swipeReveal = swipe.previous
            return swipe.gesture.isHorizontal
        }
        if event.phase.contains(.ended) {
            activeSwipe = nil
            guard swipe.gesture.isHorizontal else { return false }
            consumesSwipeMomentum = true
            switch swipe.gesture.end() {
            case .close:
                closeSwipe()
            case let .reveal(action):
                model.swipeReveal = .init(id: swipe.id, offset: action.revealOffset, isTracking: false)
            case let .commit(action):
                runSwipe(action, id: swipe.id)
            }
            return true
        }
        guard event.phase.contains(.began) || event.phase.contains(.changed) else { return false }
        let dx = event.isDirectionInvertedFromDevice ? event.scrollingDeltaX : -event.scrollingDeltaX
        swipe.gesture.advance(dx: dx, dy: event.scrollingDeltaY)
        if swipe.gesture.isVertical || (!swipe.canDelete && swipe.gesture.offset < 0) {
            closeSwipe()
            return false
        }
        activeSwipe = swipe
        if swipe.gesture.isHorizontal {
            model.swipeReveal = .init(id: swipe.id, offset: swipe.gesture.offset, isTracking: true)
        }
        return swipe.gesture.isHorizontal
    }

    func selectionChanged() {
        if actionsPanel != nil { dismissActions() }
        if let rewriteID = model.rewriteClipID, model.focusedID != .clip(rewriteID) {
            work?.cancel()
            work = nil
            model.rewriteClipID = nil
            model.rewriteResult = nil
            model.rewriteHiddenCount = 0
            model.rewriteMeter = nil
        }
        if model.focused == nil { dismissPreview() }
    }

    func showPreview() {
        guard !AppLockController.shared.isLocked, model.focused != nil, let window else { return }
        let isNew = previewPanel == nil
        if previewPanel == nil {
            let panel = LauncherPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                      accessibilityTitle: "Quick Look preview")
            panel.delegate = self
            let host = NSHostingView(rootView: ClipboardPanelPreview(model: model, controller: self, detail: detail)
                .environment(\.keycapFeedback, eventMonitor.keycapFeedback))
            host.safeAreaRegions = []
            host.sizingOptions = []
            host.wantsLayer = true
            panel.contentView = host
            previewPanel = panel
            panel.alphaValue = 0
            window.addChildWindow(panel, ordered: .above)
            panel.setContentSize(CGSize(width: ClipboardPanelLayout.previewWidth, height: host.fittingSize.height))
        }
        model.showsPreview = true
        placePanels()
        guard let previewPanel else { return }
        previewPanel.orderFront(nil)
        if isNew {
            animateOpen(previewPanel, duration: Self.previewOpeningDuration) { _ in
                CATransform3DMakeTranslation(-Self.previewOpeningDistance, 0, 0)
            }
        }
    }

    private func animateOpen(_ panel: NSWindow, duration: TimeInterval,
                             from transform: (CALayer) -> CATransform3D) {
        let reducesMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let duration = reducesMotion ? MotionDuration.instant : duration
        if !reducesMotion, let layer = panel.contentView?.layer {
            let appear = CABasicAnimation(keyPath: "transform")
            appear.fromValue = NSValue(caTransform3D: transform(layer))
            appear.toValue = NSValue(caTransform3D: CATransform3DIdentity)
            appear.duration = duration
            appear.timingFunction = CAMediaTimingFunction(name: .easeOut)
            layer.add(appear, forKey: Self.openingAnimationKey)
        }
        YankPanelMotion.fade(panel, to: 1, duration: duration)
    }

    func dismissPreview(restoreFocus: Bool = true) {
        guard let previewPanel else { return }
        let wasKey = previewPanel.isKeyWindow
        self.previewPanel = nil
        window?.removeChildWindow(previewPanel)
        previewPanel.orderOut(nil)
        previewPanel.delegate = nil
        model.showsPreview = false
        model.editor = nil
        model.editorClip = nil
        if case .working = model.rewriteResult {
            work?.cancel()
            work = nil
        }
        model.rewriteClipID = nil
        model.rewriteResult = nil
        model.rewriteHiddenCount = 0
        model.rewriteMeter = nil
        model.isEditingTag = false
        if restoreFocus && wasKey { focusFilter() }
    }

    func focusPreview() {
        showPreview()
        previewPanel?.makeKeyAndOrderFront(nil)
    }

    func focusFilter() {
        window?.makeKeyAndOrderFront(nil)
        model.focusRequest &+= 1
    }

    func resizePreview(to height: CGFloat) {
        guard let panel = previewPanel, let window else { return }
        let size = CGSize(width: ClipboardPanelLayout.previewWidth, height: max(1, height))
        let right = window.frame.maxX + ClipboardPanelLayout.gap
        let availableRight = (screen?.visibleFrame.maxX ?? .greatestFiniteMagnitude) - right
        let x = availableRight >= size.width ? right : window.frame.minX - ClipboardPanelLayout.gap - size.width
        let requested = CGRect(x: x, y: window.frame.maxY - size.height, width: size.width, height: size.height)
        panel.setFrame(constrain(requested), display: false)
    }

    private func placePanels() {
        guard let window else { return }
        let visibleHeight = screen?.visibleFrame.height ?? ClipboardPanelLayout.tallHeight
        let listHeight = ClipboardPanelLayout.fieldHeight + ClipboardPanelLayout.footerHeight
            + 2 * ClipboardPanelLayout.rowInset + CGFloat(max(1, model.rows.count)) * ClipboardPanelLayout.rowHeight
        let compact = model.grid ? ClipboardPanelLayout.compactHeight : min(ClipboardPanelLayout.compactHeight, listHeight)
        let targetHeight = AppLockController.shared.isLocked
            ? max(compact, ClipboardPanelLayout.lockedMinHeight)
            : (model.tall ? ClipboardPanelLayout.tallHeight : compact)
        let height = min(targetHeight, visibleHeight)
        model.paneHeight = height
        var x = anchor.x
        if previewPanel != nil, let visible = screen?.visibleFrame {
            let pairWidth = ClipboardPanelLayout.width + ClipboardPanelLayout.gap + ClipboardPanelLayout.previewWidth
            if visible.width >= pairWidth { x = min(x, visible.maxX - pairWidth) }
        }
        var y = anchor.y - height
        if let aboveCaret, let visible = screen?.visibleFrame, y < visible.minY,
           aboveCaret + height <= visible.maxY {
            y = aboveCaret
        }
        let frame = CGRect(x: x, y: y, width: ClipboardPanelLayout.width, height: height)
        window.setFrame(constrain(frame), display: false)
        if let previewPanel { resizePreview(to: previewPanel.frame.height) }
        positionActions()
    }

    private func constrain(_ frame: CGRect) -> CGRect {
        guard let visible = screen?.visibleFrame else { return frame }
        return CGRect(x: max(visible.minX, min(frame.minX, visible.maxX - frame.width)),
                      y: max(visible.minY, min(frame.minY, visible.maxY - frame.height)),
                      width: frame.width, height: frame.height)
    }

    func toggleActions() {
        closeSwipe()
        if actionsPanel != nil {
            dismissActions()
            return
        }
        guard !AppLockController.shared.isLocked, let window, let row = model.focused else { return }
        let actions = actions(for: row)
        guard !actions.isEmpty else { return }
        let model = ClipboardPanelActionsModel(actions: actions)
        let panel = LauncherPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                  accessibilityTitle: "Clipboard Actions")
        panel.delegate = self
        panel.becomesKeyOnlyIfNeeded = false
        let host = NSHostingView(rootView: ClipboardPanelActionsPopover(model: model) { [weak self] (action: ClipboardPanelAction) in
            self?.run(action)
        }.environment(\.keycapFeedback, eventMonitor.keycapFeedback))
        host.safeAreaRegions = []
        host.sizingOptions = []
        panel.contentView = host
        panel.setContentSize(.init(width: LauncherLayout.actionWidth, height: model.height))
        actionsPanel = panel
        actionsModel = model
        positionActions()
        window.addChildWindow(panel, ordered: .above)
        panel.makeKeyAndOrderFront(nil)
    }

    private func positionActions() {
        guard let window, let panel = actionsPanel else { return }
        let selectedAnchor = model.focusedID.flatMap(visibleRowRect)
        let rowBottom = selectedAnchor?.maxY ?? ClipboardPanelLayout.fieldHeight + ClipboardPanelLayout.rowHeight
        let y = window.frame.maxY - rowBottom - Space.xs - panel.frame.height
        let frame = CGRect(x: window.frame.maxX - panel.frame.width - Space.lg, y: y,
                           width: panel.frame.width, height: panel.frame.height)
        panel.setFrameOrigin(constrain(frame).origin)
    }

    private func dismissActions(restoreFocus: Bool = true) {
        guard let actionsPanel else { return }
        self.actionsPanel = nil
        actionsModel = nil
        window?.removeChildWindow(actionsPanel)
        actionsPanel.orderOut(nil)
        actionsPanel.delegate = nil
        if restoreFocus { focusFilter() }
    }

    private func run(_ action: ClipboardPanelAction) {
        dismissActions()
        action.run()
    }

    private func handle(_ event: NSEvent) -> Bool {
        if event.type == .scrollWheel { return handleSwipe(event) }
        let mods = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if event.type == .flagsChanged {
            if !mods.isSuperset(of: [.command, .shift]) { finishCycling() }
            return false
        }
        if event.type == .leftMouseDown || event.type == .rightMouseDown || event.type == .otherMouseDown {
            if let reveal = model.swipeReveal,
               panelPoint(for: event).map({ visibleRowRect(.clip(reveal.id))?.contains($0) == true }) != true {
                closeSwipe()
            }
            if let actionsPanel, event.window !== actionsPanel {
                dismissActions(restoreFocus: event.window === window)
            }
            return false
        }
        guard let keyWindow = ownedKeyWindow, keyWindow.sheetParent == nil, window?.attachedSheet == nil,
              WindowKeyEventScope.shouldHandle(monitoredWindow: event.window ?? keyWindow, keyWindow: keyWindow) else {
            return false
        }
        if AppLockController.shared.isLocked {
            guard event.type == .keyDown else { return false }
            if event.keyCode == kVK_Escape {
                close()
                return true
            }
            if (event.keyCode == kVK_Return || event.keyCode == kVK_ANSI_KeypadEnter), mods.isEmpty, !event.isARepeat {
                requestUnlock()
                return true
            }
            if mods == .command, event.charactersIgnoringModifiers?.lowercased() == "," {
                dismiss()
                openSettings()
                return true
            }
            return true
        }
        AppLockController.shared.recordActivity()
        if let actionsModel { return handleActions(event, model: actionsModel, modifiers: mods) }
        if event.keyCode == kVK_Escape {
            if closeSwipe() { return true }
            if model.showsPreview { dismissPreview() }
            else if !model.query.isEmpty {
                model.search("")
                focusFilter()
            } else { close() }
            return true
        }
        if model.editor != nil || model.isEditingTag { return false }
        let key = Int(event.keyCode)
        if keyWindow === window, controlHasFocus, mods.isEmpty,
           [kVK_Space, kVK_Return, kVK_ANSI_KeypadEnter, kVK_Tab].contains(key) { return false }
        switch key {
        case kVK_UpArrow, kVK_DownArrow:
            guard mods.isEmpty || mods == .shift else { return false }
            let delta = event.keyCode == kVK_UpArrow ? -1 : 1
            model.move(delta * (model.grid ? ClipboardPanelLayout.gridColumns : 1), extending: mods == .shift)
        case kVK_Return, kVK_ANSI_KeypadEnter:
            guard !event.isARepeat else { return true }
            switch mods {
            case .option: pasteSelection(style: .plain)
            case .shift: pasteSelection(style: .alternate)
            case .control:
                guard FoundationModelEnricher.isAvailable, !model.query.isEmpty else { return false }
                model.interpret()
            case .command: copySelection()
            case []: pasteSelection()
            default: return false
            }
        case kVK_RightArrow where mods.isEmpty:
            if model.grid && model.showsPreview { model.move(1) }
            else {
                guard filterCaretAtEnd(), model.focused != nil else { return false }
                showPreview()
            }
        case kVK_Space where mods.isEmpty:
            guard model.query.isEmpty || keyWindow === previewPanel else { return false }
            guard model.focused != nil else { return false }
            if model.showsPreview { dismissPreview() }
            else { showPreview() }
        case kVK_Tab where mods.isEmpty && keyWindow === window:
            let query = model.query
            guard let tag = TagSuggestions.completion(searchText: query, in: store.allTags), query != "#\(tag)" else {
                return false
            }
            model.search("#\(tag)")
        case kVK_LeftArrow where mods.isEmpty && model.showsPreview: dismissPreview()
        case kVK_LeftArrow where mods.isEmpty && model.grid && model.query.isEmpty: model.move(-1)
        case kVK_ANSI_2 where mods == [.option, .command]:
            model.showGrid(true)
            placePanels()
        case kVK_ANSI_1 where mods == [.option, .command]:
            model.showGrid(false)
            placePanels()
        default: return handleShortcut(event, keyWindow: keyWindow, modifiers: mods)
        }
        return true
    }

    private func filterCaretAtEnd() -> Bool {
        guard window?.isKeyWindow == true, let field = window?.firstResponder as? NSTextView, field.isFieldEditor else {
            return true
        }
        return field.selectedRange() == NSRange(location: (field.string as NSString).length, length: 0)
    }

    private func handleActions(_ event: NSEvent, model: ClipboardPanelActionsModel, modifiers: NSEvent.ModifierFlags) -> Bool {
        switch Int(event.keyCode) {
        case kVK_Escape: dismissActions()
        case kVK_ANSI_K where modifiers == .command:
            let item = self.model.focused?.clip
            dismissActions()
            if !event.isARepeat, let item, item.expiration != nil { keep(item) }
        case kVK_UpArrow where modifiers.isEmpty: model.move(-1)
        case kVK_DownArrow where modifiers.isEmpty: model.move(1)
        case kVK_Return, kVK_ANSI_KeypadEnter:
            if event.isARepeat { return true }
            switch modifiers {
            case []: if let action = model.selected { run(action) }
            case .option: dismissActions(); pasteSelection(style: .plain)
            case .shift: dismissActions(); pasteSelection(style: .alternate)
            default: return false
            }
        default:
            if modifiers == .command, let row = self.model.focused,
               let action = actions(for: row).first(where: { $0.matches(event, modifiers: modifiers) }) {
                if !event.isARepeat { run(action) }
                return true
            }
            return false
        }
        return true
    }

    private func handleShortcut(_ event: NSEvent, keyWindow: NSWindow, modifiers: NSEvent.ModifierFlags) -> Bool {
        guard modifiers == .command else { return false }
        let character = event.charactersIgnoringModifiers?.lowercased()
        if let row = model.focused, let action = actions(for: row).first(where: { $0.matches(event, modifiers: modifiers) }) {
            if character == "c", let text = keyWindow.firstResponder as? NSTextView, text.selectedRange().length > 0 {
                return false
            }
            if !event.isARepeat { action.run() }
            return true
        }
        if let character, let index = Int(character), index > 0, index <= 9 {
            let rows = model.numberedRows
            if !event.isARepeat, rows.indices.contains(index - 1) { paste(rows[index - 1], useSelection: false) }
            return true
        }
        switch character {
        case "k": if !event.isARepeat { toggleActions() }
        case "o": expand()
        case "f": focusFilter()
        case ",": dismiss(); openSettings()
        default: return false
        }
        return true
    }
}
