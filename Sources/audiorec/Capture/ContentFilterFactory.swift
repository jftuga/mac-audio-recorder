// ContentFilterFactory.swift
// Builds the SCContentFilter that every SCStream requires, even for audio-only
// capture. With no target bundle IDs the filter covers the first display so all
// system audio is captured; with targets it is restricted to the matching
// running applications, which scopes the audio to those applications.

import ScreenCaptureKit

/// Errors raised while constructing the content filter.
enum ContentFilterError: Error, CustomStringConvertible {

    /// No display is available to anchor the filter.
    case noDisplayAvailable

    /// One or more requested bundle identifiers are not running; contains the missing IDs.
    case applicationsNotRunning([String])

    /// Human-readable description of the failure.
    var description: String {
        switch self {
        case .noDisplayAvailable:
            return "no display available to build a capture filter"
        case .applicationsNotRunning(let identifiers):
            return "no running application matches: \(identifiers.joined(separator: ", ")); run \"audiorec devices\" to list valid targets"
        }
    }
}

/// Builds SCContentFilter values from shareable content and target bundle IDs.
struct ContentFilterFactory {

    /// Builds a filter over the first display, optionally restricted to specific applications.
    ///
    /// Bundle identifiers are matched case-insensitively against the running
    /// applications reported by ScreenCaptureKit.
    ///
    /// - Parameters:
    ///   - content: The current shareable content snapshot.
    ///   - targetBundleIdentifiers: Bundle IDs to restrict capture to; empty captures everything.
    /// - Returns: A content filter suitable for starting the stream.
    /// - Throws: ContentFilterError when no display exists or a target is not running.
    static func makeFilter(content: SCShareableContent, targetBundleIdentifiers: [String]) throws -> SCContentFilter {
        guard let display = content.displays.first else {
            throw ContentFilterError.noDisplayAvailable
        }
        guard !targetBundleIdentifiers.isEmpty else {
            return SCContentFilter(display: display, excludingWindows: [])
        }
        var matched: [SCRunningApplication] = []
        var missing: [String] = []
        for identifier in targetBundleIdentifiers {
            let wanted = identifier.lowercased()
            let matches = content.applications.filter { $0.bundleIdentifier.lowercased() == wanted }
            if matches.isEmpty {
                missing.append(identifier)
            } else {
                matched.append(contentsOf: matches)
            }
        }
        guard missing.isEmpty else {
            throw ContentFilterError.applicationsNotRunning(missing)
        }
        return SCContentFilter(display: display, including: matched, exceptingWindows: [])
    }
}
