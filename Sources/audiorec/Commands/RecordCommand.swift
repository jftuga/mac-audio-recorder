// RecordCommand.swift
// The record subcommand: validates flags, checks permissions, builds the
// capture pipeline, and runs until a signal, the optional duration, or a
// stream error stops it. Tracks are always written separately; the optional
// mixdown runs as a discrete step after the track files are finalized. Once
// both tracks are closed their first-frame timestamps are compared to work out
// how far apart they started, which is recorded in a sidecar so a later mix can
// line them up again.

import ArgumentParser
import AVFoundation
import Foundation
import ScreenCaptureKit

/// Errors raised by the record command before capture starts.
enum RecordingError: Error, CustomStringConvertible {

    /// Screen Recording authorization is missing.
    case screenRecordingNotAuthorized

    /// Microphone authorization is missing.
    case microphoneNotAuthorized

    /// Output files already exist at the chosen basename; contains their names.
    case outputExists([String])

    /// Human-readable description of the failure.
    var description: String {
        switch self {
        case .screenRecordingNotAuthorized:
            return "Screen Recording permission is not granted; run \"audiorec permissions\" once from a local session"
        case .microphoneNotAuthorized:
            return "Microphone permission is not granted; run \"audiorec permissions\" once from a local session"
        case .outputExists(let names):
            return "refusing to overwrite an earlier recording: \(names.joined(separator: ", ")); choose another --name or pass --force"
        }
    }
}

/// Captures system audio and microphone to separate track files until stopped.
struct RecordCommand: AsyncParsableCommand {

    /// Subcommand name and abstract shown in help output.
    static let configuration = CommandConfiguration(commandName: "record", abstract: "Record system audio and microphone to separate track files.")

    /// Largest believable gap between the two tracks' first frames, in seconds.
    ///
    /// A microphone typically starts delivering a fraction of a second after
    /// system audio. Anything beyond this is treated as evidence that the two
    /// timestamps cannot be compared rather than as a real head start.
    private static let maximumPlausibleStartGap = 5.0

    /// Output directory; defaults to the current working directory.
    @Option(help: "Output directory. Default: current working directory.")
    var output: String?

    /// Basename for the output files; defaults to a timestamp.
    @Option(help: "Basename for output files. Default: timestamp-derived.")
    var name: String?

    /// Bundle identifiers to restrict system audio capture to; repeatable.
    @Option(name: .customLong("target-bundle-id"), help: "Restrict system audio capture to this application only. Repeatable.")
    var targetBundleIdentifiers: [String] = []

    /// Microphone device unique ID; defaults to the system default input.
    @Option(name: .customLong("mic-device"), help: "Microphone by unique ID. Default: system default input.")
    var microphoneDeviceUID: String?

    /// Disables microphone capture.
    @Flag(name: .customLong("no-mic"), help: "System audio only.")
    var noMicrophone = false

    /// Disables system audio capture.
    @Flag(name: .customLong("no-system"), help: "Microphone only.")
    var noSystem = false

    /// Optional hard stop after this many seconds.
    @Option(help: "Stop after this many seconds. Default: run until signalled.")
    var duration: Double?

    /// Enables the post-capture mixdown to an m4a file.
    @Flag(help: "After capture finalizes, produce an additional mixed-down m4a file.")
    var mix = false

    /// Linear gain applied to the microphone track during mixdown.
    @Option(name: .customLong("mic-gain"), help: "Linear gain applied to the microphone track during mixdown only.")
    var microphoneGain: Float = 1.0

    /// Linear gain applied to the system track during mixdown.
    @Option(name: .customLong("system-gain"), help: "Linear gain applied to the system track during mixdown only.")
    var systemGain: Float = 1.0

    /// Strength of speaker bleed attenuation applied during mixdown.
    @Option(name: .customLong("reduce-bleed"), help: "During mixdown only, attenuate system audio picked up by the microphone: light, normal, or aggressive.")
    var reduceBleed: BleedStrength?

    /// Allows an earlier recording at the same basename to be overwritten.
    @Flag(help: "Overwrite existing output files at the chosen basename.")
    var force = false

    /// Suppresses periodic progress output.
    @Flag(help: "Suppress progress output.")
    var quiet = false

