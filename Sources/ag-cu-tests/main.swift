import CoreGraphics
import CuCore
import Foundation

var totalTests = 0
var failedTests = 0
var currentFailures: [String] = []

func runTest(_ name: String, _ body: () -> Void) {
    totalTests += 1
    currentFailures = []
    body()
    if currentFailures.isEmpty {
        print("PASS: \(name)")
    } else {
        failedTests += 1
        print("FAIL: \(name)")
        for msg in currentFailures {
            print("  - \(msg)")
        }
    }
}

func expect(_ condition: Bool, _ message: String, file: StaticString = #filePath, line: UInt = #line) {
    if !condition {
        currentFailures.append("\(message) (\(file):\(line))")
    }
}

func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ message: String, file: StaticString = #filePath, line: UInt = #line) {
    if actual != expected {
        currentFailures.append("\(message): expected \(expected), got \(actual) (\(file):\(line))")
    }
}

func expectApprox(_ actual: Double, _ expected: Double, accuracy: Double = 0.001, _ message: String, file: StaticString = #filePath, line: UInt = #line) {
    if abs(actual - expected) > accuracy {
        currentFailures.append("\(message): expected \(expected)±\(accuracy), got \(actual) (\(file):\(line))")
    }
}

// MARK: - Slice 1: Tracer Bullet (MCP Public Protocol & Status)

runTest("Slice 1: MCP initialize, ping, tools/list, and cu_status") {
    let initResp = MCPServer.handleRequestObject([
        "jsonrpc": "2.0",
        "id": 1,
        "method": "initialize",
        "params": ["protocolVersion": "2025-03-26"]
    ])
    let initResult = initResp?["result"] as? [String: Any]
    expectEqual(initResult?["protocolVersion"] as? String, "2025-03-26", "protocolVersion")
    let serverInfo = initResult?["serverInfo"] as? [String: Any]
    expectEqual(serverInfo?["name"] as? String, "computer-use", "serverInfo.name")

    let notifResp = MCPServer.handleRequestObject([
        "jsonrpc": "2.0",
        "method": "notifications/initialized"
    ])
    expect(notifResp == nil, "notifications/initialized must return nil")

    let pingResp = MCPServer.handleRequestObject([
        "jsonrpc": "2.0",
        "id": "ping-1",
        "method": "ping"
    ])
    expectEqual(pingResp?["id"] as? String, "ping-1", "ping id")
    expect(pingResp?["result"] as? [String: Any] != nil, "ping result must be object")

    let toolsResp = MCPServer.handleRequestObject([
        "jsonrpc": "2.0",
        "id": 2,
        "method": "tools/list"
    ])
    let tools = (toolsResp?["result"] as? [String: Any])?["tools"] as? [[String: Any]]
    expectEqual(tools?.count ?? 0, 8, "tool count")
    let names = Set(tools?.compactMap { $0["name"] as? String } ?? [])
    expectEqual(names, [
        "cu_status", "cu_ui_tree", "cu_find_text", "cu_screenshot",
        "cu_act", "cu_read_element", "cu_clipboard", "cu_window"
    ], "tool names")

    let statusResp = MCPServer.handleRequestObject([
        "jsonrpc": "2.0",
        "id": 3,
        "method": "tools/call",
        "params": [
            "name": "cu_status",
            "arguments": ["include_windows": true]
        ]
    ])
    let statusResult = statusResp?["result"] as? [String: Any]
    expectEqual(statusResult?["isError"] as? Bool, false, "cu_status isError")
    let content = statusResult?["content"] as? [[String: Any]]
    let text = content?.first?["text"] as? String ?? ""
    expect(text.contains("permissions:"), "cu_status should report permissions")
    expect(text.contains("displays:"), "cu_status should report displays")
}

// MARK: - Slice 2: macOS 13.0+ Capture Backend Routing

runTest("Slice 2: Capture backend selects SCStream on macOS 13 and SCScreenshotManager on 14+") {
    let v13 = OperatingSystemVersion(majorVersion: 13, minorVersion: 6, patchVersion: 0)
    let v14 = OperatingSystemVersion(majorVersion: 14, minorVersion: 0, patchVersion: 0)
    let v15 = OperatingSystemVersion(majorVersion: 15, minorVersion: 2, patchVersion: 0)

    expectEqual(ScreenEngine.preferredCaptureBackend(for: v13), .scStreamSingleFrame, "macOS 13 backend")
    expectEqual(ScreenEngine.preferredCaptureBackend(for: v14), .scScreenshotManager, "macOS 14 backend")
    expectEqual(ScreenEngine.preferredCaptureBackend(for: v15), .scScreenshotManager, "macOS 15 backend")
}

// MARK: - Slice 3: Coordinate Mapping & Capture State

runTest("Slice 3: Vision box, screenshot pixel mapping, and missing capture handling") {
    let captureFrame = CGRect(x: 100, y: 200, width: 1000, height: 500)
    let visionBox = CGRect(x: 0.25, y: 0.7, width: 0.1, height: 0.2)
    let logical = ElementStore.visionBoxToLogicalRect(
        normalizedBox: visionBox,
        captureLogicalFrame: captureFrame
    )
    expectApprox(logical.origin.x, 350.0, "vision->logical x")
    expectApprox(logical.origin.y, 250.0, "vision->logical y")
    expectApprox(logical.width, 100.0, "vision->logical width")
    expectApprox(logical.height, 100.0, "vision->logical height")

    let store = ElementStore()
    expect(store.resolveImagePoint(imageX: 100, imageY: 100) == nil, "missing prior capture returns nil")

    store.setLastCapture(CaptureCoordinateMap(
        logicalFrame: CGRect(x: 150, y: 80, width: 1200, height: 800),
        imageWidth: 600,
        imageHeight: 400,
        hash: "abc123"
    ))
    let pt = store.resolveImagePoint(imageX: 300, imageY: 100)
    expect(pt != nil, "resolved image point must exist")
    expectApprox(Double(pt?.x ?? -1), 750.0, "image->logical x")
    expectApprox(Double(pt?.y ?? -1), 280.0, "image->logical y")

    store.reset()
    expect(store.resolveImagePoint(imageX: 300, imageY: 100) == nil, "reset clears prior capture")
}

// MARK: - Slice 4: Batch Execution & Hotkey Parsing

runTest("Slice 4: Batch wait execution, action limit enforcement, and hotkey parsing") {
    let okResp = MCPServer.handleRequestObject([
        "jsonrpc": "2.0",
        "id": 10,
        "method": "tools/call",
        "params": [
            "name": "cu_act",
            "arguments": [
                "actions": [
                    ["type": "wait", "ms": 5],
                    ["type": "wait", "ms": 5]
                ]
            ]
        ]
    ])
    let okResult = okResp?["result"] as? [String: Any]
    expectEqual(okResult?["isError"] as? Bool, false, "2-step batch wait isError")
    let okText = (okResult?["content"] as? [[String: Any]])?.first?["text"] as? String ?? ""
    expect(okText.contains("done steps=2"), "batch output includes done steps=2")

    let emptyResp = MCPServer.handleRequestObject([
        "jsonrpc": "2.0",
        "id": 11,
        "method": "tools/call",
        "params": [
            "name": "cu_act",
            "arguments": ["actions": []]
        ]
    ])
    expectEqual((emptyResp?["result"] as? [String: Any])?["isError"] as? Bool, true, "empty actions fails")

    let tooMany = Array(repeating: ["type": "wait", "ms": 1], count: 21)
    let limitResp = MCPServer.handleRequestObject([
        "jsonrpc": "2.0",
        "id": 12,
        "method": "tools/call",
        "params": [
            "name": "cu_act",
            "arguments": ["actions": tooMany]
        ]
    ])
    let limitRes = limitResp?["result"] as? [String: Any]
    expectEqual(limitRes?["isError"] as? Bool, true, "21 actions exceeds limit")
    let limitText = (limitRes?["content"] as? [[String: Any]])?.first?["text"] as? String ?? ""
    expect(limitText.contains("20"), "error mentions 20 step limit")

    let invalidResp = MCPServer.handleRequestObject([
        "jsonrpc": "2.0",
        "id": 13,
        "method": "tools/call",
        "params": [
            "name": "cu_act",
            "arguments": ["type": "teleport"]
        ]
    ])
    expectEqual((invalidResp?["result"] as? [String: Any])?["isError"] as? Bool, true, "unknown action fails")

    let hotkey = InputEngine.parseHotkey("Command+Shift+P")
    expect(hotkey != nil, "Command+Shift+P parses")
    expect(hotkey?.flags.contains(.maskCommand) ?? false, "has command flag")
    expect(hotkey?.flags.contains(.maskShift) ?? false, "has shift flag")
    expect(InputEngine.parseHotkey("cmd+nonexistent_key") == nil, "unknown key returns nil")
}

// MARK: - Slice 5: SafetyGuard

