// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
import SwiftUI

struct YankSettingsView: View {
    private static let paneInset = Space.xxl
    private static let placeIconWidth: CGFloat = 18
    private static let titleGap = Space.md

    let model: YankWindowModel
    let sync: YankSyncState
    @FocusState private var searchFocused: Bool
    @State private var highlightedRow: String?
    @State private var loginError: String?
    @State private var appearanceChange = 0
    @Namespace private var sidebarSelection
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var navigation: YankSettingsNavigation { model.settingsNavigation }
    private var settings: SettingsManager { model.settings }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Rectangle().fill(Color.yankHairline).frame(width: Hairline.width)
            VStack(alignment: .leading, spacing: Self.titleGap) {
                Text(navigation.place.title)
                    .font(.system(size: TypeScale.input, weight: .semibold))
                    .padding(.horizontal, Self.paneInset)
                    .accessibilityAddTraits(.isHeader)
                pane
            }
            .padding(.top, Self.paneInset)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(reduceTransparency ? Color.yankRaised : Color.yankSurface)
        }
        .tint(Color.secondary)
        .onChange(of: navigation.focusSearchRequest) { searchFocused = true }
        .onChange(of: navigation.request) { model.cancelRecording() }
        .onDisappear { highlightedRow = nil }
    }

    private var sidebar: some View {
        @Bindable var navigation = navigation
        let query = navigation.query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = searchResults(matching: query)

        return VStack(alignment: .leading, spacing: Space.lg) {
            HStack(spacing: Space.md) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                TextField("Search", text: $navigation.query)
                    .textFieldStyle(.plain)
                    .focused($searchFocused)
                    .accessibilityAddTraits(.isSearchField)
                    .onSubmit {
                        if let first = matches.first { open(first) }
                    }
                if !navigation.query.isEmpty {
                    Button {
                        navigation.query = ""
                        searchFocused = true
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Clear settings search")
                }
            }
            .font(.system(size: TypeScale.body))
            .padding(.horizontal, Space.md)
            .frame(height: 28)
            .background(Color.yankRaised.opacity(0.55), in: RoundedRectangle(cornerRadius: Radius.sm))
            .overlay {
                RoundedRectangle(cornerRadius: Radius.sm)
                    .strokeBorder(searchFocused ? AppTheme.active.foreground : .yankHairline,
                                  lineWidth: searchFocused ? Stroke.focusRing : Hairline.width)
                    .allowsHitTesting(false)
            }

            if query.isEmpty {
                VStack(spacing: Space.xxs) {
                    ForEach(YankSettingsPlace.allCases) { place in
                        Button {
                            model.cancelRecording()
                            navigation.show(place)
                            searchFocused = false
                        } label: {
                            HStack(spacing: Space.md) {
                                Image(systemName: place.symbol)
                                    .frame(width: Self.placeIconWidth)
                                    .accessibilityHidden(true)
                                Text(place.title)
                            }
                                .font(.system(size: TypeScale.body, weight: navigation.place == place ? .semibold : .regular))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, Space.md)
                                .frame(height: 32)
                                .background {
                                    if navigation.place == place {
                                        RoundedRectangle(cornerRadius: Radius.sm)
                                            .fill(Color.yankSubtleFill)
                                            .matchedGeometryEffect(id: "settingsSelection", in: sidebarSelection)
                                            .transition(.identity)
                                    }
                                }
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(navigation.place == place ? .isSelected : [])
                    }
                }
                .animation(YankMotion.navigation(reduceMotion), value: navigation.place)
            } else if matches.isEmpty {
                Text("No settings match “\(query)”")
                    .font(.system(size: TypeScale.body))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, Space.md)
            } else {
                ScrollView {
                    VStack(spacing: Space.xxs) {
                        ForEach(matches) { setting in
                            Button { open(setting) } label: {
                                VStack(alignment: .leading, spacing: Space.xxs) {
                                    Text(setting.name)
                                        .lineLimit(1)
                                    Text(setting.place.title)
                                        .font(.system(size: TypeScale.caption))
                                        .foregroundStyle(.secondary)
                                }
                                .font(.system(size: TypeScale.body))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, Space.md)
                                .frame(height: 40)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, Space.lg)
        .padding(.top, 44)
        .padding(.bottom, Space.lg)
        .frame(width: 200)
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .modifier(YankPanelMaterial(radius: 0, material: .sidebar))
    }

    @ViewBuilder
    private var pane: some View {
        if navigation.place == .sync {
            let setting = navigation.selectedRow.flatMap(LauncherSetting.init(rawValue:))
            YankSyncSettings(state: sync, setting: setting?.name ?? navigation.selectedRow, request: navigation.request)
        } else if navigation.place == .tools {
            YankToolsPage(model: model)
                .padding(.horizontal, Self.paneInset)
                .padding(.top, Self.paneInset)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else {
            ScrollViewReader { proxy in
                Form {
                    Group {
                        switch navigation.place {
                        case .general: general
                        case .clipboard: YankSettingsClipboard(model: model)
                        case .launcher: YankSettingsLauncher(model: model)
                        case .about: about
                        case .sync, .tools: EmptyView()
                        }
                    }
                    .environment(\.yankSettingsHighlight, highlightedRow)
                }
                .formStyle(.grouped)
                .scrollContentBackground(.hidden)
                .buttonStyle(.bordered)
                .id(navigation.place)
                .task(id: navigation.request) {
                    guard let rawRow = navigation.selectedRow else {
                        highlightedRow = nil
                        return
                    }
                    let row = rawRow == "forgetTimeRange.sheet" ? LauncherSetting.forgetTimeRange.rawValue : rawRow
                    highlightedRow = row
                    await Task.yield()
                    guard !Task.isCancelled else { return }
                    proxy.scrollTo(row, anchor: .center)
                    do {
                        try await Task.sleep(for: .seconds(1.2))
                        highlightedRow = nil
                    } catch is CancellationError {
                        return
                    } catch {
                        Log.app.error("Could not finish the settings highlight.")
                    }
                }
            }
        }
    }

    private func open(_ setting: SearchResult) {
        model.cancelRecording()
        navigation.show(setting.place, setting: setting.row)
        searchFocused = false
    }

    private func searchResults(matching query: String) -> [SearchResult] {
        guard !query.isEmpty else { return [] }
        let settings = LauncherSetting.allCases.filter { setting in
            setting.isAvailable && (setting != .tags || FoundationModelEnricher.isAvailable)
                && (setting.matches(query) || setting.place.title.localizedStandardContains(query))
        }.map { setting in
            SearchResult(row: setting.rawValue, name: setting.name, place: setting.place)
        }
        let tools = YankCommandCatalog.settingsTools(matching: query).map { tool in
            SearchResult(row: "tool.\(tool.id.rawValue)", name: tool.name, place: .launcher)
        }
        let permissions = YankPermission.allCases.filter { permission in
            permission != .accessibility && [permission.name, permission.settingsName].contains { $0.localizedStandardContains(query) }
        }.map { permission in
            SearchResult(row: "permission.\(permission.rawValue)", name: permission.settingsName, place: .launcher)
        }
        return settings + tools + permissions
    }

    private struct SearchResult: Identifiable {
        let row: String
        let name: String
        let place: YankSettingsPlace

        var id: String { row }
    }

    @ViewBuilder
    private var general: some View {
        YankSettingsGroup("Keys") {
            YankSettingsRow(.launcher) { YankShortcutButton(model: model, slot: .launcher) }
            YankSettingsRow(.shortcut) { YankShortcutButton(model: model, slot: .clipboard) }
            if let error = model.settingsError ?? model.shortcutRegistrationWarning {
                Text(error)
                    .foregroundStyle(Color.yankDanger)
                    .font(.system(size: TypeScale.control))
            }
        }
        YankSettingsGroup {
            YankSettingsToggle(.login, isOn: Binding(get: { settings.launchAtLogin }, set: {
                loginError = settings.toggleLaunchAtLogin($0)
            }))
            YankSettingsToggle(.icon,
                               isOn: Binding(get: { settings.showMenuBarIcon }, set: { settings.setShowMenuBarIcon($0) }))
            menuBarStyle
            if let loginError {
                Text(loginError)
                    .foregroundStyle(Color.yankDanger)
                    .font(.system(size: TypeScale.control))
                if let url = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension") {
                    Link("Open Login Items", destination: url)
                }
            }
        }
        YankSettingsGroup {
            YankSettingsRow(.darkAppearance) {
                Picker("Appearance", selection: appearance) {
                    Text("System").tag(Bool?.none)
                    Text("Light").tag(Bool?.some(false))
                    Text("Dark").tag(Bool?.some(true))
                }
                .labelsHidden()
                .fixedSize()
            }
            YankSettingsRow(.accent) {
                HStack(spacing: Space.xxs) {
                    Text(AppTheme.active.label)
                        .foregroundStyle(.secondary)
                    ForEach(AppTheme.allCases) { option in
                        let selected = option.id == settings.themeID
                        Button { settings.setThemeID(option.id) } label: {
                            Circle()
                                .fill(option.color)
                                .frame(width: 14, height: 14)
                                .padding(Space.xxs)
                                .overlay {
                                    if selected {
                                        Circle().strokeBorder(option.foreground, lineWidth: 1)
                                    }
                                }
                                .frame(minWidth: ControlTarget.compact, minHeight: ControlTarget.compact)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(option.label)
                        .accessibilityLabel(option.label)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
            }
        }
        YankSettingsGroup {
            YankSettingsToggle(.sound, isOn: Binding(get: { settings.soundEffectsEnabled }, set: { enabled in
                settings.soundEffectsEnabled = enabled
                settings.save()
                if enabled { Sounds.playCopy(isEnabled: true, choice: settings.soundEffectChoice) }
            }))
            if settings.soundEffectsEnabled || navigation.selectedRow == LauncherSetting.soundCue.rawValue {
                YankSettingsRow(.soundCue) {
                    Picker("Sound cue", selection: Binding(get: { settings.soundEffectChoice }, set: { cue in
                        settings.soundEffectChoice = cue
                        settings.save()
                        Sounds.playCopy(isEnabled: settings.soundEffectsEnabled, choice: cue)
                    })) {
                        ForEach(SoundEffectChoice.allCases, id: \.self) { cue in
                            Text(cue.rawValue.capitalized).tag(cue)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
            }
            YankSettingsToggle(.haptic, isOn: saved(\.hapticFeedbackEnabled, in: settings))
        }
        YankSettingsGroup("Privacy") {
            YankSettingsToggle(.appLock, isOn: Binding(
                get: { settings.appLockEnabled },
                set: { enabled in
                    if enabled {
                        settings.setAppLockEnabled(true)
                    } else {
                        Task { @MainActor in
                            if await AppLockController.shared.authenticateToDisable() {
                                settings.setAppLockEnabled(false)
                            }
                        }
                    }
                }
            ))
            if settings.appLockEnabled || navigation.selectedRow == LauncherSetting.appLockTimeout.rawValue {
                YankSettingsRow(.appLockTimeout) {
                    Picker(LauncherSetting.appLockTimeout.name, selection: Binding(
                        get: { settings.appLockTimeout },
                        set: { settings.setAppLockTimeout($0) }
                    )) {
                        ForEach(AppLockTimeout.allCases) { choice in
                            Text(choice.label).tag(choice)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
            }
        }
    }

    private var menuBarStyle: some View {
        YankSettingsRow(.menuBarStyle) {
            Picker("Menu bar icon style", selection: Binding(get: { settings.menuBarIconStyle },
                                                            set: { settings.setMenuBarIconStyle($0) })) {
                Text("Colour").tag(MenuBarIconStyle.color)
                Text("Plain").tag(MenuBarIconStyle.plain)
            }
            .labelsHidden()
            .fixedSize()
        }
    }

    private var appearance: Binding<Bool?> {
        Binding(get: {
            _ = appearanceChange
            return settings.launcherAppearanceOverride
        }, set: { dark in
            if let dark {
                settings.setLauncherDarkAppearance(dark)
            } else {
                settings.restoreLauncherAppearance(nil, appearance: nil)
            }
            appearanceChange += 1
        })
    }

    @ViewBuilder
    private var about: some View {
        Section {
            SettingsUpdatesRow()
        } header: {
            VStack(alignment: .leading, spacing: Space.xxs) {
                YankWordmark(size: LauncherLayout.fieldType)
                    .tint(AppTheme.active.foreground)
                if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
                    Text("Version \(version)")
                        .font(.system(size: TypeScale.body))
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(highlightedRow == LauncherSetting.about.rawValue ? AppTheme.active.selectionFill : .clear,
                        in: RoundedRectangle(cornerRadius: Radius.md))
            .id(LauncherSetting.about.rawValue)
        }
        YankSettingsGroup {
            YankSettingsRow("privacy", title: "Privacy Policy") {
                Link("Open", destination: YankLinks.privacyPolicy).accessibilityLabel("Open Privacy Policy")
            }
            aboutLink("Report an Issue", "https://github.com/koksalmehmet/yank/issues/new")
            aboutLink("Star on GitHub", "https://github.com/koksalmehmet/yank")
            aboutLink("Sponsor", "https://github.com/sponsors/koksalmehmet")
        }
    }

    @ViewBuilder
    private func aboutLink(_ title: String, _ address: String) -> some View {
        if let url = URL(string: address) {
            YankSettingsRow(title, title: title) {
                Link("Open", destination: url).accessibilityLabel("Open \(title)")
            }
        }
    }
}

private struct YankSettingsHighlightKey: EnvironmentKey {
    static let defaultValue: String? = nil
}

private extension EnvironmentValues {
    var yankSettingsHighlight: String? {
        get { self[YankSettingsHighlightKey.self] }
        set { self[YankSettingsHighlightKey.self] = newValue }
    }
}

struct YankSettingsGroup<Content: View>: View {
    private let title: String?
    private let setting: LauncherSetting?
    private let content: Content
    @Environment(\.yankSettingsHighlight) private var highlighted

    init(_ title: String? = nil, setting: LauncherSetting? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.setting = setting
        self.content = content()
    }

    var body: some View {
        Section {
            content
        } header: {
            if let title {
                if let setting {
                    heading(title)
                        .background(highlighted == setting.rawValue ? AppTheme.active.selectionFill : .clear,
                                    in: RoundedRectangle(cornerRadius: Radius.sm))
                        .id(setting.rawValue)
                } else {
                    heading(title)
                }
            }
        }
    }

    private func heading(_ title: String) -> some View {
        Text(title)
            .font(.system(size: TypeScale.caption, weight: .semibold))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityAddTraits(.isHeader)
    }
}

struct YankSettingsRow<Control: View>: View {
    private let id: String
    private let title: String
    private let control: Control
    @Environment(\.yankSettingsHighlight) private var highlighted

    init(_ setting: LauncherSetting, title: String? = nil, @ViewBuilder control: () -> Control) {
        self.init(setting.rawValue, title: title ?? setting.name, control: control)
    }

    init(_ id: String, title: String, @ViewBuilder control: () -> Control) {
        self.id = id
        self.title = title
        self.control = control()
    }

    var body: some View {
        HStack(spacing: Space.lg) {
            Text(title)
            Spacer(minLength: Space.md)
            control
        }
        .font(.system(size: TypeScale.body))
        .listRowInsets(EdgeInsets(top: 0, leading: Space.lg, bottom: 0, trailing: Space.lg))
        .listRowBackground(highlighted == id ? AppTheme.active.selectionFill : nil)
        .id(id)
    }
}

struct YankSettingsToggle: View {
    let id: String
    let title: String
    let isOn: Binding<Bool>

    init(_ setting: LauncherSetting, title: String? = nil, isOn: Binding<Bool>) {
        self.init(setting.rawValue, title: title ?? setting.name, isOn: isOn)
    }

    init(_ id: String, title: String, isOn: Binding<Bool>) {
        self.id = id
        self.title = title
        self.isOn = isOn
    }

    var body: some View {
        YankSettingsRow(id, title: title) {
            Toggle(title, isOn: Binding(get: { isOn.wrappedValue }, set: { enabled, transaction in
                let previous = isOn.wrappedValue
                isOn.transaction(transaction).wrappedValue = enabled
                if isOn.wrappedValue != previous {
                    Feedback.emit(.settingsToggle, allowsSound: false)
                }
            }))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .tint(AppTheme.active.color)
        }
    }
}

struct YankSettingsRule: View {
    var body: some View {
        Rectangle()
            .fill(Color.yankHairline)
            .frame(height: Hairline.width)
            .padding(.horizontal, Space.lg)
            .accessibilityHidden(true)
    }
}

@MainActor
func saved<Value>(_ keyPath: ReferenceWritableKeyPath<SettingsManager, Value>,
                  in settings: SettingsManager) -> Binding<Value> {
    Binding(get: { settings[keyPath: keyPath] }, set: {
        settings[keyPath: keyPath] = $0
        settings.save()
    })
}
