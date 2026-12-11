// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation
import Observation

@MainActor
@Observable
final class IOSSpeechProviderSettings {
    static let shared = IOSSpeechProviderSettings()

    private static let enabledKey = "yank.speechProvider.enabled"
    private static let addressKey = "yank.speechProvider.address"
    private static let modelKey = "yank.speechProvider.model"
    private static let service = "com.thepatientzero.yank.SpeechProvider"
    private static let groupSuffix = ".com.thepatientzero.yank.speech"

    private let defaults = UserDefaults.standard
    @ObservationIgnored private var keychain: PushKeychain?

    var enabled: Bool {
        didSet { defaults.set(enabled, forKey: Self.enabledKey) }
    }
    private(set) var address: String
    private(set) var model: String

    private init() {
        enabled = UserDefaults.standard.bool(forKey: Self.enabledKey)
        address = UserDefaults.standard.string(forKey: Self.addressKey) ?? ""
        model = UserDefaults.standard.string(forKey: Self.modelKey) ?? ""
    }

    var isConfigured: Bool { enabled && Self.endpoint(address) != nil }

    func provider() throws -> SpeechProvider? {
        guard enabled, let base = Self.endpoint(address) else { return nil }
        let key = try savedKey(for: base)
        return SpeechProvider(base: base, key: key,
                              model: model.isEmpty ? SpeechProvider.defaultModel : model)
    }

    func hasSavedKey() throws -> Bool {
        guard let base = Self.endpoint(address) else { return false }
        return try savedKey(for: base) != nil
    }

    func save(address: String, model: String, newKey: String) throws {
        let base = Self.endpoint(address)
        let cleanedAddress = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = newKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleanedAddress.isEmpty || base != nil else { throw ConfigurationError.invalidAddress }
        guard key.utf8.allSatisfy({ (33...126).contains($0) }) else { throw ConfigurationError.invalidKey }
        if !key.isEmpty {
            guard let base else { throw ConfigurationError.invalidAddress }
            try credentialStore().store(key, service: Self.service, account: base.absoluteString)
        } else {
            let previous = Self.endpoint(self.address)
            if previous?.host != base?.host {
                if let base { try credentialStore().delete(service: Self.service, account: base.absoluteString) }
                if let previous { try credentialStore().delete(service: Self.service, account: previous.absoluteString) }
            }
        }
        self.address = base?.absoluteString ?? ""
        self.model = model.trimmingCharacters(in: .whitespacesAndNewlines)
        defaults.set(self.address, forKey: Self.addressKey)
        defaults.set(self.model, forKey: Self.modelKey)
    }

    func removeSavedKey() throws {
        guard let base = Self.endpoint(address) else { return }
        try credentialStore().delete(service: Self.service, account: base.absoluteString)
    }

    private func savedKey(for base: URL) throws -> String? {
        try credentialStore().load(String.self, service: Self.service, account: base.absoluteString)
    }

    private func credentialStore() throws -> PushKeychain {
        if let keychain { return keychain }
        let store = try PushKeychain.shared(groupSuffix: Self.groupSuffix)
        keychain = store
        return store
    }

    private static func endpoint(_ address: String) -> URL? {
        let value = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: value, encodingInvalidCharacters: false),
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == "https", let host = parts.host?.lowercased(), !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.port.map({ (1...65_535).contains($0) }) ?? true else { return nil }
        parts.scheme = "https"
        parts.host = host
        if parts.port == 443 { parts.port = nil }
        var path = parts.percentEncodedPath
        while path.last == "/" { path.removeLast() }
        parts.percentEncodedPath = path
        return parts.url
    }

    enum ConfigurationError: LocalizedError {
        case invalidAddress
        case invalidKey

        var errorDescription: String? {
            switch self {
            case .invalidAddress: "Enter an HTTPS address for your speech provider."
            case .invalidKey: "Enter an API key without spaces or line breaks."
            }
        }
    }
}

@MainActor
struct IOSSpeechTranscriber {
    static let fallbackNotice = "Using on-device speech"

    private let engine: SpeechEngine
    private let fields: SyncedSettingFields
    private let model: SpeechModel?
    private let providerSettings = IOSSpeechProviderSettings.shared

    init(engine: SpeechEngine, fields: SyncedSettingFields, models: [SpeechModel] = IOSSpeechModels.store.installed()) {
        self.engine = engine
        self.fields = fields
        model = models.first { $0.transcribes && $0.id == fields.speechModel } ?? models.first(where: \.transcribes)
    }

    var isReady: Bool { model != nil || providerSettings.isConfigured }

    var missingSetupMessage: String {
        if providerSettings.enabled { return "Enter a provider address in Voice settings or add a speech model." }
        return SpeechError.noModel.message
    }

    var language: String? {
        if let model { return IOSSpeechSettings.languageHint(fields.speechLanguage, forModel: model.id) }
        return providerLanguage
    }

    private var providerLanguage: String? { IOSSpeechSettings.languageHint(fields.speechLanguage) }
    private var vocabulary: [SpeechVocabularyEntry] { fields.vocabulary ?? [] }

    func transcribe(_ samples: [Float], meetingStart: Int64? = nil, allowsProvider: Bool = true,
                    onFallback: @MainActor () -> Void) async throws(SpeechError) -> SpokenText {
        guard !Task.isCancelled else { throw .failed }
        if allowsProvider, samples.count >= SpeechEngine.minimumSamples,
           let text = try await attemptProvider(onFallback: onFallback, operation: { provider in
               try await provider.transcribe(samples, language: providerLanguage, vocabulary: vocabulary)
           }) {
            let spoken = SpokenText(text: text, segments: [])
            guard let meetingStart else { return spoken }
            try await engine.followMeetingSpeakers(samples)
            let segments = await engine.meetingSegments(spoken, sampleCount: samples.count, startMs: meetingStart)
            return SpokenText(text: text, segments: segments)
        }
        if samples.count < SpeechEngine.minimumSamples, model == nil { throw .tooShort }
        guard let model else { throw .noModel }
        if let meetingStart {
            let segments = try await engine.transcribeChunk(samples, startMs: meetingStart, model: model.id,
                                                            language: language, vocabulary: vocabulary)
            return SpokenText(text: "", segments: segments)
        }
        return try await engine.transcribe(samples, model: model.id, language: language, vocabulary: vocabulary)
    }

    func transcribeMemo(at file: URL, onFallback: @MainActor () -> Void) async throws(SpeechError) -> String? {
        if let text = try await attemptProvider(onFallback: onFallback, operation: { provider in
            try await provider.transcribe(file: file, language: providerLanguage, vocabulary: vocabulary)
        }) {
            return text
        }
        guard let model else { return nil }
        return try await engine.transcribe(fileAt: file, model: model.id, language: language, vocabulary: vocabulary).text
    }

    private func attemptProvider(
        onFallback: @MainActor () -> Void,
        operation: @MainActor (SpeechProvider) async throws -> String
    ) async throws(SpeechError) -> String? {
        guard !Task.isCancelled else { throw .failed }
        do {
            guard let provider = try providerSettings.provider() else { return nil }
            let text = try await operation(provider)
            guard !Task.isCancelled else { throw SpeechError.failed }
            return text
        } catch {
            guard !Task.isCancelled else { throw .failed }
            speechLog.warning("The speech provider could not transcribe the recording.")
            guard model != nil else { throw .providerFailed }
            onFallback()
            return nil
        }
    }
}
