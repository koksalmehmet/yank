// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AVFoundation

nonisolated enum MeetingAudio {
    /// One sound track as a 16-bit mono WAV file, written as the call goes on.
    final class Track {
        private let handle: FileHandle
        private var dataBytes: UInt32 = 0

        init(url: URL) throws {
            guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                throw CocoaError(.fileWriteUnknown)
            }
            handle = try FileHandle(forWritingTo: url)
            try handle.write(contentsOf: SavedRecording.waveHeader(dataBytes: 0, sampleRate: UInt32(AudioCapture.sampleRate)))
        }

        func append(_ samples: [Float]) throws {
            let bytes = samples.count * SavedRecording.bytesPerSample
            guard bytes <= Int(SavedRecording.maximumWavePayload - dataBytes) else { throw CocoaError(.fileWriteOutOfSpace) }
            var pcm = Data(capacity: bytes)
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
            try handle.write(contentsOf: SavedRecording.waveHeader(dataBytes: dataBytes, sampleRate: UInt32(AudioCapture.sampleRate)))
            try handle.close()
        }
    }

    static func joinTracks(in folder: URL) throws -> URL {
        let inputs = try ["you.wav", "them.wav"].map { try AVAudioFile(forReading: folder.appendingPathComponent($0)) }
        let frameCapacity: AVAudioFrameCount = 16_000
        let inputBuffers = try inputs.map { input in
            guard let buffer = AVAudioPCMBuffer(pcmFormat: input.processingFormat, frameCapacity: frameCapacity) else {
                throw CocoaError(.fileReadUnknown)
            }
            return buffer
        }
        let channels = AVAudioChannelCount(inputs.count)
        guard let format = AVAudioFormat(standardFormatWithSampleRate: AudioCapture.sampleRate, channels: channels),
              let storage = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: AudioCapture.sampleRate,
                                          channels: channels, interleaved: true),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCapacity),
              let outputChannels = buffer.floatChannelData else { throw CocoaError(.fileWriteUnknown) }
        let url = folder.appendingPathComponent("\(UUID().uuidString).wav")
        let output = try AVAudioFile(forWriting: url, settings: storage.settings,
                                     commonFormat: .pcmFormatFloat32, interleaved: false)
        while true {
            if Task.isCancelled { throw CancellationError() }
            for (input, inputBuffer) in zip(inputs, inputBuffers) {
                let remaining = max(0, input.length - input.framePosition)
                inputBuffer.frameLength = 0
                if remaining > 0 {
                    try input.read(into: inputBuffer, frameCount: AVAudioFrameCount(min(Int64(frameCapacity), remaining)))
                }
            }
            guard let count = inputBuffers.map(\.frameLength).max(), count > 0 else { break }
            buffer.frameLength = count
            for (index, inputBuffer) in inputBuffers.enumerated() {
                guard let channels = inputBuffer.floatChannelData else { throw CocoaError(.fileReadUnknown) }
                for frame in 0..<Int(count) {
                    outputChannels[index][frame] = frame < Int(inputBuffer.frameLength) ? channels[0][frame] : 0
                }
            }
            try output.write(from: buffer)
        }
        return url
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
