// MixCommand.swift
// The mix subcommand: combines two already-finalized track files into one m4a,
// with optional gain changes and speaker bleed reduction. It exists so a mix can
// be produced or reproduced after the fact, with different settings, without
// re-recording. The mixdown itself is shared with "record --mix".

import ArgumentParser
import Foundation

/// Lets --reduce-bleed accept the strength names on the command line.
///
/// The conformance lives here rather than with the type so the Output layer does
/// not depend on the argument parsing library.
extension BleedStrength: ExpressibleByArgument {}

/// Mixes a finalized system track and microphone track into a single m4a file.
struct MixCommand: AsyncParsableCommand {

    /// Subcommand name and abstract shown in help output.
    static let configuration = CommandConfiguration(commandName: "mix", abstract: "Mix finalized system and microphone tracks into one m4a file.")

    /// Path to the system audio track file.
    @Argument(help: "System audio track file.")
    var systemTrack: String

    /// Path to the microphone track file.
    @Argument(help: "Microphone track file.")
    var microphoneTrack: String

    /// Destination m4a file; defaults to a name derived from the system track.
    @Option(help: "Output m4a file. Default: the system track name with \"-system\" replaced by \"-mix\".")
    var output: String?

    /// Linear gain applied to the system track.
    @Option(name: .customLong("system-gain"), help: "Linear gain applied to the system track.")
    var systemGain: Float = 1.0

    /// Linear gain applied to the microphone track.
    @Option(name: .customLong("mic-gain"), help: "Linear gain applied to the microphone track.")
    var microphoneGain: Float = 1.0

    /// Strength of speaker bleed attenuation, or nil to mix the tracks as captured.
    @Option(name: .customLong("reduce-bleed"), help: "Attenuate system audio picked up by the microphone: light, normal, or aggressive.")
    var reduceBleed: BleedStrength?

    /// Validates paths and gains at the CLI boundary.
    ///
    /// - Throws: ValidationError describing the first problem found.
    func validate() throws {
        if microphoneGain <= 0 || systemGain <= 0 {
            throw ValidationError("Gains must be greater than zero.")
        }
        for path in [systemTrack, microphoneTrack] {
            guard FileManager.default.isReadableFile(atPath: path) else {
                throw ValidationError("Cannot read track file: \(path)")
            }
        }
        let outputPath = makeOutputURL().standardizedFileURL.path
        for path in [systemTrack, microphoneTrack] {
            guard URL(fileURLWithPath: path).standardizedFileURL.path != outputPath else {
                throw ValidationError("The output file would overwrite an input track: \(outputPath)")
            }
        }
    }

    /// Mixes the tracks and reports what was written.
    ///
    /// - Throws: BleedReductionError, MixdownError, or an underlying AVFoundation or file system error.
    func run() async throws {
        let outcome = try MixdownCoordinator().mix(systemTrackURL: URL(fileURLWithPath: systemTrack), microphoneTrackURL: URL(fileURLWithPath: microphoneTrack), outputURL: makeOutputURL(), systemGain: systemGain, microphoneGain: microphoneGain, reduceBleed: reduceBleed)
        if let reduction = outcome.bleedReduction {
            print(reduction.summary)
        }
        print("Wrote mix: \(outcome.outputURL.path)")
    }

    /// Resolves the output location, deriving it from the system track when --output is absent.
    ///
    /// - Returns: The m4a file location to write.
    private func makeOutputURL() -> URL {
        if let output {
            return URL(fileURLWithPath: output)
        }
        let systemURL = URL(fileURLWithPath: systemTrack)
        var baseName = systemURL.deletingPathExtension().lastPathComponent
        if baseName.hasSuffix("-system") {
            baseName = String(baseName.dropLast("-system".count))
        }
        return systemURL.deletingLastPathComponent().appendingPathComponent("\(baseName)-mix.m4a")
    }
}
