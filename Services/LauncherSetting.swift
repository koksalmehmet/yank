// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit

enum LauncherSetting: String, CaseIterable {
    case login, icon, launcher, caret, appLock, appLockTimeout
    case expire, apps, capture, forgetPrivateClips, privateClipLifetime, clearHistory, forgetApp, forgetTimeRange
    case short, autoClear, cleanLinks, rememberClipSources, awakeLidClosed, awakeTellPhone
    case ai, aiHideSecrets, aiAddress, aiModel, aiSpeechModel, aiKey, aiRemoveKeys, translateTo, askHistory, mcpAgents
    case openFolder, integrations
    case aiServiceKind, aiAgent, aiFindAgents
    case dictateOnHold, speechProvider, speechModel, speechLanguage, speechSpeakers, speechVocabulary, speechSwaps, appStyles
    case phonesType, digestOn, digestTime
    case recoveryKey, syncStatus, waitingClips, addDevice, removeDevice, openWeb, paste

    /// The settings the four Settings pages still show.
    private static let shown: Set<LauncherSetting> = [
        .login, .icon, .launcher, .appLock, .appLockTimeout, .privateClipLifetime,
        .expire, .apps, .capture, .forgetPrivateClips, .clearHistory, .forgetApp, .forgetTimeRange,
        .short, .autoClear, .cleanLinks, .rememberClipSources, .awakeLidClosed, .awakeTellPhone,
        .ai, .aiHideSecrets, .aiAddress, .aiModel, .aiSpeechModel, .aiKey, .aiRemoveKeys, .translateTo, .askHistory, .mcpAgents,
        .aiServiceKind, .aiAgent, .aiFindAgents,
        .dictateOnHold, .speechProvider, .speechModel, .speechLanguage, .speechSpeakers, .speechVocabulary, .speechSwaps, .appStyles,
        .phonesType, .digestOn, .digestTime,
        .addDevice, .removeDevice, .recoveryKey, .syncStatus,
    ]

    var isAvailable: Bool {
        Self.shown.contains(self) && (self != .translateTo || YankTool.ID.translate.isAvailable)
    }

    /// The heading a setting's row sits under: the keep-awake switches under "While awake", the rest under "Settings".
    var groupTitle: String {
        switch self {
        case .awakeLidClosed, .awakeTellPhone: "While awake"
        default: "Settings"
        }
    }

    var name: String {
        switch self {
        case .login: "Open at login"
        case .icon: "Show in menu bar"
        case .launcher: "Yank key"
        case .caret: "Open snippets with ;"
        case .expire: "Keep clips for"
        case .short: "Minimum text length"
        case .autoClear: "Clear the Mac clipboard after"
        case .cleanLinks: "Clean links when copied"
        case .rememberClipSources: "Remember where clips come from"
        case .awakeLidClosed: "Keep working with the lid closed, on power"
        case .awakeTellPhone: "Tell my iPhone when it ends or stalls"
        case .apps: "Excluded apps"
        case .askHistory: "Ask your history"
        case .forgetApp: "Forget an app"
        case .forgetTimeRange: "Forget a time range"
        case .openFolder: "Scripts folder"
        case .ai: "AI provider"
        case .aiHideSecrets: "Hide secrets"
        case .paste: "Paste automatically"
        case .capture: "Pause clipboard history"
        case .clearHistory: "Clear history"
        case .aiAddress: "Base address"
        case .aiModel: "Model name"
        case .aiSpeechModel: "Provider speech model"
        case .aiKey: "API key"
        case .aiRemoveKeys: "Remove saved API keys"
        case .integrations: "What Yank searches"
        case .recoveryKey: "Recovery key"
        case .syncStatus: "Status"
        case .waitingClips: "Waiting clips"
        case .addDevice: "Add device"
        case .removeDevice: "Remove"
        case .openWeb: "Open Yank on the web"
        case .translateTo: "Translation language"
        case .forgetPrivateClips: "Keep private clips briefly"
        case .privateClipLifetime: "Delete private clips after"
        case .mcpAgents: "Let AI agents on this Mac use Yank"
        case .appLock: "Require Touch ID"
        case .appLockTimeout: "Lock after"
        case .aiServiceKind: "Talks to"
        case .aiAgent: "Agent"
        case .aiFindAgents: "Find your agents again"
        case .dictateOnHold: "Hold the Yank key to dictate"
        case .speechModel: "Speech model"
        case .speechProvider: "Use my provider for speech"
        case .speechLanguage: "Speech language"
        case .speechSpeakers: "Tell speakers apart in meetings"
        case .speechVocabulary: "Words to spell right"
        case .speechSwaps: "Words to swap"
        case .appStyles: "Writing style for an app"
        case .phonesType: "Let my phones type here"
        case .digestOn: "Daily digest"
        case .digestTime: "Show digest from"
        }
    }