runTest("Slice 5: SafetyGuard blocks sensitive apps, password fields, and destructive hotkeys") {
    let hotkeyResp = MCPServer.handleRequestObject([
        "jsonrpc": "2.0",
        "id": 20,
        "method": "tools/call",
        "params": [
            "name": "cu_act",
            "arguments": [
                "type": "key",
                "key": "Option+Cmd+Esc"
            ]
        ]
    ])
    let hotkeyResult = hotkeyResp?["result"] as? [String: Any]
    expectEqual(hotkeyResult?["isError"] as? Bool, true, "dangerous hotkey blocked")
    let hotkeyText = (hotkeyResult?["content"] as? [[String: Any]])?.first?["text"] as? String ?? ""
    expect(hotkeyText.contains("Blocked dangerous hotkey"), "hotkey block message")

    expectEqual(
        SafetyGuard.checkAction(actionType: "click", targetBundleId: "com.1password.1password", confirmed: false).allowed,
        false,
        "1Password click blocked"
    )
    expectEqual(
        SafetyGuard.checkAction(actionType: "type", targetBundleId: "com.apple.keychainaccess", confirmed: false).allowed,
        false,
        "Keychain write blocked"
    )
    expectEqual(
        SafetyGuard.checkAction(actionType: "click", targetBundleId: "com.apple.SecurityAgent", confirmed: false).allowed,
        false,
        "SecurityAgent click blocked"
    )
    expectEqual(
        SafetyGuard.checkAction(actionType: "type", targetBundleId: "com.apple.Safari", targetRawRole: "AXSecureTextField", confirmed: false).allowed,
        false,
        "AXSecureTextField blocked"
    )
    expectEqual(
        SafetyGuard.checkAction(actionType: "key", targetBundleId: "com.apple.Finder", key: "cmd+q", confirmed: true).allowed,
        true,
        "confirmed overrides safety guard"
    )
    expectEqual(
        SafetyGuard.checkAction(actionType: "click", targetBundleId: "com.apple.Notes", confirmed: false).allowed,
        true,
        "normal app click allowed"
    )
}

// MARK: - Slice A1: Zoned Fast OCR

runTest("Slice A1: OCREngine zone cropping maps subregions back to global logical coordinates") {
    let win = CGRect(x: 100, y: 50, width: 1000, height: 800)

    let top = OCREngine.cropLogicalRect(win, zone: "top")
    expectApprox(Double(top.minX), 100, "top minX")
    expectApprox(Double(top.minY), 50, "top minY")
    expectApprox(Double(top.width), 1000, "top width")
    expectApprox(Double(top.height), 160, "top height (20%)")

    let bottom = OCREngine.cropLogicalRect(win, zone: "bottom")
    expectApprox(Double(bottom.minX), 100, "bottom minX")
    expectApprox(Double(bottom.minY), 690, "bottom minY (50 + 800*0.8)")
    expectApprox(Double(bottom.width), 1000, "bottom width")
    expectApprox(Double(bottom.height), 160, "bottom height (20%)")

    let left = OCREngine.cropLogicalRect(win, zone: "left")
    expectApprox(Double(left.width), 280, "left width (28%)")

    let right = OCREngine.cropLogicalRect(win, zone: "right")
    expectApprox(Double(right.minX), 820, "right minX")
    expectApprox(Double(right.width), 280, "right width (28%)")

    let topHalf = OCREngine.cropLogicalRect(win, zone: "top_half")
    expectApprox(Double(topHalf.height), 400, "top_half height")

    let bottomHalf = OCREngine.cropLogicalRect(win, zone: "bottom_half")
    expectApprox(Double(bottomHalf.minY), 450, "bottom_half minY")

    let full = OCREngine.cropLogicalRect(win, zone: "full")
    expectEqual(full, win, "full zone unchanged")

    let pxBottom = OCREngine.cropPixelRect(width: 1000, height: 800, zone: "bottom")
    expectApprox(Double(pxBottom.minX), 0, "px bottom minX")
    expectApprox(Double(pxBottom.minY), 640, "px bottom minY")
    expectApprox(Double(pxBottom.width), 1000, "px bottom width")
    expectApprox(Double(pxBottom.height), 160, "px bottom height")

    // Vision box inside bottom crop (center y=0.5 in bottom 20% -> global y = 690 + 0.3*160 ..)
    let vBox = CGRect(x: 0.5, y: 0.5, width: 0.2, height: 0.2)
    let mapped = ElementStore.visionBoxToLogicalRect(normalizedBox: vBox, captureLogicalFrame: bottom)
    expect(mapped.minY >= bottom.minY && mapped.maxY <= bottom.maxY, "mapped rect stays within bottom 20% zone")
}

// MARK: - Slice A2: OCR App Binding & Auto-OCR Fallback

runTest("Slice A2: StoredOCRElement carries app identity and AXEngine auto-OCR fallback policy") {
    let ocr = StoredOCRElement(
        ref: "@t1",
        text: "搜索音乐",
        frame: CGRect(x: 500, y: 80, width: 60, height: 20),
        confidence: 0.95,
        appName: "QQ音乐",
        bundleId: "com.tencent.QQMusicMac",
        pid: 1234,
        windowId: 174
    )
    expectEqual(ocr.appName, "QQ音乐", "ocr appName")
    expectEqual(ocr.bundleId, "com.tencent.QQMusicMac", "ocr bundleId")
    expectEqual(ocr.pid, 1234, "ocr pid")
    expectEqual(ocr.windowId, 174, "ocr windowId")

    expectEqual(AXEngine.shouldAutoFallbackToOCR(elementCount: 2, query: nil, autoOCR: true), true, "sparse AX triggers OCR")
    expectEqual(AXEngine.shouldAutoFallbackToOCR(elementCount: 10, query: nil, autoOCR: true), false, "rich AX skips OCR")
    expectEqual(AXEngine.shouldAutoFallbackToOCR(elementCount: 0, query: "搜索", autoOCR: true), true, "empty query match triggers OCR")
    expectEqual(AXEngine.shouldAutoFallbackToOCR(elementCount: 1, query: "搜索", autoOCR: true), false, "matched query skips OCR")
    expectEqual(AXEngine.shouldAutoFallbackToOCR(elementCount: 0, query: nil, autoOCR: false), false, "autoOCR=false disables fallback")
}

// MARK: - Slice A3: Zero-Disruption Focus/Cursor Lifecycle & launch_app

runTest("Slice A3: InputEngine restores cursor/focus around waits and exposes launch_app") {
    let waitOnly = InputEngine.planFocusLifecycle(
        steps: [ActionStep(from: ["type": "wait", "ms": 100])],
        restoreFocus: true,
        restoreCursor: true
    )
    expectEqual(waitOnly.needsFocusRestore, false, "wait-only needs no focus restore")
    expectEqual(waitOnly.needsCursorRestore, false, "wait-only needs no cursor restore")

    let explicitFocus = InputEngine.planFocusLifecycle(
        steps: [ActionStep(from: ["type": "focus_app", "app": "Notes"])],
        restoreFocus: true,
        restoreCursor: true
    )
    expectEqual(explicitFocus.needsFocusRestore, false, "explicit focus_app keeps focus")

    let batch = [
        ActionStep(from: ["type": "click", "ref": "@t1"]),
        ActionStep(from: ["type": "wait", "ms": 150]),
        ActionStep(from: ["type": "type", "text": "周杰伦 稻香", "submit": true]),
        ActionStep(from: ["type": "wait", "ms": 1500])
    ]
    let plan = InputEngine.planFocusLifecycle(steps: batch, restoreFocus: true, restoreCursor: true)
    expectEqual(plan.needsFocusRestore, true, "batch restores focus")
    expectEqual(plan.needsCursorRestore, true, "batch restores cursor")
    expect(plan.restoreBeforeStepIndices.contains(3), "restores focus/cursor before 1500ms wait")
    expect(!plan.restoreBeforeStepIndices.contains(1), "keeps focus during short 150ms settle wait")

    let disabledPlan = InputEngine.planFocusLifecycle(steps: batch, restoreFocus: false, restoreCursor: true)
    expectEqual(disabledPlan.needsFocusRestore, false, "restore_focus=false disables focus restore")

    let toolsResp = MCPServer.handleRequestObject(["jsonrpc": "2.0", "id": 30, "method": "tools/list"])
    let tools = (toolsResp?["result"] as? [String: Any])?["tools"] as? [[String: Any]] ?? []
    let cuAct = tools.first(where: { ($0["name"] as? String) == "cu_act" })
    let props = (cuAct?["inputSchema"] as? [String: Any])?["properties"] as? [String: Any] ?? [:]
    let typeEnum = (props["type"] as? [String: Any])?["enum"] as? [String] ?? []
    expect(typeEnum.contains("launch_app"), "cu_act schema includes launch_app")
    expect(props["restore_focus"] != nil, "cu_act schema includes restore_focus")
    expect(props["restore_cursor"] != nil, "cu_act schema includes restore_cursor")

    let badLaunch = MCPServer.handleRequestObject([
        "jsonrpc": "2.0",
        "id": 31,
        "method": "tools/call",
        "params": ["name": "cu_act", "arguments": ["type": "launch_app"]]
    ])
    expectEqual((badLaunch?["result"] as? [String: Any])?["isError"] as? Bool, true, "launch_app without app fails")
}

