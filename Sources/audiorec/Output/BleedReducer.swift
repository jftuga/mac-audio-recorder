// BleedReducer.swift
// Attenuates speaker bleed in the microphone track before mixdown by ducking
// the microphone whenever it appears to carry only acoustic leakage of the
// system audio. This is a sidechain ducker keyed by the system track, not echo
// cancellation, so it removes the doubling artifact where only the far end is
// speaking and relies on masking during double-talk. It writes a processed copy
// of the microphone track and never modifies the captured track files.
//
// Every window index here is a position on a timeline shared by both tracks
// rather than an offset into either file, because the two tracks rarely start
// at the same instant and comparing their envelopes only means something once
// they agree about when time zero was.

import AVFAudio
import Accelerate
import Foundation

/// How hard speaker bleed is attenuated during mixdown.
///
/// The presets control attenuation depth only, never how readily a window is
/// classified as bleed. A ducker cannot separate the near voice from bleed once
/// the two overlap, so a trigger-happy classifier does not reduce more bleed, it
/// silences the near speaker mid-sentence. Detection therefore stays fixed and
/// conservative across all three presets.
enum BleedStrength: String, CaseIterable, Sendable {

    /// Gentle attenuation, least likely to be noticed at all.
    case light

    /// Balanced attenuation, the usual choice.
    case normal

    /// Deepest attenuation, muting passages that carry only bleed.
    case aggressive

    /// Linear gain applied when the microphone appears to carry only bleed.
    var bleedOnlyGain: Float {
        switch self {
        case .light: return 0.1
        case .normal: return 0.01
        case .aggressive: return 0
        }
    }

    /// Linear gain applied when near speech and system audio overlap.
    var doubleTalkGain: Float {
        switch self {
        case .light: return 0.501
        case .normal: return 0.251
        case .aggressive: return 0.126
        }
    }
}

/// Errors raised while processing the microphone track.
enum BleedReductionError: Error, CustomStringConvertible {

    /// A working audio buffer could not be allocated.
    case bufferAllocationFailed

    /// Human-readable description of the failure.
    var description: String {
        switch self {
        case .bufferAllocationFailed: return "could not allocate a buffer for bleed reduction"
        }
    }
}

/// Outcome of a bleed reduction pass.
struct BleedReductionResult {

    /// Processed microphone track to mix, or nil when the original should be used unchanged.
    let processedMicrophoneURL: URL?

    /// True when bleed was found and attenuation was applied.
    let bleedDetected: Bool

    /// Correlation between the two envelope series, the evidence for or against bleed.
    let envelopeCorrelation: Float

    /// Fraction of analysis windows whose microphone gain was reduced.
    let attenuatedWindowFraction: Double

    /// One-line report suitable for printing to the user.
    var summary: String {
        guard bleedDetected else {
            return "Bleed reduction: no significant speaker bleed found (envelope correlation \(String(format: "%.2f", envelopeCorrelation))); microphone track mixed unprocessed."
        }
        return "Bleed reduction: attenuated \(String(format: "%.0f", attenuatedWindowFraction * 100))% of the microphone track (envelope correlation \(String(format: "%.2f", envelopeCorrelation)))."
    }
}

/// Sidechain ducker that attenuates system-audio bleed in a microphone track.
struct BleedReducer {

    /// Length of one analysis window in seconds.
    private static let windowDuration = 0.010

    /// Envelope follower attack time constant in seconds.
    private static let attackTime = 0.005

    /// Envelope follower release time constant in seconds.
    private static let releaseTime = 0.200

    /// How far system activity is extended in each direction to cover the acoustic delay, in seconds.
    private static let holdDuration = 0.100

    /// Linear envelope level below which the system track counts as silent, -60 dBFS.
    private static let systemActivityFloor: Float = 0.001

    /// Linear floor applied before taking logarithms, -80 dBFS.
    private static let decibelFloor: Float = 1e-4

    /// Minimum envelope correlation accepted as evidence that bleed exists.
    private static let correlationThreshold: Float = 0.3

