// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

/// The recording of a meeting, kept on this Mac next to the Saved item's id. It never syncs, and it goes when the
/// person deletes the meeting.
nonisolated enum MeetingAudio {
    /// One sound track as a 16-bit mono WAV file, written as the call goes on.
    final class Track {
        private static let headerBytes = 44
        private static let bitsPerSample: UInt16 = 16
        private static let bytesPerSample = 2

        private let handle: FileHandle
        private var dataBytes: UInt32 = 0

        init(url: URL) throws {
            guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                throw CocoaError(.fileWriteUnknown)
            }
            handle = try FileHandle(forWritingTo: url)
            try handle.write(contentsOf: Self.header(dataBytes: 0))
        }

        func append(_ samples: [Float]) throws {
            var pcm = Data(capacity: samples.count * Self.bytesPerSample)
            for sample in samples {
                let value = Int16(max(-1, min(1, sample)) * Float(Int16.max))
                withUnsafeBytes(of: value.littleEndian) { pcm.append(contentsOf: $0) }
            }
            try handle.write(contentsOf: pcm)
            dataBytes += UInt32(pcm.count)
        }

        /// Finishes the file with its true length.
        func close() throws {
            try handle.seek(toOffset: 0)
            try handle.write(contentsOf: Self.header(dataBytes: dataBytes))
            try handle.close()
        }

        private static func header(dataBytes: UInt32) -> Data {
            var data = Data(capacity: headerBytes)
            func text(_ value: String) { data.append(contentsOf: Array(value.utf8)) }
            func number<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
            let sampleRate = UInt32(AudioCapture.sampleRate)
            text("RIFF")
            number(UInt32(headerBytes - 8) + dataBytes)
            text("WAVEfmt ")
            number(UInt32(16))
            number(UInt16(1))
            number(UInt16(1))
            number(sampleRate)
            number(sampleRate * UInt32(bytesPerSample))
            number(UInt16(bytesPerSample))
            number(bitsPerSample)
            text("data")
            number(dataBytes)
            return data
        }
    }

    static func directory(in root: URL, id: UUID) -> URL {
        root.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    /// Makes the meeting's folder, left out of backups.
    static func prepare(in root: URL, id: UUID) throws -> URL {
        let folder = directory(in: root, id: id)
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        var excluded = root
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try excluded.setResourceValues(values)
        return folder
    }

    /// Removes the recordings of meetings that were deleted.
    static func remove(deleted: Set<UUID>, in root: URL) {
        guard let folders = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return }
        for name in folders where UUID(uuidString: name).map(deleted.contains) == true {
            do {
                try FileManager.default.removeItem(at: root.appendingPathComponent(name, isDirectory: true))
            } catch {
                Log.store.warning("Could not remove the recording of a deleted meeting.")
            }
        }
    }
}
