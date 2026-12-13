// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
import SwiftUI

struct YankSettingsView: View {
    private static let paneInset: CGFloat = 32
    private static let placeIconWidth: CGFloat = 18
    private static let titleGap = Space.xxl
    private static let sidebarWidth: CGFloat = 224
    private static let sidebarRowHeight = ControlTarget.touch
    private static let highlightSeconds = 1.2

    let model: YankWindowModel
    let sync: YankSyncState
    @State private var highlightedRow: String?
    @State private var loginError: String?
    @State private var search = ""
    @FocusState private var searching: Bool
    @Namespace private var sidebarSelection
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var navigation: YankSettingsNavigation { model.settingsNavigation }
    private var settings: SettingsManager { model.settings }

    private var showingTools: Bool {
        guard navigation.place == .commands else { return false }
        switch navigation.selectedRow {
        case "builder", "new", "tools": return true
        default: return false
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
                .padding([.top, .bottom, .leading], Space.md)
            VStack(alignment: .leading, spacing: Self.titleGap) {
                HStack {
                    if showingTools {
                        Button { navigation.show(.commands) } label: {
                            Image(systemName: "chevron.left")
                        }
                        .accessibilityLabel("Back to Commands")
                    }
                    Text(showingTools ? "Custom commands" : navigation.place.title)
                        .font(.yankHeading(TypeScale.display, prominent: true))
                        .tracking(-TypeScale.display * 0.02)
                        .accessibilityAddTraits(.isHeader)
                    Spacer()
                    if navigation.place == .commands && !showingTools {
                        Button("New command…") { navigation.show(.commands, setting: "new") }
                            .buttonStyle(YankButtonStyle(role: .primary))
                    }
                    if navigation.place == .devices {
                        Button("Add device") { sync.showAddDevice = true }
                            .buttonStyle(YankButtonStyle(role: .primary))
                            .disabled(sync.syncRouteChanging)
                    }
                }
                .padding(.horizontal, Self.paneInset)
                pane
            }
            .padding(.top, ControlTarget.touch)
            .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .font(.yankBody())
        .foregroundStyle(Color.yankText)
        .background(Color.yankSurface)
        .tint(Color.yankText)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            settings.refreshLaunchAtLogin()
            if settings.launchAtLogin || loginError == SettingsManager.loginApprovalMessage { loginError = nil }
        }
        .onChange(of: navigation.request, initial: true) { _, _ in
            model.cancelRecording()
            if navigation.place == .general { settings.refreshLaunchAtLogin() }
            search = ""
            searching = false
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: Space.md) {
            YankWordmark()
                .padding(.leading, Space.sm)
                .padding(.bottom, Space.md)
            searchField
            if search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                ForEach(YankSettingsPlace.allCases) { place in
                    let selected = navigation.place == place
                    Button { navigation.show(place) } label: {
                        HStack(spacing: Space.md) {
                            Image(systemName: place.symbol)
                                .frame(width: Self.placeIconWidth)
                                .accessibilityHidden(true)
                            Text(place.title)
                        }
                        .font(.yankBody(weight: selected ? .bold : .regular))
                        .foregroundStyle(selected ? Color.yankInk : .yankSand)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, Space.md)
                        .frame(height: Self.sidebarRowHeight)
                        .background {
                            if selected {
                                Capsule()
                                    .fill(Color.yankHighlight)
                                    .matchedGeometryEffect(id: "settingsSelection", in: sidebarSelection)
                                    .transition(.identity)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
                Spacer()
                Text("Istanoz")
                    .font(.yankHeading(TypeScale.body, prominent: true))
                    .foregroundStyle(Color.yankSand.opacity(0.65))
                    .padding(.leading, Space.lg)
            } else {
                searchResults
            }
        }
        .foregroundStyle(Color.yankSand)
        .tint(Color.yankHighlight)
        .animation(YankMotion.navigation(reduceMotion), value: navigation.place)
        .padding(.horizontal, Space.lg)
        .padding(.top, ControlTarget.touch)
        .padding(.bottom, Space.lg)
        .frame(width: Self.sidebarWidth)
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .background(Color.yankGround, in: RoundedRectangle(cornerRadius: Radius.identity))
    }

    private var searchField: some View {
        HStack(spacing: Space.xs) {
            Button { searching = true } label: { Image(systemName: "magnifyingglass") }
                .buttonStyle(.plain)
                .keyboardShortcut("f", modifiers: .command)
                .accessibilityLabel("Search settings")
            TextField("Search settings", text: $search,
                      prompt: Text("Search settings").foregroundColor(.yankSand.opacity(0.65)))
                .textFieldStyle(.plain)
                .focused($searching)
                .onSubmit {
                    if let first = results.first { open(first) }
                }
                .onExitCommand {
                    search = ""
                    searching = false
                }
                .onChange(of: searching) { _, active in
                    if active { model.cancelRecording() }
                }
            if !search.isEmpty {
                Button { search = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, Space.md)
        .font(.yankBody(TypeScale.control))
        .frame(height: ControlTarget.compact + Space.md)
        .background(Color.yankWhiteWash, in: RoundedRectangle(cornerRadius: Radius.sm))
        .overlay {
            if searching {
                RoundedRectangle(cornerRadius: Radius.sm)
                    .strokeBorder(Color.yankHighlight, lineWidth: Stroke.focusRing)
                    .allowsHitTesting(false)
            }
        }
    }

    private var searchResults: some View {
        let matches = results
        return ScrollView {
            VStack(alignment: .leading, spacing: Space.xs) {
                if matches.isEmpty { Text("No settings found").foregroundStyle(Color.yankSand.opacity(0.75)) }
                ForEach(matches) { result in
                    Button { open(result) } label: {
                        VStack(alignment: .leading, spacing: Space.xxs) {
                            Text(result.title)
                            Text(result.place.title).foregroundStyle(Color.yankSand.opacity(0.75))
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, Space.xs)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .font(.yankBody(TypeScale.control))
    }

    private struct Result: Identifiable {
        let id: String
        let title: String
        let place: YankSettingsPlace
    }

    private var results: [Result] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return [] }
        var matches = LauncherSetting.allCases.filter {
            if !settings.askYourHistory && ($0 == .forgetApp || $0 == .forgetTimeRange) { return false }
            return $0.isAvailable && $0.matches(query)
        }.map {
            Result(id: $0.rawValue, title: $0.name, place: $0.place)
        }
        for group in YankSettingsDetail.allCases where group.rawValue.localizedStandardContains(query) {
            matches.append(Result(id: group.rawValue, title: group.rawValue, place: group.place))
        }
        for tool in YankTool.all where tool.id.isAvailable && YankSettingsDetail.group(for: tool.id) != nil {
            if tool.name.localizedStandardContains(query) || tool.settingsTitle.localizedStandardContains(query) {
                matches.append(Result(id: "tool.\(tool.id.rawValue)", title: tool.settingsTitle, place: .commands))
            }
        }
        for permission in YankPermission.allCases where permission.settingsName.localizedStandardContains(query) {
            matches.append(Result(id: "permission.\(permission.rawValue)", title: permission.settingsName, place: .general))
        }
        if "custom commands tools".localizedStandardContains(query) {
            matches.append(Result(id: "tools", title: "Custom commands", place: .commands))
        }
        return matches
    }

    private func open(_ result: Result) {
        let row = result.id == LauncherSetting.forgetTimeRange.rawValue && settings.askYourHistory
            ? "forgetTimeRange.sheet" : result.id
        navigation.show(result.place, setting: row)
    }

    @ViewBuilder
    private var pane: some View {
        if showingTools {
            YankToolsPage(model: model)
                .padding(.horizontal, Self.paneInset)
                .padding(.bottom, Space.xxl)
                .onExitCommand { navigation.show(.commands) }
        } else if navigation.place == .devices {
            YankSyncSettings(
                state: sync,
                setting: navigation.selectedRow.flatMap(LauncherSetting.init(rawValue:))?.name ?? navigation.selectedRow,
                request: navigation.request
            )
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        switch navigation.place {
                        case .general: general
                        case .history: YankSettingsHistory(model: model)
                        case .commands: YankSettingsCommands(model: model)
                        case .devices: EmptyView()
                        }
                    }
                    .environment(\.yankSettingsHighlight, highlightedRow)
                    .padding(.horizontal, Space.xl)
                    .background(Color.yankRaised, in: RoundedRectangle(cornerRadius: Radius.card))
                    .padding(.horizontal, Self.paneInset)
                    .padding(.bottom, Space.xxxl)
                }
                .id(navigation.place)
                .task(id: navigation.request) {
                    highlightedRow = nil
                    guard let row = targetRow else { return }
                    highlightedRow = row
                    await Task.yield()
                    guard !Task.isCancelled else { return }
                    proxy.scrollTo(row, anchor: .center)
                    do {
                        try await Task.sleep(for: .seconds(Self.highlightSeconds))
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

    private var targetRow: String? {
        guard let row = navigation.selectedRow, let setting = LauncherSetting(rawValue: row) else {
            return navigation.selectedRow
        }
        switch setting {
        case .appLockTimeout where !settings.appLockEnabled: return LauncherSetting.appLock.rawValue
        case .privateClipLifetime where !settings.forgetPrivateClips: return LauncherSetting.forgetPrivateClips.rawValue
        case .digestTime where !settings.syncedFields.digest.enabled: return LauncherSetting.digestOn.rawValue
        case .forgetApp, .forgetTimeRange: return LauncherSetting.forgetApp.rawValue
        case .aiAddress, .aiModel, .aiSpeechModel, .aiKey, .aiRemoveKeys:
            if settings.launcherAI.serviceKind != .endpoint { return LauncherSetting.aiServiceKind.rawValue }
        case .aiAgent, .aiFindAgents:
            if settings.launcherAI.serviceKind != .agent { return LauncherSetting.aiServiceKind.rawValue }
            if setting == .aiAgent && settings.launcherAI.requestAgents.isEmpty { return LauncherSetting.aiFindAgents.rawValue }
        case .speechProvider where settings.launcherAI.speechProvider == nil: return YankSettingsDetail.voice.rawValue
        case .speechLanguage, .speechModel, .speechSpeakers:
            if model.status.speech == nil { return YankSettingsDetail.voice.rawValue }
            if setting == .speechSpeakers && model.status.speech?.speakerEntry == nil { return LauncherSetting.speechModel.rawValue }
        default: break
        }
        return row
    }

    @ViewBuilder
    private var general: some View {
        Group {
            YankSettingsRow(.launcher) { YankShortcutButton(model: model) }
            if let error = model.settingsError ?? model.shortcutRegistrationWarning {
                Text(error)
                    .foregroundStyle(Color.yankDanger)
                    .font(.system(size: TypeScale.control))
            }
            YankSettingsToggle(.login, isOn: Binding(get: { settings.launchAtLogin }, set: {
                loginError = settings.toggleLaunchAtLogin($0)
            }))
            if let message = loginError ?? (settings.loginNeedsApproval ? SettingsManager.loginApprovalMessage : nil) {
                Text(message)
                    .foregroundStyle(Color.yankDanger)
                    .font(.system(size: TypeScale.control))
                if let url = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension") {
                    Link("Open Login Items", destination: url)
                }
            }
            YankSettingsToggle(.icon,
                               isOn: Binding(get: { settings.showMenuBarIcon }, set: { settings.setShowMenuBarIcon($0) }))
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
            if settings.appLockEnabled {
                YankSettingsRow(.appLockTimeout) {
                    Picker(LauncherSetting.appLockTimeout.name, selection: Binding(
                        get: { settings.appLockTimeout }, set: { settings.setAppLockTimeout($0) }
                    )) {
                        ForEach(AppLockTimeout.allCases) { Text($0.label).tag($0) }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
            }
        }
        YankSettingsDisclosure(.voice, navigation: navigation, summary: settings.dictateOnHold ? "Hold to dictate" : nil) {
            SettingsSpeechSection(settings: settings, speech: model.status.speech)
        }
        YankSettingsDisclosure(.permissions, navigation: navigation) {
            ForEach(YankPermission.allCases) { permission in
                YankSettingsRow("permission.\(permission.rawValue)", title: permission.settingsName) {
                    permissionControl(permission)
                }
            }
        }
    }

    @ViewBuilder
    private func permissionControl(_ permission: YankPermission) -> some View {
        let tools = YankTool.all.filter { $0.permissions.contains(permission) }
        if !tools.contains(where: { $0.activePermissions(in: settings).contains(permission) }), let first = tools.first {
            Button("Show \(first.name)…") { navigation.show(.commands, setting: "tool.\(first.id.rawValue)") }
        } else {
            switch model.permissions.state(for: permission) {
            case .allowed:
                Label("Allowed", systemImage: "checkmark").foregroundStyle(.secondary)
            case .askedOnFirstUse:
                Text("Asked on first use").foregroundStyle(.secondary)
            case .waiting:
                Text(model.permissions.waitingMessage(for: permission)).foregroundStyle(.secondary)
            case .needed:
                Button("Allow…") { Task { _ = await model.permissions.request(permission) } }
                    .accessibilityLabel("Allow \(permission.name)")
            }
        }
    }
}

struct YankSettingsHighlightKey: EnvironmentKey {
    static let defaultValue: String? = nil
}

extension EnvironmentValues {
    var yankSettingsHighlight: String? {
        get { self[YankSettingsHighlightKey.self] }
        set { self[YankSettingsHighlightKey.self] = newValue }
    }
}

struct YankSettingsDisclosure<Content: View>: View {
    let detail: YankSettingsDetail
    let navigation: YankSettingsNavigation
    let summary: String?
    let content: () -> Content
    @Environment(\.yankSettingsHighlight) private var highlighted

    init(_ detail: YankSettingsDetail, navigation: YankSettingsNavigation, summary: String? = nil,
         @ViewBuilder content: @escaping () -> Content) {
        self.detail = detail
        self.navigation = navigation
        self.summary = summary
        self.content = content
    }

    var body: some View {
        let expanded = navigation.expanded.contains(detail)
        Button {
            if expanded { navigation.expanded.remove(detail) } else { navigation.expanded.insert(detail) }
        } label: {
            HStack(spacing: Space.md) {
                Image(systemName: expanded ? "chevron.down" : "chevron.right")
                    .frame(width: Space.lg)
                    .accessibilityHidden(true)
                Text(detail.rawValue).fontWeight(.semibold)
                Spacer()
                if let summary { Text(summary).foregroundStyle(.secondary) }
            }
            .frame(minHeight: ControlTarget.touch)
            .contentShape(Rectangle())
            .background(highlighted == detail.rawValue ? Color.yankTint : .clear)
            .overlay(alignment: .top) { YankSettingsRule() }
        }
        .buttonStyle(.plain)
        .accessibilityValue(expanded ? "Expanded" : "Collapsed")
        .id(detail.rawValue)
        if expanded {
            VStack(alignment: .leading, spacing: 0) { content() }
                .padding(.leading, Space.xxl)
        }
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
        HStack(spacing: Space.md) {
            Text(title)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: Space.md)
            control
        }
        .padding(.vertical, Space.xs)
        .frame(maxWidth: .infinity, minHeight: ControlTarget.touch, alignment: .leading)
        .background(highlighted == id ? Color.yankTint : .clear)
        .overlay(alignment: .top) { YankSettingsRule() }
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
                .toggleStyle(YankToggleStyle(showsLabel: false))
        }
    }
}

struct YankSettingsRule: View {
    var body: some View {
        Rectangle()
            .fill(Color.yankHairline)
            .frame(height: Hairline.width)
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