    /// Percentile of the observed level ratios taken as the acoustic coupling estimate.
    private static let couplingPercentile = 0.20

    /// Multiplier on the estimated coupling that separates bleed-only from double-talk.
    ///
    /// Deliberately low and shared by every strength preset. Misclassifying
    /// double-talk as bleed-only destroys near speech, while misclassifying
    /// bleed-only as double-talk merely leaves some bleed audible, so the
    /// threshold errs toward the recoverable mistake.
    private static let thresholdBias: Float = 2.0

    /// Minimum number of system-active windows required to estimate coupling.
    private static let minimumCouplingWindows = 50

    /// Creates a bleed reducer.
    init() {}

    /// Analyzes both tracks and writes a ducked copy of the microphone track.
    ///
    /// When the envelope correlation shows no bleed, or when there is too little
    /// system audio to estimate the acoustic coupling, nothing is written and the
    /// result reports that the original track should be mixed unchanged. This is
    /// the guard that keeps a headphone recording from being ducked needlessly.
    ///
    /// - Parameters:
    ///   - systemTrackURL: Finalized system audio track, used as the sidechain key.
    ///   - microphoneTrackURL: Finalized microphone track to process.
    ///   - strength: How hard to attenuate detected bleed.
    ///   - outputURL: Location for the processed microphone track.
    ///   - systemStartOffset: Where the system track begins on the shared timeline, in seconds.
    ///   - microphoneStartOffset: Where the microphone track begins on the shared timeline, in seconds.
    /// - Returns: A result describing what was found and what should be mixed.
    /// - Throws: BleedReductionError or an AVFoundation error when reading or writing fails.
    func reduceBleed(systemTrackURL: URL, microphoneTrackURL: URL, strength: BleedStrength, outputURL: URL, systemStartOffset: Double, microphoneStartOffset: Double) throws -> BleedReductionResult {
        let systemFile = try AVAudioFile(forReading: systemTrackURL)
        let microphoneFile = try AVAudioFile(forReading: microphoneTrackURL)
        let windowCount = max(Self.windowCount(for: systemFile, startOffset: systemStartOffset), Self.windowCount(for: microphoneFile, startOffset: microphoneStartOffset))
        guard windowCount > 1 else {
            return BleedReductionResult(processedMicrophoneURL: nil, bleedDetected: false, envelopeCorrelation: 0, attenuatedWindowFraction: 0)
        }
        let systemLevels = try envelope(of: systemFile, windowCount: windowCount, startOffset: systemStartOffset)
        let microphoneEnvelope = smooth(try envelope(of: microphoneFile, windowCount: windowCount, startOffset: microphoneStartOffset))
        let correlation = logCorrelation(smooth(systemLevels), microphoneEnvelope)
        guard correlation >= Self.correlationThreshold else {
            return BleedReductionResult(processedMicrophoneURL: nil, bleedDetected: false, envelopeCorrelation: correlation, attenuatedWindowFraction: 0)
        }
        let referenceEnvelope = dilate(systemLevels, byWindows: Int((Self.holdDuration / Self.windowDuration).rounded()))
        guard let coupling = estimateCoupling(reference: referenceEnvelope, microphone: microphoneEnvelope) else {
            return BleedReductionResult(processedMicrophoneURL: nil, bleedDetected: false, envelopeCorrelation: correlation, attenuatedWindowFraction: 0)
        }
        let gains = computeGains(reference: referenceEnvelope, microphone: microphoneEnvelope, coupling: coupling, strength: strength)
        let attenuatedFraction = Double(gains.count { $0 < 1 }) / Double(gains.count)
        try applyGains(gains, from: microphoneTrackURL, to: outputURL, startOffset: microphoneStartOffset)
        return BleedReductionResult(processedMicrophoneURL: outputURL, bleedDetected: true, envelopeCorrelation: correlation, attenuatedWindowFraction: attenuatedFraction)
    }

