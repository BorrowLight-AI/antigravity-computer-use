# MCP Tools Reference

All tools are exposed over MCP Stdio (`2025-03-26` and `2024-11-05`) by `ag-cu-mcp` under plugin server name `computer-use_computer-use` (currently backed by native macOS 13.0+; Windows backend planned on the same schema).

## Coordinate System

- macOS global coordinates use a **top-left origin** in **logical points** (`CGDisplayBounds`, `CGWindowList`, `AXPosition`, `CGEvent`), consistent across single and multi-monitor setups (including negative origins on secondary displays).
- `cu_find_text` automatically converts Vision's bottom-left normalized bounding boxes into global logical points.
- `cu_screenshot` records the captured window/screen `logicalFrame` and scaled pixel dimensions; passing `image_x` / `image_y` to `cu_act` automatically maps screenshot pixels back to global logical points and binds the target app PID/bundle ID.

## Tools

### 1. `cu_status`

Inspect TCC permissions, active displays, frontmost app, and visible windows.

- `include_windows` (`boolean`, default `true`)

### 2. `cu_ui_tree`

Inspect native macOS Accessibility tree with smart container pruning, outputting `@e1..@eN` handles.

- `app` (`string`): App name or bundle ID (defaults to frontmost app).
- `window_id` (`integer`): Specific `CGWindowID`.
- `query` (`string`): Case-insensitive filter on role/title/description/value.
- `interactive_only` (`boolean`, default `true`)
- `max_depth` (`integer`, default `24`, range `1..40`)
- `max_elements` (`integer`, default `80`, range `1..300`)
- `include_text` (`boolean`, default `false`)
- `auto_ocr` (`boolean`, default `true`): Automatically runs local Vision OCR in the same call if AX returns `<5` elements (or `0` when `query` is set).
- `ocr_zone` (`string`, default `"full"`): Subregion passed to `auto_ocr` fallback.

### 3. `cu_find_text`

Run on-device Apple Vision OCR on a background window, assigning `@t1..@tN` handles (`0` image bytes transferred).

- `query` (`string`): Optional substring or exact filter.
- `app` (`string`): Target app name or bundle ID.
- `exact` (`boolean`, default `false`)
- `languages` (`string[]`, default `["zh-Hans", "en-US"]`)
- `zone` (`"full" | "top" | "bottom" | "left" | "right" | "top_half" | "bottom_half"`, default `"full"`): Crops in memory before OCR for 3–6x speedups and fewer tokens.
- `fast` (`boolean`, default `false`): Enables `.fast` recognition for pure Latin text. Automatically overridden to `.accurate` when `languages` includes CJK (`zh*`, `ja*`, `ko*`) to avoid garbled characters.

### 4. `cu_screenshot`

Capture a compressed JPEG screenshot (window-scoped by default).

- `target` (`"window" | "screen" | "region"`, default `"window"`)
- `app` (`string`), `window_id` (`integer`), `region` (`{x, y, width, height}`)
- `max_dim` (`integer`, default `1280`, range `256..4096`)
- `quality` (`number`, default `0.72`, range `0.1..1.0`)
- `annotate` (`boolean`, default `false`): Draws `@eN` bounding boxes from the last `cu_ui_tree`.
- `grid` (`boolean`, default `false`): Overlays a 100px `image_x`/`image_y` coordinate grid, edge ruler, and 200px interior intersection labels for reading custom-drawn icon positions directly (auto-enabled when `annotate: true` and the AX element list is empty).
- `skip_if_unchanged` (`boolean`, default `false`): Skips image payload if SHA-256 matches the previous screenshot.

### 5. `cu_act`

Execute up to 20 ordered steps. A failure stops the batch and lists previously completed steps. By default (`input_mode: auto`), `click`, `right_click` (`AXShowMenu`), `type`, and safe single `key` actions (`return`, `tab`, `escape`, arrows, `space`, `delete`, etc.) try silent background delivery first, yield up to `15s` (`AG_CU_YIELD_MAX_WAIT_MS`, default `15000`; `AG_CU_USER_YIELD`, default `true`) while human mouse/keyboard input is active (`user_busy` retries cleanly; pressing `Esc` aborts immediately), isolate physical pointer steps atomically (`CGEventTap`), glide a persistent non-activating AI virtual cursor + target-display HUD pill (`AG_CU_OVERLAY`, default `true`; `AG_CU_CURSOR_IDLE_MS`, default `25000` or `0` to stay always visible), and restore cursor/focus automatically.

The host can enforce strict zero-disruption mode (`AG_CU_INPUT_MODE=background`, disabling `double_click`, `right_click`, `move`, `drag`, `scroll`, shared clipboard `paste`, `launch_app` spawn, and window `focus`) via the MCP server environment. Check `input_mode` with `cu_status`.

- Single action or `actions` (`array`, max 20):
  - `type`: `"click" | "double_click" | "right_click" | "move" | "type" | "key" | "scroll" | "drag" | "wait" | "focus_app" | "launch_app"`
  - Targets: `ref` (`"@eN"` / `"@tN"`), logical `x`/`y`, or screenshot `image_x`/`image_y` (plus `to_ref`/`to_x`/`to_y`/`to_image_x`/`to_image_y` for `drag`).
  - Typing uses `text`. Background `auto` inserts at the selection, or sends Unicode to a verified focused text control. `clear:true` and `method:"ax"` replace the entire writable value. `submit:true` requires the field to have the target app's focus. Keystroke delivery is asynchronous. Verify results using `observe_after`.
  - Background clicks perform the accessibility press action. Coordinates must identify an accessible control in one matching window. Moved or resized captures require a new observation.
  - Background `launch_app` binds an already-running app. Open a missing app manually.
  - `key`: Key or hotkey string (e.g. `"return"`, `"cmd+c"`, `"cmd+shift+p"`).
  - `scroll`: `dx`, `dy` (pixel deltas; negative `dy` scrolls down).
  - `wait`: `ms` (capped at `5000`).
- Lifecycle & safety:
  - `restore_focus` (`boolean`, default `true`) and `restore_cursor` (`boolean`, default `true`): Foreground fallback restores the user cursor and prior frontmost app **before** trailing waits (`>= 300 ms`) or long mid-batch waits (`>= 1500 ms`) and upon completion, while preserving mid-batch settle waits (`< 1500 ms`) and transient UI after `right_click` or `move`.
  - `confirmed` (`boolean`, default `false`): Required to override `SafetyGuard`.
  - `observe_after` (`object`): `{ mode: "ocr" | "ui_tree" | "screenshot", zone?, app?, query?, fast?, annotate?, grid? }`. Runs silently on the target background window right after actions complete and focus/cursor are restored.

### 6. `cu_read_element`

Read full text value, role, frame, state flags, and actions of `ref` (`"@eN"`) or the currently focused UI element.

- `ref` (`string`), `app` (`string`), `max_chars` (`integer`, default `4000`)

### 7. `cu_clipboard`

Read or write plain text on the macOS general pasteboard.

- `action` (`"read" | "write"`, required), `text` (`string`), `max_chars` (`integer`, default `8000`)

### 8. `cu_window`

In background mode, pass an explicit app or window ID. The active app is protected.

Manage windows via Accessibility.

- `action` (`"focus" | "move_resize" | "minimize" | "close"`, required)
- `app` (`string`), `window_id` (`integer`), `x`, `y`, `width`, `height`, `confirmed` (`boolean`)
