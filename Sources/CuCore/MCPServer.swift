import AppKit
import CoreGraphics
import Foundation

public enum MCPServer {
    private static let writeLock = NSLock()
    private static let supportedProtocols: Set<String> = ["2025-03-26", "2024-11-05"]

    public static func run() {
        while let line = readLine(strippingNewline: true) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }

            guard let data = trimmed.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                sendJSON([
                    "jsonrpc": "2.0",
                    "id": NSNull(),
                    "error": ["code": -32700, "message": "Parse error"]
                ])
                continue
            }

            if let response = handleRequestObject(obj) {
                sendJSON(response)
            }
        }
    }

    public static func handleRequestObject(_ req: [String: Any]) -> [String: Any]? {
        let method = req["method"] as? String ?? ""
        let id = req["id"]
        let params = (req["params"] as? [String: Any]) ?? [:]

        // Notifications have no id and expect no response
        if id == nil {
            return nil
        }
        let responseId = id!

        switch method {
        case "initialize":
            let clientProto = params["protocolVersion"] as? String
            let chosenProto = (clientProto != nil && supportedProtocols.contains(clientProto!)) ? clientProto! : "2025-03-26"
            return [
                "jsonrpc": "2.0",
                "id": responseId,
                "result": [
                    "protocolVersion": chosenProto,
                    "capabilities": [
                        "tools": [:]
                    ],
                    "serverInfo": [
                        "name": "computer-use",
                        "version": "0.1.0"
                    ]
                ]
            ]

        case "ping":
            return [
                "jsonrpc": "2.0",
                "id": responseId,
                "result": [:]
            ]

        case "tools/list":
            return [
                "jsonrpc": "2.0",
                "id": responseId,
                "result": [
                    "tools": ToolSchemas.allTools
                ]
            ]

        case "tools/call":
            let toolName = params["name"] as? String ?? ""
            let args = (params["arguments"] as? [String: Any]) ?? [:]
            let resultPayload = dispatchTool(name: toolName, args: args)
            return [
                "jsonrpc": "2.0",
                "id": responseId,
                "result": resultPayload
            ]

        default:
            return [
                "jsonrpc": "2.0",
                "id": responseId,
                "error": [
                    "code": -32601,
                    "message": "Method not found: \(method)"
                ]
            ]
        }
    }

    public static func dispatchTool(name: String, args: [String: Any]) -> [String: Any] {
        switch name {
        case "cu_status":
            let includeWindows = (args["include_windows"] as? Bool) ?? true
            return textResult(buildStatusReport(includeWindows: includeWindows), isError: false)

        case "cu_ui_tree":
            VirtualCursorOverlay.shared.touchActivity()
            let app = args["app"] as? String
            let windowId = asUInt32(args["window_id"])
            let query = args["query"] as? String
            let interactiveOnly = (args["interactive_only"] as? Bool) ?? true
            let maxDepth = max(1, min(40, asInt(args["max_depth"]) ?? 24))
            let maxElements = max(1, min(300, asInt(args["max_elements"]) ?? 80))
            let includeText = (args["include_text"] as? Bool) ?? false
            let autoOCR = (args["auto_ocr"] as? Bool) ?? true
            let ocrZone = (args["ocr_zone"] as? String) ?? "full"

            return fromEngineResult(AXEngine.inspectTree(
                appQuery: app,
                windowId: windowId,
                query: query,
                interactiveOnly: interactiveOnly,
                maxDepth: maxDepth,
                maxElements: maxElements,
                includeText: includeText,
                autoOCR: autoOCR,
                ocrZone: ocrZone
            ))

        case "cu_find_text":
            VirtualCursorOverlay.shared.touchActivity()
            let query = args["query"] as? String
            let app = args["app"] as? String
            let exact = (args["exact"] as? Bool) ?? false
            let languages = args["languages"] as? [String]
            let zone = (args["zone"] as? String) ?? "full"
            let fast = (args["fast"] as? Bool) ?? false
            return fromEngineResult(OCREngine.findText(
                query: query,
                appQuery: app,
                exact: exact,
                languages: languages,
                zone: zone,
                fast: fast
            ))

        case "cu_screenshot":
            VirtualCursorOverlay.shared.touchActivity()
            let target = (args["target"] as? String) ?? "window"
            let app = args["app"] as? String
            let windowId = asUInt32(args["window_id"])
            let region = parseRegion(args["region"] as? [String: Any])
            let maxDim = asInt(args["max_dim"]) ?? 1280
            let quality = asDouble(args["quality"]) ?? 0.72
            let annotate = (args["annotate"] as? Bool) ?? false
            let grid = args["grid"] as? Bool
            let skipIfUnchanged = (args["skip_if_unchanged"] as? Bool) ?? false

            switch ScreenEngine.captureScreenshot(
                target: target,
                appQuery: app,
                windowId: windowId,
                region: region,
                maxDim: maxDim,
                quality: quality,
                annotate: annotate,
                skipIfUnchanged: skipIfUnchanged,
                grid: grid
            ) {
            case .success(let shot):
                return screenshotMCPResult(shot: shot)
            case .failure(let err):
                return textResult(err.localizedDescription, isError: true)
            }

        case "cu_act":
            VirtualCursorOverlay.shared.touchActivity()
            let observeSpec: ObserveAfterSpec?
            switch InputEngine.parseObserveAfter(args["observe_after"]) {
            case .success(let spec):
                observeSpec = spec
            case .failure(let err):
                return textResult(err.localizedDescription, isError: true)
            }

            let actionRes = InputEngine.executeBatch(args: args)
            let actionText: String
            switch actionRes {
            case .success(let txt):
                actionText = txt
            case .failure(let err):
                return textResult(err.localizedDescription, isError: true)
            }

            guard let spec = observeSpec else {
                return textResult(actionText, isError: false)
            }

            let targetApp = spec.app ?? InputEngine.inferTargetAppQuery(args: args)
            switch spec.mode {
            case "ocr":
                switch OCREngine.findText(
                    query: spec.query,
                    appQuery: targetApp,
                    exact: false,
                    languages: nil,
                    zone: spec.zone,
                    fast: spec.fast
                ) {
                case .success(let ocrOut):
                    return textResult("\(actionText)\n--- observe_after (ocr) ---\n\(ocrOut)", isError: false)
                case .failure(let err):
                    return textResult("\(actionText)\n--- observe_after (ocr) FAILED ---\n\(err.localizedDescription)", isError: true)
                }

            case "ui_tree":
                switch AXEngine.inspectTree(
                    appQuery: targetApp,
                    windowId: nil,
                    query: spec.query,
                    interactiveOnly: true,
                    maxDepth: 24,
                    maxElements: 80,
                    includeText: false,
                    autoOCR: true,
                    ocrZone: spec.zone
                ) {
                case .success(let treeOut):
                    return textResult("\(actionText)\n--- observe_after (ui_tree) ---\n\(treeOut)", isError: false)
                case .failure(let err):
                    return textResult("\(actionText)\n--- observe_after (ui_tree) FAILED ---\n\(err.localizedDescription)", isError: true)
                }

            case "screenshot":
                switch ScreenEngine.captureScreenshot(
                    target: "window",
                    appQuery: targetApp,
                    windowId: nil,
                    region: nil,
                    maxDim: 1280,
                    quality: 0.72,
                    annotate: spec.annotate,
                    skipIfUnchanged: false,
                    grid: spec.grid
                ) {
                case .success(let shot):
                    return screenshotMCPResult(shot: shot, prefixText: "\(actionText)\n--- observe_after (screenshot) ---\n", ignoreUnchanged: true)
                case .failure(let err):
                    return textResult("\(actionText)\n--- observe_after (screenshot) FAILED ---\n\(err.localizedDescription)", isError: true)
                }

            default:
                return textResult(actionText, isError: false)
            }

        case "cu_read_element":
            VirtualCursorOverlay.shared.touchActivity()
            let ref = args["ref"] as? String
            let app = args["app"] as? String
            let maxChars = max(100, min(50000, asInt(args["max_chars"]) ?? 4000))
            return fromEngineResult(AXEngine.readElementDetails(ref: ref, appQuery: app, maxChars: maxChars))

        case "cu_clipboard":
            let action = (args["action"] as? String ?? "").lowercased()
            let pb = NSPasteboard.general
            if action == "read" {
                let maxChars = max(100, min(50000, asInt(args["max_chars"]) ?? 8000))
                let text = pb.string(forType: .string) ?? ""
                let clipped = text.count > maxChars ? String(text.prefix(maxChars)) + "...[truncated]" : text
                return textResult("clipboard chars=\(text.count)\n\(clipped)", isError: false)
            } else if action == "write" {
                guard let text = args["text"] as? String else {
                    return textResult("clipboard write requires 'text'.", isError: true)
                }
                pb.clearContents()
                pb.setString(text, forType: .string)
                return textResult("clipboard updated chars=\(text.count)", isError: false)
            } else {
                return textResult("Unsupported clipboard action '\(action)'. Use read or write.", isError: true)
            }

        case "cu_window":
            let action = args["action"] as? String ?? ""
            let app = args["app"] as? String
            let windowId = asUInt32(args["window_id"])
            let x = asDouble(args["x"])
            let y = asDouble(args["y"])
            let width = asDouble(args["width"])
            let height = asDouble(args["height"])
            let confirmed = (args["confirmed"] as? Bool) ?? false
            return fromEngineResult(WindowEngine.performWindowAction(
                action: action,
                appQuery: app,
                windowId: windowId,
                x: x,
                y: y,
                width: width,
                height: height,
                confirmed: confirmed
            ))

        default:
            return textResult("Unknown tool '\(name)'.", isError: true)
        }
    }

    public static func buildStatusReport(includeWindows: Bool) -> String {
        let axOk = WindowEngine.hasAccessibilityPermission()
        let scrOk = WindowEngine.hasScreenRecordingPermission()
        let displays = WindowEngine.allDisplaysSummary()
        let front = WindowEngine.frontmostApp()

        var lines: [String] = [
            "input_mode: \(WindowEngine.inputMode.rawValue) user_yield=\(UserActivityGuard.isEnabled) overlay=\(VirtualCursorOverlay.isEnabled)",
            "permissions: accessibility=\(axOk) screen_recording=\(scrOk)"
        ]
        if !axOk || !scrOk {
            var missing: [String] = []
            if !axOk { missing.append("Accessibility") }
            if !scrOk { missing.append("Screen & System Audio Recording") }
            lines.append("action_required: grant \(missing.joined(separator: " & ")) in System Settings > Privacy & Security for the host app.")
        }

        let displayStr = displays.map { d in
            "display#\(d.id)=\(Int(d.bounds.width))x\(Int(d.bounds.height))@\(String(format: "%.1f", d.scale))x origin=(\(Int(d.bounds.minX)),\(Int(d.bounds.minY)))"
        }.joined(separator: "; ")
        lines.append("displays: \(displayStr)")

        if let front {
            lines.append("frontmost: \"\(front.name)\" bundle=\(front.bundleId) pid=\(front.pid)")
        } else {
            lines.append("frontmost: none")
        }

        if includeWindows {
            let windows = WindowEngine.visibleWindows()
            lines.append("visible_windows (\(windows.count)):")
            for win in windows.prefix(25) {
                let titlePart = win.title.isEmpty ? "" : " \"\(win.title.prefix(40))\""
                lines.append("  #\(win.windowId) [\(win.appName)]\(titlePart) (\(Int(win.frame.minX)),\(Int(win.frame.minY)) \(Int(win.frame.width))x\(Int(win.frame.height)))")
            }
        }
        return lines.joined(separator: "\n")
    }

    private static func fromEngineResult(_ result: Result<String, EngineError>) -> [String: Any] {
        switch result {
        case .success(let text):
            return textResult(text, isError: false)
        case .failure(let err):
            return textResult(err.localizedDescription, isError: true)
        }
    }

    private static func screenshotMCPResult(
        shot: ScreenshotResult,
        prefixText: String = "",
        ignoreUnchanged: Bool = false
    ) -> [String: Any] {
        let kb = String(format: "%.1f", Double(shot.jpegData.count) / 1024.0)
        let gridTag = shot.gridDrawn ? " grid=100px" : ""
        let meta = "\(prefixText)\(shot.description) image=\(shot.imageWidth)x\(shot.imageHeight) logical=(\(Int(shot.logicalFrame.minX)),\(Int(shot.logicalFrame.minY)),\(Int(shot.logicalFrame.width)),\(Int(shot.logicalFrame.height))) size_kb=\(kb)\(gridTag) hash=\(shot.hash.prefix(12)) elapsed_ms=\(shot.elapsedMs)"
        if !ignoreUnchanged && shot.unchanged {
            return textResult("\(meta)\n(unchanged since last screenshot; image payload skipped)", isError: false)
        }
        return [
            "content": [
                ["type": "text", "text": meta],
                ["type": "image", "data": shot.jpegData.base64EncodedString(), "mimeType": "image/jpeg"]
            ],
            "isError": false
        ]
    }

    private static func textResult(_ text: String, isError: Bool) -> [String: Any] {
        [
            "content": [
                ["type": "text", "text": text]
            ],
            "isError": isError
        ]
    }

    private static func sendJSON(_ obj: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: []),
              var line = String(data: data, encoding: .utf8) else {
            return
        }
        line.append("\n")
        writeLock.lock()
        defer { writeLock.unlock() }
        fputs(line, stdout)
        fflush(stdout)
    }

    private static func parseRegion(_ dict: [String: Any]?) -> CGRect? {
        guard let dict,
              let x = asDouble(dict["x"]),
              let y = asDouble(dict["y"]),
              let w = asDouble(dict["width"]),
              let h = asDouble(dict["height"]) else {
            return nil
        }
        return CGRect(x: x, y: y, width: w, height: h)
    }

    private static func asInt(_ val: Any?) -> Int? {
        if let i = val as? Int { return i }
        if let d = val as? Double { return Int(d) }
        if let n = val as? NSNumber { return n.intValue }
        return nil
    }

    private static func asUInt32(_ val: Any?) -> UInt32? {
        guard let i = asInt(val), i >= 0 else { return nil }
        return UInt32(i)
    }

    private static func asDouble(_ val: Any?) -> Double? {
        if let d = val as? Double { return d }
        if let i = val as? Int { return Double(i) }
        if let n = val as? NSNumber { return n.doubleValue }
        return nil
    }
}
