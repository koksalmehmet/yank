// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
import SwiftUI

struct YankSettingsView: View {
    private static let paneInset = Space.xxl
    private static let placeIconWidth: CGFloat = 18
    private static let titleGap = Space.md
    private static let sidebarWidth: CGFloat = 200
    private static let sidebarRowHeight: CGFloat = 32
    private static let highlightSeconds = 1.2
    private static let builderSize = CGSize(width: 560, height: 480)

    let model: YankWindowModel
    let sync: YankSyncState
    @State private var highlightedRow: String?
    @State private var loginError: String?
    @State private var showingCommandBuilder = false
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
                HStack {
                    Text(navigation.place.title)
                        .font(.system(size: TypeScale.input, weight: .semibold))
                        .accessibilityAddTraits(.isHeader)
                    Spacer()
                    if navigation.place == .commands {
                        Button("New command…") { showingCommandBuilder = true }
                    }
                    if navigation.place == .devices {
                        Button("Add device") { sync.showAddDevice = true }
                            .disabled(sync.syncRouteChanging)
                    }
                }
                .padding(.horizontal, Self.paneInset)
                pane
            }
            .padding(.top, Self.paneInset)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(reduceTransparency ? Color.yankRaised : Color.yankSurface)
        }
        .tint(Color.secondary)
        .onChange(of: navigation.request, initial: true) { _, _ in
            model.cancelRecording()
            if navigation.place == .commands, navigation.selectedRow == "builder" { showingCommandBuilder = true }
        }
        .sheet(isPresented: $showingCommandBuilder) {
            VStack(alignment: .trailing, spacing: Space.lg) {
                YankToolsPage(model: model, opensBuilder: true)
                Button("Done") { showingCommandBuilder = false }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(Space.xxxl)
            .frame(width: Self.builderSize.width, height: Self.builderSize.height)
        }
        .onDisappear { highlightedRow = nil }
    }

    private var sidebar: some View {
        VStack(spacing: Space.xxs) {
            ForEach(YankSettingsPlace.allCases) { place in
                Button {
                    model.cancelRecording()
                    navigation.show(place)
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
                    .frame(height: Self.sidebarRowHeight)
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
        .padding(.horizontal, Space.lg)
        .padding(.top, 44)
        .padding(.bottom, Space.lg)
        .frame(width: Self.sidebarWidth)
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .modifier(YankPanelMaterial(radius: 0, material: .sidebar))
    }

    @ViewBuilder
    private var pane: some View {
        if navigation.place == .devices {
            YankSyncSettings(
                state: sync,
                setting: navigation.selectedRow.flatMap(LauncherSetting.init(rawValue:))?.name ?? navigation.selectedRow,
                request: navigation.request
            )
        } else {
            ScrollViewReader { proxy in
                Form {
                    Group {
                        switch navigation.place {
                        case .general: general
                        case .history: YankSettingsHistory(model: model)
                        case .commands: YankSettingsCommands(model: model)
                        case .devices: EmptyView()
                        }
                    }
                    .environment(\.yankSettingsHighlight, highlightedRow)
                }
                .formStyle(.grouped)
                .scrollContentBackground(.hidden)
                .buttonStyle(.bordered)
                .id(navigation.place)
                .task(id: navigation.request) {
                    guard let row = navigation.selectedRow else {
                        highlightedRow = nil
                        return
                    }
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

    @ViewBuilder
    private var general: some View {
        YankSettingsGroup {
            YankSettingsRow(.launcher) { YankShortcutButton(model: model) }
            if let error = model.settingsError ?? model.shortcutRegistrationWarning {
                Text(error)
                    .foregroundStyle(Color.yankDanger)
                    .font(.system(size: TypeScale.control))
            }
            YankSettingsToggle(.login, isOn: Binding(get: { settings.launchAtLogin }, set: {
                loginError = settings.toggleLaunchAtLogin($0)
            }))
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
            if let loginError {
                Text(loginError)
                    .foregroundStyle(Color.yankDanger)
                    .font(.system(size: TypeScale.control))
                if let url = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension") {
                    Link("Open Login Items", destination: url)
                }
            }
        }
        YankSettingsGroup("Voice") {
            SettingsSpeechSection(settings: settings, speech: model.status.speech)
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
