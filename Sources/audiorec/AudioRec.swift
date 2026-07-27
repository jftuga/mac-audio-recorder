// AudioRec.swift
// Entry point for the audiorec executable. Defines the root command with its
// four subcommands. The @main attribute is used instead of top-level code in
// a main.swift because top-level code statically binds to the synchronous
// ParsableCommand.main(), which cannot execute async subcommands.

import ArgumentParser

/// Root command grouping the record, mix, devices, and permissions subcommands.
@main
struct AudioRec: AsyncParsableCommand {

    /// Tool name, abstract, version, and subcommand list shown in help output.
    static let configuration = CommandConfiguration(commandName: "audiorec", abstract: "Record macOS system audio and microphone to separate tracks using ScreenCaptureKit.", version: AppVersion.versionBanner, subcommands: [RecordCommand.self, MixCommand.self, DevicesCommand.self, PermissionsCommand.self])
}
