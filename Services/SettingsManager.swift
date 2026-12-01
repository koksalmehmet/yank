// SPDX-FileCopyrightText: 2026 Samir Patil and the Buffer contributors
// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only AND MIT

import AppKit
import Foundation
import ServiceManagement
import Observation

/// How the menu bar icon is drawn. Local to this Mac and never synced.
enum MenuBarIconStyle: String, CaseIterable, Hashable, Identifiable, Sendable {
    /// The full-colour brand mark.
    case color
    /// A single-colour mark that follows the menu bar's text colour.
    case plain

    var id: String { rawValue }

    /// The saved style, or the colour default when nothing valid is saved.
    static func initialStyle(storedRawValue: String?) -> MenuBarIconStyle {
        storedRawValue.flatMap(MenuBarIconStyle.init(rawValue:)) ?? .color
    }
}

@MainActor
@Observable
final class SettingsManager {
    static let shared = SettingsManager()
    
    private let defaults = UserDefaults.standard
    let launcherAI = LauncherAISettings()
    enum SetupKind { case fresh, updating }

    private(set) var pendingYankSetup: SetupKind?
    private static let completedSetupKey = "yankWindowSetupVersion"
    private static let setupSchema = "2"
    private static let migratedSettingsKey = "yankWindowSettingsMigrated"
    private static let welcomeSeenKey = "yankWelcomeSeen"
    
    private let hotkeyModifiersKey = "hotkeyModifiers"
    private let hotkeyKeyCodeKey = "hotkeyKeyCode"
    private let launcherShortcutKey = "launcherShortcut"
    static let toolDidChange = Notification.Name("yankToolDidChange")

    private let toolsEnabledKey = "toolsEnabled"
    private static let pendingFirstRunKey = "yankWindowFirstRunPending"
    private static let legacyFirstRunKey = "homeFirstRunPending"
    private let launcherIntegrationsKey = "launcherIntegrations"
    private let caretLauncherEnabledKey = "caretLauncherEnabled"
    private let excludedBundleIDsKey = "excludedBundleIDs"
    private let minCaptureLengthKey = "minCaptureLength"
    private let showMenuBarIconKey = "showMenuBarIcon"
    private let menuBarIconStyleKey = "menuBarIconStyle"
    private let capturePausedKey = "capturePaused"
    private let keepHistoryWindowOpenKey = "keepHistoryWindowOpen"
    private let aiTaggingEnabledKey = "aiTaggingEnabled"
    private let rememberClipSourcesKey = "rememberClipSources"
    private let askYourHistoryKey = "askYourHistory"
    private let rememberWorkedOnTextKey = "rememberWorkedOnText"
    private let clickToPasteInQuickViewsKey = "clickToPasteInQuickViews"
    private let cleanPasteModeKey = "cleanPasteMode"
    private let cleanPasteAppsKey = "cleanPasteApps"
    private let smartPasteKey = "smartPaste"
    private let forgetPrivateClipsKey = "forgetPrivateClips"
    private let privateClipLifetimeKey = "privateClipLifetime"
    private let hapticFeedbackKey = "hapticFeedback"
    private let soundEffectsKey = "soundEffects"
    private let soundEffectChoiceKey = "soundEffectChoice"
    private let mcpServerEnabledKey = "mcpServerEnabled"

    var appLockEnabled: Bool = SettingsDefaults.appLockEnabled
    var appLockTimeout: AppLockTimeout = SettingsDefaults.appLockTimeout

    var hotkeyModifiers: HotkeyModifiers
    var hotkeyKeyCode: UInt16
    private(set) var launcherShortcut: ShortcutCandidate?
    private(set) var caretLauncherEnabled = false
    private(set) var mcpServerEnabled = false
    private(set) var launcherAppSortOrder = SettingsDefaults.launcherAppSortOrder
    private static let translationLanguageKey = "launcherTranslationLanguage"
    private(set) var translationLanguage: String? = UserDefaults.standard.string(forKey: translationLanguageKey)
    private static let learningLanguagesKey = "launcherLearningLanguages"
    private(set) var learningLanguages: Set<String> = Set(UserDefaults.standard.stringArray(forKey: learningLanguagesKey) ?? [])

