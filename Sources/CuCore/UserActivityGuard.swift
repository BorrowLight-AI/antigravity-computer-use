import Carbon.HIToolbox
import CoreGraphics
import Foundation

public enum UserYieldDecision: Equatable {
    case ready
    case userBusy(waitedMs: Int)
    case abortedByUser
}

public enum TapEventDisposition: Equatable {
    case passSynthetic
    case abortByEscape
    case suppressHumanPointer
    case recordHumanActivity
    case ignore
}

public enum UserActivityGuard {
    public static let syntheticEventTag: Int64 = 0x4147_4355 // "AGCU"
    public static let defaultIdleThresholdMs = 350
    public static let defaultMaxWaitMs = 15_000

    public static func resolveEnabled(envValue: String?) -> Bool {
        guard let raw = envValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !raw.isEmpty else {
            return true
        }
        return !["0", "false", "off", "no"].contains(raw)
    }

    public static var isEnabled: Bool {
        resolveEnabled(envValue: ProcessInfo.processInfo.environment["AG_CU_USER_YIELD"])
    }

    public static func resolveMaxWaitMs(envValue: String?) -> Int {
        guard let raw = envValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let parsed = Int(raw) else {
            return defaultMaxWaitMs
        }
        return max(500, min(60_000, parsed))
    }

    public static var maxWaitMs: Int {
        resolveMaxWaitMs(envValue: ProcessInfo.processInfo.environment["AG_CU_YIELD_MAX_WAIT_MS"])
    }

    public static func waitForUserIdle(
        idleThresholdMs: Int = defaultIdleThresholdMs,
        maxWaitMs: Int = defaultMaxWaitMs,
        pollIntervalMs: Int = 50,
        secondsSinceHumanInput: () -> Double,
        isAborted: () -> Bool,
        sleepMs: (Int) -> Void = { ms in
            if ms > 0 { usleep(useconds_t(ms) * 1000) }
        }
    ) -> UserYieldDecision {
        let thresholdSec = Double(max(0, idleThresholdMs)) / 1000.0
        var waitedMs = 0
        while true {
            if isAborted() {
                return .abortedByUser
            }
            if secondsSinceHumanInput() >= thresholdSec {
                return .ready
            }
            if waitedMs >= maxWaitMs {
                return .userBusy(waitedMs: waitedMs)
            }
            let step = min(max(1, pollIntervalMs), maxWaitMs - waitedMs)
            sleepMs(step)
            waitedMs += step
        }
    }

    public static func classifyTapEvent(
        eventType: CGEventType,
        userData: Int64,
        keyCode: Int64,
        atomicGuardActive: Bool
    ) -> TapEventDisposition {
        if userData == syntheticEventTag {
            return .passSynthetic
        }

        switch eventType {
        case .keyDown:
            if keyCode == Int64(kVK_Escape) {
                return .abortByEscape
            }
            return .recordHumanActivity
        case .mouseMoved, .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .leftMouseDragged, .scrollWheel:
            return atomicGuardActive ? .suppressHumanPointer : .recordHumanActivity
        default:
            return .ignore
        }
    }

    public static func secondsSinceSystemHIDInput() -> Double {
        let types: [CGEventType] = [.mouseMoved, .leftMouseDown, .rightMouseDown, .scrollWheel, .keyDown]
        var minimum = Double.greatestFiniteMagnitude
        for type in types {
            let elapsed = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: type)
            if elapsed.isFinite && elapsed >= 0 && elapsed < minimum {
                minimum = elapsed
            }
        }
        return minimum
    }
}

public final class InputTransactionGuard {
    private let lock = NSLock()
    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var tapRunLoop: CFRunLoop?
    private var tapThread: Thread?
    private var atomicGuardActive = false
    private var aborted = false
    private var sawSyntheticEvent = false
    private var lastHumanEventTime: CFAbsoluteTime = 0
    private var started = false

    public init() {}

    deinit {
        stop()
    }

    public var isAbortedByUser: Bool {
        lock.lock()
        defer { lock.unlock() }
        return aborted
    }

    public func markSyntheticPosted() {
        lock.lock()
        sawSyntheticEvent = true
        lock.unlock()
    }

