// AudioTrackWriter.swift
// Writes one captured audio track to a CAF file, deriving the file format from
// the first sample buffer that arrives rather than assuming a fixed rate or
// channel count. CAF tolerates unclean termination because its data chunk is
// valid even before the header is finalized. The writer also notes when its
// first frame arrived on the capture clock, which is what later lets the two
// tracks be placed correctly relative to each other in a mixdown.

import AVFAudio
import Accelerate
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

    /// Presentation timestamp of the first frame written, in seconds on the
    /// capture clock; nil when no audio arrived.
    ///
    /// Both track writers are fed by one SCStream, so the two tracks' values
    /// share a clock and their difference is the real head start one track had
    /// over the other. Without it a mixdown would place both files at t=0 and
    /// shift one track's content by that difference.
    let firstPresentationSeconds: Double?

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
        /// Presentation time of the first frame written, nil until the first write succeeds.
        var firstPresentationSeconds: Double?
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

    /// Converts a captured sample buffer to PCM, meters it, and appends it to the track file.
    ///
    /// Called from the SCStream sample-handler queue. Failures are recorded once
    /// and reported to stderr; subsequent buffers are dropped after a failure.
    /// The buffer's presentation timestamp is passed down with it so the first
    /// one that reaches disk can be remembered.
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
        let presentationTime = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let presentationSeconds = presentationTime.isNumeric ? CMTimeGetSeconds(presentationTime) : nil
        if let message = write(pcmBuffer, presentationSeconds: presentationSeconds) {
            FileHandle.standardError.write(Data((message + "\n").utf8))
        }
    }

    /// Closes the file and returns a summary of what was written.
    ///
    /// Safe to call once from the command task; appends arriving afterwards are dropped.
    ///
    /// - Returns: A summary with the frame count, sample rate, first frame's timestamp, and any failure.
    func finalize() -> TrackSummary {
        state.withLock { current in
            current.isFinalized = true
            current.file?.close()
            current.file = nil
            return TrackSummary(url: url, framesWritten: current.framesWritten, sampleRate: current.sampleRate, firstPresentationSeconds: current.firstPresentationSeconds, failure: current.failure)
        }
    }

    /// Writes one PCM buffer under the mutex, creating the file on first use.
    ///
    /// - Parameters:
    ///   - buffer: A PCM buffer in the stream's native format.
    ///   - presentationSeconds: Capture-clock timestamp of the buffer, recorded once for the first frame written.
    /// - Returns: An error message to report, only for the first failure.
    private func write(_ buffer: AVAudioPCMBuffer, presentationSeconds: Double?) -> String? {
        state.withLock { current in
            guard !current.isFinalized, current.failure == nil else { return nil }
            do {
                if current.file == nil {
                    current.file = try AVAudioFile(forWriting: url, settings: Self.fileSettings(for: buffer.format), commonFormat: buffer.format.commonFormat, interleaved: buffer.format.isInterleaved)
                    current.sampleRate = buffer.format.sampleRate
                }
                try current.file?.write(from: buffer)
                if current.firstPresentationSeconds == nil {
                    current.firstPresentationSeconds = presentationSeconds
                }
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
    /// Runs on the capture queue for every buffer of every track, so the float
    /// path (the only one ScreenCaptureKit actually delivers) uses Accelerate.
    ///
    /// - Parameter buffer: A PCM buffer in float or integer format.
    /// - Returns: The peak level, 0 when the sample layout is unsupported.
    private static func peakLevel(of buffer: AVAudioPCMBuffer) -> Float {
        let channelCount = Int(buffer.format.channelCount)
        let frameCount = Int(buffer.frameLength)
        let sampleStride = buffer.stride
        guard frameCount > 0 else { return 0 }
        var peak: Float = 0
        if let floatData = buffer.floatChannelData {
            for channel in 0..<channelCount {
                var channelPeak: Float = 0
                vDSP_maxmgv(floatData[channel], vDSP_Stride(sampleStride), &channelPeak, vDSP_Length(frameCount))
                peak = max(peak, channelPeak)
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