    func setTranslationLanguage(_ identifier: String?) {
        translationLanguage = identifier
        defaults.set(identifier, forKey: Self.translationLanguageKey)
    }

    func setLearningLanguages(_ identifiers: Set<String>) {
        learningLanguages = identifiers
        defaults.set(identifiers.sorted(), forKey: Self.learningLanguagesKey)
    }

    func toggleLearningLanguage(_ identifier: String) {
        var updated = learningLanguages
        if updated.contains(identifier) {
            updated.remove(identifier)
        } else {
            updated.insert(identifier)
        }
        setLearningLanguages(updated)
    }

    func isLearningLanguage(_ target: Locale.Language) -> Bool {
        guard let code = target.languageCode?.identifier.lowercased() else { return false }
        if code == "nl" { return true }
        return learningLanguages.contains {
            Locale.Language(identifier: $0).languageCode?.identifier.lowercased() == code
        }
    }

    var clipboardShortcut: ShortcutCandidate {
        ShortcutCandidate(keyCode: hotkeyKeyCode, modifiers: hotkeyModifiers)
    }

    var launchAtLogin: Bool = false

    /// Value plus stamp in one place, so the limit can never move without its stamp. The
    /// choose-versus-adopt rule lives in `SyncedHistoryLimit` and is shared with iOS.
    private var syncedHistoryLimit = SyncedHistoryLimit(historyLimit: SettingsDefaults.historyLimit)

    var historyLimit: HistoryLimit { syncedHistoryLimit.historyLimit }
    /// When the history limit was last chosen. `distantPast` means "never explicitly chosen on
    /// this device", which lets any device that has made a real choice win the first sync
    /// without silently resizing anyone's history on upgrade.
    var historyLimitUpdatedAt: Date { syncedHistoryLimit.updatedAt }
    var syncedSettings: SyncedSettings { syncedHistoryLimit.current }

    var excludedBundleIDs: Set<String> = []

    /// Zero disables the minimum capture length.
    var minCaptureLength: Int = 0

    /// Auto-delete window in minutes (0 = keep forever). Synced: expiry mints tombstones that
    /// propagate, so the window must be one account-wide choice.
    var retentionMinutes: Int { syncedHistoryLimit.current.retentionMinutes ?? SettingsDefaults.retentionMinutes }

    /// Hiding the menu bar icon leaves the global hotkey active.
    var showMenuBarIcon: Bool = true

    var menuBarIconStyle: MenuBarIconStyle = .color

    /// The capture pause is device-local and survives relaunch.
    private(set) var capturePaused: Bool = false

    var keepHistoryWindowOpen: Bool = false

    var aiTaggingEnabled: Bool = false

    var clickToPasteInQuickViews: Bool = true

    var cleanPasteMode: CleanPasteMode = .off
    var cleanPasteApps: Set<String> = []
    var smartPaste = true
    var forgetPrivateClips = false
    var privateClipLifetime: ClipLifetime = .oneMinute

    var cleanPastePolicy: CleanPastePolicy {
        CleanPastePolicy(mode: cleanPasteMode, apps: cleanPasteApps)
    }

    /// Haptics do nothing on Macs without a Force Touch trackpad.
    var hapticFeedbackEnabled: Bool = true

    var soundEffectsEnabled: Bool = false
    var soundEffectChoice: SoundEffectChoice = .defaultChoice

    /// Whether captured clips are pushed into system-wide Core Spotlight. Off by default —
    /// clipboard history can hold secrets, so system-wide indexing is opt-in.
    var spotlightIndexingEnabled: Bool = false
    private(set) var rememberClipSources = true
    private(set) var askYourHistory = true
    private(set) var rememberWorkedOnText = true
    private(set) var syncRoute: SyncRoute = .off
    var syncEnabled: Bool { syncRoute == .icloud }

    var themeID: String = SettingsDefaults.themeID

    private var toolsEnabled: [String: Bool] = [:]
    private var launcherIntegrations: [String: Bool] = [:]


