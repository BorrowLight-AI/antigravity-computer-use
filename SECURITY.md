# Security Policy

## Reporting a vulnerability

Report security issues privately through the repository's GitHub Security Advisory page. Do not publish sensitive exploit details or credential-bypass findings in a public issue.

## Current security boundary

Antigravity Computer Use is a local-only native macOS MCP server (`ag-cu-mcp`) packaged as an Antigravity plugin. It contains no telemetry client, cloud relay, remote AI provider, account login, or stored credentials.

- **OS permission gating (macOS TCC)**: Screen reading, OCR, Accessibility inspection, and synthetic input only operate when the user explicitly grants **Accessibility** and **Screen & System Audio Recording** permissions to the Antigravity host app in macOS System Settings.
- **Built-in `SafetyGuard`**: Unless `confirmed: true` is explicitly passed after user approval, write actions (`click`, `double_click`, `right_click`, `type`, `key`, `drag`, `close`) are blocked against sensitive bundle IDs (`SecurityAgent`, `Keychain Access`, `1Password`, `Bitwarden`), password inputs (`AXSecureTextField`), and destructive hotkeys (`cmd+q`, `cmd+option+esc`, `cmd+shift+delete`).
- **Optional `PreToolUse` hook**: `hooks.json` ships a local shell audit gate (`hooks/safety-guard.sh`, disabled by default to preserve zero-fork latency) for users who want interactive host-level confirmation prompts.
- **Local clipboard hygiene**: When CJK or multiline text uses clipboard paste, the server backs up and restores prior string clipboard contents automatically.

## Out of scope

- Attacks requiring an already compromised macOS user session or maliciously modified local binaries.
- Actions where an operator or prompt explicitly supplies `confirmed: true` to override `SafetyGuard`.
