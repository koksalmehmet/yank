// SPDX-FileCopyrightText: 2026 Samir Patil and the Buffer contributors
// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only AND MIT

import AppKit
import Carbon.HIToolbox
import QuartzCore
import ScreenCaptureKit
import Vision

@MainActor
final class LauncherScreenText: NSObject, NSWindowDelegate {
    enum Outcome {
        case copied(String, CGRect)
        case noText
        case permissionNeeded
        case failed
        case cancelled
    }

    struct RecognizedLine {
        let text: String
        let bounds: CGRect
    }

    private enum CaptureError: Error {
        case displayUnavailable
        case invalidPixelSize
    }

    private static let screenNumber = NSDeviceDescriptionKey("NSScreenNumber")
    private static let minimumSelectionSide = Space.xxs
    private var panel: LauncherPanel?
    private var captureTask: Task<Void, Never>?
    private var completion: (@MainActor (Outcome) -> Void)?

    isolated deinit {
        captureTask?.cancel()
        closeOverlay()
    }

    func start(completion: @escaping @MainActor (Outcome) -> Void) {
        cancel()
        guard CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() else {
            Log.app.info("Screen Recording permission is required to grab text.")
            completion(.permissionNeeded)
            return
        }

        let pointer = NSEvent.mouseLocation
        let screens = NSScreen.screens
        guard let screen = screens.first(where: { $0.frame.contains(pointer) }) ?? NSScreen.main,
              let displayID = screen.deviceDescription[Self.screenNumber] as? NSNumber else {
            Log.app.warning("Could not find a display for Grab Text.")
            completion(.failed)
            return
        }

        let screenFrame = screen.frame
        let panel = LauncherPanel(contentRect: CGRect(origin: .zero, size: screenFrame.size),
                                  styleMask: [.borderless, .nonactivatingPanel],
                                  accessibilityTitle: YankCommandID.grabText.command.title)
        panel.setFrame(screenFrame, display: false)
        panel.level = .screenSaver
        panel.hasShadow = false
        panel.delegate = self
        let view = ScreenTextSelectionView(frame: CGRect(origin: .zero, size: screenFrame.size))
        view.onSelection = { [weak self] rect in
            self?.select(rect, displayID: displayID.uint32Value, screenFrame: screenFrame)
        }
        view.onCancel = { [weak self] in self?.cancel() }
        panel.contentView = view
        panel.makeFirstResponder(view)
        self.panel = panel
        self.completion = completion
        panel.makeKeyAndOrderFront(nil)
    }

    func cancel() {
        finish(.cancelled)
    }

    func windowDidResignKey(_ notification: Notification) {
        guard let panel, (notification.object as? NSWindow) === panel else { return }
        cancel()
    }

    private func select(_ rect: CGRect, displayID: CGDirectDisplayID, screenFrame: CGRect) {
        guard let panel, rect.width >= Self.minimumSelectionSide, rect.height >= Self.minimumSelectionSide else {
            cancel()
            return
        }

        let selectedFrame = panel.convertToScreen(rect)
        let sourceRect = CGRect(x: rect.minX, y: screenFrame.height - rect.maxY, width: rect.width, height: rect.height)
        let overlayID = CGWindowID(exactly: panel.windowNumber)
        closeOverlay()

        captureTask = Task { [weak self] in
            let outcome: Outcome
            do {
                let text = try await Self.captureText(displayID: displayID, rect: sourceRect, overlayID: overlayID)
                outcome = text.isEmpty ? .noText : .copied(text, selectedFrame)
            } catch {
                guard !Task.isCancelled else { return }
                let failure = error as NSError
                Log.app.warning("Could not grab text from the screen (\(failure.domain, privacy: .public) \(failure.code, privacy: .public)).")
                outcome = (error as? SCStreamError)?.code == .userDeclined || !CGPreflightScreenCaptureAccess()
                    ? .permissionNeeded : .failed
            }
            guard !Task.isCancelled else { return }
            self?.finish(outcome)
        }
    }

    private func finish(_ outcome: Outcome) {
        guard let completion else { return }
        self.completion = nil
        closeOverlay()
        captureTask?.cancel()
        captureTask = nil
        completion(outcome)
    }

    private func closeOverlay() {
        panel?.delegate = nil
        panel?.orderOut(nil)
        panel = nil
    }

