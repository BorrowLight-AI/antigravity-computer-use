# Contributing to Antigravity Computer Use

Thank you for contributing. Antigravity Computer Use is a zero-dependency native macOS MCP server and Antigravity plugin focused on ultra-low latency, accuracy, low token traffic, and minimal footprint.

## Requirements

- macOS 13.0+ (Apple Silicon or Intel)
- Swift 5.10+ / Xcode Command Line Tools (`xcode-select --install`; full Xcode is **not** required)
- Python 3 and `jq` (for smoke verification and packaging scripts)

## Local development

```bash
# Run the zero-XCTest behavior suite (12 TDD slices)
swift run ag-cu-tests

# Build a Universal2 (arm64 + x86_64) release binary
./scripts/build.sh --universal

# Run the MCP stdio smoke suite
./scripts/smoke-mcp.sh
```

## Development workflow

- **Vertical-slice TDD**: Add a behavior test in `Sources/ag-cu-tests/main.swift` via public interfaces (`MCPServer.handleRequestObject`, `ScreenEngine`, `OCREngine`, `AXEngine`, `InputEngine`, `ElementStore`, `SafetyGuard`), confirm RED, implement the minimal change, confirm GREEN, then refactor.
- **Zero external dependencies**: Keep `Package.swift` free of third-party Swift packages and external CLI/runtime dependencies.
- **macOS 13.0+ compatibility**: Guard macOS 14+ APIs (such as `SCScreenshotManager`) behind `#available(macOS 14.0, *)` with working macOS 13 fallbacks.
- **Keep `rules/AGENTS.md` tiny**: Always-on plugin rules consume prompt budget on every turn; keep detailed workflows inside `skills/computer-use/SKILL.md`.

## Pull requests

Keep changes focused, preserve existing comments/behavior outside your scope, update documentation when tool schemas or defaults change, and list the local verification commands you ran.
