import Foundation
import IOBluetooth
import Testing
import BTScreenCore
import BTScreenBluetooth
import BTScreenInput

@Suite("BTScreenCore Protocol, KeyCode, Trackpad & HIDP Tests")
struct BTScreenCoreTests {

    // MARK: - 1. HID Descriptor Tests

    @Test("HID composite descriptor item boundaries, collections, and exact bit widths")
    func hidDescriptorStructureAndReportBitSizes() {
        let bytes = HIDDescriptor.compositeBytes
        #expect(!bytes.isEmpty)
        #expect(HIDDescriptor.compositeData == Data(bytes))

        var index = 0
        var openCollections = 0
        var closeCollections = 0
        var depth = 0
        var reportIDsSeen: [UInt8] = []
        var currentReportID: UInt8 = 0
        var reportSize: Int = 0
        var reportCount: Int = 0
        var inputBitsByReportID: [UInt8: Int] = [:]
        var outputBitsByReportID: [UInt8: Int] = [:]

        while index < bytes.count {
            let prefix = bytes[index]
            #expect(prefix != 0xFE, "Long items are not expected in composite descriptor")

            let sizeCode = prefix & 0x03
            let payloadSize: Int = (sizeCode == 3) ? 4 : Int(sizeCode)
            #expect(index + 1 + payloadSize <= bytes.count, "Truncated HID item at offset \(index)")

            let tagAndType = prefix & 0xFC
            let value: UInt32
            switch payloadSize {
            case 0:
                value = 0
            case 1:
                value = UInt32(bytes[index + 1])
            case 2:
                value = UInt32(bytes[index + 1]) | (UInt32(bytes[index + 2]) << 8)
            case 4:
                value = UInt32(bytes[index + 1])
                    | (UInt32(bytes[index + 2]) << 8)
                    | (UInt32(bytes[index + 3]) << 16)
                    | (UInt32(bytes[index + 4]) << 24)
            default:
                Issue.record("Unexpected HID payload size")
                return
            }

            switch tagAndType {
            case 0xA0: // Collection
                openCollections += 1
                depth += 1
            case 0xC0: // End Collection
                closeCollections += 1
                depth -= 1
                #expect(depth >= 0, "End Collection without matching Collection")
            case 0x84: // Report ID
                currentReportID = UInt8(value & 0xFF)
                reportIDsSeen.append(currentReportID)
            case 0x74: // Report Size
                reportSize = Int(value)
            case 0x94: // Report Count
                reportCount = Int(value)
            case 0x80: // Input
                inputBitsByReportID[currentReportID, default: 0] += reportSize * reportCount
            case 0x90: // Output
                outputBitsByReportID[currentReportID, default: 0] += reportSize * reportCount
            default:
                break
            }

            index += 1 + payloadSize
        }

        #expect(index == bytes.count, "Descriptor must terminate cleanly on an item boundary")
        #expect(depth == 0, "All HID Collections must be closed")
        #expect(openCollections == closeCollections, "Collection and End Collection counts must match")
        #expect(openCollections == 4, "Expected 4 collections (Mouse+Pointer, Keyboard, Consumer)")
        #expect(reportIDsSeen == [0x02, 0x01, 0x03], "Expected Mouse (0x02) first, then Keyboard (0x01), then Consumer (0x03)")

        // Verify descriptor bit widths match KeyboardReport (8B), PointerReport (5B), ConsumerReport (2B)
        #expect(inputBitsByReportID[0x01] == KeyboardReport.empty.payloadBytes.count * 8)
        #expect(outputBitsByReportID[0x01] == 8) // 5 LEDs + 3 padding bits
        #expect(inputBitsByReportID[0x02] == PointerReport.empty.payloadBytes.count * 8)
        #expect(inputBitsByReportID[0x03] == ConsumerReport.empty.payloadBytes.count * 8)

        // Verify Boot Mouse 4-byte payload layout [buttons, dx, dy, wheelV]
        let samplePointer = PointerReport(buttons: [.left, .right], dx: -12, dy: 24, wheelV: -3, wheelH: 5)
        #expect(samplePointer.bootPayloadBytes == [0x03, UInt8(bitPattern: Int8(-12)), 24, UInt8(bitPattern: Int8(-3))])
    }

    // MARK: - 2. KeyCodeMap Tests

    @Test("KeyCodeMap covers all ANSI letters and digits")
    func keyCodeMapLettersAndDigits() {
        let letterMacCodes: [UInt16] = [
            0x00, 0x0B, 0x08, 0x02, 0x0E, 0x03, 0x05, 0x04, 0x22, 0x26,
            0x28, 0x25, 0x2E, 0x2D, 0x1F, 0x23, 0x0C, 0x0F, 0x01, 0x11,
            0x20, 0x09, 0x0D, 0x07, 0x10, 0x06
        ]
        for (offset, macCode) in letterMacCodes.enumerated() {
            #expect(KeyCodeMap.hidUsage(forMacKeyCode: macCode) == UInt8(0x04 + offset))
        }

        let digitMacCodes: [UInt16] = [
            0x12, 0x13, 0x14, 0x15, 0x17, 0x16, 0x1A, 0x1C, 0x19, 0x1D
        ]
        for (offset, macCode) in digitMacCodes.enumerated() {
            #expect(KeyCodeMap.hidUsage(forMacKeyCode: macCode) == UInt8(0x1E + offset))
        }
    }