    /// Measures the per-window root mean square level of a track.
    ///
    /// Window boundaries are computed from time on a timeline shared by both
    /// tracks rather than from a fixed frame count, so the two envelopes stay
    /// aligned even when the tracks differ in sample rate or in when they
    /// started. Windows that fall entirely before the track's own start yield a
    /// zero frame count and are left silent.
    ///
    /// - Parameters:
    ///   - file: The track to analyze, read from the beginning.
    ///   - windowCount: Number of windows to produce; windows past the end read as silence.
    ///   - startOffset: Where this track begins on the shared timeline, in seconds.
    /// - Returns: One linear level per window.
    /// - Throws: BleedReductionError.bufferAllocationFailed or an AVFoundation read error.
    private func envelope(of file: AVAudioFile, windowCount: Int, startOffset: Double) throws -> [Float] {
        let format = file.processingFormat
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: Self.maximumWindowFrames(sampleRate: format.sampleRate)) else {
            throw BleedReductionError.bufferAllocationFailed
        }
        var levels = [Float](repeating: 0, count: windowCount)
        var previousBoundary: AVAudioFramePosition = 0
        for index in 0..<windowCount {
            let boundary = min(Self.frameBoundary(afterWindow: index, sampleRate: format.sampleRate, startOffset: startOffset), file.length)
            let frameCount = boundary - previousBoundary
            previousBoundary = max(previousBoundary, boundary)
            guard frameCount > 0 else { continue }
            try file.read(into: buffer, frameCount: AVAudioFrameCount(frameCount))
            levels[index] = Self.rootMeanSquare(of: buffer)
        }
        return levels
    }

    /// Applies a fast-attack, slow-release envelope follower to a level series.
    ///
    /// - Parameter levels: Raw per-window levels.
    /// - Returns: Smoothed levels of the same length.
    private func smooth(_ levels: [Float]) -> [Float] {
        let attackCoefficient = Float(1 - exp(-Self.windowDuration / Self.attackTime))
        let releaseCoefficient = Float(1 - exp(-Self.windowDuration / Self.releaseTime))
        var smoothed = [Float](repeating: 0, count: levels.count)
        var current: Float = 0
        for index in levels.indices {
            let target = levels[index]
            current += (target > current ? attackCoefficient : releaseCoefficient) * (target - current)
            smoothed[index] = current
        }
        return smoothed
    }

    /// Spreads each level to its neighbours by taking a running maximum.
    ///
    /// This covers the acoustic delay between playback and microphone pickup
    /// without estimating it, and keeps a meaningful reference level during the
    /// short tail after system audio stops. It is deliberately applied to raw
    /// rather than release-smoothed levels: a slow release would keep the
    /// reference alive for hundreds of milliseconds after the far end stops and
    /// duck the first words of the reply.
    ///
    /// - Parameters:
    ///   - levels: Raw per-window system levels.
    ///   - byWindows: How many windows to spread in each direction.
    /// - Returns: The dilated level series.
    private func dilate(_ levels: [Float], byWindows: Int) -> [Float] {
        guard byWindows > 0 else { return levels }
        var dilated = [Float](repeating: 0, count: levels.count)
        for index in levels.indices {
            let lower = max(levels.startIndex, index - byWindows)
            let upper = min(levels.index(before: levels.endIndex), index + byWindows)
            var peak: Float = 0
            for neighbour in lower...upper {
                peak = max(peak, levels[neighbour])
            }
            dilated[index] = peak
        }
        return dilated
    }

    /// Estimates the acoustic coupling gain from speaker output to microphone input.
    ///
    /// Bleed-only windows share one ratio of microphone level to system level,
    /// the coupling gain, while double-talk windows sit above it. A low
    /// percentile of the observed ratios therefore approximates the coupling
    /// without needing to know the speaker volume or microphone gain.
    ///
    /// - Parameters:
    ///   - reference: Dilated system levels.
    ///   - microphone: Smoothed microphone levels.
    /// - Returns: The coupling estimate, or nil when there is too little system audio to judge.
    private func estimateCoupling(reference: [Float], microphone: [Float]) -> Float? {
        var ratios: [Float] = []
        for index in reference.indices where reference[index] > Self.systemActivityFloor {
            ratios.append(microphone[index] / reference[index])
        }
        guard ratios.count >= Self.minimumCouplingWindows else { return nil }
        ratios.sort()
        let coupling = ratios[Int(Double(ratios.count - 1) * Self.couplingPercentile)]
        return coupling > 0 ? coupling : nil
    }

    /// Chooses a microphone gain for every analysis window.
    ///
    /// - Parameters:
    ///   - reference: Dilated system levels.
    ///   - microphone: Smoothed microphone levels.
    ///   - coupling: Estimated acoustic coupling gain.
    ///   - strength: Preset supplying the attenuation depths.
    /// - Returns: One linear gain per window.
    private func computeGains(reference: [Float], microphone: [Float], coupling: Float, strength: BleedStrength) -> [Float] {
        let ratioThreshold = coupling * Self.thresholdBias
        var gains = [Float](repeating: 1, count: reference.count)
        for index in reference.indices where reference[index] > Self.systemActivityFloor {
            gains[index] = microphone[index] <= ratioThreshold * reference[index] ? strength.bleedOnlyGain : strength.doubleTalkGain
        }
        return gains
    }

    /// Writes a copy of the microphone track with the per-window gains applied.
    ///
    /// Gains are ramped across each window rather than stepped, which keeps the
    /// transitions inaudible.
    ///
    /// - Parameters:
    ///   - gains: One linear gain per analysis window.
    ///   - sourceURL: The microphone track to read.
    ///   - outputURL: Destination for the processed track.
    ///   - startOffset: Where the microphone track begins on the shared timeline, in seconds.
    /// - Throws: BleedReductionError.bufferAllocationFailed or an AVFoundation read or write error.
    private func applyGains(_ gains: [Float], from sourceURL: URL, to outputURL: URL, startOffset: Double) throws {
        let file = try AVAudioFile(forReading: sourceURL)
        let format = file.processingFormat
        let channelCount = Int(format.channelCount)
        let maximumFrames = Self.maximumWindowFrames(sampleRate: format.sampleRate)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: maximumFrames) else {
            throw BleedReductionError.bufferAllocationFailed
        }
        let outputFile = try AVAudioFile(forWriting: outputURL, settings: file.fileFormat.settings)
        var ramp = [Float](repeating: 0, count: Int(maximumFrames))
        var previousGain: Float = 1
        var previousBoundary: AVAudioFramePosition = 0
        for index in gains.indices {
            let boundary = min(Self.frameBoundary(afterWindow: index, sampleRate: format.sampleRate, startOffset: startOffset), file.length)
            let frameCount = boundary - previousBoundary
            previousBoundary = max(previousBoundary, boundary)
            guard frameCount > 0 else { continue }
            try file.read(into: buffer, frameCount: AVAudioFrameCount(frameCount))
            guard buffer.frameLength > 0 else { break }
            let sampleCount = Int(buffer.frameLength)
            var start = previousGain
            var step = (gains[index] - previousGain) / Float(sampleCount)
            vDSP_vramp(&start, &step, &ramp, 1, vDSP_Length(sampleCount))
            if let channels = buffer.floatChannelData {
                for channel in 0..<channelCount {
                    vDSP_vmul(channels[channel], vDSP_Stride(buffer.stride), ramp, 1, channels[channel], vDSP_Stride(buffer.stride), vDSP_Length(sampleCount))
                }
            }
            try outputFile.write(from: buffer)
            previousGain = gains[index]
        }
        outputFile.close()
    }

    /// Counts the analysis windows a track spans on the shared timeline.
    ///
    /// - Parameters:
    ///   - file: The track to measure.
    ///   - startOffset: Where the track begins on the shared timeline, in seconds.
    /// - Returns: The number of windows from the timeline origin to the track's end.
    private static func windowCount(for file: AVAudioFile, startOffset: Double) -> Int {
        let duration = Double(file.length) / file.processingFormat.sampleRate
        return Int(((startOffset + duration) / Self.windowDuration).rounded(.up))
    }

    /// Computes the frame index one past the end of a window, in the track's own frames.
    ///
    /// Window indices are positions on the timeline shared by both tracks, so a
    /// track that starts late has its own frame zero at `startOffset`. Windows
    /// entirely before that point map to 0, which the callers read as "this
    /// track has no frames here".
    ///
    /// - Parameters:
    ///   - window: Zero-based window index on the shared timeline.
    ///   - sampleRate: Sample rate of the track in hertz.
    ///   - startOffset: Where the track begins on the shared timeline, in seconds.
    /// - Returns: The exclusive upper frame boundary of that window, never negative.
    private static func frameBoundary(afterWindow window: Int, sampleRate: Double, startOffset: Double) -> AVAudioFramePosition {
        let seconds = Double(window + 1) * Self.windowDuration - startOffset
        return max(0, AVAudioFramePosition((seconds * sampleRate).rounded()))
    }

    /// Computes a frame capacity large enough for any single window.
    ///
    /// - Parameter sampleRate: Sample rate of the track in hertz.
    /// - Returns: A safe per-window buffer capacity in frames.
    private static func maximumWindowFrames(sampleRate: Double) -> AVAudioFrameCount {
        AVAudioFrameCount((Self.windowDuration * sampleRate).rounded(.up)) + 1
    }

    /// Computes the level of a buffer as the root mean square across all channels.
    ///
    /// - Parameter buffer: A float PCM buffer holding one window.
    /// - Returns: The linear level, 0 for silence or an unsupported layout.
    private static func rootMeanSquare(of buffer: AVAudioPCMBuffer) -> Float {
        guard let channels = buffer.floatChannelData, buffer.frameLength > 0 else { return 0 }
        let channelCount = Int(buffer.format.channelCount)
        var sumOfSquares: Float = 0
        for channel in 0..<channelCount {
            var channelLevel: Float = 0
            vDSP_rmsqv(channels[channel], vDSP_Stride(buffer.stride), &channelLevel, vDSP_Length(buffer.frameLength))
            sumOfSquares += channelLevel * channelLevel
        }
        return (sumOfSquares / Float(channelCount)).squareRoot()
    }

    /// Correlates two level series in the decibel domain.
    ///
    /// Bleed makes the microphone envelope rise and fall with the system
    /// envelope, so a positive correlation is the evidence that bleed exists.
    /// Conversation without bleed is uncorrelated or anti-correlated, because
    /// the two parties take turns.
    ///
    /// - Parameters:
    ///   - first: One smoothed level series.
    ///   - second: The other smoothed level series, the same length.
    /// - Returns: The Pearson correlation coefficient, 0 when undefined.
    private func logCorrelation(_ first: [Float], _ second: [Float]) -> Float {
        guard first.count == second.count, first.count > 1 else { return 0 }
        let firstDecibels = first.map { 20 * log10(max($0, Self.decibelFloor)) }
        let secondDecibels = second.map { 20 * log10(max($0, Self.decibelFloor)) }
        let firstMean = firstDecibels.reduce(0, +) / Float(firstDecibels.count)
        let secondMean = secondDecibels.reduce(0, +) / Float(secondDecibels.count)
        var covariance: Float = 0
        var firstVariance: Float = 0
        var secondVariance: Float = 0
        for index in firstDecibels.indices {
            let firstDeviation = firstDecibels[index] - firstMean
            let secondDeviation = secondDecibels[index] - secondMean
            covariance += firstDeviation * secondDeviation
            firstVariance += firstDeviation * firstDeviation
            secondVariance += secondDeviation * secondDeviation
        }
        let denominator = (firstVariance * secondVariance).squareRoot()
        return denominator > 0 ? covariance / denominator : 0
    }
}
