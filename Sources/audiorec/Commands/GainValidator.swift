// GainValidator.swift
// Validates the mixdown gain options shared by the record and mix subcommands.
// Both accept --mic-gain and --system-gain with identical rules, so the checks
// live here rather than being duplicated in two validate() methods where they
// could drift apart.

import ArgumentParser

/// Range checks for the linear mixdown gains.
enum GainValidator {

    /// Rejects gains outside the range the mixdown gain stage can actually apply.
    ///
    /// The upper bound is the +24 dB ceiling of the EQ node used for gain.
    /// Values above it are reported instead of silently reduced, because a
    /// clamped gain looks like the option had no effect.
    ///
    /// - Parameters:
    ///   - systemGain: Linear gain requested for the system track.
    ///   - microphoneGain: Linear gain requested for the microphone track.
    /// - Throws: ValidationError describing the first problem found.
    static func validate(systemGain: Float, microphoneGain: Float) throws {
        if microphoneGain <= 0 || systemGain <= 0 {
            throw ValidationError("Gains must be greater than zero.")
        }
        if microphoneGain > MixdownProcessor.maximumLinearGain || systemGain > MixdownProcessor.maximumLinearGain {
            throw ValidationError("Gains cannot exceed \(MixdownProcessor.maximumLinearGain) (+\(Int(MixdownProcessor.maximumGainDecibels)) dB), the mixdown gain stage's ceiling.")
        }
    }
}
