#!/usr/bin/env bash
# Build + install Agentbar: the app to ~/Applications and the hook to ~/bin.
set -euo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"

# 1. Build the app bundle.
bash "$REPO/Scripts/build.sh"

# 2. Install the Claude Code permission hook.
mkdir -p "$HOME/bin"
install -m 755 "$REPO/hooks/agentbar-limit" "$HOME/bin/agentbar-limit"
cp "$REPO/hooks/claude-permission-hook.sh" "$HOME/bin/claude-permission-hook.sh"
chmod +x "$HOME/bin/claude-permission-hook.sh"
cp "$REPO/hooks/sudoor-codex-hook.sh" "$HOME/bin/sudoor-codex-hook.sh"
chmod +x "$HOME/bin/sudoor-codex-hook.sh"
cp "$REPO/hooks/claude-island-dismiss-hook.sh" "$HOME/bin/claude-island-dismiss-hook.sh"
chmod +x "$HOME/bin/claude-island-dismiss-hook.sh"
echo "==> hooks installed: ~/bin/claude-permission-hook.sh, ~/bin/claude-island-dismiss-hook.sh, ~/bin/sudoor-codex-hook.sh"

# 3. Launch (registers the SMAppService login item on first run).
open "$HOME/Applications/Agentbar.app"

cat <<'NOTE'

==> Almost done. Add this to ~/.claude/settings.json (merge with existing hooks):

  { "hooks": {
      "PermissionRequest": [
        { "hooks": [ { "type": "command",
            "command": "~/bin/claude-permission-hook.sh" } ] } ],
      "PostToolUse": [
        { "hooks": [ { "type": "command",
            "command": "~/bin/claude-island-dismiss-hook.sh" } ] } ],
      "UserPromptSubmit": [
        { "hooks": [ { "type": "command",
            "command": "~/bin/claude-island-dismiss-hook.sh" } ] } ],
      "Stop": [
        { "hooks": [ { "type": "command",
            "command": "~/bin/claude-island-dismiss-hook.sh" } ] } ] } }

For Codex CLI, merge this into ~/.codex/hooks.json and restart Codex.

  { "hooks": { "PermissionRequest": [
      { "hooks": [ { "type": "command",
          "command": "~/bin/sudoor-codex-hook.sh" } ] } ],
      "PostToolUse": [
        { "hooks": [ { "type": "command",
            "command": "~/bin/claude-island-dismiss-hook.sh" } ] } ],
      "UserPromptSubmit": [
        { "hooks": [ { "type": "command",
            "command": "~/bin/claude-island-dismiss-hook.sh" } ] } ],
      "Stop": [
        { "hooks": [ { "type": "command",
            "command": "~/bin/claude-island-dismiss-hook.sh" } ] } ],
      "Interrupt": [
        { "hooks": [ { "type": "command",
            "command": "~/bin/claude-island-dismiss-hook.sh" } ] } ] } }

Run /hooks in Codex to review and trust each Agentbar command.

Then restart Claude Code (hooks load at session start).
NOTE
