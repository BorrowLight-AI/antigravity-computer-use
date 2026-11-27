import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

public struct WindowInfo {
    public let windowId: UInt32
    public let pid: pid_t
    public let appName: String
    public let bundleId: String
    public let title: String
    public let frame: CGRect
    public let isOnScreen: Bool

    public init(
        windowId: UInt32,
        pid: pid_t,
        appName: String,
        bundleId: String,
        title: String,
        frame: CGRect,
        isOnScreen: Bool
    ) {
        self.windowId = windowId
        self.pid = pid
        self.appName = appName
        self.bundleId = bundleId
        self.title = title
        self.frame = frame
        self.isOnScreen = isOnScreen
    }
}

public struct AppIdentity {
    public let pid: pid_t
    public let name: String
    public let bundleId: String
    public let runningApp: NSRunningApplication?

    public init(pid: pid_t, name: String, bundleId: String, runningApp: NSRunningApplication?) {
        self.pid = pid
        self.name = name
        self.bundleId = bundleId
        self.runningApp = runningApp
    }
}

public enum WindowEngine {
    public struct ExactAppCandidate: Equatable {
        public let pid: pid_t
        public let bundleId: String
        public let localizedName: String
        public let bundleBasename: String
        public let isRegular: Bool
        public let hasVisibleWindow: Bool

        public init(
            pid: pid_t,
            bundleId: String,
            localizedName: String,
            bundleBasename: String,
            isRegular: Bool,
            hasVisibleWindow: Bool
        ) {
            self.pid = pid
            self.bundleId = bundleId
            self.localizedName = localizedName
            self.bundleBasename = bundleBasename
            self.isRegular = isRegular
            self.hasVisibleWindow = hasVisibleWindow
        }
    }

    public struct AXWindowCandidate: Equatable {
        public let index: Int
        public let title: String
        public let frame: CGRect?

        public init(index: Int, title: String, frame: CGRect?) {
            self.index = index
            self.title = title
            self.frame = frame
        }
    }

    public enum InputMode: String, Equatable {
        case auto
        case background
        case foreground
    }

    public static func resolvedInputMode(envValue: String?) -> InputMode {
        let norm = (envValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch norm {
        case "background", "strict":
            return .background
        case "foreground":
            return .foreground
        default:
            return .auto
        }
    }

    // A host setting: defaults to tiered auto (background AX first, graceful micro-switch + restore fallback).
    public static var inputMode: InputMode {
        resolvedInputMode(envValue: ProcessInfo.processInfo.environment["AG_CU_INPUT_MODE"])
    }

    static var desktopInputEnabled: Bool {
        inputMode != .background
    }

    public static func framesApproximatelyEqual(_ a: CGRect, _ b: CGRect, tolerance: CGFloat = 4.0) -> Bool {
        abs(a.origin.x - b.origin.x) <= tolerance &&
        abs(a.origin.y - b.origin.y) <= tolerance &&
        abs(a.size.width - b.size.width) <= tolerance &&
        abs(a.size.height - b.size.height) <= tolerance
    }

    public static func resolveActiveAppPid(
        axPid: pid_t?,
        wsPid: pid_t?,
        cgTopPid: pid_t?,
        targetPid: pid_t
    ) -> pid_t? {
        if let axPid, axPid > 0 {
            if wsPid == targetPid {
                return targetPid
            }
            return axPid
        }
        if let wsPid, wsPid > 0 {
            if wsPid == targetPid || cgTopPid == targetPid {
                return targetPid
            }
            return wsPid
        }
        if let cgTopPid, cgTopPid > 0 {
            return cgTopPid
        }
        return nil
    }

    public static func selectExactAppCandidate(query: String, candidates: [ExactAppCandidate]) -> ExactAppCandidate? {
        let name = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }

        func matches(_ c: ExactAppCandidate) -> Bool {
            c.bundleId.caseInsensitiveCompare(name) == .orderedSame ||
            c.localizedName.caseInsensitiveCompare(name) == .orderedSame ||
            (!c.bundleBasename.isEmpty && c.bundleBasename.caseInsensitiveCompare(name) == .orderedSame)
        }

        let regularMatches = candidates.filter { $0.isRegular && matches($0) }
        if regularMatches.count == 1 {
            return regularMatches[0]
        }
        if regularMatches.count > 1 {
            let withWin = regularMatches.filter(\.hasVisibleWindow)
            return withWin.count == 1 ? withWin[0] : nil
        }

        let allMatches = candidates.filter(matches)
        return allMatches.count == 1 ? allMatches[0] : nil
    }