    @Test("KeyCodeMap covers special keys, arrows, modifiers, and display names")
    func keyCodeMapSpecialArrowsModifiersAndDisplayNames() {
        #expect(KeyCodeMap.hidUsage(forMacKeyCode: 0x24) == 0x28) // Return
        #expect(KeyCodeMap.hidUsage(forMacKeyCode: 0x35) == 0x29) // Escape
        #expect(KeyCodeMap.hidUsage(forMacKeyCode: 0x33) == 0x2A) // Backspace
        #expect(KeyCodeMap.hidUsage(forMacKeyCode: 0x30) == 0x2B) // Tab
        #expect(KeyCodeMap.hidUsage(forMacKeyCode: 0x31) == 0x2C) // Space
        #expect(KeyCodeMap.hidUsage(forMacKeyCode: 0x75) == 0x4C) // ForwardDelete
        #expect(KeyCodeMap.hidUsage(forMacKeyCode: 0x39) == 0x39) // CapsLock

        #expect(KeyCodeMap.hidUsage(forMacKeyCode: 0x7C) == 0x4F) // Right
        #expect(KeyCodeMap.hidUsage(forMacKeyCode: 0x7B) == 0x50) // Left
        #expect(KeyCodeMap.hidUsage(forMacKeyCode: 0x7D) == 0x51) // Down
        #expect(KeyCodeMap.hidUsage(forMacKeyCode: 0x7E) == 0x52) // Up

        #expect(KeyCodeMap.hidUsage(forMacKeyCode: 0x7A) == 0x3A) // F1
        #expect(KeyCodeMap.hidUsage(forMacKeyCode: 0x6F) == 0x45) // F12

        #expect(KeyCodeMap.hidUsage(forMacKeyCode: 0x3B) == 0xE0) // Left Control
        #expect(KeyCodeMap.hidUsage(forMacKeyCode: 0x38) == 0xE1) // Left Shift
        #expect(KeyCodeMap.hidUsage(forMacKeyCode: 0x3A) == 0xE2) // Left Option
        #expect(KeyCodeMap.hidUsage(forMacKeyCode: 0x37) == 0xE3) // Left Command
        #expect(KeyCodeMap.hidUsage(forMacKeyCode: 0x3E) == 0xE4) // Right Control
        #expect(KeyCodeMap.hidUsage(forMacKeyCode: 0x3C) == 0xE5) // Right Shift
        #expect(KeyCodeMap.hidUsage(forMacKeyCode: 0x3D) == 0xE6) // Right Option
        #expect(KeyCodeMap.hidUsage(forMacKeyCode: 0x36) == 0xE7) // Right Command

        #expect(KeyCodeMap.hidUsage(forMacKeyCode: 0xFFFF) == nil)

        #expect(KeyCodeMap.displayName(forMacKeyCode: 35) == "P")
        #expect(KeyCodeMap.displayName(forMacKeyCode: 36) == "↩")
        #expect(KeyCodeMap.displayName(forMacKeyCode: 49) == "Space")
        #expect(KeyCodeMap.displayName(forMacKeyCode: 53) == "Esc")
        #expect(KeyCodeMap.displayName(forMacKeyCode: 123) == "←")
        #expect(KeyCodeMap.displayName(forMacKeyCode: 124) == "→")
        #expect(KeyCodeMap.displayName(forMacKeyCode: 125) == "↓")
        #expect(KeyCodeMap.displayName(forMacKeyCode: 126) == "↑")
        #expect(KeyCodeMap.displayName(forMacKeyCode: 0x7A) == "F1")
        #expect(KeyCodeMap.displayName(forMacKeyCode: 0x6F) == "F12")
        #expect(KeyCodeMap.displayName(forMacKeyCode: 999) == "Key(999)")
    }

    // MARK: - 3. HIDReportEncoder Tests

