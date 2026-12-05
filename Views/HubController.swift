// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
import SwiftUI

private final class MenuBarGlyphView: NSImageView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

@MainActor
final class HubController: NSObject {
    private enum Metrics {
        static let glyphSize = NSSize(width: 16, height: 16)
        static let dipDistance: CGFloat = 2
        static let dotSize: CGFloat = 5
        static let pulseDuration: TimeInterval = 0.34
        static let pulseKey = "firstRun"
        static let timerInterval: Duration = .seconds(1)
    }

    struct IconState: Equatable {
        let style: MenuBarIconStyle
        let paused: Bool
        let updateText: String?
        let syncProblem: Bool
        var shortcutProblem = false

        var needsAttention: Bool { updateText != nil || syncProblem || shortcutProblem }

        var accessibilityDescription: String {
            let states = [
                paused ? "capture paused" : nil, updateText, syncProblem ? "sync problem" : nil,
                shortcutProblem ? "keyboard shortcut unavailable" : nil
            ]
            return (["Yank"] + states.compactMap { $0 }).joined(separator: ", ")
        }
    }

    private let statusItem: NSStatusItem
    private let footer: HubAppFooter
    private let settings: SettingsManager
    private let attentionDot = CALayer()
    private lazy var shelf = FileShelf()
    private var shelfPanel: FileShelfPanel?
    private var shelfDropView: FileShelfDropView?
    private let shelfHUD = YankActionHUD()
    private var shelfDropHighlighted = false
    private var primaryPanelProvider: (@MainActor () -> HubPrimaryPanel?)?
    private var capturePaused: Bool
    private var shortcutProblem = false
    private var renderedGlyphState: IconState?
    private var dippingGlyph: MenuBarGlyphView?
    private var restingGlyph: NSImage?
    private var copyFlight: NSPanel?
    private var timerTask: Task<Void, Never>?
    private var activeTimer: LauncherTimers.Running?
    private var activeKeepAwake: LauncherKeepAwake.Running?
    private var timerText = ""
    private var awakeText = ""

    private static let syncAttentionDelay: Duration = .seconds(30)
    private var syncAttentionShown = false
    private var syncAttentionTask: Task<Void, Never>?
    private var tooltipParts: (headline: String, syncProblem: String?, hint: String) = ("", nil, "")
    private var showsFirstRunMenuHint = false

