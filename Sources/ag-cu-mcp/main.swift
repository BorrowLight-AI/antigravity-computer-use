import AppKit
import CuCore
import Foundation

// Initialize AppKit/WindowServer connection headlessly (no Dock icon)
// so ScreenCaptureKit and CoreGraphics never stall or hit CGS_REQUIRE_INIT.
_ = CGMainDisplayID()
let app = NSApplication.shared

let args = CommandLine.arguments
if args.contains("--version") {
    app.setActivationPolicy(.prohibited)
    print("ag-cu-mcp 0.1.0")
    exit(0)
}

if args.contains("--self-test") {
    app.setActivationPolicy(.prohibited)
    print("=== ag-cu-mcp self-test ===")
    print(MCPServer.buildStatusReport(includeWindows: true))
    exit(0)
}

if args.contains("--demo-overlay") {
    app.setActivationPolicy(.accessory)
    VirtualCursorOverlay.runtimeUIActive = true
    DispatchQueue.global(qos: .userInitiated).async {
        let base = CGEvent(source: nil)?.location ?? CGPoint(x: 600, y: 400)
        let points = [
            CGPoint(x: base.x - 140, y: base.y - 60),
            CGPoint(x: base.x + 140, y: base.y - 60),
            CGPoint(x: base.x + 120, y: base.y + 90),
            CGPoint(x: base.x - 80, y: base.y + 70),
        ]
        for (idx, pt) in points.enumerated() {
            VirtualCursorOverlay.shared.showStatus("✦ AI 虚拟鼠标演示 · 常驻平滑滑行", near: pt)
            VirtualCursorOverlay.shared.pulseCursor(at: pt, kind: idx == 2 ? "right_click" : "click")
            usleep(620_000)
        }
        usleep(700_000)
        VirtualCursorOverlay.shared.dismissAll()
        usleep(350_000)
        print("DEMO_OVERLAY_OK")
        exit(0)
    }
    app.run()
}

app.setActivationPolicy(.accessory)
VirtualCursorOverlay.runtimeUIActive = true

DispatchQueue.global(qos: .userInitiated).async {
    MCPServer.run()
    exit(0)
}

app.run()
