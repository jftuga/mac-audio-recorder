// MixCommand.swift
// The mix subcommand: combines two already-finalized track files into one m4a,
// with optional gain changes and speaker bleed reduction. It exists so a mix can
// be produced or reproduced after the fact, with different settings, without
// re-recording. The mixdown itself is shared with "record --mix". The tracks'
// relative start times come from the sidecar the record command wrote, or from
// --mic-offset-ms when there is none.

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

    /// How much later the microphone track started than the system track, in milliseconds.
    ///
    /// A negative value must be written as --mic-offset-ms=-80; with a space
    /// the parser reads the minus sign as the start of another option, so the
    /// help text spells the equals form out.
    @Option(name: .customLong("mic-offset-ms"), help: "How much later the mic track started than the system track, in milliseconds. Write a negative value as --mic-offset-ms=-80. Default: read from the recording's -tracks.json sidecar, or 0.")
    var microphoneOffsetMilliseconds: Double?

    /// Allows an existing output file to be overwritten.
    @Flag(help: "Overwrite the output file if it already exists.")
    var force = false

    /// Validates paths, gains, and the output location at the CLI boundary.
    ///
    /// - Throws: ValidationError describing the first problem found.
    func validate() throws {
        try GainValidator.validate(systemGain: systemGain, microphoneGain: microphoneGain)
        if let microphoneOffsetMilliseconds, !microphoneOffsetMilliseconds.isFinite {
            throw ValidationError("--mic-offset-ms must be a finite number of milliseconds.")
        }
        for path in [systemTrack, microphoneTrack] {
            guard FileManager.default.isReadableFile(atPath: path) else {
                throw ValidationError("Cannot read track file: \(path)")
            }
        }
        let outputURL = makeOutputURL()
        guard outputURL.pathExtension.lowercased() == "m4a" else {
            throw ValidationError("The output file must have an .m4a extension; the mix is always AAC in an MPEG-4 container.")
        }
        let outputPath = outputURL.standardizedFileURL.path
        for path in [systemTrack, microphoneTrack] {
            guard URL(fileURLWithPath: path).standardizedFileURL.path != outputPath else {
                throw ValidationError("The output file would overwrite an input track: \(outputPath)")
            }
        }
        if !force && FileManager.default.fileExists(atPath: outputPath) {
            throw ValidationError("The output file already exists: \(outputPath); choose another --output or pass --force.")
        }
    }

    /// Mixes the tracks and reports what was written.
    ///
    /// - Throws: BleedReductionError, MixdownError, or an underlying AVFoundation or file system error.
    func run() async throws {
        let systemURL = URL(fileURLWithPath: systemTrack)
        let offsets = resolveStartOffsets(systemTrackURL: systemURL)
        let outcome = try MixdownCoordinator().mix(systemTrackURL: systemURL, microphoneTrackURL: URL(fileURLWithPath: microphoneTrack), outputURL: makeOutputURL(), systemGain: systemGain, microphoneGain: microphoneGain, reduceBleed: reduceBleed, systemStartOffset: offsets.system, microphoneStartOffset: offsets.microphone)
        if let reduction = outcome.bleedReduction {
            print(reduction.summary)
        }
        if let warning = outcome.clippingWarning {
            FileHandle.standardError.write(Data((warning + "\n").utf8))
        }
        print("Wrote mix: \(outcome.outputURL.path)")
    }

    /// Determines where each track sits on the shared timeline.
    ///
    /// An explicit --mic-offset-ms wins; otherwise the sidecar the record
    /// command wrote is used. With neither, both tracks are assumed to start
    /// together, which is how recordings made before sidecars existed behave.
    ///
    /// Only the difference between the two tracks matters, so a negative option
    /// value is expressed by delaying the system track rather than by giving
    /// the microphone a negative offset.
    ///
    /// - Parameter systemTrackURL: Location of the system audio track, used to find the sidecar.
    /// - Returns: The system and microphone start offsets in seconds, both non-negative.
    private func resolveStartOffsets(systemTrackURL: URL) -> (system: Double, microphone: Double) {
        if let microphoneOffsetMilliseconds {
            let gap = microphoneOffsetMilliseconds / 1000
            return gap >= 0 ? (0, gap) : (-gap, 0)
        }
        guard let manifest = TrackManifest.read(forSystemTrack: systemTrackURL) else {
            FileHandle.standardError.write(Data("audiorec: no track manifest found beside \(systemTrackURL.lastPathComponent); assuming both tracks start together. Pass --mic-offset-ms if they do not.\n".utf8))
            return (0, 0)
        }
        return (manifest.system.startOffsetSeconds, manifest.microphone.startOffsetSeconds)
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