    public static func selectAXWindowIndex(
        candidates: [AXWindowCandidate],
        targetFrame: CGRect,
        targetTitle: String,
        exactFrame: Bool
    ) -> Int? {
        if exactFrame {
            let frameMatches = candidates.filter {
                guard let f = $0.frame else { return false }
                return framesApproximatelyEqual(f, targetFrame, tolerance: 4.0)
            }
            if frameMatches.count == 1 {
                return frameMatches[0].index
            }
            if frameMatches.count > 1, !targetTitle.isEmpty {
                let titled = frameMatches.filter { $0.title == targetTitle }
                return titled.count == 1 ? titled[0].index : nil
            }
            return nil
        }

        let frameMatches = candidates.filter {
            guard let f = $0.frame else { return false }
            return framesApproximatelyEqual(f, targetFrame, tolerance: 6.0)
        }
        if !frameMatches.isEmpty {
            if !targetTitle.isEmpty, let titled = frameMatches.first(where: { $0.title == targetTitle }) {
                return titled.index
            }
            return frameMatches[0].index
        }

        func frameDelta(_ a: CGRect, _ b: CGRect) -> CGFloat {
            abs(a.origin.x - b.origin.x) +
            abs(a.origin.y - b.origin.y) +
            abs(a.size.width - b.size.width) +
            abs(a.size.height - b.size.height)
        }

        if !targetTitle.isEmpty {
            let titleMatches = candidates.filter { $0.title == targetTitle }
            if titleMatches.count == 1 {
                return titleMatches[0].index
            }
            if titleMatches.count > 1 {
                return titleMatches.min { lhs, rhs in
                    let lDelta = lhs.frame.map { frameDelta($0, targetFrame) } ?? CGFloat.greatestFiniteMagnitude
                    let rDelta = rhs.frame.map { frameDelta($0, targetFrame) } ?? CGFloat.greatestFiniteMagnitude
                    return lDelta < rDelta
                }?.index
            }
        }

        var bestIndex: Int?
        var bestDelta: CGFloat = 20.0
        for candidate in candidates {
            guard let f = candidate.frame else { continue }
            let d = frameDelta(f, targetFrame)
            if d < bestDelta {
                bestDelta = d
                bestIndex = candidate.index
            }
        }
        return bestIndex
    }

    private static func isProcessAlive(_ pid: pid_t) -> Bool {
        guard pid > 0 else { return false }
        if kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }

    private static func pumpRunLoopBriefly() {
        RunLoop.current.run(mode: .default, before: Date())
    }

    static func requireBackgroundApp(_ app: NSRunningApplication) throws {
        guard isProcessAlive(app.processIdentifier) else {
            throw EngineError.notFound("Background target has exited.")
        }
        pumpRunLoopBriefly()

        var axPid: pid_t?
        var focused: CFTypeRef?
        var rawPid: pid_t = 0
        if AXUIElementCopyAttributeValue(AXUIElementCreateSystemWide(), kAXFocusedApplicationAttribute as CFString, &focused) == .success,
           let focused, CFGetTypeID(focused) == AXUIElementGetTypeID(),
           AXUIElementGetPid(focused as! AXUIElement, &rawPid) == .success, rawPid > 0 {
            axPid = rawPid
        }

        let wsPid = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let cgTopPid = visibleWindows().first?.pid

        guard let activePid = resolveActiveAppPid(
            axPid: axPid,
            wsPid: wsPid,
            cgTopPid: cgTopPid,
            targetPid: app.processIdentifier
        ) else {
            throw EngineError.executionFailed("Stopped: cannot identify the app receiving your keyboard input.")
        }
        guard activePid != app.processIdentifier else {
            throw EngineError.executionFailed("Stopped: the target is the app you are currently using. Switch to another app or enable AG_CU_INPUT_MODE=foreground.")
        }
    }