    public func start() {
        lock.lock()
        if started {
            lock.unlock()
            return
        }
        started = true
        aborted = false
        atomicGuardActive = false
        lock.unlock()

        let mask: CGEventMask =
            (1 << CGEventType.mouseMoved.rawValue) |
            (1 << CGEventType.leftMouseDown.rawValue) |
            (1 << CGEventType.leftMouseUp.rawValue) |
            (1 << CGEventType.rightMouseDown.rawValue) |
            (1 << CGEventType.rightMouseUp.rawValue) |
            (1 << CGEventType.leftMouseDragged.rawValue) |
            (1 << CGEventType.scrollWheel.rawValue) |
            (1 << CGEventType.keyDown.rawValue)

        let readySem = DispatchSemaphore(value: 0)
        let thread = Thread { [weak self] in
            guard let self else {
                readySem.signal()
                return
            }
            let callback: CGEventTapCallBack = { _, type, event, refcon in
                guard let refcon else {
                    return Unmanaged.passUnretained(event)
                }
                let guardObj = Unmanaged<InputTransactionGuard>.fromOpaque(refcon).takeUnretainedValue()
                return guardObj.handleTapEvent(type: type, event: event)
            }
            let selfPtr = Unmanaged.passUnretained(self).toOpaque()
            if let machPort = CGEvent.tapCreate(
                tap: .cgSessionEventTap,
                place: .headInsertEventTap,
                options: .defaultTap,
                eventsOfInterest: mask,
                callback: callback,
                userInfo: selfPtr
            ) {
                let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, machPort, 0)
                let rl = CFRunLoopGetCurrent()
                self.lock.lock()
                let shouldRun = self.started
                if shouldRun {
                    self.tap = machPort
                    self.runLoopSource = source
                    self.tapRunLoop = rl
                }
                self.lock.unlock()
                if shouldRun, let source {
                    CFRunLoopAddSource(rl, source, .commonModes)
                    CGEvent.tapEnable(tap: machPort, enable: true)
                    readySem.signal()
                    CFRunLoopRun()
                } else {
                    CFMachPortInvalidate(machPort)
                    readySem.signal()
                }
            } else {
                // Gracefully degrade if CGEventTap creation is denied in current context
                readySem.signal()
            }
        }
        thread.name = "com.antigravity.cu.input-guard"
        lock.lock()
        tapThread = thread
        lock.unlock()
        thread.start()
        _ = readySem.wait(timeout: .now() + .milliseconds(150))
    }

    public func stop() {
        lock.lock()
        started = false
        atomicGuardActive = false
        let machPort = tap
        let source = runLoopSource
        let rl = tapRunLoop
        tap = nil
        runLoopSource = nil
        tapRunLoop = nil
        tapThread = nil
        lock.unlock()

        CGAssociateMouseAndMouseCursorPosition(1)
        if let machPort {
            CGEvent.tapEnable(tap: machPort, enable: false)
            if let rl, let source {
                CFRunLoopRemoveSource(rl, source, .commonModes)
            }
            CFMachPortInvalidate(machPort)
        }
        if let rl {
            CFRunLoopStop(rl)
        }
    }

    public func ensureUserIdle(
        idleThresholdMs: Int = UserActivityGuard.defaultIdleThresholdMs,
        maxWaitMs: Int = UserActivityGuard.maxWaitMs,
        onYieldStart: (() -> Void)? = nil,
        onYieldEnd: (() -> Void)? = nil
    ) -> UserYieldDecision {
        if !UserActivityGuard.isEnabled {
            return isAbortedByUser ? .abortedByUser : .ready
        }

        var yielded = false
        let decision = UserActivityGuard.waitForUserIdle(
            idleThresholdMs: idleThresholdMs,
            maxWaitMs: maxWaitMs,
            pollIntervalMs: 50,
            secondsSinceHumanInput: { [weak self] in
                guard let self else { return Double.greatestFiniteMagnitude }
                return self.secondsSinceLastHumanInput()
            },
            isAborted: { [weak self] in
                self?.isAbortedByUser ?? false
            },
            sleepMs: { ms in
                if !yielded {
                    yielded = true
                    onYieldStart?()
                }
                if ms > 0 { usleep(useconds_t(ms) * 1000) }
            }
        )
        if yielded {
            onYieldEnd?()
        }
        return decision
    }

    @discardableResult
    public func withAtomicInputGuard<T>(_ body: () -> T) -> T {
        lock.lock()
        atomicGuardActive = true
        sawSyntheticEvent = true
        lock.unlock()

        CGAssociateMouseAndMouseCursorPosition(0)
        defer {
            CGAssociateMouseAndMouseCursorPosition(1)
            lock.lock()
            atomicGuardActive = false
            lock.unlock()
        }
        return body()
    }

    private func secondsSinceLastHumanInput() -> Double {
        lock.lock()
        let hasTap = (tap != nil)
        let humanTs = lastHumanEventTime
        let usedSynthetic = sawSyntheticEvent
        lock.unlock()

        let tapElapsed: Double = humanTs > 0
            ? max(0, CFAbsoluteTimeGetCurrent() - humanTs)
            : Double.greatestFiniteMagnitude

        if hasTap && usedSynthetic {
            return tapElapsed
        }
        return min(tapElapsed, UserActivityGuard.secondsSinceSystemHIDInput())
    }

    private func handleTapEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            lock.lock()
            let machPort = tap
            lock.unlock()
            if let machPort {
                CGEvent.tapEnable(tap: machPort, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        let userData = event.getIntegerValueField(.eventSourceUserData)
        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)

        lock.lock()
        let isAtomic = atomicGuardActive
        lock.unlock()

        let disposition = UserActivityGuard.classifyTapEvent(
            eventType: type,
            userData: userData,
            keyCode: keyCode,
            atomicGuardActive: isAtomic
        )

        switch disposition {
        case .passSynthetic:
            return Unmanaged.passUnretained(event)
        case .abortByEscape:
            lock.lock()
            aborted = true
            lastHumanEventTime = CFAbsoluteTimeGetCurrent()
            lock.unlock()
            return nil
        case .suppressHumanPointer:
            lock.lock()
            lastHumanEventTime = CFAbsoluteTimeGetCurrent()
            lock.unlock()
            return nil
        case .recordHumanActivity:
            lock.lock()
            lastHumanEventTime = CFAbsoluteTimeGetCurrent()
            lock.unlock()
            return Unmanaged.passUnretained(event)
        case .ignore:
            return Unmanaged.passUnretained(event)
        }
    }
}
