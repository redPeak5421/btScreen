import Foundation

/// Bluetooth HID Profile 1.1 (HIDP) Control Channel (L2CAP PSM `0x0011`) transaction handler.
///
/// Responds to host control transactions (`GET_REPORT`, `SET_REPORT`, `GET_PROTOCOL`,
/// `SET_PROTOCOL`, `HID_CONTROL`) so iOS / iPadOS / macOS Bluetooth hosts complete
/// enumeration, CapsLock LED sync, and protocol negotiation cleanly.
public final class HIDPProtocolHandler {
    // MARK: - HIDP Transaction Type Constants (Upper Nibble)

    private enum TransactionType {
        static let hidControl: UInt8  = 0x10
        static let getReport: UInt8   = 0x40
        static let setReport: UInt8   = 0x50
        static let getProtocol: UInt8 = 0x60
        static let setProtocol: UInt8 = 0x70
    }

    // MARK: - HIDP Handshake Result Constants

    private enum Handshake {
        static let successful: UInt8          = 0x00
        static let errInvalidReportID: UInt8  = 0x02
        static let errUnsupported: UInt8      = 0x03
        static let errInvalidParameter: UInt8 = 0x04
    }

    // MARK: - HIDP Report Type Constants (Lower 2 Bits)

    private enum ReportType {
        static let input: UInt8   = 0x01
        static let output: UInt8  = 0x02
        static let feature: UInt8 = 0x03
    }

    // MARK: - HIDP DATA Header Constants

    private enum DataHeader {
        static let other: UInt8  = 0xA0
        static let input: UInt8  = 0xA1
        static let output: UInt8 = 0xA2
    }

    // MARK: - HID_CONTROL Parameter Constants

    private enum ControlOperation {
        static let nop: UInt8                = 0x00
        static let hardReset: UInt8          = 0x01
        static let softReset: UInt8          = 0x02
        static let suspend: UInt8            = 0x03
        static let exitSuspend: UInt8        = 0x04
        static let virtualCableUnplug: UInt8 = 0x05
    }

    /// Active HID protocol mode: `0x00` = Boot Protocol, `0x01` = Report Protocol (default).
    public private(set) var currentProtocol: UInt8 = 0x01

    /// Most recently received Keyboard Output LED bitmask from host `SET_REPORT` (e.g., CapsLock).
    public private(set) var lastLEDState: UInt8 = 0x00

    /// Tracks whether the host has placed the HID device in `SUSPEND` state.
    public private(set) var isSuspended: Bool = false

    public init() {}

    /// Handles a single incoming Bluetooth HIDP Control Channel packet and returns the
    /// response packet bytes to transmit back on PSM `0x0011`, or `nil` when the spec
    /// specifies no response (e.g. `HID_CONTROL`).
    public func handleControlPacket(
        _ bytes: [UInt8],
        currentKeyboard: KeyboardReport,
        currentPointer: PointerReport,
        currentConsumer: ConsumerReport
    ) -> [UInt8]? {
        guard let header = bytes.first else {
            return nil
        }

        let transaction = header & 0xF0
        let param = header & 0x0F

        switch transaction {
        case TransactionType.hidControl:
            return handleHIDControl(operation: param)

        case TransactionType.getReport:
            return handleGetReport(
                header: header,
                bytes: bytes,
                currentKeyboard: currentKeyboard,
                currentPointer: currentPointer,
                currentConsumer: currentConsumer
            )

        case TransactionType.setReport:
            return handleSetReport(reportType: param & 0x03, bytes: bytes)

        case TransactionType.getProtocol:
            return [DataHeader.other, currentProtocol]

        case TransactionType.setProtocol:
            guard param == 0x00 || param == 0x01 else {
                return [Handshake.errInvalidParameter]
            }
            currentProtocol = param
            return [Handshake.successful]

        default:
            return [Handshake.errUnsupported]
        }
    }

    // MARK: - Private Transaction Handlers

    private func handleHIDControl(operation: UInt8) -> [UInt8]? {
        switch operation {
        case ControlOperation.nop:
            break
        case ControlOperation.hardReset, ControlOperation.softReset:
            currentProtocol = 0x01
            isSuspended = false
        case ControlOperation.suspend:
            isSuspended = true
        case ControlOperation.exitSuspend:
            isSuspended = false
        case ControlOperation.virtualCableUnplug:
            isSuspended = false
        default:
            break
        }
        // Per Bluetooth HIDP 1.1 Section 7.4.2, HID_CONTROL never sends a HANDSHAKE reply.
        return nil
    }

    private func handleGetReport(
        header: UInt8,
        bytes: [UInt8],
        currentKeyboard: KeyboardReport,
        currentPointer: PointerReport,
        currentConsumer: ConsumerReport
    ) -> [UInt8] {
        let reportType = header & 0x03
        let hasBufferSize = (header & 0x08) != 0

        // In Boot Protocol mode (0x00), GET_REPORT may omit the Report ID byte.
        if bytes.count < 2 {
            if currentProtocol == 0x00 && reportType == ReportType.input {
                return [DataHeader.input] + currentKeyboard.payloadBytes
            }
            return [Handshake.errInvalidReportID]
        }

        let reportID = bytes[1]
        var response: [UInt8]

        switch reportType {
        case ReportType.input:
            switch reportID {
            case HIDReportID.keyboard.rawValue:
                response = [DataHeader.input, reportID] + currentKeyboard.payloadBytes
            case HIDReportID.pointer.rawValue:
                response = [DataHeader.input, reportID] + currentPointer.payloadBytes
            case HIDReportID.consumer.rawValue:
                response = [DataHeader.input, reportID] + currentConsumer.payloadBytes
            default:
                return [Handshake.errInvalidReportID]
            }

        case ReportType.output:
            if reportID == HIDReportID.keyboard.rawValue {
                response = [DataHeader.output, reportID, lastLEDState]
            } else {
                return [Handshake.errInvalidReportID]
            }

        case ReportType.feature:
            return [Handshake.errInvalidReportID]

        default:
            return [Handshake.errInvalidParameter]
        }

        // Respect optional 2-byte little-endian BufferSize field when Size bit (bit 3) is set.
        if hasBufferSize, bytes.count >= 4 {
            let maxPayloadBytes = Int(bytes[2]) | (Int(bytes[3]) << 8)
            let maxTotalBytes = 1 + maxPayloadBytes // 1-byte HIDP DATA header + payload
            if response.count > maxTotalBytes {
                response = Array(response.prefix(maxTotalBytes))
            }
        }

        return response
    }

    private func handleSetReport(reportType: UInt8, bytes: [UInt8]) -> [UInt8] {
        // Capture Keyboard Output LED report (e.g. iOS CapsLock state) silently without logging.
        if reportType == ReportType.output, bytes.count >= 3, bytes[1] == HIDReportID.keyboard.rawValue {
            lastLEDState = bytes[2]
        } else if reportType == ReportType.output, currentProtocol == 0x00, bytes.count >= 2 {
            lastLEDState = bytes[1]
        }
        return [Handshake.successful]
    }
}