    var keywords: [String] {
        switch self {
        case .login: ["startup", "launch on startup"]
        case .icon: ["status", "tray"]
        case .launcher: ["launcher shortcut", "search hotkey", "Yank key"]
        case .caret: ["semicolon", "inline snippets", "caret"]
        case .expire: ["retention", "history limit", "delete old copies"]
        case .short: ["minimum length", "ignore short copies", "characters", "clipboard"]
        case .autoClear: ["clear clipboard", "auto clear", "erase clipboard", "passwords", "timer", "wipe"]
        case .rememberClipSources: ["clip sources", "links", "URLs", "file paths", "locations", "privacy"]
        case .cleanLinks: ["tracking", "utm", "fbclid", "strip", "parameters", "privacy", "link"]
        case .awakeLidClosed: ["keep awake", "clamshell", "sleep", "agent", "lid"]
        case .awakeTellPhone: ["keep awake", "notify", "alert", "agent", "phone", "finished", "stalled"]
        case .apps: ["password", "privacy", "never keep copies from"]
        case .askHistory: ["history", "question", "memory"]
        case .forgetApp: ["memory", "history", "forget", "app", "privacy", "erase"]
        case .forgetTimeRange: ["memory", "history", "forget", "today", "days", "range", "privacy", "erase"]
        case .openFolder: ["scripts", "shell"]
        case .ai: ["assistant", "model"]
        case .aiHideSecrets: ["hide", "secrets", "redact", "privacy"]
        case .paste: ["accessibility", "automatic paste"]
        case .capture: ["pause", "resume", "record clipboard"]
        case .clearHistory: ["delete all clips", "erase clipboard"]
        case .aiAddress: ["ai", "endpoint", "api URL"]
        case .aiModel: ["ai", "language model"]
        case .aiSpeechModel: ["speech", "transcription", "model"]
        case .aiKey: ["ai", "api key", "credentials"]
        case .aiRemoveKeys: ["AI credentials", "keychain"]
        case .integrations: ["search sources", "tools", "apps", "files", "extensions"]
        case .recoveryKey: ["recover", "encryption", "key"]
        case .syncStatus: ["failure", "error", "last synced"]
        case .waitingClips: ["held clips", "pending sync"]
        case .addDevice: ["sync", "pair", "QR", "second device"]
        case .removeDevice: ["revoke", "disconnect", "change key", "remove device", "remove a device"]
        case .openWeb: ["web", "browser"]
        case .translateTo: ["translation language", "target language"]
        case .forgetPrivateClips: ["passwords", "one-time codes", "OTP", "privacy", "self-destructing clips"]
        case .privateClipLifetime: ["code expiry", "password expiry"]
        case .mcpAgents: ["mcp", "agent", "agents", "claude", "local server"]
        case .appLock: ["lock", "Touch ID", "Face ID", "biometric", "password", "privacy", "security"]
        case .appLockTimeout: ["lock", "Touch ID", "Face ID", "biometric", "password", "timeout", "idle", "after"]
        case .aiServiceKind: ["ai", "provider", "own service", "agent", "claude code", "codex"]
        case .aiAgent: ["ai", "claude code", "codex", "provider"]
        case .aiFindAgents: ["ai", "claude code", "codex", "locate", "scan"]
        case .dictateOnHold: ["dictation", "speech", "voice", "microphone", "talk", "hold", "type by voice"]
        case .speechProvider: ["speech", "cloud", "transcription", "dictation"]
        case .speechModel: ["dictation", "speech", "voice", "download", "parakeet", "whisper", "transcribe"]
        case .speechLanguage: ["dictation", "speech", "voice", "language", "transcribe"]
        case .speechSpeakers: ["meeting", "speakers", "diarize", "who spoke", "labels", "transcript"]
        case .speechVocabulary: ["dictation", "speech", "vocabulary", "names", "terms", "sounds like", "spelling"]
        case .speechSwaps: ["dictation", "speech", "replace", "replacements", "swap words"]
        case .appStyles: ["dictation", "speech", "tone", "formal", "casual", "concise", "word for word", "per app"]
        case .phonesType: ["type on computer", "iphone", "phone", "keyboard", "dictation", "remote"]
        case .digestOn: ["morning", "digest", "summary", "this morning", "daily"]
        case .digestTime: ["morning", "digest", "time", "daily"]
        }
    }

