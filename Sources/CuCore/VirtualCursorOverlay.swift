import AppKit
import CoreGraphics
import Foundation
import QuartzCore

public final class VirtualCursorOverlay {
    public struct DisplayGeometry: Equatable {
        public let frame: CGRect
        public let visibleFrame: CGRect

        public init(frame: CGRect, visibleFrame: CGRect) {
            self.frame = frame
            self.visibleFrame = visibleFrame
        }
    }

    public static let shared = VirtualCursorOverlay()
    public static let defaultIdleTimeoutMs = 25_000

    /// Enabled only in normal `ag-cu-mcp` server runs; stays false in unit tests and `--self-test`.
    public static var runtimeUIActive = false

    public static func resolveEnabled(envValue: String?) -> Bool {
        guard let raw = envValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !raw.isEmpty else {
            return true
        }
        return !["0", "false", "off", "no"].contains(raw)
    }

    public static var isEnabled: Bool {
        resolveEnabled(envValue: ProcessInfo.processInfo.environment["AG_CU_OVERLAY"])
    }

    public static func resolveIdleTimeoutMs(envValue: String?) -> Int {
        guard let raw = envValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !raw.isEmpty else {
            return defaultIdleTimeoutMs
        }
        if ["0", "forever", "always", "none", "infinite"].contains(raw) {
            return 0
        }
        guard let parsed = Int(raw), parsed > 0 else {
            return defaultIdleTimeoutMs
        }
        return max(3_000, min(300_000, parsed))
    }

    public static var idleTimeoutMs: Int {
        resolveIdleTimeoutMs(envValue: ProcessInfo.processInfo.environment["AG_CU_CURSOR_IDLE_MS"])
    }

    public static func glideDuration(from origin: CGPoint?, to destination: CGPoint) -> Double {
        guard let origin else { return 0.0 }
        let dx = Double(destination.x - origin.x)
        let dy = Double(destination.y - origin.y)
        let distance = hypot(dx, dy)
        if distance < 20.0 {
            return 0.12
        }
        return min(0.36, max(0.16, 0.14 + distance / 3200.0))
    }

    public static func cgPointToAppKitFrame(
        cgPoint: CGPoint,
        primaryScreenHeight: Double,
        size: Double
    ) -> CGRect {
        let appKitY = primaryScreenHeight - cgPoint.y
        return CGRect(
            x: cgPoint.x - size / 2.0,
            y: appKitY - size / 2.0,
            width: size,
            height: size
        )
    }