// MARK: - Slice A4: Background Window Selection & OCR Capture Dim

runTest("Slice A4: ScreenEngine selects largest eligible background window without focusing it") {
    let candidates = [
        ScreenEngine.WindowCandidate(
            windowId: 101,
            pid: 500,
            appName: "QQ音乐",
            bundleId: "com.tencent.QQMusicMac",
            title: "StatusMini",
            frame: CGRect(x: 0, y: 0, width: 40, height: 40),
            layer: 0,
            isOnScreen: true
        ),
        ScreenEngine.WindowCandidate(
            windowId: 102,
            pid: 500,
            appName: "QQ音乐",
            bundleId: "com.tencent.QQMusicMac",
            title: "QQ音乐",
            frame: CGRect(x: 100, y: 50, width: 1400, height: 900),
            layer: 0,
            isOnScreen: false
        ),
        ScreenEngine.WindowCandidate(
            windowId: 103,
            pid: 500,
            appName: "QQ音乐",
            bundleId: "com.tencent.QQMusicMac",
            title: "Overlay",
            frame: CGRect(x: 100, y: 50, width: 1500, height: 950),
            layer: 25,
            isOnScreen: true
        )
    ]

    let byApp = ScreenEngine.selectBestWindow(candidates: candidates, appQuery: "com.tencent.qqmusicmac", preferredWindowId: nil)
    expectEqual(byApp?.windowId, 102, "selects largest eligible layer-0 background window")

    let byId = ScreenEngine.selectBestWindow(candidates: candidates, appQuery: nil, preferredWindowId: 101)
    expectEqual(byId?.windowId, 101, "preferredWindowId takes precedence")

    let missing = ScreenEngine.selectBestWindow(candidates: candidates, appQuery: "NonExistentApp", preferredWindowId: nil)
    expect(missing == nil, "missing app returns nil")

    expectEqual(OCREngine.recommendedCaptureDim(fast: true), 1280, "fast OCR dim")
    expectEqual(OCREngine.recommendedCaptureDim(fast: false), 1440, "accurate OCR dim")
}

// MARK: - Slice B1: CJK OCR Accuracy Protection

runTest("Slice B1: OCREngine forces accurate mode when languages include CJK") {
    expectEqual(
        OCREngine.effectiveMode(fastRequested: true, languages: ["zh-Hans", "en-US"]),
        .accurate,
        "zh-Hans forces accurate even when fast=true"
    )
    expectEqual(
        OCREngine.effectiveMode(fastRequested: true, languages: ["ja-JP"]),
        .accurate,
        "ja-JP forces accurate"
    )
    expectEqual(
        OCREngine.effectiveMode(fastRequested: true, languages: ["ko-KR"]),
        .accurate,
        "ko-KR forces accurate"
    )
    expectEqual(
        OCREngine.effectiveMode(fastRequested: true, languages: ["en-US"]),
        .fast,
        "pure English allows fast mode"
    )
    expectEqual(
        OCREngine.effectiveMode(fastRequested: false, languages: ["en-US"]),
        .accurate,
        "fast=false uses accurate mode"
    )
}

// MARK: - Slice B2: Capture Identity Binding & Cumulative Restore Summary

runTest("Slice B2: CaptureCoordinateMap carries app identity and batch summary reports cumulative restores") {
    let store = ElementStore()
    store.setLastCapture(CaptureCoordinateMap(
        logicalFrame: CGRect(x: 150, y: 80, width: 1200, height: 800),
        imageWidth: 600,
        imageHeight: 400,
        hash: "h1",
        appName: "QQ音乐",
        bundleId: "com.tencent.QQMusicMac",
        pid: 76266,
        windowId: 174
    ))

    let target = store.resolveImageTarget(imageX: 300, imageY: 100)
    expect(target != nil, "resolveImageTarget returns value")
    expectApprox(Double(target?.point.x ?? -1), 750.0, "mapped x")
    expectApprox(Double(target?.point.y ?? -1), 280.0, "mapped y")
    expectEqual(target?.appName, "QQ音乐", "captured appName")
    expectEqual(target?.bundleId, "com.tencent.QQMusicMac", "captured bundleId")
    expectEqual(target?.pid, 76266, "captured pid")
    expectEqual(target?.windowId, 174, "captured windowId")

    let restoredSummary = InputEngine.formatBatchSummary(
        stepCount: 4,
        elapsedMs: 1700,
        cursorRestored: true,
        focusRestoredTo: "微信"
    )
    expect(restoredSummary.contains("done steps=4 elapsed_ms=1700"), "contains base summary")
    expect(restoredSummary.contains("restored_cursor=true"), "contains restored_cursor")
    expect(restoredSummary.contains("restored_focus=\"微信\""), "contains restored_focus")

    let plainSummary = InputEngine.formatBatchSummary(
        stepCount: 1,
        elapsedMs: 10,
        cursorRestored: false,
        focusRestoredTo: nil
    )
    expectEqual(plainSummary, "done steps=1 elapsed_ms=10", "plain summary omits restore tags")
}

// MARK: - Slice B3: cu_act observe_after (Execute + Background Observe)

runTest("Slice B3: cu_act parses observe_after, rejects invalid mode, and exposes schema") {
    switch InputEngine.parseObserveAfter(nil) {
    case .success(let spec):
        expect(spec == nil, "nil observe_after yields nil")
    case .failure(let err):
        expect(false, "nil should not fail: \(err)")
    }

    switch InputEngine.parseObserveAfter(["mode": "ocr", "zone": "bottom", "app": "QQ音乐"]) {
    case .success(let spec):
        expectEqual(spec?.mode, "ocr", "mode=ocr")
        expectEqual(spec?.zone, "bottom", "zone=bottom")
        expectEqual(spec?.app, "QQ音乐", "app=QQ音乐")
    case .failure(let err):
        expect(false, "valid observe_after should succeed: \(err)")
    }

    switch InputEngine.parseObserveAfter(["mode": "invalid_mode"]) {
    case .success:
        expect(false, "invalid mode must fail")
    case .failure:
        expect(true, "invalid mode rejected")
    }

    let toolsResp = MCPServer.handleRequestObject(["jsonrpc": "2.0", "id": 40, "method": "tools/list"])
    let tools = (toolsResp?["result"] as? [String: Any])?["tools"] as? [[String: Any]] ?? []
    let cuAct = tools.first(where: { ($0["name"] as? String) == "cu_act" })
    let props = (cuAct?["inputSchema"] as? [String: Any])?["properties"] as? [String: Any] ?? [:]
    expect(props["observe_after"] != nil, "cu_act schema includes observe_after")

    let invalidCall = MCPServer.handleRequestObject([
        "jsonrpc": "2.0",
        "id": 41,
        "method": "tools/call",
        "params": [
            "name": "cu_act",
            "arguments": [
                "actions": [["type": "wait", "ms": 5]],
                "observe_after": ["mode": "invalid_mode"]
            ]
        ]
    ])
    expectEqual((invalidCall?["result"] as? [String: Any])?["isError"] as? Bool, true, "invalid observe_after fails tool call")
}

