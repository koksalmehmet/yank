// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
import ApplicationServices
import Carbon.HIToolbox
import SwiftUI

enum LauncherLayout {
    static let width: CGFloat = 680
    static let topFraction: CGFloat = 0.22
    static let searchHeight: CGFloat = 52
    static let fieldType: CGFloat = 17
    static let resultsHeight: CGFloat = 430
    static let footerHeight: CGFloat = 36
    static let rowHeight: CGFloat = 32
    static let rowGap: CGFloat = 10
    static let rowRadius: CGFloat = 8
    static let iconSize: CGFloat = 18
    static let glyphSize: CGFloat = 16
    static let headingHeight: CGFloat = 26
    static let bannerHeight: CGFloat = 40
    static let noClipsHeight: CGFloat = 32
    static let emptyHeight: CGFloat = 106
    static let keycapHeight: CGFloat = 18
    static let selectionOpacity: Double = 0.24
    static let openingDuration: TimeInterval = 0.16
    static let transitionDuration: TimeInterval = 0.18
    static let closingDuration: TimeInterval = 0.12
    static let pressDuration: TimeInterval = 0.12
    static let pressScale: CGFloat = 0.98
    static let closingScale: CGFloat = 0.98
    static let staggeredRowCount = 8
    static let rowStagger: TimeInterval = 0.018
    static let resultsCoordinateSpace = "Launcher Results"
    static let numberedLimit = 9
    static let previewHeight: CGFloat = 152
    static let editorHeight: CGFloat = 420
    static let kindSymbolSize: CGFloat = 16
    static let editorFieldHeight: CGFloat = 32
    static let keywordFieldWidth: CGFloat = 160
    static let fullTextLineSpacing: CGFloat = 5
    static let queryTokenMaxWidth: CGFloat = 220
    static let selectionPillOpeningScale: CGFloat = 0.9
    static let actionWidth: CGFloat = 248
    static let actionHeight: CGFloat = 26
    static let actionRadius: CGFloat = 5
    static let actionFieldHeight: CGFloat = 32
    static let actionVisibleLimit = 10
    static let coordinateSpace = "Launcher"
    static let accessibilityTitle = "Yank Launcher"
}

struct LauncherRowPress: Equatable {
    let id: LauncherCommand.ID
    let request: Int
}

final class LauncherPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    init(contentRect: NSRect, styleMask: NSWindow.StyleMask, accessibilityTitle: String) {
        super.init(contentRect: contentRect, styleMask: styleMask, backing: .buffered, defer: false)
        title = accessibilityTitle
        setAccessibilityTitle(accessibilityTitle)
        level = .floating
        isFloatingPanel = true
        hidesOnDeactivate = false
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        isReleasedWhenClosed = false
        animationBehavior = .none
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    func installContent(_ view: NSView) {
        view.wantsLayer = true
        view.layer?.cornerRadius = Radius.launcherWindow
        view.layer?.masksToBounds = true
        contentView = view
    }
}

@MainActor
final class PanelEventMonitor {
    let keycapFeedback = KeycapFeedback()
    private static let mouseDown: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
    private var local: Any?
    private var global: Any?
    private var menuTracking: NSObjectProtocol?
    private var generation = 0

    isolated deinit { stop() }

    func start(
        for window: NSWindow,
        additionalEvents: NSEvent.EventTypeMask = [],
        handle: @escaping @MainActor (NSEvent) -> Bool,
        dismiss: @escaping @MainActor @Sendable () -> Void
    ) {
        stop()
        let request = generation
        let events = Self.mouseDown.union([.keyDown, .flagsChanged]).union(additionalEvents)
        local = NSEvent.addLocalMonitorForEvents(matching: events) {
            [weak self, weak window] event in
            guard let window, window.isVisible else { return event }
            switch event.type {
            case .leftMouseDown, .rightMouseDown, .otherMouseDown:
                if !Self.owns(event.window, root: window) {
                    dismiss()
                    return event
                }
            default: break
            }
            let handled = handle(event)
            let pressedShortcut = handled && event.type == .keyDown
            let changedModifiers = event.type == .flagsChanged && Self.owns(event.window ?? NSApp.keyWindow, root: window)
            if pressedShortcut || changedModifiers {
                self?.keycapFeedback.note(event)
            }
            return handled ? nil : event
        }
        global = NSEvent.addGlobalMonitorForEvents(matching: Self.mouseDown) { [weak self, weak window] _ in
            guard self?.generation == request, window?.isVisible == true else { return }
            dismiss()
        }
        if global == nil {
            Log.app.warning("Could not monitor mouse clicks outside a Yank panel.")
        }
        menuTracking = NotificationCenter.default.addObserver(
            forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil
        ) { [weak window] notification in
            let menuID = (notification.object as? NSMenu).map(ObjectIdentifier.init)
            MainActor.assumeIsolated {
                guard let window, window.isVisible else { return }
                if menuID != NSApp.mainMenu.map(ObjectIdentifier.init),
                   Self.owns(NSApp.currentEvent?.window, root: window) { return }
                dismiss()
            }
        }
    }

    func stop() {
        generation &+= 1
        if let local { NSEvent.removeMonitor(local) }
        if let global { NSEvent.removeMonitor(global) }
        if let menuTracking { NotificationCenter.default.removeObserver(menuTracking) }
        local = nil
        global = nil
        menuTracking = nil
        keycapFeedback.events.send(.modifiers([]))
    }

    private static func owns(_ candidate: NSWindow?, root: NSWindow) -> Bool {
        var window = candidate
        while let current = window {
            if current === root { return true }
            window = current.sheetParent ?? current.parent
        }
        return false
    }
}

struct LauncherSnippetRequest {
    static let notification = Notification.Name("yankLauncherSnippetRequested")

    let store: ClipboardStore
    let text: String
    let target: NSRunningApplication?
}

@MainActor
final class LauncherWindowController: NSWindowController, NSWindowDelegate {
    private let store: ClipboardStore
    private let model: LauncherModel
    private let hub: HubController
    private let eventMonitor = PanelEventMonitor()
    private static let appearanceAnimationKey = "launcherAppearance"
    private static let swipeDistance: CGFloat = 32
    private let hud = YankActionHUD()
    private let screenText = LauncherScreenText()
    private var actionsPanel: LauncherPanel?
    private var actionsItemID: LauncherCommand.ID?
    private var actionAnchor: CGRect?
    private var panelTop: CGFloat?
    private var activeScreen: NSScreen?
    private var resultsViewport = CGRect.zero
    private var doPlanFrame = CGRect.zero
    private var rowFrames: [LauncherCommand.ID: CGRect] = [:]
    private var resultsAtTop = true
    private var dismissalSwipe: CGFloat?
    private var isPresented = false
    private var actionTask: Task<Void, Never>?
    private var clipDeleteCommit: Task<Void, Never>?
    private var pressTask: Task<Void, Never>?
    private var toolRunTask: Task<Void, Never>?
    private var toolRunID: UUID?
    private var hidesForAction = false
    private var afterDismissal: (@MainActor () -> Void)?
    private var selectionShortcut = LauncherSelectionShortcut()
    private var presentation = 0
    private var previousApp: NSRunningApplication?
    private var note: FloatingNoteController?
    private var activeAgentApproval: PendingAgentApproval?
    private var queuedAgentApprovals: [PendingAgentApproval] = []

    private var ownedKeyWindow: NSWindow? {
        if actionsPanel?.isKeyWindow == true { return actionsPanel }
        if window?.isKeyWindow == true { return window }
        return nil
    }

