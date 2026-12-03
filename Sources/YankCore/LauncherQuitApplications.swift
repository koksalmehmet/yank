// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

@MainActor
protocol LauncherApplicationTerminator {
    func terminate() -> Bool
    func forceTerminate() -> Bool
}

enum LauncherQuitApplications {
    static let provider = "quitApplications"

    struct Application: Sendable {
        let processIdentifier: Int32
        let bundleIdentifier: String?
        let bundleURL: URL?
        let name: String
        let isRegular: Bool

        var usageName: String { bundleIdentifier ?? bundleURL?.path ?? name }
    }

    static func rows(for applications: [Application], excluding ownPID: Int32)
        -> [(command: LauncherCommand, app: Application)] {
        let candidates = applications.filter { $0.isRegular && $0.processIdentifier != ownPID && !$0.name.isEmpty }
        let groups = Dictionary(grouping: candidates, by: \.usageName)
        return candidates.map { app in
            let hasStableIdentity = groups[app.usageName]?.count == 1
            let name = hasStableIdentity ? app.usageName : "\(app.usageName)#\(app.processIdentifier)"
            return (
                LauncherCommand(
                    id: .init(provider: provider, name: name), title: "Quit \(app.name)", subtitle: nil,
                    keywords: [app.name], defaultAction: .quit, otherActions: [.forceQuit],
                    hasStableIdentity: hasStableIdentity
                ),
                app
            )
        }
    }

    @MainActor
    static func run(_ action: LauncherCommand.Action, using app: any LauncherApplicationTerminator) -> Bool {
        switch action {
        case .quit: return app.terminate()
        case .forceQuit: return app.forceTerminate()
        default: return false
        }
    }
}