    private static func captureText(displayID: CGDirectDisplayID, rect: CGRect, overlayID: CGWindowID?) async throws -> String {
        try Task.checkCancellation()
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        try Task.checkCancellation()
        guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
            throw CaptureError.displayUnavailable
        }
        let filter = SCContentFilter(display: display, excludingWindows: content.windows.filter { $0.windowID == overlayID })
        let scale = CGFloat(filter.pointPixelScale)
        guard let width = Int(exactly: (rect.width * scale).rounded(.up)), width > 0,
              let height = Int(exactly: (rect.height * scale).rounded(.up)), height > 0 else {
            throw CaptureError.invalidPixelSize
        }
        let configuration = SCStreamConfiguration()
        configuration.sourceRect = rect
        configuration.width = width
        configuration.height = height
        configuration.captureResolution = .best
        configuration.showsCursor = false
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
        try Task.checkCancellation()
        let recognition = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            return try recognizeText(in: image)
        }
        return try await withTaskCancellationHandler {
            try await recognition.value
        } onCancel: {
            recognition.cancel()
        }
    }

    private nonisolated static func recognizeText(in image: CGImage) throws -> String {
        try recognizeText(using: VNImageRequestHandler(cgImage: image, options: [:]))
    }

    nonisolated static func recognizeText(in url: URL) throws -> String {
        try recognizeText(using: VNImageRequestHandler(url: url, options: [:]))
    }

    private nonisolated static func recognizeText(using handler: VNImageRequestHandler) throws -> String {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.automaticallyDetectsLanguage = true
        try handler.perform([request])
        let lines = request.results?.compactMap { observation -> RecognizedLine? in
            guard let text = observation.topCandidates(1).first?.string,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return RecognizedLine(text: text, bounds: observation.boundingBox)
        } ?? []
        return textInReadingOrder(lines)
    }

    nonisolated static func textInReadingOrder(_ lines: [RecognizedLine]) -> String {
        let sorted = lines.sorted { first, second in
            if first.bounds.midY == second.bounds.midY { return first.bounds.minX < second.bounds.minX }
            return first.bounds.midY > second.bounds.midY
        }
        var rows: [[RecognizedLine]] = []
        for line in sorted {
            if let rowIndex = rows.indices.last, let anchor = rows[rowIndex].first,
               abs(anchor.bounds.midY - line.bounds.midY) < min(anchor.bounds.height, line.bounds.height) / 2 {
                rows[rowIndex].append(line)
            } else {
                rows.append([line])
            }
        }
        return rows.map { row in
            row.sorted { $0.bounds.minX < $1.bounds.minX }.map(\.text).joined(separator: " ")
        }.joined(separator: "\n")
    }
}

@MainActor
private final class ScreenTextSelectionView: NSView {
    private static let dimOpacity: CGFloat = 0.4
    private static let dashLength = Space.xs
    private static let dashCycleDuration: CFTimeInterval = 0.5
    private static let dashAnimation = "lineDashPhase"

    var onSelection: ((CGRect) -> Void)?
    var onCancel: (() -> Void)?
    private var anchor: CGPoint?
    private var selection = CGRect.zero
    private let dimming = CAShapeLayer()
    private let outline = CAShapeLayer()
    private let dashes = CAShapeLayer()

    override var acceptsFirstResponder: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        autoresizingMask = [.width, .height]
        dimming.fillColor = NSColor.black.withAlphaComponent(Self.dimOpacity).cgColor
        dimming.fillRule = .evenOdd
        outline.fillColor = nil
        outline.strokeColor = NSColor.black.cgColor
        outline.lineWidth = Stroke.focusRing
        dashes.fillColor = nil
        dashes.strokeColor = NSColor.white.cgColor
        dashes.lineWidth = Stroke.focusRing
        dashes.lineDashPattern = Array(repeating: NSNumber(value: Double(Self.dashLength)), count: 2)
        layer?.addSublayer(dimming)
        layer?.addSublayer(outline)
        layer?.addSublayer(dashes)
        updateLayers()
    }

    required init?(coder: NSCoder) { return nil }

    override func layout() {
        super.layout()
        updateLayers()
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .crosshair)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        anchor = convert(event.locationInWindow, from: nil)
        selection = .zero
        updateLayers()
    }

    override func mouseDragged(with event: NSEvent) {
        updateSelection(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        guard anchor != nil else { return }
        updateSelection(with: event)
        onSelection?(selection)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == kVK_Escape {
            onCancel?()
        } else {
            super.keyDown(with: event)
        }
    }

    private func updateSelection(with event: NSEvent) {
        guard let anchor else { return }
        let point = convert(event.locationInWindow, from: nil)
        let rect = CGRect(x: min(anchor.x, point.x), y: min(anchor.y, point.y),
                          width: abs(anchor.x - point.x), height: abs(anchor.y - point.y))
        selection = bounds.intersection(rect)
        updateLayers()
    }

    private func updateLayers() {
        let mask = CGMutablePath()
        mask.addRect(bounds)
        let border = selection.isEmpty ? nil : CGPath(rect: selection, transform: nil)
        if let border { mask.addPath(border) }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dimming.frame = bounds
        outline.frame = bounds
        dashes.frame = bounds
        dimming.path = mask
        outline.path = border
        dashes.path = border
        if border == nil || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            dashes.removeAnimation(forKey: Self.dashAnimation)
        } else if dashes.animation(forKey: Self.dashAnimation) == nil {
            let animation = CABasicAnimation(keyPath: Self.dashAnimation)
            animation.byValue = Self.dashLength * 2
            animation.duration = Self.dashCycleDuration
            animation.repeatCount = .infinity
            dashes.add(animation, forKey: Self.dashAnimation)
        }
        CATransaction.commit()
    }
}
