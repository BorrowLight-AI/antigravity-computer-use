import AppKit
import ApplicationServices
import Carbon.HIToolbox

extension InputEngine {
    static func performBackgroundStep(
        _ step: ActionStep, appQuery: String?, previousApp: inout NSRunningApplication?, confirmed: Bool
    ) throws -> String {
        switch step.type {
        case "launch_app":
            guard step.background, let appQuery else {
                throw EngineError.invalidArguments("Background launch needs a running app name and background=true.")
            }
            let app = try WindowEngine.exactApp(appQuery)
            previousApp = app
            return "App already running (pid=\(app.processIdentifier))."
        case "focus_app", "double_click", "right_click", "move", "drag", "scroll":
            throw EngineError.executionFailed("Stopped: '\(step.type)' requires foreground interaction in this version.")
        case "click", "type", "key":
            break
        default:
            throw EngineError.invalidArguments("Unknown action type '\(step.type)'.")
        }
        if step.type == "click" && !step.preferAX || step.type == "type" && step.method == "paste" {
            throw EngineError.executionFailed("Stopped: physical clicks and shared clipboard paste require foreground mode.")
        }
        try checkBackgroundSafety(step, bundle: nil, element: nil, confirmed: confirmed)
        let target: ResolvedTarget?
        if step.ref != nil || step.x != nil || step.y != nil || step.imageX != nil || step.imageY != nil {
            target = try resolveTarget(ref: step.ref, x: step.x, y: step.y, imageX: step.imageX, imageY: step.imageY).get()
        } else {
            target = nil
        }
        let explicitApp = try appQuery.map(WindowEngine.exactApp)
        let app: NSRunningApplication
        if let targetApp = try referencedApplication(target) {
            guard explicitApp == nil || explicitApp?.processIdentifier == targetApp.processIdentifier else {
                throw EngineError.invalidArguments("The ref or screenshot belongs to a different app.")
            }
            app = targetApp
        } else if let bound = explicitApp ?? previousApp {
            app = bound
        } else {
            throw EngineError.invalidArguments("Specify the background app or a ref from its window.")
        }
        guard WindowEngine.hasAccessibilityPermission() else {
            throw EngineError.permissionDenied("Accessibility permission is required for background input.")
        }
        try WindowEngine.requireBackgroundApp(app)
        let pid = app.processIdentifier
        let axApp = AXUIElementCreateApplication(pid)
        AXUIElementSetAttributeValue(axApp, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        let element = try target.map { try backgroundElement($0, app: axApp, pid: pid) }
        try checkBackgroundSafety(step, bundle: app.bundleIdentifier, element: element, confirmed: confirmed)
        let message: String
        switch step.type {
        case "click":
            guard let element else { throw EngineError.invalidArguments("A background click requires a target control.") }
            try WindowEngine.requireBackgroundApp(app)
            if let axMessage = try performSilentAXPressOrFocus(target: target, element: element, pid: pid) {
                message = axMessage
            } else {
                throw EngineError.executionFailed("Stopped: this control has no background press action.")
            }
        case "key":
            guard let key = step.key, let parsed = parseHotkey(key) else {
                throw EngineError.invalidArguments("Unsupported or missing key.")
            }
            if let element { try requireFocused(element, app: axApp) }
            try postBackgroundKey(code: parsed.keyCode, flags: parsed.flags, units: [], to: app)
            message = "Dispatched \(key) to pid=\(pid); verify in the target app"
        default:
            guard let field = element ?? axElement(axApp, kAXFocusedUIElementAttribute) else {
                throw EngineError.executionFailed("No editable control identified in the background app.")
            }
            try checkBackgroundSafety(step, bundle: app.bundleIdentifier, element: field, confirmed: confirmed)
            message = try writeBackgroundText(step, field: field, app: app, axApp: axApp)
        }
        previousApp = app
        return message
    }

    static func trySilentAXClick(target: ResolvedTarget, appQuery: String?, confirmed: Bool) -> Result<String, EngineError>? {
        do {
            try checkBackgroundSafety(ActionStep(from: ["type": "click"]), bundle: nil, element: nil, confirmed: confirmed)
            guard let app = try resolveTieredTargetApp(target: target, appQuery: appQuery) else {
                return nil
            }
            guard WindowEngine.hasAccessibilityPermission() else {
                return nil
            }
            let pid = app.processIdentifier
            let axApp = AXUIElementCreateApplication(pid)
            AXUIElementSetAttributeValue(axApp, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            let element = try backgroundElement(target, app: axApp, pid: pid)
            try checkBackgroundSafety(ActionStep(from: ["type": "click"]), bundle: app.bundleIdentifier, element: element, confirmed: confirmed)
            guard let msg = try performSilentAXPressOrFocus(target: target, element: element, pid: pid) else {
                return nil
            }
            return .success("\(msg) (zero-focus)")
        } catch let err as EngineError {
            if case .safetyBlocked = err {
                return .failure(err)
            }
            return nil
        } catch {
            return nil
        }
    }

    static func trySilentAXType(
        step: ActionStep,
        target: ResolvedTarget?,
        appQuery: String?,
        confirmed: Bool
    ) -> Result<String, EngineError>? {
        guard step.method == "auto" || step.method == "ax", let text = step.text else {
            return nil
        }
        do {
            try checkBackgroundSafety(step, bundle: nil, element: nil, confirmed: confirmed)
            guard let app = try resolveTieredTargetApp(target: target, appQuery: appQuery),
                  WindowEngine.hasAccessibilityPermission() else {
                return nil
            }
            let pid = app.processIdentifier
            let axApp = AXUIElementCreateApplication(pid)
            AXUIElementSetAttributeValue(axApp, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            let element = try target.map { try backgroundElement($0, app: axApp, pid: pid) }
            try checkBackgroundSafety(step, bundle: app.bundleIdentifier, element: element, confirmed: confirmed)
            guard let field = element ?? axElement(axApp, kAXFocusedUIElementAttribute) else {
                return nil
            }
            try checkBackgroundSafety(step, bundle: app.bundleIdentifier, element: field, confirmed: confirmed)

            var owner: pid_t = 0
            guard AXUIElementGetPid(field, &owner) == .success, owner == pid else {
                return nil
            }
            let role = WindowEngine.axString(field, kAXRoleAttribute as CFString) ?? ""
            let isTextControl = editableTextRoles.contains(role)
            let isWebEditable = role == "AXWebArea" || role == "AXGroup"
            let replaceAll = step.clear || step.method == "ax"
            let attribute = (replaceAll ? kAXValueAttribute : kAXSelectedTextAttribute) as CFString
            var writable = DarwinBoolean(false)
            var canWrite = AXUIElementIsAttributeSettable(field, attribute, &writable) == .success && writable.boolValue
            if !canWrite, !replaceAll, isTextControl {
                _ = AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                usleep(20_000)
                writable = DarwinBoolean(false)
                canWrite = AXUIElementIsAttributeSettable(field, attribute, &writable) == .success && writable.boolValue
            }
            guard canWrite, (replaceAll ? isTextControl : (isTextControl || isWebEditable)) else {
                return nil
            }
            if step.submit {
                guard CGPreflightPostEventAccess() else { return nil }
                try ensureBackgroundFocus(field, app: axApp)
            }
            guard AXUIElementSetAttributeValue(field, attribute, text as CFString) == .success else {
                return nil
            }
            if step.submit {
                try ensureBackgroundFocus(field, app: axApp)
                try postTargetedKeyWithoutForegroundCheck(code: CGKeyCode(kVK_Return), flags: [], to: pid)
            }
            return .success("type \(text.count) chars via AX (zero-focus)\(step.submit ? " + Return dispatched" : "")")
        } catch let err as EngineError {
            if case .safetyBlocked = err {
                return .failure(err)
            }
            return nil
        } catch {
            return nil
        }
    }

    static func trySilentAXRightClick(target: ResolvedTarget, appQuery: String?, confirmed: Bool) -> Result<String, EngineError>? {
        do {
            try checkBackgroundSafety(ActionStep(from: ["type": "right_click"]), bundle: nil, element: nil, confirmed: confirmed)
            guard let app = try resolveTieredTargetApp(target: target, appQuery: appQuery),
                  WindowEngine.hasAccessibilityPermission() else {
                return nil
            }
            let pid = app.processIdentifier
            let axApp = AXUIElementCreateApplication(pid)
            AXUIElementSetAttributeValue(axApp, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            let element = try backgroundElement(target, app: axApp, pid: pid)
            try checkBackgroundSafety(ActionStep(from: ["type": "right_click"]), bundle: app.bundleIdentifier, element: element, confirmed: confirmed)
            guard let menuHost = actionCapableElement(element, pid: pid, action: kAXShowMenuAction as String),
                  AXUIElementPerformAction(menuHost, kAXShowMenuAction as CFString) == .success else {
                return nil
            }
            return .success("right_click via AXShowMenu (zero-focus)")
        } catch let err as EngineError {
            if case .safetyBlocked = err {
                return .failure(err)
            }
            return nil
        } catch {
            return nil
        }
    }

    static func trySilentBackgroundKey(step: ActionStep, appQuery: String?, confirmed: Bool) -> Result<String, EngineError>? {
        guard let keySpec = step.key, isSafeBackgroundKey(keySpec),
              let parsed = parseHotkey(keySpec),
              CGPreflightPostEventAccess(),
              let appQuery, !appQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        do {
            try checkBackgroundSafety(step, bundle: nil, element: nil, confirmed: confirmed)
            guard let app = WindowEngine.resolveApp(namedOrBundleId: appQuery)?.runningApp else {
                return nil
            }
            let pid = app.processIdentifier
            let axApp = AXUIElementCreateApplication(pid)
            guard let focused = axElement(axApp, kAXFocusedUIElementAttribute) else {
                return nil
            }
            var owner: pid_t = 0
            guard AXUIElementGetPid(focused, &owner) == .success, owner == pid else {
                return nil
            }
            let role = WindowEngine.axString(focused, kAXRoleAttribute as CFString) ?? ""
            guard editableTextRoles.contains(role) || role == "AXWebArea" else {
                return nil
            }
            try checkBackgroundSafety(step, bundle: app.bundleIdentifier, element: focused, confirmed: confirmed)
            try postTargetedKeyWithoutForegroundCheck(code: parsed.keyCode, flags: parsed.flags, to: pid)
            return .success("key \(keySpec) via pid (zero-focus)")
        } catch let err as EngineError {
            if case .safetyBlocked = err {
                return .failure(err)
            }
            return nil
        } catch {
            return nil
        }
    }

    private static func actionCapableElement(_ hit: AXUIElement, pid: pid_t, action: String) -> AXUIElement? {
        var current: AXUIElement? = hit
        for _ in 0..<8 {
            guard let element = current else { break }
            var owner: pid_t = 0
            guard AXUIElementGetPid(element, &owner) == .success, owner == pid,
                  let role = WindowEngine.axString(element, kAXRoleAttribute as CFString),
                  role != "AXWindow", role != "AXApplication" else { break }
            var actions: CFArray?
            if AXUIElementCopyActionNames(element, &actions) == .success,
               (actions as? [String])?.contains(action) == true {
                return element
            }
            current = axElement(element, kAXParentAttribute)
        }
        return nil
    }

    private static func resolveTieredTargetApp(target: ResolvedTarget?, appQuery: String?) throws -> NSRunningApplication? {
        if let refApp = try referencedApplication(target) {
            return refApp
        }
        if let appQuery, !appQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return WindowEngine.resolveApp(namedOrBundleId: appQuery)?.runningApp
        }
        return nil
    }

    private static func performSilentAXPressOrFocus(
        target: ResolvedTarget?,
        element: AXUIElement,
        pid: pid_t
    ) throws -> String? {
        if case .ax = target {
            if AXUIElementPerformAction(element, kAXPressAction as CFString) == .success {
                return "Clicked via AXPress"
            }
            if isEditableTextElement(element), AXEngine.setAXFocus(element) {
                return "Focused background control via AXFocused"
            }
            if let button = try? pressableElement(element, pid: pid),
               AXUIElementPerformAction(button, kAXPressAction as CFString) == .success {
                return "Clicked via AXPress"
            }
            return nil
        }
        if let button = try? pressableElement(element, pid: pid),
           AXUIElementPerformAction(button, kAXPressAction as CFString) == .success {
            return "Clicked via AXPress"
        }
        if let textTarget = focusableTextElement(element, pid: pid), AXEngine.setAXFocus(textTarget) {
            return "Focused background control via AXFocused"
        }
        return nil
    }

    private static func postTargetedKeyWithoutForegroundCheck(code: CGKeyCode, flags: CGEventFlags, to pid: pid_t) throws {
        guard let source = CGEventSource(stateID: .privateState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false) else {
            throw EngineError.executionFailed("Could not create targeted keyboard events.")
        }
        down.flags = flags
        up.flags = flags
        down.postToPid(pid)
        up.postToPid(pid)
    }

    private static func referencedApplication(_ target: ResolvedTarget?) throws -> NSRunningApplication? {
        let pid: pid_t
        let bundle: String
        switch target {
        case .ax(let item, _): (pid, bundle) = (item.pid, item.bundleId)
        case .ocr(let item, _): (pid, bundle) = (item.pid, item.bundleId)
        case .captured(let item): (pid, bundle) = (item.pid, item.bundleId)
        case nil, .point: return nil
        }
        guard pid > 0, let app = NSRunningApplication(processIdentifier: pid),
              bundle.isEmpty || app.bundleIdentifier == bundle else {
            throw EngineError.notFound("Target no longer identifies a running app. Inspect its window again.")
        }
        return app
    }

    private static func axElement(_ parent: AXUIElement, _ attribute: String) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(parent, attribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private static func backgroundElement(_ target: ResolvedTarget, app: AXUIElement, pid: pid_t) throws -> AXUIElement {
        let point: CGPoint
        let windowID: UInt32?
        let captureFrame: CGRect?
        switch target {
        case .ax(let item, _):
            var owner: pid_t = 0
            guard AXUIElementGetPid(item.element, &owner) == .success, owner == pid else {
                throw EngineError.notFound("Stale accessibility ref. Inspect the window again.")
            }
            return item.element
        case .point(let pt): (point, windowID, captureFrame) = (pt, nil, nil)
        case .ocr(let item, let pt): (point, windowID, captureFrame) = (pt, item.windowId, item.windowFrame)
        case .captured(let item):
            (point, windowID, captureFrame) = (item.point, item.windowId, item.windowFrame)
        }
        var windows = WindowEngine.visibleWindows().filter { $0.pid == pid && $0.frame.contains(point) }
        if windows.isEmpty, windowID != nil {
            windows = WindowEngine.windowsForPid(pid, includeOffscreen: true).filter { $0.frame.contains(point) }
        }
        let candidates = windows.filter { windowID == nil || $0.windowId == windowID }
        guard candidates.count == 1, let window = candidates.first,
              windows.filter({ WindowEngine.framesApproximatelyEqual($0.frame, window.frame, tolerance: 4.0) }).count == 1,
              captureFrame.map({ WindowEngine.framesApproximatelyEqual($0, window.frame, tolerance: 4.0) }) ?? true else {
            throw EngineError.notFound("Cannot bind point to one unchanged target window. Inspect the window again.")
        }
        var hit: AXUIElement?
        var owner: pid_t = 0
        guard AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &hit) == .success,
              let hit, AXUIElementGetPid(hit, &owner) == .success, owner == pid,
              let hitWindow = axElement(hit, kAXWindowAttribute),
              let hitFrame = WindowEngine.axFrame(hitWindow),
              WindowEngine.framesApproximatelyEqual(hitFrame, window.frame, tolerance: 4.0) else {
            throw EngineError.executionFailed("Stopped: no accessible control at this point in the target window.")
        }
        return hit
    }

    private static let editableTextRoles: Set<String> = [
        "AXTextField", "AXTextArea", "AXComboBox", "AXSearchField", "AXSecureTextField"
    ]

    private static func isEditableTextElement(_ element: AXUIElement) -> Bool {
        let role = WindowEngine.axString(element, kAXRoleAttribute as CFString) ?? ""
        return editableTextRoles.contains(role)
    }

    private static func focusableTextElement(_ hit: AXUIElement, pid: pid_t) -> AXUIElement? {
        var current: AXUIElement? = hit
        for _ in 0..<8 {
            guard let element = current else { break }
            var owner: pid_t = 0
            guard AXUIElementGetPid(element, &owner) == .success, owner == pid,
                  let role = WindowEngine.axString(element, kAXRoleAttribute as CFString),
                  role != "AXWindow", role != "AXApplication" else { break }
            if editableTextRoles.contains(role) {
                var settable = DarwinBoolean(false)
                if AXUIElementIsAttributeSettable(element, kAXFocusedAttribute as CFString, &settable) == .success,
                   settable.boolValue {
                    return element
                }
            }
            current = axElement(element, kAXParentAttribute)
        }
        return nil
    }

    private static func pressableElement(_ hit: AXUIElement, pid: pid_t) throws -> AXUIElement {
        var current: AXUIElement? = hit
        for _ in 0..<8 {
            guard let element = current else { break }
            var owner: pid_t = 0
            guard AXUIElementGetPid(element, &owner) == .success, owner == pid,
                  let role = WindowEngine.axString(element, kAXRoleAttribute as CFString),
                  role != "AXWindow", role != "AXApplication" else { break }
            var actions: CFArray?
            if AXUIElementCopyActionNames(element, &actions) == .success,
               (actions as? [String])?.contains(kAXPressAction) == true {
                return element
            }
            current = axElement(element, kAXParentAttribute)
        }
        throw EngineError.executionFailed("Stopped: this control has no background press action.")
    }

    private static func requireFocused(_ field: AXUIElement, app: AXUIElement) throws {
        guard let focused = axElement(app, kAXFocusedUIElementAttribute), CFEqual(focused, field) else {
            throw EngineError.executionFailed("Stopped: this control does not have the target app's input focus.")
        }
    }

    private static func ensureBackgroundFocus(_ field: AXUIElement, app axApp: AXUIElement) throws {
        if let focused = axElement(axApp, kAXFocusedUIElementAttribute), CFEqual(focused, field) {
            return
        }
        // Intra-app AXFocused sets control focus inside the target process without raising or activating it.
        _ = AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        usleep(20_000)
        try requireFocused(field, app: axApp)
    }

    private static func checkBackgroundSafety(_ step: ActionStep, bundle: String?, element: AXUIElement?, confirmed: Bool) throws {
        let role = element.map { AXEngine.effectiveRawRole($0) }
        let safety = SafetyGuard.checkAction(actionType: step.type, targetBundleId: bundle,
                                             targetRawRole: role,
                                             key: step.key, confirmed: confirmed)
        if !safety.allowed { throw EngineError.safetyBlocked(safety.reason ?? "Blocked background input.") }
    }

    private static func writeBackgroundText(_ step: ActionStep, field: AXUIElement, app: NSRunningApplication, axApp: AXUIElement) throws -> String {
        guard let text = step.text else { throw EngineError.invalidArguments("Missing text.") }
        guard ["auto", "ax", "unicode"].contains(step.method) else {
            throw EngineError.invalidArguments("Unsupported background text method.")
        }
        var owner: pid_t = 0
        guard AXUIElementGetPid(field, &owner) == .success, owner == app.processIdentifier else {
            throw EngineError.executionFailed("The text field belongs to a different process.")
        }
        let role = WindowEngine.axString(field, kAXRoleAttribute as CFString) ?? ""
        let isTextControl = editableTextRoles.contains(role)
        let isWebEditable = role == "AXWebArea" || role == "AXGroup"
        let replaceAll = step.clear || step.method == "ax"
        let attribute = (replaceAll ? kAXValueAttribute : kAXSelectedTextAttribute) as CFString
        var writable = DarwinBoolean(false)
        var canWrite = AXUIElementIsAttributeSettable(field, attribute, &writable) == .success && writable.boolValue
        if !canWrite, !replaceAll, step.method != "unicode", isTextControl {
            _ = AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            usleep(20_000)
            writable = DarwinBoolean(false)
            canWrite = AXUIElementIsAttributeSettable(field, attribute, &writable) == .success && writable.boolValue
        }
        let directWrite = step.method != "unicode" && canWrite
        if step.submit || !directWrite {
            guard CGPreflightPostEventAccess() else {
                throw EngineError.permissionDenied("macOS has not granted permission to post keyboard events.")
            }
        }
        if step.submit { try ensureBackgroundFocus(field, app: axApp) }
        try WindowEngine.requireBackgroundApp(app)
        if directWrite {
            guard replaceAll ? isTextControl : (isTextControl || isWebEditable) else {
                throw EngineError.executionFailed("Stopped: a text field is required to update contents directly.")
            }
            guard AXUIElementSetAttributeValue(field, attribute, text as CFString) == .success else {
                throw EngineError.executionFailed("Background text write was not acknowledged. Inspect the field before retrying.")
            }
        } else {
            guard step.method != "ax", !step.clear else {
                throw EngineError.executionFailed("Stopped: the control cannot replace its contents directly.")
            }
            try ensureBackgroundFocus(field, app: axApp)
            guard isTextControl else {
                throw EngineError.executionFailed("Stopped: no verified editable control for targeted Unicode input.")
            }
            guard let source = CGEventSource(stateID: .privateState) else {
                throw EngineError.executionFailed("Could not create targeted keyboard event source.")
            }
            var sent = 0
            do {
                let clusters = Array(text)
                for (idx, cluster) in clusters.enumerated() {
                    if idx % 8 == 0 || idx == clusters.count - 1 {
                        try requireFocused(field, app: axApp)
                        try WindowEngine.requireBackgroundApp(app)
                    }
                    let chunks = utf16Chunks(for: cluster, maxUnits: 20)
                    for chunk in chunks {
                        try postTargetedUnicodeChunk(chunk, source: source, to: app)
                        usleep(2_000)
                    }
                    sent += 1
                }
            } catch {
                throw EngineError.executionFailed("Dispatched \(sent) Unicode characters before stopping. \(error.localizedDescription)")
            }
        }
        if step.submit {
            do {
                try ensureBackgroundFocus(field, app: axApp)
                try postBackgroundKey(code: CGKeyCode(kVK_Return), flags: [], units: [], to: app)
            } catch {
                throw EngineError.executionFailed("Text was written; Return was not sent. \(error.localizedDescription)")
            }
        }
        let action = directWrite ? "Wrote via accessibility" : "Dispatched Unicode to pid=\(app.processIdentifier)"
        return "\(action) \(text.count) chars\(step.submit ? " + Return dispatched" : "")"
    }

    private static func utf16Chunks(for character: Character, maxUnits: Int) -> [[UInt16]] {
        let scalars = Array(String(character).unicodeScalars)
        var chunks: [[UInt16]] = []
        var current: [UInt16] = []
        for scalar in scalars {
            let units = Array(scalar.utf16)
            if !current.isEmpty && current.count + units.count > maxUnits {
                chunks.append(current)
                current = []
            }
            current.append(contentsOf: units)
        }
        if !current.isEmpty {
            chunks.append(current)
        }
        return chunks
    }

    private static func postTargetedUnicodeChunk(_ units: [UInt16], source: CGEventSource, to app: NSRunningApplication) throws {
        guard !units.isEmpty,
              let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) else {
            throw EngineError.executionFailed("Could not create targeted keyboard events.")
        }
        down.flags = []
        up.flags = []
        down.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
        down.postToPid(app.processIdentifier)
        up.postToPid(app.processIdentifier)
    }

    private static func postBackgroundKey(code: CGKeyCode, flags: CGEventFlags, units: [UInt16], to app: NSRunningApplication) throws {
        guard CGPreflightPostEventAccess() else {
            throw EngineError.permissionDenied("macOS has not granted permission to post keyboard events.")
        }
        let source = CGEventSource(stateID: .privateState)
        guard let source,
              let down = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false) else {
            throw EngineError.executionFailed("Could not create targeted keyboard events.")
        }
        down.flags = flags
        up.flags = flags
        if !units.isEmpty {
            down.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
        }
        try WindowEngine.requireBackgroundApp(app)
        down.postToPid(app.processIdentifier)
        up.postToPid(app.processIdentifier)
    }
}