    init(store: ClipboardStore, model: LauncherModel, hub: HubController) {
        self.store = store
        self.model = model
        self.hub = hub
        let panel = LauncherPanel(
            contentRect: NSRect(x: 0, y: 0, width: LauncherLayout.width, height: LauncherLayout.searchHeight),
            styleMask: [.borderless, .nonactivatingPanel],
            accessibilityTitle: LauncherLayout.accessibilityTitle
        )
        super.init(window: panel)
        panel.delegate = self
        panel.becomesKeyOnlyIfNeeded = false

        let host = NSHostingView(rootView: LauncherView(
            model: model,
            store: store,
            onRun: { [weak self] item, action in self?.runClicked(action, for: item) },
            onRunSelected: { [weak self] in self?.runSelectedAction() },
            onResize: { [weak self] height in self?.resize(to: height) },
            onResultsViewport: { [weak self] rect in self?.resultsViewport = rect },
            onResultsAtTop: { [weak self] atTop in self?.resultsAtTop = atTop },
            onSelectionChange: { [weak self] in self?.cancelPress() },
            onAnchor: { [weak self] rect in
                self?.actionAnchor = rect
                self?.positionActions()
            },
            onRowFrame: { [weak self] id, frame in self?.rowFrames[id] = frame },
            onActionsChange: { [weak self] in self?.updateActionsPanel() },
            onTranslated: { [weak self] in self?.showFeedback(.init(message: "Translated")) },
            onReplaceTone: { [weak self] in self?.replaceToneSelection() },
            onCopyTone: { [weak self] in self?.copyToneSelection() },
            onRunDoPlan: { [weak self] in self?.runDoPlan() },
            onCloseDoPlan: { [weak self] in self?.dismiss() },
            onMakeTool: { [weak self] in self?.makeToolFromPlan() },
            onResumeDoPlan: { [weak self] in self?.resumeDoPlan(skipping: false) },
            onSkipDoPlan: { [weak self] in self?.resumeDoPlan(skipping: true) },
            onCopyContext: { [weak self] in self?.copyContextPack() },
            onPasteContext: { [weak self] in self?.pasteContextPack() },
            onAskScreen: { [weak self] in self?.model.askAboutScreen() },
            onSendPrompt: { [weak self] in self?.model.sendFilledPrompt() },
            onDoPlanFrame: { [weak self] frame in self?.doPlanFrame = frame },
            searchEditor: { [weak self] in self?.window?.firstResponder as? NSTextView }
        ).environment(\.keycapFeedback, eventMonitor.keycapFeedback))
        host.safeAreaRegions = []
        host.sizingOptions = []
        host.wantsLayer = true
        panel.contentView = host

        NotificationCenter.default.addObserver(
            self, selector: #selector(saveSnippetRequested(_:)), name: LauncherSnippetRequest.notification, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(toolChanged(_:)), name: SettingsManager.toolDidChange, object: nil
        )
        model.onToolRunInvalidated = { [weak self] in
            self?.cancelToolRun()
        }
        model.start()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    isolated deinit {
        cancelPendingAgentApprovals()
        actionTask?.cancel()
        toolRunTask?.cancel()
        pressTask?.cancel()
        hud.dismiss()
        eventMonitor.stop()
        model.stop()
    }

    override func showWindow(_ sender: Any?) {
        showWindow(sender, targeting: NSWorkspace.shared.frontmostApplication)
    }

    func hideForColourSample() { dismiss() }

    func handleGlobalShortcut(at time: TimeInterval) {
        guard !isExecutingDoPlan else { return }
        switch selectionShortcut.press(at: time, isOpen: isPresented && !hidesForAction, isEmpty: model.canOpenSourceSelection) {
        case .open:
            showWindow(nil, targeting: NSWorkspace.shared.frontmostApplication, snippetText: nil)
        case .close:
            dismiss()
        case .showSelection:
            if !AXIsProcessTrusted() {
                dismiss()
                showFeedback(.init(message: "Allow Accessibility to use selected text", action: .init(
                    title: "Enable Accessibility", run: { [weak model] in model?.grantAccessibility() }
                )))
            } else if !model.beginSourceSelection() {
                dismiss()
                showFeedback(.init(message: "Select some text first"))
            }
        }
    }

    func showWindow(_ sender: Any?, targeting app: NSRunningApplication?) {
        selectionShortcut.reset()
        showWindow(sender, targeting: app, snippetText: nil)
    }

    @objc private func saveSnippetRequested(_ notification: Notification) {
        guard let request = notification.object as? LauncherSnippetRequest, request.store === store else { return }
        selectionShortcut.reset()
        showWindow(nil, targeting: request.target, snippetText: request.text)
    }

    @objc private func toolChanged(_ notification: Notification) {
        guard let id = notification.object as? YankTool.ID else { return }
        if id == .launcher, !model.isToolEnabled(.launcher) { dismiss() }
        if id == .note, !model.isToolEnabled(.note) { note?.close() }
        if (id == .launcher || id == .screenText), !model.isToolEnabled(id) { screenText.cancel() }
        if id == .colourPicker, !model.isToolEnabled(id), !isPresented { cancelAction() }
        model.toolChanged(id)
    }

    private func showWindow(_ sender: Any?, targeting app: NSRunningApplication?, snippetText: String?) {
        guard !isExecutingDoPlan, model.isToolEnabled(.launcher), let window,
              snippetText == nil || model.isToolEnabled(.snippets) else { return }
        AppLockController.shared.checkIdleExpiry()
        declineActiveAgentApprovalIfWaiting()
        let animatesOpen = !isPresented || !window.isVisible || hidesForAction
        screenText.cancel()
        afterDismissal = nil
        window.ignoresMouseEvents = false
        cancelAction()
        cancelPress()
        PasteController.cancelPendingPaste()
        if !isPresented, app?.processIdentifier != NSRunningApplication.current.processIdentifier {
            previousApp = app
        }
        YankActionHUD.dismissActive()
        closeActionsPanel(restoreFocus: false)
        actionAnchor = nil
        resultsViewport = .zero
        doPlanFrame = .zero
        resultsAtTop = true
        dismissalSwipe = nil
        presentation &+= 1
        isPresented = true
        model.prepareToOpen(targeting: previousApp)
        if let snippetText { model.newSnippetDraft(text: snippetText) }
        window.contentView?.needsLayout = true
        place(window)
        window.contentView?.layoutSubtreeIfNeeded()
        if animatesOpen, !window.isVisible { window.alphaValue = 0 }
        window.makeKeyAndOrderFront(sender)
        monitorEvents(in: window)
        if animatesOpen { animateAppearance(of: window, opening: true) }
    }

    func recordRegisteredShortcut(_ candidate: ShortcutCandidate) -> Bool {
        guard isPresented, window?.isKeyWindow == true, model.recordingKeyFor != nil else { return false }
        model.recordKey(candidate)
        return true
    }

    override func close() {
        cancelPendingAgentApprovals()
        note?.close()
        screenText.cancel()
        model.stopKeepAwake()
        hud.dismiss()
        dismiss()
    }

    func windowDidResignKey(_ notification: Notification) {
        guard isPresented, !hidesForAction, !AppLockController.shared.isAuthenticating else { return }
        #if DEBUG
        if DebugLauncherSimulation.opensAtLaunchAndStaysOpen { return }
        #endif
        let request = presentation
        Task { @MainActor [weak self] in
            await Task.yield()
            guard let self, isPresented, presentation == request, !hidesForAction,
                  !AppLockController.shared.isAuthenticating,
                  ownedKeyWindow == nil, window?.attachedSheet == nil,
                  model.translationRequest == nil else { return }
            dismiss()
        }
    }

    private func place(_ window: NSWindow) {
        let pointer = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(pointer) }) ?? NSScreen.main else { return }
        activeScreen = screen
        let visible = screen.visibleFrame
        let top = min(visible.maxY, screen.frame.maxY - screen.frame.height * LauncherLayout.topFraction)
        panelTop = top
        var width = LauncherLayout.width
        #if DEBUG
        if DebugLauncherSimulation.usesNarrowWidth { width = 375 }
        #endif
        width = min(width, visible.width)
        model.maxContentHeight = min(LauncherLayout.resultsHeight, max(LauncherLayout.rowHeight,
            top - visible.minY - LauncherLayout.searchHeight - LauncherLayout.footerHeight - Space.xl))
        let height = model.draft == nil ? LauncherLayout.searchHeight
            : min(model.maxContentHeight, LauncherLayout.editorHeight) + Hairline.width + LauncherLayout.footerHeight
        let frame = NSRect(x: (visible.midX - width / 2).rounded(), y: top - height, width: width, height: height)
        window.setFrame(frame, display: window.isVisible)
    }

    private func resize(to height: CGFloat) {
        guard isPresented, let window, let panelTop, let visible = activeScreen?.visibleFrame else { return }
        let fittedHeight = min(height, panelTop - visible.minY)
        let y = panelTop - fittedHeight
        guard abs(window.frame.height - fittedHeight) >= Hairline.width || window.frame.minY != y else { return }
        window.setFrame(NSRect(x: window.frame.minX, y: y, width: window.frame.width, height: fittedHeight),
                        display: window.isVisible)
        positionActions()
    }

    private func updateActionsPanel() {
        guard isPresented, let window, let item = model.selectedItem, model.selection.actionIndex != nil else {
            closeActionsPanel(restoreFocus: isPresented && !hidesForAction)
            return
        }
        if actionsPanel != nil, actionsItemID == item.id {
            positionActions()
            return
        }
        closeActionsPanel(restoreFocus: false)
        let panel = LauncherPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                  accessibilityTitle: "Actions")
        panel.delegate = self
        panel.becomesKeyOnlyIfNeeded = false
        let host = NSHostingView(rootView: LauncherActionsPopover(model: model, item: item) { [weak self] action in
            self?.runClicked(action, for: item)
        }.environment(\.keycapFeedback, eventMonitor.keycapFeedback))
        host.safeAreaRegions = []
        host.sizingOptions = [.intrinsicContentSize]
        panel.contentView = host
        panel.setContentSize(host.intrinsicContentSize)
        actionsPanel = panel
        actionsItemID = item.id
        positionActions()
        window.addChildWindow(panel, ordered: .above)
        panel.makeKeyAndOrderFront(nil)
    }

    private func positionActions() {
        guard let window, let panel = actionsPanel else { return }
        let height = panel.frame.height
        let rowBottom = actionAnchor?.maxY ?? (LauncherLayout.searchHeight + LauncherLayout.rowHeight)
        let top = window.frame.maxY - rowBottom - Space.xs
        let bottom = activeScreen?.visibleFrame.minY ?? 0
        let origin = CGPoint(x: window.frame.maxX - panel.frame.width - Space.lg,
                             y: max(bottom, top - height))
        panel.setFrameOrigin(origin)
    }

    private func selectWholeQuery(in window: NSWindow) -> Bool {
        guard let editor = window.firstResponder as? NSTextView, editor.isFieldEditor else { return false }
        let whole = NSRange(location: 0, length: editor.string.utf16.count)
        guard whole.length > 0, editor.selectedRange() != whole else { return false }
        editor.selectAll(nil)
        return true
    }

    private func closeActionsPanel(restoreFocus: Bool) {
        guard let panel = actionsPanel else { return }
        actionsPanel = nil
        actionsItemID = nil
        window?.removeChildWindow(panel)
        panel.orderOut(nil)
        panel.delegate = nil
        if restoreFocus { window?.makeKeyAndOrderFront(nil) }
    }

    private func dismiss(preservingAuthorizedPaste: Bool = false, onHidden: (@MainActor () -> Void)? = nil) {
        guard !isExecutingDoPlan else { return }
        declineActiveAgentApprovalIfWaiting()
        selectionShortcut.reset()
        cancelAction()
        guard isPresented, let window else {
            presentNextAgentApprovalIfNeeded()
            return
        }
        cancelPress()
        isPresented = false
        eventMonitor.stop()
        closeActionsPanel(restoreFocus: false)
        AppLockController.shared.lockIfImmediate(preservingAuthorizedPaste: preservingAuthorizedPaste)
        actionAnchor = nil
        panelTop = nil
        presentation &+= 1
        guard window.isVisible else {
            previousApp = nil
            model.didClose()
            onHidden?()
            presentNextAgentApprovalIfNeeded()
            return
        }
        let request = presentation
        afterDismissal = onHidden
        window.ignoresMouseEvents = true
        _ = window.makeFirstResponder(nil)
        animateAppearance(of: window, opening: false) { [weak self, weak window] in
            guard let self, let window, self.presentation == request, !self.isPresented else { return }
            self.finishDismissal(of: window)
        }
    }

    private func finishDismissal(of window: NSWindow) {
        window.orderOut(nil)
        window.contentView?.layer?.removeAnimation(forKey: Self.appearanceAnimationKey)
        window.ignoresMouseEvents = false
        previousApp = nil
        model.didClose()
        let completion = afterDismissal
        afterDismissal = nil
        completion?()
        presentNextAgentApprovalIfNeeded()
    }

    private func animateAppearance(of window: NSWindow, opening: Bool, completion: (@MainActor () -> Void)? = nil) {
        let reducesMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let duration = opening && !reducesMotion ? LauncherLayout.openingDuration : LauncherLayout.closingDuration
        if let layer = window.contentView?.layer {
            if reducesMotion {
                layer.removeAnimation(forKey: Self.appearanceAnimationKey)
            } else {
                let fallback = opening ? YankPanelMotion.centeredScale(MotionScale.summon, in: layer) : CATransform3DIdentity
                let start = layer.animation(forKey: Self.appearanceAnimationKey) == nil
                    ? fallback : layer.presentation()?.transform ?? fallback
                let end = opening ? CATransform3DIdentity : YankPanelMotion.centeredScale(LauncherLayout.closingScale, in: layer)
                let animation = CABasicAnimation(keyPath: "transform")
                animation.fromValue = NSValue(caTransform3D: start)
                animation.toValue = NSValue(caTransform3D: end)
                animation.duration = duration
                animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
                if !opening {
                    animation.fillMode = .forwards
                    animation.isRemovedOnCompletion = false
                }
                layer.add(animation, forKey: Self.appearanceAnimationKey)
            }
        }
        YankPanelMotion.fade(window, to: opening ? 1 : 0, duration: duration, completion: completion)
    }

    private func monitorEvents(in window: NSWindow) {
        eventMonitor.start(for: window, additionalEvents: .scrollWheel) { [weak self, weak window] event in
            guard let self, isPresented else { return false }
            switch event.type {
            case .scrollWheel:
                guard let window, event.window === window, actionsPanel == nil else { return false }
                return handleScroll(event, in: window)
            case .leftMouseDown, .rightMouseDown, .otherMouseDown:
                cancelPress()
                if let actionsPanel, event.window !== actionsPanel {
                    _ = model.closeActions()
                    updateActionsPanel()
                }
                return false
            default: break
            }
            guard let keyWindow = ownedKeyWindow,
                  WindowKeyEventScope.shouldHandle(monitoredWindow: event.window ?? keyWindow, keyWindow: keyWindow) else {
                return false
            }
            return handle(event, keyWindow: keyWindow)
        } dismiss: { [weak self] in
            guard let self, self.window?.attachedSheet == nil, model.translationRequest == nil,
                  !AppLockController.shared.isAuthenticating else { return }
            dismiss()
        }
    }

    private func handleScroll(_ event: NSEvent, in window: NSWindow) -> Bool {
        guard model.doPlan == nil, model.toneCard == nil, !model.agentCard else { return false }
        let endPhases: NSEvent.Phase = [.ended, .cancelled]
        if !event.phase.intersection(endPhases).isEmpty || !event.momentumPhase.intersection(endPhases).isEmpty {
            dismissalSwipe = nil
            model.isScrollingResults = false
            return false
        }
        let point = CGPoint(x: event.locationInWindow.x, y: window.frame.height - event.locationInWindow.y)
        let inResults = resultsViewport.contains(point)
        if inResults { model.noteResultsScroll(isContinuous: !event.phase.isEmpty || !event.momentumPhase.isEmpty) }
        guard event.hasPreciseScrollingDeltas, event.momentumPhase.isEmpty,
              event.phase.contains(.began) || event.phase.contains(.changed) else { return false }
        let canDismiss = inResults && resultsAtTop
        if event.phase.contains(.began) { dismissalSwipe = canDismiss ? 0 : nil }
        guard let distance = dismissalSwipe, canDismiss,
              event.scrollingDeltaY >= 0, event.scrollingDeltaY >= abs(event.scrollingDeltaX) else {
            dismissalSwipe = nil
            return false
        }
        let total = distance + event.scrollingDeltaY
        guard total >= Self.swipeDistance else {
            dismissalSwipe = total
            return false
        }
        dismissalSwipe = nil
        dismiss()
        return true
    }

    private func hideForAction(then perform: @escaping @MainActor () -> Void) {
        eventMonitor.stop()
        guard let window, window.isVisible else { perform(); return }
        let request = presentation
        window.ignoresMouseEvents = true
        animateAppearance(of: window, opening: false) { [weak self, weak window] in
            guard let self, let window, self.presentation == request, self.hidesForAction else { return }
            window.orderOut(nil)
            window.ignoresMouseEvents = false
            window.contentView?.layer?.removeAnimation(forKey: Self.appearanceAnimationKey)
            perform()
        }
    }

    private func restoreAfterAction() {
        guard let window else { return }
        window.alphaValue = 0
        window.makeKeyAndOrderFront(nil)
        monitorEvents(in: window)
        animateAppearance(of: window, opening: true)
    }

    private func handle(_ event: NSEvent, keyWindow: NSWindow) -> Bool {
        if event.type == .flagsChanged {
            cancelPress()
            model.cancelConfirmation()
            return false
        }
        guard event.type == .keyDown else { return false }
        let modifiers = event.modifierFlags.intersection([.shift, .control, .option, .command])
        let key = Int(event.keyCode)
        let isReturn = key == kVK_Return || key == kVK_ANSI_KeypadEnter
        if let plan = model.doPlan {
            if modifiers.isEmpty, key == kVK_Escape {
                if !isExecutingDoPlan {
                    if plan.isAgentApproval {
                        dismiss()
                    } else {
                        _ = model.dismissDoPlan()
                    }
                }
                return true
            }
            return false
        }
        if model.toneCard != nil {
            if modifiers.isEmpty, key == kVK_Escape {
                _ = model.dismissToneCard()
                return true
            }
            if modifiers.isEmpty, key == kVK_LeftArrow || key == kVK_RightArrow {
                model.stepTone(forward: key == kVK_RightArrow)
                return true
            }
            if modifiers.isEmpty, isReturn {
                if !event.isARepeat { replaceToneSelection() }
                return true
            }
            if modifiers == .command, isReturn {
                if !event.isARepeat { copyToneSelection() }
                return true
            }
            return false
        }
        if model.agentCard {
            if modifiers.isEmpty, key == kVK_Escape {
                model.dismissAgentCard()
                return true
            }
            return false
        }
        if pressTask != nil {
            if isReturn, modifiers.isEmpty { return true }
            cancelPress()
        }
        let canceled = !isReturn || !modifiers.isEmpty ? model.cancelConfirmation() : false
        if model.recordingKeyFor != nil { return false }
        if let editor = keyWindow.firstResponder as? NSTextView, editor.hasMarkedText() {
            model.cancelConfirmation()
            return false
        }
        let letter = event.charactersIgnoringModifiers?.lowercased()
        if modifiers.isEmpty, key == kVK_Escape {
            if model.closeActions() {
                updateActionsPanel()
            } else if !canceled, !model.cancelDraft(), !model.clearMarks(), !model.dismissReplyDrafts(), !model.dismissTranslationResult(),
                      !model.leaveSourceSelection(), !model.dismissForgetMemoryAppPicker(),
                      !selectWholeQuery(in: keyWindow), !model.dismissHistoryAsk(),
                      !model.dismissAIResult(),
                      !model.escapePanel() {
                dismiss()
            }
            return true
        }
        if modifiers == .command, letter == "z", model.canUndoDeletion {
            model.undoDelete()
            return true
        }
        if model.draft != nil {
            if modifiers == .command, isReturn {
                saveDraft()
            } else if key == kVK_Tab, modifiers.isEmpty || modifiers == .shift {
                model.moveEditorFocus(backward: modifiers == .shift)
            } else {
                return false
            }
            return true
        }
        if modifiers == .shift, key == kVK_UpArrow || key == kVK_DownArrow, model.extendMarks(down: key == kVK_DownArrow) {
            return true
        }
        if modifiers == .shift, isReturn, model.selection.actionIndex == nil,
           let item = model.selectedItem, case .clip = item.content {
            if !event.isARepeat { run(.paste, for: item, pasteAlternate: true) }
            return true
        }
        if modifiers.isEmpty {
            if isReturn {
                if !event.isARepeat { runSelectedAction(pressesRow: true) }
                return true
            }
            switch key {
            case kVK_Tab:
                guard model.selection.actionIndex == nil, let item = model.selectedItem else { return false }
                if case .doRequest = item.content {
                    if !event.isARepeat { model.useExplicitDoRequest() }
                    return true
                }
                if model.beginQuery(for: item) { return true }
                switch item.icon {
                case .file, .application: return model.togglePeek()
                default: return false
                }
            case kVK_Delete:
                guard queryCaretIsAtStart else { return false }
                if model.queryLink != nil { return model.leaveQuery() }
                return model.removePrefixPillIfEmpty()
            case kVK_UpArrow: model.moveSelection(down: false)
            case kVK_DownArrow: model.moveSelection(down: true)
            default: return false
            }
            return true
        }

        if !event.isARepeat, modifiers == .command, let number = letter.flatMap(Int.init),
           (1...LauncherLayout.numberedLimit).contains(number), model.selection.actionIndex == nil {
            let rows = model.numberedResults
            if rows.indices.contains(number - 1) {
                let item = rows[number - 1]
                run(item.command.defaultAction, for: item)
            }
            return true
        }
        if modifiers == .command {
            switch letter {
            case "k":
                model.openActions()
                updateActionsPanel()
                return true
            case "e": return runShortcut(.edit)
            case "n":
                _ = model.leaveQuery()
                model.newDraft()
                return true
            case "y": return model.togglePeek()
            case ",":
                dismiss()
                model.openSettings()
                showFeedback(.init(message: "Opened Settings"))
                return true
            default: break
            }
            if key == kVK_Delete { return runShortcut(.trashFile) || runShortcut(.delete) }
            if isReturn {
                if model.selectedItem?.canCopyWithReturn(inSelectionMode: model.isInSelectionMode) == true {
                    return runShortcut(.copy)
                }
                return runShortcut(LauncherAction.showInFinder.commandAction)
            }
            if letter == "c", model.selection.actionIndex != nil { return runShortcut(.copy) }
        }
        if modifiers == [.option, .command], letter == "c" {
            return runShortcut(LauncherAction.copyPath.commandAction)
        }
        if modifiers == [.shift, .command], letter == "p" {
            return runShortcut(.pinResult) || runShortcut(.unpinResult)
        }
        let candidate = ShortcutCandidate(keyCode: event.keyCode, modifiers: .init(
            shift: modifiers.contains(.shift), command: modifiers.contains(.command),
            option: modifiers.contains(.option), control: modifiers.contains(.control)
        ))
        if !event.isARepeat, let item = model.item(for: candidate) {
            run(item.command.defaultAction, for: item)
            return true
        }
        return false
    }

    private var queryCaretIsAtStart: Bool {
        guard let editor = window?.firstResponder as? NSTextView, editor.isFieldEditor else { return false }
        return editor.selectedRange() == NSRange(location: 0, length: 0)
    }

    private func runSelectedAction(pressesRow: Bool = false) {
        if model.draft != nil {
            saveDraft()
            return
        }
        if let item = model.selectedItem, !model.markedClipIDs.isEmpty {
            runManagedAction(.pasteClips(model.markedClips), action: .paste, for: item)
            return
        }
        if let item = model.selectedItem, case .doRequest = item.content {
            model.beginDoPlan()
            return
        }
        guard let item = model.selectedItem, let action = model.selectedAction,
              model.canRun(action, for: item) else { return }
        let perform: @MainActor (LauncherWindowController) -> Void = { controller in
            if controller.model.pendingConfirmation != nil {
                guard let confirmation = controller.model.confirmSelectedAction() else { return }
                controller.run(confirmation.action, for: item, confirmed: confirmation)
            } else {
                controller.run(action, for: item)
            }
        }
        let armsConfirmation = model.pendingConfirmation == nil && item.confirmation(for: action) != nil
        let opensQuery = model.queryLink == nil && item.takesQuery && action == .open
        guard pressesRow, !armsConfirmation, !opensQuery else { perform(self); return }
        Feedback.emit(.launcherConfirm)
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { perform(self); return }
        model.pressRow(item.id)
        pressTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(LauncherLayout.pressDuration))
                guard let self, !Task.isCancelled else { return }
                pressTask = nil
                perform(self)
            } catch is CancellationError {
                return
            } catch {
                Log.app.warning("Could not wait for launcher confirmation feedback.")
                guard let self else { return }
                pressTask = nil
                perform(self)
            }
        }
    }

    private func cancelPress() {
        pressTask?.cancel()
        pressTask = nil
    }

    private func runClicked(_ action: LauncherCommand.Action, for item: LauncherItem) {
        let modifiers = NSEvent.modifierFlags.intersection([.shift, .command])
        if model.canMark(item), modifiers == .command || modifiers == .shift {
            if modifiers == .command { model.toggleMark(item) } else { model.markRange(to: item) }
            return
        }
        model.clearMarks()
        let wasConfirming = model.pendingConfirmation?.commandID == item.id
        model.cancelConfirmation()
        if !wasConfirming { run(action, for: item) }
    }

    private func runShortcut(_ shortcut: LauncherCommand.Action) -> Bool {
        guard let item = model.selectedItem, model.selectedActions.contains(shortcut) else { return false }
        run(shortcut, for: item)
        return true
    }

    private func run(
        _ action: LauncherCommand.Action, for item: LauncherItem, confirmed: LauncherConfirmation.Target? = nil,
        pasteAlternate: Bool = false
    ) {
        if case let .lockedContent(kind) = item.content {
            let reason = kind == .history ? "unlock your history" : "unlock your clips"
            let request = presentation
            Task { @MainActor [weak self] in
                let unlocked = await AppLockController.shared.unlock(reason: reason)
                guard let self, isPresented, presentation == request else { return }
                window?.makeKeyAndOrderFront(nil)
                if unlocked {
                    model.handleAppLockChanged(locked: false)
                    if kind == .history { model.beginHistoryAsk() }
                }
            }
            return
        }
        if case .doRequest = item.content {
            model.beginDoPlan()
            return
        }
        if case .historyQuestion = item.content {
            if AppLockController.shared.isLocked {
                let request = presentation
                Task { @MainActor [weak self] in
                    let unlocked = await AppLockController.shared.unlock(reason: "unlock your history")
                    guard let self, isPresented, presentation == request else { return }
                    window?.makeKeyAndOrderFront(nil)
                    if unlocked { model.beginHistoryAsk() }
                }
            } else {
                AppLockController.shared.recordActivity()
                model.beginHistoryAsk()
            }
            return
        }
        if case let .forgetMemoryAppOption(app) = item.content {
            forgetMemoryApp(app)
            return
        }
        if item.id.provider == HistoryMemory.provider {
            if action.id == "forget" {
                forgetHistorySource(item)
                return
            }
            if case let .clip(clip) = item.content, action == .open {
                let id = clip.id
                dismiss()
                model.openHistoryClip(id)
                return
            }
            if case .memorySource = item.content, action == .translate {
                model.beginTranslation(for: item, typedText: nil)
                return
            }
        }
        if case let .historyAnswer(text) = item.content {
            guard !text.isEmpty, action == .copy || action == .paste else { return }
        }
        if item.id.provider == YankToolLibrary.provider || item.id.provider == YankToolLibrary.resultProvider {
            runYankTool(action, for: item)
            return
        }
        guard model.canRun(action, for: item) else { return }
        if action == .allowCalendarAccess || action == .addReminder {
            guard !hidesForAction else { return }
            cancelAction()
            runEventKitAction(action, for: item)
            return
        }
        cancelAction()
        if model.needsWritingAISetup, let name = writingAIName(action, for: item) {
            chooseWritingAI(for: name) { [weak self] in self?.run(action, for: item) }
            return
        }
        if case let .selectionCommand(command) = item.content {
            switch model.performSelectionCommand(command, item: item) {
            case let .open(url, id)?:
                dismiss()
                let opened = model.openQuicklink(url, id: id)
                showFeedback(.init(message: opened ? "Opened web search" : "Could not open web search"))
            case let .copy(text)?:
                runManagedAction(.copyResult(text), action: action, for: item)
            case let .fix(selection)?:
                runFixSelection(selection, for: item)
            case .showResult?: break
            case nil: showFeedback(.init(message: "Could not run \(command.title)"))
            }
            return
        }
        if model.handleAIAction(action, for: item) { return }
        if model.customize(action, for: item) { return }
        if item.id.provider == LauncherPromptList.provider, item.id.name != YankCommandID.newPrompt.rawValue {
            model.beginSavedPrompt(item.id.name)
            return
        }
        if runBuiltInTool(action, for: item) { return }
        if case let .setting(setting) = item.content {
            dismiss()
            showFeedback(model.runSetting(setting))
            return
        }
        if action == .trashFile, case let .file(url) = item.icon {
            trash(url, for: item)
            return
        }
        if confirmed == nil, model.armConfirmation(for: action, on: item) { return }
        if case let .note(argument) = item.content, action == item.command.defaultAction {
            do {
                let note = try self.note ?? FloatingNoteController(file: LauncherUsageFile())
                self.note = note
                dismiss()
                note.run(argument)
                showFeedback(.init(message: "Opened Note"))
            } catch {
                _ = model.closeActions()
                model.failedAction = (item.id, "Could not open the note")
                Log.app.warning("Could not load the floating note.")
            }
            return
        }
        if let confirmed, item.id.provider == LauncherSystemCommand.provider {
            runConfirmedSystemCommand(confirmed)
            return
        }
        switch action {
        case .edit: model.edit(item); return
        case .delete:
            if case let .clip(clip) = item.content {
                deleteClip(clip, titled: item.command.title)
            } else {
                model.delete(item)
            }
            return
        case .saveSnippet, .keepClipboard, .newSnippet: model.saveAsSnippet(item); return
        case .setAlias: model.setAlias(for: item); return
        case .enterInput: model.beginDeveloperInput(for: item); return
        case .cancelTimer: model.run(action, for: item, previousApp: previousApp); return
        case .openSource:
            if model.openSource(for: item) {
                dismiss()
                showFeedback(.init(message: "Opened source"))
            }
            return
        case .open:
            if model.queryLink != nil {
                guard let url = model.queryURL else { return }
                dismiss()
                let opened = model.openQuicklink(url, id: item.id)
                showFeedback(.init(message: opened ? "Opened \(item.command.title)" : "Could not open link"))
                return
            }
            if model.beginQuery(for: item) { return }
        default: break
        }
        if let managed = LauncherManagedAction(action, for: item) {
            runManagedAction(managed, action: action, for: item)
            return
        }
        let targetApp = previousApp
        let undo = copyUndo(for: action)
        let onCopied = copyFeedback(for: action, item: item)
        let pasteAuth: AppLockController.PasteAuthorization?
        if case .clip = item.content, action == .paste || action == .copy {
            guard let authorized = AppLockController.shared.authorizePaste() else { return }
            pasteAuth = authorized
        } else {
            pasteAuth = nil
        }
        let perform: @MainActor () -> Void = { [weak self] in
            guard let self else { return }
            let request = presentation
            model.run(action, for: item, previousApp: targetApp, pasteAlternate: pasteAlternate,
                      authorization: pasteAuth,
                      onPasteboardWrite: action == .paste ? onCopied : nil) { [weak self] succeeded in
                if succeeded, action != .paste { onCopied?() }
                guard let self, presentation == request else { return }
                if let feedback = feedback(for: action, item: item, succeeded: succeeded, undo: undo) {
                    showFeedback(feedback)
                }
            }
        }
        if action == .paste {
            dismiss(preservingAuthorizedPaste: pasteAuth != nil, onHidden: PasteController.pasteAfterClosing(perform))
        } else {
            dismiss(preservingAuthorizedPaste: pasteAuth != nil)
            perform()
        }
    }

    private func forgetHistorySource(_ item: LauncherItem) {
        guard let token = model.forgetHistorySource(item) else { return }
        hud.show(.init(message: "Forgotten from memory", undo: { [weak self] () -> Bool in
            self?.model.restoreForgottenHistorySource(token) ?? false
        }), on: window?.screen)
    }

    private func forgetMemoryApp(_ app: HistoryMemory.RememberedApp) {
        let screen = activeScreen
        let token = model.forgetMemoryApp(app)
        dismiss()
        guard let token else {
            hud.show(.init(message: "Could not forget memory"), on: screen)
            return
        }
        hud.show(.init(message: "Forgot memory from \(app.name)", undo: { [weak self] () -> Bool in
            self?.model.undoBulkMemoryForget(token) ?? false
        }), on: screen)
    }

    private func showBulkMemoryForget(message: String, token: HistoryMemoryLibrary.BulkUndoToken?, on screen: NSScreen?) {
        guard let token else {
            hud.show(.init(message: "Could not forget memory"), on: screen)
            return
        }
        hud.show(.init(message: message, undo: { [weak self] () -> Bool in
            self?.model.undoBulkMemoryForget(token) ?? false
        }), on: screen)
    }

    private func runBuiltInTool(_ action: LauncherCommand.Action, for item: LauncherItem) -> Bool {
        let colourFormat = LauncherPickedColour.Format.allCases.first { $0.action == action }
        if case let .clip(clip) = item.content {
            if action == .translate {
                model.beginTranslation(for: item, typedText: nil)
                return true
            }
            if let colourFormat, let colour = LauncherModel.pickedColour(in: clip) {
                let feedback = copyFeedback(for: .copy, item: item)
                dismiss()
                copyColour(colour, format: colourFormat, saveClip: false, screen: activeScreen, onCopied: feedback)
                return true
            }
        }
        guard case let .builtIn(command, input) = item.content, action == .run || colourFormat != nil else { return false }
        switch command {
        case .grabText:
            dismiss { [weak self] in
                guard let self, model.isToolEnabled(.launcher), model.isToolEnabled(.screenText) else { return }
                grabScreenText(for: item)
            }
        case .pickColour:
            dismiss { [weak self] in
                guard let self, model.isToolEnabled(.launcher), model.isToolEnabled(.colourPicker) else { return }
                pickColour(colourFormat, action: action, item: item)
            }
        case .translate:
            model.beginTranslation(for: item, typedText: input)
        case .awakeOneHour, .awakeThreeHours, .awakeIndefinitely, .allowSleep:
            dismiss()
            showFeedback(.init(message: model.runKeepAwake(command)))
        case .openShelf:
            dismiss { [weak self] in
                guard let self else { return }
                if hub.showShelf() {
                    model.recordBuiltInUse(item, action: .run)
                } else {
                    showFeedback(.init(message: "Shelf is empty"))
                }
            }
        case .fixWriting:
            guard AXIsProcessTrusted() else {
                dismiss()
                showFeedback(.init(message: "Allow Accessibility to fix selected text", action: .init(
                    title: "Enable Accessibility", run: { [weak model] in model?.grantAccessibility() }
                )))
                return true
            }
            guard let selection = model.selectionForWritingCommand() else {
                dismiss()
                showFeedback(.init(message: "Select some text first"))
                return true
            }
            runFixSelection(selection, for: item)
        case .changeTone:
            guard AXIsProcessTrusted() else {
                dismiss()
                showFeedback(.init(message: "Allow Accessibility to change tone", action: .init(
                    title: "Enable Accessibility", run: { [weak model] in model?.grantAccessibility() }
                )))
                return true
            }
            if !model.beginToneCard(for: item) {
                dismiss()
                showFeedback(.init(message: "Select some text first"))
            }
        case .draftReplies:
            model.beginDraftReplies(for: item)
        case .forgetMemoryApp:
            if !model.beginForgetMemoryAppPicker() {
                dismiss()
                showFeedback(.init(message: "Nothing in memory to forget"))
            }
        case .forgetMemoryToday:
            let screen = activeScreen
            let token = model.forgetMemoryToday()
            model.recordBuiltInUse(item, action: .run)
            dismiss()
            showBulkMemoryForget(message: "Forgot today’s memory", token: token, on: screen)
        case .forgetMemoryLastWeek:
            let screen = activeScreen
            let token = model.forgetMemoryLastWeek()
            model.recordBuiltInUse(item, action: .run)
            dismiss()
            showBulkMemoryForget(message: "Forgot last 7 days of memory", token: token, on: screen)
        case .forgetMemoryRange:
            model.recordBuiltInUse(item, action: .run)
            dismiss()
            model.openForgetMemoryRangeSettings()
        case .packContext:
            model.beginContextPack()
        case .askScreen:
            model.beginScreenAsk()
        case .newPrompt:
            model.beginNewPrompt()
        default:
            return false
        }
        return true
    }

    private func writingAIName(_ action: LauncherCommand.Action, for item: LauncherItem) -> String? {
        if case let .selectionCommand(command) = item.content {
            return command == .fix ? "Fix writing" : command == .changeTone ? "Change tone" : nil
        }
        guard action == .run, case let .builtIn(command, _) = item.content else { return nil }
        return command == .fixWriting ? "Fix writing" : command == .changeTone ? "Change tone" : nil
    }

    private func chooseWritingAI(for name: String, onReady: @escaping @MainActor () -> Void) {
        guard let window, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = "\(name) needs a model"
        let confirm = alert.addButton(withTitle: "Use \(LauncherAISettings.Provider.onDevice.title)")
        alert.addButton(withTitle: "Not now").keyEquivalent = "\u{1b}"
        let choice = WritingModelChoice(unavailable: MacLauncherAI.unavailableReason, confirm: confirm)
        alert.accessoryView = choice.view
        let request = presentation
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, isPresented, presentation == request else { return }
            guard response == .alertFirstButtonReturn else {
                window.makeKeyAndOrderFront(nil)
                return
            }
            model.setWritingAIProvider(choice.provider)
            if choice.provider == .onDevice || model.canUseWritingAIService {
                onReady()
            } else {
                dismiss()
                model.openAIServiceSettings()
            }
        }
    }

    private func saveDraft() {
        guard let draft = model.draft else { return }
        model.saveDraft()
        guard draft.kind == .text, model.draft == nil, model.canOfferInlineSnippets else { return }
        let keyword = draft.keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        let example = keyword.isEmpty ? ";keyword" : keyword.hasPrefix(";") ? keyword : ";" + keyword
        showFeedback(.init(message: "Type \(example) in any app to paste it.", action: .init(
            title: AXIsProcessTrusted() ? "Turn on" : "Allow",
            run: { [weak model] in model?.enableInlineSnippets() }
        )))
    }

    private func runFixSelection(_ selection: LauncherSourceSelection, for item: LauncherItem) {
        let targetApp = previousApp
        model.failedAction = nil
        startAction { model in
            await model.fixSelection(selection, itemID: item.id)
        } complete: { controller, result in
            switch result {
            case let .failure(error):
                controller.model.failedAction = (item.id, error.message)
            case let .success(outcome):
                guard outcome.fixCount > 0, outcome.text != selection.text else {
                    controller.dismiss()
                    controller.showFeedback(.init(message: WritingFixDiff.summary(count: 0)))
                    return
                }
                let fixedText = outcome.text
                let fixCount = outcome.fixCount
                let hiddenCount = outcome.hiddenCount
                let originalText = selection.text
                controller.dismiss { [weak controller] in
                    guard let controller else { return }
                    Task { @MainActor [weak controller] in
                        guard let controller else { return }
                        let replaced = await controller.model.replaceWritingSelection(
                            selection, with: fixedText, in: targetApp
                        )
                        guard replaced else {
                            controller.showFeedback(.init(message: "Could not replace selected text"))
                            return
                        }
                        let summary = hiddenCount > 0
                            ? WritingFixDiff.summary(count: fixCount) + " · \(hiddenCount) kept on this Mac"
                            : WritingFixDiff.summary(count: fixCount)
                        controller.showFeedback(.init(
                            message: summary,
                            asyncUndo: { [weak controller] in
                                guard let controller else { return false }
                                return await controller.model.restoreWritingSelection(
                                    original: originalText, replaced: fixedText, selection: selection, in: targetApp
                                )
                            },
                            countUp: .init(
                                prefix: "Fixed ",
                                target: fixCount,
                                singularSuffix: " thing",
                                pluralSuffix: " things"
                            )
                        ))
                    }
                }
            }
        }
    }

    private func replaceToneSelection() {
        guard let state = model.toneCard, let replacement = state.readyText else { return }
        let selection = state.selection
        let originalText = selection.text
        guard replacement != originalText else {
            dismiss()
            showFeedback(.init(message: "No changes needed"))
            return
        }
        let targetApp = previousApp
        model.rememberToneRewrite(replacement, selection: selection)
        model.recordBuiltInUse(YankCommandID.changeTone.command.launcherItem(), action: .run)
        dismiss { [weak self] in
            guard let self else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                let replaced = await self.model.replaceWritingSelection(selection, with: replacement, in: targetApp)
                guard replaced else {
                    self.showFeedback(.init(message: "Could not replace selected text"))
                    return
                }
                self.showFeedback(.init(
                    message: "Updated tone",
                    asyncUndo: { [weak self] in
                        guard let self else { return false }
                        return await self.model.restoreWritingSelection(
                            original: originalText, replaced: replacement, selection: selection, in: targetApp
                        )
                    }
                ))
            }
        }
    }

    private func copyToneSelection() {
        guard let state = model.toneCard, let text = state.readyText else { return }
        let undo = LauncherCopyUndo(pasteboard: .general)
        let copied = PasteController.copyTextToClipboard(text) != nil
        dismiss()
        if copied {
            model.rememberToneRewrite(text, selection: state.selection)
            model.recordBuiltInUse(YankCommandID.changeTone.command.launcherItem(), action: .copy)
            showFeedback(.init(message: "Copied", undo: undo?.afterCopy()))
        } else {
            showFeedback(.init(message: "Could not copy"))
        }
    }

    private func grabScreenText(for item: LauncherItem) {
        let pointer = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(pointer) } ?? NSScreen.main
        let grabbedApp = previousApp
        screenText.start { [weak self] outcome in
            guard let self else { return }
            switch outcome {
            case let .copied(text, rect):
                let sourceApp = grabbedApp?.localizedName ?? "Yank – Screen text"
                let clip = ClipboardItem.text(text, sourceApp: sourceApp)
                guard copyToolText(text, clip: clip, on: screen) else { return }
                model.rememberGrabbedText(
                    text, sourceApp: sourceApp, sourceBundleID: grabbedApp?.bundleIdentifier, id: clip.id
                )
                model.recordBuiltInUse(item, action: .run)
                var count = 0
                text.enumerateSubstrings(in: text.startIndex..<text.endIndex, options: [.byWords, .substringNotRequired]) {
                    _, _, _, _ in count += 1
                }
                hud.show(.init(message: "Copied \(count) \(count == 1 ? "word" : "words")"), on: screen)
                hub.showCopyFeedback(from: rect, on: screen) {
                    toolCopyLabel(item: item, text: text)
                }
            case .permissionNeeded:
                hud.show(.init(message: "Screen Recording permission needed", action: .init(
                    title: "Open System Settings", run: Self.openScreenRecordingSettings
                )), on: screen)
            case .noText:
                hud.show(.init(message: "No text found"), on: screen)
            case .failed:
                hud.show(.init(message: "Could not grab text"), on: screen)
            case .cancelled:
                break
            }
        }
    }

    private static func openScreenRecordingSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"),
              NSWorkspace.shared.open(url) else {
            Log.app.warning("Could not open Screen Recording settings.")
            return
        }
    }

    private func pickColour(_ format: LauncherPickedColour.Format?, action: LauncherCommand.Action, item: LauncherItem) {
        startAction { _ in await NSColorSampler().sample() } complete: { controller, sample in
            guard let sample else { return }
            let pointer = NSEvent.mouseLocation
            let screen = NSScreen.screens.first { $0.frame.contains(pointer) } ?? NSScreen.main
            guard let rgb = sample.usingColorSpace(.sRGB),
                  let colour = LauncherPickedColour(.init(
                    red: rgb.redComponent, green: rgb.greenComponent, blue: rgb.blueComponent, opacity: 1
                  )) else {
                Log.app.warning("Could not convert the sampled colour to sRGB.")
                controller.hud.show(.init(message: "Could not read colour"), on: screen)
                return
            }
            let source = CGRect(x: pointer.x, y: pointer.y, width: LauncherLayout.rowHeight,
                                height: LauncherLayout.rowHeight)
                .offsetBy(dx: -LauncherLayout.rowHeight / 2, dy: -LauncherLayout.rowHeight / 2)
            if controller.copyColour(colour, format: format, saveClip: true, screen: screen, onCopied: {
                controller.hub.showCopyFeedback(from: source, on: screen) {
                    controller.toolCopyLabel(item: item, text: colour.hex)
                }
            }) {
                controller.model.recordBuiltInUse(item, action: action)
            }
        }
    }

    @discardableResult
    private func copyColour(
        _ colour: LauncherPickedColour, format: LauncherPickedColour.Format?, saveClip: Bool,
        screen: NSScreen?, onCopied: (@MainActor () -> Void)?
    ) -> Bool {
        guard let text = colour.text(for: format) else {
            Log.app.warning("Could not format the sampled colour.")
            hud.show(.init(message: "Could not format colour"), on: screen)
            return false
        }
        let clip = saveClip ? ClipboardItem.text(colour.hex, sourceApp: "Yank – Colour picker") : nil
        guard copyToolText(text, clip: clip, on: screen) else { return false }
        let rgb = colour.swatch
        hud.show(.init(message: "Copied \(format == nil ? colour.hex : text)",
                       swatch: Color(.sRGB, red: rgb.red, green: rgb.green, blue: rgb.blue)), on: screen)
        onCopied?()
        return true
    }

    private func copyToolText(_ text: String, clip: ClipboardItem?, on screen: NSScreen?) -> Bool {
        guard PasteController.copyTextToClipboard(text) != nil else {
            Log.app.warning("Could not copy a built-in tool result to the pasteboard.")
            hud.show(.init(message: "Could not copy text"), on: screen)
            return false
        }
        if let clip, !store.add(clip) {
            Log.app.warning("Could not save a built-in tool result to clipboard history.")
            hud.show(.init(message: "Copied but could not save to history"), on: screen)
            return false
        }
        return true
    }

    private func toolCopyLabel(item: LauncherItem, text: String) -> some View {
        HStack(spacing: Space.md) {
            LauncherRowIcon(item: item, store: store)
                .frame(width: IconSize.launcherRow, height: IconSize.launcherRow)
            Text(text).font(.system(size: TypeScale.input)).lineLimit(1)
        }
    }

    func allowSleepFromMenu() {
        showSleepFeedback(model.runKeepAwake(.allowSleep))
    }

    func keepAwakeExpired() {
        showSleepFeedback("Sleep allowed")
    }

    private func showSleepFeedback(_ message: String) {
        let anchor = hub.statusItemAnchorFrame()
        let screen = anchor.flatMap { rect in NSScreen.screens.first { $0.frame.contains(rect.origin) } }
        hud.show(.init(message: message), on: screen)
    }

    private func runEventKitAction(_ action: LauncherCommand.Action, for item: LauncherItem) {
        model.failedAction = nil
        hidesForAction = true
        closeActionsPanel(restoreFocus: false)
        hideForAction { [weak self] in
            self?.startAction { model in
                await model.runEventKitAction(action, for: item)
            } complete: { controller, succeeded in
                if succeeded, action == .addReminder {
                    controller.dismiss()
                    controller.showFeedback(.init(message: "Added reminder"))
                    return
                }
                if !succeeded, controller.model.selectedItem?.id == item.id {
                    _ = controller.model.closeActions()
                    let message = action == .addReminder ? "Could not add reminder" : "Could not request Calendar access"
                    controller.model.failedAction = (item.id, message)
                }
                controller.restoreAfterAction()
            }
        }
    }

    private func runManagedAction(
        _ managed: LauncherManagedAction, action: LauncherCommand.Action, for item: LauncherItem
    ) {
        let targetApp = previousApp
        model.failedAction = nil
        hidesForAction = managed.hidesLauncher
        let undo = copyUndo(for: action)
        let onCopied: (@MainActor () -> Void)? = switch managed {
        case .transform, .pasteClips: copyFeedback(for: .paste, item: item)
        default: copyFeedback(for: action, item: item)
        }
        if managed.hidesLauncher { closeActionsPanel(restoreFocus: false) }
        let perform: @MainActor () -> Void = { [weak self] in
            self?.startAction { model in
                await model.runManagedAction(managed, action: action, for: item, previousApp: targetApp)
            } complete: { controller, failure in
                if let failure {
                    _ = controller.model.closeActions()
                    controller.model.failedAction = (item.id, failure.message(for: action))
                    if managed.hidesLauncher { controller.restoreAfterAction() }
                } else if managed.dismissesLauncher {
                    onCopied?()
                    controller.dismiss()
                    if let feedback = controller.feedback(for: action, item: item, succeeded: true, undo: undo) {
                        controller.showFeedback(feedback)
                    }
                } else {
                    _ = controller.model.closeActions()
                }
            }
        }
        if managed.hidesLauncher { hideForAction(then: perform) } else { perform() }
    }

    private func runConfirmedSystemCommand(_ confirmation: LauncherConfirmation.Target) {
        let title = model.selectedItem?.command.title ?? confirmation.action.title
        startAction { model in
            await model.runSystemCommand(
                confirmation.commandID, action: confirmation.action, confirmed: confirmation
            )
        } complete: { controller, succeeded in
            if succeeded {
                controller.dismiss()
                controller.showFeedback(.init(message: "Ran \(title)"))
            } else {
                controller.model.failedAction = (confirmation.commandID, "Could not run \(title)")
            }
        }
    }

    private func deleteClip(_ clip: ClipboardItem, titled title: String) {
        guard let pending = model.deleteClip(clip) else { return }
        let undoWindow = Duration.seconds(PendingDeletePolicy.undoWindowSeconds)
        clipDeleteCommit?.cancel()
        clipDeleteCommit = Task { [weak self, store] in
            do {
                try await Task.sleep(for: undoWindow)
            } catch is CancellationError {
                return
            } catch {
                Log.store.error("Could not wait to commit clip deletion: \(error.localizedDescription)")
            }
            guard store.pendingDeletion?.id == pending.id else { return }
            store.commitPendingDeleteIfNeeded()
            self?.clipDeleteCommit = nil
        }
        hud.show(.init(message: "Deleted “\(title)”", undo: { [weak self] in
            guard let self, store.pendingDeletion?.id == pending.id else { return false }
            clipDeleteCommit?.cancel()
            clipDeleteCommit = nil
            model.undoClipDelete()
            return true
        }), on: activeScreen, holdTime: undoWindow, preservesUndoOnWindowOpen: true)
    }

    private func showFeedback(_ feedback: YankActionHUD.Feedback) {
        hud.show(feedback, on: activeScreen)
    }

    private var isExecutingDoPlan: Bool {
        model.doPlanUndoing || (model.doPlan != nil && actionTask != nil)
    }

    private func makeToolFromPlan() {
        let prompt = model.doPlan?.request ?? ""
        _ = model.dismissDoPlan()
        dismiss()
        model.beginToolBuilder(prompt: prompt)
    }

    private func runYankTool(_ action: LauncherCommand.Action, for item: LauncherItem) {
        if item.id.provider == YankToolLibrary.resultProvider {
            if item.id.name == "status" { return }
            guard action == .copy else { return }
            let copied = model.copyToolResult(item.id)
            dismiss()
            showFeedback(.init(message: copied ? "Copied" : "Could not copy"))
            return
        }
        guard action == .run else { return }
        if item.id.name == "import" {
            let text = model.query
            guard toolRunTask == nil else { return }
            let runID = UUID()
            toolRunID = runID
            toolRunTask = Task { [weak self] in
                guard let self else { return }
                defer {
                    if self.toolRunID == runID {
                        self.toolRunTask = nil
                        self.toolRunID = nil
                    }
                }
                await model.importSharedTool(from: text)
            }
            return
        }
        if item.id.name == YankToolLibrary.makeCommand {
            dismiss()
            model.beginToolBuilder(prompt: "")
            return
        }
        guard toolRunTask == nil else { return }
        let runID = UUID()
        toolRunID = runID
        toolRunTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.toolRunID == runID {
                    self.toolRunTask = nil
                    self.toolRunID = nil
                }
            }
            let outcome = await model.runLauncherTool(item.id)
            guard !Task.isCancelled, model.isOpen else { return }
            switch outcome {
            case .shown:
                window?.makeKeyAndOrderFront(nil)
            case let .finished(message):
                dismiss()
                showFeedback(.init(message: message))
            case let .failed(message):
                if model.failedAction == nil { model.failedAction = (item.id, message) }
                window?.makeKeyAndOrderFront(nil)
            case .cancelled:
                window?.makeKeyAndOrderFront(nil)
            }
        }
    }

    private func resumeDoPlan(skipping: Bool) {
        guard actionTask == nil, let plan = model.doPlan, case .failed = plan.phase else { return }
        startAction { model in
            await model.resumeDoPlan(skipping: skipping)
        } complete: { controller, receipt in
            guard let receipt else { return }
            controller.finishDoPlanSuccess(receipt)
        }
    }

    private func copyContextPack() {
        guard let export = model.contextPackExport() else { return }
        let undo = LauncherCopyUndo(pasteboard: .general)
        let copied = PasteController.copyTextToClipboard(export.text) != nil
        dismiss()
        showFeedback(.init(message: copied ? "Copied" : "Could not copy", undo: copied ? undo?.afterCopy() : nil))
    }

    private func pasteContextPack() {
        guard let export = model.contextPackExport() else { return }
        let pasteAuth: AppLockController.PasteAuthorization?
        if export.containsClips {
            guard let authorized = AppLockController.shared.authorizePaste() else { return }
            pasteAuth = authorized
        } else {
            pasteAuth = nil
        }
        let targetApp = previousApp
        dismiss(preservingAuthorizedPaste: pasteAuth != nil) { [weak self] in
            guard let self, let targetApp else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let pasteAuth, !pasteAuth.isValid { return }
                let pasted = await PasteController.pasteTextResult(
                    export.text, pasteboard: .general, isAccessibilityTrusted: AXIsProcessTrusted(),
                    previousApp: targetApp, deferredWriteIntent: nil, requiresFrontmostTarget: true,
                    validateTarget: { pasteAuth?.isValid ?? true },
                    eventDispatcher: {
                        PasteController.simulatePaste(caretOffset: 0, targetPID: targetApp.processIdentifier)
                    }
                )
                if case .dispatched = pasted {
                    self.showFeedback(.init(message: "Pasted"))
                } else {
                    self.showFeedback(.init(message: "Could not paste"))
                }
            }
        }
    }

    private func runDoPlan() {
        guard actionTask == nil, let plan = model.doPlan, case .review = plan.phase else { return }
        if plan.isAgentApproval {
            runApprovedAgentPlan()
            return
        }
        startAction { model -> YankPlanReceipt? in
            guard let receipt = await model.runDoPlan() else { return nil }
            if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                do {
                    try await Task.sleep(for: .seconds(MotionDuration.quick))
                } catch is CancellationError {
                    return nil
                } catch {
                    Log.app.debug("Could not delay dismissal for the final plan tick.")
                }
            }
            return receipt
        } complete: { controller, receipt in
            guard let receipt else { return }
            controller.finishDoPlanSuccess(receipt)
        }
    }

    private func runApprovedAgentPlan() {
        guard let approval = activeAgentApproval else { return }
        approval.isExecuting = true
        approval.timeoutTask?.cancel()
        approval.timeoutTask = nil
        startAction { model -> (receipt: YankPlanReceipt?, output: YankActionOutput?, error: String?) in
            let outcome = await model.runAgentDoPlan()
            if outcome.receipt != nil, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                do {
                    try await Task.sleep(for: .seconds(MotionDuration.quick))
                } catch is CancellationError {
                    return outcome
                } catch {
                    Log.mcp.debug("Could not delay dismissal for the final agent plan tick.")
                }
            }
            return outcome
        } complete: { controller, outcome in
            if controller.activeAgentApproval === approval {
                controller.activeAgentApproval = nil
            }
            if let receipt = outcome.receipt, let output = outcome.output {
                approval.resolve(.approved(output))
                controller.finishDoPlanSuccess(receipt)
            } else {
                approval.resolve(.failed(outcome.error ?? "Action failed."))
            }
        }
    }

    private func finishDoPlanSuccess(_ receipt: YankPlanReceipt) {
        let frame = doPlanFrame
        let source = CGRect(x: frame.minX + Space.xl, y: frame.minY,
                            width: max(0, frame.width - 2 * Space.xl), height: LauncherLayout.rowHeight)
        let copyFlight = receipt.copiedText ? hub.prepareCopyFeedback(
            from: window, row: frame.isEmpty ? nil : source
        ) {
            Label("Copied text", systemImage: "doc.on.doc")
                .font(.system(size: TypeScale.input))
        } : nil
        let stepLabel = receipt.count == 1 ? "step" : "steps"
        dismiss { [weak self] in
            copyFlight?()
            self?.showDoPlanFeedback("Done · \(receipt.count) \(stepLabel)", undo: receipt.undo)
        }
    }

    func requestAgentApproval(
        agentID: UUID,
        agentName: String,
        step: YankPlanStep,
        timeoutSeconds: Int
    ) async -> MCPActionApprovalResult {
        guard model.isToolEnabled(.launcher) else {
            return .failed("Launcher is turned off in Yank Settings.")
        }
        let approvalID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let approval = PendingAgentApproval(
                    id: approvalID,
                    agentID: agentID,
                    agentName: agentName,
                    step: step,
                    continuation: continuation
                )
                if Task.isCancelled {
                    approval.resolve(.declined)
                    return
                }
                approval.timeoutTask = Task { @MainActor [weak self, weak approval] in
                    do {
                        try await Task.sleep(for: .seconds(timeoutSeconds))
                    } catch {
                        return
                    }
                    guard let self, let approval else { return }
                    self.handleAgentApprovalTimeout(approval)
                }
                if activeAgentApproval == nil, !isExecutingDoPlan, model.doPlan == nil {
                    activeAgentApproval = approval
                    presentAgentApproval(approval)
                } else {
                    queuedAgentApprovals.append(approval)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelAgentApproval(id: approvalID)
            }
        }
    }

    private func cancelAgentApproval(id: UUID) {
        if let approval = activeAgentApproval, approval.id == id {
            guard !approval.isExecuting else { return }
            activeAgentApproval = nil
            approval.resolve(.declined)
            if model.doPlan?.isAgentApproval == true {
                dismiss()
            } else {
                presentNextAgentApprovalIfNeeded()
            }
            return
        }
        if let index = queuedAgentApprovals.firstIndex(where: { $0.id == id }) {
            let approval = queuedAgentApprovals.remove(at: index)
            approval.resolve(.declined)
        }
    }

    func cancelPendingAgentApprovals(for agentID: UUID) {
        var remaining: [PendingAgentApproval] = []
        var declined: [PendingAgentApproval] = []
        for approval in queuedAgentApprovals {
            if approval.agentID == agentID {
                declined.append(approval)
            } else {
                remaining.append(approval)
            }
        }
        queuedAgentApprovals = remaining
        for approval in declined {
            approval.resolve(.declined)
        }
        if let approval = activeAgentApproval, approval.agentID == agentID, !approval.isExecuting {
            activeAgentApproval = nil
            approval.resolve(.declined)
            if model.doPlan?.isAgentApproval == true {
                dismiss()
            } else {
                presentNextAgentApprovalIfNeeded()
            }
        }
    }

    func cancelPendingAgentApprovals() {
        declineActiveAgentApprovalIfWaiting()
        let queued = queuedAgentApprovals
        queuedAgentApprovals.removeAll()
        for approval in queued {
            approval.resolve(.declined)
        }
        if model.doPlan?.isAgentApproval == true, !isExecutingDoPlan {
            dismiss()
        }
    }

    private func declineActiveAgentApprovalIfWaiting() {
        guard let approval = activeAgentApproval, !approval.isExecuting else { return }
        activeAgentApproval = nil
        approval.resolve(.declined)
    }

    private func handleAgentApprovalTimeout(_ approval: PendingAgentApproval) {
        if activeAgentApproval === approval {
            guard !approval.isExecuting else { return }
            activeAgentApproval = nil
            approval.resolve(.timedOut)
            if model.doPlan?.isAgentApproval == true {
                dismiss()
            } else {
                presentNextAgentApprovalIfNeeded()
            }
            return
        }
        if let index = queuedAgentApprovals.firstIndex(where: { $0 === approval }) {
            queuedAgentApprovals.remove(at: index)
            approval.resolve(.timedOut)
        }
    }

    private func presentNextAgentApprovalIfNeeded() {
        guard activeAgentApproval == nil, !isExecutingDoPlan, model.doPlan == nil, !queuedAgentApprovals.isEmpty else {
            return
        }
        let next = queuedAgentApprovals.removeFirst()
        activeAgentApproval = next
        presentAgentApproval(next)
    }

    private func presentAgentApproval(_ approval: PendingAgentApproval) {
        guard let window else {
            activeAgentApproval = nil
            approval.resolve(.failed("Launcher window is unavailable."))
            presentNextAgentApprovalIfNeeded()
            return
        }
        let animatesOpen = !isPresented || !window.isVisible || hidesForAction
        screenText.cancel()
        afterDismissal = nil
        window.ignoresMouseEvents = false
        cancelAction()
        cancelPress()
        PasteController.cancelPendingPaste()
        YankActionHUD.dismissActive()
        closeActionsPanel(restoreFocus: false)
        actionAnchor = nil
        resultsViewport = .zero
        doPlanFrame = .zero
        resultsAtTop = true
        dismissalSwipe = nil
        presentation &+= 1
        isPresented = true
        model.presentAgentPlan(title: "\(approval.agentName) wants to…", step: approval.step)
        window.contentView?.needsLayout = true
        place(window)
        window.contentView?.layoutSubtreeIfNeeded()
        if animatesOpen, !window.isVisible { window.alphaValue = 0 }
        window.makeKeyAndOrderFront(nil)
        monitorEvents(in: window)
        if animatesOpen { animateAppearance(of: window, opening: true) }
    }

    private func showDoPlanFeedback(_ message: String, undo: YankUndoBatch) {
        let action: YankActionHUD.Feedback.Action? = undo.isEmpty ? nil : .init(title: "Undo") { [weak self] in
            Task { @MainActor [weak self] in
                let errors = await undo.undo()
                self?.showDoPlanFeedback(errors.isEmpty ? "Undone" : errors.joined(separator: " · "), undo: undo)
            }
        }
        showFeedback(.init(message: message, action: action))
    }

    private func feedback(for action: LauncherCommand.Action, item: LauncherItem, succeeded: Bool,
                          undo: LauncherCopyUndo?) -> YankActionHUD.Feedback? {
        guard succeeded else { return .init(message: "Could not \(action.title.lowercased())") }
        let copyPath = action == LauncherAction.copyPath.commandAction
        if action == .copy || copyPath {
            let detail: String
            switch item.icon {
            case let .file(url) where copyPath, let .application(url?) where copyPath:
                detail = "“\((url.path as NSString).abbreviatingWithTildeInPath)”"
            default:
                detail = item.command.title
            }
            return .init(message: "Copied \(detail)", undo: undo?.afterCopy())
        }
        if let choice = action.shareChoice {
            let expiry = choice.expires(at: .now).map {
                ", expires " + Date(timeIntervalSince1970: TimeInterval($0)).formatted(.dateTime.day().month(.abbreviated))
            } ?? ""
            let opens = choice.oneView ? "opens once" : "opens more than once"
            return .init(message: "Link copied · \(opens)\(expiry)", undo: undo?.afterCopy())
        }
        return nil
    }

    private func copyUndo(for action: LauncherCommand.Action) -> LauncherCopyUndo? {
        guard action == .copy || action == LauncherAction.copyPath.commandAction || action.shareChoice != nil else { return nil }
        return LauncherCopyUndo(pasteboard: .general)
    }

    private func copyFeedback(for action: LauncherCommand.Action, item: LauncherItem) -> (@MainActor () -> Void)? {
        let copies = action == .copy || action == LauncherAction.copyPath.commandAction
        guard copies || action == .paste else { return nil }
        let row = rowFrames[item.id].flatMap { frame -> CGRect? in
            guard resultsViewport.contains(CGPoint(x: frame.midX, y: frame.midY)) else { return nil }
            return frame.insetBy(dx: Space.md, dy: 0)
        }
        return hub.prepareCopyFeedback(from: window, row: row, playsSound: copies) {
            HStack(spacing: Space.md) {
                LauncherRowIcon(item: item, store: store)
                    .frame(width: IconSize.launcherRow, height: IconSize.launcherRow)
                Text(item.command.title).font(.system(size: TypeScale.input)).lineLimit(1)
            }
        }
    }

    private func trash(_ url: URL, for item: LauncherItem) {
        do {
            var destination: NSURL?
            try FileManager.default.trashItem(at: url, resultingItemURL: &destination)
            dismiss()
            var undo: (@MainActor () -> Bool)?
            if let trashed = destination as URL? {
                undo = {
                    do {
                        try FileManager.default.moveItem(at: trashed, to: url)
                        return true
                    } catch {
                        Log.app.warning("Could not restore the launcher file from Trash.")
                        return false
                    }
                }
            }
            showFeedback(.init(message: "Moved \(item.command.title) to Trash", undo: undo))
        } catch {
            _ = model.closeActions()
            model.failedAction = (item.id, "Could not move the item to Trash")
            Log.app.warning("Could not move the launcher file to Trash.")
        }
    }

    private func startAction<Result>(
        _ operation: @escaping @MainActor (LauncherModel) async -> Result,
        complete: @escaping @MainActor (LauncherWindowController, Result) -> Void
    ) {
        let request = presentation
        actionTask = Task { [weak self, model] in
            guard !Task.isCancelled else { return }
            let result = await operation(model)
            guard let self, !Task.isCancelled, presentation == request else { return }
            actionTask = nil
            hidesForAction = false
            complete(self, result)
        }
    }

    private func cancelToolRun() {
        toolRunTask?.cancel()
        toolRunTask = nil
        toolRunID = nil
    }

    private func cancelAction() {
        actionTask?.cancel()
        actionTask = nil
        cancelToolRun()
        hidesForAction = false
    }
}

