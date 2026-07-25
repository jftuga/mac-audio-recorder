// LevelMeter.swift
// Tracks the running peak sample level of one audio track between progress
// reports. Updated from the ScreenCaptureKit sample-handler queue and read from
// the progress-printing task, so all state lives behind a Mutex.

import Foundation
import Synchronization

/// Thread-safe running peak level for a single audio track.
///
/// Concurrency: `update(peak:)` is called from the SCStream sample-handler
/// dispatch queue while `readAndResetPeak()` is called from an async task on a
/// different thread. The single `Mutex` protecting the peak value is the entire
/// synchronization story; the class holds no other mutable state, which is why
/// it is safely `Sendable` without `@unchecked`.
final class LevelMeter: Sendable {

    /// The largest absolute sample value observed since the last read, linear scale.
    private let peak = Mutex<Float>(0)

    /// Creates a meter with a silent initial peak.
    init() {}

    /// Records a new candidate peak, keeping the maximum since the last read.
    ///
    /// - Parameter newPeak: Largest absolute sample value of one buffer, linear scale.
    func update(peak newPeak: Float) {
        peak.withLock { $0 = max($0, newPeak) }
    }

    /// Returns the peak observed since the previous call and resets it to silence.
    ///
    /// - Returns: The peak linear sample value, 0 when nothing was recorded.
    func readAndResetPeak() -> Float {
        peak.withLock { current in
            let value = current
            current = 0
            return value
        }
    }

    /// Formats a linear peak value as a decibels-full-scale string for display.
    ///
    /// - Parameter peak: Linear peak sample value.
    /// - Returns: A string such as "-12.4 dBFS", or "-inf dBFS" for silence.
    static func describe(peak: Float) -> String {
        guard peak > 0 else { return "-inf dBFS" }
        return String(format: "%.1f dBFS", 20 * log10(peak))
    }
}
