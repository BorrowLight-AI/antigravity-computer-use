#!/bin/sh
# Optional PreToolUse hook for computer-use actions.
# Enabled only when hooks.json "enabled" is set to true.
set -eu

PAYLOAD="$(cat)"

# Example policy: prompt user confirmation for destructive hotkeys or window close
if printf '%s' "$PAYLOAD" | grep -qiE '"key"[[:space:]]*:[[:space:]]*"cmd\+(q|shift\+delete|opt\+esc|option\+esc)"|"action"[[:space:]]*:[[:space:]]*"close"'; then
  printf '{"decision":"ask","reason":"Computer Use requested a potentially destructive desktop action."}\n'
  exit 0
fi

printf '{"decision":"allow"}\n'
