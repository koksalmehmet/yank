// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit

enum LauncherSetting: String, CaseIterable {
    case darkAppearance, login, haptic, sound, accent, icon, launcher, caret, shortcut
    case keep, expire, apps, clean, remember, spotlight, askHistory, rememberWorkedOnText, forgetApp, forgetTimeRange, tags, short, openFolder, ai, aiHideSecrets
    case keepopen, paste, click, about
    case menuBarStyle, soundCue, capture, backups, clearHistory
    case aiAddress, aiModel, aiKey, aiRemoveKeys, aliases, rowKeys, integrations, appSort, permissions, updates, releaseNotes
    case sync, syncAccount, serverAddress, enrolmentToken, pairingCode, recoveryKey, syncStatus, syncNow
    case waitingClips, addDevice, removeDevice, openWeb, translateTo, learningLanguages
    case smartPaste, forgetPrivateClips, privateClipLifetime
    case mcpAgents
    case appLock, appLockTimeout

    /// The settings the four Settings pages still show.
    private static let shown: Set<LauncherSetting> = [
        .login, .icon, .launcher, .appLock,
        .expire, .apps, .capture, .forgetPrivateClips, .clearHistory, .forgetApp, .forgetTimeRange,
        .ai, .aiHideSecrets, .aiAddress, .aiModel, .aiKey, .aiRemoveKeys, .translateTo, .askHistory, .mcpAgents,
        .addDevice, .removeDevice, .recoveryKey, .syncStatus,
    ]

    var isAvailable: Bool {
        Self.shown.contains(self) && (self != .translateTo || YankTool.ID.translate.isAvailable)
    }

    var name: String {
        switch self {
        case .darkAppearance: "Appearance"
        case .login: "Open at login"
        case .haptic: "Haptic feedback"
        case .sound: "Sound"
        case .accent: "Accent"
        case .icon: "Show in menu bar"
        case .launcher: "Yank key"
        case .caret: "Open snippets with ;"
        case .shortcut: "Open clipboard history"
        case .keep: "History limit"
        case .expire: "Keep clips for"
        case .apps: "Never keep from"
        case .clean: "Clean terminal text"
        case .remember: "Remember where clips come from"
        case .spotlight: "Find clips in Spotlight"
        case .askHistory: "Ask your history"
        case .rememberWorkedOnText: "Remember text Yank works on"
        case .forgetApp: "Forget an app"
        case .forgetTimeRange: "Forget a time range"
        case .tags: "Suggest tags"
        case .short: "Ignore short copies"
        case .openFolder: "Scripts folder"
        case .ai: "Model"
        case .aiHideSecrets: "Hide secrets"
        case .keepopen: "Keep history open"
        case .paste: "Paste automatically"
        case .click: "Click a clip to paste it"
        case .about: "About Yank"
        case .menuBarStyle: "Menu bar icon style"
        case .soundCue: "Sound cue"
        case .capture: "Pause"
        case .backups: "Include history in backups"
        case .clearHistory: "Clear history"
        case .aiAddress: "Base address"
        case .aiModel: "Model name"
        case .aiKey: "API key"
        case .aiRemoveKeys: "Remove saved API keys"
        case .aliases: "Aliases"
        case .rowKeys: "Result keys"
        case .integrations: "What Yank searches"
        case .appSort: "Sort apps"
        case .permissions: "Permissions"
        case .updates: "Check for updates"
        case .releaseNotes: "Release notes"
        case .sync: "Sync method"
        case .syncAccount: "Account"
        case .serverAddress: "Server address"
        case .enrolmentToken: "Enrolment token"
        case .pairingCode: "Pairing code"
        case .recoveryKey: "Recovery key"
        case .syncStatus: "Status"
        case .syncNow: "Sync now"
        case .waitingClips: "Waiting clips"
        case .addDevice: "Add device"
        case .removeDevice: "Remove"
        case .openWeb: "Open Yank on the web"
        case .translateTo: "Translate"
        case .learningLanguages: "I’m learning"
        case .smartPaste: "Smart paste"
        case .forgetPrivateClips: "Forget passwords and one-time codes"
        case .privateClipLifetime: "Forget after"
        case .mcpAgents: "Let AI agents on this Mac use Yank"
        case .appLock: "Require Touch ID"
        case .appLockTimeout: "Require after"
        }
    }