    var place: YankSettingsPlace {
        switch self {
        case .login, .icon, .launcher, .appLock, .appLockTimeout, .dictateOnHold, .speechProvider, .speechModel, .speechLanguage,
             .speechSpeakers, .speechVocabulary, .speechSwaps, .appStyles, .phonesType:
            .general
        case .expire, .apps, .capture, .forgetPrivateClips, .clearHistory, .forgetApp, .forgetTimeRange, .paste,
             .caret, .privateClipLifetime, .short, .autoClear, .cleanLinks, .rememberClipSources:
            .history
        case .recoveryKey, .syncStatus, .waitingClips, .addDevice, .removeDevice, .openWeb:
            .devices
        case .ai, .aiHideSecrets, .aiAddress, .aiModel, .aiSpeechModel, .aiKey, .aiRemoveKeys, .translateTo, .askHistory, .mcpAgents,
             .integrations, .openFolder, .awakeLidClosed, .awakeTellPhone, .aiServiceKind, .aiAgent, .aiFindAgents,
             .digestOn, .digestTime:
            .commands
        }
    }

    func matches(_ query: String) -> Bool {
        ([name] + keywords).contains { $0.localizedCaseInsensitiveContains(query) }
    }

    @MainActor
    func value(in settings: SettingsManager) -> Bool? {
        switch self {
        case .login: settings.launchAtLogin
        case .caret: settings.caretLauncherEnabled
        case .askHistory: settings.askYourHistory
        case .aiHideSecrets: settings.launcherAI.hideSecrets
        case .speechProvider: settings.launcherAI.speechProvider == nil ? nil : settings.launcherAI.useProviderForSpeech
        case .cleanLinks: settings.cleanLinks
        case .awakeLidClosed: settings.awakeLidClosed
        case .awakeTellPhone: settings.awakeTellPhone
        default: nil
        }
    }

    @MainActor
    func set(_ enabled: Bool, settings: SettingsManager) -> String? {
        switch self {
        case .login:
            return settings.toggleLaunchAtLogin(enabled)
        case .caret:
            settings.setCaretLauncherEnabled(enabled)
        case .askHistory:
            settings.setAskYourHistory(enabled)
        case .aiHideSecrets:
            settings.launcherAI.hideSecrets = enabled
        case .speechProvider:
            guard settings.launcherAI.speechProvider != nil else { return "Set up your speech provider in Commands first." }
            settings.launcherAI.useProviderForSpeech = enabled
        case .cleanLinks:
            settings.setCleanLinks(enabled)
        case .awakeLidClosed:
            settings.awakeLidClosed = enabled
            settings.save()
        case .awakeTellPhone:
            settings.awakeTellPhone = enabled
            settings.save()
        default: break
        }
        return nil
    }
}
