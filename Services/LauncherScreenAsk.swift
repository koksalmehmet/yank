// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
@preconcurrency import ApplicationServices
import ScreenCaptureKit

struct ScreenAskWindowOption: Identifiable, Equatable, Sendable {
    let id: CGWindowID
    let title: String
}

struct ScreenAskCapture: @unchecked Sendable {
    let image: CGImage
    let png: Data
    let windowID: CGWindowID
    let windows: [ScreenAskWindowOption]
}

enum LauncherScreenAsk {
    static let maximumImageEdge = 1_600
    private static let minimumWindowEdge: CGFloat = 80
    private static let frameMatchTolerance: CGFloat = 2

    private struct FocusedWindowHint {
        let frame: CGRect?
        let title: String?
    }

    enum CaptureError: LocalizedError {
        case permission
        case noWindow
        case failed

        var errorDescription: String? {
            switch self {
            case .permission: "Allow Screen Recording to ask about a window."
            case .noWindow: "Could not find a window to capture."
            case .failed: "Could not capture the window."
            }
        }
    }

    static func captureFrontWindow(
        of app: NSRunningApplication?,
        windowID preferredWindowID: CGWindowID? = nil
    ) async throws -> ScreenAskCapture {
        guard CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() else {
            Log.app.info("Screen Recording permission is required to ask about a window.")
            throw CaptureError.permission
        }
        guard let app, !app.isTerminated, app.processIdentifier != NSRunningApplication.current.processIdentifier else {
            throw CaptureError.noWindow
        }
        let pid = app.processIdentifier
        let appName = app.localizedName ?? "Window"
        let focusedHint = focusedWindowHint(for: pid)
        let frontOrder = frontToBackWindowOrder(for: pid)
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            let candidates = content.windows.filter { window in
                window.owningApplication?.processID == pid && window.isOnScreen
                    && window.frame.width >= minimumWindowEdge && window.frame.height >= minimumWindowEdge
            }
            let normalCandidates = candidates.filter { $0.windowLayer == 0 }
            let pool = normalCandidates.isEmpty ? candidates : normalCandidates
            let ordered = order(pool, using: frontOrder)
            guard !ordered.isEmpty else { throw CaptureError.noWindow }
            let chosen = chooseWindow(
                from: ordered, preferredWindowID: preferredWindowID, focused: focusedHint
            )
            let filter = SCContentFilter(desktopIndependentWindow: chosen)
            let configuration = SCStreamConfiguration()
            let pixelScale = CGFloat(filter.pointPixelScale)
            let fitted = fittedSize(chosen.frame.size, scale: pixelScale)
            configuration.width = fitted.width
            configuration.height = fitted.height
            configuration.captureResolution = .best
            configuration.showsCursor = false
            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
            guard let png = pngData(from: image) else { throw CaptureError.failed }
            let options = ordered.enumerated().map { index, window in
                let raw = window.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let title = raw.isEmpty ? "\(appName) \(index + 1)" : raw
                return ScreenAskWindowOption(id: window.windowID, title: title)
            }
            return ScreenAskCapture(image: image, png: png, windowID: chosen.windowID, windows: options)
        } catch let error as CaptureError {
            throw error
        } catch {
            let failure = error as NSError
            Log.app.warning("Could not capture the front window (\(failure.domain, privacy: .public) \(failure.code, privacy: .public)).")
            if (error as? SCStreamError)?.code == .userDeclined || !CGPreflightScreenCaptureAccess() {
                throw CaptureError.permission
            }
            throw CaptureError.failed
        }
    }

    private static func frontToBackWindowOrder(for pid: pid_t) -> [CGWindowID: Int] {
        guard let list = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
        ) as? [[String: Any]] else {
            return [:]
        }
        var order: [CGWindowID: Int] = [:]
        var rank = 0
        for entry in list {
            guard let owner = entry[kCGWindowOwnerPID as String] as? pid_t, owner == pid,
                  let layer = entry[kCGWindowLayer as String] as? Int, layer == 0,
                  let number = entry[kCGWindowNumber as String] as? UInt32 else { continue }
            order[number] = rank
            rank += 1
        }
        return order
    }

    private static func order(_ windows: [SCWindow], using frontOrder: [CGWindowID: Int]) -> [SCWindow] {
        windows.sorted { lhs, rhs in
            let lhsRank = frontOrder[lhs.windowID] ?? Int.max
            let rhsRank = frontOrder[rhs.windowID] ?? Int.max
            if lhsRank != rhsRank { return lhsRank < rhsRank }
            return lhs.windowID < rhs.windowID
        }
    }

    private static func chooseWindow(
        from ordered: [SCWindow], preferredWindowID: CGWindowID?, focused: FocusedWindowHint?
    ) -> SCWindow {
        if let preferredWindowID, let preferred = ordered.first(where: { $0.windowID == preferredWindowID }) {
            return preferred
        }
        if let focused {
            if let frame = focused.frame {
                let frameMatches = ordered.filter { framesMatch($0.frame, frame) }
                if let title = focused.title, !title.isEmpty,
                   let exact = frameMatches.first(where: { $0.title == title }) {
                    return exact
                }
                if let first = frameMatches.first {
                    return first
                }
            }
            if let title = focused.title, !title.isEmpty,
               let byTitle = ordered.first(where: { $0.title == title }) {
                return byTitle
            }
        }
        return ordered[0]
    }

    private static func framesMatch(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
        abs(lhs.origin.x - rhs.origin.x) <= frameMatchTolerance
            && abs(lhs.origin.y - rhs.origin.y) <= frameMatchTolerance
            && abs(lhs.width - rhs.width) <= frameMatchTolerance
            && abs(lhs.height - rhs.height) <= frameMatchTolerance
    }

    private static func focusedWindowHint(for pid: pid_t) -> FocusedWindowHint? {
        guard AXIsProcessTrusted() else { return nil }
        let app = AXUIElementCreateApplication(pid)
        guard let window = axElement(kAXFocusedWindowAttribute, of: app)
                ?? axElement(kAXMainWindowAttribute, of: app) else { return nil }
        let position = axPoint(kAXPositionAttribute, of: window)
        let size = axSize(kAXSizeAttribute, of: window)
        let frame = position.flatMap { origin in size.map { CGRect(origin: origin, size: $0) } }
        let title = axString(kAXTitleAttribute, of: window)
        guard frame != nil || title != nil else { return nil }
        return FocusedWindowHint(frame: frame, title: title)
    }

    private static func axElement(_ name: String, of element: AXUIElement) -> AXUIElement? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &raw) == .success,
              let value = raw, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeDowncast(value, to: AXUIElement.self)
    }

    private static func axString(_ name: String, of element: AXUIElement) -> String? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &raw) == .success else { return nil }
        return raw as? String
    }

    private static func axPoint(_ name: String, of element: AXUIElement) -> CGPoint? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &raw) == .success,
              let value = raw, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        let axValue = unsafeDowncast(value, to: AXValue.self)
        guard AXValueGetType(axValue) == .cgPoint else { return nil }
        var point = CGPoint.zero
        guard AXValueGetValue(axValue, .cgPoint, &point), point.x.isFinite, point.y.isFinite else { return nil }
        return point
    }

    private static func axSize(_ name: String, of element: AXUIElement) -> CGSize? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &raw) == .success,
              let value = raw, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        let axValue = unsafeDowncast(value, to: AXValue.self)
        guard AXValueGetType(axValue) == .cgSize else { return nil }
        var size = CGSize.zero
        guard AXValueGetValue(axValue, .cgSize, &size),
              size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return nil }
        return size
    }

    static func recognize(_ image: CGImage) async -> String {
        await OCRService.shared.recognizeText(from: image) ?? ""
    }

    private static func fittedSize(_ size: CGSize, scale: CGFloat) -> (width: Int, height: Int) {
        let pixelWidth = max(size.width * scale, 1)
        let pixelHeight = max(size.height * scale, 1)
        let longest = max(pixelWidth, pixelHeight)
        let ratio = longest > CGFloat(maximumImageEdge) ? CGFloat(maximumImageEdge) / longest : 1
        return (
            width: max(1, Int((pixelWidth * ratio).rounded())),
            height: max(1, Int((pixelHeight * ratio).rounded()))
        )
    }

    private static func pngData(from image: CGImage) -> Data? {
        let bitmap = NSBitmapImageRep(cgImage: image)
        return bitmap.representation(using: .png, properties: [:])
    }
}
