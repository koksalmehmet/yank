// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

#if canImport(Security)
import Security
#endif
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct SyncHTTPResponse: Sendable {
    public let status: Int
    public let headers: [String: String]
    public let body: Data

    public init(status: Int, headers: [String: String] = [:], body: Data = Data()) {
        self.status = status
        self.headers = headers
        self.body = body
    }

    func header(_ name: String) -> String? {
        headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    var mediaType: String? {
        header("Content-Type")?.split(separator: ";", maxSplits: 1).first?
            .trimmingCharacters(in: .whitespaces).lowercased()
    }

    var isHTML: Bool { mediaType == "text/html" || mediaType == "application/xhtml+xml" }
}

public protocol SyncHTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws(SyncHTTPError) -> SyncHTTPResponse
    func upload(_ request: URLRequest, from file: URL) async throws(SyncHTTPError) -> SyncHTTPResponse
    func download(_ request: URLRequest, to file: URL) async throws(SyncHTTPError) -> SyncHTTPResponse
}

final class RefuseRedirects: NSObject, URLSessionTaskDelegate {
    let localCertificate: Data?

    init(localCertificate: Data? = nil) {
        self.localCertificate = localCertificate
    }

    #if canImport(Security)
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard let localCertificate else { return completionHandler(.performDefaultHandling, nil) }
        let space = challenge.protectionSpace
        guard space.host == "127.0.0.1", space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = space.serverTrust, let leaf = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let first = leaf.first, SecCertificateCopyData(first) as Data == localCertificate else {
            return completionHandler(.cancelAuthenticationChallenge, nil)
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }
    #endif

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

public final class URLSessionSyncTransport: SyncHTTPTransport {
    private let session: URLSession

    public convenience init() { self.init(localCertificate: nil) }

    init(localCertificate: Data?) {
        let configuration = URLSessionConfiguration.ephemeral
        if localCertificate != nil { configuration.connectionProxyDictionary = [:] }
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        session = URLSession(configuration: configuration, delegate: RefuseRedirects(localCertificate: localCertificate), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    public func send(_ request: URLRequest) async throws(SyncHTTPError) -> SyncHTTPResponse {
        guard !Task.isCancelled else { throw .cancelled }
        do {
            let (body, response) = try await session.data(for: request)
            return try Self.response(response, body: body)
        } catch {
            throw Self.failure(error)
        }
    }

    public func upload(_ request: URLRequest, from file: URL) async throws(SyncHTTPError) -> SyncHTTPResponse {
        guard !Task.isCancelled else { throw .cancelled }
        do {
            let (body, response) = try await session.upload(for: request, fromFile: file)
            return try Self.response(response, body: body)
        } catch {
            throw Self.failure(error)
        }
    }

    public func download(_ request: URLRequest, to file: URL) async throws(SyncHTTPError) -> SyncHTTPResponse {
        guard !Task.isCancelled else { throw .cancelled }
        let location: URL
        let response: URLResponse
        do {
            (location, response) = try await session.download(for: request)
        } catch {
            throw Self.failure(error)
        }
        do {
            defer { try? FileManager.default.removeItem(at: location) }
            try Task.checkCancellation()
            let metadata = try Self.response(response)
            if (200..<300).contains(metadata.status) {
                guard !metadata.isHTML else { throw SyncHTTPError.unreachable }
                try FileManager.default.moveItem(at: location, to: file)
                return metadata
            }
            let handle = try FileHandle(forReadingFrom: location)
            defer { try? handle.close() }
            let errorBodyLimit = 64 * 1024
            return SyncHTTPResponse(status: metadata.status, headers: metadata.headers,
                                    body: try handle.read(upToCount: errorBodyLimit) ?? Data())
        } catch {
            if error is CancellationError { throw .cancelled }
            if let failure = error as? SyncHTTPError { throw failure }
            throw .fileIO
        }
    }

    private static func response(_ response: URLResponse, body: Data = Data()) throws(SyncHTTPError)
        -> SyncHTTPResponse {
        guard let response = response as? HTTPURLResponse else { throw .invalidResponse }
        var headers: [String: String] = [:]
        for (key, value) in response.allHeaderFields {
            if let name = key as? String, let text = value as? String { headers[name] = text }
        }
        return SyncHTTPResponse(status: response.statusCode, headers: headers, body: body)
    }

    static func failure(_ error: any Error) -> SyncHTTPError {
        if let failure = error as? SyncHTTPError { return failure }
        if Task.isCancelled || error is CancellationError { return .cancelled }
        switch (error as? URLError)?.code {
        case .cancelled: return .cancelled
        case .notConnectedToInternet: return .network
        default: return .unreachable
        }
    }
}
