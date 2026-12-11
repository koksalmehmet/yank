// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
import SwiftUI


extension NSColor {
    static var yankDanger: NSColor { yankDynamic(YankInk.danger) }
}

// MARK: - Theme accents

extension AppTheme {
    @MainActor
    static var active: AppTheme {
        from(id: SettingsManager.shared.themeID)
    }
}

// MARK: - Motion

enum YankMotion {
    private static func quartOut(duration: Double) -> Animation {
        let c = MotionCurve.quartOut
        return .timingCurve(c.x1, c.y1, c.x2, c.y2, duration: duration)
    }

    static func quick(_ reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : quartOut(duration: MotionDuration.quick)
    }

    static func state(_ reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : quartOut(duration: MotionDuration.state)
    }

    static func navigation(_ reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : quartOut(duration: MotionDuration.navigation)
    }
}

// MARK: - AppKit panel tokens

enum YankPanelTokens {
    static let compactToastPanelSize = NSSize(width: 360, height: 244)
    static let cornerRadius = Radius.window
    static let contentInset: CGFloat = Space.xxxl
    static let stackSpacing: CGFloat = Space.lg
    static let tightStackSpacing: CGFloat = Space.sm
    static var titleFont: NSFont { YankTypeface.heading.appKit(TypeScale.title) }
    static var subtitleFont: NSFont { YankTypeface.body.appKit(TypeScale.body) }
    static var detailFont: NSFont { YankTypeface.body.appKit(TypeScale.caption) }
    static var buttonFont: NSFont { YankTypeface.strong.appKit(TypeScale.control) }
    static var primaryText: NSColor { .yankText }
    static var secondaryText: NSColor { .yankSecondary }
    static var infoGlyph: NSColor { .yankText }
    static var badgeFill: NSColor { .yankDynamic(YankInk.tint) }
    static var detailFill: NSColor { .yankCard }
    static let badgeSize = NSSize(width: 48, height: 48)
    static let primaryButtonSize = NSSize(width: 124, height: 32)
    static let symbolPointScale: CGFloat = 0.8
}

struct YankPanelMaterial: ViewModifier {
    let radius: CGFloat
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius)
        content
            .background(Color.yankRaised, in: shape)
            .clipShape(shape)
            .overlay {
                shape.strokeBorder(Color.yankHairline, lineWidth: contrast == .increased ? Stroke.focusRing : Hairline.width)
                    .allowsHitTesting(false)
            }
    }
}

@MainActor
final class YankActionHUD {
    private static weak var active: YankActionHUD?
    struct Feedback {
        struct Action {
            let title: String
            let run: @MainActor () -> Void
        }

        struct CountUp {
            let prefix: String
            let target: Int
            let singularSuffix: String
            let pluralSuffix: String
        }

        let message: String
        var undo: (@MainActor () -> Bool)? = nil
        var asyncUndo: (@MainActor () async -> Bool)? = nil
        var swatch: Color? = nil
        var action: Action? = nil
        var countUp: CountUp? = nil
    }

    static let holdTime: Duration = .seconds(4)
    private static let bottomInset: CGFloat = 40
    private static let openingScale: CGFloat = 0.9
    private static let openingDuration: TimeInterval = 0.25
    private static let dismissalDistance: CGFloat = 8
    private static let openingAnimationKey = "hudOpening"

    private var panel: NSPanel?
    private var timeout: Task<Void, Never>?
    private var noticePanel: NSPanel?
    private var noticeTimeout: Task<Void, Never>?
    private var undoMonitor: Any?
    private var undo: (@MainActor () -> Bool)?
    private var asyncUndo: (@MainActor () async -> Bool)?
    private var preservesUndoOnWindowOpen = false

    isolated deinit { dismiss() }

    static func dismissActive() {
        guard let active else { return }
        if active.preservesUndoOnWindowOpen && active.hasPendingUndo { active.dismissNotice() }
        else { active.dismiss() }
    }

    func contains(_ window: NSWindow?) -> Bool {
        window != nil && (window === panel || window === noticePanel)
    }

