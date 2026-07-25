// PermissionChecker.swift
// Reports and requests the two TCC authorizations this tool depends on:
// Screen Recording (which also gates ScreenCaptureKit system-audio capture)
// and Microphone. Screen Recording consent cannot be granted programmatically;
// the request call only triggers the one-time interactive prompt.

import AVFoundation
import CoreGraphics

/// Queries and requests Screen Recording and Microphone authorization.
struct PermissionChecker {

    /// Reports whether Screen Recording (including system audio capture) is authorized.
    ///
    /// - Returns: True when the current process may capture the screen and system audio.
    static func screenRecordingAuthorized() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    /// Triggers the Screen Recording consent prompt when authorization is undetermined.
    ///
    /// If the user previously denied access this returns false without prompting;
    /// the grant must then be flipped manually in System Settings.
    ///
    /// - Returns: True when authorization is held after the request.
    static func requestScreenRecordingAuthorization() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    /// Reports the current Microphone authorization status.
    ///
    /// - Returns: The AVFoundation authorization status for audio capture.
    static func microphoneAuthorizationStatus() -> AVAuthorizationStatus {
        AVCaptureDevice.authorizationStatus(for: .audio)
    }

    /// Requests Microphone authorization, prompting the user when undetermined.
    ///
    /// - Returns: True when microphone access is authorized after the request.
    static func requestMicrophoneAuthorization() async -> Bool {
        await AVCaptureDevice.requestAccess(for: .audio)
    }
}
