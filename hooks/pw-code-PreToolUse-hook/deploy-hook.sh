#!/bin/bash
#==============================
# Deploy the pw code PreToolUse hook
# based on the instructions
# in README-hook.md.
# Run from this directory.
#==============================
set -euo pipefail

HOOK_DIR="$HOME/.config/agents/hooks"
SETTINGS="$HOME/.config/agents/settings.json"
PW_SETTINGS="$HOME/.config/pw/code.json"

# Install the PW CLI only if it's missing (it is
# pre-installed on PW user workspaces and clusters).
if ! command -v pw >/dev/null 2>&1; then
  echo "pw not found; installing the PW CLI to ~/.local/bin"
  curl -fsSL https://activate.parallel.works/cli/install.sh | bash
fi

# Copy the gate script.
mkdir -p "$HOOK_DIR"
cp -iv require-approval.sh "$HOOK_DIR/require-approval.sh"
chmod +x "$HOOK_DIR/require-approval.sh"

# Add the hook to the vendor-neutral user settings file.
# pw code always reads hooks live from this file, even
# after ~/.config/pw/code.json has been seeded from it.
if [[ ! -f "$SETTINGS" ]]; then
  echo "Creating $SETTINGS from settings-hook-snippet.json"
  cp -v settings-hook-snippet.json "$SETTINGS"
elif grep -q 'require-approval.sh' "$SETTINGS"; then
  echo "$SETTINGS already references require-approval.sh; leaving it unchanged."
elif command -v jq >/dev/null 2>&1; then
  backup="$SETTINGS.bak.$(date +%Y%m%d%H%M%S)"
  cp -v "$SETTINGS" "$backup"
  # Append our matcher group to any existing PreToolUse
  # list rather than overwriting it.
  jq --slurpfile s settings-hook-snippet.json \
    '.hooks.PreToolUse = ((.hooks.PreToolUse // []) + $s[0].hooks.PreToolUse)' \
    "$backup" > "$SETTINGS"
  echo "Merged hook into $SETTINGS (backup: $backup)"
else
  echo "ERROR: $SETTINGS exists and jq is not installed." >&2
  echo "Merge settings-hook-snippet.json into it by hand, then rerun." >&2
  exit 1
fi

# Hooks are additive across files, so the same hook in
# code.json would run twice. Warn if that's the case.
if [[ -f "$PW_SETTINGS" ]] && grep -q 'require-approval.sh' "$PW_SETTINGS"; then
  echo "WARNING: $PW_SETTINGS also references require-approval.sh." >&2
  echo "The gate will run twice. Remove it from one of the two files." >&2
fi

echo
echo "Done. In a running pw code session, run /hooks reload, then /hooks to verify."