    @Test("HIDReportEncoder deduplicates key repeats and enforces 6KRO limit")
    func encoderDeduplicatesKeyRepeatsAndHandles6KROOverflow() {
        let encoder = HIDReportEncoder(settings: .default)

        let first = encoder.processEvent(.keyDown(macKeyCode: 0x00, modifiers: [.leftShift]))
        #expect(first == [
            .keyboard(KeyboardReport(modifiers: [.leftShift], keycodes: [])),
            .keyboard(KeyboardReport(modifiers: [.leftShift], keycodes: [0x04]))
        ])

        let repeated = encoder.processEvent(.keyDown(macKeyCode: 0x00, modifiers: [.leftShift]))
        #expect(repeated.isEmpty)

        let extraKeys: [UInt16] = [0x01, 0x02, 0x03, 0x05, 0x04]
        for macCode in extraKeys {
            let frames = encoder.processEvent(.keyDown(macKeyCode: macCode, modifiers: [.leftShift]))
            #expect(frames.count == 1)
        }
        #expect(encoder.currentKeyboardReport.keycodes == [0x04, 0x16, 0x07, 0x09, 0x0A, 0x0B])

        let seventh = encoder.processEvent(.keyDown(macKeyCode: 0x26, modifiers: [.leftShift]))
        #expect(seventh.isEmpty)
        #expect(encoder.currentKeyboardReport.keycodes.count == 6)

        let releaseD = encoder.processEvent(.keyUp(macKeyCode: 0x02, modifiers: [.leftShift]))
        #expect(releaseD.count == 1)
        #expect(encoder.currentKeyboardReport.keycodes == [0x04, 0x16, 0x09, 0x0A, 0x0B])

        let pressJ = encoder.processEvent(.keyDown(macKeyCode: 0x26, modifiers: [.leftShift]))
        #expect(pressJ.count == 1)
        #expect(encoder.currentKeyboardReport.keycodes == [0x04, 0x16, 0x09, 0x0A, 0x0B, 0x0D])
    }

    @Test("HIDReportEncoder releaseAll clears keys, modifiers, buttons, and accumulators")
    func encoderReleaseAllClearsEverything() {
        var settings = BTScreenSettings.default
        settings.pointerSensitivity = 1.0
        settings.accelerationCurve = .linear

        let encoder = HIDReportEncoder(settings: settings)

        _ = encoder.processEvent(.flagsChanged(modifiers: [.leftGUI]))
        _ = encoder.processEvent(.keyDown(macKeyCode: 0x00, modifiers: [.leftGUI]))
        let buttonDown = encoder.processEvent(.mouseButton(button: .left, isDown: true))
        #expect(buttonDown == [.pointer(PointerReport(buttons: .left))])
        #expect(encoder.currentButtons == .left)

        #expect(encoder.processEvent(.mouseMove(dx: 0.7, dy: 0.0)).isEmpty)

        let (kb, ptr, consumer) = encoder.releaseAll()
        #expect(kb == .empty)
        #expect(ptr == .empty)
        #expect(consumer == .empty)
        #expect(encoder.currentKeyboardReport == .empty)
        #expect(encoder.currentButtons.isEmpty)

        #expect(encoder.processEvent(.mouseMove(dx: 0.4, dy: 0.0)).isEmpty)
    }

    @Test("HIDReportEncoder maps macOS shortcuts (Search, Switch, Home, Media) cleanly to iOS")
    func encoderMacToIOSShortcutMappings() {
        let encoder = HIDReportEncoder(settings: .default)

        // 1. ⌘+H -> clears held ⌘ modifier and triggers human-paced Home macro; keyUp & modifier release are clean
        _ = encoder.processEvent(.flagsChanged(modifiers: [.leftGUI]))
        let cmdHDown = encoder.processEvent(.keyDown(macKeyCode: 0x04, modifiers: [.leftGUI]))
        #expect(cmdHDown == [.keyboard(.empty), .macro(.home)])
        #expect(encoder.processEvent(.keyUp(macKeyCode: 0x04, modifiers: [.leftGUI])).isEmpty)
        #expect(encoder.processEvent(.flagsChanged(modifiers: [])).isEmpty)

        // 2. ⌘+Q -> Home macro
        _ = encoder.processEvent(.flagsChanged(modifiers: [.leftGUI]))
        #expect(encoder.processEvent(.keyDown(macKeyCode: 0x0C, modifiers: [.leftGUI])) == [.keyboard(.empty), .macro(.home)])
        #expect(encoder.processEvent(.keyUp(macKeyCode: 0x0C, modifiers: [.leftGUI])).isEmpty)
        #expect(encoder.processEvent(.flagsChanged(modifiers: [])).isEmpty)

        // 3. Physical ⌘+Space -> passed directly through as standard HID Keyboard ⌘+Space
        _ = encoder.processEvent(.flagsChanged(modifiers: [.leftGUI]))
        let cmdSpaceDown = encoder.processEvent(.keyDown(macKeyCode: 0x31, modifiers: [.leftGUI]))
        #expect(cmdSpaceDown == [.keyboard(KeyboardReport(modifiers: [.leftGUI], keycodes: [0x2C]))])
        #expect(encoder.processEvent(.keyUp(macKeyCode: 0x31, modifiers: [.leftGUI])) == [.keyboard(KeyboardReport(modifiers: [.leftGUI], keycodes: []))])
        #expect(encoder.processEvent(.flagsChanged(modifiers: [])) == [.keyboard(.empty)])

        // 4. ⌥+Space -> clears held ⌥, emits Spotlight macro, and suppresses stray ⌥ bleed until released
        _ = encoder.processEvent(.flagsChanged(modifiers: [.leftAlt]))
        let optSpaceDown = encoder.processEvent(.keyDown(macKeyCode: 0x31, modifiers: [.leftAlt]))
        #expect(optSpaceDown == [.keyboard(.empty), .macro(.spotlight)])
        #expect(encoder.processEvent(.keyUp(macKeyCode: 0x31, modifiers: [.leftAlt])).isEmpty)
        #expect(encoder.processEvent(.flagsChanged(modifiers: [.leftAlt])).isEmpty)
        #expect(encoder.processEvent(.flagsChanged(modifiers: [])).isEmpty)

        // 5. F4 / Spotlight key -> Spotlight macro
        #expect(encoder.processEvent(.keyDown(macKeyCode: 0x76, modifiers: [])) == [.macro(.spotlight)])
        #expect(encoder.processEvent(.keyUp(macKeyCode: 0x76, modifiers: [])).isEmpty)

        // 6. CapsLock / Globe / ⌃+Space -> Input Language Switch macro
        #expect(encoder.processEvent(.capsLockToggle) == [.macro(.inputLanguageSwitch)])
        _ = encoder.processEvent(.flagsChanged(modifiers: [.leftControl]))
        #expect(encoder.processEvent(.keyDown(macKeyCode: 0x31, modifiers: [.leftControl])) == [.keyboard(.empty), .macro(.inputLanguageSwitch)])
        #expect(encoder.processEvent(.keyUp(macKeyCode: 0x31, modifiers: [.leftControl])).isEmpty)
        #expect(encoder.processEvent(.flagsChanged(modifiers: [])).isEmpty)

        // 7. ⌥+Tab -> modifier-first ⌘+Tab (holds ⌘ across repeated Tab taps until ⌥ lifts)
        _ = encoder.processEvent(.flagsChanged(modifiers: [.leftAlt]))
        let tab1Down = encoder.processEvent(.keyDown(macKeyCode: 0x30, modifiers: [.leftAlt]))
        #expect(tab1Down == [
            .keyboard(KeyboardReport(modifiers: [.leftGUI], keycodes: [])),
            .keyboard(KeyboardReport(modifiers: [.leftGUI], keycodes: [0x2B]))
        ])
        let tab1Up = encoder.processEvent(.keyUp(macKeyCode: 0x30, modifiers: [.leftAlt]))
        #expect(tab1Up == [.keyboard(KeyboardReport(modifiers: [.leftGUI], keycodes: []))])
        let shiftTabDown = encoder.processEvent(.keyDown(macKeyCode: 0x30, modifiers: [.leftAlt, .leftShift]))
        #expect(shiftTabDown == [
            .keyboard(KeyboardReport(modifiers: [.leftGUI, .leftShift], keycodes: [])),
            .keyboard(KeyboardReport(modifiers: [.leftGUI, .leftShift], keycodes: [0x2B]))
        ])
        _ = encoder.processEvent(.keyUp(macKeyCode: 0x30, modifiers: [.leftAlt]))
        #expect(encoder.processEvent(.flagsChanged(modifiers: [])) == [.keyboard(.empty)])

        // 8. Media, Home (0x0040 Menu per Apple Accessory Design Guidelines) & Screenshot (0x0065)
        #expect(ConsumerReport.acHome.payloadBytes == [0x01, 0x00])
        #expect(ConsumerReport.menu.payloadBytes == [0x02, 0x00])
        #expect(ConsumerReport(usage: 0x0040) == .menu)
        #expect(ConsumerReport.snapshot.payloadBytes == [0x40, 0x00])
        #expect(ConsumerReport(usage: 0x0065) == .snapshot)
        #expect(ConsumerReport.volumeUp.payloadBytes == [0x00, 0x04])
        #expect(encoder.processEvent(.consumerKey(usage: 0x00E9, isDown: true)) == [.consumer(.volumeUp)])
        #expect(encoder.processEvent(.consumerKey(usage: 0x00E9, isDown: false)) == [.consumer(.empty)])

        // 9. ⌘+⇧+3 / ⌥+⇧+3 / F13 -> Screenshot macro; ⌘+⇧+4 / ⌥+⇧+4 -> ScreenshotMarkup macro
        _ = encoder.processEvent(.flagsChanged(modifiers: [.leftGUI, .leftShift]))
        #expect(encoder.processEvent(.keyDown(macKeyCode: 0x14, modifiers: [.leftGUI, .leftShift])) == [.keyboard(.empty), .macro(.screenshot)])
        #expect(encoder.processEvent(.keyUp(macKeyCode: 0x14, modifiers: [.leftGUI, .leftShift])).isEmpty)
        #expect(encoder.processEvent(.flagsChanged(modifiers: [])).isEmpty)

        _ = encoder.processEvent(.flagsChanged(modifiers: [.leftAlt, .leftShift]))
        #expect(encoder.processEvent(.keyDown(macKeyCode: 0x14, modifiers: [.leftAlt, .leftShift])) == [.keyboard(.empty), .macro(.screenshot)])
        #expect(encoder.processEvent(.flagsChanged(modifiers: [])).isEmpty)

        _ = encoder.processEvent(.flagsChanged(modifiers: [.leftGUI, .leftShift]))
        #expect(encoder.processEvent(.keyDown(macKeyCode: 0x15, modifiers: [.leftGUI, .leftShift])) == [.keyboard(.empty), .macro(.screenshotMarkup)])
        #expect(encoder.processEvent(.keyUp(macKeyCode: 0x15, modifiers: [.leftGUI, .leftShift])).isEmpty)
        #expect(encoder.processEvent(.flagsChanged(modifiers: [])).isEmpty)
    }

    @Test("HIDReportEncoder clears ⌘-chord keys when ⌘ lifts even if macOS swallowed keyUp")
    func encoderClearsMissingKeyUpUnderCommand() {
        let encoder = HIDReportEncoder(settings: .default)

        // Simulate AppKit swallowing keyUp(Space) during ⌘+Space:
        _ = encoder.processEvent(.flagsChanged(modifiers: [.leftGUI]))
        let spaceDown = encoder.processEvent(.keyDown(macKeyCode: 0x31, modifiers: [.leftGUI]))
        #expect(spaceDown == [.keyboard(KeyboardReport(modifiers: [.leftGUI], keycodes: [0x2C]))])

        // User releases ⌘ WITHOUT any keyUp(0x31) arriving:
        let cmdReleased = encoder.processEvent(.flagsChanged(modifiers: []))
        #expect(cmdReleased == [.keyboard(.empty)])
        #expect(encoder.currentKeyboardReport == .empty)

        // Subsequent ⌘+C must emit ONLY 0x06 ('c') with zero stuck 0x2C (Space)!
        _ = encoder.processEvent(.flagsChanged(modifiers: [.leftGUI]))
        let copyDown = encoder.processEvent(.keyDown(macKeyCode: 0x08, modifiers: [.leftGUI]))
        #expect(copyDown == [.keyboard(KeyboardReport(modifiers: [.leftGUI], keycodes: [0x06]))])
        let copyReleasedViaCmdUp = encoder.processEvent(.flagsChanged(modifiers: []))
        #expect(copyReleasedViaCmdUp == [.keyboard(.empty)])
    }

    // MARK: - 4. TrackpadProcessor Tests

    @Test("TrackpadProcessor splits large deltas without losing pixels")
    func trackpadProcessorSplitsLargeDeltasWithoutLoss() {
        var settings = BTScreenSettings.default
        #expect(settings.pointerSensitivity == 1.0)
        #expect(settings.scrollSensitivity == 1.0)
        #expect(TrackpadProcessor.basePointerScale == 0.5)
        #expect(TrackpadProcessor.baseScrollScale == 0.5)
        settings.accelerationCurve = .linear

        let processor = TrackpadProcessor(settings: settings)
        // At default 1.0x sensitivity, basePointerScale (0.5) maps 600 -> 300 and -520 -> -260
        let packets = processor.processMove(dx: 600.0, dy: -520.0)

        #expect(packets.count == 3)
        for packet in packets {
            #expect((-127...127).contains(packet.dx))
            #expect((-127...127).contains(packet.dy))
        }

        let sumX = packets.reduce(0) { $0 + Int($1.dx) }
        let sumY = packets.reduce(0) { $0 + Int($1.dy) }
        #expect(sumX == 300)
        #expect(sumY == -260)
    }

    @Test("TrackpadProcessor accumulates fractional sub-pixel movement")
    func trackpadProcessorFractionalAccumulation() {
        var settings = BTScreenSettings.default
        settings.pointerSensitivity = 1.0
        settings.accelerationCurve = .linear

        let processor = TrackpadProcessor(settings: settings)

        // 0.8 * 0.5 basePointerScale = 0.4 per step
        #expect(processor.processMove(dx: 0.8, dy: -0.8).isEmpty)
        #expect(processor.processMove(dx: 0.8, dy: -0.8).isEmpty)

        let third = processor.processMove(dx: 0.8, dy: -0.8)
        #expect(third.count == 1)
        #expect(third[0].dx == 1)
        #expect(third[0].dy == -1)

        processor.reset()
        #expect(processor.processMove(dx: 1.6, dy: 0.0).isEmpty)
    }

    @Test("TrackpadProcessor acceleration curves behave distinctly")
    func trackpadProcessorAccelerationCurves() {
        func totalMove(curve: PointerAccelerationCurve, dx: Double) -> Int {
            var settings = BTScreenSettings.default
            settings.pointerSensitivity = 1.0
            settings.accelerationCurve = curve
            let processor = TrackpadProcessor(settings: settings)
            var total = 0
            for _ in 0..<10 {
                total += processor.processMove(dx: dx, dy: 0).reduce(0) { $0 + Int($1.dx) }
            }
            return total
        }

        let slowPrecise = totalMove(curve: .precise, dx: 2.0)
        let slowLinear = totalMove(curve: .linear, dx: 2.0)
        #expect(slowPrecise < slowLinear)

        let fastSmooth = totalMove(curve: .smooth, dx: 20.0)
        let fastLinear = totalMove(curve: .linear, dx: 20.0)
        #expect(fastSmooth > fastLinear)
    }

    @Test("TrackpadProcessor phone scroll polarity, Windows preservation, horizontal toggle, and accumulator reset")
    func trackpadProcessorNaturalScrollingAndHorizontalToggle() {
        var settings = BTScreenSettings.default
        settings.scrollSensitivity = 1.0
        settings.naturalScrolling = true
        settings.phoneScrollDirection = .followMac
        settings.enableHorizontalScroll = true

        let processor = TrackpadProcessor(settings: settings)

        // 1. iOS + .followMac (default): negates deltaY so phone content tracks Mac live direction,
        //    while keeping horizontal scroll (+1.0) unaffected.
        //    Continuous scroll: 8.0 * 0.5 / 8.0 = 0.5 per step -> 2 steps emit 1 wheel tick.
        #expect(processor.processScroll(deltaX: 8.0, deltaY: -8.0, isContinuous: true, targetOS: .ios).isEmpty)
        let iosFollowUp = processor.processScroll(deltaX: 8.0, deltaY: -8.0, isContinuous: true, targetOS: .ios)
        #expect(iosFollowUp.count == 1)
        #expect(iosFollowUp[0].wheelV == 1)
        #expect(iosFollowUp[0].wheelH == 1)

        // Positive deltaY (Mac content moves DOWN) -> negative wheelV on iOS (iOS content moves DOWN)
        let iosFollowDownDiscrete = processor.processScroll(deltaX: -4.0, deltaY: 6.0, isContinuous: false, targetOS: .ios)
        #expect(iosFollowDownDiscrete.count == 1)
        #expect(iosFollowDownDiscrete[0].wheelV == -3)
        #expect(iosFollowDownDiscrete[0].wheelH == -2)

        // Negative deltaY discrete -> positive wheelV on iOS
        let iosFollowUpDiscrete = processor.processScroll(deltaX: 0.0, deltaY: -4.0, isContinuous: false, targetOS: .ios)
        #expect(iosFollowUpDiscrete.count == 1)
        #expect(iosFollowUpDiscrete[0].wheelV == 2)
        #expect(iosFollowUpDiscrete[0].wheelH == 0)

        // 2. Legacy naturalScrolling == false MUST NOT alter .ios scroll polarity
        settings.naturalScrolling = false
        processor.updateSettings(settings)
        let iosUnaffectedByLegacy = processor.processScroll(deltaX: 4.0, deltaY: -6.0, isContinuous: false, targetOS: .ios)
        #expect(iosUnaffectedByLegacy.count == 1)
        #expect(iosUnaffectedByLegacy[0].wheelV == 3)
        #expect(iosUnaffectedByLegacy[0].wheelH == 2)

        // 3. Switching to .inverted flips ONLY vertical scroll on iOS and clears pending vertical accumulator
        //    Prime fractional vertical remainder first (0.5 tick), then switch polarity and verify it was cleared.
        settings.naturalScrolling = true
        processor.updateSettings(settings)
        #expect(processor.processScroll(deltaX: 0.0, deltaY: -8.0, isContinuous: true, targetOS: .ios).isEmpty)
        settings.phoneScrollDirection = .inverted
        processor.updateSettings(settings)
        // If remainder wasn't cleared, -8.0 -> -0.5 would cancel +0.5; with clear, 2 steps of -8.0 emit -1.
        #expect(processor.processScroll(deltaX: 8.0, deltaY: -8.0, isContinuous: true, targetOS: .ios).isEmpty)
        let iosInvertedContinuous = processor.processScroll(deltaX: 8.0, deltaY: -8.0, isContinuous: true, targetOS: .ios)
        #expect(iosInvertedContinuous.count == 1)
        #expect(iosInvertedContinuous[0].wheelV == -1)
        #expect(iosInvertedContinuous[0].wheelH == 1)

        let iosInvertedPosDiscrete = processor.processScroll(deltaX: 4.0, deltaY: 6.0, isContinuous: false, targetOS: .ios)
        #expect(iosInvertedPosDiscrete.count == 1)
        #expect(iosInvertedPosDiscrete[0].wheelV == 3)
        #expect(iosInvertedPosDiscrete[0].wheelH == 2)

        // 4. Horizontal scroll toggle on iOS
        settings.enableHorizontalScroll = false
        processor.updateSettings(settings)
        let iosVerticalOnly = processor.processScroll(deltaX: 10.0, deltaY: 4.0, isContinuous: false, targetOS: .ios)
        #expect(iosVerticalOnly.count == 1)
        #expect(iosVerticalOnly[0].wheelV == 2)
        #expect(iosVerticalOnly[0].wheelH == 0)

        // 5. Windows target ignores phoneScrollDirection and strictly follows naturalScrolling
        settings.enableHorizontalScroll = true
        settings.naturalScrolling = true
        settings.phoneScrollDirection = .followMac
        processor.updateSettings(settings)
        #expect(processor.processScroll(deltaX: 8.0, deltaY: 8.0, isContinuous: true, targetOS: .windows).isEmpty)
        let winNatural = processor.processScroll(deltaX: 8.0, deltaY: 8.0, isContinuous: true, targetOS: .windows)
        #expect(winNatural.count == 1)
        #expect(winNatural[0].wheelV == 1)
        #expect(winNatural[0].wheelH == 1)

        settings.phoneScrollDirection = .inverted
        processor.updateSettings(settings)
        let winStillNatural = processor.processScroll(deltaX: 4.0, deltaY: 6.0, isContinuous: false, targetOS: .windows)
        #expect(winStillNatural.count == 1)
        #expect(winStillNatural[0].wheelV == 3)
        #expect(winStillNatural[0].wheelH == 2)

        settings.naturalScrolling = false
        processor.updateSettings(settings)
        let winClassic = processor.processScroll(deltaX: 4.0, deltaY: 6.0, isContinuous: false, targetOS: .windows)
        #expect(winClassic.count == 1)
        #expect(winClassic[0].wheelV == -3)
        #expect(winClassic[0].wheelH == -2)
    }

    @Test("HIDReportEncoder routes scroll polarity by targetOS and resets scroll accumulators on switch")
    func encoderScrollRoutesByTargetOSAndResetsAccumulators() {
        var settings = BTScreenSettings.default
        settings.scrollSensitivity = 1.0
        settings.naturalScrolling = true
        settings.phoneScrollDirection = .followMac
        settings.enableHorizontalScroll = true

        let encoder = HIDReportEncoder(settings: settings)
        #expect(encoder.targetOS == .ios)

        // iOS (.followMac): Mac content UP (deltaY < 0) -> positive wheelV (+1); horizontal unchanged (+1)
        let iosFrames = encoder.processEvent(.scroll(deltaX: 16.0, deltaY: -16.0, isContinuous: true))
        #expect(iosFrames == [.pointer(PointerReport(wheelV: 1, wheelH: 1))])

        // Accumulate 0.5 sub-tick on iOS, then switch targetOS to .windows -> must clear scroll accumulators
        #expect(encoder.processEvent(.scroll(deltaX: 8.0, deltaY: -8.0, isContinuous: true)).isEmpty)
        encoder.setTargetOS(.windows)
        #expect(encoder.targetOS == .windows)

        // If accumulators were NOT cleared, +0.5 + (-0.5) on V would cancel or +0.5 + +0.5 on H would emit immediately.
        #expect(encoder.processEvent(.scroll(deltaX: 8.0, deltaY: -8.0, isContinuous: true)).isEmpty)
        let winFrames = encoder.processEvent(.scroll(deltaX: 8.0, deltaY: -8.0, isContinuous: true))
        #expect(winFrames == [.pointer(PointerReport(wheelV: -1, wheelH: 1))])

        // Switch back to .ios with .inverted live update
        encoder.setTargetOS(.ios)
        settings.phoneScrollDirection = .inverted
        encoder.updateSettings(settings)
        let iosInvertedFrames = encoder.processEvent(.scroll(deltaX: 4.0, deltaY: -6.0, isContinuous: false))
        #expect(iosInvertedFrames == [.pointer(PointerReport(wheelV: -3, wheelH: 2))])
    }

    // MARK: - 5. HIDPProtocolHandler Tests

    @Test("HIDPProtocolHandler Control Channel responses")
    func hidpProtocolHandlerControlChannelTransactions() {
        let handler = HIDPProtocolHandler()
        let kb = KeyboardReport(modifiers: [.leftGUI], keycodes: [0x04])
        let ptr = PointerReport(buttons: [.left], dx: 5, dy: -3, wheelV: 1, wheelH: -2)
        let consumer = ConsumerReport.acHome

        #expect(handler.handleControlPacket([0x60], currentKeyboard: kb, currentPointer: ptr, currentConsumer: consumer) == [0xA0, 0x01])
        #expect(handler.handleControlPacket([0x70], currentKeyboard: kb, currentPointer: ptr, currentConsumer: consumer) == [0x00])
        #expect(handler.handleControlPacket([0x60], currentKeyboard: kb, currentPointer: ptr, currentConsumer: consumer) == [0xA0, 0x00])
        #expect(handler.handleControlPacket([0x71], currentKeyboard: kb, currentPointer: ptr, currentConsumer: consumer) == [0x00])

        #expect(handler.handleControlPacket([0x41, 0x01], currentKeyboard: kb, currentPointer: ptr, currentConsumer: consumer) == [0xA1, 0x01] + kb.payloadBytes)
        #expect(handler.handleControlPacket([0x41, 0x02], currentKeyboard: kb, currentPointer: ptr, currentConsumer: consumer) == [0xA1, 0x02] + ptr.payloadBytes)
        #expect(handler.handleControlPacket([0x41, 0x03], currentKeyboard: kb, currentPointer: ptr, currentConsumer: consumer) == [0xA1, 0x03] + consumer.payloadBytes)
        #expect(handler.handleControlPacket([0x41, 0x09], currentKeyboard: kb, currentPointer: ptr, currentConsumer: consumer) == [0x02])

        #expect(handler.handleControlPacket([0x52, 0x01, 0x02], currentKeyboard: kb, currentPointer: ptr, currentConsumer: consumer) == [0x00])
        #expect(handler.lastLEDState == 0x02)

        #expect(handler.handleControlPacket([0x10], currentKeyboard: kb, currentPointer: ptr, currentConsumer: consumer) == nil)
        #expect(handler.handleControlPacket([0x13], currentKeyboard: kb, currentPointer: ptr, currentConsumer: consumer) == nil)
        #expect(handler.isSuspended == true)
        #expect(handler.handleControlPacket([0x14], currentKeyboard: kb, currentPointer: ptr, currentConsumer: consumer) == nil)
        #expect(handler.isSuspended == false)
        #expect(handler.handleControlPacket([0x15], currentKeyboard: kb, currentPointer: ptr, currentConsumer: consumer) == nil)

        #expect(handler.handleControlPacket([0x90], currentKeyboard: kb, currentPointer: ptr, currentConsumer: consumer) == [0x03])
    }

    // MARK: - 6. HotkeyCombo Tests

    @Test("HotkeyCombo left/right modifier normalization and displayString")
    func hotkeyComboModifierNormalizationAndDisplayString() {
        let combo = HotkeyCombo.defaultToggle
        #expect(combo.displayString == "⌃⌥⌘P")

        #expect(combo.matches(keyCode: 35, modifiers: [.leftControl, .leftAlt, .leftGUI]))
        #expect(combo.matches(keyCode: 35, modifiers: [.rightControl, .rightAlt, .rightGUI]))
        #expect(combo.matches(keyCode: 35, modifiers: [.leftControl, .rightAlt, .rightGUI]))

        #expect(!combo.matches(keyCode: 35, modifiers: [.leftControl, .leftAlt, .leftGUI, .leftShift]))
        #expect(!combo.matches(keyCode: 35, modifiers: [.leftControl, .leftGUI]))
        #expect(!combo.matches(keyCode: 36, modifiers: [.leftControl, .leftAlt, .leftGUI]))

        let custom = HotkeyCombo(
            macKeyCode: 49,
            modifiers: [.rightControl, .rightShift, .rightGUI],
            keyLabel: "space"
        )
        #expect(custom.displayString == "⌃⇧⌘SPACE")

        let switchCombo = HotkeyCombo.defaultSwitchDevice
        #expect(switchCombo.displayString == "⌃⌥⌘TAB")
        #expect(switchCombo.matches(keyCode: 48, modifiers: [.leftControl, .leftAlt, .leftGUI]))
    }

    // MARK: - 7. Multi-Device List, Routing & Persistence Tests

    @Test("HIDTargetSelection routes keyboard & pointer across singlePrimary, keyboardBroadcast, and fullBroadcast")
    func multiDeviceTargetSelectionRouting() {
        let devA = "11111111-2222-3333-4444-555555558F2A"
        let devB = "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEE91C0"
        let devC = "FFFFFFFF-0000-1111-2222-333333337D11"
        let online = [devA, devB, devC]

        // 1. Single Primary mode: only selected primary receives both keyboard and pointer
        let singleB = HIDTargetSelection(
            primaryDeviceID: devB,
            routingMode: .singlePrimary,
            syncEnabledDeviceIDs: [devA, devB]
        )
        #expect(singleB.resolvedPrimaryID(among: online) == devB)
        #expect(singleB.keyboardTargetIDs(among: online) == [devB])
        #expect(singleB.pointerTargetIDs(among: online) == [devB])

        // Offline primary fallback: if devB disconnects, automatically falls back to first online (devA)
        #expect(singleB.resolvedPrimaryID(among: [devA, devC]) == devA)
        #expect(singleB.keyboardTargetIDs(among: [devA, devC]) == [devA])

        // 2. Keyboard Broadcast mode: keyboard simultaneously targets devA & devB (devC sync is off),
        //    while pointer stays exclusively on primary devB!
        let kbBroadcast = HIDTargetSelection(
            primaryDeviceID: devB,
            routingMode: .keyboardBroadcast,
            syncEnabledDeviceIDs: [devA, devB]
        )
        #expect(kbBroadcast.keyboardTargetIDs(among: online) == [devA, devB])
        #expect(kbBroadcast.pointerTargetIDs(among: online) == [devB])

        // Primary is always included in keyboard broadcast even if unchecked in syncEnabledDeviceIDs
        let kbBroadcastPrimaryUnchecked = HIDTargetSelection(
            primaryDeviceID: devC,
            routingMode: .keyboardBroadcast,
            syncEnabledDeviceIDs: [devA]
        )
        #expect(kbBroadcastPrimaryUnchecked.keyboardTargetIDs(among: online) == [devA, devC])
        #expect(kbBroadcastPrimaryUnchecked.pointerTargetIDs(among: online) == [devC])

        // 3. Full Broadcast mode: both keyboard AND pointer simultaneously target devA & devB
        let fullBroadcast = HIDTargetSelection(
            primaryDeviceID: devA,
            routingMode: .fullBroadcast,
            syncEnabledDeviceIDs: [devA, devB]
        )
        #expect(fullBroadcast.keyboardTargetIDs(among: online) == [devA, devB])
        #expect(fullBroadcast.pointerTargetIDs(among: online) == [devA, devB])
    }

    @Test("BTScreenSettings persists SavedDeviceRecord list and migrates legacy v1 JSON cleanly")
    func multiDeviceSettingsPersistenceAndMigration() throws {
        // Legacy JSON missing savedDevices, primaryDeviceID, multiDeviceRoutingMode, switchDeviceHotkey
        let legacyJSON = """
        {
            "pointerSensitivity": 1.4,
            "accelerationCurve": "smooth",
            "scrollSensitivity": 1.0,
            "naturalScrolling": true,
            "enableHorizontalScroll": true
        }
        """.data(using: .utf8)!

        let migrated = try JSONDecoder().decode(BTScreenSettings.self, from: legacyJSON)
        #expect(migrated.pointerSensitivity == 1.4)
        #expect(migrated.phoneScrollDirection == .followMac)
        #expect(migrated.savedDevices.isEmpty)
        #expect(migrated.primaryDeviceID == nil)
        #expect(migrated.multiDeviceRoutingMode == .singlePrimary)
        #expect(migrated.keepAdvertisingWhenConnected == true)
        #expect(migrated.switchDeviceHotkey == .defaultSwitchDevice)

        // Full multi-device roundtrip
        var updated = migrated
        let record1 = SavedDeviceRecord(
            id: "11111111-2222-3333-4444-555555558f2a",
            alias: "主力 iPhone",
            syncEnabled: true,
            lastConnectedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let record2 = SavedDeviceRecord(
            id: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeee91c0",
            alias: "工作测试机",
            syncEnabled: false,
            lastConnectedAt: Date(timeIntervalSince1970: 1_700_000_500)
        )
        #expect(record1.shortCode == "8F2A")
        #expect(record2.shortCode == "91C0")

        updated.savedDevices = [record1, record2]
        updated.primaryDeviceID = record2.id
        updated.multiDeviceRoutingMode = .keyboardBroadcast
        updated.phoneScrollDirection = .inverted

        let encoded = try JSONEncoder().encode(updated)
        let decoded = try JSONDecoder().decode(BTScreenSettings.self, from: encoded)
        #expect(decoded == updated)
        #expect(decoded.savedDevices.map(\.alias) == ["主力 iPhone", "工作测试机"])
        #expect(decoded.primaryDeviceID == record2.id)
        #expect(decoded.multiDeviceRoutingMode == .keyboardBroadcast)
        #expect(decoded.phoneScrollDirection == .inverted)

        // Verify hot-switching primary device during held hotkey modifiers suppresses stray modifier bleed
        let encoder = HIDReportEncoder(settings: .default)
        _ = encoder.processEvent(.flagsChanged(modifiers: [.leftControl, .leftAlt, .leftGUI]))
        encoder.suppressCurrentModifiersUntilReleased()
        #expect(encoder.currentKeyboardReport == .empty)
        // Finger release of ⌃⌥⌘ must emit ZERO frames onto the newly selected iPhone:
        #expect(encoder.processEvent(.flagsChanged(modifiers: [.leftControl, .leftAlt])).isEmpty)
        #expect(encoder.processEvent(.flagsChanged(modifiers: [.leftControl])).isEmpty)
        #expect(encoder.processEvent(.flagsChanged(modifiers: [])).isEmpty)
        // Next normal keystroke on the new iPhone works immediately:
        #expect(encoder.processEvent(.keyDown(macKeyCode: 0x00, modifiers: [])) == [.keyboard(KeyboardReport(keycodes: [0x04]))])
    }
}

