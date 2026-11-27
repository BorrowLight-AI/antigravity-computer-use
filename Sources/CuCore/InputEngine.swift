import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import Foundation

public struct ActionStep {
    public let type: String
    public let ref: String?
    public let x: Double?
    public let y: Double?
    public let imageX: Double?
    public let imageY: Double?
    public let toRef: String?
    public let toX: Double?
    public let toY: Double?
    public let toImageX: Double?
    public let toImageY: Double?
    public let text: String?
    public let key: String?
    public let dx: Double?
    public let dy: Double?
    public let ms: Int?
    public let app: String?
    public let clear: Bool
    public let submit: Bool
    public let method: String
    public let preferAX: Bool
    public let background: Bool

    public init(from dict: [String: Any]) {
        self.type = (dict["type"] as? String ?? "").lowercased()
        self.ref = dict["ref"] as? String
        self.x = Self.asDouble(dict["x"])
        self.y = Self.asDouble(dict["y"])
        self.imageX = Self.asDouble(dict["image_x"])
        self.imageY = Self.asDouble(dict["image_y"])
        self.toRef = dict["to_ref"] as? String
        self.toX = Self.asDouble(dict["to_x"])
        self.toY = Self.asDouble(dict["to_y"])
        self.toImageX = Self.asDouble(dict["to_image_x"])
        self.toImageY = Self.asDouble(dict["to_image_y"])
        self.text = dict["text"] as? String
        self.key = dict["key"] as? String
        self.dx = Self.asDouble(dict["dx"])
        self.dy = Self.asDouble(dict["dy"])
        self.ms = Self.asInt(dict["ms"])
        self.app = dict["app"] as? String
        self.clear = (dict["clear"] as? Bool) ?? false
        self.submit = (dict["submit"] as? Bool) ?? false
        self.method = (dict["method"] as? String ?? "auto").lowercased()
        self.preferAX = (dict["prefer_ax"] as? Bool) ?? true
        self.background = (dict["background"] as? Bool) ?? true
    }

    private static func asDouble(_ val: Any?) -> Double? {
        if let d = val as? Double { return d }
        if let i = val as? Int { return Double(i) }
        if let n = val as? NSNumber { return n.doubleValue }
        return nil
    }

    private static func asInt(_ val: Any?) -> Int? {
        if let i = val as? Int { return i }
        if let d = val as? Double { return Int(d) }
        if let n = val as? NSNumber { return n.intValue }
        return nil
    }
}

public struct ObserveAfterSpec: Equatable {
    public let mode: String
    public let zone: String
    public let app: String?
    public let query: String?
    public let fast: Bool
    public let annotate: Bool
    public let grid: Bool?

    public init(
        mode: String,
        zone: String = "full",
        app: String? = nil,
        query: String? = nil,
        fast: Bool = false,
        annotate: Bool = false,
        grid: Bool? = nil
    ) {
        self.mode = mode
        self.zone = zone
        self.app = app
        self.query = query
        self.fast = fast
        self.annotate = annotate
        self.grid = grid
    }
}

public struct FocusLifecyclePlan: Equatable {
    public let needsFocusRestore: Bool
    public let needsCursorRestore: Bool
    public let restoreBeforeStepIndices: Set<Int>

    public init(needsFocusRestore: Bool, needsCursorRestore: Bool, restoreBeforeStepIndices: Set<Int>) {
        self.needsFocusRestore = needsFocusRestore
        self.needsCursorRestore = needsCursorRestore
        self.restoreBeforeStepIndices = restoreBeforeStepIndices
    }
}

public enum InputEngine {
    private final class ExecutionSessionState {
        var backgroundTarget: NSRunningApplication?
        let savedCursor: CGPoint?
        let savedFrontApp: AppIdentity?
        var didMoveCursor = false
        var didSwitchFocus = false
        var activeTargetPid: pid_t?
        let transactionGuard = InputTransactionGuard()

        init(savedCursor: CGPoint?, savedFrontApp: AppIdentity?) {
            self.savedCursor = savedCursor
            self.savedFrontApp = savedFrontApp
            self.activeTargetPid = savedFrontApp?.pid
        }
    }

    public static func parseObserveAfter(_ raw: Any?) -> Result<ObserveAfterSpec?, EngineError> {
        guard let raw else { return .success(nil) }
        if raw is NSNull { return .success(nil) }
        guard let dict = raw as? [String: Any] else {
            return .failure(.invalidArguments("observe_after must be an object."))
        }
        let mode = (dict["mode"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let allowedModes: Set<String> = ["ocr", "ui_tree", "screenshot"]
        guard allowedModes.contains(mode) else {
            return .failure(.invalidArguments("observe_after.mode must be one of ocr, ui_tree, screenshot (got '\(mode)')."))
        }
        let zone = (dict["zone"] as? String ?? "full").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let app = dict["app"] as? String
        let query = dict["query"] as? String
        let fast = (dict["fast"] as? Bool) ?? false
        let annotate = (dict["annotate"] as? Bool) ?? false
        let grid = dict["grid"] as? Bool
        return .success(ObserveAfterSpec(
            mode: mode,
            zone: zone.isEmpty ? "full" : zone,
            app: app,
            query: query,
            fast: fast,
            annotate: annotate,
            grid: grid
        ))
    }

    private static func appQuery(forRef ref: String) -> String? {
        let norm = ElementStore.normalizeRef(ref)
        if norm.hasPrefix("@e"), let stored = ElementStore.shared.getAXElement(norm) {
            return stored.bundleId.isEmpty ? stored.appName : stored.bundleId
        }
        if norm.hasPrefix("@t"), let stored = ElementStore.shared.getOCRElement(norm) {
            if !stored.bundleId.isEmpty { return stored.bundleId }
            if !stored.appName.isEmpty { return stored.appName }
        }
        return nil
    }

    public static func inferTargetAppQuery(args: [String: Any]) -> String? {
        if let app = args["app"] as? String, !app.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return app
        }
        if let actions = args["actions"] as? [[String: Any]] {
            for item in actions.reversed() {
                if let app = item["app"] as? String, !app.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return app
                }
                if let ref = item["ref"] as? String, let found = appQuery(forRef: ref) {
                    return found
                }
                if item["image_x"] != nil, let cap = ElementStore.shared.getLastCapture() {
                    if !cap.bundleId.isEmpty { return cap.bundleId }
                    if !cap.appName.isEmpty { return cap.appName }
                }
            }
        }
        if let ref = args["ref"] as? String, let found = appQuery(forRef: ref) {
            return found
        }
        if args["image_x"] != nil, let cap = ElementStore.shared.getLastCapture() {
            if !cap.bundleId.isEmpty { return cap.bundleId }
            if !cap.appName.isEmpty { return cap.appName }
        }
        return nil
    }

