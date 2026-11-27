#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_DIR="$ROOT_DIR/dist"
TAG=""

while [ "$#" -gt 0 ]; do
  case "$1" in
    --tag)
      TAG="${2:?--tag requires a value}"
      shift 2
      ;;
    --out-dir)
      OUT_DIR="${2:?--out-dir requires a path}"
      shift 2
      ;;
    *)
      echo "Unknown option: $1" >&2
      echo "Usage: $0 [--tag vX.Y.Z] [--out-dir <dir>]" >&2
      exit 1
      ;;
  esac
done

VERSION="$(jq -r '.version' "$ROOT_DIR/plugin.json")"
if [ -n "$TAG" ]; then
  TAG_VER="${TAG#v}"
  if [ "$TAG_VER" != "$VERSION" ]; then
    echo "Tag version '$TAG_VER' does not match plugin.json version '$VERSION'." >&2
    exit 1
  fi
fi

"$ROOT_DIR/scripts/build.sh" --universal

ARCH_INFO="$(file "$ROOT_DIR/bin/ag-cu-mcp")"
printf '%s\n' "$ARCH_INFO" | grep -q 'arm64'
printf '%s\n' "$ARCH_INFO" | grep -q 'x86_64'

BUNDLE_NAME="antigravity-computer-use-${VERSION}-macos-universal"
STAGE_ROOT="$(mktemp -d)"
trap 'rm -rf "$STAGE_ROOT"' EXIT

BUNDLE_DIR="$STAGE_ROOT/$BUNDLE_NAME"
mkdir -p "$BUNDLE_DIR/bin" "$BUNDLE_DIR/rules" "$BUNDLE_DIR/skills/computer-use" "$BUNDLE_DIR/hooks"

cp -f "$ROOT_DIR/plugin.json" "$BUNDLE_DIR/plugin.json"
cp -f "$ROOT_DIR/rules/AGENTS.md" "$BUNDLE_DIR/rules/AGENTS.md"
cp -f "$ROOT_DIR/skills/computer-use/SKILL.md" "$BUNDLE_DIR/skills/computer-use/SKILL.md"
cp -f "$ROOT_DIR/hooks.json" "$BUNDLE_DIR/hooks.json"
cp -f "$ROOT_DIR/hooks/safety-guard.sh" "$BUNDLE_DIR/hooks/safety-guard.sh"
cp -f "$ROOT_DIR/LICENSE" "$BUNDLE_DIR/LICENSE"
cp -f "$ROOT_DIR/README.md" "$BUNDLE_DIR/README.md"
cp -f "$ROOT_DIR/README.zh-CN.md" "$BUNDLE_DIR/README.zh-CN.md"
cp -f "$ROOT_DIR/bin/ag-cu-mcp" "$BUNDLE_DIR/bin/ag-cu-mcp"
chmod +x "$BUNDLE_DIR/bin/ag-cu-mcp" "$BUNDLE_DIR/hooks/safety-guard.sh"

cat > "$BUNDLE_DIR/install.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

BUNDLE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PLUGIN_DIR="${ANTIGRAVITY_PLUGIN_DIR:-$HOME/.gemini/config/plugins/computer-use}"
CHECK_ONLY=0

while [ "$#" -gt 0 ]; do
  case "$1" in
    --check)
      CHECK_ONLY=1
      shift
      ;;
    --plugin-dir)
      PLUGIN_DIR="${2:?--plugin-dir requires a path}"
      shift 2
      ;;
    *)
      echo "Unknown option: $1" >&2
      echo "Usage: $0 [--check] [--plugin-dir <dir>]" >&2
      exit 1
      ;;
  esac
done

for required in plugin.json rules/AGENTS.md skills/computer-use/SKILL.md hooks.json hooks/safety-guard.sh bin/ag-cu-mcp; do
  if [ ! -e "$BUNDLE_DIR/$required" ]; then
    echo "Bundle missing required file: $required" >&2
    exit 1
  fi
done

