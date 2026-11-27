import ApplicationServices
import CoreGraphics
import Foundation

public enum AXEngine {
    public static let interactiveRoles: Set<String> = [
        "AXButton", "AXTextField", "AXTextArea", "AXSearchField", "AXSecureTextField",
        "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXComboBox", "AXMenuItem",
        "AXMenuButton", "AXTab", "AXRadioGroup", "AXLink", "AXSlider",
        "AXDisclosureTriangle", "AXCell", "AXRow", "AXIncrementor", "AXSwitch",
        "AXMenuBarItem"
    ]

    public static let textRoles: Set<String> = [
        "AXStaticText", "AXHeading"
    ]

    public static let compactRoleMap: [String: String] = [
        "AXButton": "button",
        "AXTextField": "textfield",
        "AXTextArea": "textarea",
        "AXSearchField": "searchfield",
        "AXSecureTextField": "password",
        "AXCheckBox": "checkbox",
        "AXRadioButton": "radio",
        "AXPopUpButton": "popup",
        "AXComboBox": "combobox",
        "AXMenuItem": "menuitem",
        "AXMenuButton": "menubutton",
        "AXTab": "tab",
        "AXRadioGroup": "radiogroup",
        "AXLink": "link",
        "AXSlider": "slider",
        "AXDisclosureTriangle": "disclosure",
        "AXCell": "cell",
        "AXRow": "row",
        "AXIncrementor": "stepper",
        "AXSwitch": "switch",
        "AXMenuBarItem": "menubaritem",
        "AXStaticText": "text",
        "AXHeading": "heading",
    ]

    public static func compactRole(_ rawRole: String) -> String {
        if let mapped = compactRoleMap[rawRole] {
            return mapped
        }
        if rawRole.hasPrefix("AX") {
            return String(rawRole.dropFirst(2)).lowercased()
        }
        return rawRole.lowercased()
    }

    public static func effectiveRawRole(_ element: AXUIElement) -> String {
        let subrole = WindowEngine.axString(element, kAXSubroleAttribute as CFString)
        if subrole == "AXSecureTextField" {
            return "AXSecureTextField"
        }
        return WindowEngine.axString(element, kAXRoleAttribute as CFString) ?? "AXUnknown"
    }

