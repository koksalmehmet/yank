// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import CoreMedia
import ScreenCaptureKit
import os

/// Records the sound this Mac plays, such as the other people on a call, as 16 kHz mono float samples.
/// It needs the Screen Recording permission. Yank's own sound is left out. The samples follow the clock: when the
/// system sends no sound for a while, that time is filled with silence, so they line up with the microphone. A quiet
/// spell longer than one window is not filled in but handed over as a length, so it never becomes a huge array.
final class SystemAudioCapture: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    enum Failure: Error {
        case noDisplay
        case notAllowed
    }

    private static let videoSide = 2
    private static let videoInterval = CMTime(value: 1, timescale: 1)
    /// A pause shorter than this in the delivery of sound is jitter, not silence.
    private static let silenceSeconds = 0.25

    /// The length in seconds of one pass of the call's transcription, and the longest silence filled in as samples.
    static let windowSeconds = 12.0

    /// A piece of the call, handed over after a silence that was too long to fill in.
    struct Stretch: Sendable {
        /// How many samples of silence came before `samples`.
        var gap = 0
        /// The sound, with the shorter silences filled in.
        var samples: [Float] = []
        /// How many of `samples` were really heard, and the sum of their squares: the silence filled in is not
        /// counted, so it cannot make speech look quiet.
        var heardCount = 0
        var heardEnergy: Float = 0

        static func energy(of samples: [Float]) -> Float {
            samples.reduce(Float(0)) { $0 + $1 * $1 }
        }

        mutating func hear(_ chunk: [Float]) {
            samples.append(contentsOf: chunk)
            heardCount += chunk.count
            heardEnergy += Self.energy(of: chunk)
        }
    }

    private struct Heard {
        var stretches = [Stretch()]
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
    func drain() -> [Stretch] {
        heard.withLock { state in
            let taken = state.stretches
            state.stretches = [Stretch()]
            return taken
        }
    }

    /// Stops listening and returns everything heard since the last drain.
    func stop() async -> [Stretch] {
        let stopping = stream
        stream = nil
        if let stopping {
            do {
                try await stopping.stopCapture()
            } catch {
                Log.app.warning("The call's sound did not stop cleanly.")
            }
        }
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

    /// Adds `chunk`, first filling with silence the time during which the system sent nothing. A silence longer than
    /// one window starts a new stretch instead.
    private static func append(_ chunk: [Float], stampedAt stamp: CMTime, to state: inout Heard) {
        let last = state.stretches.count - 1
        if stamp.isValid, state.origin.isValid {
            // A stamp that is ahead of the clock cannot be trusted, so it never counts for more than the time passed.
            let reached = CMTimeMinimum(stamp, CMClockGetTime(CMClockGetHostTimeClock()))
            let expected = Int(((reached - state.origin).seconds * AudioCapture.sampleRate).rounded())
            let missing = expected - state.count
            if Double(missing) > silenceSeconds * AudioCapture.sampleRate {
                if Double(missing) > windowSeconds * AudioCapture.sampleRate {
                    state.stretches.append(Stretch(gap: missing))
                } else {
                    state.stretches[last].samples.append(contentsOf: repeatElement(0, count: missing))
                }
                state.count += missing
            }
        }
        state.stretches[state.stretches.count - 1].hear(chunk)
        state.count += chunk.count
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        Log.app.warning("The call's sound stopped.")
    }
}
