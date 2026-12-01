#!/usr/bin/env python3
import argparse
import json
import os
import subprocess
import sys
from pathlib import Path


def load_expected_version(repo_root: Path) -> str:
    plugin_json = repo_root / "plugin.json"
    if plugin_json.exists():
        return json.loads(plugin_json.read_text(encoding="utf-8")).get("version", "0.1.0")
    return "0.1.0"


def main() -> int:
    repo_root = Path(__file__).resolve().parent.parent
    default_bin = repo_root / "bin" / ("ag-cu-mcp.exe" if os.name == "nt" else "ag-cu-mcp")

    parser = argparse.ArgumentParser(description="Cross-platform MCP contract smoke test")
    parser.add_argument("--bin", default=str(default_bin), help="Path to ag-cu-mcp executable")
    parser.add_argument("--expected-version", default=load_expected_version(repo_root))
    args = parser.parse_args()

    bin_path = Path(args.bin)
    if not bin_path.is_file():
        print(f"Binary not found: {bin_path}", file=sys.stderr)
        return 1

    # 1. --version
    ver_proc = subprocess.run([str(bin_path), "--version"], text=True, capture_output=True, check=True)
    actual_ver = ver_proc.stdout.strip()
    expected_ver_str = f"ag-cu-mcp {args.expected_version}"
    assert actual_ver == expected_ver_str, f"Version mismatch: expected {expected_ver_str!r}, got {actual_ver!r}"

    # 2. --self-test
    self_proc = subprocess.run(
        [str(bin_path), "--self-test"],
        text=True,
        encoding="utf-8",
        capture_output=True,
        check=True,
    )
    assert "permissions:" in self_proc.stdout, self_proc.stdout
    assert "displays:" in self_proc.stdout, self_proc.stdout

    # 3. Default auto mode MCP contract
    reqs = [
        {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-03-26"}},
        {"jsonrpc": "2.0", "method": "notifications/initialized"},
        {"jsonrpc": "2.0", "id": 2, "method": "ping"},
        {"jsonrpc": "2.0", "id": 3, "method": "tools/list"},
        {"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": {"name": "cu_status", "arguments": {"include_windows": False}}},
        {"jsonrpc": "2.0", "id": 5, "method": "tools/call", "params": {"name": "cu_act", "arguments": {"type": "key", "key": "Option+Cmd+Esc"}}},
    ]
    payload = "\n".join(json.dumps(r) for r in reqs) + "\n"
    proc = subprocess.run(
        [str(bin_path)],
        input=payload,
        text=True,
        encoding="utf-8",
        capture_output=True,
        check=True,
    )
    lines = [ln for ln in proc.stdout.strip().splitlines() if ln]
    assert len(lines) == 5, f"expected 5 JSON-RPC responses, got {len(lines)}: {lines}"

    r_init, r_ping, r_list, r_status, r_guard = [json.loads(ln) for ln in lines]

    assert r_init["result"]["protocolVersion"] == "2025-03-26", r_init
    assert r_init["result"]["serverInfo"]["name"] == "computer-use", r_init
    assert r_init["result"]["serverInfo"]["version"] == args.expected_version, r_init
    assert isinstance(r_ping["result"], dict), r_ping

    tools = {t["name"]: t for t in r_list["result"]["tools"]}
    expected_tools = {
        "cu_status",
        "cu_ui_tree",
        "cu_find_text",
        "cu_screenshot",
        "cu_act",
        "cu_read_element",
        "cu_clipboard",
        "cu_window",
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

    print(f"SMOKE_OK version={args.expected_version} tools={len(tools)} binary={bin_path}")

    # 4. Strict background mode contract
    env = os.environ.copy()
    env["AG_CU_INPUT_MODE"] = "background"
    bg_reqs = [
        {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-03-26"}},
        {"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "cu_status", "arguments": {"include_windows": False}}},
        {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "cu_act", "arguments": {"type": "drag"}}},
    ]
    bg_payload = "\n".join(json.dumps(r) for r in bg_reqs) + "\n"
    bg_proc = subprocess.run(
        [str(bin_path)],
        input=bg_payload,
        text=True,
        encoding="utf-8",
        capture_output=True,
        check=True,
        env=env,
    )
    bg_lines = [json.loads(ln) for ln in bg_proc.stdout.strip().splitlines() if ln]
    assert "input_mode: background" in bg_lines[1]["result"]["content"][0]["text"], bg_lines[1]
    assert bg_lines[2]["result"]["isError"] is True, bg_lines[2]
    assert "foreground interaction" in bg_lines[2]["result"]["content"][0]["text"], bg_lines[2]
    print("STRICT_BG_SMOKE_OK")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
