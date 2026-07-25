// StreamOutputHandler.swift
// Receives every SCStream callback: system audio buffers, microphone buffers,
// the unwanted video frames that audio-only capture still produces, and the
// stream-stopped error from the delegate protocol. Buffers are routed to the
// matching track writer and video frames are discarded.

import CoreMedia
import ScreenCaptureKit

/// Reasons the record command stops capturing.
enum RecordingStopReason: Sendable {

    /// A termination signal arrived; contains the POSIX signal number.
    case signalReceived(Int32)

    /// The requested --duration elapsed.
    case durationElapsed

    /// The stream stopped itself; contains the delegate-reported error.
    case streamError(any Error)
}

/// Routes SCStream sample buffers to track writers and surfaces stream errors.
///
/// Concurrency: ScreenCaptureKit invokes the SCStreamOutput and SCStreamDelegate
/// methods on the sample-handler dispatch queue and internal framework queues,
/// not on any actor. This class cannot formally adopt Sendable because NSObject
/// is its required superclass, but it is thread-safe by construction: every
/// stored property is an immutable reference to a Sendable, internally
/// synchronized type (AudioTrackWriter, AsyncStream continuation).
final class StreamOutputHandler: NSObject, SCStreamOutput, SCStreamDelegate {

    /// Writer for the system audio track, nil when --no-system was given.
    let systemTrackWriter: AudioTrackWriter?

    /// Writer for the microphone track, nil when --no-mic was given.
    let microphoneTrackWriter: AudioTrackWriter?

    /// Continuation used to report a mid-capture stream failure.
    let stopContinuation: AsyncStream<RecordingStopReason>.Continuation

    /// Creates a handler routing buffers to the given writers.
    ///
    /// - Parameters:
    ///   - systemTrackWriter: Destination for system audio buffers, or nil to drop them.
    ///   - microphoneTrackWriter: Destination for microphone buffers, or nil to drop them.
    ///   - stopContinuation: Receives a stop reason when the stream fails.
    init(systemTrackWriter: AudioTrackWriter?, microphoneTrackWriter: AudioTrackWriter?, stopContinuation: AsyncStream<RecordingStopReason>.Continuation) {
        self.systemTrackWriter = systemTrackWriter
        self.microphoneTrackWriter = microphoneTrackWriter
        self.stopContinuation = stopContinuation
    }

    /// Routes each captured sample buffer to its track writer.
    ///
    /// Video frames from the minimal 2x2 stream are discarded; a screen output
    /// is attached anyway because omitting it makes the framework log a
    /// dropped-frame error for every frame.
    ///
    /// - Parameters:
    ///   - stream: The stream that produced the buffer.
    ///   - sampleBuffer: The captured media buffer.
    ///   - type: Which output produced the buffer.
    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        switch type {
        case .audio:
            systemTrackWriter?.append(sampleBuffer)
        case .microphone:
            microphoneTrackWriter?.append(sampleBuffer)
        case .screen:
            break
        @unknown default:
            break
        }
    }

    /// Reports that the stream stopped on its own, such as when a display reconfigures or the target application quits.
    ///
    /// - Parameters:
    ///   - stream: The stream that stopped.
    ///   - error: The reason the stream stopped.
    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        stopContinuation.yield(.streamError(error))
    }
}
