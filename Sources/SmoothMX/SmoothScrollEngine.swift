import AppKit
import CoreGraphics
import Foundation
import QuartzCore

/// Scroll physics engine calibrated directly against Logi Options+ on MX Master 3S:
/// - Vertical (0x2121 HiResWheel, 15x optical encoder @ 125Hz):
///   Direct 1:1 optical-rate pixel events (`cont=1, ph=0, mom=0`) with the exact measured
///   Logi Options+ velocity curve (`1.0 px/unit` slow precision -> `6.85 px/unit` fast / MagSpeed free-spin),
///   giving zero-latency finger-stop in magnetic mode and crisp 5-microstep glide per ratchet detent.
/// - Horizontal (0x2150 ThumbWheel, 120 cpr):
///   Exact `5.65 px/unit` scale emitted on a 60 Hz (`16 ms`) cadence with native macOS scroll phases
///   (`ph=1` began -> `ph=2` changed -> `ph=4` ended on hardware stop `status=3`).
/// - 0.0% CPU when idle (timer runs strictly during active horizontal thumb wheel motion).
final class SmoothScrollEngine {
    private static let scrollPhaseField = CGEventField(rawValue: 99)!
    private static let momentumPhaseField = CGEventField(rawValue: 123)!

    private var config: MouseConfig
    private var wheelMultiplier: Int = 15

    // Vertical state (direct 125 Hz HiRes pipeline)
    private var lastVerticalTime: CFTimeInterval = 0
    private var verticalVelocityUnitsPerSec: Double = 0
    private var verticalSubpixel: Double = 0
    private var verticalDiscreteAccum: Double = 0

    // Horizontal thumb wheel state (60 Hz phased pipeline)
    private var thumbRemainingX: Double = 0
    private var thumbSubpixelX: Double = 0
    private var thumbGestureActive: Bool = false
    private var thumbPhaseBeganSent: Bool = false
    private var lastThumbPacketTime: CFTimeInterval = 0
    private var thumbTicker: DispatchSourceTimer?
    private var lastThumbTickTime: CFTimeInterval = 0

    private let eventSource: CGEventSource?

    // Calibrated constants for MX Master 3 / 3S HiRes optical encoder
    static let slowGainPxPerUnit: Double = 1.00
    static let fastGainPxPerUnit: Double = 6.85
    static let rampStartUnitsPerSec: Double = 140.0
    static let rampEndUnitsPerSec: Double = 520.0

    static let thumbPxPerUnit: Double = 5.65
    private static let thumbTauSeconds: Double = 0.016
    private static let thumbIdleEndSeconds: Double = 0.250   // End on hardware status=3, not brief pauses

    static func verticalGain(velocityUnitsPerSec: Double) -> Double {
        let t = max(0.0, min(1.0, (velocityUnitsPerSec - rampStartUnitsPerSec)
            / (rampEndUnitsPerSec - rampStartUnitsPerSec)))
        let smoothT = t * t * (3.0 - 2.0 * t)
        return slowGainPxPerUnit + smoothT * (fastGainPxPerUnit - slowGainPxPerUnit)
    }

    init(config: MouseConfig) {
        self.config = config
        self.eventSource = CGEventSource(stateID: .hidSystemState)
    }

    func updateConfig(_ newConfig: MouseConfig) {
        self.config = newConfig
        if !newConfig.enabled {
            stopAndClear()
        }
    }

    func setWheelMultiplier(_ multiplier: Int) {
        if multiplier > 0 {
            wheelMultiplier = multiplier
        }
    }

    func setRatchetActive(_ isRatchet: Bool) {
        // Reset velocity cleanly on physical mode transition
        verticalVelocityUnitsPerSec = 0
        verticalSubpixel = 0
        _ = isRatchet
    }

    func stopAndClear() {
        if thumbPhaseBeganSent {
            postScrollEvent(deltaY: 0, deltaX: 0, phase: 4)
        }
        thumbTicker?.cancel()
        thumbTicker = nil
        thumbRemainingX = 0
        thumbSubpixelX = 0
        thumbGestureActive = false
        thumbPhaseBeganSent = false
        verticalVelocityUnitsPerSec = 0
        verticalSubpixel = 0
        verticalDiscreteAccum = 0
    }

