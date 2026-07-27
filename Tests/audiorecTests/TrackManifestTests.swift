// TrackManifestTests.swift
// Covers the sidecar that carries track alignment from the record subcommand to
// the mix subcommand: where it is looked for, that it survives a round trip,
// and that anything unusable degrades to "no manifest" rather than an error.

import Foundation
import Testing

@testable import audiorec

@Suite("TrackManifest")
struct TrackManifestTests {

    @Test("the sidecar location drops the -system suffix from the track name")
    func sidecarLocationSharesTheRecordingBasename() {
        let systemTrack = URL(fileURLWithPath: "/tmp/20260726-101500-system.caf")
        #expect(TrackManifest.url(forSystemTrack: systemTrack).lastPathComponent == "20260726-101500-tracks.json")
    }

    @Test("a track name without the -system suffix keeps its whole basename")
    func sidecarLocationWithoutSuffix() {
        let systemTrack = URL(fileURLWithPath: "/tmp/call.caf")
        #expect(TrackManifest.url(forSystemTrack: systemTrack).lastPathComponent == "call-tracks.json")
    }

    @Test("offsets survive a write and read round trip")
    func roundTrip() throws {
        let scratch = try ScratchDirectory()
        let systemURL = scratch.file("call-system.caf")
        let microphoneURL = scratch.file("call-mic.caf")
        let manifest = TrackManifest(systemURL: systemURL, systemStartOffset: 0, microphoneURL: microphoneURL, microphoneStartOffset: 0.213)
        try manifest.write(to: TrackManifest.url(forSystemTrack: systemURL))
        let read = try #require(TrackManifest.read(forSystemTrack: systemURL))
        #expect(read.system.file == "call-system.caf")
        #expect(read.microphone.file == "call-mic.caf")
        #expect(read.system.startOffsetSeconds == 0)
        #expect(abs(read.microphone.startOffsetSeconds - 0.213) < 1e-9)
    }

    @Test("a missing sidecar reads as no manifest")
    func missingSidecar() throws {
        let scratch = try ScratchDirectory()
        #expect(TrackManifest.read(forSystemTrack: scratch.file("call-system.caf")) == nil)
    }

    @Test("a malformed sidecar reads as no manifest rather than failing")
    func malformedSidecar() throws {
        let scratch = try ScratchDirectory()
        let systemURL = scratch.file("call-system.caf")
        try Data("not json".utf8).write(to: TrackManifest.url(forSystemTrack: systemURL))
        #expect(TrackManifest.read(forSystemTrack: systemURL) == nil)
    }

    @Test("a sidecar from a future schema version is ignored")
    func futureVersionSidecar() throws {
        let scratch = try ScratchDirectory()
        let systemURL = scratch.file("call-system.caf")
        let json = """
        {"version":99,"system":{"file":"call-system.caf","startOffsetSeconds":0},"microphone":{"file":"call-mic.caf","startOffsetSeconds":0.5}}
        """
        try Data(json.utf8).write(to: TrackManifest.url(forSystemTrack: systemURL))
        #expect(TrackManifest.read(forSystemTrack: systemURL) == nil)
    }
}
