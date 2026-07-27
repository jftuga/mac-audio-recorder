// BleedReducerTests.swift
// Measures the ducker against synthetic tracks whose bleed sits at a frequency
// distinct from the near voice, so bleed survival and near-voice survival can be
// checked separately per segment. This reproduces the measurement table in
// PLAN.md as an executable check, and covers the start-offset handling that
// keeps the two envelopes on one timeline.

import Foundation
import Testing

@testable import audiorec

/// A synthetic speakers-open recording with known content in each segment.
///
/// The layout alternates speech with mutual silence, as a real conversation
/// does. The pauses matter to the measurement rather than being padding: the
/// envelope correlation that gates the whole feature is driven by both tracks
/// falling quiet together, and a scenario of back-to-back speech with no pauses
/// is anti-correlated no matter how much bleed it contains.
struct BleedScenario {

    /// Length of every segment in seconds.
    static let segmentSeconds = 3.0

    /// Guard skipped at each segment edge when measuring, covering the hold and ramp transitions.
    static let measurementGuard = 0.5

    /// Peak amplitude of the far-end audio in the system track.
    static let systemAmplitude: Float = 0.5

    /// Peak amplitude of the far-end audio as it leaks into the microphone.
    static let bleedAmplitude: Float = 0.15

    /// Peak amplitude of the near speaker's voice in the microphone track.
    static let nearAmplitude: Float = 0.3

    /// Segment index carrying far-end speech and its bleed, with no near voice.
    static let firstBleedOnlySegment = 1

    /// Segment index carrying only the near speaker.
    static let nearOnlySegment = 3

    /// Segment index carrying both parties at once.
    static let doubleTalkSegment = 5

    /// Second segment index carrying far-end speech and its bleed.
    static let secondBleedOnlySegment = 7

    /// The system track samples.
    let systemTrack: [Float]

    /// The microphone track samples.
    let microphoneTrack: [Float]

    /// Builds the eight-segment scenario, alternating speech with mutual silence.
    ///
    /// - Parameter includeBleed: When false the microphone carries no leakage, standing in for a headphone recording.
    init(includeBleed: Bool = true) {
        let seconds = Self.segmentSeconds
        let farEnd = AudioTestSupport.tone(frequency: 440, amplitude: Self.systemAmplitude, seconds: seconds)
        let bleed = AudioTestSupport.tone(frequency: 1500, amplitude: includeBleed ? Self.bleedAmplitude : 0, seconds: seconds)
        let near = AudioTestSupport.tone(frequency: 800, amplitude: Self.nearAmplitude, seconds: seconds)
        let quiet = AudioTestSupport.silence(seconds: seconds)
        systemTrack = quiet + farEnd + quiet + quiet + quiet + farEnd + quiet + farEnd
        microphoneTrack = quiet + bleed + quiet + near + quiet + AudioTestSupport.sum(bleed, near) + quiet + bleed
    }

    /// The measurement window inside a segment, in seconds from the timeline origin.
    ///
    /// - Parameter index: Zero-based segment index.
    /// - Returns: The start and end of the interior of that segment.
    static func interior(ofSegment index: Int) -> (start: Double, end: Double) {
        let start = Double(index) * segmentSeconds
        return (start + measurementGuard, start + segmentSeconds - measurementGuard)
    }
}

/// What one reduction run did to each interesting segment.
struct BleedMeasurement {

    /// The reducer's own report.
    let result: BleedReductionResult

    /// Attenuation in decibels for the first bleed-only segment.
    let firstBleedOnly: Float

    /// Attenuation in decibels for the near-only segment.
    let nearOnly: Float

    /// Attenuation in decibels for the double-talk segment.
    let doubleTalk: Float

    /// Attenuation in decibels for the second bleed-only segment.
    let secondBleedOnly: Float
}

@Suite("BleedReducer")
struct BleedReducerTests {

    /// Tolerance in decibels allowed against the documented attenuation table.
    private static let tolerance: Float = 1.5

    /// Runs the reducer over the scenario and measures what happened per segment.
    ///
    /// - Parameters:
    ///   - strength: Preset to apply.
    ///   - microphoneStartOffset: Seconds of the timeline missing from the head of the microphone track.
    /// - Returns: The measured attenuation of each interesting segment.
    /// - Throws: A file or AVFoundation error, a bleed reduction error, or a requirement failure when no processing happened.
    private func measure(strength: BleedStrength, microphoneStartOffset: Double = 0) throws -> BleedMeasurement {
        let scratch = try ScratchDirectory()
        let scenario = BleedScenario()
        let systemURL = scratch.file("system.caf")
        let microphoneURL = scratch.file("mic.caf")
        let droppedFrames = Int((microphoneStartOffset * AudioTestSupport.sampleRate).rounded())
        let microphoneSamples = Array(scenario.microphoneTrack.dropFirst(droppedFrames))
        try AudioTestSupport.write(scenario.systemTrack, to: systemURL)
        try AudioTestSupport.write(microphoneSamples, to: microphoneURL)
        let result = try BleedReducer().reduceBleed(systemTrackURL: systemURL, microphoneTrackURL: microphoneURL, strength: strength, outputURL: scratch.file("mic-processed.caf"), systemStartOffset: 0, microphoneStartOffset: microphoneStartOffset)
        let processedURL = try #require(result.processedMicrophoneURL, "expected the reducer to process the microphone track")
        let processed = try AudioTestSupport.read(processedURL)
        // Both signals are indexed from the microphone file's own frame zero,
        // which sits microphoneStartOffset later on the shared timeline.
        let attenuation = { (segment: Int) -> Float in
            let interior = BleedScenario.interior(ofSegment: segment)
            let start = interior.start - microphoneStartOffset
            let end = interior.end - microphoneStartOffset
            let before = AudioTestSupport.rootMeanSquare(microphoneSamples, from: start, to: end)
            let after = AudioTestSupport.rootMeanSquare(processed, from: start, to: end)
            return AudioTestSupport.decibels(after, relativeTo: before)
        }
        return BleedMeasurement(result: result, firstBleedOnly: attenuation(BleedScenario.firstBleedOnlySegment), nearOnly: attenuation(BleedScenario.nearOnlySegment), doubleTalk: attenuation(BleedScenario.doubleTalkSegment), secondBleedOnly: attenuation(BleedScenario.secondBleedOnlySegment))
    }

