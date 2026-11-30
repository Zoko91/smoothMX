import Foundation

enum WheelPhysicalMode: UInt8, CaseIterable, Sendable {
    case freespin = 1
    case ratchet = 2

    var label: String {
        switch self {
        case .ratchet: "Ratchet (SmartShift)"
        case .freespin: "Free-Spin"
        }
    }
}

/// Hardware SmartShift `autoDisengage` values (0x2110 / 0x2111).
/// Lower values switch to free-spin more easily; 255 disables auto-shift.
enum SmartShiftSensitivity: UInt8, CaseIterable, Sendable {
    case off = 255
    case low = 32
    case medium = 18
    case high = 9
    case max = 4

    var label: String {
        switch self {
        case .off: "Off (Manual Only)"
        case .low: "Low"
        case .medium: "Medium"
        case .high: "High"
        case .max: "Max"
        }
    }
}

enum ScrollSpeedPreset: Double, CaseIterable, Sendable {
    case slow = 0.70
    case normal = 1.00
    case fast = 1.35
    case veryFast = 1.80

    var label: String {
        switch self {
        case .slow: "Slow"
        case .normal: "Normal"
        case .fast: "Fast"
        case .veryFast: "Very Fast"
        }
    }
}

enum BackForwardMode: String, CaseIterable, Sendable {
    case macOSSwipe = "swipe"
    case nativeButtons = "native"

    var label: String {
        switch self {
        case .macOSSwipe: "macOS Swipe (Universal)"
        case .nativeButtons: "Mouse Buttons 4 / 5"
        }
    }
}

enum ConnectionStatus: Equatable, Sendable {
    case receiverNotFound
    case mouseOffline
    case awaitingAccessibility(name: String)
    case paused(name: String)
    case active(name: String, isRatchet: Bool, dpi: Int)
}

struct MouseConfig: Equatable, Sendable {
    var enabled: Bool = true
    var dpi: Int = 1000
    var wheelMode: WheelPhysicalMode = .ratchet
    var smartShift: SmartShiftSensitivity = .off

    var smoothScroll: Bool = true
    var verticalSpeed: ScrollSpeedPreset = .normal
    var invertVertical: Bool = false       // false = STANDARD (matches Logi Options+ & macOS)

    var smoothThumbWheel: Bool = true
    var horizontalSpeed: ScrollSpeedPreset = .normal
    var invertHorizontal: Bool = false     // false = STANDARD (matches Logi Options+)

    var backForwardMode: BackForwardMode = .macOSSwipe
    var gestureButtonEnabled: Bool = true

    static let supportedDPIs: [Int] = [600, 800, 1000, 1200, 1600, 2000, 2400, 3200, 4000]

    private enum Keys {
        static let enabled = "SmoothMX.enabled"
        static let dpi = "SmoothMX.dpi"
        static let wheelMode = "SmoothMX.wheelMode"
        static let smartShift = "SmoothMX.smartShift"
        static let smoothScroll = "SmoothMX.smoothScroll"
        static let verticalSpeed = "SmoothMX.verticalSpeed"
        static let invertVertical = "SmoothMX.invertVertical"
        static let smoothThumbWheel = "SmoothMX.smoothThumbWheel"
        static let horizontalSpeed = "SmoothMX.horizontalSpeed"
        static let invertHorizontal = "SmoothMX.invertHorizontal"
        static let backForwardMode = "SmoothMX.backForwardMode"
        static let gestureButtonEnabled = "SmoothMX.gestureButtonEnabled"
    }

    static func load(from defaults: UserDefaults = .standard) -> MouseConfig {
        var cfg = MouseConfig()
        if defaults.object(forKey: Keys.enabled) != nil {
            cfg.enabled = defaults.bool(forKey: Keys.enabled)
        }
        let savedDPI = defaults.integer(forKey: Keys.dpi)
        if savedDPI >= 200 && savedDPI <= 8000 {
            cfg.dpi = savedDPI
        }
        if let rawMode = defaults.object(forKey: Keys.wheelMode) as? Int,
           let mode = WheelPhysicalMode(rawValue: UInt8(clamping: rawMode)) {
            cfg.wheelMode = mode
        }
        if let rawShift = defaults.object(forKey: Keys.smartShift) as? Int,
           let shift = SmartShiftSensitivity(rawValue: UInt8(clamping: rawShift)) {
            cfg.smartShift = shift
        }
        if defaults.object(forKey: Keys.smoothScroll) != nil {
            cfg.smoothScroll = defaults.bool(forKey: Keys.smoothScroll)
        }
        if let rawVSpeed = defaults.object(forKey: Keys.verticalSpeed) as? Double,
           let preset = ScrollSpeedPreset(rawValue: rawVSpeed) {
            cfg.verticalSpeed = preset
        }
        if defaults.object(forKey: Keys.invertVertical) != nil {
            cfg.invertVertical = defaults.bool(forKey: Keys.invertVertical)
        }
        if defaults.object(forKey: Keys.smoothThumbWheel) != nil {
            cfg.smoothThumbWheel = defaults.bool(forKey: Keys.smoothThumbWheel)
        }
        if let rawHSpeed = defaults.object(forKey: Keys.horizontalSpeed) as? Double,
           let preset = ScrollSpeedPreset(rawValue: rawHSpeed) {
            cfg.horizontalSpeed = preset
        }
        if defaults.object(forKey: Keys.invertHorizontal) != nil {
            cfg.invertHorizontal = defaults.bool(forKey: Keys.invertHorizontal)
        }
        if let rawBF = defaults.string(forKey: Keys.backForwardMode),
           let bf = BackForwardMode(rawValue: rawBF) {
            cfg.backForwardMode = bf
        }
        if defaults.object(forKey: Keys.gestureButtonEnabled) != nil {
            cfg.gestureButtonEnabled = defaults.bool(forKey: Keys.gestureButtonEnabled)
        }
        return cfg
    }

    func save(to defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: Keys.enabled)
        defaults.set(dpi, forKey: Keys.dpi)
        defaults.set(Int(wheelMode.rawValue), forKey: Keys.wheelMode)
        defaults.set(Int(smartShift.rawValue), forKey: Keys.smartShift)
        defaults.set(smoothScroll, forKey: Keys.smoothScroll)
        defaults.set(verticalSpeed.rawValue, forKey: Keys.verticalSpeed)
        defaults.set(invertVertical, forKey: Keys.invertVertical)
        defaults.set(smoothThumbWheel, forKey: Keys.smoothThumbWheel)
        defaults.set(horizontalSpeed.rawValue, forKey: Keys.horizontalSpeed)
        defaults.set(invertHorizontal, forKey: Keys.invertHorizontal)
        defaults.set(backForwardMode.rawValue, forKey: Keys.backForwardMode)
        defaults.set(gestureButtonEnabled, forKey: Keys.gestureButtonEnabled)
    }
}
