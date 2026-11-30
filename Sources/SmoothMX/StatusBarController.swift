import AppKit
import ApplicationServices
import ServiceManagement

final class StatusBarController: NSObject, NSMenuDelegate {
    private var statusItem: NSStatusItem?
    private let menu = NSMenu()

    private let onConfigChange: (MouseConfig) -> Void
    private let onSyncNow: () -> Void
    private let onRequestAccessibility: () -> Void

    private var config: MouseConfig
    private var status: ConnectionStatus = .receiverNotFound

    private let iconActive: NSImage?
    private let iconInactive: NSImage?
    private let iconWarning: NSImage?

    private static let legacyLaunchAgentURL: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/LaunchAgents/com.smoothmx.app.plist")

    init(
        initialConfig: MouseConfig,
        onConfigChange: @escaping (MouseConfig) -> Void,
        onSyncNow: @escaping () -> Void,
        onRequestAccessibility: @escaping () -> Void
    ) {
        self.config = initialConfig
        self.onConfigChange = onConfigChange
        self.onSyncNow = onSyncNow
        self.onRequestAccessibility = onRequestAccessibility

        let symConfig = NSImage.SymbolConfiguration(pointSize: 13.5, weight: .medium)
        let active = NSImage(systemSymbolName: "computermouse.fill", accessibilityDescription: "SmoothMX Active")?
            .withSymbolConfiguration(symConfig)
        active?.isTemplate = true
        self.iconActive = active

        let inactive = NSImage(systemSymbolName: "computermouse", accessibilityDescription: "SmoothMX Inactive")?
            .withSymbolConfiguration(symConfig)
        inactive?.isTemplate = true
        self.iconInactive = inactive

        let warning = NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: "SmoothMX Needs Permission")?
            .withSymbolConfiguration(symConfig)
        warning?.isTemplate = true
        self.iconWarning = warning

        super.init()

