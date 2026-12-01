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

python3 "$ROOT_DIR/scripts/smoke-mcp.py" --bin "$BIN_PATH" --expected-version "$EXPECTED_VERSION"

codesign --verify --all-architectures "$BIN_PATH"
CODESIGN_INFO="$(codesign -dvvv "$BIN_PATH" 2>&1)"
if ! printf '%s\n' "$CODESIGN_INFO" | grep -q '^Identifier=ag-cu-mcp$'; then
  echo "Unexpected codesign Identifier (expected exact 'Identifier=ag-cu-mcp'):" >&2
  printf '%s\n' "$CODESIGN_INFO" | grep -E 'Identifier|CodeDirectory' >&2
  exit 1
fi
