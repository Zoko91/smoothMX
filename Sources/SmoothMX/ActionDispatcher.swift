import CoreGraphics
import Foundation

final class ActionDispatcher {
    private struct HotKey {
        let keyCode: CGKeyCode
        let flags: CGEventFlags
    }

    private enum SymbolicHotKeyID: String {
        case missionControl = "32"
        case appExpose = "33"
        case spaceLeft = "79"
        case spaceRight = "81"
    }

    private var config: MouseConfig
    private var previousCIDs: Set<UInt16> = []

    // Thumb gesture button state (CID 0x00C3)
    private var gestureActive = false
    private var accumX: Int = 0
    private var accumY: Int = 0
    private static let gestureDragThreshold: Double = 45.0

    private let eventSource: CGEventSource?
    private var cachedHotKeys: [SymbolicHotKeyID: HotKey] = [:]
    private var cachedHotKeysModDate: Date?
    var onModeShiftPressed: (() -> Void)?

    init(config: MouseConfig) {
        self.config = config
        self.eventSource = CGEventSource(stateID: .hidSystemState)
    }

    func updateConfig(_ newConfig: MouseConfig) {
        config = newConfig
        if !newConfig.enabled {
            resetState()
        }
    }

    func resetState() {
        previousCIDs.removeAll()
        gestureActive = false
        accumX = 0
        accumY = 0
    }

    // MARK: - HID++ Diverted Button & RawXY Events

    func handleDivertedButtons(_ activeCIDs: Set<UInt16>) {
        guard config.enabled else {
            previousCIDs = activeCIDs
            return
        }

        let pressed = activeCIDs.subtracting(previousCIDs)
        let released = previousCIDs.subtracting(activeCIDs)
        previousCIDs = activeCIDs

        for cid in pressed {
            switch cid {
            case HIDPPController.cidBack:
                if config.backForwardMode == .macOSSwipe {
                    postNavigationSwipe(back: true)
                }
            case HIDPPController.cidForward:
                if config.backForwardMode == .macOSSwipe {
                    postNavigationSwipe(back: false)
                }
            case HIDPPController.cidGesture:
                if config.gestureButtonEnabled {
                    gestureActive = true
                    accumX = 0
                    accumY = 0
                }
            case HIDPPController.cidModeShift:
                onModeShiftPressed?()
            default:
                break
            }
        }

        for cid in released {
            if cid == HIDPPController.cidGesture && gestureActive {
                gestureActive = false
                completeWindowNavigationGesture()
            }
        }
    }

    func handleDivertedRawXY(dx: Int16, dy: Int16) {
        guard config.enabled, gestureActive else { return }
        accumX += Int(dx)
        accumY += Int(dy)
    }

    // MARK: - Window Navigation Gesture (matches Logi Options+ window_navigation)

    private func completeWindowNavigationGesture() {
        let x = Double(accumX)
        let y = Double(accumY)
        let distance = hypot(x, y)

        if distance < Self.gestureDragThreshold {
            // Simple click on thumb gesture button -> Mission Control
            triggerSystemAction(.missionControl)
            return
        }

        if abs(x) > abs(y) {
            // Horizontal drag -> Switch Desktop Left / Right
            if x < 0 {
                triggerSystemAction(.spaceLeft)
            } else {
                triggerSystemAction(.spaceRight)
            }
        } else {
            // Vertical drag -> Up = Mission Control, Down = App Exposé
            if y < 0 {
                triggerSystemAction(.missionControl)
            } else {
                triggerSystemAction(.appExpose)
            }
        }
    }

    // MARK: - System Event Synthesis

    /// Posts a native macOS Navigation Swipe event (NSEvent.EventType.swipe),
    /// matching Logi Options+ OSX_GESTURE_BACK / OSX_GESTURE_FORWARD.
    /// Completely keyboard-layout-independent (works identically on French AZERTY & US QWERTY).
    private func postNavigationSwipe(back: Bool) {
        guard let gestureType = CGEventType(rawValue: 29),
              let hidTypeField = CGEventField(rawValue: 110),
              let directionField = CGEventField(rawValue: 115),
              let event = CGEvent(source: eventSource) else {
            return
        }
        event.type = gestureType
        event.setIntegerValueField(hidTypeField, value: 16)          // kIOHIDEventTypeNavigationSwipe
        event.setIntegerValueField(directionField, value: back ? 4 : 8) // 4 -> deltaX +1.0 (Back), 8 -> -1.0 (Forward)
        event.post(tap: .cghidEventTap)
    }

    private func triggerSystemAction(_ action: SymbolicHotKeyID) {
        let hotkey = resolveSymbolicHotKey(action)
        postKeyPress(keyCode: hotkey.keyCode, flags: hotkey.flags)
    }

    private func resolveSymbolicHotKey(_ id: SymbolicHotKeyID) -> HotKey {
        let plistURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Preferences/com.apple.symbolichotkeys.plist")

        let modDate = (try? plistURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        if modDate != cachedHotKeysModDate {
            cachedHotKeys.removeAll(keepingCapacity: true)
            cachedHotKeysModDate = modDate
            if let data = try? Data(contentsOf: plistURL),
               let root = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
               let hotkeys = root["AppleSymbolicHotKeys"] as? [String: Any] {
                for keyID in [SymbolicHotKeyID.missionControl, .appExpose, .spaceLeft, .spaceRight] {
                    if let entry = hotkeys[keyID.rawValue] as? [String: Any],
                       (entry["enabled"] as? Bool) == true,
                       let value = entry["value"] as? [String: Any],
                       let params = value["parameters"] as? [Int],
                       params.count >= 3 {
                        let keyCode = CGKeyCode(params[1])
                        let rawMods = UInt64(bitPattern: Int64(params[2]))
                        var flags = CGEventFlags()
                        if (rawMods & 0x00020000) != 0 { flags.insert(.maskShift) }
                        if (rawMods & 0x00040000) != 0 { flags.insert(.maskControl) }
                        if (rawMods & 0x00080000) != 0 { flags.insert(.maskAlternate) }
                        if (rawMods & 0x00100000) != 0 { flags.insert(.maskCommand) }
                        cachedHotKeys[keyID] = HotKey(keyCode: keyCode, flags: flags)
                    }
                }
            }
        }

        if let cached = cachedHotKeys[id] {
            return cached
        }

        return switch id {
        case .missionControl: HotKey(keyCode: 126, flags: .maskControl) // Ctrl + Up
        case .appExpose:      HotKey(keyCode: 125, flags: .maskControl) // Ctrl + Down
        case .spaceLeft:      HotKey(keyCode: 123, flags: .maskControl) // Ctrl + Left
        case .spaceRight:     HotKey(keyCode: 124, flags: .maskControl) // Ctrl + Right
        }
    }

    private func postKeyPress(keyCode: CGKeyCode, flags: CGEventFlags) {
        guard let down = CGEvent(keyboardEventSource: eventSource, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: eventSource, virtualKey: keyCode, keyDown: false) else {
            return
        }
        down.flags = flags
        up.flags = flags
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }
}