    var keywords: [String] {
        switch self {
        case .darkAppearance: ["dark", "theme", "appearance", "night"]
        case .login: ["startup", "launch on startup"]
        case .haptic: ["vibration", "trackpad"]
        case .sound: ["audio", "silence"]
        case .accent: ["color", "accent"]
        case .icon: ["status", "tray"]
        case .launcher: ["launcher shortcut", "search hotkey", "Yank key"]
        case .caret: ["semicolon", "inline snippets", "caret"]
        case .shortcut: ["paste shortcut", "history hotkey", "clipboard key"]
        case .keep: ["capacity", "maximum clips"]
        case .expire: ["retention", "delete old copies"]
        case .apps: ["password", "privacy", "excluded apps"]
        case .clean: ["plain text", "paste behavior"]
        case .remember: ["source", "origin", "copied from"]
        case .spotlight: ["index clips"]
        case .askHistory: ["history", "question", "memory"]
        case .rememberWorkedOnText: ["memory", "history", "selection", "translate", "grab text", "writing"]
        case .forgetApp: ["memory", "history", "forget", "app", "privacy", "erase"]
        case .forgetTimeRange: ["memory", "history", "forget", "today", "days", "range", "privacy", "erase"]
        case .tags: ["automatic tags"]
        case .short: ["minimum length"]
        case .openFolder: ["scripts", "shell"]
        case .ai: ["assistant", "model"]
        case .aiHideSecrets: ["hide", "secrets", "redact", "privacy"]
        case .keepopen: ["stay open", "click away"]
        case .paste: ["accessibility", "automatic paste"]
        case .click: ["mouse", "double click"]
        case .about: ["version", "website", "links"]
        case .menuBarStyle: ["color", "monochrome", "plain", "status icon"]
        case .soundCue: ["audio", "alert tone"]
        case .capture: ["pause", "resume", "record clipboard"]
        case .backups: ["backup", "restore", "time machine"]
        case .clearHistory: ["delete all clips", "erase clipboard"]
        case .aiAddress: ["ai", "endpoint", "api URL"]
        case .aiModel: ["ai", "language model"]
        case .aiKey: ["ai", "api key", "credentials"]
        case .aiRemoveKeys: ["AI credentials", "keychain"]
        case .aliases: ["rename", "keyword", "prefix"]
        case .rowKeys: ["shortcut", "hotkey", "custom keys"]
        case .integrations: ["search sources", "tools", "apps", "files", "extensions"]
        case .appSort: ["sort", "order", "apps"]
        case .permissions: ["access", "automation", "full disk access", "calendar", "reminders", "notifications"]
        case .updates: ["version", "download", "upgrade", "restart"]
        case .releaseNotes: ["what’s new", "changelog"]
        case .sync: ["iCloud", "provider", "self hosted", "devices"]
        case .syncAccount: ["join", "new account", "enrol"]
        case .serverAddress: ["self hosted", "server", "URL"]
        case .enrolmentToken: ["join", "token"]
        case .pairingCode: ["pair", "join", "code"]
        case .recoveryKey: ["recover", "encryption", "key"]
        case .syncStatus: ["failure", "error", "last synced"]
        case .syncNow: ["retry", "refresh"]
        case .waitingClips: ["held clips", "pending sync"]
        case .addDevice: ["pair", "QR", "second device"]
        case .removeDevice: ["revoke", "disconnect", "change key", "remove device", "remove a device"]
        case .openWeb: ["web", "browser"]
        case .translateTo: ["translation language", "target language"]
        case .learningLanguages: ["learning", "study", "vocabulary", "cefr", "dutch", "translation", "language"]
        case .smartPaste: ["paste format", "Markdown", "CSV"]
        case .forgetPrivateClips: ["OTP", "privacy", "self-destructing clips"]
        case .privateClipLifetime: ["code expiry", "password expiry"]
        case .mcpAgents: ["mcp", "agent", "agents", "claude", "local server"]
        case .appLock: ["lock", "Touch ID", "Face ID", "biometric", "password", "privacy", "security"]
        case .appLockTimeout: ["lock", "Touch ID", "Face ID", "biometric", "password", "timeout", "idle", "after"]
        }
    }