// Default-mode regressions use real MCP entry points. No test sends desktop input.
runTest("Background mode protects the desktop and stops a partial batch") {
    let original = ProcessInfo.processInfo.environment["AG_CU_INPUT_MODE"]
    unsetenv("AG_CU_INPUT_MODE")
    defer {
        if let original { setenv("AG_CU_INPUT_MODE", original, 1) } else { unsetenv("AG_CU_INPUT_MODE") }
    }

    // 1. Default mode is auto (tiered background AX first, micro-switch + restore fallback)
    expectEqual(WindowEngine.resolvedInputMode(envValue: nil), .auto, "nil env resolves to auto")
    expectEqual(WindowEngine.resolvedInputMode(envValue: ""), .auto, "empty env resolves to auto")
    expectEqual(WindowEngine.resolvedInputMode(envValue: "auto"), .auto, "auto env resolves to auto")
    expectEqual(WindowEngine.resolvedInputMode(envValue: "background"), .background, "background env resolves to background")
    expectEqual(WindowEngine.resolvedInputMode(envValue: "strict"), .background, "strict env resolves to background")
    expectEqual(WindowEngine.resolvedInputMode(envValue: "BACKGROUND"), .background, "case-insensitive background")
    expectEqual(WindowEngine.resolvedInputMode(envValue: "foreground"), .foreground, "foreground env resolves to foreground")
    expect(MCPServer.buildStatusReport(includeWindows: false).contains("input_mode: auto"), "auto is the default")

    func dispatchError(_ args: [String: Any], tool: String = "cu_act") -> String {
        let result = MCPServer.dispatchTool(name: tool, args: args)
        expectEqual(result["isError"] as? Bool, true, "expected error for \(tool)")
        return (result["content"] as? [[String: Any]])?.first?["text"] as? String ?? ""
    }

    // In default auto mode, launch_app attempts real launch (fails with not found, not running-app-only guard)
    let autoLaunch = dispatchError(["type": "launch_app", "app": "NonExistentAppXYZ12345"])
    expect(autoLaunch.contains("not found"), "auto launch_app tries resolving application bundle")
    let autoDragMissingTarget = dispatchError(["type": "drag"])
    expect(!autoDragMissingTarget.contains("foreground interaction"), "auto mode does not hard-block drag")
    let autoFocusMissingApp = dispatchError(["action": "focus", "app": "NonExistentAppXYZ12345"], tool: "cu_window")
    expect(!autoFocusMissingApp.contains("interrupt"), "auto mode allows cu_window focus lookup")

    // 2. Strict background mode protects the desktop and stops a partial batch
    setenv("AG_CU_INPUT_MODE", "background", 1)
    expect(MCPServer.buildStatusReport(includeWindows: false).contains("input_mode: background"), "host can select strict background")
    func rejection(_ args: [String: Any], tool: String = "cu_act") -> String {
        dispatchError(args, tool: tool)
    }
    for type in ["focus_app", "drag", "double_click", "right_click", "scroll", "move"] {
        let error = rejection(["type": type, "restore_focus": false, "restore_cursor": false, "confirmed": true])
        expect(error.contains("foreground interaction"), "no desktop fallback for \(type)")
    }
    expect(rejection(["type":"type", "text":"test", "method":"paste"]).contains("clipboard"), "paste stays blocked")
    expect(rejection(["type":"click", "prefer_ax":false]).contains("physical clicks"), "no physical click fallback")
    expect(rejection(["type":"key", "key":"a"]).contains("Specify the background app"), "no implicit frontmost typing")
    expect(rejection(["type":"type", "text":"a", "app":"invalid.cu.missing"]).contains("Expected one running app"), "missing app fails closed")
    expect(rejection(["type":"launch_app", "app":"Finder", "background":false]).contains("background=true"), "no foreground launch")
    expect(rejection(["action":"focus", "confirmed":true], tool:"cu_window").contains("interrupt"), "window tool cannot take focus")
    expect(rejection(["action":"close"], tool:"cu_window").contains("Specify"), "no implicit current window")
    let partial = rejection(["actions":[["type":"wait", "ms":0], ["type":"drag"], ["type":"wait", "ms":0]]])
    expect(partial.contains("[1/3] wait") && partial.contains("[2/3] FAILED") && !partial.contains("[3/3]"), "only completed steps reported")
    let store = ElementStore.shared
    store.setLastCapture(CaptureCoordinateMap(logicalFrame: .zero, imageWidth: 100, imageHeight: 100, hash: "display"))
    expect(rejection(["type":"click", "image_x":10, "image_y":10]).contains("no longer identifies"), "unbound display capture rejected")
    store.reset()
    setenv("AG_CU_INPUT_MODE", "foreground", 1)
    expect(MCPServer.buildStatusReport(includeWindows: false).contains("input_mode: foreground"), "host can select foreground")
    unsetenv("AG_CU_INPUT_MODE")
}

// MARK: - Regression Suite: Session 593f34ad Fixes

runTest("Regression: Active app detection, multi-process exactApp, AXWindow matching, and capture snapshot") {
    // 1. resolveActiveAppPid handles kAXFocusedApplicationAttribute -25212 (nil) via NSWorkspace/CGWindowList
    expectEqual(
        WindowEngine.resolveActiveAppPid(axPid: nil, wsPid: 6007, cgTopPid: 6007, targetPid: 55300),
        6007,
        "falls back to wsPid when AX focused app is nil"
    )
    expectEqual(
        WindowEngine.resolveActiveAppPid(axPid: nil, wsPid: 55300, cgTopPid: 6007, targetPid: 55300),
        55300,
        "blocks when wsPid matches targetPid"
    )
    expectEqual(
        WindowEngine.resolveActiveAppPid(axPid: nil, wsPid: 6007, cgTopPid: 55300, targetPid: 55300),
        55300,
        "fail-closed when cgTopPid matches targetPid"
    )
    expectEqual(
        WindowEngine.resolveActiveAppPid(axPid: nil, wsPid: nil, cgTopPid: nil, targetPid: 55300),
        nil,
        "returns nil when all signals unavailable"
    )

    // 2. selectExactAppCandidate handles multi-process helpers & English bundle basename
    let wechatRegular = WindowEngine.ExactAppCandidate(
        pid: 6007, bundleId: "com.tencent.xinWeChat", localizedName: "微信",
        bundleBasename: "WeChat", isRegular: true, hasVisibleWindow: true
    )
    let wechatHelper = WindowEngine.ExactAppCandidate(
        pid: 6008, bundleId: "com.tencent.xinWeChat.helper", localizedName: "微信",
        bundleBasename: "WeChatHelper", isRegular: false, hasVisibleWindow: false
    )
    expectEqual(
        WindowEngine.selectExactAppCandidate(query: "微信", candidates: [wechatRegular, wechatHelper])?.pid,
        6007,
        "prefers regular app over helper sharing localizedName"
    )
    expectEqual(
        WindowEngine.selectExactAppCandidate(query: "WeChat", candidates: [wechatRegular, wechatHelper])?.pid,
        6007,
        "matches English bundle basename when localizedName is Chinese"
    )
    let secondRegular = WindowEngine.ExactAppCandidate(
        pid: 9999, bundleId: "com.tencent.xinWeChat", localizedName: "微信",
        bundleBasename: "WeChat", isRegular: true, hasVisibleWindow: true
    )
    expect(
        WindowEngine.selectExactAppCandidate(query: "微信", candidates: [wechatRegular, secondRegular]) == nil,
        "rejects ambiguous multiple regular instances with visible windows"
    )

    // 3. Approximate CGRect equality & frame-first AXWindow selection (desktop pet vs main window)
    let cgFrame = CGRect(x: 36, y: 38, width: 1440, height: 897)
    let axDrifted = CGRect(x: 36, y: 39.5, width: 1440, height: 895.5)
    let axMoved = CGRect(x: 80, y: 38, width: 1440, height: 897)
    expectEqual(WindowEngine.framesApproximatelyEqual(cgFrame, axDrifted, tolerance: 4.0), true, "2pt drift tolerated")
    expectEqual(WindowEngine.framesApproximatelyEqual(cgFrame, axMoved, tolerance: 4.0), false, "44pt move rejected")

    let petWindow = WindowEngine.AXWindowCandidate(index: 0, title: "CuteJ", frame: CGRect(x: 166, y: 38, width: 176, height: 198))
    let mainWindow = WindowEngine.AXWindowCandidate(index: 1, title: "CuteJ", frame: axDrifted)
    expectEqual(
        WindowEngine.selectAXWindowIndex(candidates: [petWindow, mainWindow], targetFrame: cgFrame, targetTitle: "CuteJ", exactFrame: false),
        1,
        "selects main window instead of same-title desktop pet in ui_tree mode"
    )
    expectEqual(
        WindowEngine.selectAXWindowIndex(candidates: [petWindow, mainWindow], targetFrame: cgFrame, targetTitle: "CuteJ", exactFrame: true),
        1,
        "selects drifted main window uniquely in exactFrame mode"
    )

    // 4. ResolvedImageTarget preserves windowFrame snapshot
    let store = ElementStore()
    store.setLastCapture(CaptureCoordinateMap(
        logicalFrame: cgFrame, imageWidth: 1280, imageHeight: 797, hash: "h2",
        appName: "CuteJ", bundleId: "cc.cutej.desktop", pid: 55300, windowId: 41027
    ))
    let resolved = store.resolveImageTarget(imageX: 640, imageY: 400)
    expectEqual(resolved?.windowFrame, cgFrame, "resolveImageTarget retains capture logicalFrame")
    store.reset()
}

runTest("Regression: ScreenEngine does not fall back to display when explicit app or window_id is missing") {
    expectEqual(ScreenEngine.shouldFallbackToDisplay(appQuery: "QQ音乐", windowId: nil), false, "explicit app forbids display fallback")
    expectEqual(ScreenEngine.shouldFallbackToDisplay(appQuery: nil, windowId: 12345), false, "explicit window_id forbids display fallback")
    expectEqual(ScreenEngine.shouldFallbackToDisplay(appQuery: "  ", windowId: nil), true, "blank app allows display fallback")
    expectEqual(ScreenEngine.shouldFallbackToDisplay(appQuery: nil, windowId: nil), true, "nil target allows display fallback")

    let res = MCPServer.dispatchTool(name: "cu_find_text", args: ["app": "NonExistentAppXYZ12345", "zone": "top"])
    expectEqual(res["isError"] as? Bool, true, "missing explicit app in cu_find_text must return error")
    let msg = (res["content"] as? [[String: Any]])?.first?["text"] as? String ?? ""
    expect(msg.contains("No captureable window"), "error explains missing window: \(msg)")
}

