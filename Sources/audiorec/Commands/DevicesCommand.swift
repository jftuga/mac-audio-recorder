// DevicesCommand.swift
// The devices subcommand: lists microphone input devices with their unique IDs
// and the running applications that are valid system-audio capture targets.
// Application enumeration goes through ScreenCaptureKit and therefore requires
// Screen Recording permission; microphone enumeration does not.

import ArgumentParser
import AVFoundation
import Foundation
import ScreenCaptureKit

/// One microphone entry in the machine-readable listing.
struct MicrophoneListing: Codable {

    /// Human-readable device name.
    let name: String

    /// Unique ID accepted by the record command's --mic-device flag.
    let uid: String

    /// True when this device is the current system default input.
    let isDefault: Bool
}

/// One application entry in the machine-readable listing.
struct ApplicationListing: Codable {

    /// Human-readable application name.
    let name: String

    /// Bundle identifier accepted by the record command's --target-bundle-id flag.
    let bundleIdentifier: String

    /// Process identifier of the running application.
    let processID: Int32
}

/// Root object of the machine-readable listing.
struct DeviceListing: Codable {

    /// Available microphone input devices.
    let microphones: [MicrophoneListing]

    /// Running applications that are valid capture targets.
    let applications: [ApplicationListing]
}

/// Lists microphones and valid system-audio capture targets.
struct DevicesCommand: AsyncParsableCommand {

    /// Subcommand name and abstract shown in help output.
    static let configuration = CommandConfiguration(commandName: "devices", abstract: "List microphone devices and valid system-audio capture targets.")

    /// Emits the listing as JSON instead of human-readable text.
    @Flag(help: "Emit the listing as JSON.")
    var json = false

    /// Gathers both listings and prints them in the requested format.
    ///
    /// - Throws: ExitCode(1) when application enumeration fails, typically for missing Screen Recording permission.
    func run() async throws {
        let defaultUID = AVCaptureDevice.default(for: .audio)?.uniqueID
        let microphones = MicrophoneDeviceResolver.availableMicrophones().map { MicrophoneListing(name: $0.localizedName, uid: $0.uniqueID, isDefault: $0.uniqueID == defaultUID) }.sorted { $0.name.lowercased() < $1.name.lowercased() }
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.current
        } catch {
            FileHandle.standardError.write(Data("audiorec: cannot enumerate applications (\(error.localizedDescription)); Screen Recording permission is required, run \"audiorec permissions\".\n".utf8))
            throw ExitCode(1)
        }
        let applications = content.applications.filter { !$0.bundleIdentifier.isEmpty }.map { ApplicationListing(name: $0.applicationName, bundleIdentifier: $0.bundleIdentifier, processID: $0.processID) }.sorted { $0.bundleIdentifier.lowercased() < $1.bundleIdentifier.lowercased() }
        let listing = DeviceListing(microphones: microphones, applications: applications)
        if json {
            try printJSON(listing)
        } else {
            printText(listing)
        }
    }

    /// Prints the listing as pretty-printed JSON on stdout.
    ///
    /// - Parameter listing: The gathered device and application listing.
    /// - Throws: An encoding error, which should not occur for these value types.
    private func printJSON(_ listing: DeviceListing) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(listing)
        print(String(decoding: data, as: UTF8.self))
    }

    /// Prints the listing as human-readable text on stdout.
    ///
    /// - Parameter listing: The gathered device and application listing.
    private func printText(_ listing: DeviceListing) {
        print("Microphones:")
        for microphone in listing.microphones {
            let marker = microphone.isDefault ? " [default]" : ""
            print("  \(microphone.name)\(marker)")
            print("    uid: \(microphone.uid)")
        }
        print("Applications:")
        for application in listing.applications {
            print("  \(application.name.isEmpty ? "(unnamed)" : application.name) (\(application.bundleIdentifier)) pid \(application.processID)")
        }
    }
}
