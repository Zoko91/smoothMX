import CoreGraphics
import Foundation
import IOKit
import IOKit.hid
import os

final class HIDPPController {
    private static let logger = Logger(subsystem: "com.smoothmx.app", category: "HIDPP")

    private static let logitechVendorID = 0x046D
    private static let boltProductID = 0xC548
    private static let unifyingProductID = 0xC52B
    private static let mxMaster3SBluetoothPID = 0xB034
    private static let mxMaster3BluetoothPID = 0xB023

    /// Distinct software IDs (PowerLevel uses 0x0D and 0x0E) so both apps coexist on Bolt
    /// and each feature lookup is unambiguously tagged by its own swID (immune to late replies!).
    private static let swID: UInt8 = 0x0A
    private static let featureLookupSpec: [(featureID: UInt16, swID: UInt8)] = [
        (featAdjustableDPI,    0x01),
        (featSmartShiftV0,     0x02),
        (featSmartShiftV1,     0x03),
        (featHiResWheel,       0x04),
        (featThumbWheel,       0x05),
        (featReprogControlsV4, 0x06)
    ]

    // HID++ 2.0 Feature IDs
    private static let featAdjustableDPI: UInt16 = 0x2201
    private static let featSmartShiftV0: UInt16 = 0x2110
    private static let featSmartShiftV1: UInt16 = 0x2111
    private static let featHiResWheel: UInt16 = 0x2121
    private static let featThumbWheel: UInt16 = 0x2150
    private static let featReprogControlsV4: UInt16 = 0x1B04

    // MX Master 3 / 3S Control IDs (CIDs)
    static let cidBack: UInt16 = 0x0053
    static let cidForward: UInt16 = 0x0056
    static let cidGesture: UInt16 = 0x00C3
    static let cidModeShift: UInt16 = 0x00C4

    private enum Transport {
        case bolt
        case unifying
        case bluetoothDirect
    }

    private enum PacketKind {
        case receiverQuery(sub: UInt8)
        case featureLookup(featureID: UInt16, swID: UInt8)
        case featureCommand(featureIndex: UInt8, function: UInt8)
    }

    private struct QueuedPacket {
        let reportID: UInt8
        let payload: [UInt8]
        let kind: PacketKind
    }

    private let manager: IOHIDManager
    private var device: IOHIDDevice?
    private var transport: Transport = .bolt
    private var reportBuffer: UnsafeMutableBufferPointer<UInt8>?

    private var mouseSlot: UInt8?
    private var mouseName: String = "MX Master 3S"
    private var isMouseOnline = false
    private var isRatchetActive = true

    private var featureIndices: [UInt16: UInt8] = [:]
    private var resolvedLookupSWs: Set<UInt8> = []
    private var discoveryStepIndex = 0
    private var discoveryRetries = 0
    private var featureDiscoveryComplete = false

    private(set) var wheelMultiplier: Int = 15
    private(set) var thumbDivertedResolution: Int = 120

    private var config: MouseConfig
    private var accessibilityGranted: Bool

    private var txQueue: [QueuedPacket] = []
    private var inFlightPacket: QueuedPacket?
    private var txTimeoutWork: DispatchWorkItem?
    private var watchdogTimer: Timer?
    private var lastHardwareActivityTime: CFAbsoluteTime = 0

    // Callbacks
    var onWheelMovement: ((Int16, Bool, UInt8) -> Void)?
    var onRatchetSwitch: ((Bool) -> Void)?
    var onThumbWheel: ((Int16, UInt8) -> Void)?
    var onDivertedButtons: ((Set<UInt16>) -> Void)?
    var onDivertedRawXY: ((Int16, Int16) -> Void)?
    var onStatusChange: ((ConnectionStatus) -> Void)?

