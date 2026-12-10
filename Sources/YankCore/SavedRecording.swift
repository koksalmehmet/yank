import Foundation
#if canImport(AVFoundation)
import AVFoundation
#endif

enum SavedRecording {
    static let waveHeaderSize = 44
    static let bitsPerSample: UInt16 = 16
    static let bytesPerSample = Int(bitsPerSample / 8)
    static let maximumWavePayload = UInt32.max - UInt32(waveHeaderSize - 8)

    #if canImport(AVFoundation)
    static func openAAC(at url: URL, sampleRate: Double, channels: AVAudioChannelCount) throws -> AVAudioFile {
        try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: channels
        ], commonFormat: .pcmFormatFloat32, interleaved: false)
    }
    #endif

    static func waveHeader(dataBytes: UInt32, sampleRate: UInt32) -> Data {
        var bytes = Data(capacity: waveHeaderSize)
        func text(_ value: String) { bytes.append(contentsOf: value.utf8) }
        func number<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { bytes.append(contentsOf: $0) }
        }
        text("RIFF")
        number(UInt32(waveHeaderSize - 8) + dataBytes)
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
        return bytes
    }
}
