// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

enum IOSLauncherLibraryReader {
    static let keyboardMaxBytes = 512 * 1_024

    static func load(from directory: URL, maxBytes: Int? = nil) throws -> LauncherLibrary? {
        let url = directory.appendingPathComponent("library.json")
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular else {
                throw CocoaError(.fileReadCorruptFile)
            }
            if let maxBytes,
               let size = (attributes[.size] as? NSNumber)?.int64Value,
               size > Int64(maxBytes) {
                throw CocoaError(.fileReadTooLarge)
            }
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return nil
        }
        let data: Data
        if let maxBytes {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            let readLimit = maxBytes + 1
            var buffer = Data()
            while buffer.count < readLimit {
                let chunk = try handle.read(upToCount: readLimit - buffer.count) ?? Data()
                if chunk.isEmpty { break }
                buffer.append(chunk)
            }
            guard buffer.count <= maxBytes else {
                throw CocoaError(.fileReadTooLarge)
            }
            data = buffer
        } else {
            data = try Data(contentsOf: url, options: .mappedIfSafe)
        }
        return try JSONDecoder().decode(LauncherLibrary.self, from: data)
    }
}