    init(config: MouseConfig, accessibilityGranted: Bool) {
        self.config = config
        self.accessibilityGranted = accessibilityGranted

        manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let matchers: [[String: Any]] = [
            // Logi Bolt Receiver (HID++ vendor page)
            [
                kIOHIDVendorIDKey as String: Self.logitechVendorID,
                kIOHIDProductIDKey as String: Self.boltProductID,
                kIOHIDPrimaryUsagePageKey as String: 0xFF00
            ],
            // Logi Unifying Receiver (HID++ vendor page)
            [
                kIOHIDVendorIDKey as String: Self.logitechVendorID,
                kIOHIDProductIDKey as String: Self.unifyingProductID,
                kIOHIDPrimaryUsagePageKey as String: 0xFF00
            ],
            // Direct Bluetooth MX Master 3S
            [
                kIOHIDVendorIDKey as String: Self.logitechVendorID,
                kIOHIDProductIDKey as String: Self.mxMaster3SBluetoothPID,
                kIOHIDPrimaryUsagePageKey as String: 0xFF43
            ],
            // Direct Bluetooth MX Master 3
            [
                kIOHIDVendorIDKey as String: Self.logitechVendorID,
                kIOHIDProductIDKey as String: Self.mxMaster3BluetoothPID,
                kIOHIDPrimaryUsagePageKey as String: 0xFF43
            ]
        ]
        IOHIDManagerSetDeviceMatchingMultiple(manager, matchers as CFArray)

        let ctx = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(manager, { context, _, _, dev in
            guard let context else { return }
            MainActor.assumeIsolated {
                Unmanaged<HIDPPController>.fromOpaque(context).takeUnretainedValue().attachDevice(dev)
            }
        }, ctx)

        IOHIDManagerRegisterDeviceRemovalCallback(manager, { context, _, _, dev in
            guard let context else { return }
            MainActor.assumeIsolated {
                Unmanaged<HIDPPController>.fromOpaque(context).takeUnretainedValue().detachDevice(dev)
            }
        }, ctx)

        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        startWatchdog()
    }

    func updateConfig(_ newConfig: MouseConfig) {
        let old = config
        config = newConfig
        guard device != nil, mouseSlot != nil, featureDiscoveryComplete else {
            emitStatus()
            return
        }

        if !newConfig.enabled {
            applyDiversions(active: false)
            emitStatus()
            return
        }

        if newConfig.dpi != old.dpi {
            applyDPI()
        }
        if newConfig.wheelMode != old.wheelMode || newConfig.smartShift != old.smartShift {
            applySmartShift(ratchet: newConfig.wheelMode == .ratchet)
        }
        if !old.enabled
            || newConfig.backForwardMode != old.backForwardMode
            || newConfig.gestureButtonEnabled != old.gestureButtonEnabled {
            applyDiversions(active: accessibilityGranted)
        }
        emitStatus()
    }

    func setAccessibilityGranted(_ granted: Bool) {
        guard granted != accessibilityGranted else { return }
        accessibilityGranted = granted
        if device != nil, mouseSlot != nil {
            if featureDiscoveryComplete {
                applyAllSettings()
            } else {
                resync(rediscover: true)
            }
        }
        emitStatus()
    }

    /// Toggles the MagSpeed wheel between Ratchet and Free-Spin (invoked by physical top Mode-Shift button 0x00C4).
    func toggleRatchetMode() {
        guard device != nil, mouseSlot != nil, featureDiscoveryComplete else { return }
        applySmartShift(ratchet: !isRatchetActive)
        emitStatus()
    }

    func resync(rediscover: Bool = false) {
        guard device != nil else {
            emitStatus()
            return
        }
        if rediscover || mouseSlot == nil || !featureDiscoveryComplete {
            txQueue.removeAll()
            clearInFlight()
            if transport == .bluetoothDirect {
                mouseSlot = 0xFF
                startFeatureDiscovery()
            } else {
                mouseSlot = nil
                featureDiscoveryComplete = false
                discoverReceiverSlots()
            }
        } else {
            applyAllSettings()
        }
    }

    /// Synchronously restores native HID reporting on the mouse before process termination
    /// so quitting SmoothMX is 100% reversible with zero residual diversions.
    func stopAndRestoreNative() {
        watchdogTimer?.invalidate()
        watchdogTimer = nil
        txTimeoutWork?.cancel()
        txTimeoutWork = nil
        txQueue.removeAll()
        inFlightPacket = nil

        if let dev = device, let slot = mouseSlot, isMouseOnline {
            var packets: [[UInt8]] = []
            if let idx = featureIndices[Self.featHiResWheel] {
                packets.append([0x11, slot, idx, (2 << 4) | Self.swID, 0x00])
            }
            if let idx = featureIndices[Self.featThumbWheel] {
                packets.append([0x11, slot, idx, (2 << 4) | Self.swID, 0x00, 0x00])
            }
            if let idx = featureIndices[Self.featReprogControlsV4] {
                packets.append(makeCidReportPacket(slot: slot, idx: idx, cid: Self.cidGesture, flags: 0x22))
                packets.append(makeCidReportPacket(slot: slot, idx: idx, cid: Self.cidBack, flags: 0x02))
                packets.append(makeCidReportPacket(slot: slot, idx: idx, cid: Self.cidForward, flags: 0x02))
                packets.append(makeCidReportPacket(slot: slot, idx: idx, cid: Self.cidModeShift, flags: 0x02))
            }
            for (i, pkt) in packets.enumerated() {
                sendRawLong(dev: dev, payload: pkt)
                if i + 1 < packets.count {
                    usleep(12_000)
                }
            }
        }

        if let dev = device {
            IOHIDDeviceClose(dev, IOOptionBits(kIOHIDOptionsTypeNone))
            device = nil
        }
        reportBuffer?.deallocate()
        reportBuffer = nil
        IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
    }

