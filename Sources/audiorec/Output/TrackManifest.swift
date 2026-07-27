// TrackManifest.swift
// Records where each captured track sits on the shared capture timeline so a
// mixdown can align them. The microphone typically starts delivering later than
// system audio, and that head start is only knowable at capture time, so the
// record command writes it to a JSON sidecar that the standalone mix subcommand
// reads back.

import Foundation

/// One track's entry in the sidecar.
struct TrackManifestEntry: Codable {

    /// File name of the track, relative to the directory holding the sidecar.
    let file: String

    /// Seconds of silence that precede this track's first frame on the shared timeline.
    let startOffsetSeconds: Double
}

/// Start offsets for a recorded pair of tracks, persisted beside them.
struct TrackManifest: Codable {

    /// Sidecar schema version, so a future format change can be detected rather than misread.
    let version: Int

    /// The system audio track's entry.
    let system: TrackManifestEntry

    /// The microphone track's entry.
    let microphone: TrackManifestEntry

    /// Current schema version written by this build.
    static let currentVersion = 1

    /// Suffix appended to the shared basename to form the sidecar file name.
    static let fileSuffix = "-tracks.json"

    /// Creates a manifest for a pair of tracks at the current schema version.
    ///
    /// - Parameters:
    ///   - systemURL: Location of the system audio track.
    ///   - systemStartOffset: The system track's offset on the shared timeline, in seconds.
    ///   - microphoneURL: Location of the microphone track.
    ///   - microphoneStartOffset: The microphone track's offset on the shared timeline, in seconds.
    init(systemURL: URL, systemStartOffset: Double, microphoneURL: URL, microphoneStartOffset: Double) {
        version = Self.currentVersion
        system = TrackManifestEntry(file: systemURL.lastPathComponent, startOffsetSeconds: systemStartOffset)
        microphone = TrackManifestEntry(file: microphoneURL.lastPathComponent, startOffsetSeconds: microphoneStartOffset)
    }

    /// Writes the manifest as pretty-printed JSON.
    ///
    /// - Parameter url: Destination sidecar file; any existing file is overwritten.
    /// - Throws: An encoding or file system error.
    func write(to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: url, options: .atomic)
    }

    /// Derives the sidecar location that accompanies a system track file.
    ///
    /// A trailing "-system" is dropped from the basename so the sidecar shares
    /// the recording's basename, matching how the record command names it.
    ///
    /// - Parameter systemTrackURL: Location of the system audio track.
    /// - Returns: The sidecar location, whether or not a file exists there.
    static func url(forSystemTrack systemTrackURL: URL) -> URL {
        var baseName = systemTrackURL.deletingPathExtension().lastPathComponent
        if baseName.hasSuffix("-system") {
            baseName = String(baseName.dropLast("-system".count))
        }
        return systemTrackURL.deletingLastPathComponent().appendingPathComponent(baseName + fileSuffix)
    }

    /// Reads the sidecar that accompanies a system track, if there is a usable one.
    ///
    /// A missing, unreadable, malformed, or future-versioned sidecar is a normal
    /// outcome rather than an error: recordings made before sidecars existed
    /// must keep mixing. The caller falls back to zero offsets.
    ///
    /// - Parameter systemTrackURL: Location of the system audio track.
    /// - Returns: The manifest, or nil when none could be read.
    static func read(forSystemTrack systemTrackURL: URL) -> TrackManifest? {
        guard let data = try? Data(contentsOf: url(forSystemTrack: systemTrackURL)) else { return nil }
        guard let manifest = try? JSONDecoder().decode(TrackManifest.self, from: data) else { return nil }
        guard manifest.version == currentVersion else { return nil }
        guard manifest.system.startOffsetSeconds.isFinite, manifest.microphone.startOffsetSeconds.isFinite else { return nil }
        guard manifest.system.startOffsetSeconds >= 0, manifest.microphone.startOffsetSeconds >= 0 else { return nil }
        return manifest
    }
}
