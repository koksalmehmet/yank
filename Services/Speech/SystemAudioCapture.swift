// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import CoreMedia
import ScreenCaptureKit
import os

/// Records the sound this Mac plays, such as the other people on a call, as 16 kHz mono float samples.
/// It needs the Screen Recording permission. Yank's own sound is left out. The samples follow the clock: when the
/// system sends no sound for a while, that time is filled with silence, so they line up with the microphone.
final class SystemAudioCapture: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    enum Failure: Error {
        case noDisplay
        case notAllowed
    }

    private static let videoSide = 2
    private static let videoInterval = CMTime(value: 1, timescale: 1)
    /// A pause shorter than this in the delivery of sound is jitter, not silence.
    private static let silenceSeconds = 0.25

    private struct Heard {
        var samples: [Float] = []
        /// Every sample kept since the start, including the silence that was filled in.
        var count = 0
        /// The moment listening began, on the clock that stamps the sound.
        var origin = CMTime.invalid
    }

    private let queue = DispatchQueue(label: "com.thepatientzero.yank.system-audio")
    private let heard = OSAllocatedUnfairLock(initialState: Heard())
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
        configuration.sampleRate = SpeechEngine.sampleRate
        configuration.channelCount = 1
        // Only the sound is wanted, so the picture stays as small and as rare as it can.
        configuration.width = Self.videoSide
        configuration.height = Self.videoSide
        configuration.minimumFrameInterval = Self.videoInterval
        let stream = SCStream(filter: SCContentFilter(display: display, excludingWindows: []),
                              configuration: configuration, delegate: self)
        heard.withLock { $0 = Heard(origin: CMClockGetTime(CMClockGetHostTimeClock())) }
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
        heard.withLock { state in
            let taken = state.samples
            state.samples.removeAll(keepingCapacity: true)
            return taken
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
                let stamp = sampleBuffer.presentationTimeStamp
                heard.withLock { Self.append(chunk, stampedAt: stamp, to: &$0) }
            }
        } catch {
            Log.app.warning("Could not read a piece of the call's sound.")
        }
    }

    /// Adds `chunk`, first filling with silence the time during which the system sent nothing.
    private static func append(_ chunk: [Float], stampedAt stamp: CMTime, to state: inout Heard) {
        if stamp.isValid, state.origin.isValid {
            let expected = Int(((stamp - state.origin).seconds * AudioCapture.sampleRate).rounded())
            let missing = expected - state.count
            if Double(missing) > silenceSeconds * AudioCapture.sampleRate {
                state.samples.append(contentsOf: repeatElement(0, count: missing))
                state.count += missing
            }
        }
        state.samples.append(contentsOf: chunk)
        state.count += chunk.count
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        Log.app.warning("The call's sound stopped.")
    }
}
