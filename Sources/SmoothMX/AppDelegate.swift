import AppKit
import ApplicationServices

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var config = MouseConfig.load()
    private var statusBar: StatusBarController?
    private var hidController: HIDPPController?
    private var scrollEngine: SmoothScrollEngine?
    private var actionDispatcher: ActionDispatcher?

    private var accessibilityPollTimer: Timer?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var activityToken: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Prevent App Nap from throttling HID++ wheel & button callbacks
        // while still allowing display sleep, idle system sleep, and low idle power draw.
        activityToken = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep],
            reason: "Receive Logitech MX Master HID++ scroll and gesture events"
        )

        let trusted = AXIsProcessTrusted()
        let scroll = SmoothScrollEngine(config: config)
        let dispatcher = ActionDispatcher(config: config)
        let hid = HIDPPController(config: config, accessibilityGranted: trusted)

        dispatcher.onModeShiftPressed = { [weak hid] in
            hid?.toggleRatchetMode()
        }

        let bar = StatusBarController(
            initialConfig: config,
            onConfigChange: { [weak self] newConfig in
                self?.applyConfigChange(newConfig)
            },
            onSyncNow: { [weak hid] in
                hid?.resync(rediscover: true)
            },
            onRequestAccessibility: { [weak self] in
                self?.promptAccessibilityPermission()
            }
        )

        hid.onWheelMovement = { [weak scroll, weak hid] delta, isHiRes, periods in
            if let mult = hid?.wheelMultiplier {
                scroll?.setWheelMultiplier(mult)
            }
            scroll?.handleVerticalWheel(delta: delta, isHiRes: isHiRes, periods: periods)
        }

        hid.onRatchetSwitch = { [weak scroll] isRatchet in
            scroll?.setRatchetActive(isRatchet)
        }

        hid.onThumbWheel = { [weak scroll] delta, status in
            scroll?.handleThumbWheel(delta: delta, status: status)
        }

        hid.onDivertedButtons = { [weak dispatcher] activeCIDs in
            dispatcher?.handleDivertedButtons(activeCIDs)
        }

        hid.onDivertedRawXY = { [weak dispatcher] dx, dy in
            dispatcher?.handleDivertedRawXY(dx: dx, dy: dy)
        }

        hid.onStatusChange = { [weak self] status in
            guard let self else { return }
            self.statusBar?.update(status: status, config: self.config)
        }

        self.scrollEngine = scroll
        self.actionDispatcher = dispatcher
        self.hidController = hid
        self.statusBar = bar

        // Re-apply hardware settings after sleep/wake
        let wsCenter = NSWorkspace.shared.notificationCenter
        let wakeEvents: [NSNotification.Name] = [
            NSWorkspace.didWakeNotification,
            NSWorkspace.screensDidWakeNotification
        ]
        workspaceObservers = wakeEvents.map { name in
            wsCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                        self?.hidController?.resync(rediscover: false)
                    }
                }
            }
        }

        // If Accessibility isn't granted yet, register/prompt once via macOS and watch gently until granted
        if !trusted {
            promptAccessibilityPermission(openSettings: false)
            startAccessibilityWatch()
        }
    }

    private func applyConfigChange(_ newConfig: MouseConfig) {
        config = newConfig
        scrollEngine?.updateConfig(newConfig)
        actionDispatcher?.updateConfig(newConfig)
        hidController?.updateConfig(newConfig)
    }

    private func promptAccessibilityPermission(openSettings: Bool = true) {
        let key = "AXTrustedCheckOptionPrompt" as CFString
        let options = [key: kCFBooleanTrue!] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)

        if openSettings,
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
        startAccessibilityWatch()
    }

    private func startAccessibilityWatch() {
        guard accessibilityPollTimer == nil else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if AXIsProcessTrusted() {
                    self.accessibilityPollTimer?.invalidate()
                    self.accessibilityPollTimer = nil
                    self.hidController?.setAccessibilityGranted(true)
                }
            }
        }
        timer.tolerance = 0.5
        accessibilityPollTimer = timer
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        hidController?.resync(rediscover: false)
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        accessibilityPollTimer?.invalidate()
        accessibilityPollTimer = nil

        scrollEngine?.stopAndClear()
        actionDispatcher?.resetState()

        let wsCenter = NSWorkspace.shared.notificationCenter
        for observer in workspaceObservers {
            wsCenter.removeObserver(observer)
        }
        workspaceObservers.removeAll()

        if let token = activityToken {
            ProcessInfo.processInfo.endActivity(token)
            activityToken = nil
        }

        // Cleanly restore mouse to 100% native hardware mode on exit
        hidController?.stopAndRestoreNative()
    }
}
