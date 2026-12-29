#!/usr/bin/env bash
#
# claude-island-dismiss-hook.sh — tears down a stale Dynamic Island prompt.
#
# Claude Code shows its in-terminal permission prompt alongside our island.
# If you answer in the terminal, nothing tells the island — it hangs at the
# notch until its timeout. But any later lifecycle event from the SAME
# terminal session (an approved tool finishing, you submitting a prompt,
# Claude ending its turn) proves that request was resolved out-of-band, so
# kill that session's active island. Keyed by tty; other terminals' islands
# are untouched.
#
# Codex: register the same command in ~/.codex/hooks.json for PostToolUse,
# UserPromptSubmit, Stop and Interrupt (a denied prompt interrupts the turn).
#
# Wire it up in ~/.claude/settings.json alongside the permission hook:
#   "PostToolUse":      [ { "hooks": [ { "type": "command", "command": "~/bin/claude-island-dismiss-hook.sh" } ] } ]
#   "UserPromptSubmit": [ { "hooks": [ { "type": "command", "command": "~/bin/claude-island-dismiss-hook.sh" } ] } ]
#   "Stop":             [ { "hooks": [ { "type": "command", "command": "~/bin/claude-island-dismiss-hook.sh" } ] } ]

set -uo pipefail

SUDOOR_STATE_DIR="${SUDOOR_STATE_DIR:-$HOME/.island}"

maybe_flock() { command -v flock >/dev/null 2>&1 && flock "$@" 2>/dev/null || true; }

# Hooks are spawned detached (no controlling tty) — walk up the process tree
# to the ancestor (Claude Code, running in the terminal) that carries it.
# Mirrors detect_tty in claude-permission-hook.sh.
detect_tty() {
  local pid=$$ t
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12; do
    t="$(ps -o tty= -p "$pid" 2>/dev/null | tr -d '[:space:]')"
    case "$t" in ttys*) printf '%s' "$t"; return 0 ;; esac
    pid="$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d '[:space:]')"
    case "$pid" in ""|0|1) return 1 ;; esac
  done
  return 1
}

SESSION_KEY="${SUDOOR_SESSION_KEY:-$(detect_tty || true)}"
[ -n "$SESSION_KEY" ] || exit 0

active_pid_file="$SUDOOR_STATE_DIR/active/${SESSION_KEY}.pid"
active_lock="$SUDOOR_STATE_DIR/active/${SESSION_KEY}.lock"
[ -f "$active_pid_file" ] || exit 0

# PostToolUse fires for every tool, including parallel calls that never asked
# for permission. Only a PostToolUse for the SAME request the island is
# showing proves it was answered in the terminal. UserPromptSubmit and Stop
# always end the turn, so they dismiss unconditionally.
input="$(cat 2>/dev/null || true)"
active_sig="$(cat "$SUDOOR_STATE_DIR/active/${SESSION_KEY}.sig" 2>/dev/null || true)"
if [ -n "$active_sig" ] && [ -n "$input" ]; then
  this_sig="$(printf '%s' "$input" | /usr/bin/python3 -c 'import hashlib, json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(0)
if d.get("hook_event_name") != "PostToolUse":
    sys.exit(0)
ti = d.get("tool_input") if isinstance(d.get("tool_input"), dict) else {}
if isinstance(ti.get("command"), str):
    ti = {"command": ti["command"]}   # same rule as request_sig in the permission hook
tool = str(d.get("tool_name") or "")
print(hashlib.sha1((tool + "\0" + json.dumps(ti, sort_keys=True)).encode()).hexdigest())' 2>/dev/null || true)"
  [ -n "$this_sig" ] && [ "$this_sig" != "$active_sig" ] && exit 0
fi

(
  maybe_flock 9
  pid="$(cat "$active_pid_file" 2>/dev/null || true)"
  case "$pid" in
    ''|*[!0-9]*) : ;;
    *) if ps -p "$pid" -o command= 2>/dev/null | grep -qE '[/ ]island-prompt'; then
         kill -TERM "$pid" 2>/dev/null || true
       fi ;;
  esac
) 9>"$active_lock" 2>/dev/null || true

exit 0
