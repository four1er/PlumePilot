import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import PlumeCore

/// Arbitrates physical user input vs. assistant synthetic events (`SkydiveSyntheticEventTag`):
/// 1. Global Double-Tap `Esc` (within 550ms) stops everything immediately from ANY focused app.
/// 2. Ignores all events stamped with `SkydiveSyntheticEventTag` so the assistant never interrupts itself.
/// 3. Detects intentional physical mouse takeover (with a 65pt deadzone against trackpad finger jitter)
///    or physical clicks/typing ONLY while the assistant is actively injecting actions.
final class InputArbiter: @unchecked Sendable {
    private let gate: ActionGate
    private let onDoubleEscStop: @MainActor @Sendable () -> Void
    private let onSingleEscClear: @MainActor @Sendable () -> Void
    private let onPhysicalTakeover: @MainActor @Sendable (String) -> Void

    private let lock = NSLock()
    private var activelyInjecting = false
    private var hudFrameInQuartz: CGRect = .zero
    private var lastPhysicalEscTime: ContinuousClock.Instant?
    private var anchorMouseLocation: CGPoint?
    private var anchorMouseTime: ContinuousClock.Instant?
    private var lastSyntheticPoint: CGPoint?
    private var lastSyntheticTime: ContinuousClock.Instant?

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var globalMonitor: Any?
    private var localMonitor: Any?

    init(
        gate: ActionGate,
        onDoubleEscStop: @escaping @MainActor @Sendable () -> Void,
        onSingleEscClear: @escaping @MainActor @Sendable () -> Void,
        onPhysicalTakeover: @escaping @MainActor @Sendable (String) -> Void
    ) {
        self.gate = gate
        self.onDoubleEscStop = onDoubleEscStop
        self.onSingleEscClear = onSingleEscClear
        self.onPhysicalTakeover = onPhysicalTakeover
    }

    func setActivelyInjecting(_ active: Bool) {
        lock.withLock {
            activelyInjecting = active
            anchorMouseLocation = nil
            anchorMouseTime = nil
            if !active {
                lastSyntheticPoint = nil
            }
        }
    }

    /// Records every synthetic pointer target right before posting `CGEvent` so WindowServer's secondary
    /// un-tagged `.mouseMoved` cursor echoes never false-trigger `physicalTakeover`.
    func recordSyntheticPointerMotion(to point: CGPoint) {
        let now = ContinuousClock.now
        lock.withLock {
            lastSyntheticPoint = point
            lastSyntheticTime = now
            anchorMouseLocation = nil
            anchorMouseTime = nil
        }
    }

    func updateHUDQuartzFrame(_ frame: CGRect) {
        lock.withLock {
            hudFrameInQuartz = frame
        }
    }

    @MainActor
    func start() {
        stop()
        if !installPassiveCGEventTap() {
            installNSEventFallbackMonitors()
        }
    }

