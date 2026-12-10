// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

#if os(macOS)
import CFNetwork
#endif
import Foundation

struct SpeechProvider: Sendable {
    static let defaultModel = "whisper-1"
    static let fallbackMessage = "The speech provider couldn’t respond. Yank is using this device to transcribe."
    private static let maximumAudioBytes = 25 * 1_024 * 1_024
    private static let maximumResponseBytes = 1_024 * 1_024
    private static let timeout: TimeInterval = 90

    let base: URL
    #if os(macOS)
    let isLoopback: Bool
    #endif
    let key: String?
    let model: String

    private struct Reply: Decodable {
        let text: String
    }

    func transcribe(_ samples: [Float], language: String?, vocabulary: [SpeechVocabularyEntry]) async throws -> String {
        guard samples.count < (Self.maximumAudioBytes - SavedRecording.waveHeaderSize) / SavedRecording.bytesPerSample
        else { throw SpeechError.providerFailed }
        let payloadSize = samples.count * SavedRecording.bytesPerSample
        var wave = SavedRecording.waveHeader(dataBytes: UInt32(payloadSize), sampleRate: UInt32(SpeechEngine.sampleRate))
        wave.reserveCapacity(wave.count + payloadSize)
        for sample in samples {
            let value = sample.isFinite ? max(-1, min(1, sample)) : 0
            withUnsafeBytes(of: Int16(value * Float(Int16.max)).littleEndian) { wave.append(contentsOf: $0) }
        }
        return try await post(wave, name: "speech.wav", mime: "audio/wav", language: language, vocabulary: vocabulary)
    }

    func transcribe(file: URL, language: String?, vocabulary: [SpeechVocabularyEntry]) async throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer {
            do { try handle.close() }
            catch { speechLog.warning("Could not close audio after reading it for transcription.") }
        }
        guard let audio = try handle.read(upToCount: Self.maximumAudioBytes + 1),
              audio.count <= Self.maximumAudioBytes else { throw SpeechError.providerFailed }
        return try await post(audio, name: "speech.m4a", mime: "audio/mp4", language: language, vocabulary: vocabulary)
    }

    private func post(_ audio: Data, name: String, mime: String, language: String?,
                      vocabulary: [SpeechVocabularyEntry]) async throws -> String {
        try Task.checkCancellation()
        let boundary = UUID().uuidString
        var body = Data()
        func append(_ value: String) { body.append(contentsOf: value.utf8) }
        func field(_ name: String, _ value: String) {
            append("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n")
        }
        field("model", model)
        if let language, let code = language.split(separator: "-").first {
            field("language", code.lowercased())
        }
        if !vocabulary.isEmpty {
            field("prompt", vocabulary.map(\.term).joined(separator: ", "))
        }
        append("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(name)\"\r\n")
        append("Content-Type: \(mime)\r\n\r\n")
        body.append(audio)
        append("\r\n--\(boundary)--\r\n")

        var request = URLRequest(url: base.appendingPathComponent("audio").appendingPathComponent("transcriptions"))
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let key { request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization") }
        request.httpBody = body

        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = Self.timeout
        configuration.timeoutIntervalForResource = Self.timeout
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        #if os(macOS)
        if isLoopback {
            configuration.connectionProxyDictionary = [
                kCFNetworkProxiesHTTPEnable as String: false,
                kCFNetworkProxiesHTTPSEnable as String: false,
                kCFNetworkProxiesSOCKSEnable as String: false,
                kCFNetworkProxiesProxyAutoConfigEnable as String: false,
                kCFNetworkProxiesProxyAutoDiscoveryEnable as String: false
            ]
        }
        #endif
        let session = URLSession(configuration: configuration, delegate: RefuseRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw SpeechError.providerFailed
        }
        var reply = Data()
        for try await byte in bytes {
            guard reply.count < Self.maximumResponseBytes else { throw SpeechError.providerFailed }
            reply.append(byte)
        }
        return try JSONDecoder().decode(Reply.self, from: reply).text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
