// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import QuartzCore
import SwiftUI
import UIKit

/// Keep clip data out of the cover view.
struct IOSPrivacyCoverView: View {
    var body: some View {
        Color.yankSurface
            .ignoresSafeArea()
            .overlay {
                YankBrandGlyph(size: IOSMetric.emptyIconSize)
            }
    }
}

/// Each scene needs its own cover above its presented sheets and alerts to obscure the app-switcher snapshot.
@MainActor
final class IOSPrivacyCover {
    private static let coverWindowLevel = UIWindow.Level.alert + 1

    private var coverWindows: [String: UIWindow] = [:]
    private var observerTokens: [NSObjectProtocol] = []

    init() {}

    // The app delegate retains the cover and its observers for the lifetime of the process.
    func startObserving() {
        guard observerTokens.isEmpty else { return }
        let center = NotificationCenter.default
        // Handle the scene notification on the main queue before iOS takes the snapshot.
        observerTokens = [
            center.addObserver(forName: UIScene.willDeactivateNotification, object: nil, queue: .main) { [weak self] notification in
                let scene = notification.object as? UIWindowScene
                MainActor.assumeIsolated { self?.sceneWillDeactivate(scene) }
            },
            center.addObserver(forName: UIScene.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] notification in
                let scene = notification.object as? UIWindowScene
                MainActor.assumeIsolated { self?.sceneWillDeactivate(scene) }
            },
            center.addObserver(forName: UIScene.didActivateNotification, object: nil, queue: .main) { [weak self] notification in
                let scene = notification.object as? UIWindowScene
                MainActor.assumeIsolated { self?.sceneDidActivate(scene) }
            },
            center.addObserver(forName: UIScene.didDisconnectNotification, object: nil, queue: .main) { [weak self] notification in
                let scene = notification.object as? UIWindowScene
                MainActor.assumeIsolated { self?.sceneDidDisconnect(scene) }
            },
        ]
    }

    private func sceneWillDeactivate(_ candidate: UIWindowScene?) {
        guard let scene = applicationScene(candidate) else { return }
        // The keyboard and its suggestion bar sit in system windows the cover cannot reach.
        scene.keyWindow?.endEditing(true)
        let cover = coverWindow(for: scene)
        cover.frame = scene.coordinateSpace.bounds
        cover.isHidden = false
        cover.layoutIfNeeded()
        CATransaction.flush()
    }

    private func sceneDidActivate(_ candidate: UIWindowScene?) {
        guard let scene = applicationScene(candidate) else { return }
        coverWindow(for: scene).isHidden = true
    }

    private func sceneDidDisconnect(_ candidate: UIWindowScene?) {
        guard let scene = applicationScene(candidate) else { return }
        coverWindows.removeValue(forKey: scene.session.persistentIdentifier)?.isHidden = true
    }

    private func applicationScene(_ candidate: UIWindowScene?) -> UIWindowScene? {
        guard let scene = candidate, scene.session.role == .windowApplication else { return nil }
        return scene
    }

    private func coverWindow(for scene: UIWindowScene) -> UIWindow {
        let key = scene.session.persistentIdentifier
        if let existing = coverWindows[key] { return existing }

        let surface = UIColor(Color.yankSurface)
        let host = UIHostingController(rootView: IOSPrivacyCoverView())
        host.view.backgroundColor = surface

        let window = UIWindow(windowScene: scene)
        window.windowLevel = Self.coverWindowLevel
        window.backgroundColor = surface
        window.rootViewController = host
        window.isUserInteractionEnabled = false
        window.isAccessibilityElement = false
        window.accessibilityElementsHidden = true
        window.isHidden = true
        // Lay out the cover before showing its window so its first frame is complete.
        host.view.layoutIfNeeded()

        coverWindows[key] = window
        return window
    }
}
