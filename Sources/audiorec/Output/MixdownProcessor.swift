// MixdownProcessor.swift
// Mixes the two finalized track files into a single AAC m4a as a discrete
// post-capture step, never live. AVAudioEngine's offline manual rendering mode
// performs the sample rate conversion and channel upmix for each track, so
// tracks with different formats mix correctly without hand-written resampling.

import AVFAudio
import Foundation

/// Errors raised while mixing the finalized tracks.
enum MixdownError: Error, CustomStringConvertible {

    /// The stereo output render format could not be constructed.
    case outputFormatUnavailable

    /// The intermediate render buffer could not be allocated.
    case bufferAllocationFailed

    /// The offline render loop failed with the contained reason.
    case renderFailed(String)

    /// Human-readable description of the failure.
    var description: String {
        switch self {
        case .outputFormatUnavailable: return "could not create the mixdown output format"
        case .bufferAllocationFailed: return "could not allocate the mixdown render buffer"
        case .renderFailed(let reason): return "mixdown rendering failed: \(reason)"
        }
    }
}

/// Offline mixer that combines the system and microphone tracks into one m4a file.
struct MixdownProcessor {

    /// Creates a mixdown processor.
    init() {}

    /// Mixes the two track files into a stereo AAC file at the given location.
    ///
    /// The output sample rate is the higher of the two track rates; each track
    /// is resampled and upmixed by the engine's mixer as needed. Gains are
    /// linear multipliers applied per track before summing.
    ///
    /// - Parameters:
    ///   - systemTrackURL: Finalized system audio track file.
    ///   - microphoneTrackURL: Finalized microphone track file.
    ///   - outputURL: Destination m4a file; any existing file is overwritten.
    ///   - systemGain: Linear gain for the system track, 1.0 for unity.
    ///   - microphoneGain: Linear gain for the microphone track, 1.0 for unity.
    /// - Returns: The output file location.
    /// - Throws: MixdownError or an AVFoundation error when reading, rendering, or writing fails.
    func mix(systemTrackURL: URL, microphoneTrackURL: URL, outputURL: URL, systemGain: Float, microphoneGain: Float) throws -> URL {
        let systemFile = try AVAudioFile(forReading: systemTrackURL)
        let microphoneFile = try AVAudioFile(forReading: microphoneTrackURL)
        let outputSampleRate = max(systemFile.processingFormat.sampleRate, microphoneFile.processingFormat.sampleRate)
        guard let outputFormat = AVAudioFormat(standardFormatWithSampleRate: outputSampleRate, channels: 2) else {
            throw MixdownError.outputFormatUnavailable
        }
        let engine = AVAudioEngine()
        let systemPlayer = AVAudioPlayerNode()
        let microphonePlayer = AVAudioPlayerNode()
        let systemGainNode = makeGainNode(linearGain: systemGain)
        let microphoneGainNode = makeGainNode(linearGain: microphoneGain)
        engine.attach(systemPlayer)
        engine.attach(microphonePlayer)
        engine.attach(systemGainNode)
        engine.attach(microphoneGainNode)
        try engine.enableManualRenderingMode(.offline, format: outputFormat, maximumFrameCount: 4096)
        engine.connect(systemPlayer, to: systemGainNode, format: systemFile.processingFormat)
        engine.connect(systemGainNode, to: engine.mainMixerNode, format: systemFile.processingFormat)
        engine.connect(microphonePlayer, to: microphoneGainNode, format: microphoneFile.processingFormat)
        engine.connect(microphoneGainNode, to: engine.mainMixerNode, format: microphoneFile.processingFormat)
        systemPlayer.scheduleFile(systemFile, at: nil, completionHandler: nil)
        microphonePlayer.scheduleFile(microphoneFile, at: nil, completionHandler: nil)
        try engine.start()
        systemPlayer.play()
        microphonePlayer.play()
        let totalFrames = max(convertedFrameCount(of: systemFile, to: outputSampleRate), convertedFrameCount(of: microphoneFile, to: outputSampleRate))
        guard let renderBuffer = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: engine.manualRenderingMaximumFrameCount) else {
            throw MixdownError.bufferAllocationFailed
        }
        let outputFile = try AVAudioFile(forWriting: outputURL, settings: aacSettings(sampleRate: outputSampleRate), commonFormat: .pcmFormatFloat32, interleaved: false)
        while engine.manualRenderingSampleTime < totalFrames {
            let remaining = totalFrames - engine.manualRenderingSampleTime
            let frameCount = AVAudioFrameCount(min(AVAudioFramePosition(renderBuffer.frameCapacity), remaining))
            let status = try engine.renderOffline(frameCount, to: renderBuffer)
            switch status {
            case .success:
                try outputFile.write(from: renderBuffer)
            case .cannotDoInCurrentContext:
                continue
            case .insufficientDataFromInputNode, .error:
                throw MixdownError.renderFailed("render status \(status.rawValue) at frame \(engine.manualRenderingSampleTime)")
            @unknown default:
                throw MixdownError.renderFailed("unknown render status at frame \(engine.manualRenderingSampleTime)")
            }
        }
        systemPlayer.stop()
        microphonePlayer.stop()
        engine.stop()
        outputFile.close()
        return outputURL
    }

    /// Builds a gain stage as an EQ node with only its global gain set.
    ///
    /// AVAudioUnitEQ.globalGain is specified in decibels within -96 to +24, so
    /// the linear gain is converted and clamped to that range.
    ///
    /// - Parameter linearGain: Linear gain multiplier, 1.0 for unity.
    /// - Returns: An attached-ready EQ node applying the gain.
    private func makeGainNode(linearGain: Float) -> AVAudioUnitEQ {
        let node = AVAudioUnitEQ(numberOfBands: 0)
        node.globalGain = min(max(20 * log10(max(linearGain, 0.00001)), -96), 24)
        return node
    }

    /// Computes how many output-rate frames a file spans after resampling.
    ///
    /// - Parameters:
    ///   - file: The track file being scheduled.
    ///   - sampleRate: The output sample rate in hertz.
    /// - Returns: The file's length converted to output frames, rounded up.
    private func convertedFrameCount(of file: AVAudioFile, to sampleRate: Double) -> AVAudioFramePosition {
        AVAudioFramePosition((Double(file.length) * sampleRate / file.processingFormat.sampleRate).rounded(.up))
    }

    /// Builds the AAC encoder settings for the mixdown file.
    ///
    /// - Parameter sampleRate: The output sample rate in hertz.
    /// - Returns: An AVAudioFile settings dictionary for a stereo 192 kbps AAC file.
    private func aacSettings(sampleRate: Double) -> [String: Any] {
        [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 192_000
        ]
    }
}