    func show(
        _ feedback: Feedback, on screen: NSScreen?, holdTime: Duration? = nil,
        preservesUndoOnWindowOpen: Bool = false
    ) {
        guard let screen = screen ?? NSScreen.main else { return }
        if feedback.undo == nil, feedback.asyncUndo == nil, let owner = pendingUndoOwner() {
            owner.presentNotice(feedback, on: screen, holdTime: holdTime)
            return
        }
        dismissNotice()
        Self.active?.dismiss()
        Self.active = self
        undo = feedback.undo
        asyncUndo = feedback.asyncUndo
        self.preservesUndoOnWindowOpen = preservesUndoOnWindowOpen
        let hasUndo = undo != nil || asyncUndo != nil
        if hasUndo {
            undoMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let keyWindow = NSApp.keyWindow,
                      WindowKeyEventScope.shouldHandle(monitoredWindow: event.window ?? keyWindow, keyWindow: keyWindow),
                      event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command,
                      event.charactersIgnoringModifiers?.lowercased() == "z" else { return event }
                if !event.isARepeat { performUndo() }
                return nil
            }
        }
        panel = installPanel(feedback, on: screen, offersUndo: hasUndo, y: screen.frame.minY + Self.bottomInset)
        let announcement = !hasUndo ? feedback.message
            : "\(feedback.message). Use the Undo button, or press Command Z to undo in a Yank window."
        AccessibilityNotification.Announcement(announcement).post()
        let visibleFor = holdTime ?? (feedback.action == nil ? Self.holdTime : Self.holdTime * 2)
        timeout = Task { [weak self] in
            do {
                try await Task.sleep(for: visibleFor)
                self?.dismiss()
            } catch is CancellationError {
                return
            } catch {
                Log.app.warning("Could not wait to dismiss the action HUD.")
                self?.dismiss()
            }
        }
    }

    func dismiss() {
        dismissNotice()
        if Self.active === self { Self.active = nil }
        timeout?.cancel()
        timeout = nil
        if let undoMonitor { NSEvent.removeMonitor(undoMonitor) }
        undoMonitor = nil
        undo = nil
        asyncUndo = nil
        guard let panel else { return }
        self.panel = nil
        panel.ignoresMouseEvents = true
        let reducesMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let duration = reducesMotion ? MotionDuration.instant : MotionDuration.quick
        let frame = reducesMotion ? nil : panel.frame.offsetBy(dx: 0, dy: -Self.dismissalDistance)
        YankPanelMotion.fade(panel, to: 0, duration: duration, frame: frame) { panel.orderOut(nil) }
    }

    private var hasPendingUndo: Bool { panel != nil && (undo != nil || asyncUndo != nil) }

    private func pendingUndoOwner() -> YankActionHUD? {
        if hasPendingUndo { return self }
        if let active = Self.active, active !== self, active.hasPendingUndo { return active }
        return nil
    }

    private func presentNotice(_ feedback: Feedback, on screen: NSScreen, holdTime: Duration?) {
        dismissNotice()
        let y = screen.frame.minY + Self.bottomInset + (panel?.frame.height ?? 0) + Space.md
        noticePanel = installPanel(feedback, on: screen, offersUndo: false, y: y)
        AccessibilityNotification.Announcement(feedback.message).post()
        let visibleFor = holdTime ?? (feedback.action == nil ? Self.holdTime : Self.holdTime * 2)
        noticeTimeout = Task { [weak self] in
            do {
                try await Task.sleep(for: visibleFor)
                self?.dismissNotice()
            } catch is CancellationError {
                return
            } catch {
                Log.app.warning("Could not wait to dismiss the action HUD.")
                self?.dismissNotice()
            }
        }
    }

    private func dismissNotice() {
        noticeTimeout?.cancel()
        noticeTimeout = nil
        guard let noticePanel else { return }
        self.noticePanel = nil
        noticePanel.ignoresMouseEvents = true
        let reducesMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let duration = reducesMotion ? MotionDuration.instant : MotionDuration.quick
        let frame = reducesMotion ? nil : noticePanel.frame.offsetBy(dx: 0, dy: -Self.dismissalDistance)
        YankPanelMotion.fade(noticePanel, to: 0, duration: duration, frame: frame) { noticePanel.orderOut(nil) }
    }

    private func installPanel(_ feedback: Feedback, on screen: NSScreen, offersUndo: Bool, y: CGFloat) -> NSPanel {
        let hasControls = offersUndo || feedback.action != nil
        let runUndo: @MainActor () -> Void = { [weak self] in self?.performUndo() }
        let host = YankActionHUDHost(rootView: YankActionHUDContent(
            message: feedback.message, swatch: feedback.swatch,
            countUp: feedback.countUp,
            undo: offersUndo ? runUndo : nil,
            action: feedback.action.map { action in
                Feedback.Action(title: action.title, run: { [weak self] in
                    guard let self else { return }
                    if offersUndo || !self.hasPendingUndo { self.dismiss() }
                    else { self.dismissNotice() }
                    action.run()
                })
            }
        ))
        let style: NSWindow.StyleMask = [.borderless, .nonactivatingPanel]
        let panel: NSPanel = hasControls
            ? LauncherPanel(contentRect: .zero, styleMask: style, accessibilityTitle: "Yank feedback")
            : NSPanel(contentRect: .zero, styleMask: style, backing: .buffered, defer: false)
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.ignoresMouseEvents = !hasControls
        panel.animationBehavior = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.collectionBehavior.insert(hasControls ? .participatesInCycle : .ignoresCycle)
        host.wantsLayer = true
        panel.contentView = host
        let size = host.fittingSize
        panel.setFrame(CGRect(x: screen.frame.midX - size.width / 2, y: y, width: size.width, height: size.height),
                       display: false)
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        let reducesMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let duration = reducesMotion ? MotionDuration.instant : Self.openingDuration
        if !reducesMotion, let layer = host.layer {
            let spring = CASpringAnimation(keyPath: "transform")
            spring.fromValue = NSValue(caTransform3D: YankPanelMotion.centeredScale(Self.openingScale, in: layer))
            spring.toValue = NSValue(caTransform3D: CATransform3DIdentity)
            spring.stiffness = 400
            spring.damping = 30
            spring.duration = duration
            layer.add(spring, forKey: Self.openingAnimationKey)
        }
        YankPanelMotion.fade(panel, to: 1, duration: duration)
        return panel
    }

    private func performUndo() {
        let screen = panel?.screen
        if let undo {
            dismiss()
            show(.init(message: undo() ? "Undone" : "Could not undo"), on: screen)
        } else if let asyncUndo {
            dismiss()
            Task { @MainActor [weak self] in
                let restored = await asyncUndo()
                self?.show(.init(message: restored ? "Undone" : "Could not undo"), on: screen)
            }
        }
    }
}