VERSION="$(python3 -c "import json,sys; print(json.load(open(sys.argv[1]))['version'])" "$BUNDLE_DIR/plugin.json")"
BIN_HASH="$(shasum -a 256 "$BUNDLE_DIR/bin/ag-cu-mcp" | awk '{print substr($1, 1, 8)}')"
BIN_NAME="ag-cu-mcp-${VERSION}-${BIN_HASH}"

ACTUAL_VER="$("$BUNDLE_DIR/bin/ag-cu-mcp" --version)"
if [ "$ACTUAL_VER" != "ag-cu-mcp $VERSION" ]; then
  echo "Binary version mismatch: expected 'ag-cu-mcp $VERSION', got '$ACTUAL_VER'" >&2
  exit 1
fi

if [ "$CHECK_ONLY" -eq 1 ]; then
  echo "BUNDLE_CHECK_OK version=$VERSION dir=$BUNDLE_DIR"
  exit 0
fi

mkdir -p "$PLUGIN_DIR/bin" "$PLUGIN_DIR/rules" "$PLUGIN_DIR/skills/computer-use" "$PLUGIN_DIR/hooks"
cp -f "$BUNDLE_DIR/plugin.json" "$PLUGIN_DIR/plugin.json"
cp -f "$BUNDLE_DIR/rules/AGENTS.md" "$PLUGIN_DIR/rules/AGENTS.md"
cp -f "$BUNDLE_DIR/skills/computer-use/SKILL.md" "$PLUGIN_DIR/skills/computer-use/SKILL.md"
cp -f "$BUNDLE_DIR/hooks.json" "$PLUGIN_DIR/hooks.json"
cp -f "$BUNDLE_DIR/hooks/safety-guard.sh" "$PLUGIN_DIR/hooks/safety-guard.sh"
cp -f "$BUNDLE_DIR/README.md" "$PLUGIN_DIR/README.md"

TMP_BIN="$PLUGIN_DIR/bin/.${BIN_NAME}.tmp.$$"
cp -f "$BUNDLE_DIR/bin/ag-cu-mcp" "$TMP_BIN"
chmod +x "$TMP_BIN" "$PLUGIN_DIR/hooks/safety-guard.sh"
mv -f "$TMP_BIN" "$PLUGIN_DIR/bin/$BIN_NAME"

cat > "$PLUGIN_DIR/mcp_config.json" <<JSON
{
  "mcpServers": {
    "computer-use": {
      "command": "$PLUGIN_DIR/bin/$BIN_NAME"
    }
  }
}
JSON

for old_bin in "$PLUGIN_DIR/bin"/ag-cu-mcp*; do
  [ -e "$old_bin" ] || continue
  base_name="$(basename "$old_bin")"
  [ "$base_name" = "$BIN_NAME" ] && continue
  if ! pgrep -f "$old_bin" >/dev/null 2>&1; then
    rm -f "$old_bin"
  fi
done

echo "Installed computer-use v$VERSION to $PLUGIN_DIR"
EOF
chmod +x "$BUNDLE_DIR/install.sh"

mkdir -p "$OUT_DIR"
OUT_ABS="$(cd "$OUT_DIR" && pwd)"

TAR_NAME="${BUNDLE_NAME}.tar.gz"
ZIP_NAME="${BUNDLE_NAME}.zip"

rm -f "$OUT_ABS/$TAR_NAME" "$OUT_ABS/$ZIP_NAME" "$OUT_ABS/SHA256SUMS"
tar -C "$STAGE_ROOT" -czf "$OUT_ABS/$TAR_NAME" "$BUNDLE_NAME"
(cd "$STAGE_ROOT" && ditto -c -k --sequesterRsrc --keepParent "$BUNDLE_NAME" "$OUT_ABS/$ZIP_NAME")
(cd "$OUT_ABS" && shasum -a 256 "$TAR_NAME" "$ZIP_NAME" > SHA256SUMS)

echo "Packaged release artifacts in $OUT_ABS:"
ls -lh "$OUT_ABS"
cat "$OUT_ABS/SHA256SUMS"
