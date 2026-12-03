import Foundation
import IOBluetooth
import IOBluetoothUI
import BTScreenCore

/// Wraps Apple's native `IOBluetoothUI` pairing & device selector sheets.
/// Presenting these system panels bypasses macOS System Settings' default filtering
/// of iPhones and triggers the official 6-digit PIN Bluetooth pairing handshake.
@MainActor
public enum BluetoothPairingPanel {

    /// Presents Apple's native `IOBluetoothPairingController` modal window.
    /// Returns the newly paired device if the user completed pairing, or `nil` if canceled.
    public static func runPairingModal() -> BluetoothDeviceInfo? {
        let controller = IOBluetoothPairingController()

        controller.setTitle("配对 iPhone 到 btScreen")
        controller.setDescriptionText(
            "请保持您的 iPhone 停留在「设置 → 蓝牙」页面。在下方列表中选中 iPhone 并完成配对码确认后，btScreen 将自动建立蓝牙键鼠通道。"
        )
        controller.setPrompt("配对并连接")

        let status = controller.runModal()
        guard status == Int32(kIOBluetoothUISuccess),
              let results = controller.getResults() as? [IOBluetoothDevice],
              let device = results.first else {
            return nil
        }

        return makeDeviceInfo(from: device)
    }

    /// Presents Apple's native `IOBluetoothDeviceSelectorController` modal window
    /// (useful for choosing an already-paired or nearby iPhone without re-running PIN pairing).
    public static func runDeviceSelectorModal() -> BluetoothDeviceInfo? {
        guard let selector = IOBluetoothDeviceSelectorController.deviceSelector() else {
            return nil
        }

        selector.setTitle("选择要连接的 iPhone")
        selector.setDescriptionText(
            "选择您的 iPhone（请确保 iPhone 停留在「设置 → 蓝牙」页面），btScreen 将尝试直接打开蓝牙 HID 通道。"
        )
        selector.setPrompt("连接")

        let status = selector.runModal()
        guard status == Int32(kIOBluetoothUISuccess),
              let results = selector.getResults() as? [IOBluetoothDevice],
              let device = results.first else {
            return nil
        }

        return makeDeviceInfo(from: device)
    }

    private static func makeDeviceInfo(from device: IOBluetoothDevice) -> BluetoothDeviceInfo {
        let rawAddr = device.addressString ?? "00-00-00-00-00-00"
        let normalized = rawAddr
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ":", with: "-")
            .uppercased()
        let name: String
        if let n = device.name?.trimmingCharacters(in: .whitespacesAndNewlines), !n.isEmpty {
            name = n
        } else if let n = device.nameOrAddress?.trimmingCharacters(in: .whitespacesAndNewlines), !n.isEmpty {
            name = n
        } else {
            name = normalized
        }
        let majorDeviceClass = (device.classOfDevice >> 8) & 0x1F
        let lower = name.lowercased()
        let isLikelyIOS = (majorDeviceClass == 0x02)
            || lower.contains("iphone")
            || lower.contains("ipad")
            || lower.contains("ios")
            || lower.contains("ipod")

        return BluetoothDeviceInfo(
            id: normalized,
            name: name,
            address: normalized,
            isConnected: device.isConnected(),
            isLikelyIOS: isLikelyIOS
        )
    }
}
