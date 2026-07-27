// AppVersion.swift
// The single place the tool's version number is written in Swift. The same
// value also appears in Resources/Info.plist as CFBundleShortVersionString;
// "make verify" and the release workflow compare the two, and the workflow
// additionally compares them against the release tag, so the three cannot
// silently drift apart.

/// The tool's released version and where it came from.
enum AppVersion {

    /// Semantic version, the first line of "audiorec --version".
    static let current = "1.1.0"

    /// Home of the source, printed under the version so a stray binary can be traced back.
    static let repositoryURL = "https://github.com/jftuga/mac-audio-recorder"

    /// What "audiorec --version" prints: the version, then the repository URL.
    ///
    /// Anything comparing the version programmatically must read the first line
    /// only; the Makefile and release workflow both do.
    static let versionBanner = "\(current)\n\(repositoryURL)"
}
