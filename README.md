# Antigravity Computer Use

> Ultra-fast, zero-dependency, low-traffic native desktop Computer Use MCP plugin for Antigravity (currently supports **macOS 13.0+**; **Windows** planned).

[中文说明](README.zh-CN.md) · [Documentation](docs/README.md) · [Getting Started](docs/getting-started.md) · [Tools Reference](docs/tools-reference.md)

Antigravity Computer Use gives AI agents direct, low-latency control over native desktop applications through a unified Model Context Protocol (MCP) interface with zero Node.js or Python runtime dependencies. Today it ships a single ~1.7 MB Universal2 (`arm64` + `x86_64`) native Swift binary for macOS, and shares the same 8 `cu_*` tool contracts ready for an upcoming Windows native backend.

By default (`AG_CU_INPUT_MODE=auto`), the agent tries silent background Accessibility / targeted-PID controls first (`AXPress`, `AXShowMenu`, `AXValue`, `AXFocused`, and safe single keys) and only falls back to a brief micro-switch with human-first anti-collision yielding, an atomic ~50ms `CGEventTap` isolation window, a persistent smooth AI virtual cursor, and automatic cursor/focus restoration on custom-drawn UIs or pointer gestures. Host operators can set `AG_CU_INPUT_MODE=background` for strict zero-disruption mode.

## Platform Support

| Platform | Status | Native Backend |
| :--- | :--- | :--- |
| **macOS 13.0+** (`arm64` & `x86_64`) | **Supported** | Swift binary linking `ApplicationServices`, `CoreGraphics`, `ScreenCaptureKit`, `Vision`, `ImageIO`, `AppKit` |
| **Windows** | **Planned** | Native UI Automation + Windows OCR + Windows Graphics Capture backend sharing identical `cu_*` MCP schemas |

## What it solves

- **Ultra-low latency & minimal footprint.** Single native binary linking directly to OS system frameworks (macOS 13.0+ Universal2, cold start <15 ms, zero external dependencies).
- **Tiered zero-disruption execution & human-first anti-collision.** In default `auto` mode, `click`, `right_click` (`AXShowMenu`), `type`, and safe single `key` inputs resolve to accessible background controls first without touching your cursor or focus. When custom-drawn UIs or pointer gestures require physical fallback, `ag-cu-mcp` yields up to `15s` if you are actively moving/typing/scrolling (`AG_CU_USER_YIELD`, retrying cleanly on `user_busy`), isolates physical pointer steps in a ~50ms atomic `CGEventTap` window, glides a persistent Figma-style AI virtual cursor + frosted target-display HUD pill (`AG_CU_OVERLAY`, `AG_CU_CURSOR_IDLE_MS`, press `Esc` anytime to abort), and restores your cursor and active app afterward. Set `AG_CU_INPUT_MODE=background` for strict accessible-only protection.
- **Three-layer low-traffic sensing.**
  1. **L1 Accessibility Tree (`cu_ui_tree`)**: Prunes empty layout containers into compact `@eN` handles (`max_depth: 24` up to `40` for Electron/Chromium, `AXPress` semantic clicks first) with `auto_ocr: true` seamless fallback on custom UIs.
  2. **L2 Local Vision OCR (`cu_find_text`)**: Runs on-device text recognition (`0` image bytes uploaded) with `zone` sub-region cropping (`top`, `bottom`, `left`, `right`, `top_half`, `bottom_half`) and automatic `.accurate` protection for CJK text.
  3. **L3 Window-First JPEG Capture (`cu_screenshot`)**: Scales the target window to `max_dim: 1280` (~40–170 KB JPEG), supports `@eN` Set-of-Mark overlays (`annotate: true`), `100px` edge ruler + `200px` interior coordinate grid (`grid: true`), SHA-256 deduplication (`skip_if_unchanged: true`), and automatic `image_x`/`image_y` to global logical coordinate mapping.
- **Execute + observe in one turn.** `cu_act` batches up to 20 steps in order (`launch_app`, `click`, `type`, `key`, `double_click`, `right_click`, `move`, `scroll`, `drag`, `wait`, `focus_app`) with optional `observe_after` to cut round-trips in half.

## Tools Overview

| Tool | Purpose |
| :--- | :--- |
| `cu_status` | Check desktop Accessibility/Screen Recording permissions, display geometry, frontmost app, `input_mode`, and user-yield/overlay flags |
| `cu_ui_tree` | Inspect pruned native Accessibility tree (`@eN` handles) with automatic OCR fallback when sparse |
| `cu_find_text` | Locate UI text locally via on-device OCR (`@tN` handles, `zone` cropping, 0 image traffic) |
| `cu_screenshot` | Capture compressed window/screen/region JPEG with optional `@eN` annotations, `100px`/`200px` coordinate grid (`grid`), and hash deduplication |
| `cu_act` | Run 1–20 ordered steps with human-yield anti-collision, smooth virtual cursor, and optional `observe_after` |
| `cu_read_element` | Read full text value, attributes, and supported actions of `@eN` or the focused element |
| `cu_clipboard` | Read or write the OS system clipboard directly |
| `cu_window` | Focus, move/resize, minimize, or close a window (`focus` disabled in strict `background` mode) |

## Quick Start

### For AI Agents (Automated Installation)

If you are an AI agent (Antigravity, Claude Code, Codex, etc.) reading this repository on behalf of the user—or if a user asks you *"Install this computer-use plugin from `https://github.com/BorrowLight-AI/antigravity-computer-use`"*—follow these exact steps:

