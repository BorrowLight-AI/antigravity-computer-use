---
name: computer-use
description: >-
  Use this skill when automating or inspecting native macOS or Windows desktop applications
  via the `computer-use` MCP tools (`cu_status`, `cu_ui_tree`, `cu_find_text`,
  `cu_screenshot`, `cu_act`, `cu_read_element`, `cu_clipboard`, `cu_window`).
---

# Native Desktop Computer Use — Zero-Disruption & Ultra-Fast SOP

## 0. Fast-Start Rules (Eliminate Wasted Turns)

1. **Skip MCP schema JSON & shell probes**: Call `call_mcp_tool(ServerName: "computer-use_computer-use", ToolName: "cu_*", Arguments: {...})` directly using Section 1 below—never read `/mcp/computer-use_computer-use/*.json`, and never run `ls /Applications`, `pgrep`, `tasklist`, `defaults read`, or `open -a` / `Start-Process`.
2. **Keep plans ultra-short**: For straightforward desktop actions, write a 3-5 line plan and immediately `exit_plan_mode`. Parallelize `update_steps` with your first/next `cu_*` call instead of spending a standalone turn on step tracking, and once the final goal is verified, reply directly to the user instead of opening a standalone final `update_steps` turn.
3. **Never steal focus just to look**: `cu_ui_tree`, `cu_find_text`, and `cu_screenshot` capture background windows directly. In `auto` (default) mode, use `cu_act(type: "launch_app", app: "<AppName>")` with a short `wait` (`1500`–`2500` ms) to let cold-started apps render before `observe_after`. Only ask the user to open missing apps if `cu_status` reports strict `input_mode: background`.
4. **Use `zone` for speed, NOT `fast: true` on Chinese UIs**: On-device fast OCR can garble CJK characters (the server also auto-protects CJK languages as accurate mode). Always rely on `zone` (`"top"`, `"bottom"`, `"bottom_half"`, etc.) for 3-5x speedup with accurate Chinese text.
5. **Avoid screenshot offload round-trips**: The host writes every returned screenshot image to disk (`Resource offloaded`), forcing an extra `read_file` LLM turn. Prefer text handles (`@eN` / `@tN`), native context menus, or hotkeys observable via `observe_after: { mode: "ocr" | "ui_tree" }`; only take `cu_screenshot(..., grid: true)` 1–2 times when you must locate unlabeled graphical controls, reading `image_x`/`image_y` from the `100px` edge ruler and `200px` interior intersection labels.

## 1. Inline Tool Cheat-Sheet (`ServerName: "computer-use_computer-use"`)

- `cu_status`: `{ include_windows?: bool }` — Permissions, displays, frontmost app, visible windows.
- `cu_ui_tree`: `{ app?, window_id?, query?, interactive_only?: true, include_text?: false, auto_ocr?: true, ocr_zone?: "full"|"top"|"bottom"|... }` — L1 AX tree (`@eN`). If `<5` elements, `auto_ocr: true` appends `@tN` OCR in the **same call**.
- `cu_find_text`: `{ app?, query?, exact?: false, zone?: "full"|"top"|"bottom"|"left"|"right"|"top_half"|"bottom_half", fast?: false, languages?: ["zh-Hans","en-US"] }` — L2 local Vision OCR (`@tN`, 0 image bytes). Leave `fast: false` for Chinese/CJK UIs; set `fast: true` only for pure Latin/English scans (`languages: ["en-US"]`).
- `cu_screenshot`: `{ target?: "window"|"screen"|"region", app?, window_id?, max_dim?: 1280, quality?: 0.72, annotate?: false, grid?: false, skip_if_unchanged?: false }` — L3 compressed JPEG. Set `grid: true` (auto-enabled when `annotate: true` and AX is empty) to overlay a 100px `image_x`/`image_y` coordinate grid and edge ruler for reading custom-drawn icon positions directly.
- `cu_act`: `{ type?: "click"|"double_click"|"right_click"|"move"|"type"|"key"|"scroll"|"drag"|"wait"|"focus_app"|"launch_app", actions?: [...], ref?, x?, y?, image_x?, image_y?, text?, key?, app?, clear?, submit?, method?: "auto"|"ax"|"unicode"|"paste", prefer_ax?: true, background?: true, restore_focus?: true, restore_cursor?: true, observe_after?: { mode: "ocr"|"ui_tree"|"screenshot", zone?, app?, query?, fast?, annotate?, grid? }, ms?, dx?, dy?, confirmed? }` — Up to 20 ordered steps + optional background post-observation in the same turn.
- `cu_read_element`: `{ ref?, app?, max_chars?: 4000 }` — Full value/attributes of `@eN` or focused control.
- `cu_clipboard`: `{ action: "read"|"write", text?, max_chars?: 8000 }` — Direct clipboard access.
- `cu_window`: `{ action: "focus"|"move_resize"|"minimize"|"close", app?, window_id?, x?, y?, width?, height?, confirmed? }` — Window control.