runTest("Regression: WindowEngine.resolveApp filters exited processes and matches English bundle basenames") {
    let qqHelper = WindowEngine.ExactAppCandidate(
        pid: 8001, bundleId: "com.tencent.QQMusicMac.helper", localizedName: "QQ音乐 Helper",
        bundleBasename: "QQMusicHelper", isRegular: false, hasVisibleWindow: false
    )
    let qqMain = WindowEngine.ExactAppCandidate(
        pid: 8000, bundleId: "com.tencent.QQMusicMac", localizedName: "QQ音乐",
        bundleBasename: "QQMusic", isRegular: true, hasVisibleWindow: true
    )
    expectEqual(
        WindowEngine.selectFuzzyAppCandidate(query: "QQMusic", candidates: [qqHelper, qqMain])?.pid,
        8000,
        "prefers exact regular app matching bundleBasename over helper"
    )
    expectEqual(
        WindowEngine.selectFuzzyAppCandidate(query: "QQ音乐", candidates: [qqHelper, qqMain])?.pid,
        8000,
        "matches Chinese localizedName"
    )
    expectEqual(
        WindowEngine.selectFuzzyAppCandidate(query: "Music", candidates: [qqHelper, qqMain])?.pid,
        8000,
        "fuzzy substring prefers regular app with visible window"
    )
    expect(
        WindowEngine.selectFuzzyAppCandidate(query: "NonExistentAppXYZ12345", candidates: [qqHelper, qqMain]) == nil,
        "unknown app returns nil"
    )
    expect(
        WindowEngine.resolveApp(namedOrBundleId: "NonExistentAppXYZ12345") == nil,
        "resolveApp returns nil for missing app"
    )
}

runTest("Slice A5: Auto mode prefers background AX first and never falls back past SafetyGuard") {
    let clickDefault = ActionStep(from: ["type": "click", "ref": "@t1"])
    let clickPhysicalOnly = ActionStep(from: ["type": "click", "ref": "@t1", "prefer_ax": false])
    let typeAuto = ActionStep(from: ["type": "type", "ref": "@e1", "text": "周杰伦"])
    let typeAX = ActionStep(from: ["type": "type", "ref": "@e1", "text": "周杰伦", "method": "ax"])
    let typePaste = ActionStep(from: ["type": "type", "ref": "@e1", "text": "周杰伦", "method": "paste"])
    let dblClick = ActionStep(from: ["type": "double_click", "ref": "@t1"])
    let scroll = ActionStep(from: ["type": "scroll", "dy": -200])
    let drag = ActionStep(from: ["type": "drag", "x": 10, "y": 10, "to_x": 20, "to_y": 20])
    let rightClick = ActionStep(from: ["type": "right_click", "ref": "@t1"])

    expectEqual(InputEngine.shouldTryBackgroundAXFirst(mode: .auto, step: clickDefault), true, "auto click tries silent AX first")
    expectEqual(InputEngine.shouldTryBackgroundAXFirst(mode: .auto, step: clickPhysicalOnly), false, "prefer_ax=false skips silent AX")
    expectEqual(InputEngine.shouldTryBackgroundAXFirst(mode: .auto, step: typeAuto), true, "auto type tries silent AX first")
    expectEqual(InputEngine.shouldTryBackgroundAXFirst(mode: .auto, step: typeAX), true, "ax type tries silent AX first")
    expectEqual(InputEngine.shouldTryBackgroundAXFirst(mode: .auto, step: typePaste), false, "paste skips silent AX")
    expectEqual(InputEngine.shouldTryBackgroundAXFirst(mode: .auto, step: dblClick), false, "double_click uses pointer path")
    expectEqual(InputEngine.shouldTryBackgroundAXFirst(mode: .auto, step: scroll), false, "scroll uses pointer path")
    expectEqual(InputEngine.shouldTryBackgroundAXFirst(mode: .auto, step: drag), false, "drag uses pointer path")
    expectEqual(InputEngine.shouldTryBackgroundAXFirst(mode: .auto, step: rightClick), true, "auto right_click tries AXShowMenu first")
    let rightClickPhysicalOnly = ActionStep(from: ["type": "right_click", "ref": "@t1", "prefer_ax": false])
    expectEqual(InputEngine.shouldTryBackgroundAXFirst(mode: .auto, step: rightClickPhysicalOnly), false, "right_click with prefer_ax=false skips AXShowMenu")
    expectEqual(InputEngine.shouldTryBackgroundAXFirst(mode: .foreground, step: clickDefault), true, "foreground also tries AXPress first")
    expectEqual(InputEngine.shouldTryBackgroundAXFirst(mode: .foreground, step: typeAuto), true, "foreground auto type also tries silent AX first")

    let original = ProcessInfo.processInfo.environment["AG_CU_INPUT_MODE"]
    unsetenv("AG_CU_INPUT_MODE")
    defer {
        if let original { setenv("AG_CU_INPUT_MODE", original, 1) } else { unsetenv("AG_CU_INPUT_MODE") }
    }
    let blocked = MCPServer.dispatchTool(name: "cu_act", args: ["type": "key", "key": "Option+Cmd+Esc"])
    expectEqual(blocked["isError"] as? Bool, true, "SafetyGuard blocks dangerous hotkey in auto mode")
    let blockedMsg = (blocked["content"] as? [[String: Any]])?.first?["text"] as? String ?? ""
    expect(blockedMsg.contains("Blocked dangerous hotkey"), "SafetyGuard reason preserved")
}

// MARK: - Slice C1: Transient UI Focus/Cursor Protection

runTest("Slice C1: InputEngine preserves focus and cursor across right_click and hover waits") {
    let rightClickBatch = [
        ActionStep(from: ["type": "right_click", "image_x": 120, "image_y": 240]),
        ActionStep(from: ["type": "wait", "ms": 400]),
        ActionStep(from: ["type": "click", "image_x": 150, "image_y": 280]),
        ActionStep(from: ["type": "wait", "ms": 1500])
    ]
    let rightClickPlan = InputEngine.planFocusLifecycle(steps: rightClickBatch, restoreFocus: true, restoreCursor: true)
    expectEqual(rightClickPlan.needsFocusRestore, true, "right_click then click restores focus at end")
    expectEqual(rightClickPlan.needsCursorRestore, true, "right_click then click restores cursor at end")
    expect(!rightClickPlan.restoreBeforeStepIndices.contains(1), "preserves context menu during 400ms wait after right_click")
    expect(rightClickPlan.restoreBeforeStepIndices.contains(3), "restores focus/cursor before 1500ms wait after click")

    let hoverBatch = [
        ActionStep(from: ["type": "move", "image_x": 120, "image_y": 240]),
        ActionStep(from: ["type": "wait", "ms": 400]),
        ActionStep(from: ["type": "click", "image_x": 150, "image_y": 240]),
        ActionStep(from: ["type": "wait", "ms": 1000])
    ]
    let hoverPlan = InputEngine.planFocusLifecycle(steps: hoverBatch, restoreFocus: true, restoreCursor: true)
    expectEqual(hoverPlan.needsFocusRestore, true, "move then click restores focus at end")
    expectEqual(hoverPlan.needsCursorRestore, true, "move then click restores cursor at end")
    expect(!hoverPlan.restoreBeforeStepIndices.contains(1), "preserves hover state during 400ms wait after move")
    expect(hoverPlan.restoreBeforeStepIndices.contains(3), "restores focus/cursor before 1000ms wait after click")

    let trailingRightClick = InputEngine.planFocusLifecycle(
        steps: [ActionStep(from: ["type": "right_click", "image_x": 120, "image_y": 240])],
        restoreFocus: true,
        restoreCursor: true
    )
    expectEqual(trailingRightClick.needsFocusRestore, false, "trailing right_click keeps focus open for menu")
    expectEqual(trailingRightClick.needsCursorRestore, false, "trailing right_click keeps cursor on menu")
    expect(trailingRightClick.restoreBeforeStepIndices.isEmpty, "no mid-batch restore on trailing right_click")

    let trailingRightClickWait = InputEngine.planFocusLifecycle(
        steps: [
            ActionStep(from: ["type": "right_click", "image_x": 120, "image_y": 240]),
            ActionStep(from: ["type": "wait", "ms": 500])
        ],
        restoreFocus: true,
        restoreCursor: true
    )
    expectEqual(trailingRightClickWait.needsFocusRestore, false, "trailing right_click+wait keeps focus")
    expectEqual(trailingRightClickWait.needsCursorRestore, false, "trailing right_click+wait keeps cursor")
    expect(trailingRightClickWait.restoreBeforeStepIndices.isEmpty, "no restore before wait after trailing right_click")

    let trailingMove = InputEngine.planFocusLifecycle(
        steps: [ActionStep(from: ["type": "move", "image_x": 120, "image_y": 240])],
        restoreFocus: true,
        restoreCursor: true
    )
    expectEqual(trailingMove.needsFocusRestore, false, "trailing move keeps focus")
    expectEqual(trailingMove.needsCursorRestore, false, "trailing move keeps cursor")
    expect(trailingMove.restoreBeforeStepIndices.isEmpty, "no mid-batch restore on trailing move")

    let trailingMoveWait = InputEngine.planFocusLifecycle(
        steps: [
            ActionStep(from: ["type": "move", "image_x": 120, "image_y": 240]),
            ActionStep(from: ["type": "wait", "ms": 500])
        ],
        restoreFocus: true,
        restoreCursor: true
    )
    expectEqual(trailingMoveWait.needsFocusRestore, false, "trailing move+wait keeps focus")
    expectEqual(trailingMoveWait.needsCursorRestore, false, "trailing move+wait keeps cursor")
    expect(trailingMoveWait.restoreBeforeStepIndices.isEmpty, "no restore before wait after trailing move")
}

