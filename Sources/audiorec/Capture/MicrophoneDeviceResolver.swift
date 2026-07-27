// MicrophoneDeviceResolver.swift
// Enumerates microphone input devices through AVCaptureDevice.DiscoverySession
// and validates user-supplied device unique IDs. ScreenCaptureKit's
// microphoneCaptureDeviceID property takes the AVCaptureDevice uniqueID
// directly, so resolution here is enumeration plus validation.

import AVFoundation

/// Errors raised while resolving a microphone device.
enum MicrophoneDeviceError: Error, CustomStringConvertible {

    /// No input device matches the requested unique ID; contains the requested ID and the available IDs.
    case deviceNotFound(String, [String])

    /// Human-readable description of the failure.
    var description: String {
        switch self {
        case .deviceNotFound(let requested, let available):
            return "no microphone with uid \"\(requested)\"; available uids: \(available.joined(separator: ", "))"
        }
    }
}

/// Enumerates and validates microphone input devices.
struct MicrophoneDeviceResolver {

    /// Lists the microphone input devices currently attached to the system.
    ///
    /// The `.microphone` device type covers built-in and external audio inputs
    /// alike on macOS 14 and later, so no other type needs listing here.
    ///
    /// - Returns: Built-in and external microphones, possibly empty.
    static func availableMicrophones() -> [AVCaptureDevice] {
        let session = AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone], mediaType: .audio, position: .unspecified)
        return session.devices
    }

    /// Validates an optional user-supplied microphone unique ID.
    ///
    /// - Parameter uniqueID: The requested device uid, or nil for the system default input.
    /// - Returns: The validated uid, or nil when the system default should be used.
    /// - Throws: MicrophoneDeviceError.deviceNotFound when no attached device matches.
    static func resolveDeviceUID(_ uniqueID: String?) throws -> String? {
        guard let uniqueID else { return nil }
        let devices = availableMicrophones()
        guard devices.contains(where: { $0.uniqueID == uniqueID }) else {
            throw MicrophoneDeviceError.deviceNotFound(uniqueID, devices.map(\.uniqueID))
        }
        return uniqueID
    }
}