    var captureSettings: CaptureSettings {
        CaptureSettings(
            historyLimit: historyLimit.rawValue,
            retentionMinutes: retentionMinutes,
            minCaptureLength: minCaptureLength,
            excludedBundleIDs: excludedBundleIDs,
            privateClipLifetime: forgetPrivateClips ? privateClipLifetime : nil
        )
    }

    var feedbackSettings: FeedbackSettings {
        FeedbackSettings(
            soundEffectsEnabled: soundEffectsEnabled,
            hapticFeedbackEnabled: hapticFeedbackEnabled,
            soundEffectChoice: soundEffectChoice
        )
    }

    private init() {
        let defaultMods = HotkeyModifiers(shift: true, command: true, option: false, control: false)
        let defaultKeyCode: UInt16 = 9  // V key
        
        if let savedMods = defaults.array(forKey: hotkeyModifiersKey) as? [String] {
            self.hotkeyModifiers = HotkeyModifiers(from: savedMods)
        } else {
            self.hotkeyModifiers = defaultMods
        }
        
        let savedKeyCode = defaults.object(forKey: hotkeyKeyCodeKey) as? Int
        self.hotkeyKeyCode = savedKeyCode.flatMap(UInt16.init(exactly:)) ?? defaultKeyCode
        if let savedLauncher = defaults.dictionary(forKey: launcherShortcutKey),
           let storedCode = savedLauncher["keyCode"] as? Int, let keyCode = UInt16(exactly: storedCode),
           let modifiers = savedLauncher["modifiers"] as? [String], !modifiers.isEmpty {
            self.launcherShortcut = ShortcutCandidate(keyCode: keyCode, modifiers: HotkeyModifiers(from: modifiers))
        }
        self.caretLauncherEnabled = defaults.bool(forKey: caretLauncherEnabledKey)
        self.mcpServerEnabled = defaults.bool(forKey: mcpServerEnabledKey)
        self.launcherAppSortOrder = defaults.string(forKey: SettingsKeys.launcherAppSortOrder)
            .flatMap(LauncherAppSortOrder.init(rawValue:)) ?? SettingsDefaults.launcherAppSortOrder

        self.launchAtLogin = SMAppService.mainApp.status == .enabled
        
        let rawLimit = defaults.integer(forKey: SettingsKeys.historyLimit)
        self.syncedHistoryLimit = SyncedHistoryLimit(
            historyLimit: HistoryLimit(rawValue: rawLimit) ?? SettingsDefaults.historyLimit,
            retentionMinutes: SettingsDefaults.storedRetentionMinutes(in: defaults),
            updatedAt: defaults.object(forKey: SettingsKeys.historyLimitUpdatedAt) as? Date
                ?? .distantPast
        )

        let hasCaptureDefaults = defaults.object(forKey: excludedBundleIDsKey) != nil
        let hasPriorInstall = hasCaptureDefaults || savedKeyCode != nil || launcherShortcut != nil
        pendingYankSetup = Self.setupKind(in: defaults, hasPriorInstall: hasPriorInstall)
        if pendingYankSetup == .fresh { defaults.set(true, forKey: Self.pendingFirstRunKey) }
        if !hasCaptureDefaults {
            self.excludedBundleIDs = Set(suggestedExclusions.map(\.bundleID))
            defaults.set(Array(excludedBundleIDs).sorted(), forKey: excludedBundleIDsKey)
        } else {
            self.excludedBundleIDs = Set(defaults.stringArray(forKey: excludedBundleIDsKey) ?? [])
        }
        self.minCaptureLength = defaults.integer(forKey: minCaptureLengthKey)
        self.showMenuBarIcon = defaults.object(forKey: showMenuBarIconKey) as? Bool ?? true
        self.menuBarIconStyle = MenuBarIconStyle.initialStyle(
            storedRawValue: defaults.string(forKey: menuBarIconStyleKey)
        )
        self.capturePaused = defaults.bool(forKey: capturePausedKey)
        self.keepHistoryWindowOpen = defaults.object(forKey: keepHistoryWindowOpenKey) as? Bool ?? false
        self.aiTaggingEnabled = defaults.bool(forKey: aiTaggingEnabledKey)
        self.clickToPasteInQuickViews =
            defaults.object(forKey: clickToPasteInQuickViewsKey) as? Bool ?? true
        self.cleanPasteMode = CleanPasteMode(rawValue: defaults.string(forKey: cleanPasteModeKey) ?? "") ?? .off
        self.cleanPasteApps = Set(defaults.stringArray(forKey: cleanPasteAppsKey) ?? [])
        self.smartPaste = defaults.object(forKey: smartPasteKey) as? Bool ?? true
        self.forgetPrivateClips = defaults.bool(forKey: forgetPrivateClipsKey)
        self.privateClipLifetime = ClipLifetime(rawValue: defaults.integer(forKey: privateClipLifetimeKey)) ?? .oneMinute
        self.hapticFeedbackEnabled = defaults.object(forKey: hapticFeedbackKey) as? Bool ?? true
        self.soundEffectsEnabled = defaults.object(forKey: soundEffectsKey) as? Bool ?? false
        self.soundEffectChoice =
            SoundEffectChoice(rawValue: defaults.string(forKey: soundEffectChoiceKey) ?? "")
            ?? .defaultChoice
        self.spotlightIndexingEnabled = defaults.bool(forKey: SettingsKeys.spotlightIndexing)
        self.rememberClipSources = defaults.object(forKey: rememberClipSourcesKey) as? Bool ?? true
        self.askYourHistory = defaults.object(forKey: askYourHistoryKey) as? Bool ?? true
        self.rememberWorkedOnText = defaults.object(forKey: rememberWorkedOnTextKey) as? Bool ?? true
        self.syncRoute = SyncRoute(
            stored: defaults.string(forKey: SettingsKeys.syncRoute),
            legacyICloudEnabled: defaults.object(forKey: SettingsKeys.syncEnabled) as? Bool ?? SettingsDefaults.syncEnabled
        )
        self.themeID = defaults.string(forKey: SettingsKeys.themeID) ?? SettingsDefaults.themeID
        self.appLockEnabled = defaults.bool(forKey: SettingsKeys.appLockEnabled)
        if self.appLockEnabled && self.spotlightIndexingEnabled {
            self.spotlightIndexingEnabled = false
            defaults.set(false, forKey: SettingsKeys.spotlightIndexing)
        }
        let storedLockTimeout = defaults.object(forKey: SettingsKeys.appLockTimeoutSeconds) as? Int
        self.appLockTimeout = AppLockTimeout(storedSeconds: storedLockTimeout)
        self.launcherIntegrations = defaults.dictionary(forKey: launcherIntegrationsKey) as? [String: Bool] ?? [:]
        self.toolsEnabled = defaults.dictionary(forKey: toolsEnabledKey) as? [String: Bool] ?? [:]
    }