    @Test("light attenuates bleed-only passages by 20 dB and double-talk by 6 dB")
    func lightStrength() throws {
        let measured = try measure(strength: .light)
        #expect(measured.result.bleedDetected)
        #expect(abs(measured.firstBleedOnly - -20) < Self.tolerance)
        #expect(abs(measured.secondBleedOnly - -20) < Self.tolerance)
        #expect(abs(measured.nearOnly) < Self.tolerance)
        #expect(abs(measured.doubleTalk - -6) < Self.tolerance)
    }

    @Test("normal attenuates bleed-only passages by 40 dB and double-talk by 12 dB")
    func normalStrength() throws {
        let measured = try measure(strength: .normal)
        #expect(measured.result.bleedDetected)
        #expect(abs(measured.firstBleedOnly - -40) < Self.tolerance)
        #expect(abs(measured.secondBleedOnly - -40) < Self.tolerance)
        #expect(abs(measured.nearOnly) < Self.tolerance)
        #expect(abs(measured.doubleTalk - -12) < Self.tolerance)
    }

    @Test("aggressive mutes bleed-only passages and attenuates double-talk by 18 dB")
    func aggressiveStrength() throws {
        let measured = try measure(strength: .aggressive)
        #expect(measured.result.bleedDetected)
        #expect(measured.firstBleedOnly == -.infinity)
        #expect(measured.secondBleedOnly == -.infinity)
        #expect(abs(measured.nearOnly) < Self.tolerance)
        #expect(abs(measured.doubleTalk - -18) < Self.tolerance)
    }

    @Test("a headphone recording is left unprocessed")
    func noBleedControl() throws {
        let scratch = try ScratchDirectory()
        let scenario = BleedScenario(includeBleed: false)
        let systemURL = scratch.file("system.caf")
        let microphoneURL = scratch.file("mic.caf")
        try AudioTestSupport.write(scenario.systemTrack, to: systemURL)
        try AudioTestSupport.write(scenario.microphoneTrack, to: microphoneURL)
        let result = try BleedReducer().reduceBleed(systemTrackURL: systemURL, microphoneTrackURL: microphoneURL, strength: .normal, outputURL: scratch.file("mic-processed.caf"), systemStartOffset: 0, microphoneStartOffset: 0)
        #expect(!result.bleedDetected)
        #expect(result.processedMicrophoneURL == nil)
    }

    @Test("a late-starting microphone track is analyzed on the shared timeline")
    func lateMicrophoneTrackWithCorrectOffset() throws {
        let aligned = try measure(strength: .normal)
        let offset = try measure(strength: .normal, microphoneStartOffset: 0.2)
        #expect(offset.result.bleedDetected)
        #expect(abs(offset.firstBleedOnly - aligned.firstBleedOnly) < Self.tolerance)
        #expect(abs(offset.secondBleedOnly - aligned.secondBleedOnly) < Self.tolerance)
        #expect(abs(offset.nearOnly - aligned.nearOnly) < Self.tolerance)
        #expect(abs(offset.doubleTalk - aligned.doubleTalk) < Self.tolerance)
    }

    @Test("ignoring a known start offset degrades the evidence for bleed")
    func wrongOffsetDegradesCorrelation() throws {
        let scratch = try ScratchDirectory()
        let scenario = BleedScenario()
        let offset = 1.5
        let systemURL = scratch.file("system.caf")
        let microphoneURL = scratch.file("mic.caf")
        let droppedFrames = Int((offset * AudioTestSupport.sampleRate).rounded())
        try AudioTestSupport.write(scenario.systemTrack, to: systemURL)
        try AudioTestSupport.write(Array(scenario.microphoneTrack.dropFirst(droppedFrames)), to: microphoneURL)
        let correct = try BleedReducer().reduceBleed(systemTrackURL: systemURL, microphoneTrackURL: microphoneURL, strength: .normal, outputURL: scratch.file("correct.caf"), systemStartOffset: 0, microphoneStartOffset: offset)
        let wrong = try BleedReducer().reduceBleed(systemTrackURL: systemURL, microphoneTrackURL: microphoneURL, strength: .normal, outputURL: scratch.file("wrong.caf"), systemStartOffset: 0, microphoneStartOffset: 0)
        #expect(correct.envelopeCorrelation > wrong.envelopeCorrelation)
    }
}
