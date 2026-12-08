// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import CoreMedia
import ScreenCaptureKit
import os

/// Records the sound this Mac plays, such as the other people on a call, as 16 kHz mono float samples.
/// It needs the Screen Recording permission. Yank's own sound is left out.
final class SystemAudioCapture: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    enum Failure: Error {
        case noDisplay
        case notAllowed
    }

    private static let videoSide = 2
    private static let videoInterval = CMTime(value: 1, timescale: 1)

    private let queue = DispatchQueue(label: "com.thepatientzero.yank.system-audio")
    private let samples = OSAllocatedUnfairLock(initialState: [Float]())
    private var stream: SCStream?

    func start() async throws(Failure) {
        let display: SCDisplay
        do {
            guard let first = try await SCShareableContent.current.displays.first else { throw Failure.noDisplay }
            display = first
        } catch let failure as Failure {
            throw failure
        } catch {
            throw .notAllowed
        }
        let configuration = SCStreamConfiguration()
        configuration.capturesAudio = true
        configuration.excludesCurrentProcessAudio = true
        configuration.sampleRate = Int(AudioCapture.sampleRate)
        configuration.channelCount = 1
        // Only the sound is wanted, so the picture stays as small and as rare as it can.
        configuration.width = Self.videoSide
        configuration.height = Self.videoSide
        configuration.minimumFrameInterval = Self.videoInterval
        let stream = SCStream(filter: SCContentFilter(display: display, excludingWindows: []),
                              configuration: configuration, delegate: self)
        do {
            try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
            try await stream.startCapture()
        } catch {
            throw .notAllowed
        }
        self.stream = stream
    }

    /// Everything heard since the last call, while listening goes on.
    func drain() -> [Float] {
        samples.withLock { taken in
            let heard = taken
            taken.removeAll(keepingCapacity: true)
            return heard
        }
    }

    /// Stops listening and returns everything heard since the last drain.
    func stop() async -> [Float] {
        if let stream {
            do {
                try await stream.stopCapture()
            } catch {
                Log.app.warning("The call's sound did not stop cleanly.")
            }
        }
        stream = nil
        return drain()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, sampleBuffer.isValid else { return }
        do {
            try sampleBuffer.withAudioBufferList { list, _ in
                guard let first = list.first, let data = first.mData else { return }
                let count = Int(first.mDataByteSize) / MemoryLayout<Float>.size
                let chunk = Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: Float.self), count: count))
                samples.withLock { $0.append(contentsOf: chunk) }
            }
        } catch {
            Log.app.warning("Could not read a piece of the call's sound.")
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        Log.app.warning("The call's sound stopped.")
    }
}
