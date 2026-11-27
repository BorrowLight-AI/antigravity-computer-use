#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PLUGIN_DIR="${ANTIGRAVITY_PLUGIN_DIR:-$HOME/.gemini/config/plugins/computer-use}"
VERSION="$(jq -r '.version // "0.1.0"' "$ROOT_DIR/plugin.json")"

"$ROOT_DIR/scripts/build.sh" "$@"

BIN_HASH="$(shasum -a 256 "$ROOT_DIR/bin/ag-cu-mcp" | awk '{print substr($1, 1, 8)}')"
BIN_NAME="ag-cu-mcp-${VERSION}-${BIN_HASH}"

echo "Installing plugin v$VERSION to $PLUGIN_DIR..."
mkdir -p "$PLUGIN_DIR/bin" "$PLUGIN_DIR/rules" "$PLUGIN_DIR/skills/computer-use" "$PLUGIN_DIR/hooks"

cp -f "$ROOT_DIR/plugin.json" "$PLUGIN_DIR/plugin.json"
cp -f "$ROOT_DIR/rules/AGENTS.md" "$PLUGIN_DIR/rules/AGENTS.md"
cp -f "$ROOT_DIR/skills/computer-use/SKILL.md" "$PLUGIN_DIR/skills/computer-use/SKILL.md"
cp -f "$ROOT_DIR/hooks.json" "$PLUGIN_DIR/hooks.json"
cp -f "$ROOT_DIR/hooks/safety-guard.sh" "$PLUGIN_DIR/hooks/safety-guard.sh"
cp -f "$ROOT_DIR/README.md" "$PLUGIN_DIR/README.md"

TMP_BIN="$PLUGIN_DIR/bin/.${BIN_NAME}.tmp.$$"
cp -f "$ROOT_DIR/bin/ag-cu-mcp" "$TMP_BIN"
chmod +x "$TMP_BIN" "$PLUGIN_DIR/hooks/safety-guard.sh"
mv -f "$TMP_BIN" "$PLUGIN_DIR/bin/$BIN_NAME"

cat > "$PLUGIN_DIR/mcp_config.json" <<EOF
{
  "mcpServers": {
    "computer-use": {
      "command": "$PLUGIN_DIR/bin/$BIN_NAME"
    }
  }
}
EOF

# Clean up unreferenced legacy binaries safely (never delete binaries still held by active processes)
for old_bin in "$PLUGIN_DIR/bin"/ag-cu-mcp*; do
  [ -e "$old_bin" ] || continue
  base_name="$(basename "$old_bin")"
  if [ "$base_name" = "$BIN_NAME" ]; then
    continue
  fi
  if ! pgrep -f "$old_bin" >/dev/null 2>&1; then
    echo "Removing unused legacy binary: $base_name"
    rm -f "$old_bin"
  else
    echo "Keeping active legacy binary (still running in another session): $base_name"
  fi
done

echo "Installed successfully!"
ls -la "$PLUGIN_DIR" "$PLUGIN_DIR/bin"
