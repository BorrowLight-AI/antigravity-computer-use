# Development Guide

> Current native implementation targets **macOS 13.0+** (`Swift 5.10`); future **Windows** backend implementations will share the same `cu_*` MCP schemas and smoke contracts.

## Repository Structure

```text
├── Package.swift                 # Swift 5.10 manifest, macOS 13.0+, zero external deps
├── Sources/
│   ├── CuCore/                   # Core library (MCPServer, AX/OCR/Screen/Input engines, UserActivityGuard, VirtualCursorOverlay, SafetyGuard)
│   ├── ag-cu-mcp/main.swift      # Thin stdio MCP binary + AppKit accessory overlay entrypoint
│   └── ag-cu-tests/main.swift    # Zero-XCTest behavior test suite (29 tests)
├── plugin.json                   # Antigravity plugin manifest
├── mcp_config.json               # Plugin-relative MCP launch configuration
├── rules/AGENTS.md               # Minimal always-on routing rules
├── skills/computer-use/SKILL.md  # Progressive SOP & inline tool cheat-sheet
├── hooks.json & hooks/           # Optional PreToolUse audit hook (disabled by default)
├── scripts/
│   ├── build.sh                  # Native or --universal release build
│   ├── install.sh                # Atomic versioned local plugin installer
│   ├── smoke-mcp.sh              # End-to-end MCP stdio contract & SafetyGuard smoke test
│   └── package.sh                # Self-contained release archive builder (.tar.gz/.zip + SHA256SUMS)
└── .github/workflows/            # CI & Release pipelines
```

## Running Tests

No full Xcode installation is required; the test suite compiles and runs with standard Xcode Command Line Tools:

```bash
swift run ag-cu-tests
```

## Building

```bash
# Native host architecture
./scripts/build.sh

# Universal2 (arm64 + x86_64)
./scripts/build.sh --universal
```

Note: In Command Line Tools-only environments without `xcbuild`, `scripts/build.sh --universal` automatically builds `arm64` and `x86_64` separately and combines them with `lipo` while preserving the clean `linker-signed` ad-hoc signature.

## Smoke Verification & Release Packaging

```bash
# Verify CLI flags, MCP handshake, 8 tool schemas, cu_status, and SafetyGuard
./scripts/smoke-mcp.sh

# Produce release archives and checksums in dist/
./scripts/package.sh --tag v0.1.0
```

## CI & Release Pipelines

- **CI (`.github/workflows/ci.yml`)**: Runs on `push`/`pull_request` to `main` on `macos-15`. Validates JSON manifests, runs `swift run ag-cu-tests`, builds Universal2, runs `./scripts/smoke-mcp.sh`, and verifies `./scripts/package.sh` + archive checksums + `./install.sh --check`.
- **Release (`.github/workflows/release.yml`)**: Triggered on tags matching `v*`. Packages Universal2 archives on `macos-15`, validates checksums and space-containing install paths in a clean downstream job, and publishes `.tar.gz`, `.zip`, and `SHA256SUMS` to GitHub Releases.