    private static let safeBackgroundKeyNames: Set<String> = [
        "return", "enter", "tab", "escape", "esc",
        "delete", "backspace", "space",
        "up", "down", "left", "right",
        "home", "end", "pageup", "pagedown"
    ]

    public static func isSafeBackgroundKey(_ spec: String?) -> Bool {
        guard let spec else { return false }
        let trimmed = spec.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty,
              let parsed = parseHotkey(trimmed),
              parsed.flags.isEmpty else {
            return false
        }
        return safeBackgroundKeyNames.contains(trimmed)
    }

    public static func shouldTryBackgroundAXFirst(mode: WindowEngine.InputMode, step: ActionStep) -> Bool {
        switch step.type {
        case "click", "right_click":
            return step.preferAX
        case "type":
            return step.method == "auto" || step.method == "ax"
        case "key":
            return step.preferAX && isSafeBackgroundKey(step.key)
        default:
            return false
        }
    }

    public static func planFocusLifecycle(
        steps: [ActionStep],
        restoreFocus: Bool,
        restoreCursor: Bool
    ) -> FocusLifecyclePlan {
        let pointerTypes: Set<String> = ["click", "double_click", "right_click", "move", "drag", "scroll"]
        let uiInteractiveTypes = pointerTypes.union(["type", "key"])
        let transientUITypes: Set<String> = ["right_click", "move"]

        let hasPointer = steps.contains { pointerTypes.contains($0.type) }
        let hasInteractive = steps.contains { uiInteractiveTypes.contains($0.type) }
        let explicitFocusOnly = !hasInteractive && steps.contains { $0.type == "focus_app" }
        let lastInteractiveIndex = steps.lastIndex { uiInteractiveTypes.contains($0.type) }

        var restoreIndices: Set<Int> = []
        var sawInteractive = false
        var preservingTransientUI = false
        for (idx, step) in steps.enumerated() {
            if transientUITypes.contains(step.type) {
                sawInteractive = true
                preservingTransientUI = true
            } else if uiInteractiveTypes.contains(step.type) {
                sawInteractive = true
                preservingTransientUI = false
            } else if step.type == "wait", sawInteractive, !preservingTransientUI {
                let ms = step.ms ?? 250
                let isTrailingWait = lastInteractiveIndex.map { idx > $0 } ?? false
                if (isTrailingWait && ms >= 300) || (!isTrailingWait && ms >= 1500) {
                    restoreIndices.insert(idx)
                }
            }
        }

        return FocusLifecyclePlan(
            needsFocusRestore: restoreFocus && hasInteractive && !explicitFocusOnly && !preservingTransientUI,
            needsCursorRestore: restoreCursor && hasPointer && !preservingTransientUI,
            restoreBeforeStepIndices: restoreIndices
        )
    }