    // MARK: - Vertical Wheel (0x2121 HiResWheel — 125 Hz Optical Direct)

    func handleVerticalWheel(delta: Int16, isHiRes: Bool, periods: UInt8) {
        guard config.enabled, delta != 0 else { return }

        let now = CACurrentMediaTime()
        let rawUnits = Double(delta) * (isHiRes ? 1.0 : Double(wheelMultiplier))
        let sign: Double = config.invertVertical ? -1.0 : 1.0

        // Non-smooth discrete line fallback (if user turns Smooth Scroll OFF in menu)
        if !config.smoothScroll {
            verticalDiscreteAccum += (rawUnits / Double(wheelMultiplier)) * sign
            let lines = Int32(verticalDiscreteAccum.rounded(.towardZero))
            if lines != 0 {
                verticalDiscreteAccum -= Double(lines)
                let scaledLines = Int32((Double(lines) * 3.0 * config.verticalSpeed.rawValue).rounded())
                postDiscreteLineScroll(linesY: scaledLines != 0 ? scaledLines : lines)
            }
            return
        }

        // Update angular velocity in raw hi-res units/sec
        let dt = now - lastVerticalTime
        lastVerticalTime = now

        if dt > 0.14 || dt <= 0 {
            // Fresh scroll gesture starts at low precision gain (Logi: first dv=-2 -> pt=-2)
            verticalVelocityUnitsPerSec = abs(rawUnits) / 0.030
            verticalSubpixel = 0
        } else {
            let clampedDt = max(0.006, dt)
            let instantVel = abs(rawUnits) / clampedDt
            // Fast upward tracking so flicks & MagSpeed free-spin reach 6.85 px/unit within 2-3 packets
            let alpha = instantVel > verticalVelocityUnitsPerSec ? 0.55 : 0.35
            verticalVelocityUnitsPerSec = verticalVelocityUnitsPerSec * (1.0 - alpha) + instantVel * alpha
        }

        // Smoothstep ramp from 1.00 px/unit (precision) to 6.85 px/unit (fast / free-spin)
        let gain = Self.verticalGain(velocityUnitsPerSec: verticalVelocityUnitsPerSec)

        let pixels = rawUnits * gain * config.verticalSpeed.rawValue * sign
        verticalSubpixel += pixels
        let emitY = Int32(verticalSubpixel.rounded(.towardZero))
        if emitY != 0 {
            verticalSubpixel -= Double(emitY)
            postScrollEvent(deltaY: emitY, deltaX: 0, phase: 0)
        }
    }

    // MARK: - Horizontal Thumb Wheel (0x2150 — 60 Hz Phased Continuous Scroll)

    func handleThumbWheel(delta: Int16, status: UInt8) {
        guard config.enabled else { return }

        let now = CACurrentMediaTime()

        // Hardware stop (status == 3): flush remaining pixels and send phase=4 (ended)
        if status == 3 && delta == 0 {
            finishThumbGesture()
            return
        }

        guard delta != 0 else { return }
        lastThumbPacketTime = now
        thumbGestureActive = true

        // HID++ 0x2150 STANDARD: negative raw delta scrolls left-to-right content (positive CGEvent wheel2)
        let sign: Double = config.invertHorizontal ? 1.0 : -1.0
        let pixels = Double(delta) * Self.thumbPxPerUnit * config.horizontalSpeed.rawValue * sign

        if !config.smoothThumbWheel {
            thumbSubpixelX += pixels
            let emitX = Int32(thumbSubpixelX.rounded(.towardZero))
            if emitX != 0 {
                thumbSubpixelX -= Double(emitX)
                let phase: Int64 = thumbPhaseBeganSent ? 2 : 1
                thumbPhaseBeganSent = true
                postScrollEvent(deltaY: 0, deltaX: emitX, phase: phase)
            }
            return
        }

        // Instant direction reversal cancellation
        if (pixels > 0 && thumbRemainingX < 0) || (pixels < 0 && thumbRemainingX > 0) {
            thumbRemainingX = 0
            thumbSubpixelX = 0
        }

        thumbRemainingX += pixels
        ensureThumbTickerRunning()
    }