    @MainActor
    func stop() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let src = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .commonModes)
        }
        eventTap = nil
        runLoopSource = nil

        if let gm = globalMonitor {
            NSEvent.removeMonitor(gm)
            globalMonitor = nil
        }
        if let lm = localMonitor {
            NSEvent.removeMonitor(lm)
            localMonitor = nil
        }
    }

    // MARK: - Passive Listen-Only CGEventTap (Exact Synthetic Tag Filtering + Global Double-Esc)

    private func installPassiveCGEventTap() -> Bool {
        let mask: CGEventMask =
            (1 << CGEventType.keyDown.rawValue)
            | (1 << CGEventType.leftMouseDown.rawValue)
            | (1 << CGEventType.rightMouseDown.rawValue)
            | (1 << CGEventType.leftMouseDragged.rawValue)
            | (1 << CGEventType.mouseMoved.rawValue)

        let refcon = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: { _, type, event, userInfo in
                guard let userInfo else { return Unmanaged.passUnretained(event) }
                let arbiter = Unmanaged<InputArbiter>.fromOpaque(userInfo).takeUnretainedValue()
                arbiter.handleCGEvent(type: type, event: event)
                return Unmanaged.passUnretained(event)
            },
            userInfo: refcon
        ) else {
            return false
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        self.eventTap = tap
        self.runLoopSource = source
        return true
    }

    private func handleCGEvent(type: CGEventType, event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return
        }

        // Ignore every event synthesized by our own DesktopActuator!
        if event.getIntegerValueField(.eventSourceUserData) == SkydiveSyntheticEventTag {
            return
        }

        let now = ContinuousClock.now

        // 1. Check physical Escape key (Single Esc vs Double-Esc within 550ms)
        if type == .keyDown {
            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
            if keyCode == Int64(kVK_Escape) {
                let isDoubleEsc: Bool = lock.withLock {
                    if let prev = lastPhysicalEscTime, prev.duration(to: now) <= .milliseconds(550) {
                        lastPhysicalEscTime = nil
                        return true
                    }
                    lastPhysicalEscTime = now
                    return false
                }
                if isDoubleEsc {
                    // Synchronous hardware-speed trip of ActionGate BEFORE hopping to MainActor
                    gate.interrupt()
                    Stage.record(.doubleEscEmergencyStop)
                    let stopCallback = onDoubleEscStop
                    Task { @MainActor in stopCallback() }
                } else {
                    let clearCallback = onSingleEscClear
                    Task { @MainActor in clearCallback() }
                }
                return
            }
        }

        // 2. Physical Takeover Detection while Assistant is Actively Injecting Steps
        let location = event.location
        let takeoverReason: String? = lock.withLock {
            guard activelyInjecting else { return nil }
            if hudFrameInQuartz.insetBy(dx: -8, dy: -8).contains(location) {
                return nil
            }
            switch type {
            case .leftMouseDown, .rightMouseDown:
                activelyInjecting = false
                return "检测到物理鼠标点击，已暂停并让出控制权。"
            case .keyDown:
                activelyInjecting = false
                return "检测到物理键盘输入，已暂停并让出控制权。"
            case .mouseMoved, .leftMouseDragged:
                if let synTime = lastSyntheticTime, synTime.duration(to: now) <= .milliseconds(240) {
                    return nil
                }
                if let synPt = lastSyntheticPoint, hypot(location.x - synPt.x, location.y - synPt.y) <= 45.0 {
                    return nil
                }
                if let anchor = anchorMouseLocation, let anchorTime = anchorMouseTime,
                    anchorTime.duration(to: now) <= .milliseconds(320)
                {
                    let dist = hypot(location.x - anchor.x, location.y - anchor.y)
                    // 210pt rapid physical yank threshold filters out casual hand/trackpad drift while clicks & Esc stay instant
                    if dist >= 210.0 {
                        activelyInjecting = false
                        anchorMouseLocation = nil
                        return "检测到物理鼠标大幅移动，已暂停操作。"
                    }
                } else {
                    anchorMouseLocation = location
                    anchorMouseTime = now
                }
                return nil
            default:
                return nil
            }
        }

        if let reason = takeoverReason {
            gate.interrupt()
            Stage.record(.physicalTakeover)
            let callback = onPhysicalTakeover
            Task { @MainActor in callback(reason) }
        }
    }

    // MARK: - Fallback Monitors (when CGEventTap permission is not granted)

    @MainActor
    private func installNSEventFallbackMonitors() {
        let handler: @Sendable (NSEvent) -> Void = { [weak self] nsEvent in
            guard let self else { return }
            if let cg = nsEvent.cgEvent {
                if cg.getIntegerValueField(.eventSourceUserData) == SkydiveSyntheticEventTag {
                    return
                }
            }
            if nsEvent.type == .keyDown && nsEvent.keyCode == UInt16(kVK_Escape) {
                let now = ContinuousClock.now
                let isDouble: Bool = self.lock.withLock {
                    if let prev = self.lastPhysicalEscTime, prev.duration(to: now) <= .milliseconds(550) {
                        self.lastPhysicalEscTime = nil
                        return true
                    }
                    self.lastPhysicalEscTime = now
                    return false
                }
                if isDouble {
                    self.gate.interrupt()
                    Stage.record(.doubleEscEmergencyStop)
                    Task { @MainActor in self.onDoubleEscStop() }
                } else {
                    Task { @MainActor in self.onSingleEscClear() }
                }
            }
        }

        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown]) { event in
            handler(event)
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { event in
            handler(event)
            return event
        }
    }
}
