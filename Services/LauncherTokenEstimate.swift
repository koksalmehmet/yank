// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

struct LauncherTokenEstimate: Equatable, Sendable {
    static let bytesPerToken = 4
    static let nearLimitFraction = 0.8
    static let countPause: Duration = .milliseconds(400)

    let tokens: Int
    let limit: Int?
    let isEstimate: Bool

    var isNearLimit: Bool {
        guard let limit, limit > 0 else { return false }
        return Double(tokens) / Double(limit) >= Self.nearLimitFraction
    }

    var label: String {
        let count = tokens.formatted()
        let prefix = isEstimate ? "about " : ""
        if let limit {
            return "\(prefix)\(count) / \(limit.formatted()) tokens"
        }
        return "\(prefix)\(count) tokens"
    }

    static func local(text: String, model: String) -> Self {
        let tokens = text.isEmpty ? 0 : max(1, (text.utf8.count + bytesPerToken - 1) / bytesPerToken)
        return Self(tokens: tokens, limit: contextLimit(for: model), isEstimate: true)
    }

    static func confirmed(_ tokens: Int, model: String) -> Self {
        Self(tokens: tokens, limit: contextLimit(for: model), isEstimate: false)
    }
}

struct LauncherTokenMeterInput: Equatable, Sendable {
    struct CloudCount: Equatable, Sendable {
        let endpoint: ChatCompletionsLauncherAI.Endpoint
        let model: String
        let key: String?
    }

    let text: String
    let modelName: String
    let cloudCount: CloudCount?

    static func local(_ text: String, modelName: String) -> Self {
        Self(text: text, modelName: modelName, cloudCount: nil)
    }

    static func sent(_ text: String, provider: any LauncherAIProvider) -> Self {
        if let cloud = provider as? ChatCompletionsLauncherAI {
            return Self(
                text: text,
                modelName: cloud.model,
                cloudCount: .init(endpoint: cloud.endpoint, model: cloud.model, key: cloud.key)
            )
        }
        return Self(text: text, modelName: "", cloudCount: nil)
    }
}

extension LauncherTokenEstimate {

    static func contextLimit(for model: String) -> Int? {
        let name = model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !name.isEmpty else { return nil }
        let table: [(prefix: String, limit: Int)] = [
            ("gpt-4.1", 1_047_576),
            ("gpt-4o", 128_000),
            ("gpt-4-turbo", 128_000),
            ("gpt-4-32k", 32_768),
            ("gpt-4", 8_192),
            ("gpt-3.5", 16_385),
            ("o4", 200_000),
            ("o3", 200_000),
            ("o1", 200_000),
            ("claude-opus-4", 200_000),
            ("claude-sonnet-4", 200_000),
            ("claude-3-5", 200_000),
            ("claude-3", 200_000),
            ("claude", 200_000),
            ("gemini-2.5", 1_048_576),
            ("gemini-2", 1_048_576),
            ("gemini-1.5", 1_048_576),
            ("gemini", 1_048_576),
            ("grok-4", 256_000),
            ("grok-3", 131_072),
            ("grok-2", 131_072),
            ("grok", 131_072),
            ("deepseek", 128_000),
            ("llama-3", 128_000),
            ("llama", 8_192),
            ("mistral-large", 128_000),
            ("mistral", 32_768),
            ("qwen", 32_768),
        ]
        return table.first { name.hasPrefix($0.prefix) }?.limit
    }
}

enum LauncherTokenCounter {
    private struct AnthropicBody: Encodable {
        struct Message: Encodable {
            let role: String
            let content: String
        }

        let model: String
        let messages: [Message]
    }

    private struct AnthropicCount: Decodable {
        let inputTokens: Int

        enum CodingKeys: String, CodingKey { case inputTokens = "input_tokens" }
    }

    private struct GoogleBody: Encodable {
        struct Content: Encodable {
            struct Part: Encodable { let text: String }
            let parts: [Part]
        }

        let contents: [Content]
    }

    private struct GoogleCount: Decodable {
        let totalTokens: Int
    }

    private static let maximumResponseBytes = 16 * 1_024

    static func count(_ text: String, model: String, endpoint: ChatCompletionsLauncherAI.Endpoint, key: String?) async -> Int? {
        let host = endpoint.url.host?.lowercased() ?? ""
        if host == "api.anthropic.com" {
            return await anthropicCount(text, model: model, key: key)
        }
        if host == "generativelanguage.googleapis.com" {
            return await googleCount(text, model: model, key: key)
        }
        return nil
    }

    private static func anthropicCount(_ text: String, model: String, key: String?) async -> Int? {
        guard let key, !key.isEmpty, let url = URL(string: "https://api.anthropic.com/v1/messages/count_tokens") else {
            return nil
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(key, forHTTPHeaderField: "x-api-key")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        let body = AnthropicBody(model: model, messages: [.init(role: "user", content: text)])
        return await post(request, body: body, as: AnthropicCount.self)?.inputTokens
    }

    private static func googleCount(_ text: String, model: String, key: String?) async -> Int? {
        let encoded = model.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? model
        var parts = URLComponents()
        parts.scheme = "https"
        parts.host = "generativelanguage.googleapis.com"
        parts.percentEncodedPath = "/v1beta/models/\(encoded):countTokens"
        if let key, !key.isEmpty { parts.queryItems = [URLQueryItem(name: "key", value: key)] }
        guard let url = parts.url else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body = GoogleBody(contents: [.init(parts: [.init(text: text)])])
        return await post(request, body: body, as: GoogleCount.self)?.totalTokens
    }

    private static func post<Body: Encodable, Reply: Decodable>(
        _ request: URLRequest, body: Body, as reply: Reply.Type
    ) async -> Reply? {
        var request = request
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        do {
            request.httpBody = try JSONEncoder().encode(body)
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  data.count <= maximumResponseBytes else {
                Log.app.warning("The service did not return a token count.")
                return nil
            }
            return try JSONDecoder().decode(Reply.self, from: data)
        } catch {
            Log.app.warning("Could not count tokens with the service: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }
}
