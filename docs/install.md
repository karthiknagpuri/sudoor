# Install

## Requirements
- macOS 13+ (Apple silicon), Xcode 26 or its command-line tools (Swift 6.2 or newer), Python 3 (ships with the CLT).
- Claude Code with `PermissionRequest` hook support (or Codex CLI with hook support).

## 1. Build & install

```sh
./Scripts/install.sh
```

This compiles the package, assembles `~/Applications/Agentbar.app` (ad-hoc signed), installs hooks to `~/bin/claude-permission-hook.sh` and `~/bin/sudoor-codex-hook.sh`, and launches the app.

## 2. Register the hook

Add this to `~/.claude/settings.json` (merge with any existing `hooks`):

```json
{
  "hooks": {
    "PermissionRequest": [
      { "hooks": [ { "type": "command", "command": "~/bin/claude-permission-hook.sh" } ] }
    ]
  }
}
```

## 3. Restart Claude Code

Hooks load at session start. Your next permission prompt drops out of the notch.

## Codex CLI

Merge this entry into `~/.codex/hooks.json`, keeping any other hooks.

```json
{
  "hooks": {
    "PermissionRequest": [
      { "hooks": [ { "type": "command", "command": "~/bin/sudoor-codex-hook.sh" } ] }
    ],
    "PostToolUse": [
      { "hooks": [ { "type": "command", "command": "~/bin/claude-island-dismiss-hook.sh" } ] }
    ],
    "UserPromptSubmit": [
      { "hooks": [ { "type": "command", "command": "~/bin/claude-island-dismiss-hook.sh" } ] }
    ],
    "Stop": [
      { "hooks": [ { "type": "command", "command": "~/bin/claude-island-dismiss-hook.sh" } ] }
    ],
    "Interrupt": [
      { "hooks": [ { "type": "command", "command": "~/bin/claude-island-dismiss-hook.sh" } ] }
    ]
  }
}
```

Open a new Codex CLI session and run `/hooks` to review and trust each Agentbar command. Codex skips untrusted hooks. The dismiss hook closes the notch prompt once you answer in the terminal. See the [Codex hooks guide](https://developers.openai.com/codex/hooks/).

By default, Agentbar shows the notch and leaves the terminal prompt active. The adapter omits the decision when deferring to Codex. Explicit decisions use `hookSpecificOutput.decision.behavior` with `allow` or `deny`.

## 4. Grant permissions (one-time)

The first prompt in each terminal triggers a macOS permission dialog:
- **Terminal / iTerm** → "Terminal wants to control …" (Automation). Approve it.
- **Cursor / VS Code** → an Accessibility prompt. Approve it (or minimize silently no-ops).

## Configuration

- Toggle **Show requesting terminal** from the menu bar — controls whether the hook raises/minimizes the requesting window. The permission queue and menu bar blink dot always show pending prompts.
- Toggle **Start at Login** to register or remove the login item (opt-in; not enabled automatically).
- Optional menu bar features (GitHub heatmap, research tips, X followers, bookmarks) may call external APIs when configured. X API bearer tokens are stored in the Keychain.
- `CLAUDE_PERMISSION_TIMEOUT` (default 30) — seconds before the island defers to the CLI prompt.
- `ISLAND_PROMPT` — override the path to the `island-prompt` binary.

## Activity and daily limits

The bundled monitor reads local JSONL files under `~/.claude/projects` and `~/.codex/sessions`. It checks for appended lines every three seconds and discovers new files every six seconds. The menu shows sessions active in the past week, with an idle fallback after 15 minutes without a new event. It cannot infer the status of an unlogged terminal. Resume opens the exact UUID in the original working directory in Terminal. Activity data stays in `~/.island/monitor/status.json`. The snapshot contains identifiers, working directories, timestamps, counts and status. It omits command and message bodies. Permission delivery receipts expire after a day.

In **Daily Limits → Set Daily Limits**, enter a token limit, a USD limit or both. For USD, enter your blended price per million total tokens for each provider. Cached tokens count toward usage. These are local estimates and can differ from invoices or subscription quotas. Alerts reset at local midnight. Setting a limit alone enables alerts.

For optional blocking, merge this entry into the `hooks` object in each selected CLI’s settings file (`~/.codex/hooks.json` or `~/.claude/settings.json`). Append to existing groups, preserving the Claude dismissal hook.

```json
{
  "UserPromptSubmit": [
    { "hooks": [ { "type": "command", "command": "~/bin/agentbar-limit" } ] }
  ]
}
```

Restart the CLI and review the command in Codex `/hooks`. Then select **Block new prompts** in Daily Limits. Verify each provider’s guard status in the menu. See [Codex hooks](https://developers.openai.com/codex/hooks/) and [Claude hooks](https://code.claude.com/docs/en/hooks). The guard checks the most recent snapshot before a new prompt. It allows submissions if data is absent, over 90 seconds old, or from another day. In-flight work continues and concurrent requests can exceed the limit.

**Test Notch Display** tests the helper only. For a live request, check the provider’s last display receipt. Review any Codex trust warnings in the affected CLI session, including when project settings differ from user settings.

## Uninstall

```sh
launchctl bootout gui/$(id -u)/com.sudoor.app 2>/dev/null   # remove login item
rm -rf ~/Applications/Agentbar.app ~/Applications/sudoor.app ~/bin/claude-permission-hook.sh ~/bin/sudoor-codex-hook.sh ~/bin/agentbar-limit ~/.island
```
Remove only the Agentbar hook entries from `~/.claude/settings.json` and `~/.codex/hooks.json`.
