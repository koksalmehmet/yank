// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation
import Observation
import Security

@MainActor
@Observable
final class LauncherAISettings {
    enum Provider: String, CaseIterable {
        case off, onDevice, ownService

        var title: String {
            switch self {
            case .off: "Off"
            case .onDevice: "Apple Intelligence"
            case .ownService: "Your own provider"
            }
        }
    }

    /// What "Your own provider" talks to: a service by address and key, or an agent already on this Mac.
    enum ServiceKind: String, CaseIterable {
        case endpoint, agent

        var title: String {
            switch self {
            case .endpoint: "Address and key"
            case .agent: "Claude Code or Codex"
            }
        }
    }

    private static let providerKey = "launcherAIProvider"
    private static let serviceKindKey = "launcherAIServiceKind"
    private static let agentKey = "launcherAIAgent"
    private static let addressKey = "launcherAIAddress"
    private static let modelKey = "launcherAIModel"
    private static let speechModelKey = "launcherAISpeechModel"
    private static let speechProviderKey = "launcherAIUseProviderForSpeech"
    private static let hideSecretsKey = "launcherAIHideSecrets"
    private static let keychainService = "com.thepatientzero.yank.LauncherAI"

    private let defaults = UserDefaults.standard
    private let keychain = SystemSyncKeychain()

    var provider: Provider {
        didSet { defaults.set(provider.rawValue, forKey: Self.providerKey) }
    }

    var serviceKind: ServiceKind {
        didSet { defaults.set(serviceKind.rawValue, forKey: Self.serviceKindKey) }
    }

    var agent: AgentCLI {
        didSet { defaults.set(agent.rawValue, forKey: Self.agentKey) }
    }

    /// Where the agents were found, or `nil` before the first search or when none is installed.
    var agentLocation: AgentCLILocation?

    private(set) var address: String {
        didSet {
            defaults.set(address, forKey: Self.addressKey)
            if ChatCompletionsLauncherAI.Endpoint(oldValue) != endpoint { useProviderForSpeech = false }
        }
    }

    var model: String {
        didSet { defaults.set(model, forKey: Self.modelKey) }
    }

    var speechModel: String {
        didSet { defaults.set(speechModel, forKey: Self.speechModelKey) }
    }

    var useProviderForSpeech: Bool {
        didSet { defaults.set(useProviderForSpeech, forKey: Self.speechProviderKey) }
    }

    var hideSecrets: Bool {
        didSet { defaults.set(hideSecrets, forKey: Self.hideSecretsKey) }
    }

    init() {
        provider = defaults.string(forKey: Self.providerKey).flatMap(Provider.init(rawValue:)) ?? .off
        serviceKind = defaults.string(forKey: Self.serviceKindKey).flatMap(ServiceKind.init(rawValue:)) ?? .endpoint
        agent = defaults.string(forKey: Self.agentKey).flatMap(AgentCLI.init(rawValue:)) ?? .claudeCode
        agentLocation = AgentCLILocator.remembered(in: defaults)
        address = defaults.string(forKey: Self.addressKey) ?? ""
        model = defaults.string(forKey: Self.modelKey) ?? ""
        speechModel = defaults.string(forKey: Self.speechModelKey) ?? ""
        useProviderForSpeech = defaults.bool(forKey: Self.speechProviderKey)
        hideSecrets = defaults.object(forKey: Self.hideSecretsKey) == nil ? true : defaults.bool(forKey: Self.hideSecretsKey)
    }

    var endpoint: ChatCompletionsLauncherAI.Endpoint? { .init(address) }

    func saveAddress(_ address: String) throws {
        let previous = endpoint
        let next = ChatCompletionsLauncherAI.Endpoint(address)
        if previous?.base.host != next?.base.host {
            if let next { try saveKey("", for: next) }
            if let previous { try saveKey("", for: previous) }
        }
        self.address = address
    }

    func loadKey(for endpoint: ChatCompletionsLauncherAI.Endpoint) throws -> String {
        do {
            guard let data = try keychain.load(service: Self.keychainService, account: endpoint.url.absoluteString)
            else { return "" }
            return String(decoding: data, as: UTF8.self)
        } catch {
            throw LauncherAIError("Could not read the API key from Keychain.")
        }
    }

