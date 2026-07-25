// RecordCommand.swift
// The record subcommand: validates flags, checks permissions, builds the
// capture pipeline, and runs until a signal, the optional duration, or a
// stream error stops it. Tracks are always written separately; the optional
// mixdown runs as a discrete step after the track files are finalized.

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

    /// Human-readable description of the failure.
    var description: String {
        switch self {
        case .screenRecordingNotAuthorized:
            return "Screen Recording permission is not granted; run \"audiorec permissions\" once from a local session"
        case .microphoneNotAuthorized:
            return "Microphone permission is not granted; run \"audiorec permissions\" once from a local session"
        }
    }
}

/// Captures system audio and microphone to separate track files until stopped.
struct RecordCommand: AsyncParsableCommand {

    /// Subcommand name and abstract shown in help output.
    static let configuration = CommandConfiguration(commandName: "record", abstract: "Record system audio and microphone to separate track files.")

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
        if microphoneGain <= 0 || systemGain <= 0 {
            throw ValidationError("Gains must be greater than zero.")
        }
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
        var stopReason = RecordingStopReason.durationElapsed
        for await reason in stopStream {
            stopReason = reason
            break
        }
        progressTask?.cancel()
        durationTask?.cancel()
        signalHandler.cancel()
        await session.stop()
        let systemSummary = systemWriter?.finalize()
        let microphoneSummary = microphoneWriter?.finalize()
        report(summary: systemSummary, label: "system")
        report(summary: microphoneSummary, label: "mic")
        if mix {
            runMixdown(systemSummary: systemSummary, microphoneSummary: microphoneSummary, outputDirectory: outputDirectory, baseName: baseName)
        }
        if case .streamError(let error) = stopReason {
            FileHandle.standardError.write(Data("audiorec: stream stopped unexpectedly: \(error.localizedDescription)\n".utf8))
            throw ExitCode(1)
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

    /// Prints where a finalized track landed, or that no audio arrived for it.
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
    ///   - outputDirectory: Directory receiving the mix file.
    ///   - baseName: Basename shared with the track files.
    private func runMixdown(systemSummary: TrackSummary?, microphoneSummary: TrackSummary?, outputDirectory: URL, baseName: String) {
        guard let systemSummary, let microphoneSummary, systemSummary.framesWritten > 0, microphoneSummary.framesWritten > 0 else {
            FileHandle.standardError.write(Data("audiorec: skipping mixdown because a track is empty.\n".utf8))
            return
        }
        let mixURL = outputDirectory.appendingPathComponent("\(baseName)-mix.m4a")
        do {
            let outcome = try MixdownCoordinator().mix(systemTrackURL: systemSummary.url, microphoneTrackURL: microphoneSummary.url, outputURL: mixURL, systemGain: systemGain, microphoneGain: microphoneGain, reduceBleed: reduceBleed)
            if let reduction = outcome.bleedReduction, !quiet {
                print(reduction.summary)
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