    var place: YankSettingsPlace {
        switch self {
        case .login, .icon, .launcher, .appLock, .darkAppearance, .haptic, .sound, .accent, .menuBarStyle, .soundCue,
             .shortcut, .appLockTimeout, .about, .updates, .releaseNotes:
            .general
        case .expire, .apps, .capture, .forgetPrivateClips, .clearHistory, .forgetApp, .forgetTimeRange, .keep, .clean,
             .remember, .spotlight, .rememberWorkedOnText, .tags, .short, .keepopen, .paste, .click, .backups, .caret,
             .smartPaste, .privateClipLifetime:
            .history
        case .sync, .syncAccount, .serverAddress, .enrolmentToken, .pairingCode, .recoveryKey, .syncStatus,
             .syncNow, .waitingClips, .addDevice, .removeDevice, .openWeb:
            .devices
        case .ai, .aiHideSecrets, .aiAddress, .aiModel, .aiKey, .aiRemoveKeys, .translateTo, .askHistory, .mcpAgents,
             .integrations, .openFolder, .aliases, .rowKeys, .appSort, .permissions, .learningLanguages:
            .commands
        }
    }

    func matches(_ query: String) -> Bool {
        ([name] + keywords).contains { $0.localizedCaseInsensitiveContains(query) }
    }

    @MainActor
    func value(in settings: SettingsManager) -> Bool? {
        switch self {
        case .darkAppearance: settings.launcherDarkAppearance
        case .login: settings.launchAtLogin
        case .haptic: settings.hapticFeedbackEnabled
        case .caret: settings.caretLauncherEnabled
        case .remember: settings.rememberClipSources
        case .spotlight: settings.spotlightIndexingEnabled
        case .askHistory: settings.askYourHistory
        case .rememberWorkedOnText: settings.rememberWorkedOnText
        case .aiHideSecrets: settings.launcherAI.hideSecrets
        case .tags: settings.aiTaggingEnabled
        case .keepopen: settings.keepHistoryWindowOpen
        case .click: settings.clickToPasteInQuickViews
        default: nil
        }
    }

    @MainActor
    func set(_ enabled: Bool, settings: SettingsManager, store: ClipboardStore) -> String? {
        switch self {
        case .darkAppearance:
            settings.setLauncherDarkAppearance(enabled)
        case .login:
            return settings.toggleLaunchAtLogin(enabled)
        case .haptic:
            settings.hapticFeedbackEnabled = enabled
            settings.save()
        case .caret:
            settings.setCaretLauncherEnabled(enabled)
        case .remember:
            settings.setRememberClipSources(enabled)
            store.setRememberClipSources(enabled)
        case .spotlight:
            if enabled && settings.appLockEnabled {
                return "Turn off Lock Yank to index clips in Spotlight."
            }
            settings.setSpotlightIndexingEnabled(enabled)
        case .askHistory:
            settings.setAskYourHistory(enabled)
        case .rememberWorkedOnText:
            settings.setRememberWorkedOnText(enabled)
        case .tags:
            settings.setAITaggingEnabled(enabled)
        case .aiHideSecrets:
            settings.launcherAI.hideSecrets = enabled
        case .keepopen:
            settings.keepHistoryWindowOpen = enabled
            settings.save()
        case .click:
            settings.clickToPasteInQuickViews = enabled
            settings.save()
        default: break
        }
        return nil
    }
}