    func save() {
        defaults.set(hotkeyModifiers.toArray(), forKey: hotkeyModifiersKey)
        defaults.set(Int(hotkeyKeyCode), forKey: hotkeyKeyCodeKey)
        defaults.set(historyLimit.rawValue, forKey: SettingsKeys.historyLimit)
        defaults.set(historyLimitUpdatedAt, forKey: SettingsKeys.historyLimitUpdatedAt)
        defaults.set(Array(excludedBundleIDs).sorted(), forKey: excludedBundleIDsKey)
        defaults.set(minCaptureLength, forKey: minCaptureLengthKey)
        defaults.set(retentionMinutes, forKey: SettingsKeys.retentionMinutes)
        defaults.set(showMenuBarIcon, forKey: showMenuBarIconKey)
        defaults.set(menuBarIconStyle.rawValue, forKey: menuBarIconStyleKey)
        defaults.set(capturePaused, forKey: capturePausedKey)
        defaults.set(keepHistoryWindowOpen, forKey: keepHistoryWindowOpenKey)
        defaults.set(aiTaggingEnabled, forKey: aiTaggingEnabledKey)
        defaults.set(clickToPasteInQuickViews, forKey: clickToPasteInQuickViewsKey)
        defaults.set(cleanPasteMode.rawValue, forKey: cleanPasteModeKey)
        defaults.set(cleanPasteApps.sorted(), forKey: cleanPasteAppsKey)
        defaults.set(smartPaste, forKey: smartPasteKey)
        defaults.set(forgetPrivateClips, forKey: forgetPrivateClipsKey)
        defaults.set(privateClipLifetime.rawValue, forKey: privateClipLifetimeKey)
        defaults.set(hapticFeedbackEnabled, forKey: hapticFeedbackKey)
        defaults.set(soundEffectsEnabled, forKey: soundEffectsKey)
        defaults.set(soundEffectChoice.rawValue, forKey: soundEffectChoiceKey)
        defaults.set(spotlightIndexingEnabled, forKey: SettingsKeys.spotlightIndexing)
        defaults.set(askYourHistory, forKey: askYourHistoryKey)
        defaults.set(rememberWorkedOnText, forKey: rememberWorkedOnTextKey)
        defaults.set(syncRoute.rawValue, forKey: SettingsKeys.syncRoute)
        defaults.set(syncEnabled, forKey: SettingsKeys.syncEnabled)
        defaults.set(themeID, forKey: SettingsKeys.themeID)
        defaults.set(appLockEnabled, forKey: SettingsKeys.appLockEnabled)
        defaults.set(appLockTimeout.rawValue, forKey: SettingsKeys.appLockTimeoutSeconds)
        // Posting on every save is fine: the store's `captureSettings` setter no-ops
        // when the capture-relevant fields are unchanged.
        NotificationCenter.default.post(name: .yankCaptureSettingsChanged, object: nil)
    }


