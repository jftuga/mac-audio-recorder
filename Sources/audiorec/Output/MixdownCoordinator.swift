// MixdownCoordinator.swift
// Runs the optional bleed reduction pass and then the mixdown, so the record
// and mix subcommands share one code path. It owns the temporary directory that
// holds the processed microphone track and removes it once the mix is written,
// leaving the captured track files untouched.

import Foundation

/// Result of a completed mixdown.
struct MixdownOutcome {

    /// The mix file that was written.
    let outputURL: URL

    /// Report from the bleed reduction pass, or nil when it was not requested.
    let bleedReduction: BleedReductionResult?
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
    ///   - outputURL: Destination m4a file; any existing file is overwritten.
    ///   - systemGain: Linear gain for the system track.
    ///   - microphoneGain: Linear gain for the microphone track.
    ///   - reduceBleed: Bleed attenuation strength, or nil to mix the tracks as captured.
    /// - Returns: The outcome, including the bleed reduction report when one ran.
    /// - Throws: BleedReductionError, MixdownError, or an underlying AVFoundation or file system error.
    func mix(systemTrackURL: URL, microphoneTrackURL: URL, outputURL: URL, systemGain: Float, microphoneGain: Float, reduceBleed: BleedStrength?) throws -> MixdownOutcome {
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
            let result = try BleedReducer().reduceBleed(systemTrackURL: systemTrackURL, microphoneTrackURL: microphoneTrackURL, strength: reduceBleed, outputURL: directory.appendingPathComponent("mic-processed.caf"))
            reduction = result
            if let processed = result.processedMicrophoneURL {
                trackToMix = processed
            }
        }
        let written = try MixdownProcessor().mix(systemTrackURL: systemTrackURL, microphoneTrackURL: trackToMix, outputURL: outputURL, systemGain: systemGain, microphoneGain: microphoneGain)
        return MixdownOutcome(outputURL: written, bleedReduction: reduction)
    }
}