    public static func selectTargetScreenVisibleFrame(
        forCGPoint cgPoint: CGPoint?,
        primaryScreenHeight: Double,
        displays: [DisplayGeometry]
    ) -> CGRect {
        let fallback = displays.first?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1280, height: 800)
        guard let cgPoint else {
            return fallback
        }
        let appKitPt = CGPoint(x: cgPoint.x, y: primaryScreenHeight - cgPoint.y)
        if let matched = displays.first(where: { $0.frame.contains(appKitPt) }) {
            return matched.visibleFrame
        }
        return fallback
    }

    public static func statusPillFrame(
        visibleFrame: CGRect,
        width: Double,
        height: Double
    ) -> CGRect {
        CGRect(
            x: visibleFrame.minX + (visibleFrame.width - width) / 2.0,
            y: visibleFrame.maxY - height - 14.0,
            width: width,
            height: height
        )
    }

    private var statusPanel: NSPanel?
    private var statusLabel: NSTextField?
    private var statusDot: NSView?
    private var statusBorderView: NSView?
    private var statusHideWorkItem: DispatchWorkItem?

    private var cursorPanel: NSPanel?
    private var cursorView: ModernVirtualCursorView?
    private var lastCursorCGPoint: CGPoint?
    private var cursorIdleWorkItem: DispatchWorkItem?

    private init() {}

    public func showStatus(_ text: String, near cgPoint: CGPoint? = nil) {
        guard Self.isEnabled, Self.runtimeUIActive else { return }
        DispatchQueue.main.async { [weak self] in
            self?.presentStatusOnMain(text, near: cgPoint)
        }
    }

    public func hideStatus() {
        guard Self.runtimeUIActive else { return }
        DispatchQueue.main.async { [weak self] in
            self?.scheduleStatusFadeOnMain()
        }
    }

    public func touchActivity() {
        guard Self.isEnabled, Self.runtimeUIActive else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, let panel = self.cursorPanel, panel.isVisible else { return }
            self.scheduleCursorIdleFadeOnMain()
        }
    }

    public func dismissAll() {
        guard Self.runtimeUIActive else { return }
        DispatchQueue.main.async { [weak self] in
            self?.dismissAllOnMain()
        }
    }

    public func pulseCursor(at cgPoint: CGPoint, kind: String = "click") {
        guard Self.isEnabled, Self.runtimeUIActive else { return }
        DispatchQueue.main.async { [weak self] in
            self?.presentCursorOnMain(cgPoint: cgPoint, kind: kind)
        }
    }

    private static func primaryDisplayHeight() -> Double {
        let cgMainHeight = Double(CGDisplayBounds(CGMainDisplayID()).height)
        if cgMainHeight > 0 {
            return cgMainHeight
        }
        return Double(NSScreen.screens.first(where: { $0.frame.origin == .zero })?.frame.height ?? 982.0)
    }

    private func presentStatusOnMain(_ text: String, near cgPoint: CGPoint?) {
        statusHideWorkItem?.cancel()
        statusHideWorkItem = nil

        let textSize = (text as NSString).size(withAttributes: [
            .font: NSFont.systemFont(ofSize: 12.5, weight: .medium)
        ])
        let width = max(210.0, ceil(textSize.width) + 46.0)
        let height = 32.0
        let primaryHeight = Self.primaryDisplayHeight()
        let displays = NSScreen.screens.map { DisplayGeometry(frame: $0.frame, visibleFrame: $0.visibleFrame) }
        let visible = Self.selectTargetScreenVisibleFrame(
            forCGPoint: cgPoint,
            primaryScreenHeight: primaryHeight,
            displays: displays
        )
        let frame = Self.statusPillFrame(visibleFrame: visible, width: width, height: height)

        if statusPanel == nil {
            let panel = makeOverlayPanel(frame: frame)
            let glass = NSVisualEffectView(frame: NSRect(origin: .zero, size: frame.size))
            glass.autoresizingMask = [.width, .height]
            glass.material = .hudWindow
            glass.blendingMode = .behindWindow
            glass.state = .active
            glass.appearance = NSAppearance(named: .darkAqua)
            glass.wantsLayer = true
            glass.layer?.cornerRadius = height / 2.0
            glass.layer?.masksToBounds = true

            let borderView = NSView(frame: NSRect(origin: .zero, size: frame.size))
            borderView.autoresizingMask = [.width, .height]
            borderView.wantsLayer = true
            borderView.layer?.backgroundColor = NSColor(red: 0.05, green: 0.09, blue: 0.16, alpha: 0.35).cgColor
            borderView.layer?.cornerRadius = height / 2.0
            borderView.layer?.borderWidth = 1.0
            borderView.layer?.borderColor = NSColor(red: 0.22, green: 0.74, blue: 0.97, alpha: 0.45).cgColor
            glass.addSubview(borderView)

            let dot = NSView(frame: NSRect(x: 13, y: (height - 8) / 2.0, width: 8, height: 8))
            dot.wantsLayer = true
            dot.layer?.backgroundColor = NSColor(red: 0.13, green: 0.83, blue: 0.93, alpha: 1.0).cgColor
            dot.layer?.cornerRadius = 4.0
            let pulse = CABasicAnimation(keyPath: "opacity")
            pulse.fromValue = 1.0
            pulse.toValue = 0.38
            pulse.duration = 0.95
            pulse.autoreverses = true
            pulse.repeatCount = .infinity
            dot.layer?.add(pulse, forKey: "hudPulse")
            borderView.addSubview(dot)

            let label = NSTextField(labelWithString: text)
            label.font = NSFont.systemFont(ofSize: 12.5, weight: .medium)
            label.textColor = NSColor(white: 0.98, alpha: 0.96)
            label.lineBreakMode = .byTruncatingTail
            label.frame = NSRect(x: 28, y: 7, width: width - 42, height: 18)
            borderView.addSubview(label)

            panel.contentView = glass
            panel.alphaValue = 0.0
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.18
                panel.animator().alphaValue = 1.0
            }

            statusPanel = panel
            statusLabel = label
            statusDot = dot
            statusBorderView = borderView
        } else if let panel = statusPanel {
            panel.setFrame(frame, display: true)
            statusBorderView?.frame = NSRect(origin: .zero, size: frame.size)
            statusLabel?.frame = NSRect(x: 28, y: 7, width: width - 42, height: 18)
            statusLabel?.stringValue = text
            let isYield = text.contains("等待")
            statusDot?.layer?.backgroundColor = (isYield
                ? NSColor(red: 0.98, green: 0.75, blue: 0.14, alpha: 1.0)
                : NSColor(red: 0.13, green: 0.83, blue: 0.93, alpha: 1.0)).cgColor
            statusBorderView?.layer?.borderColor = (isYield
                ? NSColor(red: 0.98, green: 0.75, blue: 0.14, alpha: 0.55)
                : NSColor(red: 0.22, green: 0.74, blue: 0.97, alpha: 0.45)).cgColor
            if !panel.isVisible {
                panel.alphaValue = 0.0
                panel.orderFrontRegardless()
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.18
                    panel.animator().alphaValue = 1.0
                }
            } else {
                panel.alphaValue = 1.0
                panel.orderFrontRegardless()
            }
        }
    }

    private func scheduleStatusFadeOnMain() {
        statusHideWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, let panel = self.statusPanel, panel.isVisible else { return }
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.25
                panel.animator().alphaValue = 0.0
            }, completionHandler: { [weak self] in
                DispatchQueue.main.async {
                    if let p = self?.statusPanel, p.alphaValue <= 0.02 {
                        p.orderOut(nil)
                    }
                }
            })
        }
        statusHideWorkItem = work
        // Keep status pill steady between rapid turns, then fade softly; virtual cursor remains persistent.
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(1500), execute: work)
    }

    private func presentCursorOnMain(cgPoint: CGPoint, kind: String) {
        cursorIdleWorkItem?.cancel()
        let size = 116.0
        let primaryHeight = Self.primaryDisplayHeight()
        let frame = Self.cgPointToAppKitFrame(cgPoint: cgPoint, primaryScreenHeight: primaryHeight, size: size)
        let originForGlide: CGPoint? = (cursorPanel?.isVisible == true) ? lastCursorCGPoint : nil
        let glideSec = Self.glideDuration(from: originForGlide, to: cgPoint)
        lastCursorCGPoint = cgPoint

        if cursorPanel == nil {
            let panel = makeOverlayPanel(frame: frame)
            let view = ModernVirtualCursorView(frame: NSRect(origin: .zero, size: frame.size))
            panel.contentView = view
            panel.alphaValue = 0.0
            cursorPanel = panel
            cursorView = view
        }

        guard let panel = cursorPanel, let view = cursorView else { return }
        view.updateStyle(kind: kind)

        if !panel.isVisible {
            panel.setFrame(frame, display: true)
            panel.alphaValue = 0.0
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.20
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                panel.animator().alphaValue = 1.0
            }
            view.triggerClickRipple(delay: 0.05)
        } else {
            panel.alphaValue = 1.0
            panel.orderFrontRegardless()
            if glideSec > 0.0 {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = glideSec
                    ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                    panel.animator().setFrame(frame, display: true)
                }
            } else {
                panel.setFrame(frame, display: true)
            }
            view.triggerClickRipple(delay: max(0.0, glideSec * 0.65))
        }

        scheduleCursorIdleFadeOnMain()
    }

    private func scheduleCursorIdleFadeOnMain() {
        cursorIdleWorkItem?.cancel()
        cursorIdleWorkItem = nil

        let timeoutMs = Self.idleTimeoutMs
        guard timeoutMs > 0 else { return }

        let work = DispatchWorkItem { [weak self] in
            guard let self, let panel = self.cursorPanel, panel.isVisible else { return }
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.32
                panel.animator().alphaValue = 0.0
            }, completionHandler: { [weak self] in
                DispatchQueue.main.async {
                    if let p = self?.cursorPanel, p.alphaValue <= 0.02 {
                        p.orderOut(nil)
                    }
                }
            })
        }
        cursorIdleWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(timeoutMs), execute: work)
    }

    private func dismissAllOnMain() {
        statusHideWorkItem?.cancel()
        cursorIdleWorkItem?.cancel()
        statusHideWorkItem = nil
        cursorIdleWorkItem = nil

        if let sPanel = statusPanel, sPanel.isVisible {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.20
                sPanel.animator().alphaValue = 0.0
            }, completionHandler: {
                DispatchQueue.main.async { sPanel.orderOut(nil) }
            })
        }
        if let cPanel = cursorPanel, cPanel.isVisible {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.25
                cPanel.animator().alphaValue = 0.0
            }, completionHandler: {
                DispatchQueue.main.async { cPanel.orderOut(nil) }
            })
        }
    }

    private func makeOverlayPanel(frame: CGRect) -> NSPanel {
        let panel = NSPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.isFloatingPanel = true
        panel.level = .screenSaver
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        return panel
    }
}