    public static func executeBatch(args: [String: Any]) -> Result<String, EngineError> {
        let start = CFAbsoluteTimeGetCurrent()
        let confirmed = (args["confirmed"] as? Bool) ?? false
        let restoreFocus = (args["restore_focus"] as? Bool) ?? true
        let restoreCursor = (args["restore_cursor"] as? Bool) ?? true
        let defaultAppQuery = args["app"] as? String

        let steps: [ActionStep]
        if let rawActions = args["actions"] as? [[String: Any]] {
            if rawActions.isEmpty {
                return .failure(.invalidArguments("actions array cannot be empty."))
            }
            if rawActions.count > 20 {
                return .failure(.invalidArguments("Batch actions limit is 20 (received \(rawActions.count))."))
            }
            steps = rawActions.map { ActionStep(from: $0) }
        } else {
            let single = ActionStep(from: args)
            if single.type.isEmpty {
                return .failure(.invalidArguments("Missing action 'type' or 'actions' array."))
            }
            steps = [single]
        }

        let desktopInput = WindowEngine.desktopInputEnabled
        let plan = planFocusLifecycle(steps: steps, restoreFocus: desktopInput && restoreFocus, restoreCursor: desktopInput && restoreCursor)
        let shouldSnapshotEnv = plan.needsFocusRestore || plan.needsCursorRestore
        let session = ExecutionSessionState(
            savedCursor: plan.needsCursorRestore ? CGEvent(source: nil)?.location : nil,
            savedFrontApp: shouldSnapshotEnv ? WindowEngine.frontmostApp() : nil
        )
        let shouldStartGuard = desktopInput && (
            plan.needsCursorRestore ||
            plan.needsFocusRestore ||
            steps.contains(where: { !["wait", "launch_app"].contains($0.type) })
        )
        if shouldStartGuard {
            session.transactionGuard.start()
        }
        defer {
            if shouldStartGuard {
                session.transactionGuard.stop()
            }
            VirtualCursorOverlay.shared.hideStatus()
        }

        var logs: [String] = []
        logs.reserveCapacity(steps.count + 2)
        var anyCursorRestored = false
        var restoredFocusAppName: String? = nil

        func restoreTransientStateIfNeeded() {
            if plan.needsCursorRestore, session.didMoveCursor, let pt = session.savedCursor {
                restoreCursorPosition(pt)
                session.didMoveCursor = false
                anyCursorRestored = true
            }
            if plan.needsFocusRestore, session.didSwitchFocus,
               let saved = session.savedFrontApp,
               let running = saved.runningApp {
                WindowEngine.activateRunningApp(running)
                session.didSwitchFocus = false
                session.activeTargetPid = saved.pid
                restoredFocusAppName = saved.name
            }
        }

        for (index, step) in steps.enumerated() {
            if plan.restoreBeforeStepIndices.contains(index) {
                restoreTransientStateIfNeeded()
            }

            let result: Result<String, EngineError>
            if desktopInput || step.type == "wait" {
                result = executeSingle(step, confirmed: confirmed, defaultAppQuery: defaultAppQuery, session: session)
            } else {
                do {
                    let message = try performBackgroundStep(step, appQuery: step.app ?? defaultAppQuery,
                                                            previousApp: &session.backgroundTarget, confirmed: confirmed)
                    result = .success(message)
                } catch let error as EngineError {
                    result = .failure(error)
                } catch {
                    result = .failure(.executionFailed(error.localizedDescription))
                }
            }
            switch result {
            case .success(let msg):
                logs.append("[\(index + 1)/\(steps.count)] \(msg)")
            case .failure(let err):
                restoreTransientStateIfNeeded()
                let elapsedMs = Int(((CFAbsoluteTimeGetCurrent() - start) * 1000.0).rounded())
                let prefix = logs.isEmpty ? "" : logs.joined(separator: "\n") + "\n"
                return .failure(.executionFailed("\(prefix)[\(index + 1)/\(steps.count)] FAILED (\(step.type)): \(err.localizedDescription) (elapsed_ms=\(elapsedMs))"))
            }
        }

        restoreTransientStateIfNeeded()
        let elapsedMs = Int(((CFAbsoluteTimeGetCurrent() - start) * 1000.0).rounded())
        logs.append(formatBatchSummary(
            stepCount: steps.count,
            elapsedMs: elapsedMs,
            cursorRestored: anyCursorRestored,
            focusRestoredTo: restoredFocusAppName
        ))
        return .success(logs.joined(separator: "\n"))
    }

    public static func formatBatchSummary(
        stepCount: Int,
        elapsedMs: Int,
        cursorRestored: Bool,
        focusRestoredTo: String?
    ) -> String {
        var summary = "done steps=\(stepCount) elapsed_ms=\(elapsedMs)"
        if cursorRestored {
            summary += " restored_cursor=true"
        }
        if let appName = focusRestoredTo, !appName.isEmpty {
            summary += " restored_focus=\"\(appName)\""
        }
        return summary
    }

