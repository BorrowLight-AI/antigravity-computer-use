# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.2.0] - 2026-12-01

### Added

- **Native Windows 10/11 (`x64`) Rust backend (`windows/`)**: Zero-dependency single `ag-cu-mcp.exe` binary (~1.6 MB) sharing the exact 8 `cu_*` MCP tool contracts with macOS:
  - `PerMonitorV2` DPI awareness across multi-monitor setups, DWM `DWMWA_CLOAKED` / `DWMWA_EXTENDED_FRAME_BOUNDS` window bounds, UWP `ApplicationFrameHost` unwrapping, UIPI elevation detection, and `ShellExecuteExW` background app launching.
  - **L1 (`cu_ui_tree` / `cu_read_element`)**: Dedicated MTA COM `IUIAutomation` worker with `IUIAutomationCacheRequest` bulk traversal, compact role mapping, `auto_ocr` fallback, and background UIA Pattern (`Invoke`/`Toggle`/`SelectionItem`/`ExpandCollapse`/`Value`) execution.
  - **L2 (`cu_find_text`)**: On-device WinRT `Windows.Media.Ocr` with `zone` sub-region cropping, CJK inter-character space cleanup, and language pack detection/fallback.
  - **L3 (`cu_screenshot`)**: Background `PrintWindow(PW_RENDERFULLCONTENT)` with `Windows.Graphics.Capture` fallback, `BitBlt` screen/region capture, `@eN` Set-of-Mark overlays, `100px`/`200px` coordinate grid, JPEG encoding, and SHA-256 deduplication.
  - **Tiered input, anti-collision & virtual cursor**: Virtual-desktop `SendInput`, `KEYEVENTF_UNICODE` + safe clipboard paste, `WH_MOUSE_LL` / `WH_KEYBOARD_LL` human-yield & `Esc` emergency abort, `SafetyGuard` rules for Windows credential prompts/password managers/hotkeys, and capture-excluded (`WDA_EXCLUDEFROMCAPTURE`) layered virtual cursor + status pill overlay.
- **Cross-platform tooling, hooks & CI/Release**:
  - Windows PowerShell scripts (`scripts/build.ps1`, `scripts/install.ps1`, `scripts/package.ps1`), `hooks/safety-guard.ps1`, and shared `scripts/smoke-mcp.py` contract test.
  - Updated `rules/AGENTS.md`, `skills/computer-use/SKILL.md`, `docs/`, and `.github/workflows/{ci,release}.yml` for macOS + Windows dual-platform CI and release artifacts.

## [0.1.0] - 2026-11-27

### Added

- **Zero-dependency native desktop MCP server (`ag-cu-mcp`)**: Initial open-source release featuring a Universal2 (`arm64` + `x86_64`) native Swift binary for macOS 13.0+ linking directly against `ApplicationServices`, `CoreGraphics`, `ScreenCaptureKit`, `Vision`, `ImageIO`, and `AppKit` (with shared MCP tool contracts ready for future Windows backend support).
- **Tiered zero-disruption execution (`input_mode: auto` default & strict `AG_CU_INPUT_MODE=background`)**:
  - `click`, `right_click` (`AXShowMenu`), `type`, and safe single `key` actions (`return`, `tab`, `escape`, arrows, `space`, `delete`, etc.) try silent background Accessibility / targeted-PID delivery first across `@eN`, `@tN`, and `image_x`/`image_y` targets—without touching your cursor or focus.
  - On custom-drawn UIs or pointer gestures (`double_click`, `scroll`, `drag`), `cu_act` performs a brief micro-switch, protects mid-batch settle waits and `right_click`/`move` transient UIs, and restores your cursor and active app automatically before trailing waits and on completion.
  - Multi-process/localization app resolution (e.g., matching `"QQMusic"` to `"QQ音乐"`, `"WeChat"` to `"微信"`), liveness checks, multi-signal active-app detection (`kAXFocusedApplication` + `NSWorkspace` + `CGWindowList`), frame-first window matching, and clean `linker-signed` Universal2 preservation in `scripts/build.sh`.
- **Human-first anti-collision & Codex-style AI virtual cursor**:
  - **User-Idle Gate (`AG_CU_USER_YIELD=true`, `AG_CU_YIELD_MAX_WAIT_MS=15000`)**: Automatically yields up to 15s while human mouse/keyboard/scroll activity is detected (`user_busy` retries cleanly without terminating the session), and wraps physical pointer steps in a ~50ms atomic `CGEventTap` + `CGAssociateMouseAndMouseCursorPosition` isolation window.
  - **Persistent smooth virtual cursor & frosted HUD (`AG_CU_OVERLAY=true`, `AG_CU_CURSOR_IDLE_MS=25000` / `0` always visible)**: Retina `CALayer` vector pointer with adaptive distance-based glide, click water-ripple feedback, target-display HUD status pill, `Esc`-to-abort instant emergency stop, and `--demo-overlay` visual self-check.
- **Three-layer low-traffic sensing**:
  - **L1 (`cu_ui_tree`)**: Native Accessibility tree inspection (`max_depth: 24`, up to `40` for deep Electron/Chromium DOMs), compact `@eN` handles, and automatic `auto_ocr: true` fallback when sparse.
  - **L2 (`cu_find_text`)**: Local Apple Vision OCR (`@tN` handles, 0 image bytes uploaded) with `zone` sub-region cropping (`top`, `bottom`, `left`, `right`, `top_half`, `bottom_half`, `full`) and automatic CJK `.accurate` protection.
  - **L3 (`cu_screenshot`)**: Window-first hardware-scaled JPEG capture (`max_dim: 1280`, `quality: 0.72`) without silent full-display fallback on explicit app misses, optional `@eN` Set-of-Mark (`annotate: true`), `100px` edge ruler + `200px` interior coordinate grid (`grid: true`), SHA-256 deduplication, and `image_x`/`image_y` coordinate mapping.
- **Additional tools, safety & tooling**:
  - Atomic batching up to 20 actions, `launch_app` background launch, `observe_after` post-action background observation, plus `cu_status`, `cu_read_element`, `cu_clipboard`, and `cu_window`.
  - Built-in `SafetyGuard` blocking writes to sensitive apps (`SecurityAgent`, `Keychain Access`, `1Password`, `Bitwarden`), `AXSecureTextField` (direct role & subrole) password inputs, and destructive hotkeys unless `confirmed: true`.
  - Zero-XCTest behavior test suite (`ag-cu-tests`, 29 tests), content-addressed safe installer (`scripts/install.sh`), dual-mode smoke verification (`scripts/smoke-mcp.sh`), release packager (`scripts/package.sh`), and CI/Release GitHub workflows.
