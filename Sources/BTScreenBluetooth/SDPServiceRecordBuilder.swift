import Foundation
import IOBluetooth

/// Builds Bluetooth HID 1.1 SDP Service Record dictionaries compatible with
/// `IOBluetoothSDPServiceRecord.publishedServiceRecord(with:)` and iOS / iPadOS hosts.
///
/// All values use Apple's PropertyList-compatible `IOBluetoothSDPDataElement` dictionary
/// encoding (`DataElementType`, `DataElementSize`, `DataElementValue`) and big-endian
/// 2-byte `Data` UUIDs so that `bluetoothd` preserves exact SDP wire types (UInt8, UInt16,
/// Boolean, UUID16, and raw binary Type-4 String for the HID Report Descriptor).
public enum SDPServiceRecordBuilder {

    // MARK: - Standard Bluetooth SDP / HID Constants

    /// Human Interface Device Service Class UUID (0x1124).
    public static let hidServiceClassUUID16: UInt16 = 0x1124
    /// L2CAP Protocol UUID (0x0100).
    public static let l2capProtocolUUID16: UInt16 = 0x0100
    /// HIDP Protocol UUID (0x0011).
    public static let hidpProtocolUUID16: UInt16 = 0x0011
    /// Public Browse Group UUID (0x1002).
    public static let publicBrowseGroupUUID16: UInt16 = 0x1002

    /// HID Control L2CAP PSM (0x0011).
    public static let hidControlPSM: UInt16 = 0x0011
    /// HID Interrupt L2CAP PSM (0x0013).
    public static let hidInterruptPSM: UInt16 = 0x0013

    /// HID Device Subclass: 0xC0 = Combo Keyboard (0x40) + Pointing Device (0x80).
    public static let comboDeviceSubclass: UInt8 = 0xC0

    // MARK: - Public Builder API

    /// Constructs a complete Bluetooth HID 1.1 SDP Service Record dictionary advertising a
    /// composite Keyboard + Relative Pointer + Consumer Control peripheral for iOS.
    ///
    /// - Parameters:
    ///   - serviceName: Human-readable service name shown during SDP discovery.
    ///   - descriptor: Raw USB/Bluetooth HID Report Descriptor bytes (e.g. `HIDDescriptor.compositeData`).
    /// - Returns: A dictionary ready to pass to `IOBluetoothSDPServiceRecord.publishedServiceRecord(with:)`.
    public static func buildCompositeHIDDictionary(
        serviceName: String,
        descriptor: Data
    ) -> [AnyHashable: Any] {
        let trimmedName = serviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName = trimmedName.isEmpty ? "btScreen Keyboard & Trackpad" : trimmedName

        return [
            // 0x0001 - ServiceClassIDList: [UUID16(0x1124) HumanInterfaceDeviceServiceClass]
            "0001 - ServiceClassIDList": [
                uuid16Element(hidServiceClassUUID16)
            ],

            // 0x0004 - ProtocolDescriptorList: L2CAP(PSM 0x0011 Control) + HIDP(0x0011)
            "0004 - ProtocolDescriptorList": [
                [uuid16Element(l2capProtocolUUID16), uint16Element(hidControlPSM)],
                [uuid16Element(hidpProtocolUUID16)]
            ],

            // 0x0005 - BrowseGroupList: [UUID16(0x1002) PublicBrowseGroup]
            "0005 - BrowseGroupList": [
                uuid16Element(publicBrowseGroupUUID16)
            ],

            // 0x0006 - LanguageBaseAttributeIDList: English ("en" 0x656E), UTF-8 (0x006A), Base 0x0100
            "0006 - LanguageBaseAttributeIDList": [
                uint16Element(0x656E),
                uint16Element(0x006A),
                uint16Element(0x0100)
            ],

            // 0x0009 - BluetoothProfileDescriptorList: [[UUID16(0x1124), Version 0x0100]]
            "0009 - BluetoothProfileDescriptorList": [
                [uuid16Element(hidServiceClassUUID16), uint16Element(0x0100)]
            ],

            // 0x000D - AdditionalProtocolDescriptorLists: L2CAP(PSM 0x0013 Interrupt) + HIDP(0x0011)
            "000D - AdditionalProtocolDescriptorLists": [
                [
                    [uuid16Element(l2capProtocolUUID16), uint16Element(hidInterruptPSM)],
                    [uuid16Element(hidpProtocolUUID16)]
                ]
            ],

            // 0x0100..0x0102 - Human-readable Service Identification Strings
            "0100 - ServiceName": resolvedName,
            "0101 - ServiceDescription": "Bluetooth Keyboard & Trackpad for iOS",
            "0102 - ProviderName": "btScreen",

            // 0x0200 - HIDDeviceReleaseNumber (v1.0.0)
            "0200 - HIDDeviceReleaseNumber": uint16Element(0x0100),

            // 0x0201 - HIDParserVersion (USB HID Spec 1.11)
            "0201 - HIDParserVersion": uint16Element(0x0111),

            // 0x0202 - HIDDeviceSubclass (0xC0 = Combo Keyboard + Pointing Device)
            "0202 - HIDDeviceSubclass": uint8Element(comboDeviceSubclass),

            // 0x0203 - HIDCountryCode (0x21 = United States)
            "0203 - HIDCountryCode": uint8Element(0x21),

            // 0x0204 - HIDVirtualCable
            "0204 - HIDVirtualCable": boolElement(true),

            // 0x0205 - HIDReconnectInitiate
            "0205 - HIDReconnectInitiate": boolElement(true),

            // 0x0206 - HIDDescriptorList: [[Report Descriptor Type (0x22), Raw Descriptor Bytes (SDP String Type 4)]]
            "0206 - HIDDescriptorList": [
                [uint8Element(0x22), rawStringElement(descriptor)]
            ],

            // 0x0207 - HIDLANGIDBaseList: [[en-US (0x0409), Attribute Base (0x0100)]]
            "0207 - HIDLANGIDBaseList": [
                [uint16Element(0x0409), uint16Element(0x0100)]
            ],

            // 0x0209 - HIDBatteryPower
            "0209 - HIDBatteryPower": boolElement(true),

            // 0x020A - HIDRemoteWake
            "020A - HIDRemoteWake": boolElement(true),

            // 0x020B - HIDProfileVersion (HID 1.0 / 1.1 compatible)
            "020B - HIDProfileVersion": uint16Element(0x0100),

            // 0x020C - HIDSupervisionTimeout (0x1F40 = 8000 slots = 5.0s, matches Apple HID peripherals)
            "020C - HIDSupervisionTimeout": uint16Element(0x1F40),

            // 0x020D - HIDNormallyConnectable
            "020D - HIDNormallyConnectable": boolElement(true),

            // 0x020E - HIDBootDevice
            "020E - HIDBootDevice": boolElement(true)
        ]
    }

