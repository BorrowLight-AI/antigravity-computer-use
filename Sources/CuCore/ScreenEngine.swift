import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import CryptoKit
import Foundation
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

public enum CaptureBackend: Equatable {
    case scScreenshotManager
    case scStreamSingleFrame
}

public struct CapturedFrame {
    public let image: CGImage
    public let logicalFrame: CGRect
    public let description: String
    public let appName: String
    public let bundleId: String
    public let pid: pid_t
    public let windowId: UInt32

    public init(
        image: CGImage,
        logicalFrame: CGRect,
        description: String,
        appName: String = "",
        bundleId: String = "",
        pid: pid_t = 0,
        windowId: UInt32 = 0
    ) {
        self.image = image
        self.logicalFrame = logicalFrame
        self.description = description
        self.appName = appName
        self.bundleId = bundleId
        self.pid = pid
        self.windowId = windowId
    }
}

public struct ScreenshotResult {
    public let jpegData: Data
    public let imageWidth: Int
    public let imageHeight: Int
    public let logicalFrame: CGRect
    public let hash: String
    public let unchanged: Bool
    public let description: String
    public let elapsedMs: Int
    public let gridDrawn: Bool

    public init(
        jpegData: Data,
        imageWidth: Int,
        imageHeight: Int,
        logicalFrame: CGRect,
        hash: String,
        unchanged: Bool,
        description: String,
        elapsedMs: Int,
        gridDrawn: Bool = false
    ) {
        self.jpegData = jpegData
        self.imageWidth = imageWidth
        self.imageHeight = imageHeight
        self.logicalFrame = logicalFrame
        self.hash = hash
        self.unchanged = unchanged
        self.description = description
        self.elapsedMs = elapsedMs
        self.gridDrawn = gridDrawn
    }
}

public enum ScreenEngine {
    public struct WindowCandidate: Equatable {
        public let windowId: UInt32
        public let pid: pid_t
        public let appName: String
        public let bundleId: String
        public let title: String
        public let frame: CGRect
        public let layer: Int
        public let isOnScreen: Bool

        public init(
            windowId: UInt32,
            pid: pid_t,
            appName: String,
            bundleId: String,
            title: String,
            frame: CGRect,
            layer: Int,
            isOnScreen: Bool
        ) {
            self.windowId = windowId
            self.pid = pid
            self.appName = appName
            self.bundleId = bundleId
            self.title = title
            self.frame = frame
            self.layer = layer
            self.isOnScreen = isOnScreen
        }
    }

    public static func selectBestWindow(
        candidates: [WindowCandidate],
        appQuery: String?,
        preferredWindowId: UInt32?
    ) -> WindowCandidate? {
        if let preferredWindowId,
           let exact = candidates.first(where: { $0.windowId == preferredWindowId }) {
            return exact
        }

        let eligible = candidates.filter {
            $0.layer == 0 && $0.frame.width >= 80 && $0.frame.height >= 80
        }

        let trimmed = appQuery?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let matching: [WindowCandidate]
        if !trimmed.isEmpty {
            let lower = trimmed.lowercased()
            matching = eligible.filter {
                $0.bundleId.lowercased() == lower ||
                $0.appName.lowercased() == lower ||
                $0.bundleId.lowercased().contains(lower) ||
                $0.appName.lowercased().contains(lower) ||
                $0.title.lowercased().contains(lower)
            }
        } else {
            matching = eligible
        }

        return matching.max { lhs, rhs in
            if lhs.isOnScreen != rhs.isOnScreen {
                return !lhs.isOnScreen && rhs.isOnScreen
            }
            let lhsArea = lhs.frame.width * lhs.frame.height
            let rhsArea = rhs.frame.width * rhs.frame.height
            return lhsArea < rhsArea
        }
    }