private final class ModernVirtualCursorView: NSView {
    private let rippleLayer = CAShapeLayer()
    private let pointerGroupLayer = CALayer()
    private let pointerShadowLayer = CAShapeLayer()
    private let pointerGradient = CAGradientLayer()
    private let pointerFillMask = CAShapeLayer()
    private let pointerBorderLayer = CAShapeLayer()

    private let badgeContainer = CALayer()
    private let badgeBorderLayer = CAShapeLayer()
    private let badgeTextLayer = CATextLayer()

    private var currentKind: String = "click"

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        setupLayers()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupLayers() {
        guard let root = layer else { return }
        let scale = NSScreen.main?.backingScaleFactor ?? 2.0
        root.contentsScale = scale

        let cx = bounds.midX
        let cy = bounds.midY

        // 1. Click ripple ring centered strictly at cursor hotspot (cx, cy)
        let rippleSize: CGFloat = 48.0
        rippleLayer.frame = CGRect(
            x: cx - rippleSize / 2.0,
            y: cy - rippleSize / 2.0,
            width: rippleSize,
            height: rippleSize
        )
        rippleLayer.path = CGPath(ellipseIn: CGRect(origin: .zero, size: CGSize(width: rippleSize, height: rippleSize)), transform: nil)
        rippleLayer.fillColor = NSColor(red: 0.02, green: 0.71, blue: 0.83, alpha: 0.16).cgColor
        rippleLayer.strokeColor = NSColor(red: 0.13, green: 0.83, blue: 0.93, alpha: 0.95).cgColor
        rippleLayer.lineWidth = 2.2
        rippleLayer.opacity = 0.0
        rippleLayer.contentsScale = scale
        root.addSublayer(rippleLayer)

        // 2. Crisp vector pointer anchored at canvas center (cx, cy)
        // AppKit layer coordinates have bottom-left origin: tip is at (cx, cy), body extends +x and -y.
        pointerGroupLayer.frame = bounds
        pointerGroupLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        pointerGroupLayer.position = CGPoint(x: cx, y: cy)
        pointerGroupLayer.contentsScale = scale

        let arrowPath = makeFigmaArrowPath(tip: CGPoint(x: cx, y: cy))

        pointerShadowLayer.frame = bounds
        pointerShadowLayer.path = arrowPath
        pointerShadowLayer.fillColor = NSColor.white.cgColor
        pointerShadowLayer.shadowColor = NSColor.black.cgColor
        pointerShadowLayer.shadowOpacity = 0.34
        pointerShadowLayer.shadowRadius = 6.0
        pointerShadowLayer.shadowOffset = CGSize(width: 0, height: -2.5)
        pointerShadowLayer.contentsScale = scale
        pointerGroupLayer.addSublayer(pointerShadowLayer)

        pointerGradient.frame = bounds
        pointerGradient.startPoint = CGPoint(x: 0.35, y: 0.70)
        pointerGradient.endPoint = CGPoint(x: 0.75, y: 0.25)
        pointerGradient.contentsScale = scale

        pointerFillMask.frame = bounds
        pointerFillMask.path = arrowPath
        pointerFillMask.fillColor = NSColor.white.cgColor
        pointerFillMask.contentsScale = scale
        pointerGradient.mask = pointerFillMask
        pointerGroupLayer.addSublayer(pointerGradient)

        pointerBorderLayer.frame = bounds
        pointerBorderLayer.path = arrowPath
        pointerBorderLayer.fillColor = NSColor.clear.cgColor
        pointerBorderLayer.strokeColor = NSColor.white.withAlphaComponent(0.96).cgColor
        pointerBorderLayer.lineWidth = 2.1
        pointerBorderLayer.lineJoin = .round
        pointerBorderLayer.lineCap = .round
        pointerBorderLayer.contentsScale = scale
        pointerGroupLayer.addSublayer(pointerBorderLayer)

        root.addSublayer(pointerGroupLayer)

        // 3. Figma-style collaborator "✦ AI" pill tucked to bottom-right of pointer
        let pillFrame = CGRect(x: cx + 12, y: cy - 35, width: 34, height: 19)
        badgeContainer.frame = pillFrame
        badgeContainer.backgroundColor = NSColor(red: 0.06, green: 0.09, blue: 0.16, alpha: 0.90).cgColor
        badgeContainer.cornerRadius = 9.5
        badgeContainer.shadowColor = NSColor.black.cgColor
        badgeContainer.shadowOpacity = 0.28
        badgeContainer.shadowRadius = 4.0
        badgeContainer.shadowOffset = CGSize(width: 0, height: -1.5)
        badgeContainer.contentsScale = scale

        badgeBorderLayer.frame = CGRect(origin: .zero, size: pillFrame.size)
        badgeBorderLayer.path = CGPath(
            roundedRect: CGRect(origin: .zero, size: pillFrame.size).insetBy(dx: 0.5, dy: 0.5),
            cornerWidth: 9.0,
            cornerHeight: 9.0,
            transform: nil
        )
        badgeBorderLayer.fillColor = NSColor.clear.cgColor
        badgeBorderLayer.lineWidth = 1.0
        badgeBorderLayer.contentsScale = scale
        badgeContainer.addSublayer(badgeBorderLayer)

        badgeTextLayer.frame = CGRect(x: 0, y: 3.0, width: pillFrame.width, height: 13)
        badgeTextLayer.string = "✦ AI"
        badgeTextLayer.alignmentMode = .center
        badgeTextLayer.font = NSFont.systemFont(ofSize: 9.5, weight: .semibold)
        badgeTextLayer.fontSize = 9.5
        badgeTextLayer.foregroundColor = NSColor.white.cgColor
        badgeTextLayer.contentsScale = scale
        badgeContainer.addSublayer(badgeTextLayer)

        root.addSublayer(badgeContainer)
        updateStyle(kind: "click")
    }

