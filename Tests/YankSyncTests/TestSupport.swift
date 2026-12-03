// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation
import Testing
@_spi(SelfTest) @testable import YankSync

enum TestBackend {
    static var primitives: (any SyncPrimitives)? {
        #if canImport(CryptoKit)
        AppleSyncPrimitives()
        #else
        nil
        #endif
    }
}

let repository = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

func hex(_ text: String) throws -> Data {
    let utf8 = Array(text.utf8)
    try #require(utf8.count.isMultiple(of: 2))
    return try Data(stride(from: 0, to: utf8.count, by: 2).map {
        try #require(UInt8(String(decoding: utf8[$0...($0 + 1)], as: UTF8.self), radix: 16))
    })
}

func changed(_ bytes: Data) -> Data {
    var copy = Data(bytes)
    if let first = copy.first { copy[copy.startIndex] = first ^ 1 }
    return copy
}

func checkFramedChanges(_ fields: [Data], error: SyncError,
                        _ open: (Data) throws -> Void) throws {
    for index in fields.indices {
        var fields = fields
        fields[index] = changed(fields[index])
        let modified = try Wire.frame(fields)
        #expect(throws: error, "Field \(index)") { try open(modified) }
    }
}

struct ScratchFiles {
    let directory: URL

    init() throws {
        directory = repository.appendingPathComponent(".build/YankSyncTests/\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    func handle(_ name: String, contents: Data = Data()) throws -> FileHandle {
        let url = directory.appendingPathComponent(name)
        try contents.write(to: url)
        return try FileHandle(forUpdating: url)
    }

    func remove() throws {
        try FileManager.default.removeItem(at: directory)
    }
}
