// MixdownCoordinator.swift
// Runs the optional bleed reduction pass and then the mixdown, so the record
// and mix subcommands share one code path. It owns the temporary directory that
// holds the processed microphone track and removes it once the mix is written,
// leaving the captured track files untouched. Both stages need the tracks'
// start offsets, one to align its analysis and the other to align its output,
// so the offsets pass straight through to each.

import Foundation

/// Result of a completed mixdown.
struct MixdownOutcome {

    /// The mix file that was written.
    let outputURL: URL

    /// Report from the bleed reduction pass, or nil when it was not requested.
    let bleedReduction: BleedReductionResult?

    /// Largest absolute sample value in the rendered mix, linear scale.
    let peakLevel: Float

    /// True when the summed tracks exceeded full scale and the encoder clipped them.
    var didClip: Bool { peakLevel > 1 }

    /// One-line clipping warning suitable for stderr, or nil when the mix stayed within range.
    var clippingWarning: String? {
        guard didClip else { return nil }
        return "audiorec: the mix peaked at \(String(format: "%+.1f", 20 * log10(peakLevel))) dBFS and was clipped; lower --mic-gain or --system-gain and mix again."
    }
}

/// Orchestrates bleed reduction and mixdown as one operation.
struct MixdownCoordinator {

    /// Creates a coordinator.
    init() {}

    /// Optionally reduces bleed, then mixes the two tracks into one m4a file.
    ///
    /// - Parameters:
    ///   - systemTrackURL: Finalized system audio track.
    ///   - microphoneTrackURL: Finalized microphone track.
    ///   - outputURL: Destination m4a file, overwritten unconditionally; whether overwriting is allowed is the calling command's decision.
    ///   - systemGain: Linear gain for the system track.
    ///   - microphoneGain: Linear gain for the microphone track.
    ///   - reduceBleed: Bleed attenuation strength, or nil to mix the tracks as captured.
    ///   - systemStartOffset: Where the system track begins on the shared timeline, in seconds.
    ///   - microphoneStartOffset: Where the microphone track begins on the shared timeline, in seconds.
    /// - Returns: The outcome, carrying the rendered peak level and the bleed reduction report when one ran.
    /// - Throws: BleedReductionError, MixdownError, or an underlying AVFoundation or file system error.
    func mix(systemTrackURL: URL, microphoneTrackURL: URL, outputURL: URL, systemGain: Float, microphoneGain: Float, reduceBleed: BleedStrength?, systemStartOffset: Double, microphoneStartOffset: Double) throws -> MixdownOutcome {
        var temporaryDirectory: URL?
        defer {
            if let temporaryDirectory {
                try? FileManager.default.removeItem(at: temporaryDirectory)
            }
        }
        var reduction: BleedReductionResult?
        var trackToMix = microphoneTrackURL
        if let reduceBleed {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("audiorec-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            temporaryDirectory = directory
            let result = try BleedReducer().reduceBleed(systemTrackURL: systemTrackURL, microphoneTrackURL: microphoneTrackURL, strength: reduceBleed, outputURL: directory.appendingPathComponent("mic-processed.caf"), systemStartOffset: systemStartOffset, microphoneStartOffset: microphoneStartOffset)
            reduction = result
            if let processed = result.processedMicrophoneURL {
                trackToMix = processed
            }
        }
        let rendered = try MixdownProcessor().mix(systemTrackURL: systemTrackURL, microphoneTrackURL: trackToMix, outputURL: outputURL, systemGain: systemGain, microphoneGain: microphoneGain, systemStartOffset: systemStartOffset, microphoneStartOffset: microphoneStartOffset)
        return MixdownOutcome(outputURL: rendered.outputURL, bleedReduction: reduction, peakLevel: rendered.peakLevel)
    }
}