    public static func shouldFallbackToDisplay(appQuery: String?, windowId: UInt32?) -> Bool {
        let hasApp = !(appQuery?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        return !hasApp && windowId == nil
    }

    public static func preferredCaptureBackend(
        for version: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
    ) -> CaptureBackend {
        version.majorVersion >= 14 ? .scScreenshotManager : .scStreamSingleFrame
    }

    public static func captureRawImage(
        target: String,
        appQuery: String?,
        windowId: UInt32?,
        region: CGRect?,
        maxDim: Int
    ) -> Result<CapturedFrame, EngineError> {
        guard WindowEngine.hasScreenRecordingPermission() else {
            return .failure(.permissionDenied("Screen Recording permission is not granted. Enable it in System Settings > Privacy & Security > Screen & System Audio Recording for the host app."))
        }

        let semaphore = DispatchSemaphore(value: 0)
        var capturedResult: Result<CapturedFrame, EngineError> = .failure(.executionFailed("Screen capture timed out."))

        Task.detached(priority: .userInitiated) {
            defer { semaphore.signal() }
            do {
                let lowerTarget = target.lowercased()
                let content = try await SCShareableContent.excludingDesktopWindows(
                    false,
                    onScreenWindowsOnly: lowerTarget != "window"
                )

                let filter: SCContentFilter
                let logicalFrame: CGRect
                let desc: String
                var metaAppName = ""
                var metaBundleId = ""
                var metaPid: pid_t = 0
                var metaWindowId: UInt32 = 0

                if lowerTarget == "window" {
                    let candidates = content.windows.map { win in
                        WindowCandidate(
                            windowId: win.windowID,
                            pid: win.owningApplication?.processID ?? 0,
                            appName: win.owningApplication?.applicationName ?? "",
                            bundleId: win.owningApplication?.bundleIdentifier ?? "",
                            title: win.title ?? "",
                            frame: win.frame,
                            layer: win.windowLayer,
                            isOnScreen: win.isOnScreen
                        )
                    }
                    let fallbackWinInfo = WindowEngine.resolveTargetWindow(appQuery: appQuery, windowId: windowId)
                    let effectiveAppQuery = appQuery ?? fallbackWinInfo?.bundleId ?? fallbackWinInfo?.appName
                    let chosenCandidate = selectBestWindow(
                        candidates: candidates,
                        appQuery: effectiveAppQuery,
                        preferredWindowId: windowId ?? fallbackWinInfo?.windowId
                    )
                    let scWindow: SCWindow? = if let chosen = chosenCandidate {
                        content.windows.first(where: { $0.windowID == chosen.windowId })
                    } else if let info = fallbackWinInfo {
                        content.windows.first(where: { $0.windowID == info.windowId })
                    } else {
                        nil
                    }

                    if let scWindow {
                        filter = SCContentFilter(desktopIndependentWindow: scWindow)
                        logicalFrame = scWindow.frame
                        let appName = scWindow.owningApplication?.applicationName ?? fallbackWinInfo?.appName ?? "window"
                        metaAppName = appName
                        metaBundleId = scWindow.owningApplication?.bundleIdentifier ?? fallbackWinInfo?.bundleId ?? ""
                        metaPid = scWindow.owningApplication?.processID ?? fallbackWinInfo?.pid ?? 0
                        metaWindowId = scWindow.windowID
                        desc = "window=\(scWindow.windowID) app=\"\(appName)\""
                    } else if shouldFallbackToDisplay(appQuery: appQuery, windowId: windowId),
                              let display = content.displays.first {
                        // Fallback to main display only when no specific app or window_id was requested
                        filter = SCContentFilter(display: display, excludingWindows: [])
                        logicalFrame = display.frame
                        desc = "display=\(display.displayID) (fallback)"
                    } else {
                        let targetDesc = appQuery ?? windowId.map { "window #\($0)" } ?? "target"
                        capturedResult = .failure(.notFound("No captureable window found for '\(targetDesc)'. Make sure the app is open with a visible window."))
                        return
                    }
                } else if lowerTarget == "region", let region, region.width >= 4, region.height >= 4 {
                    guard let display = findDisplay(containing: region, in: content.displays) ?? content.displays.first else {
                        capturedResult = .failure(.notFound("No active display found."))
                        return
                    }
                    let clipped = region.intersection(display.frame)
                    guard !clipped.isNull, clipped.width >= 4, clipped.height >= 4 else {
                        capturedResult = .failure(.invalidArguments("Region does not intersect any active display."))
                        return
                    }
                    filter = SCContentFilter(display: display, excludingWindows: [])
                    logicalFrame = clipped
                    desc = "region=(\(Int(clipped.minX)),\(Int(clipped.minY)),\(Int(clipped.width)),\(Int(clipped.height)))"
                } else {
                    guard let display = content.displays.first else {
                        capturedResult = .failure(.notFound("No active display found."))
                        return
                    }
                    filter = SCContentFilter(display: display, excludingWindows: [])
                    logicalFrame = display.frame
                    desc = "display=\(display.displayID)"
                }

                let config = SCStreamConfiguration()
                config.showsCursor = false
                config.capturesAudio = false

                let safeMaxDim = max(256, min(4096, maxDim))
                let longEdge = max(logicalFrame.width, logicalFrame.height)
                let scale = longEdge > Double(safeMaxDim) ? (Double(safeMaxDim) / longEdge) : 1.0
                let outW = max(2, Int((logicalFrame.width * scale).rounded()))
                let outH = max(2, Int((logicalFrame.height * scale).rounded()))
                config.width = outW
                config.height = outH

                if lowerTarget == "region", let display = findDisplay(containing: logicalFrame, in: content.displays) {
                    config.sourceRect = CGRect(
                        x: logicalFrame.minX - display.frame.minX,
                        y: logicalFrame.minY - display.frame.minY,
                        width: logicalFrame.width,
                        height: logicalFrame.height
                    )
                } else if lowerTarget == "screen", let display = content.displays.first {
                    config.sourceRect = CGRect(origin: .zero, size: display.frame.size)
                }

                let image: CGImage
                if #available(macOS 14.0, *), preferredCaptureBackend() == .scScreenshotManager {
                    image = try await SCScreenshotManager.captureImage(
                        contentFilter: filter,
                        configuration: config
                    )
                } else {
                    image = try await captureSingleFrameViaSCStream(filter: filter, configuration: config)
                }
                capturedResult = .success(CapturedFrame(
                    image: image,
                    logicalFrame: logicalFrame,
                    description: desc,
                    appName: metaAppName,
                    bundleId: metaBundleId,
                    pid: metaPid,
                    windowId: metaWindowId
                ))
            } catch {
                capturedResult = .failure(.executionFailed("ScreenCaptureKit failed: \(error.localizedDescription)"))
            }
        }

        let waitRes = semaphore.wait(timeout: .now() + .seconds(8))
        if waitRes == .timedOut {
            return .failure(.executionFailed("ScreenCaptureKit timed out after 8s."))
        }
        return capturedResult
    }

