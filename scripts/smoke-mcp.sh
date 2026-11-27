#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BIN_PATH="$ROOT_DIR/bin/ag-cu-mcp"
EXPECTED_VERSION="$(jq -r '.version' "$ROOT_DIR/plugin.json")"

while [ "$#" -gt 0 ]; do
  case "$1" in
    --bin)
      BIN_PATH="${2:?--bin requires a path}"
      shift 2
      ;;
    --expected-version)
      EXPECTED_VERSION="${2:?--expected-version requires a version}"
      shift 2
      ;;
    *)
      echo "Unknown option: $1" >&2
      echo "Usage: $0 [--bin <path>] [--expected-version <ver>]" >&2
      exit 1
      ;;
  esac
done

if [ ! -x "$BIN_PATH" ]; then
  echo "Binary not executable: $BIN_PATH" >&2
  exit 1
fi

ACTUAL_VERSION="$("$BIN_PATH" --version)"
if [ "$ACTUAL_VERSION" != "ag-cu-mcp $EXPECTED_VERSION" ]; then
  echo "Version mismatch: expected 'ag-cu-mcp $EXPECTED_VERSION', got '$ACTUAL_VERSION'" >&2
  exit 1
fi

SELF_TEST="$("$BIN_PATH" --self-test)"
printf '%s\n' "$SELF_TEST" | grep -q 'permissions:'
printf '%s\n' "$SELF_TEST" | grep -q 'displays:'

python3 - "$BIN_PATH" "$EXPECTED_VERSION" <<'PY'
import json
import subprocess
import sys

bin_path = sys.argv[1]
expected_version = sys.argv[2]

reqs = [
    {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-03-26"}},
    {"jsonrpc": "2.0", "method": "notifications/initialized"},
    {"jsonrpc": "2.0", "id": 2, "method": "ping"},
    {"jsonrpc": "2.0", "id": 3, "method": "tools/list"},
    {"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": {"name": "cu_status", "arguments": {"include_windows": False}}},
    {"jsonrpc": "2.0", "id": 5, "method": "tools/call", "params": {"name": "cu_act", "arguments": {"type": "key", "key": "Option+Cmd+Esc"}}},
]
payload = "\n".join(json.dumps(r) for r in reqs) + "\n"
proc = subprocess.run([bin_path], input=payload, text=True, capture_output=True, check=True)
lines = [ln for ln in proc.stdout.strip().splitlines() if ln]
assert len(lines) == 5, f"expected 5 JSON-RPC responses, got {len(lines)}: {lines}"

r_init, r_ping, r_list, r_status, r_guard = [json.loads(ln) for ln in lines]

assert r_init["result"]["protocolVersion"] == "2025-03-26", r_init
assert r_init["result"]["serverInfo"]["name"] == "computer-use", r_init
assert r_init["result"]["serverInfo"]["version"] == expected_version, r_init
assert isinstance(r_ping["result"], dict), r_ping

tools = {t["name"]: t for t in r_list["result"]["tools"]}
expected_tools = {
    "cu_status", "cu_ui_tree", "cu_find_text", "cu_screenshot",
    "cu_act", "cu_read_element", "cu_clipboard", "cu_window",
}
assert set(tools.keys()) == expected_tools, tools.keys()
assert "auto_ocr" in tools["cu_ui_tree"]["inputSchema"]["properties"]
assert "zone" in tools["cu_find_text"]["inputSchema"]["properties"]
assert "grid" in tools["cu_screenshot"]["inputSchema"]["properties"]
assert "observe_after" in tools["cu_act"]["inputSchema"]["properties"]
assert "grid" in tools["cu_act"]["inputSchema"]["properties"]["observe_after"]["properties"]
assert "restore_focus" in tools["cu_act"]["inputSchema"]["properties"]
assert "restore_cursor" in tools["cu_act"]["inputSchema"]["properties"]
assert "launch_app" in tools["cu_act"]["inputSchema"]["properties"]["type"]["enum"]

assert r_status["result"]["isError"] is False, r_status
status_text = r_status["result"]["content"][0]["text"]
assert "input_mode: auto" in status_text, status_text
assert "permissions:" in status_text and "displays:" in status_text, status_text

assert r_guard["result"]["isError"] is True, r_guard
guard_text = r_guard["result"]["content"][0]["text"]
assert "Blocked dangerous hotkey" in guard_text, guard_text

print(f"SMOKE_OK version={expected_version} tools={len(tools)} binary={bin_path}")
PY

python3 - "$BIN_PATH" <<'PY'
import json
import os
import subprocess
import sys

bin_path = sys.argv[1]
env = os.environ.copy()
env["AG_CU_INPUT_MODE"] = "background"
reqs = [
    {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-03-26"}},
    {"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "cu_status", "arguments": {"include_windows": False}}},
    {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "cu_act", "arguments": {"type": "drag"}}},
]
payload = "\n".join(json.dumps(r) for r in reqs) + "\n"
proc = subprocess.run([bin_path], input=payload, text=True, capture_output=True, check=True, env=env)
lines = [json.loads(ln) for ln in proc.stdout.strip().splitlines() if ln]
assert "input_mode: background" in lines[1]["result"]["content"][0]["text"], lines[1]
assert lines[2]["result"]["isError"] is True, lines[2]
assert "foreground interaction" in lines[2]["result"]["content"][0]["text"], lines[2]
print("STRICT_BG_SMOKE_OK")
PY

codesign --verify --all-architectures "$BIN_PATH"
CODESIGN_INFO="$(codesign -dvvv "$BIN_PATH" 2>&1)"
if ! printf '%s\n' "$CODESIGN_INFO" | grep -q '^Identifier=ag-cu-mcp$'; then
  echo "Unexpected codesign Identifier (expected exact 'Identifier=ag-cu-mcp'):" >&2
  printf '%s\n' "$CODESIGN_INFO" | grep -E 'Identifier|CodeDirectory' >&2
  exit 1
fi
