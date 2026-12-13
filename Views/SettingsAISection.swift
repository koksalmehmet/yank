// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Accessibility
import SwiftUI

struct SettingsAISection: View {
    @Bindable var settings: LauncherAISettings
    var setting: String? = nil
    @State private var address = ""
    @FocusState private var editingAddress: Bool
    @State private var key = ""
    @State private var keyEndpoint: ChatCompletionsLauncherAI.Endpoint?
    @State private var keyError: String?
    @State private var confirmKeyRemoval = false
    @State private var keyRemovalMessage: String?

    var body: some View {
        Group {
            let unavailable = MacLauncherAI.unavailableReason
            YankSettingsRow(.ai) {
                Picker("AI provider", selection: $settings.provider) {
                    ForEach(LauncherAISettings.Provider.allCases, id: \.self) { provider in
                        Text(provider.title)
                            .tag(provider)
                            .disabled(provider == .onDevice && unavailable != nil)
                    }
                }
                .labelsHidden()
                .fixedSize()
            }
            if let unavailable, settings.provider != .ownService {
                note(unavailable)
            }
            if showsService {
                YankSettingsToggle(.aiHideSecrets, isOn: $settings.hideSecrets)
                serviceFields
                if settings.serviceKind == .endpoint {
                    removeKeysRow
                }
            }
            if let keyRemovalMessage {
                note(keyRemovalMessage, color: keyError == nil ? .secondary : .yankDanger)
                    .onChange(of: keyRemovalMessage, initial: true) { _, message in
                        AccessibilityNotification.Announcement(message).post()
                    }
            }
        }
    }

    private var removeKeysRow: some View {
        YankSettingsRow(.aiRemoveKeys) {
            Button("Remove…", role: .destructive) { confirmKeyRemoval = true }
                .accessibilityLabel("Remove saved API keys")
                .alert("Remove Saved API Keys?", isPresented: $confirmKeyRemoval) {
                    Button("Cancel", role: .cancel) {}
                    Button("Remove Keys", role: .destructive, action: removeSavedKeys)
                } message: {
                    Text("This removes saved Launcher AI keys for all service addresses on this Mac.")
                }
        }
    }

    private var showsService: Bool {
        settings.provider == .ownService ||
            [LauncherSetting.aiServiceKind, .aiAddress, .aiModel, .aiSpeechModel, .aiKey, .aiRemoveKeys,
             .aiHideSecrets, .aiAgent, .aiFindAgents].contains { $0.rawValue == setting }
    }

    @ViewBuilder
    private var serviceFields: some View {
        YankSettingsRow(.aiServiceKind) {
            Picker("Talks to", selection: $settings.serviceKind) {
                ForEach(LauncherAISettings.ServiceKind.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .labelsHidden()
            .fixedSize()
        }
        if settings.serviceKind == .agent {
            agentFields
        } else {
            endpointFields
        }
    }

    private var agentFields: some View {
        let found = AgentCLI.allCases.filter { settings.agentLocation?.executables[$0] != nil }
        return Group {
            if found.isEmpty {
                note("No Claude Code or Codex was found on this Mac.")
            } else {
                YankSettingsRow(.aiAgent) {
                    Picker("Agent", selection: $settings.agent) {
                        ForEach(found, id: \.self) { Text($0.title).tag($0) }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
            }
            YankSettingsRow(.aiFindAgents) {
                Button("Find") { Task { await settings.findAgents() } }
            }
            if settings.provider == .ownService {
                note("When you ask the agent, its text goes to the service that agent uses. Yank keeps no key for it.")
            }
        }
        .task { if settings.agentLocation == nil { await settings.findAgents() } }
    }

    private var endpointFields: some View {
        let endpoint = settings.endpoint
        return Group {
            YankSettingsRow(.aiAddress) {
                TextField("Base address", text: $address, prompt: Text("https://…"))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 240)
                    .focused($editingAddress)
                    .onSubmit(saveAddress)
                    .onAppear { address = settings.address }
                    .onChange(of: editingAddress) { _, editing in
                        if !editing { saveAddress() }
                    }
                    .onDisappear(perform: saveAddress)
            }
            if !address.isEmpty && ChatCompletionsLauncherAI.Endpoint(address) == nil {
                note("Use HTTPS for remote addresses. HTTP is allowed for loopback addresses.", color: .yankDanger)
            }
            YankSettingsRow(.aiModel) {
                TextField("Model name", text: $settings.model)
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 240)
            }
            YankSettingsRow(.aiSpeechModel) {
                TextField("Provider speech model", text: $settings.speechModel, prompt: Text(SpeechProvider.defaultModel))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 240)
            }
            YankSettingsRow(.aiKey) {
                SecureField("API key", text: Binding(get: { key }, set: { value in
                    guard address == settings.address, let endpoint = settings.endpoint, endpoint == keyEndpoint else { return }
                    key = value
                    keyRemovalMessage = nil
                    keyOperation { try settings.saveKey(value, for: endpoint) }
                }), prompt: endpoint?.isLoopback == true ? Text("Optional") : nil)
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 240)
                    .disabled(endpoint == nil || ChatCompletionsLauncherAI.Endpoint(address) != endpoint)
                    .onChange(of: endpoint, initial: true) { _, endpoint in
                        key = ""
                        keyEndpoint = endpoint
                        keyOperation {
                            if let endpoint { key = try settings.loadKey(for: endpoint) }
                        }
                    }
                    .onDisappear {
                        key = ""
                        keyEndpoint = nil
                    }
            }
            if let keyError { note(keyError, color: .yankDanger) }
            if settings.provider == .ownService {
                note("When you run an AI command, its text is sent to the address you entered.")
            }
        }
    }

    private func saveAddress() {
        guard address != settings.address else { return }
        keyOperation {
            try settings.saveAddress(address)
            keyRemovalMessage = nil
        }
    }

    private func note(_ text: String, color: Color = .secondary) -> some View {
        Text(text)
            .font(.system(size: TypeScale.control))
            .foregroundStyle(color)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Space.lg)
            .padding(.bottom, Space.md)
    }

    private func removeSavedKeys() {
        do {
            let removed = try settings.removeSavedKeys()
            key = ""
            keyError = nil
            keyRemovalMessage = removed ? "Saved API keys removed." : "No saved API keys."
        } catch {
            keyError = error.message
            keyRemovalMessage = error.message
            if let endpoint = settings.endpoint {
                do { key = try settings.loadKey(for: endpoint) }
                catch { keyError = (error as? LauncherAIError)?.message ?? "Could not access Keychain." }
            }
        }
    }

    private func keyOperation(_ operation: () throws -> Void) {
        do {
            try operation()
            keyError = nil
        } catch {
            keyError = (error as? LauncherAIError)?.message ?? "Could not access Keychain."
        }
    }
}