    private func ensureThumbTickerRunning() {
        guard thumbTicker == nil else { return }
        lastThumbTickTime = CACurrentMediaTime()

        // 60 Hz (16.67 ms) matches Logi Options+ thumb wheel cadence exactly
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
        timer.schedule(deadline: .now(), repeating: .nanoseconds(16_666_667), leeway: .nanoseconds(0))
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.thumbTick()
            }
        }
        thumbTicker = timer
        timer.resume()
    }

    private func thumbTick() {
        let now = CACurrentMediaTime()
        let dt = min(0.05, max(0.004, now - lastThumbTickTime))
        lastThumbTickTime = now

        let idleTime = now - lastThumbPacketTime
        let shouldEnd = !thumbGestureActive || idleTime >= Self.thumbIdleEndSeconds

        var emitX: Int32 = 0
        if abs(thumbRemainingX) > 0.2 {
            let step: Double
            if shouldEnd || abs(thumbRemainingX) < 0.8 {
                step = thumbRemainingX
                thumbRemainingX = 0
            } else {
                let factor = 1.0 - exp(-dt / Self.thumbTauSeconds)
                step = thumbRemainingX * factor
                thumbRemainingX -= step
            }
            thumbSubpixelX += step
            emitX = Int32(thumbSubpixelX.rounded(.towardZero))
            thumbSubpixelX -= Double(emitX)
        } else {
            thumbRemainingX = 0
            thumbSubpixelX = 0
        }

        if shouldEnd && thumbRemainingX == 0 {
            if thumbPhaseBeganSent {
                postScrollEvent(deltaY: 0, deltaX: emitX, phase: 4) // NSEvent.Phase.ended
            } else if emitX != 0 {
                postScrollEvent(deltaY: 0, deltaX: emitX, phase: 1)
                postScrollEvent(deltaY: 0, deltaX: 0, phase: 4)
            }
            thumbGestureActive = false
            thumbPhaseBeganSent = false
            thumbTicker?.cancel()
            thumbTicker = nil
            return
        }

        if emitX != 0 {
            if !thumbPhaseBeganSent && abs(emitX) < 3 && !shouldEnd {
                // Accumulate initial 1-2px into next tick so ph=1 starts with a clean, noticeable impulse
                thumbSubpixelX += Double(emitX)
                return
            }
            let phase: Int64 = thumbPhaseBeganSent ? 2 : 1 // began (1) -> changed (2)
            thumbPhaseBeganSent = true
            postScrollEvent(deltaY: 0, deltaX: emitX, phase: phase)
        }
    }

    private func finishThumbGesture() {
        thumbGestureActive = false
        if thumbTicker != nil {
            // Let next tick (or immediate flush) emit final pixels + phase=4
            thumbTick()
        } else if thumbPhaseBeganSent {
            postScrollEvent(deltaY: 0, deltaX: 0, phase: 4)
            thumbPhaseBeganSent = false
        }
    }

    // MARK: - CGEvent Posting

    private func postScrollEvent(deltaY: Int32, deltaX: Int32, phase: Int64) {
        guard let event = CGEvent(
            scrollWheelEvent2Source: eventSource,
            units: .pixel,
            wheelCount: 2,
            wheel1: deltaY,
            wheel2: deltaX,
            wheel3: 0
        ) else {
            return
        }

        event.setIntegerValueField(Self.scrollPhaseField, value: phase)
        event.setIntegerValueField(Self.momentumPhaseField, value: 0)

        let modifiers = CGEventSource.flagsState(.combinedSessionState)
        let relevantMask: CGEventFlags = [.maskCommand, .maskShift, .maskAlternate, .maskControl]
        event.flags = modifiers.intersection(relevantMask)
        event.post(tap: .cghidEventTap)
    }

    private func postDiscreteLineScroll(linesY: Int32) {
        guard let event = CGEvent(
            scrollWheelEvent2Source: eventSource,
            units: .line,
            wheelCount: 1,
            wheel1: linesY,
            wheel2: 0,
            wheel3: 0
        ) else {
            return
        }
        let modifiers = CGEventSource.flagsState(.combinedSessionState)
        let relevantMask: CGEventFlags = [.maskCommand, .maskShift, .maskAlternate, .maskControl]
        event.flags = modifiers.intersection(relevantMask)
        event.post(tap: .cghidEventTap)
    }
}
