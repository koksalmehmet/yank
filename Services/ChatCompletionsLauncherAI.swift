// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import CFNetwork
import Foundation

struct ChatCompletionsLauncherAI: LauncherAIProvider {
    var sendsOffDevice: Bool { true }

    struct Endpoint: Equatable, Sendable {
        let base: URL
        let url: URL
        let isLoopback: Bool

        init?(_ address: String) {
            let address = address.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let base = URL(string: address, encodingInvalidCharacters: false),
                  var parts = URLComponents(url: base, resolvingAgainstBaseURL: false),
                  let scheme = parts.scheme?.lowercased(),
                  let host = parts.host?.lowercased(), !host.isEmpty,
                  parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
                  parts.port.map({ (1...65_535).contains($0) }) ?? true else { return nil }
            let octets = host.split(separator: ".", omittingEmptySubsequences: false)
            isLoopback = host == "localhost" || host == "[::1]" || host == "::1"
                || (octets.count == 4 && octets.first == "127" && octets.allSatisfy { octet in
                    UInt8(octet).map { String($0) == octet } ?? false
                })
            guard scheme == "https" || (scheme == "http" && isLoopback) else { return nil }
            parts.scheme = scheme
            parts.host = host
            if (scheme == "https" && parts.port == 443) || (scheme == "http" && parts.port == 80) {
                parts.port = nil
            }
            var path = parts.percentEncodedPath
            while path.last == "/" { path.removeLast() }
            parts.percentEncodedPath = path
            guard let baseURL = parts.url else { return nil }
            self.base = baseURL
            parts.percentEncodedPath = path + "/chat/completions"
            guard let endpoint = parts.url else { return nil }
            url = endpoint
        }
    }

    private struct Body: Encodable {
        struct Message: Encodable {
            enum Content: Encodable {
                case text(String)
                case parts([Part])

                struct Part: Encodable {
                    let type: String
                    let text: String?
                    let imageURL: ImageURL?

                    struct ImageURL: Encodable {
                        let url: String
                    }

                    enum CodingKeys: String, CodingKey {
                        case type, text
                        case imageURL = "image_url"
                    }

                    func encode(to encoder: Encoder) throws {
                        var container = encoder.container(keyedBy: CodingKeys.self)
                        try container.encode(type, forKey: .type)
                        try container.encodeIfPresent(text, forKey: .text)
                        try container.encodeIfPresent(imageURL, forKey: .imageURL)
                    }
                }

                func encode(to encoder: Encoder) throws {
                    switch self {
                    case let .text(text):
                        var container = encoder.singleValueContainer()
                        try container.encode(text)
                    case let .parts(parts):
                        var container = encoder.unkeyedContainer()
                        try container.encode(contentsOf: parts)
                    }
                }
            }

            let role: String
            let content: Content
        }

        let model: String
        let messages: [Message]
        let stream = true
    }

    private struct Chunk: Decodable {
        struct Choice: Decodable {
            struct Delta: Decodable { let content: String? }
            let index: Int?
            let delta: Delta?
            let finishReason: String?

            enum CodingKeys: String, CodingKey {
                case index, delta
                case finishReason = "finish_reason"
            }
        }

        struct Failure: Decodable {
            let message: String

            init(from decoder: Decoder) throws {
                if let text = try? decoder.singleValueContainer().decode(String.self) {
                    message = text
                } else {
                    message = try decoder.container(keyedBy: CodingKeys.self).decode(String.self, forKey: .message)
                }
            }

            private enum CodingKeys: String, CodingKey { case message }
        }

        let choices: [Choice]?
        let error: Failure?
    }

    private struct Events {
        private static let maximumBytes = 256 * 1_024
        private var line: [UInt8] = []
        private var data = Data()
        private var previousWasCR = false

