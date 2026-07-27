// RecordingSession.swift
// Owns the SCStream lifecycle: builds the stream configuration, attaches the
// output handler for each enabled capture type, and starts and stops capture.
// The session is used from a single async task; only the handler it holds is
// ever touched by ScreenCaptureKit's queues.

import CoreMedia
import ScreenCaptureKit

/// Owns one SCStream from configuration through stopCapture.
final class RecordingSession {

    /// The underlying ScreenCaptureKit stream.
    private let stream: SCStream

    /// Serial queue on which all sample buffers are delivered.
    private let sampleQueue = DispatchQueue(label: "com.jftuga.audiorec.samples")

    /// Creates the stream and attaches outputs for each enabled capture type.
    ///
    /// A screen output is always attached, even though its 2x2 frames are
    /// discarded, because ScreenCaptureKit has no audio-only mode and logs an
    /// error per frame when no screen output exists.
    ///
    /// - Parameters:
    ///   - filter: Content filter scoping what is captured.
    ///   - configuration: Stream configuration from makeConfiguration.
    ///   - outputHandler: Receives sample buffers and delegate callbacks.
    ///   - capturesSystemAudio: Whether to attach the system audio output.
    ///   - capturesMicrophone: Whether to attach the microphone output.
    /// - Throws: An SCStream error when an output cannot be attached.
    init(filter: SCContentFilter, configuration: SCStreamConfiguration, outputHandler: StreamOutputHandler, capturesSystemAudio: Bool, capturesMicrophone: Bool) throws {
        stream = SCStream(filter: filter, configuration: configuration, delegate: outputHandler)
        try stream.addStreamOutput(outputHandler, type: .screen, sampleHandlerQueue: sampleQueue)
        if capturesSystemAudio {
            try stream.addStreamOutput(outputHandler, type: .audio, sampleHandlerQueue: sampleQueue)
        }
        if capturesMicrophone {
            try stream.addStreamOutput(outputHandler, type: .microphone, sampleHandlerQueue: sampleQueue)
        }
    }

    /// Starts capturing; buffers begin arriving at the output handler.
    ///
    /// - Throws: An SCStream error when capture cannot start, such as a rejected configuration.
    func start() async throws {
        try await stream.startCapture()
    }

    /// Stops capturing, ignoring the error thrown when the stream already stopped itself.
    func stop() async {
        try? await stream.stopCapture()
    }

    /// Builds the stream configuration for audio capture with a minimal video path.
    ///
    /// There is no audio-only configuration, so the unavoidable video stream is
    /// shrunk to 2x2 pixels at one frame per second with the smallest queue
    /// depth. The tool's own audio is excluded so progress output can never
    /// feed back into the recording. Audio formats are not set here; writers
    /// derive them from the buffers that actually arrive.
    ///
    /// The two audio switches are independent: `captureMicrophone` keeps
    /// delivering buffers with `capturesAudio` off, which is what makes
    /// microphone-only capture work. Verified on macOS 26.5; the pairing looks
    /// wrong enough to invite a well-meaning "fix" that would silently break
    /// --no-system.
    ///
    /// - Parameters:
    ///   - capturesSystemAudio: Whether system audio capture is enabled.
    ///   - capturesMicrophone: Whether microphone capture is enabled.
    ///   - microphoneDeviceUID: Validated microphone uid, or nil for the system default input.
    /// - Returns: A configuration ready to pass to the session initializer.
    static func makeConfiguration(capturesSystemAudio: Bool, capturesMicrophone: Bool, microphoneDeviceUID: String?) -> SCStreamConfiguration {
        let configuration = SCStreamConfiguration()
        configuration.width = 2
        configuration.height = 2
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        configuration.queueDepth = 3
        configuration.showsCursor = false
        configuration.capturesAudio = capturesSystemAudio
        configuration.excludesCurrentProcessAudio = true
        configuration.captureMicrophone = capturesMicrophone
        if capturesMicrophone {
            configuration.microphoneCaptureDeviceID = microphoneDeviceUID
        }
        return configuration
    }
}