    /// Validates that every entry in the generated dictionary is PropertyList-serializable
    /// and accepted by `IOBluetoothSDPDataElement.withElementValue(_:)`.
    public static func validateDictionary(_ dictionary: [AnyHashable: Any]) -> Bool {
        guard PropertyListSerialization.propertyList(dictionary, isValidFor: .binary) else {
            return false
        }
        for (key, value) in dictionary {
            guard key is String, let object = value as? NSObject else {
                return false
            }
            if IOBluetoothSDPDataElement.withElementValue(object) == nil {
                return false
            }
        }
        return true
    }

    // MARK: - Typed SDP Data Element Builders

    /// Encodes a 16-bit Bluetooth UUID as a 2-byte big-endian `Data` payload.
    /// `IOBluetoothSDPDataElement` infers SDP Type 3 (UUID) with size 2 from 2-byte `Data`,
    /// while remaining 100% PropertyList-serializable for `bluetoothd`.
    private static func uuid16Element(_ uuid16: UInt16) -> Data {
        var bigEndian = uuid16.bigEndian
        return Data(bytes: &bigEndian, count: MemoryLayout<UInt16>.size)
    }

    /// Encodes an exact 8-bit unsigned integer SDP data element (Type 1, Size 1).
    private static func uint8Element(_ value: UInt8) -> [String: Any] {
        [
            "DataElementType": Int(kBluetoothSDPDataElementTypeUnsignedInt),
            "DataElementSize": 1,
            "DataElementValue": NSNumber(value: value)
        ]
    }

    /// Encodes an exact 16-bit unsigned integer SDP data element (Type 1, Size 2).
    private static func uint16Element(_ value: UInt16) -> [String: Any] {
        [
            "DataElementType": Int(kBluetoothSDPDataElementTypeUnsignedInt),
            "DataElementSize": 2,
            "DataElementValue": NSNumber(value: value)
        ]
    }

    /// Encodes an exact SDP boolean data element (Type 5, Size 1).
    private static func boolElement(_ value: Bool) -> [String: Any] {
        [
            "DataElementType": Int(kBluetoothSDPDataElementTypeBoolean),
            "DataElementSize": 1,
            "DataElementValue": NSNumber(value: value)
        ]
    }

    /// Encodes raw binary bytes (such as the HID Report Descriptor) as an SDP Type-4 Text String
    /// element without UTF-8 transcoding, preserving every byte 0x00...0xFF verbatim.
    private static func rawStringElement(_ data: Data) -> [String: Any] {
        [
            "DataElementType": Int(kBluetoothSDPDataElementTypeString),
            "DataElementSize": data.count,
            "DataElementValue": data
        ]
    }
}