        mutating func consume(_ byte: UInt8) throws -> Data? {
            defer { previousWasCR = byte == 13 }
            if byte == 10, previousWasCR { return nil }
            guard byte == 10 || byte == 13 else {
                guard line.count + data.count < Self.maximumBytes else {
                    throw LauncherAIError("The service sent an oversized response.")
                }
                line.append(byte)
                return nil
            }
            if line.isEmpty {
                guard !data.isEmpty else { return nil }
                defer { data.removeAll(keepingCapacity: true) }
                return data.dropLast()
            }
            defer { line.removeAll(keepingCapacity: true) }
            if line.starts(with: "data:".utf8) {
                let payload = line.dropFirst("data:".utf8.count)
                data.append(contentsOf: payload.first == 32 ? payload.dropFirst() : payload)
                data.append(10)
            }
            return nil
        }
    }

    private static let errorBodyLimit = 16 * 1_024
    let endpoint: Endpoint
    let model: String
    let key: String?

    func stream(_ input: LauncherAIRequest, update: @MainActor @Sendable (String) -> Void) async throws {
        var request = URLRequest(url: endpoint.url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        if let key { request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization") }
        let userContent: Body.Message.Content
        if let image = input.imagePNG {
            userContent = .parts([
                .init(type: "text", text: input.text, imageURL: nil),
                .init(type: "image_url", text: nil, imageURL: .init(url: "data:image/png;base64,\(image.base64EncodedString())"))
            ])
        } else {
            userContent = .text(input.text)
        }
        request.httpBody = try JSONEncoder().encode(Body(model: model, messages: [
            .init(role: "system", content: .text(input.instructions)),
            .init(role: "user", content: userContent)
        ]))

        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        if endpoint.isLoopback {
            configuration.connectionProxyDictionary = [
                kCFNetworkProxiesHTTPEnable as String: false,
                kCFNetworkProxiesHTTPSEnable as String: false,
                kCFNetworkProxiesSOCKSEnable as String: false,
                kCFNetworkProxiesProxyAutoConfigEnable as String: false,
                kCFNetworkProxiesProxyAutoDiscoveryEnable as String: false
            ]
        }
        let session = URLSession(configuration: configuration, delegate: RefuseRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let (bytes, response) = try await session.bytes(for: request)
            guard let response = response as? HTTPURLResponse else {
                throw LauncherAIError("The service sent an invalid response.")
            }
            let decoder = JSONDecoder()
            guard (200..<300).contains(response.statusCode), response.mimeType == "text/event-stream" else {
                var body = Data()
                for try await byte in bytes {
                    body.append(byte)
                    if body.count == Self.errorBodyLimit { break }
                }
                let failure = (try? decoder.decode(Chunk.self, from: body))?.error
                let fallback = (200..<300).contains(response.statusCode)
                    ? "The service did not return a stream." : "The service returned HTTP \(response.statusCode)."
                throw LauncherAIError(errorLine(failure?.message, fallback: fallback))
            }

            var events = Events()
            var answer = ""
            var finished = false
            for try await byte in bytes {
                guard let data = try events.consume(byte), !data.isEmpty else { continue }
                try Task.checkCancellation()
                if data.elementsEqual("[DONE]".utf8) { return }
                let chunk = try decoder.decode(Chunk.self, from: data)
                if let error = chunk.error {
                    throw LauncherAIError(errorLine(error.message, fallback: "The service could not complete the request."))
                }
                if let choice = chunk.choices?.first(where: { ($0.index ?? 0) == 0 }) {
                    if let delta = choice.delta?.content, !delta.isEmpty {
                        answer += delta
                        await update(answer)
                    }
                    finished = choice.finishReason != nil
                }
            }
            guard finished else { throw LauncherAIError("The connection to the service ended early.") }
        } onCancel: {
            session.invalidateAndCancel()
        }
    }

    private func errorLine(_ message: String?, fallback: String) -> String {
        guard var message else { return fallback }
        if let key { message = message.replacingOccurrences(of: key, with: "•••") }
        let line = message.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
        let maximumLength = 160
        guard !line.isEmpty else { return fallback }
        return line.count > maximumLength ? String(line.prefix(maximumLength)) + "…" : line
    }
}