    init(footer: HubAppFooter, settings: SettingsManager = .shared) {
        self.footer = footer
        self.settings = settings
        capturePaused = settings.capturePaused
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        super.init()
        setupButton()
        statusItem.isVisible = settings.showMenuBarIcon
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(menuBarVisibilityChanged),
                           name: .yankMenuBarVisibilityChanged, object: nil)
        center.addObserver(self, selector: #selector(refreshGlyph),
                           name: .yankMenuBarIconStyleChanged, object: nil)
        center.addObserver(self, selector: #selector(didCapture), name: .yankDidCapture, object: nil)
        center.addObserver(self, selector: #selector(refreshGlyph), name: .yankUpdateStateChanged, object: nil)
        center.addObserver(self, selector: #selector(evaluateSyncAttention), name: .yankSyncStatusChanged, object: nil)
        center.addObserver(self, selector: #selector(shelfSettingChanged(_:)),
                           name: SettingsManager.toolDidChange, object: nil)
        center.addObserver(self, selector: #selector(shelfItemsChanged), name: .yankShelfDidChange, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(accessibilityChanged),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil
        )
        refreshGlyph()
    }

    func showFirstRunMenuHint() {
        guard statusItem.isVisible else { return }
        showsFirstRunMenuHint = true
        applyTooltip()
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let pulse = CAKeyframeAnimation(keyPath: "opacity")
        let restingOpacity = attentionDot.opacity
        pulse.values = [restingOpacity, restingOpacity == 0 ? Float(1) : Float(0.25), restingOpacity]
        pulse.keyTimes = [0, 0.4, 1]
        pulse.timingFunctions = [Self.motionTiming, Self.motionTiming]
        pulse.duration = Metrics.pulseDuration
        attentionDot.add(pulse, forKey: Metrics.pulseKey)
    }

    func setPrimaryPanelProvider(_ provider: (@MainActor () -> HubPrimaryPanel?)?) {
        primaryPanelProvider = provider
        evaluateSyncAttention()
    }

    func showCapturePaused(_ paused: Bool) {
        capturePaused = paused
        refreshGlyph()
    }

    func showShortcutProblem(_ unavailable: Bool) {
        shortcutProblem = unavailable
        refreshGlyph()
    }

    func setTooltip(headline: String, syncProblem: String?, hint: String) {
        tooltipParts = (headline, syncProblem, hint)
        applyTooltip()
    }

    private func applyTooltip() {
        let lines: [String?] = [
            tooltipParts.headline, capturePaused ? "Capture is paused" : nil,
            footer.updateAttention(), shortcutProblem ? "Keyboard shortcut unavailable" : nil,
            syncAttentionShown ? tooltipParts.syncProblem : nil,
            showsFirstRunMenuHint ? "Click for Open Yank and clipboard history" : tooltipParts.hint,
            capturePaused ? "Option-click to resume capture" : "Option-click to pause capture"
        ]
        statusItem.button?.toolTip = lines.compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
    }

    func statusItemAnchorFrame() -> NSRect? {
        guard statusItem.isVisible,
              let button = statusItem.button, let window = button.window,
              !button.bounds.isEmpty else { return nil }
        return window.convertToScreen(button.convert(button.bounds, to: nil))
    }

    @discardableResult
    func showShelf() -> Bool { presentShelf(takeFocus: true) }

    func dismissShelf() { shelfPanel?.dismiss() }

    private func presentShelf(takeFocus: Bool) -> Bool {
        guard settings.isToolEnabled(.shelf) else { return false }
        let panel = shelfPanel ?? FileShelfPanel(shelf: shelf)
        shelfPanel = panel
        return panel.show(at: statusItemAnchorFrame(), takeFocus: takeFocus)
    }

    private func shelfDropFinished(accepted: Bool) {
        guard settings.isToolEnabled(.shelf) else { return }
        if accepted {
            Feedback.emit(.capture)
            dipGlyph()
            _ = presentShelf(takeFocus: false)
        } else {
            shelfHUD.show(.init(message: "Could not add to the Shelf"), on: statusItem.button?.window?.screen)
        }
    }

    @objc private func shelfItemsChanged() { shelf.reload() }

    func commitPendingShelfRemovals() {
        shelf.commitPendingRemovals()
    }

    @objc private func shelfSettingChanged(_ notification: Notification) {
        guard notification.object as? YankTool.ID == .shelf else { return }
        updateShelfDropView()
        if !settings.isToolEnabled(.shelf) { shelfPanel?.dismiss() }
    }

    private func updateShelfDropView() {
        let enabled = settings.isToolEnabled(.shelf) && settings.showMenuBarIcon
        if enabled, shelfDropView == nil, let button = statusItem.button {
            shelfDropView = FileShelfDropView(
                button: button, shelf: shelf,
                onHover: { [weak self] highlighted in self?.setShelfDropHighlight(highlighted) },
                onDrop: { [weak self] accepted in self?.shelfDropFinished(accepted: accepted) }
            )
        }
        shelfDropView?.setEnabled(enabled)
    }

    func prepareCopyFeedback<Label: View>(
        from window: NSWindow?, row: CGRect?, playsSound: Bool = true, @ViewBuilder label: () -> Label
    ) -> @MainActor () -> Void {
        let snapshot = copySnapshot(from: window, row: row, label: label)
        return copyFeedback(snapshot, playsSound: playsSound)
    }

    func showCopyFeedback<Label: View>(from rect: CGRect, on screen: NSScreen?, @ViewBuilder label: () -> Label) {
        let snapshot = screen.flatMap { screen in
            copySnapshot(at: rect, on: screen, appearance: NSApp.effectiveAppearance,
                         scale: screen.backingScaleFactor, centered: true, label: label)
        }
        copyFeedback(snapshot, playsSound: true)()
    }

    func showAgentCopyFeedback(text: String, on screen: NSScreen? = nil) {
        let targetScreen = screen ?? statusItemAnchorFrame().flatMap { rect in
            NSScreen.screens.first { $0.frame.contains(rect.origin) }
        } ?? NSScreen.main
        guard let targetScreen else { return }
        let visible = targetScreen.visibleFrame
        let width = min(CopySnapshot.maxWidth, max(120, visible.width * 0.18))
        let height = LauncherLayout.rowHeight
        let start = CGRect(
            x: visible.maxX - width - Space.xl,
            y: visible.maxY - height - Space.xl,
            width: width,
            height: height
        )
        let preview = text
            .split(whereSeparator: \.isNewline)
            .first
            .map(String.init) ?? text
        showCopyFeedback(from: start, on: targetScreen) {
            HStack(spacing: Space.sm) {
                Image(systemName: "doc.on.doc")
                    .font(.system(size: TypeScale.body))
                    .foregroundStyle(.secondary)
                Text(preview)
                    .font(.system(size: TypeScale.input))
                    .lineLimit(1)
            }
            .padding(.horizontal, Space.md)
            .padding(.vertical, Space.xs)
        }
    }

    private func copyFeedback(_ snapshot: CopySnapshot?, playsSound: Bool) -> @MainActor () -> Void {
        return { [weak self] in
            guard let self else { return }
            if playsSound {
                Sounds.playCopy(isEnabled: settings.soundEffectsEnabled, choice: settings.soundEffectChoice)
            }
            if let snapshot { flyCopy(snapshot) }
        }
    }

    private func copySnapshot<Label: View>(
        from window: NSWindow?, row: CGRect?, label: () -> Label
    ) -> CopySnapshot? {
        guard let window, window.isVisible, let screen = window.screen, let row else { return nil }
        let windowRect = CGRect(x: row.minX, y: window.contentLayoutRect.height - row.maxY,
                                width: row.width, height: row.height)
        return copySnapshot(at: window.convertToScreen(windowRect), on: screen, appearance: window.effectiveAppearance,
                            scale: window.backingScaleFactor, centered: false, label: label)
    }

    private func copySnapshot<Label: View>(
        at rect: CGRect, on screen: NSScreen, appearance: NSAppearance, scale: CGFloat, centered: Bool,
        label: () -> Label
    ) -> CopySnapshot? {
        guard !rect.isEmpty,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              copyTarget(on: screen) != nil else { return nil }
        let scheme = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? ColorScheme.dark : .light
        let renderer = ImageRenderer(content: label()
            .environment(\.rendersCopySnapshot, true)
            .environment(\.colorScheme, scheme))
        renderer.proposedSize = ProposedViewSize(width: min(rect.width, CopySnapshot.maxWidth), height: rect.height)
        renderer.scale = scale
        guard let image = renderer.cgImage else { return nil }
        let size = CGSize(width: CGFloat(image.width) / renderer.scale, height: CGFloat(image.height) / renderer.scale)
        let center = CGPoint(x: centered ? rect.midX : rect.minX + size.width / 2, y: rect.midY)
        guard screen.frame.contains(center) else { return nil }
        return CopySnapshot(image: image, size: size, center: center, screen: screen)
    }

    private func copyTarget(on screen: NSScreen) -> NSPoint? {
        guard statusItem.isVisible, let button = statusItem.button, !button.isHiddenOrHasHiddenAncestor,
              let window = button.window, window.isVisible, window.alphaValue > 0,
              let rect = button.cell?.imageRect(forBounds: button.bounds), !rect.isEmpty else { return nil }
        let center = window.convertPoint(toScreen: button.convert(CGPoint(x: rect.midX, y: rect.midY), to: nil))
        return screen.frame.contains(center) ? center : nil
    }

    private func flyCopy(_ snapshot: CopySnapshot) {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              let destination = copyTarget(on: snapshot.screen) else { return }
        stopCopyFlight()
        let panel = NSPanel(contentRect: snapshot.screen.frame, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.level = .screenSaver
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.animationBehavior = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        let view = NSView(frame: CGRect(origin: .zero, size: panel.frame.size))
        view.setAccessibilityElement(false)
        view.wantsLayer = true
        guard let layer = view.layer else { return }
        panel.contentView = view
        let image = CALayer()
        image.contents = snapshot.image
        image.bounds = CGRect(origin: .zero, size: snapshot.size)
        let start = panel.convertPoint(fromScreen: snapshot.center)
        let end = panel.convertPoint(fromScreen: destination)
        image.position = end
        image.opacity = 0
        layer.addSublayer(image)
        copyFlight = panel
        panel.orderFrontRegardless()
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self, weak panel] in
            Task { @MainActor in
                guard let self, let panel, self.copyFlight === panel else { return }
                self.stopCopyFlight()
                if self.copyTarget(on: snapshot.screen) != nil { self.dipGlyph() }
            }
        }
        image.add(snapshot.animation(from: start, to: end), forKey: nil)
        CATransaction.commit()
    }

    private func stopCopyFlight() {
        copyFlight?.orderOut(nil)
        copyFlight = nil
    }

    func showTimer(_ timer: LauncherTimers.Running?) {
        guard activeTimer?.id != timer?.id else { return }
        activeTimer = timer
        refreshTimer()
    }

    func showKeepAwake(_ running: LauncherKeepAwake.Running?) {
        activeKeepAwake = running
        refreshTimer()
    }

    private func refreshTimer() {
        timerTask?.cancel()
        timerTask = nil
        guard statusItem.isVisible else {
            setCountdowns(timer: "", awake: "")
            return
        }
        updateCountdowns()
        guard hasTickingCountdown else { return }
        timerTask = Task { @MainActor [weak self] in
            do {
                while !Task.isCancelled {
                    try await Task.sleep(for: Metrics.timerInterval)
                    guard let self, !Task.isCancelled else { return }
                    updateCountdowns()
                    if !hasTickingCountdown { return }
                }
            } catch is CancellationError {
                return
            } catch {
                Log.app.warning("Could not refresh the menu bar timer: \(error.localizedDescription)")
            }
        }
    }

    private var hasTickingCountdown: Bool {
        activeTimer.map { $0.deadline > .now } == true || activeKeepAwake?.deadline.map { $0 > .now } == true
    }

    private func updateCountdowns() {
        let timer = activeTimer.flatMap { $0.deadline > .now ? $0.countdown : nil } ?? ""
        setCountdowns(timer: timer, awake: activeKeepAwake?.countdown ?? "")
    }

    private func setCountdowns(timer: String, awake: String) {
        guard timer != timerText || awake != awakeText, let button = statusItem.button else { return }
        finishGlyphDip()
        timerText = timer
        awakeText = awake
        let font = NSFont.monospacedDigitSystemFont(ofSize: TypeScale.control, weight: .regular)
        let title = NSMutableAttributedString(string: timer, attributes: [.font: font])
        if !awake.isEmpty {
            if !timer.isEmpty { title.append(NSAttributedString(string: "  ", attributes: [.font: font])) }
            title.append(NSAttributedString(string: "●", attributes: [.font: NSFont.systemFont(ofSize: Space.md)]))
            title.append(NSAttributedString(string: " \(awake)", attributes: [.font: font]))
        }
        statusItem.length = title.length == 0 ? NSStatusItem.squareLength : NSStatusItem.variableLength
        button.imagePosition = title.length == 0 ? .imageOnly : .imageLeading
        button.attributedTitle = title
        updateAccessibilityLabel()
        refreshAttentionDot()
    }

    @objc private func menuBarVisibilityChanged() {
        if !settings.showMenuBarIcon { stopCopyFlight() }
        finishGlyphDip()
        statusItem.isVisible = settings.showMenuBarIcon
        updateShelfDropView()
        if !settings.showMenuBarIcon { shelfPanel?.dismiss() }
        refreshTimer()
        refreshAttentionDot()
    }

    @objc private func accessibilityChanged() {
        guard NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        stopCopyFlight()
        attentionDot.removeAnimation(forKey: Metrics.pulseKey)
        finishGlyphDip()
        shelfDropView?.stopGlowAnimation()
        shelfPanel?.stopOpeningAnimation()
    }

    @objc private func evaluateSyncAttention() {
        let summary = primaryPanelProvider?()?.sync ?? .off
        if summary.isSyncing { return }
        guard summary.hasProblem else {
            cancelSyncAttentionTimer()
            setSyncAttention(shown: false)
            return
        }
        if summary.needsImmediateAttention || syncAttentionShown {
            cancelSyncAttentionTimer()
            setSyncAttention(shown: true)
            return
        }
        guard syncAttentionTask == nil else { return }
        syncAttentionTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: Self.syncAttentionDelay)
            } catch is CancellationError {
                return
            } catch {
                Log.app.warning("Could not wait to show sync attention: \(error.localizedDescription)")
            }
            guard !Task.isCancelled, let self else { return }
            syncAttentionTask = nil
            let latest = primaryPanelProvider?()?.sync ?? .off
            if latest.hasProblem && !latest.isSyncing { setSyncAttention(shown: true) }
        }
    }

    private func cancelSyncAttentionTimer() {
        syncAttentionTask?.cancel()
        syncAttentionTask = nil
    }

    private func setSyncAttention(shown: Bool) {
        syncAttentionShown = shown
        refreshGlyph()
    }

    @objc private func refreshGlyph() {
        let state = IconState(style: settings.menuBarIconStyle, paused: capturePaused,
                              updateText: footer.updateAttention(), syncProblem: syncAttentionShown,
                              shortcutProblem: shortcutProblem)
        if renderedGlyphState != state {
            finishGlyphDip()
            renderedGlyphState = state
            let glyph = Self.glyph(for: state)
            restingGlyph = glyph
            statusItem.button?.image = glyph
            updateAccessibilityLabel()
            refreshAttentionDot()
            if shelfDropHighlighted { liftShelfGlyph() }
        }
        applyTooltip()
    }

    private func updateAccessibilityLabel() {
        guard let state = renderedGlyphState else { return }
        let timer = timerText.isEmpty ? "" : ", timer \(timerText) left"
        let awake = switch awakeText {
        case "": ""
        case "∞": ", keeping awake until turned off"
        default: ", keeping awake for \(awakeText)"
        }
        statusItem.button?.setAccessibilityLabel(state.accessibilityDescription + timer + awake)
    }

    @objc private func refreshAttentionDot() {
        guard let button = statusItem.button, let layer = button.layer,
              let imageRect = button.cell?.imageRect(forBounds: button.bounds), !imageRect.isEmpty else { return }
        let top = button.isFlipped ? imageRect.minY : imageRect.maxY
        let layerTop = button.isFlipped == layer.isGeometryFlipped ? top : button.bounds.height - top
        let yInset = (layer.isGeometryFlipped ? 1 : -1) * Metrics.dotSize / 2
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        attentionDot.position = CGPoint(x: imageRect.maxX, y: layerTop + yInset)
        attentionDot.opacity = renderedGlyphState?.needsAttention == true ? 1 : 0
        CATransaction.commit()
    }

    @objc private func didCapture() {
        if !capturePaused, copyFlight == nil { dipGlyph() }
    }

    private func setShelfDropHighlight(_ highlighted: Bool) {
        shelfDropHighlighted = highlighted
        if highlighted {
            liftShelfGlyph()
        } else {
            finishGlyphDip()
        }
    }

    private func liftShelfGlyph() {
        guard let button = statusItem.button,
              let frame = button.cell?.imageRect(forBounds: button.bounds),
              let glyphView = floatingGlyph(in: button, at: frame) else { return }
        let dy = button.isFlipped ? -Metrics.dipDistance : Metrics.dipDistance
        NSAnimationContext.runAnimationGroup { context in
            context.duration = MotionDuration.state
            context.timingFunction = Self.motionTiming
            glyphView.animator().setFrameOrigin(frame.offsetBy(dx: 0, dy: dy).origin)
        }
    }

    private func dipGlyph() {
        guard !shelfDropHighlighted, let button = statusItem.button,
              let frame = button.cell?.imageRect(forBounds: button.bounds) else { return }
        let dy = button.isFlipped ? Metrics.dipDistance : -Metrics.dipDistance
        guard let glyphView = floatingGlyph(in: button, at: frame.offsetBy(dx: 0, dy: dy)) else { return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = MotionDuration.state
            context.timingFunction = Self.motionTiming
            glyphView.animator().setFrameOrigin(frame.origin)
        } completionHandler: { [weak self, weak glyphView] in
            MainActor.assumeIsolated {
                guard let self, let glyphView, self.dippingGlyph === glyphView else { return }
                self.finishGlyphDip()
            }
        }
    }

    private func floatingGlyph(in button: NSStatusBarButton, at frame: NSRect) -> MenuBarGlyphView? {
        guard statusItem.isVisible, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              let restingGlyph, !frame.isEmpty else { return nil }
        finishGlyphDip()
        let glyphView = MenuBarGlyphView(frame: frame)
        glyphView.image = restingGlyph
        glyphView.imageScaling = button.imageScaling
        glyphView.contentTintColor = button.contentTintColor ?? .labelColor
        glyphView.setAccessibilityElement(false)
        button.image = Self.emptyGlyph
        button.addSubview(glyphView)
        dippingGlyph = glyphView
        return glyphView
    }

    private func finishGlyphDip() {
        guard let dippingGlyph else { return }
        self.dippingGlyph = nil
        dippingGlyph.removeFromSuperview()
        statusItem.button?.image = restingGlyph
    }

    private static var motionTiming: CAMediaTimingFunction {
        let curve = MotionCurve.quartOut
        return CAMediaTimingFunction(controlPoints: Float(curve.x1), Float(curve.y1), Float(curve.x2), Float(curve.y2))
    }

    private func setupButton() {
        guard let button = statusItem.button else { return }
        button.imageScaling = .scaleProportionallyDown
        button.imagePosition = .imageOnly
        button.wantsLayer = true
        attentionDot.bounds.size = CGSize(width: Metrics.dotSize, height: Metrics.dotSize)
        attentionDot.cornerRadius = Metrics.dotSize / 2
        attentionDot.backgroundColor = NSColor(AppTheme.amber.color).cgColor
        attentionDot.opacity = 0
        attentionDot.zPosition = 1
        button.layer?.addSublayer(attentionDot)
        button.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(refreshAttentionDot),
                                               name: NSView.frameDidChangeNotification, object: button)
        button.action = #selector(handleClick(_:))
        button.target = self
        button.sendAction(on: [.leftMouseDown, .rightMouseUp])
        updateShelfDropView()
    }

    private static let colorGlyph = NSImage(named: "BrandGlyph")
    private static let plainGlyph = NSImage(named: "BrandGlyphPlain")
    private static let outlineGlyph = NSImage(named: "BrandGlyphOutline")
    private static let glyphCanvas = NSSize(width: Metrics.glyphSize.width,
                                            height: Metrics.glyphSize.height + 2 * Metrics.dipDistance)
    private static let emptyGlyph = NSImage(size: glyphCanvas, flipped: false) { _ in true }

    static func glyph(for state: IconState) -> NSImage {
        let source = state.paused ? outlineGlyph : (state.style == .plain ? plainGlyph : colorGlyph)
        let glyph = NSImage(size: glyphCanvas, flipped: false) { (rect: NSRect) -> Bool in
            let frame = NSRect(origin: NSPoint(x: rect.minX, y: rect.minY + Metrics.dipDistance),
                               size: Metrics.glyphSize)
            source?.draw(in: frame, from: .zero, operation: .sourceOver, fraction: state.paused ? 0.5 : 1)
            return true
        }
        glyph.isTemplate = state.paused || state.style == .plain
        glyph.accessibilityDescription = state.accessibilityDescription
        return glyph
    }

    @objc private func handleClick(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        let modifiers = event?.modifierFlags ?? []
        let panel = primaryPanelProvider?()
        if event?.type == .leftMouseDown, modifiers.contains(.option), !modifiers.contains(.control) {
            if modifiers.contains(.shift) {
                panel?.onIgnoreNextCopy()
            } else {
                panel?.onTogglePause()
            }
            return
        }
        showsFirstRunMenuHint = false
        applyTooltip()
        let target = NSWorkspace.shared.frontmostApplication
        let shelfCount = settings.isToolEnabled(.shelf) ? shelf.items.count : nil
        let menu = HubStatusMenu.make(panel: panel, footer: footer, pasteTarget: target, shelfCount: shelfCount) { [weak self] in
            Task { @MainActor in self?.showShelf() }
        }
        let leading = sender.userInterfaceLayoutDirection == .leftToRight
        let x = sender.bounds.maxX - (leading ? menu.size.width : 0)
        let y = sender.isFlipped ? sender.bounds.maxY : sender.bounds.minY
        sender.highlight(true)
        defer { sender.highlight(false) }
        menu.popUp(positioning: nil, at: NSPoint(x: x, y: y), in: sender)
    }
}