    /// Validates flag combinations aggressively at the CLI boundary.
    ///
    /// - Throws: ValidationError describing the first invalid combination found.
    func validate() throws {
        if noMicrophone && noSystem {
            throw ValidationError("--no-mic and --no-system together leave nothing to record.")
        }
        if mix && (noMicrophone || noSystem) {
            throw ValidationError("--mix requires both tracks; it cannot be combined with --no-mic or --no-system.")
        }
        if !mix && (microphoneGain != 1.0 || systemGain != 1.0) {
            throw ValidationError("--mic-gain and --system-gain only apply during mixdown; add --mix.")
        }
        if !mix && reduceBleed != nil {
            throw ValidationError("--reduce-bleed only applies during mixdown; add --mix.")
        }
        try GainValidator.validate(systemGain: systemGain, microphoneGain: microphoneGain)
        if let duration, duration <= 0 {
            throw ValidationError("--duration must be greater than zero.")
        }
        if microphoneDeviceUID != nil && noMicrophone {
            throw ValidationError("--mic-device conflicts with --no-mic.")
        }
        if !targetBundleIdentifiers.isEmpty && noSystem {
            throw ValidationError("--target-bundle-id conflicts with --no-system.")
        }
        if let name, name.isEmpty || name.contains("/") {
            throw ValidationError("--name must be a non-empty basename without path separators.")
        }
    }

    /// Runs the capture until a signal, the duration guard, or a stream error stops it.
    ///
    /// - Throws: RecordingError, capture setup errors, or ExitCode(1) after a mid-capture stream failure.
    func run() async throws {
        let capturesSystem = !noSystem
        let capturesMicrophone = !noMicrophone
        guard PermissionChecker.screenRecordingAuthorized() else {
            throw RecordingError.screenRecordingNotAuthorized
        }
        if capturesMicrophone {
            try await ensureMicrophoneAuthorization()
        }
        let resolvedMicrophoneUID = capturesMicrophone ? try MicrophoneDeviceResolver.resolveDeviceUID(microphoneDeviceUID) : nil
        let content = try await SCShareableContent.current
        let filter = try ContentFilterFactory.makeFilter(content: content, targetBundleIdentifiers: targetBundleIdentifiers)
        let outputDirectory = URL(fileURLWithPath: output ?? FileManager.default.currentDirectoryPath, isDirectory: true)
        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        let baseName = name ?? Self.timestampName()
        if !force {
            try checkForExistingOutput(directory: outputDirectory, baseName: baseName, capturesSystem: capturesSystem, capturesMicrophone: capturesMicrophone)
        }
        let systemMeter = LevelMeter()
        let microphoneMeter = LevelMeter()
        let systemWriter = capturesSystem ? AudioTrackWriter(url: outputDirectory.appendingPathComponent("\(baseName)-system.caf"), meter: systemMeter) : nil
        let microphoneWriter = capturesMicrophone ? AudioTrackWriter(url: outputDirectory.appendingPathComponent("\(baseName)-mic.caf"), meter: microphoneMeter) : nil
        let (stopStream, stopContinuation) = AsyncStream.makeStream(of: RecordingStopReason.self)
        let handler = StreamOutputHandler(systemTrackWriter: systemWriter, microphoneTrackWriter: microphoneWriter, stopContinuation: stopContinuation)
        let configuration = RecordingSession.makeConfiguration(capturesSystemAudio: capturesSystem, capturesMicrophone: capturesMicrophone, microphoneDeviceUID: resolvedMicrophoneUID)
        let session = try RecordingSession(filter: filter, configuration: configuration, outputHandler: handler, capturesSystemAudio: capturesSystem, capturesMicrophone: capturesMicrophone)
        let signalHandler = SignalHandler(signals: [SIGINT, SIGTERM]) { stopContinuation.yield(.signalReceived($0)) }
        do {
            try await session.start()
        } catch {
            signalHandler.cancel()
            throw error
        }
        if !quiet {
            FileHandle.standardError.write(Data("Recording; stop with Ctrl-C or SIGTERM.\n".utf8))
        }
        let startDate = Date()
        var durationTask: Task<Void, Never>?
        if let duration {
            durationTask = Task { try? await Task.sleep(for: .seconds(duration)); stopContinuation.yield(.durationElapsed) }
        }
        let progressTask = quiet ? nil : Self.makeProgressTask(systemMeter: capturesSystem ? systemMeter : nil, microphoneMeter: capturesMicrophone ? microphoneMeter : nil, startDate: startDate)
        // The loop below always assigns before it breaks, and nothing finishes
        // the stream, so this initial value only exists to satisfy definite
        // initialization; it is never the reason capture actually stopped.
        var stopReason = RecordingStopReason.durationElapsed
        for await reason in stopStream {
            stopReason = reason
            break
        }
        progressTask?.cancel()
        durationTask?.cancel()
        await session.stop()
        let systemSummary = systemWriter?.finalize()
        let microphoneSummary = microphoneWriter?.finalize()
        // Only now is it safe to stop absorbing signals: the track files are
        // closed, so a second Ctrl-C can no longer truncate them, and the user
        // regains the ability to abort a long mixdown.
        signalHandler.cancel()
        report(summary: systemSummary, label: "system")
        report(summary: microphoneSummary, label: "mic")
        let offsets = Self.startOffsets(systemSummary: systemSummary, microphoneSummary: microphoneSummary)
        writeManifest(systemSummary: systemSummary, microphoneSummary: microphoneSummary, offsets: offsets, directory: outputDirectory, baseName: baseName)
        if mix {
            runMixdown(systemSummary: systemSummary, microphoneSummary: microphoneSummary, offsets: offsets, outputDirectory: outputDirectory, baseName: baseName)
        }
        if case .streamError(let error) = stopReason {
            FileHandle.standardError.write(Data("audiorec: stream stopped unexpectedly: \(error.localizedDescription)\n".utf8))
            throw ExitCode(1)
        }
    }

