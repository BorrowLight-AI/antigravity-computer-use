#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

UNIVERSAL=0
for arg in "$@"; do
  case "$arg" in
    --universal) UNIVERSAL=1 ;;
    *)
      echo "Unknown option: $arg" >&2
      echo "Usage: $0 [--universal]" >&2
      exit 1
      ;;
  esac
done

mkdir -p "$ROOT_DIR/bin"

rm -f "$ROOT_DIR/bin/ag-cu-mcp"

if [ "$UNIVERSAL" -eq 1 ]; then
  echo "Building ag-cu-mcp (release universal2: arm64 + x86_64)..."
  if swift build -c release --arch arm64 --arch x86_64; then
    BIN_PATH="$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)/ag-cu-mcp"
    cp -f "$BIN_PATH" "$ROOT_DIR/bin/ag-cu-mcp"
  else
    echo "Single-command universal build failed; falling back to per-arch build + lipo..."
    swift build -c release --arch arm64
    ARM_BIN="$(swift build -c release --arch arm64 --show-bin-path)/ag-cu-mcp"
    swift build -c release --arch x86_64
    X86_BIN="$(swift build -c release --arch x86_64 --show-bin-path)/ag-cu-mcp"
    for slice in "$ARM_BIN" "$X86_BIN"; do
      if ! codesign --verify "$slice" >/dev/null 2>&1; then
        codesign --sign - --identifier ag-cu-mcp "$slice"
      fi
    done
    lipo -create -output "$ROOT_DIR/bin/ag-cu-mcp" "$ARM_BIN" "$X86_BIN"
  fi
else
  echo "Building ag-cu-mcp (release native)..."
  swift build -c release
  BIN_PATH="$(swift build -c release --show-bin-path)/ag-cu-mcp"
  cp -f "$BIN_PATH" "$ROOT_DIR/bin/ag-cu-mcp"
fi

chmod +x "$ROOT_DIR/bin/ag-cu-mcp"
if ! codesign --verify --all-architectures "$ROOT_DIR/bin/ag-cu-mcp" >/dev/null 2>&1; then
  codesign --force --sign - --identifier ag-cu-mcp "$ROOT_DIR/bin/ag-cu-mcp"
  codesign --verify --all-architectures "$ROOT_DIR/bin/ag-cu-mcp"
fi

echo "Built binary:"
ls -lh "$ROOT_DIR/bin/ag-cu-mcp"
file "$ROOT_DIR/bin/ag-cu-mcp"