    func saveKey(_ key: String, for endpoint: ChatCompletionsLauncherAI.Endpoint) throws {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let account = endpoint.url.absoluteString
        guard key.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw LauncherAIError("Enter an API key without spaces or line breaks.")
        }
        do {
            if key.isEmpty {
                try keychain.delete(service: Self.keychainService, account: account)
            } else {
                try keychain.store(Data(key.utf8), service: Self.keychainService, account: account)
            }
        } catch {
            throw LauncherAIError("Could not save the API key in Keychain.")
        }
    }

    func removeSavedKeys() throws(LauncherAIError) -> Bool {
        let query: [String: CFTypeRef] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.keychainService as CFString
        ]
        var fileQuery = query
        fileQuery[kSecMatchLimit as String] = kSecMatchLimitAll
        var protectedQuery = query
        protectedQuery[kSecUseDataProtectionKeychain as String] = kCFBooleanTrue
        let statuses = [SecItemDelete(fileQuery as CFDictionary), SecItemDelete(protectedQuery as CFDictionary)]
        guard statuses.allSatisfy({ $0 == errSecSuccess || $0 == errSecItemNotFound }) else {
            throw LauncherAIError("Could not remove all saved API keys from Keychain.")
        }
        return statuses.contains(errSecSuccess)
    }

    func makeProvider() throws -> any LauncherAIProvider {
        switch provider {
        case .off:
            throw LauncherAIError("Choose an AI provider in Settings.")
        case .onDevice:
            return MacLauncherAI()
        case .ownService:
            return try makeCloudProvider()
        }
    }

    var hasCloudProvider: Bool { (try? makeCloudProvider()) != nil }

    var speechProvider: SpeechProvider? {
        guard serviceKind == .endpoint, let endpoint, let key = try? endpointKey(for: endpoint) else { return nil }
        let model = speechModel.trimmingCharacters(in: .whitespacesAndNewlines)
        return SpeechProvider(base: endpoint.base, isLoopback: endpoint.isLoopback,
                              key: key.isEmpty ? nil : key, model: model.isEmpty ? SpeechProvider.defaultModel : model)
    }

    var requestAgents: [AgentCLI] {
        guard serviceKind == .agent else { return [] }
        return AgentCLI.allCases.filter { agentLocation?.executables[$0] != nil }
    }

    /// Looks for the agents again and keeps what it finds.
    func findAgents() async {
        agentLocation = await AgentCLILocator.locate(in: defaults)
        if let found = agentLocation, found.executables[agent] == nil, let first = AgentCLI.allCases.first(where: { found.executables[$0] != nil }) {
            agent = first
        }
    }

    func makeCloudProvider() throws -> any LauncherAIProvider {
        switch serviceKind {
        case .endpoint: try makeEndpointProvider()
        case .agent: try makeAgentProvider(agent)
        }
    }

    func makeAgentProvider(_ agent: AgentCLI) throws -> AgentCLIProvider {
        guard let location = agentLocation, let executable = location.executables[agent],
              FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw LauncherAIError("\(agent.title) was not found. Open Settings to look again.")
        }
        return AgentCLIProvider(agent: agent, executable: executable, searchPath: location.searchPath)
    }

    private func makeEndpointProvider() throws -> ChatCompletionsLauncherAI {
        guard let endpoint else { throw LauncherAIError("Enter a valid base address in Settings.") }
        let model = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !model.isEmpty else { throw LauncherAIError("Enter a model name in Settings.") }
        let key = try endpointKey(for: endpoint)
        return ChatCompletionsLauncherAI(endpoint: endpoint, model: model, key: key.isEmpty ? nil : key)
    }

    private func endpointKey(for endpoint: ChatCompletionsLauncherAI.Endpoint) throws -> String {
        let key = try loadKey(for: endpoint)
        guard !key.isEmpty || endpoint.isLoopback else { throw LauncherAIError("Enter an API key in Settings.") }
        return key
    }
}
