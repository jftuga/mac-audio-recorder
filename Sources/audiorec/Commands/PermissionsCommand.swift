// PermissionsCommand.swift
// The permissions subcommand: reports the TCC authorization state for Screen
// Recording and Microphone, triggering the one-time consent prompts when they
// have not been decided yet. It exists so interactive setup is separable from
// unattended recording runs.

import ArgumentParser
import Foundation

/// Reports and requests Screen Recording and Microphone authorization.
struct PermissionsCommand: AsyncParsableCommand {

    /// Subcommand name and abstract shown in help output.
    static let configuration = CommandConfiguration(commandName: "permissions", abstract: "Report and request Screen Recording and Microphone permissions.")

    /// Checks both permissions, prompting where possible, and exits non-zero if either is missing.
    ///
    /// - Throws: ExitCode(1) when either permission is not granted after the requests.
    func run() async throws {
        var screenGranted = PermissionChecker.screenRecordingAuthorized()
        if !screenGranted {
            screenGranted = PermissionChecker.requestScreenRecordingAuthorization()
        }
        var microphoneGranted = PermissionChecker.microphoneAuthorizationStatus() == .authorized
        if !microphoneGranted && PermissionChecker.microphoneAuthorizationStatus() == .notDetermined {
            microphoneGranted = await PermissionChecker.requestMicrophoneAuthorization()
        }
        print("Screen Recording: \(screenGranted ? "granted" : "denied")")
        print("Microphone: \(microphoneGranted ? "granted" : "denied")")
        if !screenGranted || !microphoneGranted {
            FileHandle.standardError.write(Data("Grant the missing permissions in System Settings under Privacy & Security, then rerun. Prompts only appear in a local GUI session, never over SSH.\n".utf8))
            throw ExitCode(1)
        }
    }
}