    func updateStyle(kind: String) {
        currentKind = kind
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if kind == "right_click" {
            // Warm Amber -> Coral Rose for context-menu actions
            pointerGradient.colors = [
                NSColor(red: 0.96, green: 0.62, blue: 0.04, alpha: 1.0).cgColor,
                NSColor(red: 0.96, green: 0.25, blue: 0.37, alpha: 1.0).cgColor,
            ]
            let warm = NSColor(red: 0.98, green: 0.75, blue: 0.14, alpha: 0.85)
            rippleLayer.strokeColor = warm.cgColor
            rippleLayer.fillColor = warm.withAlphaComponent(0.16).cgColor
            badgeBorderLayer.strokeColor = warm.cgColor
        } else {
            // Electric Indigo -> Cyan-Teal for primary actions
            pointerGradient.colors = [
                NSColor(red: 0.31, green: 0.27, blue: 0.90, alpha: 1.0).cgColor,
                NSColor(red: 0.02, green: 0.71, blue: 0.83, alpha: 1.0).cgColor,
            ]
            let cool = NSColor(red: 0.13, green: 0.83, blue: 0.93, alpha: 0.88)
            rippleLayer.strokeColor = cool.cgColor
            rippleLayer.fillColor = cool.withAlphaComponent(0.16).cgColor
            badgeBorderLayer.strokeColor = cool.cgColor
        }
        CATransaction.commit()
    }

