// AppVersion.swift
// The single place the tool's version number is written in Swift. The same
// value also appears in Resources/Info.plist as CFBundleShortVersionString;
// "make verify" and the release workflow compare the two, and the workflow
// additionally compares them against the release tag, so the three cannot
// silently drift apart.

/// The tool's released version and where it came from.
enum AppVersion {

    /// Semantic version, shown as "audiorec v<version>" on the first line of "audiorec --version".
    static let current = "1.1.1"

    /// Home of the source, printed under the version so a stray binary can be traced back.
    static let repositoryURL = "https://github.com/jftuga/mac-audio-recorder"

    /// What "audiorec --version" prints: the tool name and version, then the repository URL.
    ///
    /// Anything comparing the version programmatically must read the first line
    /// only and strip the "audiorec v" prefix; the Makefile and release workflow both do.
    static let versionBanner = "audiorec v\(current)\n\(repositoryURL)"
}
