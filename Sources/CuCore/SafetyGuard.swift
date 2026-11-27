import Foundation

public struct SafetyCheckResult: Equatable {
    public let allowed: Bool
    public let reason: String?

    public init(allowed: Bool, reason: String? = nil) {
        self.allowed = allowed
        self.reason = reason
    }
}

public enum SafetyGuard {
    public static let sensitiveBundlePrefixes: [String] = [
        "com.apple.SecurityAgent",
        "com.apple.keychainaccess",
        "com.1password.",
        "com.agilebits.onepassword",
        "com.bitwarden.",
    ]

    public static let dangerousHotkeys: Set<String> = [
        "cmd+q",
        "cmd+opt+esc",
        "cmd+option+esc",
        "cmd+alt+esc",
        "cmd+shift+delete",
        "cmd+shift+backspace",
    ]

    public static func isSensitiveBundle(_ bundleId: String?) -> Bool {
        guard let bundleId, !bundleId.isEmpty else { return false }
        let lower = bundleId.lowercased()
        return sensitiveBundlePrefixes.contains { prefix in
            let p = prefix.lowercased()
            return p.hasSuffix(".") ? lower.hasPrefix(p) : (lower == p || lower.hasPrefix(p))
        }
    }

    public static func normalizeHotkey(_ key: String) -> String {
        let parts = key
            .lowercased()
            .split(separator: "+")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        guard !parts.isEmpty else { return "" }

        var mods: [String] = []
        var mainKey = ""
        for part in parts {
            switch part {
            case "cmd", "command", "meta", "super":
                if !mods.contains("cmd") { mods.append("cmd") }
            case "ctrl", "control":
                if !mods.contains("ctrl") { mods.append("ctrl") }
            case "opt", "option", "alt":
                if !mods.contains("opt") { mods.append("opt") }
            case "shift":
                if !mods.contains("shift") { mods.append("shift") }
            default:
                mainKey = part
            }
        }

        let order = ["cmd", "ctrl", "opt", "shift"]
        let sortedMods = order.filter { mods.contains($0) }
        return (sortedMods + (mainKey.isEmpty ? [] : [mainKey])).joined(separator: "+")
    }

    public static func checkAction(
        actionType: String,
        targetBundleId: String?,
        targetRawRole: String? = nil,
        key: String? = nil,
        confirmed: Bool
    ) -> SafetyCheckResult {
        if confirmed {
            return SafetyCheckResult(allowed: true)
        }

        let lowerType = actionType.lowercased()
        let writeActions: Set<String> = [
            "click", "double_click", "right_click", "type", "key", "drag", "close"
        ]

        if writeActions.contains(lowerType), isSensitiveBundle(targetBundleId) {
            return SafetyCheckResult(
                allowed: false,
                reason: "Blocked write action '\(lowerType)' against sensitive app '\(targetBundleId ?? "unknown")'. Ask the user to take over or re-run with confirmed: true after explicit user approval."
            )
        }

        if lowerType == "type", let role = targetRawRole, role == "AXSecureTextField" {
            return SafetyCheckResult(
                allowed: false,
                reason: "Blocked typing into password field (AXSecureTextField). Ask the user to enter credentials manually or confirm explicitly with confirmed: true."
            )
        }

        if lowerType == "key", let key {
            let norm = normalizeHotkey(key)
            if dangerousHotkeys.contains(norm) {
                return SafetyCheckResult(
                    allowed: false,
                    reason: "Blocked dangerous hotkey '\(norm)'. Re-run with confirmed: true after explicit user approval."
                )
            }
        }

        return SafetyCheckResult(allowed: true)
    }
}
