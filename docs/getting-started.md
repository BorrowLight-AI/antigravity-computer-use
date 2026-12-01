# Getting Started

> Supports **macOS 13.0+** (`arm64` & `x86_64`) and **Windows 10/11** (`x64`) on the same 8-tool `cu_*` MCP contract.

## System Requirements

- **macOS**: macOS 13.0 (Ventura) or newer (`arm64` or `x86_64`). Source builds require Xcode Command Line Tools (`xcode-select --install`), `jq`, and Python 3.
- **Windows**: Windows 10 (1903+) / Windows 11 (`x64`). Source builds require Rust (`cargo` + MSVC Build Tools) and Python 3 for smoke checks.
- **Host**: Antigravity (IDE, CLI, or Desktop App) or any MCP client supporting Stdio transport.

## Installing on Windows

### From Release Archive
1. Download `antigravity-computer-use-<version>-windows-x64.zip` and `SHA256SUMS` from GitHub Releases.
2. Verify checksum (`Get-FileHash` against `SHA256SUMS`), extract the zip, and run:
   ```powershell
   powershell -NoProfile -ExecutionPolicy Bypass -File .\install.ps1 -Check
   powershell -NoProfile -ExecutionPolicy Bypass -File .\install.ps1
   ```

### From Source (Windows)
```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\install.ps1
```

Notes for Windows:
- **No TCC prompts**: Accessibility (UI Automation) and screen capture work out of the box without manual Privacy settings.
- **UIPI / Elevated Windows**: If a target window runs as Administrator while Antigravity is non-elevated, Windows UIPI blocks synthetic input to that window; `cu_status` reports `elevated=false` and actions fail cleanly with an actionable message.
- **Windows OCR Language Packs**: `cu_find_text` uses WinRT `Windows.Media.Ocr`. If an OCR language pack is missing, install it via PowerShell:
  `Add-WindowsCapability -Online -Name "Language.OCR~~~zh-CN~0.0.1.0"`.

## Installing from a Release Archive

1. Download `antigravity-computer-use-<version>-macos-universal.tar.gz` (or `.zip`) and `SHA256SUMS` from GitHub Releases.
2. Verify checksums:
   ```bash
   shasum -a 256 -c SHA256SUMS
   ```
3. Extract and install into `~/.gemini/config/plugins/computer-use/`:
   ```bash
   tar -xzf antigravity-computer-use-<version>-macos-universal.tar.gz
   cd antigravity-computer-use-<version>-macos-universal
   ./install.sh --check
   ./install.sh
   ```

You can also pass `--plugin-dir /custom/path/computer-use` to install to a non-default location.

## Installing from Source

```bash
# Native architecture only (fastest local build)
./scripts/install.sh

# Universal2 fat binary (arm64 + x86_64)
./scripts/install.sh --universal
```

The installer compiles a release binary, atomically places the versioned executable under `~/.gemini/config/plugins/computer-use/bin/ag-cu-mcp-<version>`, writes `mcp_config.json`, and cleans up unused older binaries while leaving any active MCP binary untouched.

## Granting macOS TCC Permissions

Open **System Settings → Privacy & Security** and grant both permissions to the Antigravity host app (or terminal running it):

1. **Accessibility**: Required for `cu_ui_tree`, `cu_read_element`, `cu_window`, and `cu_act` input events.
2. **Screen & System Audio Recording**: Required for `cu_screenshot`, `cu_find_text`, and `cu_ui_tree` `auto_ocr` fallback.

Run self-test (or `--demo-overlay` to preview the non-activating virtual cursor) to verify:

```bash
"$(jq -r '.mcpServers["computer-use"].command' ~/.gemini/config/plugins/computer-use/mcp_config.json)" --self-test
```

## Updating & Reloading

After running `./install.sh` or `./scripts/install.sh --universal`:

- Toggle **computer-use** off and back on in Antigravity Customizations (or start a fresh session / reload MCP servers) so the host spawns the new `ag-cu-mcp-<version>` process.
- Never overwrite a running `ag-cu-mcp` binary in place manually; macOS AMFI will send `SIGKILL` when pages fault against a changed code signature. The provided install scripts use versioned filenames and atomic `mv -f` replacements to prevent this.

## Optional `PreToolUse` Audit Hook

`hooks.json` ships with `"enabled": false` to avoid spawning a shell process on every tool call. To prompt for interactive confirmation before destructive hotkeys or window closes, set `"enabled": true` in `~/.gemini/config/plugins/computer-use/hooks.json`.

## Configuring Behavior & Environment Variables

By default, `ag-cu-mcp` runs in `input_mode: auto` with human-yield anti-collision and the non-activating AI virtual cursor enabled:

- `AG_CU_INPUT_MODE`: `"auto"` (default, background AX/targeted-PID first with smooth micro-switch fallback), `"background"` (strict accessible-only mode—disables `double_click`, `scroll`, `drag`, shared clipboard `paste`, and window `focus`), or `"foreground"`.
- `AG_CU_USER_YIELD`: `"true"` (default) / `"false"` (`0`, `off`). Waits cleanly while human mouse/keyboard/scroll activity is detected before any physical pointer fallback.
- `AG_CU_YIELD_MAX_WAIT_MS`: `15000` (default, range `500`–`60000`). Maximum yield wait before returning `user_busy`.
- `AG_CU_OVERLAY`: `"true"` (default) / `"false"` (`0`, `off`). Enables the smooth Figma-style AI virtual cursor and frosted target-display HUD status pill.
- `AG_CU_CURSOR_IDLE_MS`: `25000` (default, range `3000`–`300000`; set `0` to keep the virtual cursor always visible until `Esc` or server exit).

Example strict configuration in `~/.gemini/config/plugins/computer-use/mcp_config.json`:

```json
{
  "mcpServers": {
    "computer-use": {
      "command": "/Users/<you>/.gemini/config/plugins/computer-use/bin/ag-cu-mcp-<version>-<hash>",
      "env": {
        "AG_CU_INPUT_MODE": "background",
        "AG_CU_CURSOR_IDLE_MS": "0"
      }
    }
  }
}
```

## Uninstalling

Remove `~/.gemini/config/plugins/computer-use/` (or disable it via the Antigravity Customizations page).