    static func exactApp(_ query: String) throws -> NSRunningApplication {
        pumpRunLoopBriefly()
        let visiblePids = Set(visibleWindows().map(\.pid))
        let running = NSWorkspace.shared.runningApplications.filter { isProcessAlive($0.processIdentifier) }
        var byPid: [pid_t: NSRunningApplication] = [:]
        byPid.reserveCapacity(running.count)
        let candidates: [ExactAppCandidate] = running.map { app in
            byPid[app.processIdentifier] = app
            let basename = app.bundleURL?.deletingPathExtension().lastPathComponent ?? ""
            return ExactAppCandidate(
                pid: app.processIdentifier,
                bundleId: app.bundleIdentifier ?? "",
                localizedName: app.localizedName ?? "",
                bundleBasename: basename,
                isRegular: app.activationPolicy == .regular,
                hasVisibleWindow: visiblePids.contains(app.processIdentifier)
            )
        }
        guard let selected = selectExactAppCandidate(query: query, candidates: candidates),
              let app = byPid[selected.pid] else {
            throw EngineError.notFound("Expected one running app matching '\(query)'. Use its exact name or bundle ID.")
        }
        return app
    }

    public static func hasAccessibilityPermission() -> Bool {
        AXIsProcessTrusted()
    }

    public static func hasScreenRecordingPermission() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    public static func mainDisplayBounds() -> CGRect {
        CGDisplayBounds(CGMainDisplayID())
    }