@MainActor
private struct LauncherCopyUndo {
    private let pasteboard: NSPasteboard
    private let items: [NSPasteboardItem]
    private let before: Int

    init?(pasteboard: NSPasteboard) {
        let generation = pasteboard.changeCount
        var copied: [NSPasteboardItem] = []
        for item in pasteboard.pasteboardItems ?? [] {
            let copy = NSPasteboardItem()
            for type in item.types {
                guard let data = item.data(forType: type), copy.setData(data, forType: type) else {
                    Log.paste.debug("Could not snapshot the clipboard for launcher undo.")
                    return nil
                }
            }
            copied.append(copy)
        }
        guard pasteboard.changeCount == generation else { return nil }
        self.pasteboard = pasteboard
        items = copied
        before = generation
    }

    func afterCopy() -> (@MainActor () -> Bool)? {
        let copied = pasteboard.changeCount
        guard copied != before else { return nil }
        return {
            guard pasteboard.changeCount == copied else { return false }
            return PasteController.performPasteboardWrite(to: pasteboard) {
                items.isEmpty || pasteboard.writeObjects(items)
            } != nil
        }
    }
}

@MainActor
private final class PendingAgentApproval {
    let id: UUID
    let agentID: UUID
    let agentName: String
    let step: YankPlanStep
    private var continuation: CheckedContinuation<MCPActionApprovalResult, Never>?
    var timeoutTask: Task<Void, Never>?
    var isExecuting = false

