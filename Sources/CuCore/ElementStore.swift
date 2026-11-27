import ApplicationServices
import CoreGraphics
import Foundation

public struct StoredAXElement {
    public let ref: String
    public let element: AXUIElement
    public let role: String
    public let rawRole: String
    public let title: String
    public let frame: CGRect
    public let appName: String
    public let bundleId: String
    public let pid: pid_t

    public init(
        ref: String,
        element: AXUIElement,
        role: String,
        rawRole: String,
        title: String,
        frame: CGRect,
        appName: String,
        bundleId: String,
        pid: pid_t
    ) {
        self.ref = ref
        self.element = element
        self.role = role
        self.rawRole = rawRole
        self.title = title
        self.frame = frame
        self.appName = appName
        self.bundleId = bundleId
        self.pid = pid
    }
}

public struct StoredOCRElement {
    public let ref: String
    public let text: String
    public let frame: CGRect
    public let confidence: Float
    public let appName: String
    public let bundleId: String
    public let pid: pid_t
    public let windowId: UInt32
    public let windowFrame: CGRect?

    public init(
        ref: String,
        text: String,
        frame: CGRect,
        confidence: Float,
        appName: String = "",
        bundleId: String = "",
        pid: pid_t = 0,
        windowId: UInt32 = 0,
        windowFrame: CGRect? = nil
    ) {
        self.ref = ref
        self.text = text
        self.frame = frame
        self.confidence = confidence
        self.appName = appName
        self.bundleId = bundleId
        self.pid = pid
        self.windowId = windowId
        self.windowFrame = windowFrame
    }
}

public struct CaptureCoordinateMap: Equatable {
    public let logicalFrame: CGRect
    public let imageWidth: Int
    public let imageHeight: Int
    public let hash: String
    public let appName: String
    public let bundleId: String
    public let pid: pid_t
    public let windowId: UInt32

    public init(
        logicalFrame: CGRect,
        imageWidth: Int,
        imageHeight: Int,
        hash: String,
        appName: String = "",
        bundleId: String = "",
        pid: pid_t = 0,
        windowId: UInt32 = 0
    ) {
        self.logicalFrame = logicalFrame
        self.imageWidth = imageWidth
        self.imageHeight = imageHeight
        self.hash = hash
        self.appName = appName
        self.bundleId = bundleId
        self.pid = pid
        self.windowId = windowId
    }
}

public struct ResolvedImageTarget: Equatable {
    public let point: CGPoint
    public let appName: String
    public let bundleId: String
    public let pid: pid_t
    public let windowId: UInt32
    public let windowFrame: CGRect?

    public init(
        point: CGPoint,
        appName: String,
        bundleId: String,
        pid: pid_t,
        windowId: UInt32,
        windowFrame: CGRect? = nil
    ) {
        self.point = point
        self.appName = appName
        self.bundleId = bundleId
        self.pid = pid
        self.windowId = windowId
        self.windowFrame = windowFrame
    }
}

public enum ResolvedTarget {
    case ax(StoredAXElement, point: CGPoint)
    case ocr(StoredOCRElement, point: CGPoint)
    case captured(ResolvedImageTarget)
    case point(CGPoint)
}

public final class ElementStore {
    public static let shared = ElementStore()

    private let lock = NSLock()
    private var axElements: [String: StoredAXElement] = [:]
    private var ocrElements: [String: StoredOCRElement] = [:]
    private var lastCaptureMap: CaptureCoordinateMap?

    public init() {}

    public func replaceAXElements(_ items: [StoredAXElement]) {
        lock.lock()
        defer { lock.unlock() }
        var map: [String: StoredAXElement] = [:]
        map.reserveCapacity(items.count)
        for item in items {
            map[item.ref] = item
        }
        axElements = map
    }

    public func getAXElement(_ ref: String) -> StoredAXElement? {
        lock.lock()
        defer { lock.unlock() }
        return axElements[Self.normalizeRef(ref)]
    }

    public func allAXElements() -> [StoredAXElement] {
        lock.lock()
        defer { lock.unlock() }
        return axElements.values.sorted { lhs, rhs in
            Self.refIndex(lhs.ref) < Self.refIndex(rhs.ref)
        }
    }

    public func replaceOCRElements(_ items: [StoredOCRElement]) {
        lock.lock()
        defer { lock.unlock() }
        var map: [String: StoredOCRElement] = [:]
        map.reserveCapacity(items.count)
        for item in items {
            map[item.ref] = item
        }
        ocrElements = map
    }

    public func getOCRElement(_ ref: String) -> StoredOCRElement? {
        lock.lock()
        defer { lock.unlock() }
        return ocrElements[Self.normalizeRef(ref)]
    }

    public func setLastCapture(_ capture: CaptureCoordinateMap) {
        lock.lock()
        defer { lock.unlock() }
        lastCaptureMap = capture
    }

    public func getLastCapture() -> CaptureCoordinateMap? {
        lock.lock()
        defer { lock.unlock() }
        return lastCaptureMap
    }

    public func resolveImagePoint(imageX: Double, imageY: Double) -> CGPoint? {
        guard let capture = getLastCapture() else {
            return nil
        }
        return Self.imagePointToLogicalPoint(imageX: imageX, imageY: imageY, capture: capture)
    }

    public func resolveImageTarget(imageX: Double, imageY: Double) -> ResolvedImageTarget? {
        guard let capture = getLastCapture() else {
            return nil
        }
        let pt = Self.imagePointToLogicalPoint(imageX: imageX, imageY: imageY, capture: capture)
        return ResolvedImageTarget(
            point: pt,
            appName: capture.appName,
            bundleId: capture.bundleId,
            pid: capture.pid,
            windowId: capture.windowId,
            windowFrame: capture.logicalFrame
        )
    }

    public func reset() {
        lock.lock()
        defer { lock.unlock() }
        axElements.removeAll()
        ocrElements.removeAll()
        lastCaptureMap = nil
    }

    public static func normalizeRef(_ ref: String) -> String {
        let trimmed = ref.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasPrefix("@") ? trimmed : "@\(trimmed)"
    }

    private static func refIndex(_ ref: String) -> Int {
        let digits = ref.drop(while: { !$0.isNumber })
        return Int(digits) ?? Int.max
    }

    /// Converts a Vision normalized bounding box (bottom-left origin, [0, 1])
    /// into macOS global logical coordinates (top-left origin).
    public static func visionBoxToLogicalRect(
        normalizedBox: CGRect,
        captureLogicalFrame: CGRect
    ) -> CGRect {
        let x = captureLogicalFrame.minX + normalizedBox.minX * captureLogicalFrame.width
        let y = captureLogicalFrame.minY + (1.0 - normalizedBox.minY - normalizedBox.height) * captureLogicalFrame.height
        let width = normalizedBox.width * captureLogicalFrame.width
        let height = normalizedBox.height * captureLogicalFrame.height
        return CGRect(x: x, y: y, width: width, height: height)
    }

    /// Converts pixel coordinates on the most recent compressed screenshot
    /// back into macOS global logical coordinates.
    public static func imagePointToLogicalPoint(
        imageX: Double,
        imageY: Double,
        capture: CaptureCoordinateMap
    ) -> CGPoint {
        let safeW = max(1.0, Double(capture.imageWidth))
        let safeH = max(1.0, Double(capture.imageHeight))
        let ratioX = imageX / safeW
        let ratioY = imageY / safeH
        return CGPoint(
            x: capture.logicalFrame.minX + ratioX * capture.logicalFrame.width,
            y: capture.logicalFrame.minY + ratioY * capture.logicalFrame.height
        )
    }
}