    public static func shouldDrawGrid(
        gridRequested: Bool?,
        annotate: Bool,
        axElementCount: Int
    ) -> Bool {
        if let gridRequested {
            return gridRequested
        }
        return annotate && axElementCount == 0
    }

    public static func captureScreenshot(
        target: String,
        appQuery: String?,
        windowId: UInt32?,
        region: CGRect?,
        maxDim: Int,
        quality: Double,
        annotate: Bool,
        skipIfUnchanged: Bool,
        grid: Bool? = nil
    ) -> Result<ScreenshotResult, EngineError> {
        let start = CFAbsoluteTimeGetCurrent()
        let rawRes = captureRawImage(
            target: target,
            appQuery: appQuery,
            windowId: windowId,
            region: region,
            maxDim: maxDim
        )

        let raw: CapturedFrame
        switch rawRes {
        case .success(let frame): raw = frame
        case .failure(let err): return .failure(err)
        }

        let elements = (annotate || grid != nil) ? ElementStore.shared.allAXElements() : []
        let drawGrid = shouldDrawGrid(gridRequested: grid, annotate: annotate, axElementCount: elements.count)
        let finalImage = renderOverlays(
            on: raw.image,
            logicalFrame: raw.logicalFrame,
            elements: elements,
            annotate: annotate,
            grid: drawGrid
        ) ?? raw.image

        let clampedQuality = max(0.1, min(1.0, quality))
        guard let jpegData = encodeJPEG(finalImage, quality: clampedQuality) else {
            return .failure(.executionFailed("Failed to encode screenshot as JPEG."))
        }

        let digest = SHA256.hash(data: jpegData)
        let hashHex = digest.map { String(format: "%02x", $0) }.joined()
        let prev = ElementStore.shared.getLastCapture()
        let unchanged = skipIfUnchanged && (prev?.hash == hashHex)

        let coordMap = CaptureCoordinateMap(
            logicalFrame: raw.logicalFrame,
            imageWidth: finalImage.width,
            imageHeight: finalImage.height,
            hash: hashHex,
            appName: raw.appName,
            bundleId: raw.bundleId,
            pid: raw.pid,
            windowId: raw.windowId
        )
        ElementStore.shared.setLastCapture(coordMap)

        let elapsedMs = Int(((CFAbsoluteTimeGetCurrent() - start) * 1000.0).rounded())
        return .success(ScreenshotResult(
            jpegData: jpegData,
            imageWidth: finalImage.width,
            imageHeight: finalImage.height,
            logicalFrame: raw.logicalFrame,
            hash: hashHex,
            unchanged: unchanged,
            description: raw.description,
            elapsedMs: elapsedMs,
            gridDrawn: drawGrid
        ))
    }

