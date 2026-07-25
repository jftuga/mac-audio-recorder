// AudioTrackWriter.swift
// Writes one captured audio track to a CAF file, deriving the file format from
// the first sample buffer that arrives rather than assuming a fixed rate or
// channel count. CAF tolerates unclean termination because its data chunk is
// valid even before the header is finalized.

import AVFAudio
import CoreMedia
import Foundation
import Synchronization

/// Immutable result of finalizing a track writer.
struct TrackSummary: Sendable {

    /// Location of the track file on disk.
    let url: URL

    /// Number of audio frames written to the file.
    let framesWritten: Int64

    /// Sample rate of the written file, 0 when no audio arrived.
    let sampleRate: Double

    /// The first write failure encountered, if any.
    let failure: (any Error)?

    /// Duration of the written audio in seconds.
    var duration: Double { sampleRate > 0 ? Double(framesWritten) / sampleRate : 0 }
}

/// Thread-safe writer for a single captured audio track.
///
/// Concurrency: `append(_:)` runs on the SCStream sample-handler dispatch queue
/// while `finalize()` runs on the command's async task. CMSampleBuffer is not
/// Sendable in this SDK, so instead of funneling buffers through an AsyncStream
/// this class keeps every piece of mutable state inside a single `Mutex` and
/// converts buffers before touching that state. Invariant: the AVAudioFile is
/// only ever created, written, closed, or released while the mutex is held, and
/// no writes occur after `finalize()` marks the state finalized. All stored
/// properties are immutable references to Sendable types, so the class is
/// `Sendable` without `@unchecked`.
final class AudioTrackWriter: Sendable {

    /// Mutable writer state protected by the mutex.
    private struct State {
        /// Lazily created output file; nil before the first buffer and after finalize.
        var file: AVAudioFile?
        /// Sample rate captured from the first buffer, 0 until known.
        var sampleRate: Double = 0
        /// Running count of frames written.
        var framesWritten: Int64 = 0
        /// First failure encountered while creating or writing the file.
        var failure: (any Error)?
        /// True once finalize ran; later appends are dropped.
        var isFinalized = false
    }

    /// Destination of the track file.
    let url: URL

    /// Peak meter fed by every appended buffer.
    let meter: LevelMeter

    /// All mutable state, protected by a single mutex per the class invariant.
    private let state = Mutex(State())

    /// Creates a writer that will lazily open a CAF file at the given location.
    ///
    /// - Parameters:
    ///   - url: Destination file location; any existing file is overwritten.
    ///   - meter: Meter to update with each buffer's peak level.
    init(url: URL, meter: LevelMeter) {
        self.url = url
        self.meter = meter
    }

    /// Converts a captured sample buffer to PCM and appends it to the track file.
    ///
    /// Called from the SCStream sample-handler queue. Failures are recorded once
    /// and reported to stderr; subsequent buffers are dropped after a failure.
    ///
    /// - Parameter sampleBuffer: An audio sample buffer from ScreenCaptureKit.
    func append(_ sampleBuffer: CMSampleBuffer) {
        guard CMSampleBufferDataIsReady(sampleBuffer), let formatDescription = CMSampleBufferGetFormatDescription(sampleBuffer) else { return }
        let frameCount = CMSampleBufferGetNumSamples(sampleBuffer)
        guard frameCount > 0 else { return }
        let format = AVAudioFormat(cmAudioFormatDescription: formatDescription)
        guard format.commonFormat != .otherFormat else { return }
        guard let pcmBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount)) else { return }
        pcmBuffer.frameLength = AVAudioFrameCount(frameCount)
        let copyStatus = CMSampleBufferCopyPCMDataIntoAudioBufferList(sampleBuffer, at: 0, frameCount: Int32(frameCount), into: pcmBuffer.mutableAudioBufferList)
        guard copyStatus == noErr else { return }
        meter.update(peak: Self.peakLevel(of: pcmBuffer))
        if let message = write(pcmBuffer) {
            FileHandle.standardError.write(Data((message + "\n").utf8))
        }
    }

    /// Closes the file and returns a summary of what was written.
    ///
    /// Safe to call once from the command task; appends arriving afterwards are dropped.
    ///
    /// - Returns: A summary with the frame count, sample rate, and any failure.
    func finalize() -> TrackSummary {
        state.withLock { current in
            current.isFinalized = true
            current.file?.close()
            current.file = nil
            return TrackSummary(url: url, framesWritten: current.framesWritten, sampleRate: current.sampleRate, failure: current.failure)
        }
    }

    /// Writes one PCM buffer under the mutex, creating the file on first use.
    ///
    /// - Parameter buffer: A PCM buffer in the stream's native format.
    /// - Returns: An error message to report, only for the first failure.
    private func write(_ buffer: AVAudioPCMBuffer) -> String? {
        state.withLock { current in
            guard !current.isFinalized, current.failure == nil else { return nil }
            do {
                if current.file == nil {
                    current.file = try AVAudioFile(forWriting: url, settings: Self.fileSettings(for: buffer.format), commonFormat: buffer.format.commonFormat, interleaved: buffer.format.isInterleaved)
                    current.sampleRate = buffer.format.sampleRate
                }
                try current.file?.write(from: buffer)
                current.framesWritten += Int64(buffer.frameLength)
                return nil
            } catch {
                current.failure = error
                return "audiorec: failed writing \(url.path): \(error.localizedDescription)"
            }
        }
    }

    /// Builds CAF file settings for lossless 32-bit float PCM at the source format's rate and channel count.
    ///
    /// - Parameter format: The format of the incoming stream buffers.
    /// - Returns: An AVAudioFile settings dictionary for the output file.
    private static func fileSettings(for format: AVAudioFormat) -> [String: Any] {
        [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: format.sampleRate,
            AVNumberOfChannelsKey: format.channelCount,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: !format.isInterleaved
        ]
    }

    /// Computes the largest absolute sample value in a buffer on a linear scale.
    ///
    /// - Parameter buffer: A PCM buffer in float or integer format.
    /// - Returns: The peak level, 0 when the sample layout is unsupported.
    private static func peakLevel(of buffer: AVAudioPCMBuffer) -> Float {
        let channelCount = Int(buffer.format.channelCount)
        let frameCount = Int(buffer.frameLength)
        let sampleStride = buffer.stride
        var peak: Float = 0
        if let floatData = buffer.floatChannelData {
            for channel in 0..<channelCount {
                let samples = floatData[channel]
                for frame in 0..<frameCount {
                    peak = max(peak, abs(samples[frame * sampleStride]))
                }
            }
        } else if let int16Data = buffer.int16ChannelData {
            for channel in 0..<channelCount {
                let samples = int16Data[channel]
                for frame in 0..<frameCount {
                    peak = max(peak, abs(Float(samples[frame * sampleStride])) / Float(Int16.max))
                }
            }
        } else if let int32Data = buffer.int32ChannelData {
            for channel in 0..<channelCount {
                let samples = int32Data[channel]
                for frame in 0..<frameCount {
                    peak = max(peak, abs(Float(samples[frame * sampleStride])) / Float(Int32.max))
                }
            }
        }
        return peak
    }
}
