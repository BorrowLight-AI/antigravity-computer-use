# Development Guide

> Native implementations target **macOS 13.0+** (`Swift 5.10` in `Sources/`) and **Windows 10/11** (`Rust` in `windows/`), sharing the exact same `cu_*` MCP schemas and cross-platform `scripts/smoke-mcp.py` contract.

## Repository Structure

```text
├── Package.swift                 # macOS Swift 5.10 manifest, zero external deps
├── Sources/                      # macOS native implementation + 29 tests
├── windows/                      # Windows native Rust implementation (Cargo + windows-rs)
│   ├── Cargo.toml
│   └── src/                      # MCPServer, UIA/OCR/Screen/Input engines, hooks, overlay, unit tests
├── plugin.json                   # Antigravity plugin manifest
├── mcp_config.json               # Plugin-relative MCP launch configuration
├── rules/AGENTS.md               # Minimal always-on routing rules
├── skills/computer-use/SKILL.md  # Progressive SOP & inline tool cheat-sheet
├── hooks.json & hooks/           # Optional PreToolUse audit hooks (.sh + .ps1, disabled by default)
├── scripts/
│   ├── build.sh / build.ps1      # Native release builds (macOS Universal2 / Windows x64)
│   ├── install.sh / install.ps1  # Atomic versioned local plugin installers
│   ├── smoke-mcp.sh / smoke-mcp.py # Cross-platform MCP stdio contract & SafetyGuard smoke tests
│   └── package.sh / package.ps1  # Release archive builders + SHA256SUMS
└── .github/workflows/            # CI & Release pipelines (macOS + Windows)
```

## Running Tests

- **macOS**: `swift run ag-cu-tests`
- **Windows**: `cargo test --manifest-path windows/Cargo.toml`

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
./scripts/package.sh --tag v0.2.0
```

## CI & Release Pipelines

- **CI (`.github/workflows/ci.yml`)**: Runs on `push`/`pull_request` to `main` on `macos-15`. Validates JSON manifests, runs `swift run ag-cu-tests`, builds Universal2, runs `./scripts/smoke-mcp.sh`, and verifies `./scripts/package.sh` + archive checksums + `./install.sh --check`.
- **Release (`.github/workflows/release.yml`)**: Triggered on tags matching `v*`. Packages Universal2 archives on `macos-15`, validates checksums and space-containing install paths in a clean downstream job, and publishes `.tar.gz`, `.zip`, and `SHA256SUMS` to GitHub Releases.