    /// Refuses to start when files from an earlier recording sit at this basename.
    ///
    /// Checked here rather than in validate() because the default basename is
    /// derived from the clock and is therefore unknown until the run begins.
    ///
    /// - Parameters:
    ///   - directory: Directory that will receive the output files.
    ///   - baseName: Basename shared by every output file.
    ///   - capturesSystem: Whether a system track will be written.
    ///   - capturesMicrophone: Whether a microphone track will be written.
    /// - Throws: RecordingError.outputExists listing the files that are in the way.
    private func checkForExistingOutput(directory: URL, baseName: String, capturesSystem: Bool, capturesMicrophone: Bool) throws {
        var candidates: [String] = []
        if capturesSystem { candidates.append("\(baseName)-system.caf") }
        if capturesMicrophone { candidates.append("\(baseName)-mic.caf") }
        if mix {
            candidates.append("\(baseName)-mix.m4a")
        }
        if capturesSystem && capturesMicrophone {
            candidates.append(baseName + TrackManifest.fileSuffix)
        }
        let existing = candidates.filter { FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path) }
        guard existing.isEmpty else {
            throw RecordingError.outputExists(existing)
        }
    }

    /// Places the two tracks on a shared timeline from their first-frame timestamps.
    ///
    /// The earlier track anchors the timeline at zero and the other carries the
    /// gap between them. A gap that is negative, not finite, or implausibly
    /// large means the two timestamps were not comparable, in which case both
    /// offsets stay at zero: a wrong shift is worse than no shift.
    ///
    /// - Parameters:
    ///   - systemSummary: Finalized system track summary, or nil when that track was disabled.
    ///   - microphoneSummary: Finalized microphone track summary, or nil when that track was disabled.
    /// - Returns: The system and microphone start offsets in seconds, both zero when unknown.
    private static func startOffsets(systemSummary: TrackSummary?, microphoneSummary: TrackSummary?) -> (system: Double, microphone: Double) {
        guard let systemStart = systemSummary?.firstPresentationSeconds, let microphoneStart = microphoneSummary?.firstPresentationSeconds else {
            return (0, 0)
        }
        let gap = microphoneStart - systemStart
        guard gap.isFinite, abs(gap) <= Self.maximumPlausibleStartGap else {
            FileHandle.standardError.write(Data("audiorec: the two tracks' first timestamps differ by \(String(format: "%.3f", gap)) s, which is not plausible; mixing them without alignment.\n".utf8))
            return (0, 0)
        }
        return gap >= 0 ? (0, gap) : (-gap, 0)
    }

    /// Writes the sidecar recording the tracks' positions on the shared timeline.
    ///
    /// Failures are reported but not fatal; the track files are the primary
    /// output and mixing without a sidecar still works.
    ///
    /// - Parameters:
    ///   - systemSummary: Finalized system track summary.
    ///   - microphoneSummary: Finalized microphone track summary.
    ///   - offsets: Start offsets from startOffsets(systemSummary:microphoneSummary:).
    ///   - directory: Directory holding the track files.
    ///   - baseName: Basename shared with the track files.
    private func writeManifest(systemSummary: TrackSummary?, microphoneSummary: TrackSummary?, offsets: (system: Double, microphone: Double), directory: URL, baseName: String) {
        guard let systemSummary, let microphoneSummary, systemSummary.framesWritten > 0, microphoneSummary.framesWritten > 0 else { return }
        let manifest = TrackManifest(systemURL: systemSummary.url, systemStartOffset: offsets.system, microphoneURL: microphoneSummary.url, microphoneStartOffset: offsets.microphone)
        do {
            try manifest.write(to: directory.appendingPathComponent(baseName + TrackManifest.fileSuffix))
        } catch {
            FileHandle.standardError.write(Data("audiorec: could not write the track manifest: \(error.localizedDescription)\n".utf8))
        }
    }

    /// Ensures microphone authorization, prompting once when undetermined.
    ///
    /// - Throws: RecordingError.microphoneNotAuthorized when access is denied or restricted.
    private func ensureMicrophoneAuthorization() async throws {
        switch PermissionChecker.microphoneAuthorizationStatus() {
        case .authorized:
            return
        case .notDetermined:
            guard await PermissionChecker.requestMicrophoneAuthorization() else { throw RecordingError.microphoneNotAuthorized }
        default:
            throw RecordingError.microphoneNotAuthorized
        }
    }

    /// Prints where a finalized track landed, or why nothing usable came of it.
    ///
    /// An empty track has two causes that look identical in the frame count but
    /// not on disk: no buffer ever arrived, in which case the writer never
    /// opened a file, or the very first write failed, which leaves an empty
    /// file behind. Saying "no file was written" in the second case contradicts
    /// the failure already reported on stderr, so the file is checked.
    ///
    /// - Parameters:
    ///   - summary: The finalized track summary, or nil when the track was disabled.
    ///   - label: Track label used in output, "system" or "mic".
    private func report(summary: TrackSummary?, label: String) {
        guard let summary else { return }
        if let failure = summary.failure {
            FileHandle.standardError.write(Data("audiorec: \(label) track had a write failure: \(failure.localizedDescription)\n".utf8))
        }
        if summary.framesWritten > 0 {
            print("Wrote \(label) track: \(summary.url.path) (\(String(format: "%.1f", summary.duration)) s)")
        } else if FileManager.default.fileExists(atPath: summary.url.path) {
            print("No audio was written to the \(label) track; \(summary.url.path) is empty.")
        } else {
            print("No audio arrived for the \(label) track; no file was written.")
        }
    }

    /// Runs the post-capture mixdown and prints the result, skipping when a track is empty.
    ///
    /// Mixdown failures are reported to stderr but do not fail the command; the
    /// track files already exist and are the primary output.
    ///
    /// - Parameters:
    ///   - systemSummary: Finalized system track summary.
    ///   - microphoneSummary: Finalized microphone track summary.
    ///   - offsets: Start offsets placing the two tracks on a shared timeline.
    ///   - outputDirectory: Directory receiving the mix file.
    ///   - baseName: Basename shared with the track files.
    private func runMixdown(systemSummary: TrackSummary?, microphoneSummary: TrackSummary?, offsets: (system: Double, microphone: Double), outputDirectory: URL, baseName: String) {
        guard let systemSummary, let microphoneSummary, systemSummary.framesWritten > 0, microphoneSummary.framesWritten > 0 else {
            FileHandle.standardError.write(Data("audiorec: skipping mixdown because a track is empty.\n".utf8))
            return
        }
        let mixURL = outputDirectory.appendingPathComponent("\(baseName)-mix.m4a")
        do {
            let outcome = try MixdownCoordinator().mix(systemTrackURL: systemSummary.url, microphoneTrackURL: microphoneSummary.url, outputURL: mixURL, systemGain: systemGain, microphoneGain: microphoneGain, reduceBleed: reduceBleed, systemStartOffset: offsets.system, microphoneStartOffset: offsets.microphone)
            if let reduction = outcome.bleedReduction, !quiet {
                print(reduction.summary)
            }
            if let warning = outcome.clippingWarning {
                FileHandle.standardError.write(Data((warning + "\n").utf8))
            }
            print("Wrote mix: \(outcome.outputURL.path)")
        } catch {
            FileHandle.standardError.write(Data("audiorec: mixdown failed: \(error)\n".utf8))
        }
    }

    /// Starts the task that prints elapsed time and per-track peak levels to stderr.
    ///
    /// - Parameters:
    ///   - systemMeter: System track meter, or nil when that track is disabled.
    ///   - microphoneMeter: Microphone track meter, or nil when that track is disabled.
    ///   - startDate: Capture start time used for the elapsed display.
    /// - Returns: The running progress task; cancel it to stop the output.
    private static func makeProgressTask(systemMeter: LevelMeter?, microphoneMeter: LevelMeter?, startDate: Date) -> Task<Void, Never> {
        Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                if Task.isCancelled { break }
                var line = "[\(Self.formatElapsed(since: startDate))]"
                if let systemMeter { line += " system \(LevelMeter.describe(peak: systemMeter.readAndResetPeak()))" }
                if let microphoneMeter { line += " mic \(LevelMeter.describe(peak: microphoneMeter.readAndResetPeak()))" }
                FileHandle.standardError.write(Data((line + "\n").utf8))
            }
        }
    }

    /// Formats the elapsed time since a start date as HH:MM:SS.
    ///
    /// - Parameter startDate: The capture start time.
    /// - Returns: The elapsed time string.
    private static func formatElapsed(since startDate: Date) -> String {
        let elapsed = Int(Date().timeIntervalSince(startDate))
        return String(format: "%02d:%02d:%02d", elapsed / 3600, (elapsed % 3600) / 60, elapsed % 60)
    }

    /// Builds the default timestamp-derived basename, such as 20260724-153042.
    ///
    /// - Returns: A basename derived from the current local time.
    private static func timestampName() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: Date())
    }
}