    public static func shouldAutoFallbackToOCR(elementCount: Int, query: String?, autoOCR: Bool) -> Bool {
        guard autoOCR else { return false }
        let hasQuery = !(query?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        return hasQuery ? (elementCount == 0) : (elementCount < 5)
    }

    public static func inspectTree(
        appQuery: String?,
        windowId: UInt32?,
        query: String?,
        interactiveOnly: Bool,
        maxDepth: Int,
        maxElements: Int,
        includeText: Bool,
        autoOCR: Bool = true,
        ocrZone: String = "full"
    ) -> Result<String, EngineError> {
        let start = CFAbsoluteTimeGetCurrent()
        guard WindowEngine.hasAccessibilityPermission() else {
            return .failure(.permissionDenied("Accessibility permission is not granted. Enable it in System Settings > Privacy & Security > Accessibility for the host terminal/app."))
        }

        let targetWindow = WindowEngine.resolveTargetWindow(appQuery: appQuery, windowId: windowId)
        let targetApp: AppIdentity? = if let targetWindow {
            AppIdentity(
                pid: targetWindow.pid,
                name: targetWindow.appName,
                bundleId: targetWindow.bundleId,
                runningApp: nil
            )
        } else {
            WindowEngine.resolveApp(namedOrBundleId: appQuery)
        }

        guard let app = targetApp else {
            return .failure(.notFound("No matching running application found for UI tree inspection."))
        }

        let axApp = AXUIElementCreateApplication(app.pid)
        // Ensure Electron / Chromium / web views expose their accessibility tree on demand
        AXUIElementSetAttributeValue(axApp, "AXManualAccessibility" as CFString, kCFBooleanTrue)

        let rootElement = WindowEngine.findAXWindow(pid: app.pid, matching: targetWindow) ?? axApp
        let windowTitle = WindowEngine.axString(rootElement, kAXTitleAttribute as CFString) ?? targetWindow?.title ?? ""
        let screenUnion = WindowEngine.allDisplaysSummary().reduce(CGRect.null) { $0.union($1.bounds) }
        let queryLower = query?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let hasQuery = (queryLower?.isEmpty == false)

        var collected: [StoredAXElement] = []
        var lines: [String] = []
        var visitedCount = 0
        let visitBudget = max(maxElements * 25, 2500)

        func traverse(_ element: AXUIElement, depth: Int) {
            guard depth <= maxDepth,
                  collected.count < maxElements,
                  visitedCount < visitBudget else { return }
            visitedCount += 1

            let rawRole = effectiveRawRole(element)
            let frame = WindowEngine.axFrame(element) ?? .zero

            let isVisibleOnScreen: Bool
            if frame.width <= 0 || frame.height <= 0 {
                isVisibleOnScreen = (depth == 0)
            } else if screenUnion.isNull {
                isVisibleOnScreen = true
            } else {
                isVisibleOnScreen = frame.intersects(screenUnion)
            }

            let isInteractive = interactiveRoles.contains(rawRole)
            let isText = textRoles.contains(rawRole)
            let shouldIncludeRole: Bool = if !interactiveOnly {
                isInteractive || isText || !rawRole.isEmpty
            } else {
                isInteractive || (includeText && isText)
            }

            let title = extractLabel(element, rawRole: rawRole)

            if isVisibleOnScreen && shouldIncludeRole && frame.width > 1 && frame.height > 1 {
                let roleStr = compactRole(rawRole)
                let matchesQuery: Bool
                if let queryLower, hasQuery {
                    let hay = "\(roleStr) \(title)".lowercased()
                    matchesQuery = hay.contains(queryLower)
                } else {
                    matchesQuery = true
                }

                // Skip anonymous interactive wrappers with empty labels unless non-interactive-only or text-input
                let isInputLike = rawRole == "AXTextField" || rawRole == "AXTextArea" || rawRole == "AXSearchField" || rawRole == "AXSecureTextField" || rawRole == "AXComboBox"
                if matchesQuery && (!title.isEmpty || isInputLike || !interactiveOnly) {
                    let refIndex = collected.count + 1
                    let ref = "@e\(refIndex)"
                    let stored = StoredAXElement(
                        ref: ref,
                        element: element,
                        role: roleStr,
                        rawRole: rawRole,
                        title: title,
                        frame: frame,
                        appName: app.name,
                        bundleId: app.bundleId,
                        pid: app.pid
                    )
                    collected.append(stored)
                    lines.append(formatLine(stored: stored))
                }
            }

            // Recurse into children even if parent container was pruned
            guard depth < maxDepth, collected.count < maxElements else { return }
            var childrenRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenRef) == .success,
               let children = childrenRef as? [AXUIElement] {
                for child in children {
                    if collected.count >= maxElements || visitedCount >= visitBudget { break }
                    traverse(child, depth: depth + 1)
                }
            }
        }

        traverse(rootElement, depth: 0)
        ElementStore.shared.replaceAXElements(collected)

        let elapsedMs = Int(((CFAbsoluteTimeGetCurrent() - start) * 1000.0).rounded())
        var header = "app=\"\(app.name)\""
        if !app.bundleId.isEmpty { header += " bundle=\"\(app.bundleId)\"" }
        if !windowTitle.isEmpty { header += " window=\"\(sanitizeInline(windowTitle, maxLen: 50))\"" }
        if let targetWindow { header += " window_id=\(targetWindow.windowId)" }
        header += " count=\(collected.count) elapsed_ms=\(elapsedMs)"

        var sections: [String] = []
        if lines.isEmpty {
            sections.append(header)
            sections.append("(no matching accessible elements)")
        } else {
            sections.append(([header] + lines).joined(separator: "\n"))
        }

        if shouldAutoFallbackToOCR(elementCount: collected.count, query: query, autoOCR: autoOCR),
           WindowEngine.hasScreenRecordingPermission() {
            let ocrApp = app.bundleId.isEmpty ? app.name : app.bundleId
            if case .success(let ocrText) = OCREngine.findText(
                query: query,
                appQuery: ocrApp,
                exact: false,
                languages: nil,
                zone: ocrZone,
                fast: false
            ) {
                sections.append("fallback_ocr=true (AX sparse; auto-ran local OCR in same call)\n\(ocrText)")
            }
        }

        return .success(sections.joined(separator: "\n"))
    }

    public static func performAXPress(_ element: AXUIElement) -> Bool {
        AXUIElementPerformAction(element, kAXPressAction as CFString) == .success
    }

    public static func setAXFocus(_ element: AXUIElement) -> Bool {
        AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success
    }

    public static func setAXValue(_ element: AXUIElement, text: String) -> Bool {
        _ = setAXFocus(element)
        return AXUIElementSetAttributeValue(element, kAXValueAttribute as CFString, text as CFTypeRef) == .success
    }

    public static func refreshFrame(_ element: AXUIElement) -> CGRect? {
        WindowEngine.axFrame(element)
    }