    // MARK: - Lightweight Sleep-Recovery Watchdog (0.00% CPU)

    /// MX Master 3 / 3S resets volatile HID++ registers (0x2121 / 0x2150 / 0x1B04) to 0x00 after deep sleep
    /// without always emitting a Bolt 0x41 disconnect event. A single 20-byte check every 15s (with 5s coalescing)
    /// detects any silent hardware reset and immediately re-applies diversions with ~0% idle energy impact.
    private func startWatchdog() {
        let timer = Timer.scheduledTimer(withTimeInterval: 15.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.watchdogTick()
            }
        }
        timer.tolerance = 5.0
        watchdogTimer = timer
    }

    private func watchdogTick() {
        guard device != nil, config.enabled, accessibilityGranted else { return }
        // Don't interrupt active scrolling or in-flight commands
        guard inFlightPacket == nil, txQueue.isEmpty else { return }
        let now = CFAbsoluteTimeGetCurrent()
        guard now - lastHardwareActivityTime > 3.0 else { return }

        // Skip polling while the user is idle (mouse asleep) to avoid spurious 0x8F broadcasts on the Bolt bus
        let idleSeconds = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .mouseMoved)
        guard idleSeconds < 12.0 else { return }

        if mouseSlot == nil || !featureDiscoveryComplete {
            resync(rediscover: true)
            return
        }

        if let slot = mouseSlot, let idx = featureIndices[Self.featHiResWheel] {
            // Query 0x2121 fn 1 (getWheelMode): if hardware reset to 0x00, handleReport immediately re-applies all!
            enqueueLong(slot: slot, featureIndex: idx, function: 1)
        }
    }

    // MARK: - Device Lifecycle

    private func attachDevice(_ dev: IOHIDDevice) {
        guard device == nil else { return }
        let pid = (IOHIDDeviceGetProperty(dev, kIOHIDProductIDKey as CFString) as? Int) ?? 0
        guard IOHIDDeviceOpen(dev, IOOptionBits(kIOHIDOptionsTypeNone)) == kIOReturnSuccess else {
            Self.logger.error("Failed to open Logitech HID device (PID=0x\(String(pid, radix: 16), privacy: .public))")
            return
        }

        let buf = UnsafeMutableBufferPointer<UInt8>.allocate(capacity: 32)
        buf.initialize(repeating: 0)
        reportBuffer = buf
        device = dev

        transport = switch pid {
        case Self.boltProductID: .bolt
        case Self.unifyingProductID: .unifying
        default: .bluetoothDirect
        }

        if let prodName = IOHIDDeviceGetProperty(dev, kIOHIDProductKey as CFString) as? String,
           transport == .bluetoothDirect, !prodName.isEmpty {
            mouseName = prodName
        }

        let ctx = Unmanaged.passUnretained(self).toOpaque()
        IOHIDDeviceRegisterInputReportCallback(
            dev,
            buf.baseAddress!,
            buf.count,
            { context, _, _, _, _, report, length in
                guard let context, length >= 7 else { return }
                let buffer = UnsafeBufferPointer(start: report, count: length)
                MainActor.assumeIsolated {
                    Unmanaged<HIDPPController>.fromOpaque(context).takeUnretainedValue().handleReport(buffer)
                }
            },
            ctx
        )
        IOHIDDeviceScheduleWithRunLoop(dev, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)

        mouseSlot = nil
        isMouseOnline = false
        featureIndices.removeAll()
        featureDiscoveryComplete = false
        txQueue.removeAll()
        clearInFlight()

        if transport == .bluetoothDirect {
            mouseSlot = 0xFF
            isMouseOnline = true
            startFeatureDiscovery()
        } else {
            discoverReceiverSlots()
        }
        emitStatus()
    }

    private func detachDevice(_ dev: IOHIDDevice) {
        guard let current = device, CFEqual(current, dev) else { return }
        IOHIDDeviceClose(current, IOOptionBits(kIOHIDOptionsTypeNone))
        device = nil
        reportBuffer?.deallocate()
        reportBuffer = nil
        txQueue.removeAll()
        clearInFlight()
        mouseSlot = nil
        isMouseOnline = false
        featureIndices.removeAll()
        featureDiscoveryComplete = false
        emitStatus()
    }

    // MARK: - Discovery & Configuration

    private func discoverReceiverSlots() {
        switch transport {
        case .bolt:
            for slot: UInt8 in 1...6 {
                enqueue(
                    reportID: 0x10,
                    payload: [0x10, 0xFF, 0x83, 0xB5, 0x50 + slot, 0x00, 0x00],
                    kind: .receiverQuery(sub: 0x50 + slot)
                )
                enqueue(
                    reportID: 0x10,
                    payload: [0x10, 0xFF, 0x83, 0xB5, 0x60 + slot, 0x01, 0x00],
                    kind: .receiverQuery(sub: 0x60 + slot)
                )
            }
        case .unifying:
            for slot: UInt8 in 1...6 {
                enqueue(
                    reportID: 0x10,
                    payload: [0x10, 0xFF, 0x83, 0xB5, 0x20 + (slot - 1), 0x00, 0x00],
                    kind: .receiverQuery(sub: 0x20 + (slot - 1))
                )
                enqueue(
                    reportID: 0x10,
                    payload: [0x10, 0xFF, 0x83, 0xB5, 0x40 + (slot - 1), 0x00, 0x00],
                    kind: .receiverQuery(sub: 0x40 + (slot - 1))
                )
            }
        case .bluetoothDirect:
            break
        }
    }

    private func startFeatureDiscovery() {
        guard mouseSlot != nil else { return }
        featureIndices.removeAll()
        resolvedLookupSWs.removeAll()
        featureDiscoveryComplete = false
        discoveryStepIndex = 0
        discoveryRetries = 0
        requestNextFeature()
    }

    private func requestNextFeature() {
        guard let slot = mouseSlot else { return }
        if discoveryStepIndex >= Self.featureLookupSpec.count {
            guard !featureIndices.isEmpty else {
                isMouseOnline = false
                emitStatus()
                return
            }
            featureDiscoveryComplete = true
            Self.logger.notice("Discovered \(self.featureIndices.count) MX Master features on slot \(slot)")
            queryCapabilitiesAndApply()
            return
        }

        let spec = Self.featureLookupSpec[discoveryStepIndex]
        enqueue(
            reportID: 0x11,
            payload: [0x11, slot, 0x00, spec.swID, UInt8(spec.featureID >> 8), UInt8(spec.featureID & 0xFF)],
            kind: .featureLookup(featureID: spec.featureID, swID: spec.swID)
        )
    }

    private func queryCapabilitiesAndApply() {
        guard let slot = mouseSlot else { return }
        if let idx = featureIndices[Self.featHiResWheel] {
            enqueueLong(slot: slot, featureIndex: idx, function: 0) // getWheelCapability
            enqueueLong(slot: slot, featureIndex: idx, function: 3) // getRatchetSwitchState
        }
        if let idx = featureIndices[Self.featThumbWheel] {
            enqueueLong(slot: slot, featureIndex: idx, function: 0) // getThumbwheelInfo
        }
        applyAllSettings()
    }

    private func applyAllSettings() {
        guard mouseSlot != nil, featureDiscoveryComplete else { return }
        if config.enabled {
            applyDPI()
            applySmartShift(ratchet: isRatchetActive)
            applyDiversions(active: accessibilityGranted)
        } else {
            applyDiversions(active: false)
        }
        emitStatus()
    }

    private func applyDPI() {
        guard let slot = mouseSlot, let idx = featureIndices[Self.featAdjustableDPI] else { return }
        let clamped = UInt16(max(200, min(8000, config.dpi)))
        enqueueLong(
            slot: slot,
            featureIndex: idx,
            function: 3, // setSensorDpi
            params: [0x00, UInt8(clamped >> 8), UInt8(clamped & 0xFF)]
        )
    }

    private func applySmartShift(ratchet: Bool) {
        guard let slot = mouseSlot else { return }
        isRatchetActive = ratchet
        let modeByte: UInt8 = ratchet ? WheelPhysicalMode.ratchet.rawValue : WheelPhysicalMode.freespin.rawValue
        let autoDisengage: UInt8 = ratchet ? config.smartShift.rawValue : 0xFF
        let autoDefault: UInt8 = config.smartShift == .off ? 0x09 : config.smartShift.rawValue

        if let idx = featureIndices[Self.featSmartShiftV0] {
            enqueueLong(
                slot: slot,
                featureIndex: idx,
                function: 1,
                params: [modeByte, autoDisengage, autoDefault]
            )
            onRatchetSwitch?(isRatchetActive)
        } else if let idx = featureIndices[Self.featSmartShiftV1] {
            enqueueLong(
                slot: slot,
                featureIndex: idx,
                function: 2,
                params: [modeByte, autoDisengage, 0x00]
            )
            onRatchetSwitch?(isRatchetActive)
        }
    }

    private func applyDiversions(active: Bool) {
        guard let slot = mouseSlot else { return }

        // 1. HiRes Wheel (0x2121): bit 0 = divert, bit 1 = hires (15x on MX Master 3S)
        if let idx = featureIndices[Self.featHiResWheel] {
            let mode: UInt8 = active ? 0x03 : 0x00
            enqueueLong(slot: slot, featureIndex: idx, function: 2, params: [mode])
        }

        // 2. ThumbWheel (0x2150): reportingMode 1 = diverted (120 cpr), 0 = native
        if let idx = featureIndices[Self.featThumbWheel] {
            let mode: UInt8 = active ? 0x01 : 0x00
            enqueueLong(slot: slot, featureIndex: idx, function: 2, params: [mode, 0x00])
        }

        // 3. ReprogControlsV4 (0x1B04): Gesture button, Back/Forward, and Mode-Shift (0x00C4)
        if let idx = featureIndices[Self.featReprogControlsV4] {
            let gestureFlags: UInt8 = (active && config.gestureButtonEnabled) ? 0x33 : 0x22
            enqueueLong(
                slot: slot,
                featureIndex: idx,
                function: 3,
                params: [
                    UInt8(Self.cidGesture >> 8), UInt8(Self.cidGesture & 0xFF),
                    gestureFlags, 0x00, 0x00
                ]
            )

            let divertBackForward = active && config.backForwardMode == .macOSSwipe
            let bfFlags: UInt8 = divertBackForward ? 0x03 : 0x02
            enqueueLong(
                slot: slot,
                featureIndex: idx,
                function: 3,
                params: [
                    UInt8(Self.cidBack >> 8), UInt8(Self.cidBack & 0xFF),
                    bfFlags, 0x00, 0x00
                ]
            )
            enqueueLong(
                slot: slot,
                featureIndex: idx,
                function: 3,
                params: [
                    UInt8(Self.cidForward >> 8), UInt8(Self.cidForward & 0xFF),
                    bfFlags, 0x00, 0x00
                ]
            )

            // Divert Mode-Shift (0x00C4) just like Logi Options+ so toggling Ratchet <-> Free-Spin
            // cleanly coordinates SmartShift and updates our state in lockstep.
            let msFlags: UInt8 = active ? 0x03 : 0x02
            enqueueLong(
                slot: slot,
                featureIndex: idx,
                function: 3,
                params: [
                    UInt8(Self.cidModeShift >> 8), UInt8(Self.cidModeShift & 0xFF),
                    msFlags, 0x00, 0x00
                ]
            )
        }
    }

    private func makeCidReportPacket(slot: UInt8, idx: UInt8, cid: UInt16, flags: UInt8) -> [UInt8] {
        [
            0x11, slot, idx, (3 << 4) | Self.swID,
            UInt8(cid >> 8), UInt8(cid & 0xFF),
            flags, 0x00, 0x00
        ]
    }

    // MARK: - Paced TX Queue

    private func enqueueLong(slot: UInt8, featureIndex: UInt8, function: UInt8, params: [UInt8] = []) {
        var pkt: [UInt8] = [0x11, slot, featureIndex, (function << 4) | Self.swID]
        pkt.append(contentsOf: params)
        enqueue(
            reportID: 0x11,
            payload: pkt,
            kind: .featureCommand(featureIndex: featureIndex, function: function)
        )
    }

    private func enqueue(reportID: UInt8, payload: [UInt8], kind: PacketKind) {
        txQueue.append(QueuedPacket(reportID: reportID, payload: payload, kind: kind))
        pumpQueue()
    }

    private func pumpQueue() {
        guard inFlightPacket == nil, !txQueue.isEmpty, let dev = device else { return }
        let next = txQueue.removeFirst()
        inFlightPacket = next

        if next.reportID == 0x10 {
            sendRawShort(dev: dev, payload: next.payload)
        } else {
            sendRawLong(dev: dev, payload: next.payload)
        }

        let timeoutSec: Double = switch next.kind {
        case .receiverQuery: 0.12
        case .featureLookup: 0.35
        case .featureCommand: 0.25
        }

        let timeout = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.handleInFlightTimeout()
            }
        }
        txTimeoutWork = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + timeoutSec, execute: timeout)
    }

    private func handleInFlightTimeout() {
        guard let timedOut = inFlightPacket else { return }
        clearInFlight()

        if case .featureLookup = timedOut.kind {
            if discoveryRetries < 2 {
                discoveryRetries += 1
                requestNextFeature()
            } else {
                discoveryRetries = 0
                discoveryStepIndex += 1
                requestNextFeature()
            }
            return
        }
        pumpQueue()
    }

    private func advanceQueue() {
        clearInFlight()
        pumpQueue()
    }

    private func clearInFlight() {
        txTimeoutWork?.cancel()
        txTimeoutWork = nil
        inFlightPacket = nil
    }

    private func sendRawShort(dev: IOHIDDevice, payload: [UInt8]) {
        var report = payload
        if report.count < 7 {
            report.append(contentsOf: repeatElement(0, count: 7 - report.count))
        }
        report.withUnsafeBytes { raw in
            _ = IOHIDDeviceSetReport(
                dev,
                kIOHIDReportTypeOutput,
                CFIndex(0x10),
                raw.baseAddress!.assumingMemoryBound(to: UInt8.self),
                7
            )
        }
    }

    private func sendRawLong(dev: IOHIDDevice, payload: [UInt8]) {
        var report = payload
        if report.count < 20 {
            report.append(contentsOf: repeatElement(0, count: 20 - report.count))
        }
        report.withUnsafeBytes { raw in
            _ = IOHIDDeviceSetReport(
                dev,
                kIOHIDReportTypeOutput,
                CFIndex(0x11),
                raw.baseAddress!.assumingMemoryBound(to: UInt8.self),
                20
            )
        }
    }

    // MARK: - Incoming Report Handling

    private func handleReport(_ b: UnsafeBufferPointer<UInt8>) {
        guard b.count >= 7 else { return }
        let reportID = b[0]
        let slot = b[1]

        // 1. Receiver 0xB5 pairing info & name responses (Bolt / Unifying)
        if reportID == 0x11 && slot == 0xFF && b[2] == 0x83 && b[3] == 0xB5 {
            handleReceiverPairingReport(b)
            if case .receiverQuery(let expectedSub) = inFlightPacket?.kind, b[4] == expectedSub {
                advanceQueue()
            }
            return
        }

        // 2. Receiver HID++ 1.0 error (0x8F)
        if reportID == 0x10 && b[2] == 0x8F {
            if slot == 0xFF, case .receiverQuery = inFlightPacket?.kind {
                advanceQueue()
            } else if let ms = mouseSlot, slot == ms {
                let err = b[5]
                if err == 0x09 || err == 0x04 {
                    isMouseOnline = false
                    emitStatus()
                }
                if case .featureLookup = inFlightPacket?.kind {
                    clearInFlight()
                    txQueue.removeAll()
                } else {
                    advanceQueue()
                }
            }
            return
        }

        // 3. Wireless link connect / disconnect notification (0x10, subID 0x41)
        if reportID == 0x10 && b[2] == 0x41 && (1...6).contains(slot) {
            if let ms = mouseSlot, slot == ms {
                let linkLost = (b[4] & 0x40) != 0
                if linkLost {
                    isMouseOnline = false
                    emitStatus()
                } else {
                    isMouseOnline = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                        self?.resync(rediscover: false)
                    }
                }
            } else if mouseSlot == nil {
                discoverReceiverSlots()
            }
            return
        }

        // 4. HID++ 2.0 reports for our mouse slot
        guard reportID == 0x11, let ms = mouseSlot, slot == ms else { return }
        let fIdx = b[2]
        let fn = (b[3] & 0xF0) >> 4
        let sw = b[3] & 0x0F

        // 4a. Async hardware events (sw == 0)
        if sw == 0x00 {
            lastHardwareActivityTime = CFAbsoluteTimeGetCurrent()
            if !isMouseOnline {
                isMouseOnline = true
                emitStatus()
            }
            handleAsyncEvent(featureIndex: fIdx, function: fn, bytes: b)
            return
        }

        // 4b. HID++ 2.0 error response (featureIndex == 0xFF)
        if fIdx == 0xFF {
            let errSW = b[4] & 0x0F
            if case .featureLookup(_, let expectedSW) = inFlightPacket?.kind, errSW == expectedSW {
                clearInFlight()
                discoveryRetries = 0
                discoveryStepIndex += 1
                requestNextFeature()
            } else if errSW == Self.swID {
                advanceQueue()
            }
            return
        }

        // 4c. Root GetFeature replies (tagged by unique per-feature swID 0x01...0x06)
        if fIdx == 0x00 && fn == 0,
           let spec = Self.featureLookupSpec.first(where: { $0.swID == sw }) {
            if !isMouseOnline {
                isMouseOnline = true
                emitStatus()
            }
            let discoveredIdx = b[4]
            if discoveredIdx != 0 {
                featureIndices[spec.featureID] = discoveredIdx
            }
            // Ignore duplicate late replies from earlier timed-out attempts
            if resolvedLookupSWs.insert(sw).inserted {
                if case .featureLookup(_, let expectedSW) = inFlightPacket?.kind, expectedSW == sw {
                    clearInFlight()
                    discoveryRetries = 0
                    discoveryStepIndex += 1
                    requestNextFeature()
                }
            }
            return
        }

        // 4d. Replies to our regular commands (sw == Self.swID)
        guard sw == Self.swID else { return }

        if !isMouseOnline {
            isMouseOnline = true
            emitStatus()
        }

        // Feature capability / watchdog status replies
        if let idx = featureIndices[Self.featHiResWheel], fIdx == idx {
            if fn == 0 {
                let mult = Int(b[4])
                if mult > 0 { wheelMultiplier = mult }
            } else if fn == 1 {
                // Watchdog check: if mouse slept and reset 0x2121 mode back to 0x00, re-apply everything!
                let currentMode = b[4]
                if config.enabled && accessibilityGranted && currentMode != 0x03 {
                    Self.logger.notice("Detected volatile RAM reset on mouse (0x2121=0x\(String(currentMode, radix: 16), privacy: .public)); re-applying config")
                    applyAllSettings()
                }
            } else if fn == 3 {
                isRatchetActive = (b[4] != 0)
                onRatchetSwitch?(isRatchetActive)
                emitStatus()
            }
        } else if let idx = featureIndices[Self.featThumbWheel], fIdx == idx {
            if fn == 0 {
                let divRes = Int((UInt16(b[6]) << 8) | UInt16(b[7]))
                if divRes > 0 { thumbDivertedResolution = divRes }
            }
        }

        if case .featureCommand(let expIdx, let expFn) = inFlightPacket?.kind,
           expIdx == fIdx, expFn == fn {
            advanceQueue()
        }
    }

    private func handleReceiverPairingReport(_ b: UnsafeBufferPointer<UInt8>) {
        let sub = b[4]
        switch transport {
        case .bolt:
            if sub >= 0x51 && sub <= 0x56 {
                let targetSlot = sub - 0x50
                let typeByte = b[5]
                let isLinked = (typeByte & 0x40) == 0
                let rawType = typeByte & 0x0F
                guard isLinked else { return }
                let isMouse = (rawType == 0x02 || rawType == 0x08 || rawType == 0x09)
                if isMouse && mouseSlot == nil {
                    mouseSlot = targetSlot
                    // Clear remaining slot queries except this slot's name query, then start feature discovery
                    txQueue.removeAll { pkt in
                        if case .receiverQuery(let s) = pkt.kind {
                            return s != (0x60 + targetSlot)
                        }
                        return false
                    }
                    startFeatureDiscovery()
                }
            } else if sub >= 0x61 && sub <= 0x66 && b.count >= 8 {
                let targetSlot = sub - 0x60
                guard targetSlot == mouseSlot else { return }
                let nameLen = Int(b[6])
                let end = min(7 + nameLen, b.count)
                if nameLen > 0, end > 7,
                   let name = String(bytes: b[7..<end], encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !name.isEmpty {
                    mouseName = name
                    emitStatus()
                }
            }
        case .unifying:
            if sub >= 0x20 && sub <= 0x25 {
                let targetSlot = (sub - 0x20) + 1
                let deviceType = b[11] & 0x0F
                if (deviceType == 0x02 || deviceType == 0x08) && mouseSlot == nil {
                    mouseSlot = targetSlot
                    txQueue.removeAll { pkt in
                        if case .receiverQuery(let s) = pkt.kind {
                            return s != (0x40 + (targetSlot - 1))
                        }
                        return false
                    }
                    startFeatureDiscovery()
                }
            } else if sub >= 0x40 && sub <= 0x45 && b.count >= 8 {
                let targetSlot = (sub - 0x40) + 1
                guard targetSlot == mouseSlot else { return }
                let nameLen = Int(b[5])
                let end = min(6 + nameLen, b.count)
                if nameLen > 0, end > 6,
                   let name = String(bytes: b[6..<end], encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !name.isEmpty {
                    mouseName = name
                    emitStatus()
                }
            }
        case .bluetoothDirect:
            break
        }
    }

    private func handleAsyncEvent(featureIndex fIdx: UInt8, function fn: UInt8, bytes b: UnsafeBufferPointer<UInt8>) {
        // 1. HiRes Wheel (0x2121)
        if let idx = featureIndices[Self.featHiResWheel], fIdx == idx {
            if fn == 0 && b.count >= 7 {
                let flags = b[4]
                let isHiRes = (flags & 0x10) != 0
                let periods = flags & 0x0F
                let deltaV = Int16(bitPattern: (UInt16(b[5]) << 8) | UInt16(b[6]))
                if deltaV != 0 {
                    onWheelMovement?(deltaV, isHiRes, periods)
                }
            } else if fn == 1 && b.count >= 5 {
                isRatchetActive = (b[4] != 0)
                onRatchetSwitch?(isRatchetActive)
                emitStatus()
            }
            return
        }

        // 2. ThumbWheel (0x2150) — forward ALL packets including status=3 (stop) so scrollPhase=ended fires cleanly!
        if let idx = featureIndices[Self.featThumbWheel], fIdx == idx {
            if fn == 0 && b.count >= 9 {
                let delta = Int16(bitPattern: (UInt16(b[4]) << 8) | UInt16(b[5]))
                let status = b[8]
                if delta != 0 || status == 3 {
                    onThumbWheel?(delta, status)
                }
            }
            return
        }

        // 3. ReprogControlsV4 (0x1B04)
        if let idx = featureIndices[Self.featReprogControlsV4], fIdx == idx {
            if fn == 0 && b.count >= 12 {
                var activeCIDs: Set<UInt16> = []
                for i in stride(from: 4, to: 12, by: 2) {
                    let cid = (UInt16(b[i]) << 8) | UInt16(b[i + 1])
                    if cid == 0 { break }
                    activeCIDs.insert(cid)
                }
                onDivertedButtons?(activeCIDs)
            } else if fn == 1 && b.count >= 8 {
                let dx = Int16(bitPattern: (UInt16(b[4]) << 8) | UInt16(b[5]))
                let dy = Int16(bitPattern: (UInt16(b[6]) << 8) | UInt16(b[7]))
                if dx != 0 || dy != 0 {
                    onDivertedRawXY?(dx, dy)
                }
            }
            return
        }
    }

    private func emitStatus() {
        let status: ConnectionStatus
        if device == nil {
            status = .receiverNotFound
        } else if !isMouseOnline || mouseSlot == nil {
            status = .mouseOffline
        } else if !config.enabled {
            status = .paused(name: mouseName)
        } else if !accessibilityGranted {
            status = .awaitingAccessibility(name: mouseName)
        } else {
            status = .active(name: mouseName, isRatchet: isRatchetActive, dpi: config.dpi)
        }
        onStatusChange?(status)
    }
}