    private static func executeSingle(
        _ step: ActionStep,
        confirmed: Bool,
        defaultAppQuery: String?,
        session: ExecutionSessionState
    ) -> Result<String, EngineError> {
        switch step.type {
        case "wait":
            let clamped = max(0, min(5000, step.ms ?? 250))
            if clamped > 0 {
                var remaining = clamped
                while remaining > 0 {
                    if session.transactionGuard.isAbortedByUser {
                        return .failure(.executionFailed("Aborted by user (Esc pressed)."))
                    }
                    let slice = min(50, remaining)
                    usleep(useconds_t(slice) * 1000)
                    remaining -= slice
                }
            }
            if session.transactionGuard.isAbortedByUser {
                return .failure(.executionFailed("Aborted by user (Esc pressed)."))
            }
            return .success("wait \(clamped)ms")

        case "launch_app":
            guard let appName = step.app ?? defaultAppQuery, !appName.isEmpty else {
                return .failure(.invalidArguments("launch_app requires 'app'."))
            }
            return WindowEngine.launchApp(namedOrBundleId: appName, background: step.background)

        case "focus_app":
            guard let appName = step.app ?? defaultAppQuery, !appName.isEmpty else {
                return .failure(.invalidArguments("focus_app requires 'app'."))
            }
            switch WindowEngine.focusApp(namedOrBundleId: appName) {
            case .success(let app):
                if shouldMarkFocusSwitched(savedFrontPid: session.savedFrontApp?.pid, targetPid: app.pid) {
                    session.didSwitchFocus = true
                }
                session.activeTargetPid = app.pid
                return .success("focus_app \"\(app.name)\" (\(app.bundleId))")
            case .failure(let err):
                return .failure(err)
            }

        case "key":
            guard let keySpec = step.key, !keySpec.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .failure(.invalidArguments("key action requires 'key'."))
            }
            let targetApp = (step.app ?? defaultAppQuery).flatMap { WindowEngine.resolveApp(namedOrBundleId: $0) }
            let targetBundle = targetApp?.bundleId ?? WindowEngine.frontmostApp()?.bundleId
            let safety = SafetyGuard.checkAction(
                actionType: "key",
                targetBundleId: targetBundle,
                key: keySpec,
                confirmed: confirmed
            )
            if !safety.allowed {
                return .failure(.safetyBlocked(safety.reason ?? "Blocked hotkey."))
            }
            guard WindowEngine.hasAccessibilityPermission() else {
                return .failure(.permissionDenied("Accessibility permission is required to send key events."))
            }
            if shouldTryBackgroundAXFirst(mode: WindowEngine.inputMode, step: step),
               let silentKey = trySilentBackgroundKey(step: step, appQuery: step.app ?? defaultAppQuery, confirmed: confirmed) {
                return silentKey
            }
            if let abortErr = prepareDesktopFallback(session: session) {
                return .failure(abortErr)
            }
            if let pid = targetApp?.pid ?? session.activeTargetPid {
                ensureTargetAppFrontmostIfNeeded(pid: pid, session: session)
            }
            session.transactionGuard.markSyntheticPosted()
            return sendHotkey(keySpec).map { "key \(keySpec)" }

        case "click", "double_click", "right_click", "move":
            guard WindowEngine.hasAccessibilityPermission() else {
                return .failure(.permissionDenied("Accessibility permission is required for pointer actions."))
            }
            let resolved: ResolvedTarget
            switch resolveTarget(ref: step.ref, x: step.x, y: step.y, imageX: step.imageX, imageY: step.imageY) {
            case .success(let target): resolved = target
            case .failure(let err): return .failure(err)
            }

            let targetBundle = bundleId(for: resolved) ?? WindowEngine.frontmostApp()?.bundleId
            let targetRole = rawRole(for: resolved)
            let safety = SafetyGuard.checkAction(
                actionType: step.type,
                targetBundleId: targetBundle,
                targetRawRole: targetRole,
                confirmed: confirmed
            )
            if !safety.allowed {
                return .failure(.safetyBlocked(safety.reason ?? "Blocked pointer action."))
            }

            if shouldTryBackgroundAXFirst(mode: WindowEngine.inputMode, step: step) {
                let silentResult: Result<String, EngineError>? = if step.type == "right_click" {
                    trySilentAXRightClick(target: resolved, appQuery: step.app ?? defaultAppQuery, confirmed: confirmed)
                } else {
                    trySilentAXClick(target: resolved, appQuery: step.app ?? defaultAppQuery, confirmed: confirmed)
                }
                if let silentResult {
                    if case .success = silentResult {
                        VirtualCursorOverlay.shared.pulseCursor(at: point(for: resolved), kind: step.type)
                    }
                    return silentResult
                }
            }

            let targetPt = point(for: resolved)
            if let abortErr = prepareDesktopFallback(session: session, targetPoint: targetPt) {
                return .failure(abortErr)
            }

            let explicitPid = (step.app ?? defaultAppQuery).flatMap { WindowEngine.resolveApp(namedOrBundleId: $0)?.pid }
            ensureTargetAppFrontmostIfNeeded(pid: pid(for: resolved) ?? explicitPid, session: session)

            session.didMoveCursor = true
            VirtualCursorOverlay.shared.pulseCursor(at: targetPt, kind: step.type)
            return session.transactionGuard.withAtomicInputGuard {
                switch step.type {
                case "move":
                    postMouseMove(to: targetPt)
                    return .success("move (\(Int(targetPt.x.rounded())),\(Int(targetPt.y.rounded())))")
                case "click":
                    postLeftClick(at: targetPt, clickCount: 1)
                    return .success("click (\(Int(targetPt.x.rounded())),\(Int(targetPt.y.rounded())))")
                case "double_click":
                    postLeftClick(at: targetPt, clickCount: 2)
                    return .success("double_click (\(Int(targetPt.x.rounded())),\(Int(targetPt.y.rounded())))")
                case "right_click":
                    postRightClick(at: targetPt)
                    return .success("right_click (\(Int(targetPt.x.rounded())),\(Int(targetPt.y.rounded())))")
                default:
                    return .failure(.invalidArguments("Unsupported pointer type."))
                }
            }

        case "drag":
            guard WindowEngine.hasAccessibilityPermission() else {
                return .failure(.permissionDenied("Accessibility permission is required for drag."))
            }
            let fromTarget: ResolvedTarget
            switch resolveTarget(ref: step.ref, x: step.x, y: step.y, imageX: step.imageX, imageY: step.imageY) {
            case .success(let t): fromTarget = t
            case .failure(let err): return .failure(err)
            }
            let toTarget: ResolvedTarget
            switch resolveTarget(ref: step.toRef, x: step.toX, y: step.toY, imageX: step.toImageX, imageY: step.toImageY) {
            case .success(let t): toTarget = t
            case .failure(let err): return .failure(err)
            }

            let safety = SafetyGuard.checkAction(
                actionType: "drag",
                targetBundleId: bundleId(for: fromTarget) ?? WindowEngine.frontmostApp()?.bundleId,
                confirmed: confirmed
            )
            if !safety.allowed {
                return .failure(.safetyBlocked(safety.reason ?? "Blocked drag."))
            }

            let p1 = point(for: fromTarget)
            let p2 = point(for: toTarget)
            if let abortErr = prepareDesktopFallback(session: session, targetPoint: p1) {
                return .failure(abortErr)
            }
            ensureTargetAppFrontmostIfNeeded(pid: pid(for: fromTarget), session: session)
            session.didMoveCursor = true
            VirtualCursorOverlay.shared.pulseCursor(at: p1, kind: "drag")
            session.transactionGuard.withAtomicInputGuard {
                postDrag(from: p1, to: p2)
            }
            return .success("drag (\(Int(p1.x)),\(Int(p1.y)))->(\(Int(p2.x)),\(Int(p2.y)))")

        case "scroll":
            guard WindowEngine.hasAccessibilityPermission() else {
                return .failure(.permissionDenied("Accessibility permission is required for scroll."))
            }
            let targetResolved: ResolvedTarget? = (step.ref != nil || (step.x != nil && step.y != nil) || (step.imageX != nil && step.imageY != nil))
                ? (try? resolveTarget(ref: step.ref, x: step.x, y: step.y, imageX: step.imageX, imageY: step.imageY).get())
                : nil
            let scrollPt = targetResolved.map { point(for: $0) }
            if let abortErr = prepareDesktopFallback(session: session, targetPoint: scrollPt) {
                return .failure(abortErr)
            }
            if let targetResolved {
                ensureTargetAppFrontmostIfNeeded(pid: pid(for: targetResolved), session: session)
                session.didMoveCursor = true
            }
            let dx = Int32((step.dx ?? 0).rounded())
            let dy = Int32((step.dy ?? -240).rounded())
            if let targetResolved {
                VirtualCursorOverlay.shared.pulseCursor(at: point(for: targetResolved), kind: "scroll")
            }
            session.transactionGuard.withAtomicInputGuard {
                if let targetResolved {
                    postMouseMove(to: point(for: targetResolved))
                    usleep(15_000)
                }
                postScroll(dx: dx, dy: dy)
            }
            return .success("scroll dx=\(dx) dy=\(dy)")

        case "type":
            guard WindowEngine.hasAccessibilityPermission() else {
                return .failure(.permissionDenied("Accessibility permission is required for typing."))
            }
            guard let text = step.text else {
                return .failure(.invalidArguments("type action requires 'text'."))
            }

            var resolvedTargetForType: ResolvedTarget?
            var targetAX: StoredAXElement?
            let hasExplicitTarget = step.ref != nil || (step.x != nil && step.y != nil) || (step.imageX != nil && step.imageY != nil)
            if hasExplicitTarget {
                switch resolveTarget(ref: step.ref, x: step.x, y: step.y, imageX: step.imageX, imageY: step.imageY) {
                case .success(let resolved):
                    resolvedTargetForType = resolved
                    let safety = SafetyGuard.checkAction(
                        actionType: "type",
                        targetBundleId: bundleId(for: resolved) ?? WindowEngine.frontmostApp()?.bundleId,
                        targetRawRole: rawRole(for: resolved),
                        confirmed: confirmed
                    )
                    if !safety.allowed {
                        return .failure(.safetyBlocked(safety.reason ?? "Blocked typing."))
                    }
                case .failure(let err):
                    return .failure(err)
                }
            } else {
                let targetApp = (step.app ?? defaultAppQuery).flatMap { WindowEngine.resolveApp(namedOrBundleId: $0) }
                let frontApp = targetApp ?? WindowEngine.frontmostApp()
                let focusedRole = currentFocusedRole(pid: frontApp?.pid)
                let safety = SafetyGuard.checkAction(
                    actionType: "type",
                    targetBundleId: frontApp?.bundleId,
                    targetRawRole: focusedRole,
                    confirmed: confirmed
                )
                if !safety.allowed {
                    return .failure(.safetyBlocked(safety.reason ?? "Blocked typing."))
                }
            }

            if shouldTryBackgroundAXFirst(mode: WindowEngine.inputMode, step: step),
               let silentType = trySilentAXType(
                   step: step,
                   target: resolvedTargetForType,
                   appQuery: step.app ?? defaultAppQuery,
                   confirmed: confirmed
               ) {
                switch silentType {
                case .success(let msg):
                    if let resolvedTargetForType {
                        VirtualCursorOverlay.shared.pulseCursor(at: point(for: resolvedTargetForType), kind: "click")
                    }
                    return .success(msg)
                case .failure(let err):
                    return .failure(err)
                }
            }

            let typeTargetPt = resolvedTargetForType.map { point(for: $0) }
            if let abortErr = prepareDesktopFallback(session: session, targetPoint: typeTargetPt) {
                return .failure(abortErr)
            }

            if let resolved = resolvedTargetForType {
                if case .ax(let stored, let pt) = resolved {
                    targetAX = stored
                    if !AXEngine.setAXFocus(stored.element) {
                        ensureTargetAppFrontmostIfNeeded(pid: stored.pid, session: session)
                        session.didMoveCursor = true
                        VirtualCursorOverlay.shared.pulseCursor(at: pt, kind: "click")
                        session.transactionGuard.withAtomicInputGuard {
                            postLeftClick(at: pt, clickCount: 1)
                        }
                        usleep(35_000)
                    } else {
                        ensureTargetAppFrontmostIfNeeded(pid: stored.pid, session: session)
                    }
                } else {
                    ensureTargetAppFrontmostIfNeeded(pid: pid(for: resolved), session: session)
                    session.didMoveCursor = true
                    let pt = point(for: resolved)
                    VirtualCursorOverlay.shared.pulseCursor(at: pt, kind: "click")
                    session.transactionGuard.withAtomicInputGuard {
                        postLeftClick(at: pt, clickCount: 1)
                    }
                    usleep(35_000)
                }
            } else {
                let targetApp = (step.app ?? defaultAppQuery).flatMap { WindowEngine.resolveApp(namedOrBundleId: $0) }
                if let pid = targetApp?.pid ?? session.activeTargetPid {
                    ensureTargetAppFrontmostIfNeeded(pid: pid, session: session)
                }
            }

            session.transactionGuard.markSyntheticPosted()
            if step.method == "ax", let targetAX, AXEngine.setAXValue(targetAX.element, text: text) {
                if step.submit { _ = sendHotkey("return") }
                return .success("type \(text.count) chars via AXSetValue")
            }

            if step.clear {
                _ = sendHotkey("cmd+a")
                usleep(20_000)
                _ = sendHotkey("delete")
                usleep(20_000)
            }

            let chosenMethod = chooseTypeMethod(requested: step.method, text: text)
            if chosenMethod == "paste" {
                pasteTextSafely(text)
            } else {
                typeUnicodeChunks(text)
            }

            if step.submit {
                usleep(25_000)
                _ = sendHotkey("return")
                usleep(40_000)
            }
            return .success("type \(text.count) chars via \(chosenMethod)\(step.submit ? " +submit" : "")")

        default:
            return .failure(.invalidArguments("Unknown action type '\(step.type)'."))
        }
    }

    private static func prepareDesktopFallback(session: ExecutionSessionState, targetPoint: CGPoint? = nil) -> EngineError? {
        let decision = session.transactionGuard.ensureUserIdle(
            idleThresholdMs: UserActivityGuard.defaultIdleThresholdMs,
            maxWaitMs: UserActivityGuard.maxWaitMs,
            onYieldStart: {
                VirtualCursorOverlay.shared.showStatus("✦ 等待您完成操作… · 按 Esc 停止", near: targetPoint)
            },
            onYieldEnd: {
                VirtualCursorOverlay.shared.showStatus("✦ AI 控制中 · 按 Esc 停止", near: targetPoint)
            }
        )
        switch decision {
        case .ready:
            VirtualCursorOverlay.shared.showStatus("✦ AI 控制中 · 按 Esc 停止", near: targetPoint)
            return nil
        case .abortedByUser:
            VirtualCursorOverlay.shared.dismissAll()
            return .executionFailed("Aborted by user (Esc pressed). Stop automation and hand control back to the user.")
        case .userBusy(let waitedMs):
            VirtualCursorOverlay.shared.hideStatus()
            return .executionFailed("user_busy: User stayed active for \(waitedMs)ms; do not stop the conversation—wait briefly and retry automatically.")
        }
    }

    public static func shouldMarkFocusSwitched(savedFrontPid: pid_t?, targetPid: pid_t) -> Bool {
        guard let savedFrontPid, targetPid > 0 else { return false }
        return savedFrontPid != targetPid
    }

    public static func waitForAppActivation(
        timeoutMs: Int = 120,
        pollIntervalMs: Int = 15,
        settleMs: Int = 35,
        isFrontmost: () -> Bool,
        sleepMs: (Int) -> Void = { ms in
            if ms > 0 { usleep(useconds_t(ms) * 1000) }
        }
    ) -> Bool {
        var elapsed = 0
        while true {
            if isFrontmost() {
                sleepMs(settleMs)
                return true
            }
            if elapsed >= timeoutMs {
                sleepMs(settleMs)
                return false
            }
            let step = min(max(1, pollIntervalMs), timeoutMs - elapsed)
            sleepMs(step)
            elapsed += step
        }
    }

    private static func ensureTargetAppFrontmostIfNeeded(pid: pid_t?, session: ExecutionSessionState) {
        guard let pid, pid > 0 else { return }
        if session.activeTargetPid == pid, WindowEngine.frontmostApp()?.pid == pid {
            return
        }
        guard let running = NSRunningApplication(processIdentifier: pid) else { return }
        if WindowEngine.frontmostApp()?.pid != pid {
            WindowEngine.activateRunningApp(running)
            _ = waitForAppActivation(timeoutMs: 120, pollIntervalMs: 15, settleMs: 35) {
                WindowEngine.frontmostApp()?.pid == pid
            }
            if shouldMarkFocusSwitched(savedFrontPid: session.savedFrontApp?.pid, targetPid: pid) {
                session.didSwitchFocus = true
            }
        }
        session.activeTargetPid = pid
    }

    private static func restoreCursorPosition(_ point: CGPoint) {
        if let src = CGEventSource(stateID: .combinedSessionState) {
            src.localEventsSuppressionInterval = 0.0
        }
        CGWarpMouseCursorPosition(point)
        CGAssociateMouseAndMouseCursorPosition(1)
    }

    static func resolveTarget(
        ref: String?,
        x: Double?,
        y: Double?,
        imageX: Double?,
        imageY: Double?
    ) -> Result<ResolvedTarget, EngineError> {
        if let ref, !ref.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let norm = ElementStore.normalizeRef(ref)
            if norm.hasPrefix("@e"), let stored = ElementStore.shared.getAXElement(norm) {
                let latestFrame = AXEngine.refreshFrame(stored.element) ?? stored.frame
                let center = CGPoint(x: latestFrame.midX, y: latestFrame.midY)
                return .success(.ax(stored, point: center))
            }
            if norm.hasPrefix("@t"), let stored = ElementStore.shared.getOCRElement(norm) {
                let center = CGPoint(x: stored.frame.midX, y: stored.frame.midY)
                return .success(.ocr(stored, point: center))
            }
            return .failure(.notFound("Element ref '\(ref)' not found in current session. Run cu_ui_tree or cu_find_text first."))
        }

        if let imageX, let imageY {
            guard let target = ElementStore.shared.resolveImageTarget(imageX: imageX, imageY: imageY) else {
                return .failure(.notFound("No prior cu_screenshot found to map image_x/image_y coordinates."))
            }
            return .success(.captured(target))
        }

        if let x, let y {
            return .success(.point(CGPoint(x: x, y: y)))
        }

        return .failure(.invalidArguments("Target required: provide ref (@eN/@tN), (x, y), or (image_x, image_y)."))
    }

    private static func point(for target: ResolvedTarget) -> CGPoint {
        switch target {
        case .ax(_, let pt), .ocr(_, let pt), .point(let pt):
            return pt
        case .captured(let cap):
            return cap.point
        }
    }

    private static func bundleId(for target: ResolvedTarget) -> String? {
        switch target {
        case .ax(let stored, _): return stored.bundleId.isEmpty ? nil : stored.bundleId
        case .ocr(let stored, _): return stored.bundleId.isEmpty ? nil : stored.bundleId
        case .captured(let cap): return cap.bundleId.isEmpty ? nil : cap.bundleId
        case .point: return nil
        }
    }

    private static func pid(for target: ResolvedTarget) -> pid_t? {
        switch target {
        case .ax(let stored, _): return stored.pid > 0 ? stored.pid : nil
        case .ocr(let stored, _): return stored.pid > 0 ? stored.pid : nil
        case .captured(let cap): return cap.pid > 0 ? cap.pid : nil
        case .point: return nil
        }
    }

    private static func rawRole(for target: ResolvedTarget) -> String? {
        if case .ax(let stored, _) = target { return stored.rawRole }
        return nil
    }

    private static func currentFocusedRole(pid: pid_t?) -> String? {
        let axApp = pid.map { AXUIElementCreateApplication($0) } ?? AXUIElementCreateSystemWide()
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              let focusedRef, CFGetTypeID(focusedRef) == AXUIElementGetTypeID() else {
            return nil
        }
        return AXEngine.effectiveRawRole(focusedRef as! AXUIElement)
    }

    private static func chooseTypeMethod(requested: String, text: String) -> String {
        if requested == "unicode" || requested == "paste" {
            return requested
        }
        let isShortASCII = text.count <= 40 && !text.contains("\n") && !text.contains("\r") && text.unicodeScalars.allSatisfy { $0.isASCII }
        return isShortASCII ? "unicode" : "paste"
    }

    private static func postSynthetic(_ event: CGEvent?) {
        guard let event else { return }
        event.setIntegerValueField(.eventSourceUserData, value: UserActivityGuard.syntheticEventTag)
        event.post(tap: .cghidEventTap)
    }

    private static func typeUnicodeChunks(_ text: String) {
        let units = Array(text.utf16)
        let chunkSize = 20
        var offset = 0
        let source = CGEventSource(stateID: .privateState)
        while offset < units.count {
            let end = min(units.count, offset + chunkSize)
            var slice = Array(units[offset..<end])
            if let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
               let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) {
                down.keyboardSetUnicodeString(stringLength: slice.count, unicodeString: &slice)
                up.keyboardSetUnicodeString(stringLength: slice.count, unicodeString: &slice)
                postSynthetic(down)
                postSynthetic(up)
            }
            offset = end
            if offset < units.count {
                usleep(4_000)
            }
        }
    }

    private static func pasteTextSafely(_ text: String) {
        let pb = NSPasteboard.general
        let hadString = pb.string(forType: .string)
        let prevChangeCount = pb.changeCount

        pb.clearContents()
        pb.setString(text, forType: .string)
        usleep(15_000)
        _ = sendHotkey("cmd+v")
        usleep(80_000)

        if let hadString, pb.changeCount != prevChangeCount {
            pb.clearContents()
            pb.setString(hadString, forType: .string)
        }
    }

    private static func postMouseMove(to pt: CGPoint) {
        let source = CGEventSource(stateID: .privateState)
        let move = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: pt, mouseButton: .left)
        postSynthetic(move)
    }

    private static func postLeftClick(at pt: CGPoint, clickCount: Int64) {
        let source = CGEventSource(stateID: .privateState)
        postMouseMove(to: pt)
        usleep(8_000)
        for i in 1...clickCount {
            let down = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: pt, mouseButton: .left)
            let up = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: pt, mouseButton: .left)
            down?.setIntegerValueField(.mouseEventClickState, value: i)
            up?.setIntegerValueField(.mouseEventClickState, value: i)
            postSynthetic(down)
            usleep(12_000)
            postSynthetic(up)
            if i < clickCount { usleep(25_000) }
        }
    }

    private static func postRightClick(at pt: CGPoint) {
        let source = CGEventSource(stateID: .privateState)
        postMouseMove(to: pt)
        usleep(8_000)
        let down = CGEvent(mouseEventSource: source, mouseType: .rightMouseDown, mouseCursorPosition: pt, mouseButton: .right)
        let up = CGEvent(mouseEventSource: source, mouseType: .rightMouseUp, mouseCursorPosition: pt, mouseButton: .right)
        postSynthetic(down)
        usleep(15_000)
        postSynthetic(up)
    }

    private static func postDrag(from p1: CGPoint, to p2: CGPoint) {
        let source = CGEventSource(stateID: .privateState)
        postMouseMove(to: p1)
        usleep(15_000)
        let down = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: p1, mouseButton: .left)
        postSynthetic(down)
        usleep(30_000)

        let steps = 12
        for i in 1...steps {
            let t = Double(i) / Double(steps)
            let pt = CGPoint(x: p1.x + (p2.x - p1.x) * t, y: p1.y + (p2.y - p1.y) * t)
            let drag = CGEvent(mouseEventSource: source, mouseType: .leftMouseDragged, mouseCursorPosition: pt, mouseButton: .left)
            postSynthetic(drag)
            usleep(10_000)
        }

        usleep(20_000)
        let up = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: p2, mouseButton: .left)
        postSynthetic(up)
    }

    private static func postScroll(dx: Int32, dy: Int32) {
        let source = CGEventSource(stateID: .privateState)
        let event = CGEvent(
            scrollWheelEvent2Source: source,
            units: .pixel,
            wheelCount: 2,
            wheel1: dy,
            wheel2: dx,
            wheel3: 0
        )
        postSynthetic(event)
    }

    public struct ParsedHotkey: Equatable {
        public let keyCode: CGKeyCode
        public let flags: CGEventFlags
    }

    public static func parseHotkey(_ spec: String) -> ParsedHotkey? {
        let parts = spec
            .lowercased()
            .split(separator: "+")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        guard !parts.isEmpty else { return nil }

        var flags: CGEventFlags = []
        var mainKey: String?

        for part in parts {
            switch part {
            case "cmd", "command", "meta", "super":
                flags.insert(.maskCommand)
            case "ctrl", "control":
                flags.insert(.maskControl)
            case "opt", "option", "alt":
                flags.insert(.maskAlternate)
            case "shift":
                flags.insert(.maskShift)
            case "fn":
                flags.insert(.maskSecondaryFn)
            default:
                mainKey = part
            }
        }

        guard let mainKey, let code = keyCodeMap[mainKey] else {
            return nil
        }
        return ParsedHotkey(keyCode: code, flags: flags)
    }

    public static func sendHotkey(_ spec: String) -> Result<Void, EngineError> {
        guard let parsed = parseHotkey(spec) else {
            return .failure(.invalidArguments("Unsupported key specification '\(spec)'."))
        }
        let source = CGEventSource(stateID: .privateState)
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: parsed.keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: parsed.keyCode, keyDown: false) else {
            return .failure(.executionFailed("Failed to construct CGEvent for key '\(spec)'."))
        }
        down.flags = parsed.flags
        up.flags = parsed.flags
        postSynthetic(down)
        usleep(12_000)
        postSynthetic(up)
        return .success(())
    }

    public static let keyCodeMap: [String: CGKeyCode] = [
        "a": CGKeyCode(kVK_ANSI_A), "b": CGKeyCode(kVK_ANSI_B), "c": CGKeyCode(kVK_ANSI_C),
        "d": CGKeyCode(kVK_ANSI_D), "e": CGKeyCode(kVK_ANSI_E), "f": CGKeyCode(kVK_ANSI_F),
        "g": CGKeyCode(kVK_ANSI_G), "h": CGKeyCode(kVK_ANSI_H), "i": CGKeyCode(kVK_ANSI_I),
        "j": CGKeyCode(kVK_ANSI_J), "k": CGKeyCode(kVK_ANSI_K), "l": CGKeyCode(kVK_ANSI_L),
        "m": CGKeyCode(kVK_ANSI_M), "n": CGKeyCode(kVK_ANSI_N), "o": CGKeyCode(kVK_ANSI_O),
        "p": CGKeyCode(kVK_ANSI_P), "q": CGKeyCode(kVK_ANSI_Q), "r": CGKeyCode(kVK_ANSI_R),
        "s": CGKeyCode(kVK_ANSI_S), "t": CGKeyCode(kVK_ANSI_T), "u": CGKeyCode(kVK_ANSI_U),
        "v": CGKeyCode(kVK_ANSI_V), "w": CGKeyCode(kVK_ANSI_W), "x": CGKeyCode(kVK_ANSI_X),
        "y": CGKeyCode(kVK_ANSI_Y), "z": CGKeyCode(kVK_ANSI_Z),
        "0": CGKeyCode(kVK_ANSI_0), "1": CGKeyCode(kVK_ANSI_1), "2": CGKeyCode(kVK_ANSI_2),
        "3": CGKeyCode(kVK_ANSI_3), "4": CGKeyCode(kVK_ANSI_4), "5": CGKeyCode(kVK_ANSI_5),
        "6": CGKeyCode(kVK_ANSI_6), "7": CGKeyCode(kVK_ANSI_7), "8": CGKeyCode(kVK_ANSI_8),
        "9": CGKeyCode(kVK_ANSI_9),
        "return": CGKeyCode(kVK_Return), "enter": CGKeyCode(kVK_Return),
        "tab": CGKeyCode(kVK_Tab), "space": CGKeyCode(kVK_Space),
        "escape": CGKeyCode(kVK_Escape), "esc": CGKeyCode(kVK_Escape),
        "delete": CGKeyCode(kVK_Delete), "backspace": CGKeyCode(kVK_Delete),
        "forwarddelete": CGKeyCode(kVK_ForwardDelete),
        "up": CGKeyCode(kVK_UpArrow), "down": CGKeyCode(kVK_DownArrow),
        "left": CGKeyCode(kVK_LeftArrow), "right": CGKeyCode(kVK_RightArrow),
        "home": CGKeyCode(kVK_Home), "end": CGKeyCode(kVK_End),
        "pageup": CGKeyCode(kVK_PageUp), "pagedown": CGKeyCode(kVK_PageDown),
        "f1": CGKeyCode(kVK_F1), "f2": CGKeyCode(kVK_F2), "f3": CGKeyCode(kVK_F3),
        "f4": CGKeyCode(kVK_F4), "f5": CGKeyCode(kVK_F5), "f6": CGKeyCode(kVK_F6),
        "f7": CGKeyCode(kVK_F7), "f8": CGKeyCode(kVK_F8), "f9": CGKeyCode(kVK_F9),
        "f10": CGKeyCode(kVK_F10), "f11": CGKeyCode(kVK_F11), "f12": CGKeyCode(kVK_F12),
        "-": CGKeyCode(kVK_ANSI_Minus), "minus": CGKeyCode(kVK_ANSI_Minus),
        "=": CGKeyCode(kVK_ANSI_Equal), "equal": CGKeyCode(kVK_ANSI_Equal),
        "[": CGKeyCode(kVK_ANSI_LeftBracket), "]": CGKeyCode(kVK_ANSI_RightBracket),
        "\\": CGKeyCode(kVK_ANSI_Backslash), ";": CGKeyCode(kVK_ANSI_Semicolon),
        "'": CGKeyCode(kVK_ANSI_Quote), ",": CGKeyCode(kVK_ANSI_Comma),
        ".": CGKeyCode(kVK_ANSI_Period), "/": CGKeyCode(kVK_ANSI_Slash),
        "`": CGKeyCode(kVK_ANSI_Grave),
    ]
}