    var launcherDarkAppearance: Bool {
        (NSApp.appearance ?? NSApp.effectiveAppearance).bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    }

    var launcherAppearanceOverride: Bool? { defaults.object(forKey: "launcherDarkAppearance") as? Bool }

    func applyLauncherAppearance() {
        guard let dark = launcherAppearanceOverride else { return }
        NSApp.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    }

    func setLauncherDarkAppearance(_ dark: Bool) {
        defaults.set(dark, forKey: "launcherDarkAppearance")
        applyLauncherAppearance()
    }

    func restoreLauncherAppearance(_ dark: Bool?, appearance: NSAppearance?) {
        if let dark {
            defaults.set(dark, forKey: "launcherDarkAppearance")
        } else {
            defaults.removeObject(forKey: "launcherDarkAppearance")
        }
        NSApp.appearance = appearance
    }

    func setShowMenuBarIcon(_ value: Bool) {
        showMenuBarIcon = value
        save()
        NotificationCenter.default.post(name: .yankMenuBarVisibilityChanged, object: nil)
    }

    func setMenuBarIconStyle(_ value: MenuBarIconStyle) {
        menuBarIconStyle = value
        save()
        NotificationCenter.default.post(name: .yankMenuBarIconStyleChanged, object: nil)
    }

    func setCapturePaused(_ value: Bool) {
        guard value != capturePaused else { return }
        capturePaused = value
        save()
        NotificationCenter.default.post(name: Self.toolDidChange, object: YankTool.ID.clipboard)
    }

    func setSpotlightIndexingEnabled(_ value: Bool) {
        if value && appLockEnabled {
            spotlightIndexingEnabled = false
            save()
            NotificationCenter.default.post(name: .yankSpotlightIndexingChanged, object: nil)
            return
        }
        spotlightIndexingEnabled = value
        save()
        NotificationCenter.default.post(name: .yankSpotlightIndexingChanged, object: nil)
    }

    func setAskYourHistory(_ value: Bool) {
        askYourHistory = value
        save()
        NotificationCenter.default.post(name: .yankHistoryMemoryChanged, object: nil)
    }

    func setRememberWorkedOnText(_ value: Bool) {
        rememberWorkedOnText = value
        save()
        NotificationCenter.default.post(name: .yankHistoryMemoryChanged, object: nil)
    }

    func setRememberClipSources(_ value: Bool) {
        rememberClipSources = value
        defaults.set(value, forKey: rememberClipSourcesKey)
    }

    func setAITaggingEnabled(_ value: Bool) {
        aiTaggingEnabled = value
        save()
        NotificationCenter.default.post(name: .yankAITaggingChanged, object: nil)
    }