        migrateLegacyLaunchAgentIfNeeded()
        self.menu.delegate = self
        renderIcon()
    }

    private func migrateLegacyLaunchAgentIfNeeded() {
        let fm = FileManager.default
        let url = Self.legacyLaunchAgentURL
        guard fm.fileExists(atPath: url.path) else { return }
        try? SMAppService.mainApp.register()
        try? fm.removeItem(at: url)
    }

    func update(status: ConnectionStatus, config: MouseConfig) {
        self.status = status
        self.config = config
        renderIcon()
    }

    private func renderIcon() {
        switch status {
        case .receiverNotFound, .mouseOffline:
            if let existing = statusItem {
                NSStatusBar.system.removeStatusItem(existing)
                statusItem = nil
            }
            return
        case .active, .awaitingAccessibility, .paused:
            break
        }

        let item: NSStatusItem
        if let existing = statusItem {
            item = existing
        } else {
            let created = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
            created.menu = menu
            statusItem = created
            item = created
        }

        guard let button = item.button else { return }
        switch status {
        case .active:
            button.image = iconActive
            button.alphaValue = 1.0
        case .awaitingAccessibility:
            button.image = iconWarning ?? iconInactive
            button.alphaValue = 1.0
        case .paused:
            button.image = iconInactive
            button.alphaValue = 0.65
        case .receiverNotFound, .mouseOffline:
            break
        }
    }

    // MARK: - NSMenuDelegate

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        let statusText: String = switch status {
        case .receiverNotFound:
            "MX Master — Receiver Not Found"
        case .mouseOffline:
            "MX Master — Offline / Asleep"
        case .awaitingAccessibility(let name):
            "\(name) — Needs Accessibility"
        case .paused(let name):
            "\(name) — Paused (Native Mode)"
        case .active(let name, let isRatchet, let dpi):
            "\(name) — \(isRatchet ? "Ratchet" : "Free-Spin") · \(dpi) DPI"
        }

        let header = NSMenuItem(title: statusText, action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)

        if case .awaitingAccessibility = status {
            let grant = NSMenuItem(
                title: "Grant Accessibility Permission…",
                action: #selector(handleRequestAccessibility),
                keyEquivalent: ""
            )
            grant.target = self
            menu.addItem(grant)
        }

        menu.addItem(.separator())

        // Master Enable / Pause
        let enabledItem = NSMenuItem(title: "Enabled", action: #selector(toggleEnabled), keyEquivalent: "")
        enabledItem.target = self
        enabledItem.state = config.enabled ? .on : .off
        menu.addItem(enabledItem)

        let smoothItem = NSMenuItem(title: "Smooth Scroll", action: #selector(toggleSmoothScroll), keyEquivalent: "")
        smoothItem.target = self
        smoothItem.state = config.smoothScroll ? .on : .off
        menu.addItem(smoothItem)

        menu.addItem(.separator())

        // Submenus
        menu.addItem(buildScrollWheelSubmenu())
        menu.addItem(buildThumbWheelSubmenu())
        menu.addItem(buildSmartShiftSubmenu())
        menu.addItem(buildDPISubmenu())
        menu.addItem(buildButtonsSubmenu())

        menu.addItem(.separator())

        let syncItem = NSMenuItem(title: "Sync Hardware Now", action: #selector(handleSyncNow), keyEquivalent: "r")
        syncItem.target = self
        menu.addItem(syncItem)

        let launchItem = NSMenuItem(title: "Launch at Login", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        launchItem.target = self
        launchItem.state = isLaunchAtLoginEnabled ? .on : .off
        menu.addItem(launchItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit SmoothMX", action: #selector(handleQuit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    private func buildScrollWheelSubmenu() -> NSMenuItem {
        let item = NSMenuItem(title: "Scroll Wheel", action: nil, keyEquivalent: "")
        let sub = NSMenu()

        let speedHeader = NSMenuItem(title: "Speed", action: nil, keyEquivalent: "")
        speedHeader.isEnabled = false
        sub.addItem(speedHeader)

        for preset in ScrollSpeedPreset.allCases {
            let entry = NSMenuItem(title: preset.label, action: #selector(selectVerticalSpeed(_:)), keyEquivalent: "")
            entry.target = self
            entry.representedObject = preset.rawValue
            entry.state = (config.verticalSpeed == preset) ? .on : .off
            sub.addItem(entry)
        }

        sub.addItem(.separator())

        let invert = NSMenuItem(title: "Natural Direction (Invert)", action: #selector(toggleInvertVertical), keyEquivalent: "")
        invert.target = self
        invert.state = config.invertVertical ? .on : .off
        sub.addItem(invert)

        item.submenu = sub
        return item
    }

    private func buildThumbWheelSubmenu() -> NSMenuItem {
        let item = NSMenuItem(title: "Thumb Wheel (Horizontal)", action: nil, keyEquivalent: "")
        let sub = NSMenu()

        let smooth = NSMenuItem(title: "Smooth Horizontal Scroll", action: #selector(toggleSmoothThumb), keyEquivalent: "")
        smooth.target = self
        smooth.state = config.smoothThumbWheel ? .on : .off
        sub.addItem(smooth)

        sub.addItem(.separator())

        let speedHeader = NSMenuItem(title: "Speed", action: nil, keyEquivalent: "")
        speedHeader.isEnabled = false
        sub.addItem(speedHeader)

        for preset in ScrollSpeedPreset.allCases {
            let entry = NSMenuItem(title: preset.label, action: #selector(selectHorizontalSpeed(_:)), keyEquivalent: "")
            entry.target = self
            entry.representedObject = preset.rawValue
            entry.state = (config.horizontalSpeed == preset) ? .on : .off
            sub.addItem(entry)
        }

        sub.addItem(.separator())

        let invert = NSMenuItem(title: "Invert Horizontal Direction", action: #selector(toggleInvertHorizontal), keyEquivalent: "")
        invert.target = self
        invert.state = config.invertHorizontal ? .on : .off
        sub.addItem(invert)

        item.submenu = sub
        return item
    }

    private func buildSmartShiftSubmenu() -> NSMenuItem {
        let item = NSMenuItem(title: "SmartShift & MagSpeed", action: nil, keyEquivalent: "")
        let sub = NSMenu()

        let modeHeader = NSMenuItem(title: "Default Wheel Mode", action: nil, keyEquivalent: "")
        modeHeader.isEnabled = false
        sub.addItem(modeHeader)

        for mode in [WheelPhysicalMode.ratchet, WheelPhysicalMode.freespin] {
            let entry = NSMenuItem(title: mode.label, action: #selector(selectWheelMode(_:)), keyEquivalent: "")
            entry.target = self
            entry.tag = Int(mode.rawValue)
            entry.state = (config.wheelMode == mode) ? .on : .off
            sub.addItem(entry)
        }

        sub.addItem(.separator())

        let sensHeader = NSMenuItem(title: "Auto-Shift Sensitivity", action: nil, keyEquivalent: "")
        sensHeader.isEnabled = false
        sub.addItem(sensHeader)

        for sens in SmartShiftSensitivity.allCases {
            let entry = NSMenuItem(title: sens.label, action: #selector(selectSmartShift(_:)), keyEquivalent: "")
            entry.target = self
            entry.tag = Int(sens.rawValue)
            entry.state = (config.smartShift == sens) ? .on : .off
            sub.addItem(entry)
        }

        item.submenu = sub
        return item
    }

    private func buildDPISubmenu() -> NSMenuItem {
        let item = NSMenuItem(title: "Pointer DPI (\(config.dpi))", action: nil, keyEquivalent: "")
        let sub = NSMenu()

        for dpi in MouseConfig.supportedDPIs {
            let label = dpi == 1000 ? "1000 DPI (Default)" : "\(dpi) DPI"
            let entry = NSMenuItem(title: label, action: #selector(selectDPI(_:)), keyEquivalent: "")
            entry.target = self
            entry.tag = dpi
            entry.state = (config.dpi == dpi) ? .on : .off
            sub.addItem(entry)
        }

        item.submenu = sub
        return item
    }

    private func buildButtonsSubmenu() -> NSMenuItem {
        let item = NSMenuItem(title: "Buttons & Gestures", action: nil, keyEquivalent: "")
        let sub = NSMenu()

        let gesture = NSMenuItem(title: "Thumb Gesture Button (Window Nav)", action: #selector(toggleGestureButton), keyEquivalent: "")
        gesture.target = self
        gesture.state = config.gestureButtonEnabled ? .on : .off
        sub.addItem(gesture)

        sub.addItem(.separator())

        let bfHeader = NSMenuItem(title: "Side Back / Forward Buttons", action: nil, keyEquivalent: "")
        bfHeader.isEnabled = false
        sub.addItem(bfHeader)

        for mode in BackForwardMode.allCases {
            let entry = NSMenuItem(title: mode.label, action: #selector(selectBackForwardMode(_:)), keyEquivalent: "")
            entry.target = self
            entry.representedObject = mode.rawValue
            entry.state = (config.backForwardMode == mode) ? .on : .off
            sub.addItem(entry)
        }

        item.submenu = sub
        return item
    }

    // MARK: - Actions

    private func mutateConfig(_ body: (inout MouseConfig) -> Void) {
        body(&config)
        config.save()
        onConfigChange(config)
    }

    @objc private func toggleEnabled() {
        mutateConfig { $0.enabled.toggle() }
    }

    @objc private func toggleSmoothScroll() {
        mutateConfig { $0.smoothScroll.toggle() }
    }

    @objc private func selectVerticalSpeed(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? Double,
              let preset = ScrollSpeedPreset(rawValue: raw) else { return }
        mutateConfig { $0.verticalSpeed = preset }
    }

    @objc private func toggleInvertVertical() {
        mutateConfig { $0.invertVertical.toggle() }
    }

    @objc private func toggleSmoothThumb() {
        mutateConfig { $0.smoothThumbWheel.toggle() }
    }

    @objc private func selectHorizontalSpeed(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? Double,
              let preset = ScrollSpeedPreset(rawValue: raw) else { return }
        mutateConfig { $0.horizontalSpeed = preset }
    }

    @objc private func toggleInvertHorizontal() {
        mutateConfig { $0.invertHorizontal.toggle() }
    }

    @objc private func selectWheelMode(_ sender: NSMenuItem) {
        guard let mode = WheelPhysicalMode(rawValue: UInt8(clamping: sender.tag)) else { return }
        mutateConfig { $0.wheelMode = mode }
    }

    @objc private func selectSmartShift(_ sender: NSMenuItem) {
        guard let sens = SmartShiftSensitivity(rawValue: UInt8(clamping: sender.tag)) else { return }
        mutateConfig { $0.smartShift = sens }
    }

    @objc private func selectDPI(_ sender: NSMenuItem) {
        mutateConfig { $0.dpi = sender.tag }
    }

    @objc private func toggleGestureButton() {
        mutateConfig { $0.gestureButtonEnabled.toggle() }
    }

    @objc private func selectBackForwardMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let mode = BackForwardMode(rawValue: raw) else { return }
        mutateConfig { $0.backForwardMode = mode }
    }

    @objc private func handleSyncNow() {
        onSyncNow()
    }

    @objc private func handleRequestAccessibility() {
        onRequestAccessibility()
    }

    private var isLaunchAtLoginEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    @objc private func toggleLaunchAtLogin() {
        let service = SMAppService.mainApp
        if service.status == .enabled {
            try? service.unregister()
        } else {
            try? service.register()
        }
        // Ensure no legacy LaunchAgent plist remains
        try? FileManager.default.removeItem(at: Self.legacyLaunchAgentURL)
    }

    @objc private func handleQuit() {
        NSApp.terminate(nil)
    }
}