    func triggerClickRipple(delay: Double = 0.0) {
        let perform = { [weak self] in
            guard let self else { return }

            // Soft tap spring on pointer
            let press = CAKeyframeAnimation(keyPath: "transform.scale")
            press.values = [1.0, 0.85, 1.02, 1.0]
            press.keyTimes = [0.0, 0.32, 0.72, 1.0]
            press.duration = 0.24
            press.timingFunctions = [
                CAMediaTimingFunction(name: .easeOut),
                CAMediaTimingFunction(name: .easeInEaseOut),
                CAMediaTimingFunction(name: .easeOut),
            ]
            self.pointerGroupLayer.add(press, forKey: "tapScale")

            // Single clean water-ripple expansion from hotspot
            let scaleAnim = CABasicAnimation(keyPath: "transform.scale")
            scaleAnim.fromValue = 0.24
            scaleAnim.toValue = 1.65

            let opacityAnim = CAKeyframeAnimation(keyPath: "opacity")
            opacityAnim.values = [0.0, 0.85, 0.0]
            opacityAnim.keyTimes = [0.0, 0.16, 1.0]

            let group = CAAnimationGroup()
            group.animations = [scaleAnim, opacityAnim]
            group.duration = 0.44
            group.timingFunction = CAMediaTimingFunction(controlPoints: 0.16, 1.0, 0.3, 1.0)
            group.isRemovedOnCompletion = true
            self.rippleLayer.add(group, forKey: "clickRipple")
        }

        if delay <= 0.01 {
            perform()
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(Int((delay * 1000).rounded()))) {
                perform()
            }
        }
    }

    private func makeFigmaArrowPath(tip: CGPoint) -> CGPath {
        // Proportioned modern desktop cursor (~18x23pt) in bottom-left AppKit coordinates
        let p = CGMutablePath()
        p.move(to: tip)
        p.addLine(to: CGPoint(x: tip.x + 1.2, y: tip.y - 22.0))
        p.addLine(to: CGPoint(x: tip.x + 6.6, y: tip.y - 16.8))
        p.addLine(to: CGPoint(x: tip.x + 10.2, y: tip.y - 23.8))
        p.addLine(to: CGPoint(x: tip.x + 13.4, y: tip.y - 22.2))
        p.addLine(to: CGPoint(x: tip.x + 9.8, y: tip.y - 15.2))
        p.addLine(to: CGPoint(x: tip.x + 17.5, y: tip.y - 14.5))
        p.closeSubpath()
        return p
    }
}