    func setAppLockEnabled(_ value: Bool) {
        appLockEnabled = value
        let clearedSpotlight = value && spotlightIndexingEnabled
        if clearedSpotlight {
            spotlightIndexingEnabled = false
        }
        save()
        AppLockController.shared.applySettings(enabled: value, timeout: appLockTimeout)
        if clearedSpotlight {
            NotificationCenter.default.post(name: .yankSpotlightIndexingChanged, object: nil)
        }
    }

    func setAppLockTimeout(_ value: AppLockTimeout) {
        appLockTimeout = value
        save()
        AppLockController.shared.applySettings(enabled: appLockEnabled, timeout: value)
    }

    func setHistoryLimit(_ value: HistoryLimit) {
        guard syncedHistoryLimit.choose(value) else { return }
        save()
        NotificationCenter.default.post(name: .yankSyncedSettingsChanged, object: nil)
    }

    func setRetentionMinutes(_ value: Int) {
        guard syncedHistoryLimit.chooseRetentionMinutes(value) else { return }
        save()
        NotificationCenter.default.post(name: .yankSyncedSettingsChanged, object: nil)
    }

    /// A history-limit change adopted from another device. Stays silent on
    /// `.yankSyncedSettingsChanged` so the value is not echoed back where it came from.
    /// `save()` still posts `.yankCaptureSettingsChanged`, which is what re-applies retention.
    func adoptHistoryLimit(_ settings: SyncedSettings) {
        syncedHistoryLimit.adopt(settings)
        save()
    }

    func setSyncEnabled(_ value: Bool) {
        guard syncRoute != .yourServer else { return }
        setSyncRoute(value ? .icloud : .off)
        NotificationCenter.default.post(name: .yankSyncPreferenceChanged, object: nil)
    }

    func setSyncRoute(_ route: SyncRoute) {
        syncRoute = route
        save()
    }

    func setThemeID(_ value: String) {
        themeID = value
        save()
    }



    func isToolEnabled(_ id: YankTool.ID) -> Bool {
        guard id.isAvailable else { return false }
        let tool = YankTool.tool(id)
        switch tool.storage {
        case .capturePause: return !capturePaused
        case .launcherIntegrations: return launcherIntegrations[id.rawValue] ?? tool.defaultEnabled
        case .tools: return toolsEnabled[id.rawValue] ?? tool.defaultEnabled
        }
    }

    func setToolEnabled(_ id: YankTool.ID, enabled: Bool) {
        guard id.isAvailable, enabled != isToolEnabled(id) else { return }
        switch YankTool.tool(id).storage {
        case .capturePause:
            setCapturePaused(!enabled)
            return
        case .launcherIntegrations:
            launcherIntegrations[id.rawValue] = enabled
            defaults.set(launcherIntegrations, forKey: launcherIntegrationsKey)
        case .tools:
            toolsEnabled[id.rawValue] = enabled
            defaults.set(toolsEnabled, forKey: toolsEnabledKey)
        }
        NotificationCenter.default.post(name: Self.toolDidChange, object: id)
    }

    func isLauncherIntegrationEnabled(_ integration: LauncherIntegration) -> Bool {
        isToolEnabled(integration.toolID)
    }

    static func setupKind(in defaults: UserDefaults, hasPriorInstall: Bool) -> SetupKind? {
        if let completed = defaults.string(forKey: completedSetupKey) {
            return completed == setupSchema ? nil : .updating
        }
        if defaults.bool(forKey: pendingFirstRunKey) { return .fresh }
        let hasLegacyInstall = defaults.bool(forKey: welcomeSeenKey) || defaults.bool(forKey: legacyFirstRunKey)
            || defaults.string(forKey: UpdateService.highestInstalledKey) != nil
        return hasPriorInstall || hasLegacyInstall ? .updating : .fresh
    }

    static func saveSetupCompletion(in defaults: UserDefaults) {
        defaults.set(true, forKey: migratedSettingsKey)
        defaults.set(setupSchema, forKey: completedSetupKey)
        defaults.set(true, forKey: welcomeSeenKey)
        defaults.removeObject(forKey: pendingFirstRunKey)
        defaults.removeObject(forKey: legacyFirstRunKey)
    }