// MARK: - Slice C2: Coordinate Grid Overlay

runTest("Slice C2: ScreenEngine coordinate grid policy and pixel-accurate overlay rendering") {
    expectEqual(ScreenEngine.shouldDrawGrid(gridRequested: true, annotate: false, axElementCount: 10), true, "explicit grid=true always draws")
    expectEqual(ScreenEngine.shouldDrawGrid(gridRequested: false, annotate: true, axElementCount: 0), false, "explicit grid=false suppresses auto grid")
    expectEqual(ScreenEngine.shouldDrawGrid(gridRequested: nil, annotate: true, axElementCount: 0), true, "annotate=true with 0 AX elements auto-enables grid")
    expectEqual(ScreenEngine.shouldDrawGrid(gridRequested: nil, annotate: true, axElementCount: 5), false, "annotate=true with AX elements skips auto grid")
    expectEqual(ScreenEngine.shouldDrawGrid(gridRequested: nil, annotate: false, axElementCount: 0), false, "default leaves grid off")

    func makeWhiteImage(width: Int, height: Int) -> CGImage? {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()
    }

    func pixelRGB(_ image: CGImage, x: Int, y: Int) -> (r: UInt8, g: UInt8, b: UInt8)? {
        let width = image.width
        let height = image.height
        guard x >= 0, y >= 0, x < width, y < height else { return nil }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        var buffer = [UInt8](repeating: 0, count: width * height * 4)
        guard let ctx = CGContext(
            data: &buffer,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let offset = (y * width + x) * 4
        return (buffer[offset], buffer[offset + 1], buffer[offset + 2])
    }

    func isNearWhite(_ rgb: (r: UInt8, g: UInt8, b: UInt8)?) -> Bool {
        guard let rgb else { return false }
        return rgb.r >= 250 && rgb.g >= 250 && rgb.b >= 250
    }

    guard let whiteImg = makeWhiteImage(width: 400, height: 300) else {
        expect(false, "failed to allocate test CGImage")
        return
    }
    let logical = CGRect(x: 0, y: 0, width: 400, height: 300)

    let plain = ScreenEngine.renderOverlays(on: whiteImg, logicalFrame: logical, elements: [], annotate: false, grid: false)
    expectEqual(plain?.width ?? 0, 400, "plain width")
    expectEqual(plain?.height ?? 0, 300, "plain height")
    if let plain {
        expect(isNearWhite(pixelRGB(plain, x: 100, y: 150)), "plain image keeps (100,150) white")
    }

    let gridded = ScreenEngine.renderOverlays(on: whiteImg, logicalFrame: logical, elements: [], annotate: false, grid: true, gridStep: 100)
    expect(gridded != nil, "renderOverlays with grid=true returns image")
    expectEqual(gridded?.width ?? 0, 400, "gridded width")
    expectEqual(gridded?.height ?? 0, 300, "gridded height")
    if let gridded {
        expect(!isNearWhite(pixelRGB(gridded, x: 100, y: 150)), "vertical grid line at x=100 is drawn")
        expect(!isNearWhite(pixelRGB(gridded, x: 150, y: 100)), "horizontal grid line at y=100 is drawn")
        expect(isNearWhite(pixelRGB(gridded, x: 150, y: 150)), "blank cell interior (150,150) stays white")
        expect(!isNearWhite(pixelRGB(gridded, x: 100, y: 8)), "top ruler badge at x=100 is drawn")
        expect(!isNearWhite(pixelRGB(gridded, x: 12, y: 104)), "left ruler badge at y=100 is drawn")
    }
}

// MARK: - Slice C3: Schema & MCP Wiring for Grid

runTest("Slice C3: cu_screenshot and cu_act.observe_after expose and parse grid option") {
    switch InputEngine.parseObserveAfter(["mode": "screenshot", "grid": true]) {
    case .success(let spec):
        expectEqual(spec?.grid, true, "observe_after grid=true parsed")
    case .failure(let err):
        expect(false, "valid observe_after grid=true should not fail: \(err)")
    }

    switch InputEngine.parseObserveAfter(["mode": "screenshot"]) {
    case .success(let spec):
        expectEqual(spec?.grid, nil, "omitted observe_after grid defaults to nil")
    case .failure(let err):
        expect(false, "omitted observe_after grid should not fail: \(err)")
    }

    switch InputEngine.parseObserveAfter(["mode": "screenshot", "grid": false]) {
    case .success(let spec):
        expectEqual(spec?.grid, false, "observe_after grid=false parsed")
    case .failure(let err):
        expect(false, "valid observe_after grid=false should not fail: \(err)")
    }

    let toolsResp = MCPServer.handleRequestObject(["jsonrpc": "2.0", "id": 50, "method": "tools/list"])
    let tools = (toolsResp?["result"] as? [String: Any])?["tools"] as? [[String: Any]] ?? []

    let cuShot = tools.first(where: { ($0["name"] as? String) == "cu_screenshot" })
    let shotProps = (cuShot?["inputSchema"] as? [String: Any])?["properties"] as? [String: Any] ?? [:]
    expect(shotProps["grid"] != nil, "cu_screenshot schema exposes grid property")

    let cuAct = tools.first(where: { ($0["name"] as? String) == "cu_act" })
    let actProps = (cuAct?["inputSchema"] as? [String: Any])?["properties"] as? [String: Any] ?? [:]
    let observeProps = (actProps["observe_after"] as? [String: Any])?["properties"] as? [String: Any] ?? [:]
    expect(observeProps["grid"] != nil, "cu_act.observe_after schema exposes grid property")
}

// MARK: - Slice D1: Mid-Batch Settle Wait Protection

runTest("Slice D1: InputEngine preserves focus during mid-batch settle waits and restores before trailing or long waits") {
    let typeBatch = [
        ActionStep(from: ["type": "click", "x": 100, "y": 100]),
        ActionStep(from: ["type": "wait", "ms": 300]),
        ActionStep(from: ["type": "type", "text": "hello", "submit": true]),
        ActionStep(from: ["type": "wait", "ms": 1500])
    ]
    let typePlan = InputEngine.planFocusLifecycle(steps: typeBatch, restoreFocus: true, restoreCursor: true)
    expectEqual(typePlan.needsFocusRestore, true, "typeBatch restores focus on completion")
    expectEqual(typePlan.needsCursorRestore, true, "typeBatch restores cursor on completion")
    expect(!typePlan.restoreBeforeStepIndices.contains(1), "preserves focus during mid-batch 300ms settle wait")
    expect(typePlan.restoreBeforeStepIndices.contains(3), "restores focus/cursor before trailing 1500ms wait")

    let multiClickBatch = [
        ActionStep(from: ["type": "click", "x": 100, "y": 100]),
        ActionStep(from: ["type": "wait", "ms": 600]),
        ActionStep(from: ["type": "click", "x": 200, "y": 200]),
        ActionStep(from: ["type": "wait", "ms": 800])
    ]
    let multiClickPlan = InputEngine.planFocusLifecycle(steps: multiClickBatch, restoreFocus: true, restoreCursor: true)
    expect(!multiClickPlan.restoreBeforeStepIndices.contains(1), "preserves focus during mid-batch 600ms settle wait")
    expect(multiClickPlan.restoreBeforeStepIndices.contains(3), "restores focus/cursor before trailing 800ms wait")

    let longMidWaitBatch = [
        ActionStep(from: ["type": "type", "text": "hello"]),
        ActionStep(from: ["type": "wait", "ms": 1500]),
        ActionStep(from: ["type": "click", "x": 200, "y": 200]),
        ActionStep(from: ["type": "wait", "ms": 1000])
    ]
    let longMidPlan = InputEngine.planFocusLifecycle(steps: longMidWaitBatch, restoreFocus: true, restoreCursor: true)
    expect(longMidPlan.restoreBeforeStepIndices.contains(1), "restores focus before >=1500ms mid-batch wait")
    expect(longMidPlan.restoreBeforeStepIndices.contains(3), "restores focus before trailing 1000ms wait")

    let menuLongWaitBatch = [
        ActionStep(from: ["type": "right_click", "x": 100, "y": 100]),
        ActionStep(from: ["type": "wait", "ms": 1500]),
        ActionStep(from: ["type": "click", "x": 120, "y": 140])
    ]
    let menuLongPlan = InputEngine.planFocusLifecycle(steps: menuLongWaitBatch, restoreFocus: true, restoreCursor: true)
    expect(!menuLongPlan.restoreBeforeStepIndices.contains(1), "never breaks transient menu even on 1500ms wait")
}

// MARK: - Slice D2: focus_app Tracking & Activation Readiness Poll

runTest("Slice D2: InputEngine tracks focus switches from focus_app and waits for app activation readiness") {
    expectEqual(InputEngine.shouldMarkFocusSwitched(savedFrontPid: 100, targetPid: 200), true, "different saved and target pid marks focus switch")
    expectEqual(InputEngine.shouldMarkFocusSwitched(savedFrontPid: 100, targetPid: 100), false, "same pid does not mark focus switch")
    expectEqual(InputEngine.shouldMarkFocusSwitched(savedFrontPid: nil, targetPid: 200), false, "nil savedFrontPid does not mark focus switch")
    expectEqual(InputEngine.shouldMarkFocusSwitched(savedFrontPid: 100, targetPid: 0), false, "non-positive targetPid does not mark focus switch")

    var sleepsA: [Int] = []
    let readyImmediate = InputEngine.waitForAppActivation(
        timeoutMs: 120,
        pollIntervalMs: 15,
        settleMs: 35,
        isFrontmost: { true },
        sleepMs: { sleepsA.append($0) }
    )
    expectEqual(readyImmediate, true, "immediate frontmost returns true")
    expectEqual(sleepsA, [35], "immediate frontmost performs settle sleep only")

    var checksB = 0
    var sleepsB: [Int] = []
    let readyOnThird = InputEngine.waitForAppActivation(
        timeoutMs: 120,
        pollIntervalMs: 15,
        settleMs: 35,
        isFrontmost: {
            checksB += 1
            return checksB >= 3
        },
        sleepMs: { sleepsB.append($0) }
    )
    expectEqual(readyOnThird, true, "becomes frontmost on third poll")
    expectEqual(sleepsB, [15, 15, 35], "polls twice at 15ms then settles 35ms")

    var sleepsC: [Int] = []
    let timedOut = InputEngine.waitForAppActivation(
        timeoutMs: 60,
        pollIntervalMs: 20,
        settleMs: 35,
        isFrontmost: { false },
        sleepMs: { sleepsC.append($0) }
    )
    expectEqual(timedOut, false, "never frontmost times out returning false")
    expect(sleepsC.reduce(0, +) <= 60 + 35, "timeout plus settle respects total upper bound")
    expectEqual(sleepsC.last, 35, "timeout still ends with settle sleep")
}

// MARK: - Slice D3: Interior Grid Intersection Coordinates

runTest("Slice D3: ScreenEngine coordinate grid renders interior intersection labels every 2*step") {
    func makeWhiteImage(width: Int, height: Int) -> CGImage? {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()
    }

    func pixelRGB(_ image: CGImage, x: Int, y: Int) -> (r: UInt8, g: UInt8, b: UInt8)? {
        let width = image.width
        let height = image.height
        guard x >= 0, y >= 0, x < width, y < height else { return nil }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        var buffer = [UInt8](repeating: 0, count: width * height * 4)
        guard let ctx = CGContext(
            data: &buffer,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let offset = (y * width + x) * 4
        return (buffer[offset], buffer[offset + 1], buffer[offset + 2])
    }

    func isNearWhite(_ rgb: (r: UInt8, g: UInt8, b: UInt8)?) -> Bool {
        guard let rgb else { return false }
        return rgb.r >= 250 && rgb.g >= 250 && rgb.b >= 250
    }

    guard let whiteImg = makeWhiteImage(width: 500, height: 400) else {
        expect(false, "failed to allocate test CGImage")
        return
    }
    let gridded = ScreenEngine.renderOverlays(
        on: whiteImg,
        logicalFrame: CGRect(x: 0, y: 0, width: 500, height: 400),
        elements: [],
        annotate: false,
        grid: true,
        gridStep: 100
    )
    expect(gridded != nil, "gridded 500x400 image created")
    if let gridded {
        expect(!isNearWhite(pixelRGB(gridded, x: 203, y: 203)), "interior intersection badge near (200,200) is drawn")
        expect(isNearWhite(pixelRGB(gridded, x: 150, y: 150)), "blank cell interior (150,150) stays white")
        expect(isNearWhite(pixelRGB(gridded, x: 250, y: 250)), "blank cell interior (250,250) stays white")
    }
}

// MARK: - Slice E1: Zero-Mouse Coverage (AXShowMenu + Safe Background Keys)

runTest("Slice E1: Auto mode tries AXShowMenu for right_click and safe background keys before foreground fallback") {
    expectEqual(InputEngine.isSafeBackgroundKey("return"), true, "return is safe background key")
    expectEqual(InputEngine.isSafeBackgroundKey("tab"), true, "tab is safe background key")
    expectEqual(InputEngine.isSafeBackgroundKey("escape"), true, "escape is safe background key")
    expectEqual(InputEngine.isSafeBackgroundKey("down"), true, "down arrow is safe background key")
    expectEqual(InputEngine.isSafeBackgroundKey("space"), true, "space is safe background key")

    expectEqual(InputEngine.isSafeBackgroundKey("cmd+c"), false, "cmd+c requires foreground focus")
    expectEqual(InputEngine.isSafeBackgroundKey("cmd+v"), false, "cmd+v requires foreground focus")
    expectEqual(InputEngine.isSafeBackgroundKey("ctrl+a"), false, "ctrl+a requires foreground focus")
    expectEqual(InputEngine.isSafeBackgroundKey(nil), false, "nil key is not safe")

    expectEqual(
        InputEngine.shouldTryBackgroundAXFirst(mode: .auto, step: ActionStep(from: ["type": "key", "key": "return"])),
        true,
        "safe background key tries zero-focus path first"
    )
    expectEqual(
        InputEngine.shouldTryBackgroundAXFirst(mode: .auto, step: ActionStep(from: ["type": "key", "key": "cmd+f"])),
        false,
        "modifier hotkey uses foreground fallback"
    )
    expectEqual(
        InputEngine.shouldTryBackgroundAXFirst(mode: .auto, step: ActionStep(from: ["type": "key", "key": "return", "prefer_ax": false])),
        false,
        "prefer_ax=false skips background key path"
    )
}

// MARK: - Slice E2: UserActivityGuard (User-Idle Gate, Atomic Isolation, Esc Abort)

runTest("Slice E2: UserActivityGuard yields to human input, isolates atomic actions, and aborts on Esc") {
    expectEqual(UserActivityGuard.resolveEnabled(envValue: nil), true, "nil env enables user yield")
    expectEqual(UserActivityGuard.resolveEnabled(envValue: "1"), true, "1 enables user yield")
    expectEqual(UserActivityGuard.resolveEnabled(envValue: "0"), false, "0 disables user yield")
    expectEqual(UserActivityGuard.resolveEnabled(envValue: "false"), false, "false disables user yield")
    expectEqual(UserActivityGuard.resolveEnabled(envValue: "off"), false, "off disables user yield")

    var sleepsA: [Int] = []
    let readyImmediate = UserActivityGuard.waitForUserIdle(
        idleThresholdMs: 350,
        maxWaitMs: 3500,
        pollIntervalMs: 50,
        secondsSinceHumanInput: { 0.8 },
        isAborted: { false },
        sleepMs: { sleepsA.append($0) }
    )
    expectEqual(readyImmediate, .ready, "idle >= 350ms returns .ready immediately")
    expect(sleepsA.isEmpty, "no sleep when already idle")

    let samples = [0.1, 0.2, 0.4]
    var idx = 0
    var sleepsB: [Int] = []
    let readyAfterYield = UserActivityGuard.waitForUserIdle(
        idleThresholdMs: 350,
        maxWaitMs: 3500,
        pollIntervalMs: 50,
        secondsSinceHumanInput: {
            let v = samples[min(idx, samples.count - 1)]
            idx += 1
            return v
        },
        isAborted: { false },
        sleepMs: { sleepsB.append($0) }
    )
    expectEqual(readyAfterYield, .ready, "returns .ready once user pauses >= 350ms")
    expectEqual(sleepsB, [50, 50], "polls twice at 50ms before ready")

    var sleepsC: [Int] = []
    let busy = UserActivityGuard.waitForUserIdle(
        idleThresholdMs: 350,
        maxWaitMs: 150,
        pollIntervalMs: 50,
        secondsSinceHumanInput: { 0.05 },
        isAborted: { false },
        sleepMs: { sleepsC.append($0) }
    )
    expectEqual(busy, .userBusy(waitedMs: 150), "active user beyond maxWaitMs yields .userBusy")
    expectEqual(sleepsC, [50, 50, 50], "sleeps up to maxWaitMs")

    var abortChecks = 0
    var sleepsD: [Int] = []
    let aborted = UserActivityGuard.waitForUserIdle(
        idleThresholdMs: 350,
        maxWaitMs: 3500,
        pollIntervalMs: 50,
        secondsSinceHumanInput: { 0.05 },
        isAborted: {
            abortChecks += 1
            return abortChecks >= 2
        },
        sleepMs: { sleepsD.append($0) }
    )
    expectEqual(aborted, .abortedByUser, "Esc abort breaks waitForUserIdle immediately")
    expectEqual(sleepsD, [50], "stops sleeping immediately on abort")

    expectEqual(
        UserActivityGuard.classifyTapEvent(
            eventType: .leftMouseDown,
            userData: UserActivityGuard.syntheticEventTag,
            keyCode: 0,
            atomicGuardActive: true
        ),
        .passSynthetic,
        "synthetic pointer event always passes atomic guard"
    )
    expectEqual(
        UserActivityGuard.classifyTapEvent(
            eventType: .keyDown,
            userData: UserActivityGuard.syntheticEventTag,
            keyCode: 53,
            atomicGuardActive: true
        ),
        .passSynthetic,
        "synthetic Escape key passes without triggering abort"
    )
    expectEqual(
        UserActivityGuard.classifyTapEvent(
            eventType: .keyDown,
            userData: 0,
            keyCode: 53,
            atomicGuardActive: false
        ),
        .abortByEscape,
        "human Escape triggers immediate abort"
    )
    expectEqual(
        UserActivityGuard.classifyTapEvent(
            eventType: .mouseMoved,
            userData: 0,
            keyCode: 0,
            atomicGuardActive: true
        ),
        .suppressHumanPointer,
        "human mouseMoved suppressed during atomic window"
    )
    expectEqual(
        UserActivityGuard.classifyTapEvent(
            eventType: .scrollWheel,
            userData: 0,
            keyCode: 0,
            atomicGuardActive: true
        ),
        .suppressHumanPointer,
        "human scrollWheel suppressed during atomic window"
    )
    expectEqual(
        UserActivityGuard.classifyTapEvent(
            eventType: .mouseMoved,
            userData: 0,
            keyCode: 0,
            atomicGuardActive: false
        ),
        .recordHumanActivity,
        "human mouseMoved outside atomic window records activity and passes through"
    )
    expectEqual(
        UserActivityGuard.classifyTapEvent(
            eventType: .keyDown,
            userData: 0,
            keyCode: 49,
            atomicGuardActive: true
        ),
        .recordHumanActivity,
        "non-Esc human keyDown is recorded without suppressing"
    )
}

// MARK: - Slice E3: VirtualCursorOverlay Coordinate Mapping & Env Switch

runTest("Slice E3: VirtualCursorOverlay maps CG points to AppKit frames and honors env flag") {
    expectEqual(VirtualCursorOverlay.resolveEnabled(envValue: nil), true, "nil env enables overlay")
    expectEqual(VirtualCursorOverlay.resolveEnabled(envValue: "1"), true, "1 enables overlay")
    expectEqual(VirtualCursorOverlay.resolveEnabled(envValue: "0"), false, "0 disables overlay")
    expectEqual(VirtualCursorOverlay.resolveEnabled(envValue: "false"), false, "false disables overlay")

    let primaryRect = VirtualCursorOverlay.cgPointToAppKitFrame(
        cgPoint: CGPoint(x: 500, y: 200),
        primaryScreenHeight: 982,
        size: 44
    )
    expectEqual(primaryRect, CGRect(x: 478, y: 760, width: 44, height: 44), "primary display CG->AppKit mapping")

    let secondaryRect = VirtualCursorOverlay.cgPointToAppKitFrame(
        cgPoint: CGPoint(x: -400, y: -100),
        primaryScreenHeight: 982,
        size: 44
    )
    expectEqual(secondaryRect, CGRect(x: -422, y: 1060, width: 44, height: 44), "secondary negative display CG->AppKit mapping")

    let pill = VirtualCursorOverlay.statusPillFrame(
        visibleFrame: CGRect(x: 0, y: 50, width: 1512, height: 900),
        width: 220,
        height: 32
    )
    expectEqual(pill, CGRect(x: 646, y: 904, width: 220, height: 32), "top-center status pill frame")
}

// MARK: - Slice F1: Seamless Yield Patience Window

runTest("Slice F1: UserActivityGuard uses 15s default yield window and parses env override") {
    expectEqual(UserActivityGuard.defaultMaxWaitMs, 15_000, "default yield window is 15s")
    expectEqual(UserActivityGuard.resolveMaxWaitMs(envValue: nil), 15_000, "nil env uses 15s default")
    expectEqual(UserActivityGuard.resolveMaxWaitMs(envValue: "20000"), 20_000, "valid custom override preserved")
    expectEqual(UserActivityGuard.resolveMaxWaitMs(envValue: "100"), 500, "clamps below 500ms to 500ms")
    expectEqual(UserActivityGuard.resolveMaxWaitMs(envValue: "999999"), 60_000, "clamps above 60000ms to 60000ms")
    expectEqual(UserActivityGuard.resolveMaxWaitMs(envValue: "invalid"), 15_000, "invalid env falls back to 15s")
}

// MARK: - Slice F2: Multi-Display Target Screen Selection for Virtual Overlay

runTest("Slice F2: VirtualCursorOverlay selects target display across multi-monitor setups") {
    let d1 = VirtualCursorOverlay.DisplayGeometry(
        frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
        visibleFrame: CGRect(x: 0, y: 0, width: 1512, height: 950)
    )
    let d2 = VirtualCursorOverlay.DisplayGeometry(
        frame: CGRect(x: 1512, y: -360, width: 2560, height: 1440),
        visibleFrame: CGRect(x: 1512, y: -360, width: 2560, height: 1410)
    )
    let d3 = VirtualCursorOverlay.DisplayGeometry(
        frame: CGRect(x: -2560, y: -62, width: 2560, height: 1440),
        visibleFrame: CGRect(x: -2560, y: -62, width: 2560, height: 1410)
    )
    let displays = [d1, d2, d3]

    expectEqual(
        VirtualCursorOverlay.selectTargetScreenVisibleFrame(
            forCGPoint: CGPoint(x: 2400, y: 120),
            primaryScreenHeight: 982,
            displays: displays
        ),
        d2.visibleFrame,
        "right external display point selects d2 visibleFrame"
    )
    expectEqual(
        VirtualCursorOverlay.selectTargetScreenVisibleFrame(
            forCGPoint: CGPoint(x: -1000, y: 300),
            primaryScreenHeight: 982,
            displays: displays
        ),
        d3.visibleFrame,
        "left external display point selects d3 visibleFrame"
    )
    expectEqual(
        VirtualCursorOverlay.selectTargetScreenVisibleFrame(
            forCGPoint: CGPoint(x: 500, y: 300),
            primaryScreenHeight: 982,
            displays: displays
        ),
        d1.visibleFrame,
        "primary display point selects d1 visibleFrame"
    )
    expectEqual(
        VirtualCursorOverlay.selectTargetScreenVisibleFrame(
            forCGPoint: nil,
            primaryScreenHeight: 982,
            displays: displays
        ),
        d1.visibleFrame,
        "nil point falls back to primary display visibleFrame"
    )
}

// MARK: - Slice G1: Persistent Virtual Cursor Lifecycle & Adaptive Glide

runTest("Slice G1: VirtualCursorOverlay supports persistent idle timeout and adaptive glide duration") {
    expectEqual(VirtualCursorOverlay.defaultIdleTimeoutMs, 25_000, "default idle timeout is 25s")
    expectEqual(VirtualCursorOverlay.resolveIdleTimeoutMs(envValue: nil), 25_000, "nil env uses 25s default")
    expectEqual(VirtualCursorOverlay.resolveIdleTimeoutMs(envValue: "0"), 0, "0 means always stay visible")
    expectEqual(VirtualCursorOverlay.resolveIdleTimeoutMs(envValue: "60000"), 60_000, "valid custom timeout preserved")
    expectEqual(VirtualCursorOverlay.resolveIdleTimeoutMs(envValue: "500"), 3_000, "clamps positive timeout below 3s to 3s")
    expectEqual(VirtualCursorOverlay.resolveIdleTimeoutMs(envValue: "999999"), 300_000, "clamps timeout above 300s to 300s")

    expectApprox(
        VirtualCursorOverlay.glideDuration(from: nil, to: CGPoint(x: 100, y: 100)),
        0.0,
        "first appearance has 0s glide"
    )
    let shortGlide = VirtualCursorOverlay.glideDuration(from: CGPoint(x: 100, y: 100), to: CGPoint(x: 110, y: 105))
    expect(shortGlide >= 0.10 && shortGlide <= 0.16, "short move glide in [0.10, 0.16], got \(shortGlide)")

    let longGlide = VirtualCursorOverlay.glideDuration(from: CGPoint(x: 100, y: 100), to: CGPoint(x: 1400, y: 700))
    expect(longGlide >= 0.28 && longGlide <= 0.36, "long move glide in [0.28, 0.36], got \(longGlide)")
}

// MARK: - Summary

print("\nRan \(totalTests) test(s), \(failedTests) failure(s).")
if failedTests > 0 {
    exit(1)
}