    init(
        id: UUID,
        agentID: UUID,
        agentName: String,
        step: YankPlanStep,
        continuation: CheckedContinuation<MCPActionApprovalResult, Never>
    ) {
        self.id = id
        self.agentID = agentID
        self.agentName = agentName
        self.step = step
        self.continuation = continuation
    }

    func resolve(_ result: MCPActionApprovalResult) {
        timeoutTask?.cancel()
        timeoutTask = nil
        guard let continuation else { return }
        self.continuation = nil
        continuation.resume(returning: result)
    }
}

/// The radio choice in the "needs a model" alert: Apple Intelligence or your own provider.
@MainActor
private final class WritingModelChoice: NSObject {
    private static let detailInset: CGFloat = 18
    private static let rowSpacing: CGFloat = 8
    private static let width: CGFloat = 300

    private(set) var provider: LauncherAISettings.Provider
    let view = NSStackView()
    private let confirm: NSButton
    private var radios: [(button: NSButton, provider: LauncherAISettings.Provider)] = []

    init(unavailable: String?, confirm: NSButton) {
        self.confirm = confirm
        provider = unavailable == nil ? .onDevice : .ownService
        super.init()
        let choices: [(LauncherAISettings.Provider, String)] = [
            (.onDevice, unavailable ?? "On this Mac. Text never leaves it."),
            (.ownService, "OpenAI-compatible address and key.")
        ]
        view.orientation = .vertical
        view.alignment = .leading
        view.spacing = Self.rowSpacing
        for (choice, detail) in choices {
            let radio = NSButton(radioButtonWithTitle: choice.title, target: self, action: #selector(choose(_:)))
            radio.state = choice == provider ? .on : .off
            radio.isEnabled = choice != .onDevice || unavailable == nil
            let note = NSTextField(wrappingLabelWithString: detail)
            note.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            note.textColor = .secondaryLabelColor
            let indented = NSStackView(views: [note])
            indented.edgeInsets = NSEdgeInsets(top: 0, left: Self.detailInset, bottom: 0, right: 0)
            view.addArrangedSubview(radio)
            view.addArrangedSubview(indented)
            radios.append((radio, choice))
        }
        view.frame.size = NSSize(width: Self.width, height: view.fittingSize.height)
        updateConfirm()
    }

    @objc private func choose(_ sender: NSButton) {
        guard let chosen = radios.first(where: { $0.button === sender }) else { return }
        provider = chosen.provider
        updateConfirm()
    }

    private func updateConfirm() {
        confirm.title = "Use \(provider.title)"
        confirm.isEnabled = provider != .onDevice || MacLauncherAI.unavailableReason == nil
    }
}