    static func migrateLegacyRetention(_ history: inout SyncedHistoryLimit, in defaults: UserDefaults) {
        guard defaults.object(forKey: SettingsKeys.legacyRetentionDays) != nil else { return }
        guard let legacy = SettingsDefaults.legacyRetentionMinutes(in: defaults) else {
            Log.app.warning("Could not migrate the old clipboard retention window.")
            return
        }
        let current = history.current.retentionMinutes ?? legacy
        let longer = current == 0 || legacy == 0 ? 0 : max(current, legacy)
        history.chooseRetentionMinutes(longer, at: history.updatedAt)
        defaults.set(longer, forKey: SettingsKeys.retentionMinutes)
        defaults.removeObject(forKey: SettingsKeys.legacyRetentionDays)
    }

    func prepareYankWindowUpgrade() {
        guard pendingYankSetup == .updating, !defaults.bool(forKey: Self.migratedSettingsKey) else { return }
        Self.migrateLegacyRetention(&syncedHistoryLimit, in: defaults)
        restoreLauncherAppearance(nil, appearance: nil)
        if launchAtLogin { toggleLaunchAtLogin(false) }
        showMenuBarIcon = true
        menuBarIconStyle = .color
        capturePaused = false
        keepHistoryWindowOpen = false
        aiTaggingEnabled = false
        rememberClipSources = true
        defaults.set(rememberClipSources, forKey: rememberClipSourcesKey)
        rememberWorkedOnText = true
        defaults.set(rememberWorkedOnText, forKey: rememberWorkedOnTextKey)
        clickToPasteInQuickViews = true
        cleanPasteMode = .off
        cleanPasteApps = []
        minCaptureLength = 0
        hapticFeedbackEnabled = true
        soundEffectsEnabled = false
        soundEffectChoice = .defaultChoice
        spotlightIndexingEnabled = false
        caretLauncherEnabled = false
        defaults.set(caretLauncherEnabled, forKey: caretLauncherEnabledKey)
        mcpServerEnabled = false
        defaults.set(mcpServerEnabled, forKey: mcpServerEnabledKey)
        themeID = SettingsDefaults.themeID
        launcherAI.provider = .off
        launcherAI.hideSecrets = true
        toolsEnabled = [:]
        defaults.set(toolsEnabled, forKey: toolsEnabledKey)
        launcherIntegrations = [:]
        defaults.set(launcherIntegrations, forKey: launcherIntegrationsKey)
        save()
        defaults.set(true, forKey: Self.migratedSettingsKey)
    }

    func finishYankSetup(launcher: ShortcutCandidate, clipboard: ShortcutCandidate) {
        launcherShortcut = launcher
        writeLauncherShortcut(launcher)
        hotkeyKeyCode = clipboard.keyCode
        hotkeyModifiers = clipboard.modifiers
        save()
        Self.saveSetupCompletion(in: defaults)
        pendingYankSetup = nil
        setToolEnabled(.launcher, enabled: true)
    }

    func setHotkey(keyCode: UInt16, modifiers: HotkeyModifiers) {
        hotkeyKeyCode = keyCode
        hotkeyModifiers = modifiers
        save()
        NotificationCenter.default.post(name: .yankHotkeyChanged, object: nil)
    }

    func setLauncherShortcut(_ shortcut: ShortcutCandidate?) {
        launcherShortcut = shortcut
        writeLauncherShortcut(shortcut)
        NotificationCenter.default.post(name: .yankLauncherHotkeyChanged, object: nil)
    }

    private func writeLauncherShortcut(_ shortcut: ShortcutCandidate?) {
        if let shortcut {
            defaults.set(
                ["keyCode": Int(shortcut.keyCode), "modifiers": shortcut.modifiers.toArray()],
                forKey: launcherShortcutKey
            )
        } else {
            defaults.removeObject(forKey: launcherShortcutKey)
        }
    }

    func setExclusion(bundleID: String, enabled: Bool) {
        guard !bundleID.isEmpty else { return }
        if enabled {
            excludedBundleIDs.insert(bundleID)
        } else {
            excludedBundleIDs.remove(bundleID)
        }
        save()
    }

