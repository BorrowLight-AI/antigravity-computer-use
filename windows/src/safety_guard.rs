#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SafetyCheckResult {
    pub allowed: bool,
    pub reason: Option<String>,
}

impl SafetyCheckResult {
    pub fn allow() -> Self {
        Self {
            allowed: true,
            reason: None,
        }
    }

    pub fn block(reason: impl Into<String>) -> Self {
        Self {
            allowed: false,
            reason: Some(reason.into()),
        }
    }
}

pub const SENSITIVE_APP_PREFIXES: &[&str] = &[
    // macOS identifiers (kept for cross-platform safety contract parity)
    "com.apple.securityagent",
    "com.apple.keychainaccess",
    "com.1password.",
    "com.agilebits.onepassword",
    "com.bitwarden.",
    // Windows executables / AUMIDs / process names
    "1password",
    "bitwarden",
    "keepass",
    "keepassxc",
    "credentialuibroker",
    "consent.exe",
    "consent",
    "logonui.exe",
    "logonui",
    "lockapp.exe",
    "lockapp",
    "dashlane",
    "lastpass",
];

pub const DANGEROUS_HOTKEYS: &[&str] = &[
    "cmd+q",
    "cmd+alt+esc",
    "cmd+shift+delete",
    "cmd+shift+backspace",
    "alt+f4",
    "ctrl+alt+delete",
    "ctrl+alt+del",
    "win+l",
    "shift+delete",
    "shift+del",
];

pub fn is_sensitive_app(app_id: Option<&str>) -> bool {
    let Some(app_id) = app_id else {
        return false;
    };
    let trimmed = app_id.trim();
    if trimmed.is_empty() {
        return false;
    }
    let lower = trimmed.to_ascii_lowercase();
    let stem = lower.strip_suffix(".exe").unwrap_or(&lower);
    SENSITIVE_APP_PREFIXES.iter().any(|prefix| {
        if prefix.ends_with('.') {
            lower.starts_with(prefix)
        } else {
            lower == *prefix || lower.starts_with(prefix) || stem == *prefix
        }
    })
}

pub fn normalize_hotkey(key: &str) -> String {
    let parts: Vec<String> = key
        .to_ascii_lowercase()
        .split('+')
        .map(|p| p.trim().to_string())
        .filter(|p| !p.is_empty())
        .collect();

    if parts.is_empty() {
        return String::new();
    }

    let mut mods: Vec<&'static str> = Vec::new();
    let mut main_key = String::new();

    for part in parts {
        match part.as_str() {
            "cmd" | "command" => {
                if !mods.contains(&"cmd") {
                    mods.push("cmd");
                }
            }
            "win" | "windows" | "super" | "meta" => {
                if !mods.contains(&"win") {
                    mods.push("win");
                }
            }
            "ctrl" | "control" => {
                if !mods.contains(&"ctrl") {
                    mods.push("ctrl");
                }
            }
            "opt" | "option" | "alt" => {
                if !mods.contains(&"alt") {
                    mods.push("alt");
                }
            }
            "shift" => {
                if !mods.contains(&"shift") {
                    mods.push("shift");
                }
            }
            _ => {
                main_key = part;
            }
        }
    }

    let order = ["cmd", "win", "ctrl", "alt", "shift"];
    let mut out: Vec<String> = order
        .iter()
        .filter(|m| mods.contains(m))
        .map(|m| (*m).to_string())
        .collect();
    if !main_key.is_empty() {
        out.push(main_key);
    }
    out.join("+")
}

pub fn check_action(
    action_type: &str,
    target_app_id: Option<&str>,
    target_raw_role: Option<&str>,
    is_password: bool,
    key: Option<&str>,
    confirmed: bool,
) -> SafetyCheckResult {
    if confirmed {
        return SafetyCheckResult::allow();
    }

    let lower_type = action_type.to_ascii_lowercase();
    let is_write = matches!(
        lower_type.as_str(),
        "click" | "double_click" | "right_click" | "type" | "key" | "drag" | "close"
    );

    if is_write && is_sensitive_app(target_app_id) {
        let app_label = target_app_id.unwrap_or("unknown");
        return SafetyCheckResult::block(format!(
            "Blocked write action '{lower_type}' against sensitive app '{app_label}'. Ask the user to take over or re-run with confirmed: true after explicit user approval."
        ));
    }

    if lower_type == "type"
        && (is_password || matches!(target_raw_role, Some("AXSecureTextField" | "UIA_Password")))
    {
        return SafetyCheckResult::block(
            "Blocked typing into password field (UIA_Password). Ask the user to enter credentials manually or confirm explicitly with confirmed: true.",
        );
    }

    if lower_type == "key" {
        if let Some(key) = key {
            let norm = normalize_hotkey(key);
            if DANGEROUS_HOTKEYS.contains(&norm.as_str()) {
                return SafetyCheckResult::block(format!(
                    "Blocked dangerous hotkey '{norm}'. Re-run with confirmed: true after explicit user approval."
                ));
            }
        }
    }

    SafetyCheckResult::allow()
}