    public static func allDisplaysSummary() -> [(id: CGDirectDisplayID, bounds: CGRect, scale: Double)] {
        var displayCount: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &displayCount)
        guard displayCount > 0 else {
            let mainId = CGMainDisplayID()
            return [(mainId, CGDisplayBounds(mainId), 1.0)]
        }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(displayCount))
        CGGetActiveDisplayList(displayCount, &ids, &displayCount)
        return ids.prefix(Int(displayCount)).map { id in
            let bounds = CGDisplayBounds(id)
            var scale = 1.0
            if let mode = CGDisplayCopyDisplayMode(id), bounds.width > 0 {
                scale = Double(mode.pixelWidth) / bounds.width
            }
            return (id, bounds, scale)
        }
    }

    /// Reads the live frontmost application without relying on stale NSWorkspace caching in headless CLI processes.
    public static func frontmostApp() -> AppIdentity? {
        if hasAccessibilityPermission() {
            let systemWide = AXUIElementCreateSystemWide()
            var focusedRef: CFTypeRef?
            let err = AXUIElementCopyAttributeValue(systemWide, kAXFocusedApplicationAttribute as CFString, &focusedRef)
            if err == .success, let focusedRef, CFGetTypeID(focusedRef) == AXUIElementGetTypeID() {
                let axApp = focusedRef as! AXUIElement
                var pid: pid_t = 0
                if AXUIElementGetPid(axApp, &pid) == .success, pid > 0 {
                    let running = NSRunningApplication(processIdentifier: pid)
                    return AppIdentity(
                        pid: pid,
                        name: running?.localizedName ?? "pid:\(pid)",
                        bundleId: running?.bundleIdentifier ?? "",
                        runningApp: running
                    )
                }
            }
        }

        if let firstWin = visibleWindows().first {
            let running = NSRunningApplication(processIdentifier: firstWin.pid)
            return AppIdentity(
                pid: firstWin.pid,
                name: firstWin.appName,
                bundleId: running?.bundleIdentifier ?? firstWin.bundleId,
                runningApp: running
            )
        }

        if let front = NSWorkspace.shared.frontmostApplication {
            return AppIdentity(
                pid: front.processIdentifier,
                name: front.localizedName ?? "unknown",
                bundleId: front.bundleIdentifier ?? "",
                runningApp: front
            )
        }
        return nil
    }

    public static func visibleWindows() -> [WindowInfo] {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let rawList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return []
        }

        var appCache: [pid_t: NSRunningApplication] = [:]
        var result: [WindowInfo] = []

        for entry in rawList {
            let layer = (entry[kCGWindowLayer as String] as? Int) ?? -1
            guard layer == 0 else { continue }

            guard let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: boundsDict),
                  rect.width >= 50, rect.height >= 50 else {
                continue
            }

            let windowId = (entry[kCGWindowNumber as String] as? UInt32) ?? UInt32((entry[kCGWindowNumber as String] as? Int) ?? 0)
            let pid = pid_t((entry[kCGWindowOwnerPID as String] as? Int) ?? 0)
            guard windowId > 0, pid > 0 else { continue }

            let running: NSRunningApplication?
            if let cached = appCache[pid] {
                running = cached
            } else {
                running = NSRunningApplication(processIdentifier: pid)
                if let running { appCache[pid] = running }
            }

            let ownerName = (entry[kCGWindowOwnerName as String] as? String) ?? running?.localizedName ?? "pid:\(pid)"
            let title = (entry[kCGWindowName as String] as? String) ?? ""
            let bundleId = running?.bundleIdentifier ?? ""
            let isOnScreen = (entry[kCGWindowIsOnscreen as String] as? Bool) ?? true

            result.append(WindowInfo(
                windowId: windowId,
                pid: pid,
                appName: ownerName,
                bundleId: bundleId,
                title: title,
                frame: rect,
                isOnScreen: isOnScreen
            ))
        }

        return result
    }

    public static func windowsForPid(_ pid: pid_t, includeOffscreen: Bool = true) -> [WindowInfo] {
        let options: CGWindowListOption = includeOffscreen ? [.excludeDesktopElements] : [.optionOnScreenOnly, .excludeDesktopElements]
        guard let rawList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return []
        }

        let running = NSRunningApplication(processIdentifier: pid)
        var result: [WindowInfo] = []

        for entry in rawList {
            let entryPid = pid_t((entry[kCGWindowOwnerPID as String] as? Int) ?? 0)
            guard entryPid == pid else { continue }
            let layer = (entry[kCGWindowLayer as String] as? Int) ?? -1
            guard layer == 0 else { continue }

            guard let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: boundsDict),
                  rect.width >= 50, rect.height >= 50 else {
                continue
            }

            let windowId = (entry[kCGWindowNumber as String] as? UInt32) ?? UInt32((entry[kCGWindowNumber as String] as? Int) ?? 0)
            guard windowId > 0 else { continue }

            let ownerName = (entry[kCGWindowOwnerName as String] as? String) ?? running?.localizedName ?? "pid:\(pid)"
            let title = (entry[kCGWindowName as String] as? String) ?? ""
            let bundleId = running?.bundleIdentifier ?? ""
            let isOnScreen = (entry[kCGWindowIsOnscreen as String] as? Bool) ?? true

            result.append(WindowInfo(
                windowId: windowId,
                pid: pid,
                appName: ownerName,
                bundleId: bundleId,
                title: title,
                frame: rect,
                isOnScreen: isOnScreen
            ))
        }

        return result
    }

    public static func selectFuzzyAppCandidate(query: String, candidates: [ExactAppCandidate]) -> ExactAppCandidate? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased()

        func exactMatch(_ c: ExactAppCandidate) -> Bool {
            c.bundleId.lowercased() == lower ||
            c.localizedName.lowercased() == lower ||
            (!c.bundleBasename.isEmpty && c.bundleBasename.lowercased() == lower)
        }

        func fuzzyMatch(_ c: ExactAppCandidate) -> Bool {
            c.localizedName.lowercased().contains(lower) ||
            c.bundleId.lowercased().contains(lower) ||
            (!c.bundleBasename.isEmpty && c.bundleBasename.lowercased().contains(lower))
        }

        func pickBest(from list: [ExactAppCandidate]) -> ExactAppCandidate? {
            list.first(where: { $0.isRegular && $0.hasVisibleWindow }) ??
            list.first(where: { $0.isRegular }) ??
            list.first
        }

        let exacts = candidates.filter(exactMatch)
        if let best = pickBest(from: exacts) {
            return best
        }

        let fuzzies = candidates.filter(fuzzyMatch)
        return pickBest(from: fuzzies)
    }

    public static func resolveApp(namedOrBundleId query: String?) -> AppIdentity? {
        guard let query = query?.trimmingCharacters(in: .whitespacesAndNewlines), !query.isEmpty else {
            return frontmostApp()
        }

        pumpRunLoopBriefly()
        let visiblePids = Set(visibleWindows().map(\.pid))
        let running = NSWorkspace.shared.runningApplications.filter {
            isProcessAlive($0.processIdentifier) && ($0.activationPolicy != .prohibited || $0.bundleIdentifier != nil)
        }
        var byPid: [pid_t: NSRunningApplication] = [:]
        byPid.reserveCapacity(running.count)
        let candidates: [ExactAppCandidate] = running.map { app in
            byPid[app.processIdentifier] = app
            let basename = app.bundleURL?.deletingPathExtension().lastPathComponent ?? ""
            return ExactAppCandidate(
                pid: app.processIdentifier,
                bundleId: app.bundleIdentifier ?? "",
                localizedName: app.localizedName ?? "",
                bundleBasename: basename,
                isRegular: app.activationPolicy == .regular,
                hasVisibleWindow: visiblePids.contains(app.processIdentifier)
            )
        }

        guard let matched = selectFuzzyAppCandidate(query: query, candidates: candidates),
              let app = byPid[matched.pid] else {
            return nil
        }
        return AppIdentity(
            pid: app.processIdentifier,
            name: app.localizedName ?? query,
            bundleId: app.bundleIdentifier ?? "",
            runningApp: app
        )
    }

    public static func resolveTargetWindow(appQuery: String?, windowId: UInt32?) -> WindowInfo? {
        let windows = visibleWindows()
        if let windowId {
            if let exact = windows.first(where: { $0.windowId == windowId }) {
                return exact
            }
        }
        if let appQuery, !appQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if let app = resolveApp(namedOrBundleId: appQuery) {
                if let win = windows.first(where: { $0.pid == app.pid }) {
                    return win
                }
            }
            let lower = appQuery.lowercased()
            if let win = windows.first(where: {
                $0.appName.lowercased().contains(lower) ||
                $0.bundleId.lowercased().contains(lower) ||
                $0.title.lowercased().contains(lower)
            }) {
                return win
            }
            return nil
        }
        if let front = frontmostApp(), let win = windows.first(where: { $0.pid == front.pid }) {
            return win
        }
        return windows.first
    }

    public static func activateRunningApp(_ running: NSRunningApplication) {
        running.unhide()
        if #available(macOS 14.0, *) {
            _ = running.activate(options: [])
        } else {
            _ = running.activate(options: [.activateIgnoringOtherApps])
        }
    }

    public static func focusApp(namedOrBundleId query: String) -> Result<AppIdentity, EngineError> {
        guard let app = resolveApp(namedOrBundleId: query) else {
            return .failure(.notFound("Running application '\(query)' not found."))
        }
        if let running = app.runningApp {
            activateRunningApp(running)
        }
        return .success(app)
    }

    public static func launchApp(
        namedOrBundleId query: String,
        background: Bool = true,
        waitWindowMs: Int = 2000
    ) -> Result<String, EngineError> {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .failure(.invalidArguments("launch_app requires 'app'."))
        }

        let previousFront = frontmostApp()

        // If already running with a visible window, return immediately
        if let running = resolveApp(namedOrBundleId: trimmed) {
            if let existingWin = visibleWindows().first(where: { $0.pid == running.pid }) {
                if !background, let r = running.runningApp {
                    activateRunningApp(r)
                }
                return .success("launch_app \"\(running.name)\" already visible (window_id=\(existingWin.windowId))")
            }
        }

        guard let appURL = resolveApplicationURL(for: trimmed) else {
            return .failure(.notFound("Application '\(trimmed)' not found in Applications or running processes."))
        }

        let config = NSWorkspace.OpenConfiguration()
        config.activates = !background
        config.hides = false

        let semaphore = DispatchSemaphore(value: 0)
        var openError: Error?
        var launchedApp: NSRunningApplication?

        NSWorkspace.shared.openApplication(at: appURL, configuration: config) { app, error in
            launchedApp = app
            openError = error
            semaphore.signal()
        }
        _ = semaphore.wait(timeout: .now() + .seconds(5))

        if let openError {
            return .failure(.executionFailed("Failed to launch '\(trimmed)': \(openError.localizedDescription)"))
        }

        let targetPid = launchedApp?.processIdentifier ?? resolveApp(namedOrBundleId: trimmed)?.pid
        let deadline = CFAbsoluteTimeGetCurrent() + Double(max(200, min(5000, waitWindowMs))) / 1000.0
        var readyWindow: WindowInfo?
        while CFAbsoluteTimeGetCurrent() < deadline {
            if let pid = targetPid, let win = visibleWindows().first(where: { $0.pid == pid }) {
                readyWindow = win
                break
            }
            if let win = resolveTargetWindow(appQuery: trimmed, windowId: nil) {
                readyWindow = win
                break
            }
            usleep(50_000)
        }

        // If app forced itself frontmost during reopen while background=true, restore previous focus
        if background, let prev = previousFront, let prevRunning = prev.runningApp,
           let nowFront = frontmostApp(), nowFront.pid != prev.pid {
            activateRunningApp(prevRunning)
        }

        let appLabel = launchedApp?.localizedName ?? readyWindow?.appName ?? trimmed
        if let readyWindow {
            return .success("launch_app \"\(appLabel)\" ready (window_id=\(readyWindow.windowId), background=\(background))")
        }
        return .success("launch_app \"\(appLabel)\" started (window pending)")
    }

    private static func resolveApplicationURL(for query: String) -> URL? {
        if let running = resolveApp(namedOrBundleId: query), let url = running.runningApp?.bundleURL {
            return url
        }
        if let byBundle = NSWorkspace.shared.urlForApplication(withBundleIdentifier: query) {
            return byBundle
        }
        let fm = FileManager.default
        let clean = query.hasSuffix(".app") ? String(query.dropLast(4)) : query
        let searchRoots = [
            "/Applications",
            "/System/Applications",
            "/System/Applications/Utilities",
            (NSHomeDirectory() as NSString).appendingPathComponent("Applications"),
        ]
        for root in searchRoots {
            let direct = (root as NSString).appendingPathComponent("\(clean).app")
            if fm.fileExists(atPath: direct) {
                return URL(fileURLWithPath: direct)
            }
        }
        let lower = clean.lowercased()
        for root in searchRoots {
            if let entries = try? fm.contentsOfDirectory(atPath: root) {
                if let match = entries.first(where: {
                    $0.lowercased().hasSuffix(".app") &&
                    $0.dropLast(4).lowercased().contains(lower)
                }) {
                    return URL(fileURLWithPath: (root as NSString).appendingPathComponent(match))
                }
            }
        }
        return nil
    }

    public static func performWindowAction(
        action: String,
        appQuery: String?,
        windowId: UInt32?,
        x: Double?,
        y: Double?,
        width: Double?,
        height: Double?,
        confirmed: Bool
    ) -> Result<String, EngineError> {
        if !desktopInputEnabled {
            guard action.lowercased() != "focus" else {
                return .failure(.executionFailed("Stopped: focusing a window would interrupt your desktop."))
            }
            guard appQuery != nil || windowId != nil else {
                return .failure(.invalidArguments("Specify the background app or window_id."))
            }
        }
        guard hasAccessibilityPermission() else {
            return .failure(.permissionDenied("Accessibility permission is required. Enable it in System Settings > Privacy & Security > Accessibility for the host app."))
        }

        let targetWindow = resolveTargetWindow(appQuery: appQuery, windowId: windowId)
        let targetApp: AppIdentity? = if let targetWindow {
            AppIdentity(
                pid: targetWindow.pid,
                name: targetWindow.appName,
                bundleId: targetWindow.bundleId,
                runningApp: NSRunningApplication(processIdentifier: targetWindow.pid)
            )
        } else {
            resolveApp(namedOrBundleId: appQuery)
        }

        guard let app = targetApp else {
            return .failure(.notFound("Target window/application not found."))
        }

        if !desktopInputEnabled {
            do {
                if let appQuery {
                    let resolved = try exactApp(appQuery)
                    if let targetWindow, targetWindow.pid != resolved.processIdentifier {
                        return .failure(.invalidArguments("App and window identify different targets."))
                    }
                    guard targetWindow != nil else {
                        return .failure(.notFound("Background window is unavailable."))
                    }
                    try requireBackgroundApp(resolved)
                } else {
                    guard targetWindow != nil, let running = app.runningApp else {
                        return .failure(.notFound("Background window is unavailable."))
                    }
                    try requireBackgroundApp(running)
                }
            } catch let err as EngineError {
                return .failure(err)
            } catch {
                return .failure(.executionFailed(error.localizedDescription))
            }
            guard let targetWindow, windowId == nil || windowId == targetWindow.windowId else {
                return .failure(.notFound("Background window is unavailable."))
            }
        }

        let lowerAction = action.lowercased()
        let safety = SafetyGuard.checkAction(
            actionType: lowerAction == "close" ? "close" : "window_\(lowerAction)",
            targetBundleId: app.bundleId,
            confirmed: confirmed
        )
        if !safety.allowed {
            return .failure(.safetyBlocked(safety.reason ?? "Blocked by safety guard."))
        }

        if lowerAction == "focus" {
            if let running = app.runningApp {
                activateRunningApp(running)
            }
            if let axWin = findAXWindow(pid: app.pid, matching: targetWindow) {
                AXUIElementSetAttributeValue(axWin, kAXMainAttribute as CFString, kCFBooleanTrue)
                AXUIElementPerformAction(axWin, kAXRaiseAction as CFString)
            }
            return .success("Focused \(app.name)\(targetWindow.map { " (\($0.title.isEmpty ? "window #\($0.windowId)" : $0.title))" } ?? "")")
        }

        guard let axWin = findAXWindow(pid: app.pid, matching: targetWindow, exactFrame: !desktopInputEnabled) else {
            return .failure(.notFound("No accessible window found for \(app.name)."))
        }

        switch lowerAction {
        case "move_resize":
            if let x, let y {
                var pt = CGPoint(x: x, y: y)
                if let posVal = AXValueCreate(.cgPoint, &pt) {
                    AXUIElementSetAttributeValue(axWin, kAXPositionAttribute as CFString, posVal)
                }
            }
            if let width, let height {
                var sz = CGSize(width: max(50, width), height: max(50, height))
                if let sizeVal = AXValueCreate(.cgSize, &sz) {
                    AXUIElementSetAttributeValue(axWin, kAXSizeAttribute as CFString, sizeVal)
                }
            }
            return .success("Updated window geometry for \(app.name).")

        case "minimize":
            let err = AXUIElementSetAttributeValue(axWin, kAXMinimizedAttribute as CFString, kCFBooleanTrue)
            if err != .success {
                return .failure(.executionFailed("Failed to minimize window (AXError \(err.rawValue))."))
            }
            return .success("Minimized window of \(app.name).")

        case "close":
            var closeRef: CFTypeRef?
            let err = AXUIElementCopyAttributeValue(axWin, kAXCloseButtonAttribute as CFString, &closeRef)
            if err == .success, let closeRef, CFGetTypeID(closeRef) == AXUIElementGetTypeID() {
                let closeBtn = closeRef as! AXUIElement
                let pressErr = AXUIElementPerformAction(closeBtn, kAXPressAction as CFString)
                if pressErr == .success {
                    return .success("Closed window of \(app.name).")
                }
                return .failure(.executionFailed("Failed to press close button (AXError \(pressErr.rawValue))."))
            }
            return .failure(.executionFailed("Window of \(app.name) has no accessible close button."))

        default:
            return .failure(.invalidArguments("Unsupported window action '\(action)'. Use focus, move_resize, minimize, or close."))
        }
    }

    public static func findAXWindow(pid: pid_t, matching targetWindow: WindowInfo?, exactFrame: Bool = false) -> AXUIElement? {
        let axApp = AXUIElementCreateApplication(pid)
        var windowsRef: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &windowsRef)
        let windows = (err == .success ? (windowsRef as? [AXUIElement]) : nil) ?? []

        if let targetWindow {
            let candidates = windows.enumerated().map { idx, win in
                AXWindowCandidate(
                    index: idx,
                    title: axString(win, kAXTitleAttribute as CFString) ?? "",
                    frame: axFrame(win)
                )
            }
            if let chosenIdx = selectAXWindowIndex(
                candidates: candidates,
                targetFrame: targetWindow.frame,
                targetTitle: targetWindow.title,
                exactFrame: exactFrame
            ) {
                return windows[chosenIdx]
            }
            if exactFrame {
                return nil
            }
        } else if exactFrame {
            return nil
        }

        var focusedRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, &focusedRef) == .success,
           let focusedRef, CFGetTypeID(focusedRef) == AXUIElementGetTypeID() {
            return (focusedRef as! AXUIElement)
        }
        return windows.first
    }

    public static func axString(_ element: AXUIElement, _ attribute: CFString) -> String? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attribute, &value)
        guard err == .success, let value else { return nil }
        if let str = value as? String {
            return str
        }
        if let attrStr = value as? NSAttributedString {
            return attrStr.string
        }
        if let num = value as? NSNumber {
            return num.stringValue
        }
        return nil
    }

    public static func axBool(_ element: AXUIElement, _ attribute: CFString) -> Bool? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attribute, &value)
        guard err == .success, let value else { return nil }
        if let boolVal = value as? Bool {
            return boolVal
        }
        if let num = value as? NSNumber {
            return num.boolValue
        }
        return nil
    }

    public static func axFrame(_ element: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posRef, let sizeRef,
              CFGetTypeID(posRef) == AXValueGetTypeID(),
              CFGetTypeID(sizeRef) == AXValueGetTypeID() else {
            return nil
        }
        var point = CGPoint.zero
        var size = CGSize.zero
        let okPos = AXValueGetValue(posRef as! AXValue, .cgPoint, &point)
        let okSize = AXValueGetValue(sizeRef as! AXValue, .cgSize, &size)
        guard okPos && okSize else { return nil }
        return CGRect(origin: point, size: size)
    }
}

public enum EngineError: Error, LocalizedError {
    case permissionDenied(String)
    case notFound(String)
    case invalidArguments(String)
    case safetyBlocked(String)
    case executionFailed(String)

    public var errorDescription: String? {
        switch self {
        case .permissionDenied(let msg),
             .notFound(let msg),
             .invalidArguments(let msg),
             .safetyBlocked(let msg),
             .executionFailed(let msg):
            return msg
        }
    }
}