    func setLauncherAppSortOrder(_ order: LauncherAppSortOrder) {
        launcherAppSortOrder = order
        defaults.set(order.rawValue, forKey: SettingsKeys.launcherAppSortOrder)
    }

    func setCaretLauncherEnabled(_ enabled: Bool) {
        guard enabled != caretLauncherEnabled else { return }
        caretLauncherEnabled = enabled
        defaults.set(enabled, forKey: caretLauncherEnabledKey)
        NotificationCenter.default.post(name: CaretLauncherWatcher.preferenceChanged, object: self)
    }

    func setMCPServerEnabled(_ enabled: Bool) {
        guard enabled != mcpServerEnabled else { return }
        mcpServerEnabled = enabled
        defaults.set(enabled, forKey: mcpServerEnabledKey)
        NotificationCenter.default.post(name: .yankMCPServerPreferenceChanged, object: self)
    }
    
    @discardableResult
    func toggleLaunchAtLogin(_ enabled: Bool) -> String? {
        do {
            if enabled {
                if SMAppService.mainApp.status == .enabled { return nil }
                try SMAppService.mainApp.register()
            } else {
                if SMAppService.mainApp.status == .notRegistered { return nil }
                try SMAppService.mainApp.unregister()
            }
            self.launchAtLogin = enabled
            return nil
        } catch {
            Log.app.error("Failed to toggle Launch at Login: \(error.localizedDescription)")
            self.launchAtLogin = SMAppService.mainApp.status == .enabled
            return error.localizedDescription
        }
    }
}

struct AppExclusionSuggestion: Identifiable {
    let bundleID: String
    let name: String
    var id: String { bundleID }
}

/// Known password managers. A first launch excludes all of them; users can remove
/// any and add other apps from disk, so the list stays small and high-confidence.
let suggestedExclusions: [AppExclusionSuggestion] = [
    AppExclusionSuggestion(bundleID: "com.apple.Passwords", name: "Passwords"),
    AppExclusionSuggestion(bundleID: "com.1password.1password", name: "1Password"),
    AppExclusionSuggestion(bundleID: "com.agilebits.onepassword7", name: "1Password 7"),
    AppExclusionSuggestion(bundleID: "com.bitwarden.desktop", name: "Bitwarden"),
    AppExclusionSuggestion(bundleID: "org.keepassxc.keepassxc", name: "KeePassXC")
]

struct HotkeyModifiers: Equatable {
    var shift: Bool
    var command: Bool
    var option: Bool
    var control: Bool
    
    init(shift: Bool = false, command: Bool = false, option: Bool = false, control: Bool = false) {
        self.shift = shift
        self.command = command
        self.option = option
        self.control = control
    }
    
    init(from array: [String]) {
        self.shift = array.contains("shift")
        self.command = array.contains("command")
        self.option = array.contains("option")
        self.control = array.contains("control")
    }
    
    func toArray() -> [String] {
        var result: [String] = []
        if shift { result.append("shift") }
        if command { result.append("command") }
        if option { result.append("option") }
        if control { result.append("control") }
        return result
    }
    
    var displayString: String {
        var parts: [String] = []
        if control { parts.append("⌃") }
        if option { parts.append("⌥") }
        if shift { parts.append("⇧") }
        if command { parts.append("⌘") }
        return parts.joined()
    }
}

let keyCodeNames: [UInt16: String] = [
    0: "A", 1: "S", 2: "D", 3: "F", 4: "H", 5: "G", 6: "Z", 7: "X",
    8: "C", 9: "V", 10: "§", 11: "B", 12: "Q", 13: "W", 14: "E", 15: "R",
    16: "Y", 17: "T", 18: "1", 19: "2", 20: "3", 21: "4", 22: "6", 23: "5",
    24: "=", 25: "9", 26: "7", 27: "-", 28: "8", 29: "0", 30: "]", 31: "O",
    32: "U", 33: "[", 34: "I", 35: "P", 37: "L", 38: "J", 39: "'", 40: "K",
    41: ";", 42: "\\", 43: ",", 44: "/", 45: "N", 46: "M", 47: ".",
    49: "Space", 50: "`",
    122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6",
    98: "F7", 100: "F8", 101: "F9", 109: "F10", 103: "F11", 111: "F12"
]