@MainActor
enum YankPanelMotion {
    static func centeredScale(_ scale: CGFloat, in layer: CALayer) -> CATransform3D {
        let bounds = layer.bounds
        let anchor = layer.anchorPoint
        var transform = CATransform3DMakeScale(scale, scale, 1)
        transform.m41 = (0.5 - anchor.x) * bounds.width * (1 - scale)
        transform.m42 = (0.5 - anchor.y) * bounds.height * (1 - scale)
        return transform
    }

    static func fade(_ window: NSWindow, to alpha: CGFloat, duration: TimeInterval,
                     frame: NSRect? = nil,
                     completion: (@MainActor () -> Void)? = nil) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = duration
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            window.animator().alphaValue = alpha
            if let frame { window.animator().setFrame(frame, display: true) }
        } completionHandler: {
            MainActor.assumeIsolated { completion?() }
        }
    }
}

private final class YankActionHUDHost: NSHostingView<YankActionHUDContent> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private struct YankActionHUDContent: View {
    let message: String
    let swatch: Color?
    let countUp: YankActionHUD.Feedback.CountUp?
    let undo: (@MainActor () -> Void)?
    let action: YankActionHUD.Feedback.Action?

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var displayedCount = 0
    private static let height: CGFloat = 36
    private static let textWidth: CGFloat = 360

    var body: some View {
        if reduceTransparency {
            capsule
        } else {
            capsule.environment(\.colorScheme, .dark)
        }
    }

    @ViewBuilder
    private var messageLabel: some View {
        if let countUp, undo == nil, action == nil, !reduceMotion, countUp.target > 0 {
            let suffix = displayedCount == 1 ? countUp.singularSuffix : countUp.pluralSuffix
            ZStack(alignment: .leading) {
                Text(message)
                    .font(.system(size: TypeScale.body).monospacedDigit())
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .hidden()
                Text("\(countUp.prefix)\(displayedCount)\(suffix)")
                    .font(.system(size: TypeScale.body).monospacedDigit())
                    .contentTransition(.numericText(countsDown: false))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .frame(maxWidth: Self.textWidth)
            .task(id: countUp.target) {
                displayedCount = 0
                let target = countUp.target
                let steps = min(target, 12)
                let stepDuration = MotionDuration.present / Double(max(1, steps))
                for step in 1...steps {
                    do {
                        try await Task.sleep(for: .seconds(stepDuration))
                    } catch {
                        return
                    }
                    guard !Task.isCancelled else { return }
                    let value = step == steps
                        ? target
                        : max(1, Int((Double(target) * Double(step) / Double(steps)).rounded()))
                    withAnimation(YankMotion.quick(false)) {
                        displayedCount = value
                    }
                }
            }
        } else {
            Text(message)
                .font(.system(size: TypeScale.body))
                .lineLimit(undo != nil || action != nil ? 2 : 1)
                .truncationMode(undo != nil || action != nil ? .tail : .middle)
                .frame(maxWidth: Self.textWidth)
        }
    }

    private var capsule: some View {
        HStack(spacing: Space.lg) {
            if let swatch {
                RoundedRectangle(cornerRadius: Radius.xs)
                    .fill(swatch)
                    .overlay(RoundedRectangle(cornerRadius: Radius.xs).strokeBorder(.primary.opacity(0.25), lineWidth: Hairline.width))
                    .frame(width: Space.xl, height: Space.xl)
                    .accessibilityHidden(true)
            }
            messageLabel
            if let undo {
                Button("Undo", action: undo)
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                    .tint(AppTheme.active.color)
                    .foregroundStyle(AppTheme.active.onAccent)
                    .keyboardShortcut(.defaultAction)
            }
            if let action {
                Button(action.title) { action.run() }
                    .controlSize(.small)
            }
        }
        .fixedSize()
        .padding(.leading, Space.xl)
        .padding(.trailing, Space.lg)
        .padding(.vertical, Space.xs)
        .frame(minHeight: Self.height)
        .foregroundStyle(reduceTransparency ? Color.primary : Color.white)
        .modifier(YankPanelMaterial(radius: Self.height / 2))
    }
}