    private static func findDisplay(containing rect: CGRect, in displays: [SCDisplay]) -> SCDisplay? {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        return displays.first(where: { $0.frame.contains(center) }) ?? displays.first(where: { $0.frame.intersects(rect) })
    }

    private static func encodeJPEG(_ image: CGImage, quality: Double) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: quality
        ]
        CGImageDestinationAddImage(dest, image, options as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }

    public static func renderOverlays(
        on image: CGImage,
        logicalFrame: CGRect,
        elements: [StoredAXElement],
        annotate: Bool,
        grid: Bool,
        gridStep: Int = 100
    ) -> CGImage? {
        if !grid && (!annotate || elements.isEmpty) {
            return image
        }
        guard logicalFrame.width > 0, logicalFrame.height > 0 else { return nil }
        let width = image.width
        let height = image.height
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

        // CoreGraphics bitmap context has bottom-left origin
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))

        if grid {
            drawCoordinateGrid(in: ctx, width: width, height: height, step: max(20, gridStep))
        }

        if annotate && !elements.isEmpty {
            let scaleX = Double(width) / logicalFrame.width
            let scaleY = Double(height) / logicalFrame.height
            let axBadgeColor = CGColor(red: 0.95, green: 0.18, blue: 0.10, alpha: 0.92)

            for item in elements {
                let intersection = item.frame.intersection(logicalFrame)
                guard !intersection.isNull, intersection.width >= 4, intersection.height >= 4 else { continue }

                let imgX = (item.frame.minX - logicalFrame.minX) * scaleX
                let imgW = item.frame.width * scaleX
                let imgH = item.frame.height * scaleY
                let topOffset = (item.frame.minY - logicalFrame.minY) * scaleY
                let imgY = Double(height) - topOffset - imgH

                let boxRect = CGRect(x: imgX, y: imgY, width: imgW, height: imgH)
                ctx.setStrokeColor(CGColor(red: 1.0, green: 0.25, blue: 0.15, alpha: 0.92))
                ctx.setLineWidth(1.5)
                ctx.stroke(boxRect)

                let label = String(item.ref.dropFirst()) // e1, e2...
                let tagW = Double(max(20, label.count * 7 + 8))
                let tagH = 14.0
                let tagRect = CGRect(
                    x: max(0, min(Double(width) - tagW, imgX)),
                    y: max(0, min(Double(height) - tagH, imgY + imgH - tagH)),
                    width: tagW,
                    height: tagH
                )
                drawBadge(in: ctx, rect: tagRect, text: label, bgColor: axBadgeColor)
            }
        }

        return ctx.makeImage()
    }

    private static func drawCoordinateGrid(in ctx: CGContext, width: Int, height: Int, step: Int) {
        let w = Double(width)
        let h = Double(height)
        let stepD = Double(step)
        let halfStep = stepD / 2.0

        // Major grid lines every `step` image pixels
        ctx.saveGState()
        ctx.setStrokeColor(CGColor(red: 0.92, green: 0.24, blue: 0.18, alpha: 0.36))
        ctx.setLineWidth(1.0)
        var x = stepD
        while x < w {
            ctx.move(to: CGPoint(x: x + 0.5, y: 0))
            ctx.addLine(to: CGPoint(x: x + 0.5, y: h))
            x += stepD
        }
        var y = stepD
        while y < h {
            let cgY = h - y - 0.5
            ctx.move(to: CGPoint(x: 0, y: cgY))
            ctx.addLine(to: CGPoint(x: w, y: cgY))
            y += stepD
        }
        ctx.strokePath()

        // Half-step minor edge ticks
        ctx.setStrokeColor(CGColor(red: 0.92, green: 0.24, blue: 0.18, alpha: 0.45))
        ctx.setLineWidth(1.0)
        var tx = halfStep
        while tx < w {
            if Int(tx.rounded()) % step != 0 {
                // Top and bottom ticks
                ctx.move(to: CGPoint(x: tx + 0.5, y: h))
                ctx.addLine(to: CGPoint(x: tx + 0.5, y: max(0, h - 6)))
                ctx.move(to: CGPoint(x: tx + 0.5, y: 0))
                ctx.addLine(to: CGPoint(x: tx + 0.5, y: min(h, 6)))
            }
            tx += halfStep
        }
        var ty = halfStep
        while ty < h {
            if Int(ty.rounded()) % step != 0 {
                let cgY = h - ty - 0.5
                // Left and right ticks
                ctx.move(to: CGPoint(x: 0, y: cgY))
                ctx.addLine(to: CGPoint(x: min(w, 6), y: cgY))
                ctx.move(to: CGPoint(x: w, y: cgY))
                ctx.addLine(to: CGPoint(x: max(0, w - 6), y: cgY))
            }
            ty += halfStep
        }
        ctx.strokePath()
        ctx.restoreGState()

        // Edge coordinate badges for reading image_x / image_y directly
        let badgeColor = CGColor(red: 0.06, green: 0.09, blue: 0.16, alpha: 0.80)
        let tagH = 14.0

        var gx = step
        while gx < width {
            if Double(gx) >= 36 && Double(gx) <= w - 36 {
                let label = "\(gx)"
                let tagW = Double(max(24, label.count * 7 + 8))
                let badgeX = max(0, min(w - tagW, Double(gx) - tagW / 2.0))
                // Top edge (imageY = 2 -> cgY = h - 2 - tagH)
                drawBadge(in: ctx, rect: CGRect(x: badgeX, y: h - 2 - tagH, width: tagW, height: tagH), text: label, bgColor: badgeColor)
                // Bottom edge (imageY = h - tagH - 2 -> cgY = 2)
                drawBadge(in: ctx, rect: CGRect(x: badgeX, y: 2, width: tagW, height: tagH), text: label, bgColor: badgeColor)
            }
            gx += step
        }

        var gy = step
        while gy < height {
            if Double(gy) >= 24 && Double(gy) <= h - 24 {
                let label = "\(gy)"
                let tagW = Double(max(24, label.count * 7 + 8))
                let cgY = max(0, min(h - tagH, (h - Double(gy)) - tagH / 2.0))
                // Left edge (imageX = 2)
                drawBadge(in: ctx, rect: CGRect(x: 2, y: cgY, width: tagW, height: tagH), text: label, bgColor: badgeColor)
                // Right edge (imageX = w - tagW - 2)
                drawBadge(in: ctx, rect: CGRect(x: w - tagW - 2, y: cgY, width: tagW, height: tagH), text: label, bgColor: badgeColor)
            }
            gy += step
        }

        // Interior coordinate tags at every 2*step intersection for reading center controls directly
        let interiorStep = step * 2
        let interiorBadgeColor = CGColor(red: 0.06, green: 0.09, blue: 0.16, alpha: 0.65)
        let interiorH = 12.0
        var ix = interiorStep
        while ix <= width - 60 {
            var iy = interiorStep
            while iy <= height - 40 {
                let label = "\(ix),\(iy)"
                let tagW = Double(max(34, label.count * 5 + 8))
                let imgX = Double(ix) + 2
                let imgY = Double(iy) + 2
                let cgY = h - imgY - interiorH
                drawBadge(
                    in: ctx,
                    rect: CGRect(x: imgX, y: cgY, width: tagW, height: interiorH),
                    text: label,
                    bgColor: interiorBadgeColor,
                    fontSize: 8.5
                )
                iy += interiorStep
            }
            ix += interiorStep
        }
    }

    private static func drawBadge(
        in ctx: CGContext,
        rect: CGRect,
        text: String,
        bgColor: CGColor,
        fontSize: CGFloat = 10
    ) {
        ctx.setFillColor(bgColor)
        ctx.fill(rect)

        let attrs: [NSAttributedString.Key: Any] = [
            .font: CTFontCreateWithName("Menlo-Bold" as CFString, fontSize, nil),
            .foregroundColor: CGColor(red: 1, green: 1, blue: 1, alpha: 1),
        ]
        if let attrStr = CFAttributedStringCreate(nil, text as CFString, attrs as CFDictionary) {
            let line = CTLineCreateWithAttributedString(attrStr)
            ctx.textPosition = CGPoint(x: rect.minX + 3, y: rect.minY + 3)
            CTLineDraw(line, ctx)
        }
    }

    private static func captureSingleFrameViaSCStream(
        filter: SCContentFilter,
        configuration: SCStreamConfiguration
    ) async throws -> CGImage {
        let queue = DispatchQueue(label: "com.antigravity.cu.scstream")
        let output = SingleFrameStreamOutput()
        let stream = SCStream(filter: filter, configuration: configuration, delegate: nil)
        try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: queue)
        try await stream.startCapture()

        let image: CGImage = try await withCheckedThrowingContinuation { continuation in
            output.setContinuation(continuation)
            queue.asyncAfter(deadline: .now() + .seconds(5)) {
                output.failIfPending(NSError(
                    domain: "CuCore.ScreenEngine",
                    code: -1,
                    userInfo: [NSLocalizedDescriptionKey: "SCStream single-frame capture timed out."]
                ))
            }
        }
        try? await stream.stopCapture()
        return image
    }
}

private final class SingleFrameStreamOutput: NSObject, SCStreamOutput, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<CGImage, Error>?
    private var finished = false
    private let ciContext = CIContext(options: nil)

    func setContinuation(_ continuation: CheckedContinuation<CGImage, Error>) {
        lock.lock()
        defer { lock.unlock() }
        if finished {
            continuation.resume(throwing: NSError(
                domain: "CuCore.ScreenEngine",
                code: -2,
                userInfo: [NSLocalizedDescriptionKey: "SCStream finished before continuation attached."]
            ))
            return
        }
        self.continuation = continuation
    }

    func failIfPending(_ error: Error) {
        lock.lock()
        guard !finished, let cont = continuation else {
            lock.unlock()
            return
        }
        finished = true
        continuation = nil
        lock.unlock()
        cont.resume(throwing: error)
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, CMSampleBufferIsValid(sampleBuffer) else { return }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        guard let cgImage = ciContext.createCGImage(ciImage, from: ciImage.extent) else { return }

        lock.lock()
        guard !finished, let cont = continuation else {
            lock.unlock()
            return
        }
        finished = true
        continuation = nil
        lock.unlock()
        cont.resume(returning: cgImage)
    }
}
