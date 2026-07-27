// SignalHandler.swift
// Installs DispatchSource-based handlers for termination signals so the
// recorder can finalize its output files before exiting. The default signal
// disposition is replaced with SIG_IGN and the real work happens on a dispatch
// queue, keeping all non-async-signal-safe work out of signal context.

import Dispatch
import Foundation

/// Routes POSIX termination signals onto a dispatch queue callback.
///
/// The handler must stay alive for as long as the signals should be observed;
/// dropping the last reference cancels the underlying sources.
final class SignalHandler {

    /// The signal numbers being observed, kept so their disposition can be restored.
    private let signals: [Int32]

    /// The live dispatch sources, retained so they keep firing.
    private let sources: [DispatchSourceSignal]

    /// Installs handlers for the given signals.
    ///
    /// - Parameters:
    ///   - signals: POSIX signal numbers to observe, such as SIGINT and SIGTERM.
    ///   - callback: Invoked on an internal queue with the signal number that fired.
    init(signals: [Int32], callback: @escaping @Sendable (Int32) -> Void) {
        let queue = DispatchQueue(label: "com.jftuga.audiorec.signals")
        var installed: [DispatchSourceSignal] = []
        for signalNumber in signals {
            signal(signalNumber, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: queue)
            source.setEventHandler { callback(signalNumber) }
            source.resume()
            installed.append(source)
        }
        self.signals = signals
        sources = installed
    }

    /// Stops observing all signals and restores their default disposition.
    ///
    /// Restoring SIG_DFL matters as much as cancelling the sources: leaving the
    /// disposition at SIG_IGN would make the process unkillable by Ctrl-C for
    /// the rest of its life, so a long post-capture step could not be aborted.
    func cancel() {
        for source in sources {
            source.cancel()
        }
        for signalNumber in signals {
            signal(signalNumber, SIG_DFL)
        }
    }
}