1. **Check platform**: Verify the current host OS. This release currently supports **macOS 13.0+** (`sw_vers`), while **Windows** support is planned. If running on a non-macOS host, inform the user that only macOS 13.0+ is currently supported (Windows planned) and stop.
2. **Choose installation path**:
   - **If `swiftc` is available (`which swiftc`)**: Clone/enter the repo and run `./scripts/install.sh` (fastest native build) or `./scripts/install.sh --universal` (fat binary).
   - **If `swiftc` is unavailable**: Download `antigravity-computer-use-<version>-macos-universal.tar.gz` and `SHA256SUMS` from [GitHub Releases](https://github.com/BorrowLight-AI/antigravity-computer-use/releases), verify with `shasum -a 256 -c SHA256SUMS`, extract, and run `./install.sh` inside the extracted bundle.
   - **Guardrails**: **Never** hand-edit `~/.gemini/config/config.json`, and **never** overwrite an already-running `ag-cu-mcp` binary manually (`install.sh` uses content-addressed filenames and atomic replacement safely).
3. **Verify & check permissions**:
   - Run `"$(jq -r '.mcpServers["computer-use"].command' "$HOME/.gemini/config/plugins/computer-use/mcp_config.json")" --self-test` (and `./scripts/smoke-mcp.sh --bin "$(jq -r '.mcpServers["computer-use"].command' "$HOME/.gemini/config/plugins/computer-use/mcp_config.json")"` if inside the repo). Optionally run with `--demo-overlay` to preview the non-activating virtual cursor.
   - If `permissions:` shows `accessibility=false` or `screen_recording=false`, instruct the user to enable **Accessibility** and **Screen & System Audio Recording** in **System Settings → Privacy & Security** for their Antigravity host app.
4. **Activate**: Tell the user to toggle/refresh `computer-use` in Antigravity Customizations (or start a new conversation) so the newly installed MCP server loads.

### Option 1: Install from Prebuilt Release (macOS, No Build Tools Required)

1. Download `antigravity-computer-use-<version>-macos-universal.tar.gz` (or `.zip`) and `SHA256SUMS` from [GitHub Releases](https://github.com/BorrowLight-AI/antigravity-computer-use/releases).
2. Verify the checksum and run the bundled installer:

```bash
shasum -a 256 -c SHA256SUMS
VERSION=0.1.0
tar -xzf "antigravity-computer-use-${VERSION}-macos-universal.tar.gz"
cd "antigravity-computer-use-${VERSION}-macos-universal"
./install.sh
```

### Option 2: Build and Install from Source (macOS 13.0+)

Requires **macOS 13.0+** and **Xcode Command Line Tools** (`xcode-select --install`; full Xcode is not required):

```bash
git clone https://github.com/BorrowLight-AI/antigravity-computer-use.git
cd antigravity-computer-use

# Build Universal2 (arm64 + x86_64) binary and install into ~/.gemini/config/plugins/computer-use/
./scripts/install.sh --universal
```

### Grant OS Privacy Permissions (macOS)

On first use, open **System Settings → Privacy & Security** and enable both permissions for the Antigravity host app (or terminal running it):

1. **Accessibility** — required for reading UI trees, dispatching input events, and user-yield/Esc `CGEventTap`.
2. **Screen & System Audio Recording** — required for `ScreenCaptureKit` capture and local Vision OCR.

Verify permissions and display setup at any time:

```bash
"$(jq -r '.mcpServers["computer-use"].command' ~/.gemini/config/plugins/computer-use/mcp_config.json)" --self-test
```

## Architecture & Safety Boundary

```text
Antigravity Host Agent
  ├── rules/AGENTS.md               (Always-on minimal routing rule)
  ├── skills/computer-use/SKILL.md  (Progressive SOP & inline tool cheat-sheet)
  ├── hooks.json                    (Optional PreToolUse audit gate, disabled by default)
  └── MCP Stdio ──▶ ag-cu-mcp (Native OS backend; macOS Universal2 today, Windows planned)
                      ├── L1 AXEngine            (AXUIElement + AXPress + AXShowMenu)
                      ├── L2 OCREngine           (Local Vision zoned OCR + CJK guard)
                      ├── L3 ScreenEngine        (ScreenCaptureKit + JPEG + Set-of-Mark + 100px/200px grid)
                      ├── InputEngine            (Tiered background-first + UserActivityGuard + VirtualCursorOverlay)
                      └── SafetyGuard            (Blocks sensitive apps, passwords, hotkeys)
```

Built-in `SafetyGuard` blocks write actions against `SecurityAgent`, `Keychain Access`, `1Password`, and `Bitwarden`, typing into `AXSecureTextField` password fields, and destructive hotkeys (`cmd+q`, `cmd+option+esc`, `cmd+shift+delete`) unless `confirmed: true` is explicitly supplied after user approval.

## Documentation

- [Documentation Index](docs/README.md) — full documentation map.
- [Getting Started](docs/getting-started.md) — source & release installation, permissions, environment switches, updates, and troubleshooting.
- [Tools Reference](docs/tools-reference.md) — complete schemas, coordinate system, `observe_after`, user-yield/virtual cursor, and safety rules.
- [Development Guide](docs/development.md) — TDD workflow (29 tests), building Universal2 binaries, packaging, and CI gates.
- [Changelog](CHANGELOG.md) — release history.

## Contributing

Contributions (including Windows backend adapters!) are welcome. Please read [CONTRIBUTING.md](CONTRIBUTING.md) and our [Code of Conduct](CODE_OF_CONDUCT.md) before opening a pull request. Security issues should be reported privately via [SECURITY.md](SECURITY.md).

## License

Distributed under the [Apache License 2.0](LICENSE).