@Suite("BTScreenBluetooth SDP, Simulator & Permissions Integration Tests")
struct BTScreenIntegrationTests {

    @Test("SDPServiceRecordBuilder produces valid Bluetooth HID 1.1 dictionary accepted by IOBluetooth")
    func sdpServiceRecordBuilderValidationAndInstantiation() {
        let dict = SDPServiceRecordBuilder.buildCompositeHIDDictionary(
            serviceName: "btScreen Test Keyboard & Trackpad",
            descriptor: HIDDescriptor.compositeData
        )
        #expect(SDPServiceRecordBuilder.validateDictionary(dict))

        // Verify macOS IOBluetooth framework parses AND publishes every SDP data element to bluetoothd
        let record = IOBluetoothSDPServiceRecord(serviceDictionary: dict, device: nil)
        #expect(record != nil)

        if IOBluetoothHostController.default()?.powerState == kBluetoothHCIPowerStateON {
            let published = IOBluetoothSDPServiceRecord.publishedServiceRecord(with: dict)
            #expect(published != nil, "bluetoothd rejected SDPServiceRecordBuilder composite HID dictionary")
            _ = published?.remove()
        }
    }

    @Test("SimulatedHIDTransport full lifecycle and packet counting")
    func simulatedTransportLifecycle() async throws {
        let transport = SimulatedHIDTransport(connectionDelay: 0.01)
        #expect(transport.state == .idle)

        var seenPacketIDs: [HIDReportID] = []
        transport.onPacketSent = { id in
            seenPacketIDs.append(id)
        }

        try transport.startAdvertising()
        #expect(transport.state == .advertising)

        let devices = transport.pairedDevices()
        #expect(!devices.isEmpty)
        #expect(devices[0].isLikelyIOS)

        try transport.connect(to: devices[0].address)
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(transport.state.isConnected)

        transport.sendKeyboardReport(KeyboardReport(modifiers: [.leftGUI], keycodes: [0x04]))
        transport.sendPointerReport(PointerReport(buttons: [.left], dx: 10, dy: -5, wheelV: 1, wheelH: 0))
        transport.sendConsumerReport(.acHome)
        transport.releaseAll()
        try await Task.sleep(nanoseconds: 40_000_000)

        #expect(transport.sentKeyboardPacketCount >= 2)
        #expect(transport.sentPointerPacketCount >= 2)
        #expect(transport.sentConsumerPacketCount >= 2)
        #expect(seenPacketIDs.contains(.keyboard))
        #expect(seenPacketIDs.contains(.pointer))
        #expect(seenPacketIDs.contains(.consumer))

        transport.disconnect()
        #expect(transport.state == .advertising)

        transport.stopAdvertising()
        #expect(transport.state == .idle)
    }

    @Test("PermissionsManager returns valid system permissions snapshot")
    func permissionsManagerSnapshot() {
        let manager = PermissionsManager()
        let snapshot = manager.currentSnapshot()
        let validStatuses: [PermissionStatus] = [.granted, .denied, .undetermined]
        #expect(validStatuses.contains(snapshot.bluetooth))
        #expect(validStatuses.contains(snapshot.accessibility))
        #expect(validStatuses.contains(snapshot.inputMonitoring))
    }
}
