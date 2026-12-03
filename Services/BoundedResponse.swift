// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

/// Enforce the byte limit while streaming because Content-Length can be missing or wrong.
enum BoundedResponse {
    /// Buffer chunks to avoid a Data append for every byte yielded by AsyncBytes.
    private static let chunkSize = 16 * 1_024
    private static let privateFileMode = 0o600

    static func load(
        _ request: URLRequest,
        what: String,
        maximumBytes: Int,
        session: URLSession = .shared
    ) async throws -> (Data, URLResponse) {
        let (stream, response) = try await session.bytes(for: request)

        if response.expectedContentLength > Int64(maximumBytes) {
            throw UpdateError.responseTooLarge(what: what, limitBytes: maximumBytes)
        }

        var data = Data()
        data.reserveCapacity(min(maximumBytes, chunkSize))
        var chunk = [UInt8]()
        chunk.reserveCapacity(chunkSize)

        for try await byte in stream {
            chunk.append(byte)
            if chunk.count == chunkSize {
                data.append(contentsOf: chunk)
                chunk.removeAll(keepingCapacity: true)
                if data.count > maximumBytes {
                    throw UpdateError.responseTooLarge(what: what, limitBytes: maximumBytes)
                }
            }
        }
        data.append(contentsOf: chunk)
        guard data.count <= maximumBytes else {
            throw UpdateError.responseTooLarge(what: what, limitBytes: maximumBytes)
        }

        return (data, response)
    }

    /// Validate the headers before writing. Delete the partial file on failure or cancellation.
    static func download(
        _ request: URLRequest,
        what: String,
        maximumBytes: Int,
        validateResponse: @Sendable (URLResponse) throws -> Void,
        session: URLSession = .shared
    ) async throws -> (URL, URLResponse) {
        let (stream, response) = try await session.bytes(for: request)
        try validateResponse(response)

        if response.expectedContentLength > Int64(maximumBytes) {
            throw UpdateError.responseTooLarge(what: what, limitBytes: maximumBytes)
        }

        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("yank-download-\(UUID().uuidString)")
        guard FileManager.default.createFile(
            atPath: fileURL.path,
            contents: nil,
            attributes: [.posixPermissions: privateFileMode]
        ) else {
            throw UpdateError.underlying(operation: what, message: "could not create a temporary file")
        }

        do {
            let handle = try FileHandle(forWritingTo: fileURL)
            do {
                try await write(stream, to: handle, what: what, maximumBytes: maximumBytes)
            } catch {
                // Close before the file is deleted; the stream error is the one to report.
                try? handle.close()
                throw error
            }
            try handle.close()
        } catch {
            try? FileManager.default.removeItem(at: fileURL)
            throw error
        }

        return (fileURL, response)
    }

    private static func write(
        _ stream: URLSession.AsyncBytes,
        to handle: FileHandle,
        what: String,
        maximumBytes: Int
    ) async throws {
        var written = 0
        var chunk = [UInt8]()
        chunk.reserveCapacity(chunkSize)

        for try await byte in stream {
            chunk.append(byte)
            if chunk.count == chunkSize {
                written += chunk.count
                guard written <= maximumBytes else {
                    throw UpdateError.responseTooLarge(what: what, limitBytes: maximumBytes)
                }
                try handle.write(contentsOf: chunk)
                chunk.removeAll(keepingCapacity: true)
            }
        }
        written += chunk.count
        guard written <= maximumBytes else {
            throw UpdateError.responseTooLarge(what: what, limitBytes: maximumBytes)
        }
        try handle.write(contentsOf: chunk)
    }
}