private struct CopySnapshot {
    static let maxWidth: CGFloat = 220
    private static let duration: TimeInterval = 0.42
    private static let bend: CGFloat = 36
    private static let catchWidth: CGFloat = 12

    let image: CGImage
    let size: CGSize
    let center: CGPoint
    let screen: NSScreen

    func animation(from start: CGPoint, to end: CGPoint) -> CAAnimationGroup {
        let arc = CGMutablePath()
        arc.move(to: start)
        arc.addQuadCurve(to: end, control: CGPoint(x: (start.x + end.x) / 2,
                                                   y: (start.y + end.y) / 2 + Self.bend))
        let flight = CAKeyframeAnimation(keyPath: "position")
        flight.path = arc
        flight.calculationMode = .paced
        flight.duration = Self.duration
        let shrink = CABasicAnimation(keyPath: "transform.scale")
        shrink.fromValue = 1.0
        shrink.toValue = min(1, Self.catchWidth / size.width)
        shrink.duration = Self.duration
        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = [1, 1, 0]
        fade.keyTimes = [0, 0.8, 1]
        fade.duration = Self.duration
        let animation = CAAnimationGroup()
        animation.animations = [flight, shrink, fade]
        animation.duration = Self.duration
        animation.timingFunction = CAMediaTimingFunction(name: .easeIn)
        return animation
    }
}

@MainActor
struct HubAppFooter {
    let updateMenu: @MainActor () -> UpdateMenuPresentation
    let updateAttention: @MainActor () -> String?
    let onUpdateAction: @MainActor (UpdateMenuActionID) -> Void
    let onQuit: @MainActor () -> Void
}
