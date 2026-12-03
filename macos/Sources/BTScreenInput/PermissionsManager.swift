import Foundation
import AppKit
import ApplicationServices
import CoreGraphics
import CoreBluetooth
import IOKit.hid
import BTScreenCore

/// Queries macOS TCC privacy permissions required by `btScreen` (Accessibility,
/// Input Monitoring, and Bluetooth) and triggers system prompts or opens the
/// corresponding System Settings panes.
public final class PermissionsManager {

    private static let accessibilitySettingsURL =
        "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
    private static let inputMonitoringSettingsURL =
        "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent"
    private static let bluetoothSettingsURL =
        "x-apple.systempreferences:com.apple.preference.security?Privacy_Bluetooth"
    private static let bluetoothPairingPaneURL =
        "x-apple.systempreferences:com.apple.BluetoothSettings"

    public init() {}

    /// Captures a point-in-time snapshot of Accessibility, Input Monitoring,
    /// and Bluetooth authorization states.
    public func currentSnapshot() -> SystemPermissionsSnapshot {
        let accessibility: PermissionStatus = AXIsProcessTrusted() ? .granted : .denied
        let inputMonitoring: PermissionStatus = CGPreflightListenEventAccess() ? .granted : .denied
        let bluetooth: PermissionStatus = Self.bluetoothAuthorizationStatus()

        return SystemPermissionsSnapshot(
            bluetooth: bluetooth,
            accessibility: accessibility,
            inputMonitoring: inputMonitoring
        )
    }

    /// Prompts macOS to present the Accessibility trust dialog for this app.
    public func requestAccessibilityPrompt() {
        let options = [
            kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true
        ] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    /// Prompts macOS to request Input Monitoring (Listen Event) access.
    /// Calls both `IOHIDRequestAccess` and `CGRequestListenEventAccess`, and opens
    /// System Settings automatically if macOS suppresses the popup for an ad-hoc app.
    public func requestInputMonitoringPrompt() {
        _ = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
        let granted = CGRequestListenEventAccess()
        if !granted {
            openInputMonitoringSettings()
        }
    }

    /// Reveals the running `.app` bundle in Finder so the user can drag it directly into
    /// System Settings -> Privacy & Security -> Accessibility / Input Monitoring if needed.
    public func revealAppInFinder() {
        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
    }

    /// Opens System Settings directly to Privacy & Security -> Accessibility.
    public func openAccessibilitySettings() {
        openSystemSettings(urlString: Self.accessibilitySettingsURL)
    }

    /// Opens System Settings directly to Privacy & Security -> Input Monitoring.
    public func openInputMonitoringSettings() {
        openSystemSettings(urlString: Self.inputMonitoringSettingsURL)
    }

    /// Opens System Settings directly to Privacy & Security -> Bluetooth.
    public func openBluetoothSettings() {
        openSystemSettings(urlString: Self.bluetoothSettingsURL)
    }

    /// Opens System Settings directly to the Bluetooth pairing pane (puts macOS into Discoverable mode).
    public func openBluetoothPairingSettings() {
        openSystemSettings(urlString: Self.bluetoothPairingPaneURL)
    }

    // MARK: - Helpers

    private static func bluetoothAuthorizationStatus() -> PermissionStatus {
        switch CBManager.authorization {
        case .allowedAlways:
            return .granted
        case .denied, .restricted:
            return .denied
        case .notDetermined:
            return .undetermined
        @unknown default:
            return .undetermined
        }
    }

    private func openSystemSettings(urlString: String) {
        guard let url = URL(string: urlString) else { return }
        NSWorkspace.shared.open(url)
    }
}
