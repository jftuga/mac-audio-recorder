// MixdownProcessor.swift
// Mixes the two finalized track files into a single AAC m4a as a discrete
// post-capture step, never live. AVAudioEngine's offline manual rendering mode
// performs the sample rate conversion and channel upmix for each track, so
// tracks with different formats mix correctly without hand-written resampling.
// Each track can be given a start offset so tracks that began at different
// points on the capture clock line up in the mix.

import AVFAudio
import Accelerate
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

/// Result of one completed render pass.
struct MixdownRenderResult {

    /// The mix file that was written.
    let outputURL: URL

    /// Largest absolute sample value seen in the rendered output, linear scale.
    ///
    /// Values above 1.0 mean the summed tracks overflowed full scale and the
    /// encoder clipped them. Reported rather than corrected, because silently
    /// normalizing would change the output the user asked for.
    let peakLevel: Float
}

/// Offline mixer that combines the system and microphone tracks into one m4a file.
struct MixdownProcessor {

    /// Decibel ceiling of AVAudioUnitEQ.globalGain, the mixdown's gain stage.
    static let maximumGainDecibels: Float = 24

    /// Largest linear gain accepted from the command line, just inside the +24 dB ceiling of 15.85x.
    static let maximumLinearGain: Float = 15.8

    /// Decibel floor of AVAudioUnitEQ.globalGain.
    private static let minimumGainDecibels: Float = -96

    /// How many consecutive cannotDoInCurrentContext results to tolerate before failing.
    ///
    /// The status means "retry later", which in offline rendering should never
    /// persist. Bounding it turns a hang into a diagnosable error.
    private static let maximumRenderRetries = 100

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
    ///   - systemStartOffset: Seconds of leading silence before the system track.
    ///   - microphoneStartOffset: Seconds of leading silence before the microphone track.
    /// - Returns: The output location and the rendered peak level.
    /// - Throws: MixdownError or an AVFoundation error when reading, rendering, or writing fails.
    func mix(systemTrackURL: URL, microphoneTrackURL: URL, outputURL: URL, systemGain: Float, microphoneGain: Float, systemStartOffset: Double, microphoneStartOffset: Double) throws -> MixdownRenderResult {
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
        try schedule(file: systemFile, on: systemPlayer, startOffset: systemStartOffset)
        try schedule(file: microphoneFile, on: microphonePlayer, startOffset: microphoneStartOffset)
        try engine.start()
        systemPlayer.play()
        microphonePlayer.play()
        let systemFrames = convertedFrameCount(of: systemFile, to: outputSampleRate, startOffset: systemStartOffset)
        let microphoneFrames = convertedFrameCount(of: microphoneFile, to: outputSampleRate, startOffset: microphoneStartOffset)
        let totalFrames = max(systemFrames, microphoneFrames)
        guard let renderBuffer = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: engine.manualRenderingMaximumFrameCount) else {
            throw MixdownError.bufferAllocationFailed
        }
        let outputFile = try AVAudioFile(forWriting: outputURL, settings: aacSettings(sampleRate: outputSampleRate), commonFormat: .pcmFormatFloat32, interleaved: false)
        var peakLevel: Float = 0
        var consecutiveRetries = 0
        while engine.manualRenderingSampleTime < totalFrames {
            let remaining = totalFrames - engine.manualRenderingSampleTime
            let frameCount = AVAudioFrameCount(min(AVAudioFramePosition(renderBuffer.frameCapacity), remaining))
            let status = try engine.renderOffline(frameCount, to: renderBuffer)
            switch status {
            case .success:
                consecutiveRetries = 0
                peakLevel = max(peakLevel, Self.peakLevel(of: renderBuffer))
                try outputFile.write(from: renderBuffer)
            case .cannotDoInCurrentContext:
                consecutiveRetries += 1
                guard consecutiveRetries < Self.maximumRenderRetries else {
                    throw MixdownError.renderFailed("engine kept reporting cannotDoInCurrentContext at frame \(engine.manualRenderingSampleTime)")
                }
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
        return MixdownRenderResult(outputURL: outputURL, peakLevel: peakLevel)
    }

    /// Queues a track on its player, preceded by silence when it starts late.
    ///
    /// Leading silence is scheduled as a buffer rather than expressed with an
    /// AVAudioTime start time: in manual rendering mode a player's sample-time
    /// base is its own output rate, which differs per track here, whereas
    /// segments queued with a nil time simply play back to back.
    ///
    /// - Parameters:
    ///   - file: The track to play.
    ///   - player: The player node feeding this track's gain stage.
    ///   - startOffset: Seconds of silence to insert before the track.
    /// - Throws: MixdownError.bufferAllocationFailed when the silence buffer cannot be allocated.
    private func schedule(file: AVAudioFile, on player: AVAudioPlayerNode, startOffset: Double) throws {
        let format = file.processingFormat
        let silenceFrames = AVAudioFrameCount(max(0, (startOffset * format.sampleRate).rounded()))
        if silenceFrames > 0 {
            guard let silence = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: silenceFrames) else {
                throw MixdownError.bufferAllocationFailed
            }
            silence.frameLength = silenceFrames
            Self.zero(silence)
            player.scheduleBuffer(silence, at: nil, completionHandler: nil)
        }
        player.scheduleFile(file, at: nil, completionHandler: nil)
    }