    public static func readElementDetails(ref: String?, appQuery: String?, maxChars: Int) -> Result<String, EngineError> {
        guard WindowEngine.hasAccessibilityPermission() else {
            return .failure(.permissionDenied("Accessibility permission is required."))
        }

        let target: AXUIElement
        let headerPrefix: String

        if let ref, !ref.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard let stored = ElementStore.shared.getAXElement(ref) else {
                return .failure(.notFound("Unknown element ref '\(ref)'. Run cu_ui_tree first."))
            }
            target = stored.element
            headerPrefix = "ref=\(stored.ref) app=\"\(stored.appName)\""
        } else {
            let app = WindowEngine.resolveApp(namedOrBundleId: appQuery)
            let axApp = app.map { AXUIElementCreateApplication($0.pid) } ?? AXUIElementCreateSystemWide()
            var focusedRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(axApp, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
               let focusedRef, CFGetTypeID(focusedRef) == AXUIElementGetTypeID() {
                target = focusedRef as! AXUIElement
                headerPrefix = "focused_element app=\"\(app?.name ?? "system")\""
            } else {
                return .failure(.notFound("No focused UI element found."))
            }
        }

        let rawRole = effectiveRawRole(target)
        let title = WindowEngine.axString(target, kAXTitleAttribute as CFString) ?? ""
        let desc = WindowEngine.axString(target, kAXDescriptionAttribute as CFString) ?? ""
        let value = rawRole == "AXSecureTextField" ? "" : (WindowEngine.axString(target, kAXValueAttribute as CFString) ?? "")
        let placeholder = WindowEngine.axString(target, kAXPlaceholderValueAttribute as CFString) ?? ""
        let frame = WindowEngine.axFrame(target) ?? .zero
        let enabled = WindowEngine.axBool(target, kAXEnabledAttribute as CFString) ?? true
        let focused = WindowEngine.axBool(target, kAXFocusedAttribute as CFString) ?? false

        var actionsRef: CFArray?
        let actions: [String]
        if AXUIElementCopyActionNames(target, &actionsRef) == .success,
           let arr = actionsRef as? [String] {
            actions = arr
        } else {
            actions = []
        }

        let clippedVal = value.count > maxChars ? String(value.prefix(maxChars)) + "...[truncated]" : value
        var out: [String] = [
            "\(headerPrefix) role=\(compactRole(rawRole)) (\(rawRole))",
            "frame=(\(Int(frame.origin.x.rounded())),\(Int(frame.origin.y.rounded())),\(Int(frame.width.rounded())),\(Int(frame.height.rounded()))) enabled=\(enabled) focused=\(focused)",
        ]
        if !title.isEmpty { out.append("title: \(title)") }
        if !desc.isEmpty { out.append("description: \(desc)") }
        if !placeholder.isEmpty { out.append("placeholder: \(placeholder)") }
        if !actions.isEmpty { out.append("actions: \(actions.joined(separator: ", "))") }
        if !clippedVal.isEmpty { out.append("value:\n\(clippedVal)") }

        return .success(out.joined(separator: "\n"))
    }

    private static func extractLabel(_ element: AXUIElement, rawRole: String) -> String {
        let candidates: [String?] = [
            WindowEngine.axString(element, kAXTitleAttribute as CFString),
            WindowEngine.axString(element, kAXDescriptionAttribute as CFString),
            WindowEngine.axString(element, kAXPlaceholderValueAttribute as CFString),
            rawRole == "AXSecureTextField" ? nil : WindowEngine.axString(element, kAXValueAttribute as CFString),
        ]
        for cand in candidates {
            if let text = cand?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                return sanitizeInline(text, maxLen: 60)
            }
        }
        return ""
    }

    private static func formatLine(stored: StoredAXElement) -> String {
        let cx = Int(stored.frame.midX.rounded())
        let cy = Int(stored.frame.midY.rounded())
        let w = Int(stored.frame.width.rounded())
        let h = Int(stored.frame.height.rounded())

        var flags: [String] = []
        if WindowEngine.axBool(stored.element, kAXFocusedAttribute as CFString) == true {
            flags.append("focused")
        }
        if WindowEngine.axBool(stored.element, kAXEnabledAttribute as CFString) == false {
            flags.append("disabled")
        }
        if WindowEngine.axBool(stored.element, kAXSelectedAttribute as CFString) == true {
            flags.append("selected")
        }
        if stored.rawRole == "AXCheckBox" || stored.rawRole == "AXSwitch" {
            if let val = WindowEngine.axString(stored.element, kAXValueAttribute as CFString), val == "1" {
                flags.append("checked")
            }
        }

        let labelPart = stored.title.isEmpty ? "" : " \"\(stored.title)\""
        let flagPart = flags.isEmpty ? "" : " [\(flags.joined(separator: ","))]"
        return "\(stored.ref) \(stored.role)\(labelPart) (\(cx),\(cy) \(w)x\(h))\(flagPart)"
    }

    private static func sanitizeInline(_ text: String, maxLen: Int) -> String {
        let oneLine = text
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\"", with: "'")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if oneLine.count <= maxLen {
            return oneLine
        }
        return String(oneLine.prefix(maxLen - 1)) + "…"
    }
}