## 2. Optimal 2-Turn Tiered Execution (with `observe_after`)

1. **Locate (Silent)**: Check `cu_status` if unsure of `input_mode`. Call `cu_ui_tree(app: "<AppName>", ocr_zone: "top")` (or `cu_find_text(app: "<AppName>", zone: "top")` for known custom-drawn UIs). If the app is missing in `auto` mode, call `cu_act(actions: [{ type: "launch_app", app: "<AppName>" }, { type: "wait", ms: 2000 }], observe_after: { mode: "ui_tree", zone: "top" })`. For icon-only custom-drawn UIs, capture once with `cu_screenshot(app: "<AppName>", grid: true)` and read `image_x`/`image_y` directly from the 100px edge ruler.
2. **Execute + Observe in One Call**:
   - In `auto` (default) mode, `click`, `right_click` (when supported by OS Accessibility), `type`, and safe single `key` inputs (e.g. `return`, `tab`, `escape`, arrow keys) try silent background AX/UIA delivery first.
   - Only when a custom-drawn control exposes no AX/UIA action—or for `double_click`/`scroll`/`drag`/shortcut hotkeys—`cu_act` waits silently up to `15s` while you are moving/typing (`AG_CU_USER_YIELD`), isolates the ~50ms physical pointer event atomically (`CGEventTap` on macOS / `WH_MOUSE_LL` + `WH_KEYBOARD_LL` on Windows), glides a non-activating AI virtual cursor + target-screen status pill (`AG_CU_OVERLAY`), and automatically restores your cursor and focus. Use platform-appropriate modifier keys (`cmd+c` on macOS, `ctrl+c` on Windows). If `cu_act` returns `user_busy`, **never end the conversation or ask the user to reply "continue"**—briefly `wait` (1–2s) and automatically retry the step. Only stop and hand back to the user when `cu_act` returns `Aborted by user` (the user pressed `Esc`).
   - **Merge context-menu and hover-click chains in one batch**: Put `[right_click, wait 300ms, click]` or `[move, wait 300ms, click]` in a single `cu_act` `actions` array (`cu_act` preserves focus and cursor across waits after `right_click`/`move`, and keeps focus if a batch ends on `right_click`/`move` so menus stay open). Verify outcome via `observe_after: { mode: "ocr", zone: ... }` instead of another screenshot.
   - If the host configured strict `input_mode: background`, `cu_act` operates strictly on accessible controls and stops with an explanation on unsupported gestures—report completed and blocked steps without bypassing.

## 3. Safety & Human Handoff

- Writes to sensitive credential managers/prompts (`SecurityAgent`, `Keychain Access`, `1Password`, `Bitwarden`, `KeePassXC`, `CredentialUIBroker`), password fields (`AXSecureTextField` / `UIA_Password`), and destructive hotkeys (`cmd+q`, `cmd+option+esc`, `cmd+shift+delete`, `alt+f4`, `ctrl+alt+delete`, `win+l`, `shift+delete`) are blocked unless `confirmed: true`.
- Stop immediately and hand back to the user upon login/2FA, CAPTCHA, payment, UAC/UIPI elevation, or TCC permission prompts.