    /// Builds a gain stage as an EQ node with only its global gain set.
    ///
    /// AVAudioUnitEQ.globalGain is specified in decibels within -96 to +24. The
    /// upper bound is enforced at the command line so an unreachable gain is
    /// reported rather than silently reduced; the lower bound is clamped here
    /// because -96 dB and anything below it are equally inaudible.
    ///
    /// - Parameter linearGain: Linear gain multiplier, 1.0 for unity.
    /// - Returns: An attached-ready EQ node applying the gain.
    private func makeGainNode(linearGain: Float) -> AVAudioUnitEQ {
        let node = AVAudioUnitEQ(numberOfBands: 0)
        let decibels = 20 * log10(max(linearGain, 0.00001))
        node.globalGain = min(max(decibels, Self.minimumGainDecibels), Self.maximumGainDecibels)
        return node
    }

    /// Computes how many output-rate frames a file spans after resampling and offsetting.
    ///
    /// - Parameters:
    ///   - file: The track file being scheduled.
    ///   - sampleRate: The output sample rate in hertz.
    ///   - startOffset: Seconds of leading silence scheduled before the file.
    /// - Returns: The file's end position in output frames, rounded up.
    private func convertedFrameCount(of file: AVAudioFile, to sampleRate: Double, startOffset: Double) -> AVAudioFramePosition {
        let fileSeconds = Double(file.length) / file.processingFormat.sampleRate
        return AVAudioFramePosition(((startOffset + fileSeconds) * sampleRate).rounded(.up))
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

    /// Fills every channel of a buffer with silence.
    ///
    /// - Parameter buffer: A float PCM buffer whose frameLength is already set.
    private static func zero(_ buffer: AVAudioPCMBuffer) {
        guard let channels = buffer.floatChannelData else { return }
        let frameCount = Int(buffer.frameLength)
        let channelCount = Int(buffer.format.channelCount)
        if buffer.format.isInterleaved {
            channels[0].update(repeating: 0, count: frameCount * channelCount)
        } else {
            for channel in 0..<channelCount {
                channels[channel].update(repeating: 0, count: frameCount)
            }
        }
    }

    /// Computes the largest absolute sample value in a rendered buffer.
    ///
    /// - Parameter buffer: A float PCM buffer of rendered output.
    /// - Returns: The peak level on a linear scale, 0 for an unsupported layout.
    private static func peakLevel(of buffer: AVAudioPCMBuffer) -> Float {
        guard let channels = buffer.floatChannelData, buffer.frameLength > 0 else { return 0 }
        var peak: Float = 0
        for channel in 0..<Int(buffer.format.channelCount) {
            var channelPeak: Float = 0
            vDSP_maxmgv(channels[channel], vDSP_Stride(buffer.stride), &channelPeak, vDSP_Length(buffer.frameLength))
            peak = max(peak, channelPeak)
        }
        return peak
    }
}
