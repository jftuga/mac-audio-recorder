// MixdownProcessorTests.swift
// Covers the parts of the mixdown that are arithmetic rather than taste: how
// long the output is once a track's start offset is honoured, where offset
// content actually lands, how gain scales the rendered peak, and whether
// clipping is noticed.

import AVFAudio
import Foundation
import Testing

@testable import audiorec

@Suite("MixdownProcessor")
struct MixdownProcessorTests {

    /// Writes a pair of mono tracks into a scratch directory.
    ///
    /// - Parameters:
    ///   - scratch: Directory receiving the files.
    ///   - system: System track samples.
    ///   - microphone: Microphone track samples.
    /// - Returns: The two track locations and the mix destination.
    /// - Throws: An AVFoundation or file system error.
    private func makeTracks(in scratch: ScratchDirectory, system: [Float], microphone: [Float]) throws -> (system: URL, microphone: URL, output: URL) {
        let systemURL = scratch.file("system.caf")
        let microphoneURL = scratch.file("mic.caf")
        try AudioTestSupport.write(system, to: systemURL)
        try AudioTestSupport.write(microphone, to: microphoneURL)
        return (systemURL, microphoneURL, scratch.file("mix.m4a"))
    }

    /// Measures the duration of a written audio file.
    ///
    /// - Parameter url: The file to measure.
    /// - Returns: Its duration in seconds.
    /// - Throws: An AVFoundation error when the file cannot be opened.
    private func duration(of url: URL) throws -> Double {
        let file = try AVAudioFile(forReading: url)
        return Double(file.length) / file.processingFormat.sampleRate
    }

    @Test("the mix runs as long as the later-finishing track")
    func outputDurationCoversOffsetTrack() throws {
        let scratch = try ScratchDirectory()
        let tracks = try makeTracks(in: scratch, system: AudioTestSupport.tone(frequency: 440, amplitude: 0.2, seconds: 1.0), microphone: AudioTestSupport.tone(frequency: 800, amplitude: 0.2, seconds: 1.0))
        let result = try MixdownProcessor().mix(systemTrackURL: tracks.system, microphoneTrackURL: tracks.microphone, outputURL: tracks.output, systemGain: 1, microphoneGain: 1, systemStartOffset: 0, microphoneStartOffset: 0.5)
        // The microphone starts half a second late, so the mix must run 1.5 s
        // rather than the 1.0 s of the longest input file.
        #expect(abs(try duration(of: result.outputURL) - 1.5) < 0.15)
    }

    @Test("an offset track's content lands after the offset, not at the start")
    func offsetDelaysContent() throws {
        let scratch = try ScratchDirectory()
        let tracks = try makeTracks(in: scratch, system: AudioTestSupport.silence(seconds: 3.0), microphone: AudioTestSupport.tone(frequency: 800, amplitude: 0.5, seconds: 1.0))
        let result = try MixdownProcessor().mix(systemTrackURL: tracks.system, microphoneTrackURL: tracks.microphone, outputURL: tracks.output, systemGain: 1, microphoneGain: 1, systemStartOffset: 0, microphoneStartOffset: 1.0)
        let mixed = try AudioTestSupport.read(result.outputURL)
        let beforeOffset = AudioTestSupport.rootMeanSquare(mixed, from: 0.1, to: 0.8)
        let afterOffset = AudioTestSupport.rootMeanSquare(mixed, from: 1.2, to: 1.8)
        #expect(beforeOffset < 0.01)
        #expect(afterOffset > 0.1)
    }

    @Test("doubling a track's gain doubles the rendered peak")
    func gainScalesThePeak() throws {
        let scratch = try ScratchDirectory()
        let tracks = try makeTracks(in: scratch, system: AudioTestSupport.tone(frequency: 440, amplitude: 0.2, seconds: 1.0), microphone: AudioTestSupport.silence(seconds: 1.0))
        let unity = try MixdownProcessor().mix(systemTrackURL: tracks.system, microphoneTrackURL: tracks.microphone, outputURL: scratch.file("unity.m4a"), systemGain: 1, microphoneGain: 1, systemStartOffset: 0, microphoneStartOffset: 0)
        let doubled = try MixdownProcessor().mix(systemTrackURL: tracks.system, microphoneTrackURL: tracks.microphone, outputURL: scratch.file("doubled.m4a"), systemGain: 2, microphoneGain: 1, systemStartOffset: 0, microphoneStartOffset: 0)
        #expect(unity.peakLevel > 0)
        #expect(abs(doubled.peakLevel / unity.peakLevel - 2) < 0.1)
    }

    @Test("summing two hot tracks is reported as clipping")
    func hotTracksClip() throws {
        let scratch = try ScratchDirectory()
        let hot = AudioTestSupport.tone(frequency: 440, amplitude: 0.9, seconds: 1.0)
        let tracks = try makeTracks(in: scratch, system: hot, microphone: hot)
        let result = try MixdownProcessor().mix(systemTrackURL: tracks.system, microphoneTrackURL: tracks.microphone, outputURL: tracks.output, systemGain: 1, microphoneGain: 1, systemStartOffset: 0, microphoneStartOffset: 0)
        #expect(result.peakLevel > 1)
        let outcome = MixdownOutcome(outputURL: result.outputURL, bleedReduction: nil, peakLevel: result.peakLevel)
        #expect(outcome.didClip)
        #expect(outcome.clippingWarning != nil)
    }

    @Test("summing two quiet tracks is not reported as clipping")
    func quietTracksDoNotClip() throws {
        let scratch = try ScratchDirectory()
        let quiet = AudioTestSupport.tone(frequency: 440, amplitude: 0.2, seconds: 1.0)
        let tracks = try makeTracks(in: scratch, system: quiet, microphone: quiet)
        let result = try MixdownProcessor().mix(systemTrackURL: tracks.system, microphoneTrackURL: tracks.microphone, outputURL: tracks.output, systemGain: 1, microphoneGain: 1, systemStartOffset: 0, microphoneStartOffset: 0)
        let outcome = MixdownOutcome(outputURL: result.outputURL, bleedReduction: nil, peakLevel: result.peakLevel)
        #expect(!outcome.didClip)
        #expect(outcome.clippingWarning == nil)
    }
}
