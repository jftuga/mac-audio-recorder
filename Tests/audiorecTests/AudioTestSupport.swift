// AudioTestSupport.swift
// Helpers shared by the DSP tests: a scratch directory that cleans itself up,
// synthetic track generation, and level measurement. The tests need real files
// on disk because both BleedReducer and MixdownProcessor work through
// AVAudioFile rather than in-memory buffers.

import AVFAudio
import Foundation

/// A temporary directory that removes itself when released.
final class ScratchDirectory {

    /// Location of the directory.
    let url: URL

    /// Creates a uniquely named directory under the system temporary directory.
    init() throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("audiorec-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    /// Removes the directory and everything in it.
    deinit {
        try? FileManager.default.removeItem(at: url)
    }

    /// Builds a path for a file inside this directory.
    ///
    /// - Parameter name: File name including extension.
    /// - Returns: The file location.
    func file(_ name: String) -> URL {
        url.appendingPathComponent(name)
    }
}

/// Synthetic track generation and measurement used by the DSP tests.
enum AudioTestSupport {

    /// Sample rate every synthetic track is generated at.
    static let sampleRate: Double = 48_000

    /// Writes mono float samples to a 32-bit float CAF file.
    ///
    /// - Parameters:
    ///   - samples: The signal to write.
    ///   - url: Destination file; the extension should be .caf.
    /// - Throws: An AVFoundation error when the file cannot be created or written.
    static func write(_ samples: [Float], to url: URL) throws {
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: true
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1), let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(max(samples.count, 1))) else {
            throw CocoaError(.fileWriteUnknown)
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        if let channel = buffer.floatChannelData {
            samples.withUnsafeBufferPointer { source in
                channel[0].update(from: source.baseAddress!, count: samples.count)
            }
        }
        try file.write(from: buffer)
        file.close()
    }

    /// Reads the first channel of a track file into memory.
    ///
    /// - Parameter url: The track file to read.
    /// - Returns: The samples of channel zero.
    /// - Throws: An AVFoundation error when the file cannot be read.
    static func read(_ url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let frameCount = AVAudioFrameCount(file.length)
        guard frameCount > 0, let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frameCount) else { return [] }
        try file.read(into: buffer, frameCount: frameCount)
        guard let channel = buffer.floatChannelData else { return [] }
        return Array(UnsafeBufferPointer(start: channel[0], count: Int(buffer.frameLength)))
    }

    /// Generates a sine wave.
    ///
    /// - Parameters:
    ///   - frequency: Tone frequency in hertz.
    ///   - amplitude: Peak amplitude.
    ///   - seconds: Length of the tone.
    /// - Returns: The generated samples.
    static func tone(frequency: Double, amplitude: Float, seconds: Double) -> [Float] {
        let frameCount = Int((seconds * sampleRate).rounded())
        return (0..<frameCount).map { amplitude * Float(sin(2 * Double.pi * frequency * Double($0) / sampleRate)) }
    }

    /// Generates silence.
    ///
    /// - Parameter seconds: Length of the silence.
    /// - Returns: Zero samples.
    static func silence(seconds: Double) -> [Float] {
        [Float](repeating: 0, count: Int((seconds * sampleRate).rounded()))
    }

    /// Adds two equal-length signals sample by sample.
    ///
    /// - Parameters:
    ///   - first: One signal.
    ///   - second: The other signal, the same length.
    /// - Returns: Their sum.
    static func sum(_ first: [Float], _ second: [Float]) -> [Float] {
        zip(first, second).map(+)
    }

    /// Measures the root mean square level of a time range.
    ///
    /// - Parameters:
    ///   - samples: The signal to measure.
    ///   - start: Range start in seconds.
    ///   - end: Range end in seconds.
    /// - Returns: The linear level, 0 when the range lies outside the signal.
    static func rootMeanSquare(_ samples: [Float], from start: Double, to end: Double) -> Float {
        let lower = max(0, Int((start * sampleRate).rounded()))
        let upper = min(samples.count, Int((end * sampleRate).rounded()))
        guard upper > lower else { return 0 }
        let slice = samples[lower..<upper]
        let sumOfSquares = slice.reduce(Float(0)) { $0 + $1 * $1 }
        return (sumOfSquares / Float(slice.count)).squareRoot()
    }

    /// Expresses a level ratio in decibels.
    ///
    /// - Parameters:
    ///   - level: The measured level.
    ///   - reference: The level to compare against.
    /// - Returns: The ratio in decibels, or -.infinity when the level is silent.
    static func decibels(_ level: Float, relativeTo reference: Float) -> Float {
        guard level > 0, reference > 0 else { return -.infinity }
        return 20 * log10(level / reference)
    }
}
