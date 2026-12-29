#!/usr/bin/env bash
set -euo pipefail
umask 077

export SUDOOR_AGENT=codex

in="$(cat)"
LOG_DIR="${SUDOOR_STATE_DIR:-$HOME/.island}"
HOOK="${SUDOOR_HOOK:-$HOME/bin/claude-permission-hook.sh}"
mkdir -p "$LOG_DIR" 2>/dev/null || true

rotate_log() {
  local file="$1" max="${2:-5000}"
  [ -f "$file" ] || return 0
  local n
  n="$(wc -l < "$file" 2>/dev/null | tr -d '[:space:]')"
  case "$n" in ''|*[!0-9]*) return 0 ;; esac
  [ "$n" -le "$max" ] && return 0
  tail -n "$max" "$file" > "${file}.rotate.tmp" 2>/dev/null && mv "${file}.rotate.tmp" "$file"
}

# Raw request logging captures full commands (and any secrets in them); it
# is a debugging aid, so it is opt-in.
raw_log() {
  [ "${SUDOOR_CODEX_RAW_LOG:-0}" = "1" ] || return 0
  rotate_log "$LOG_DIR/codex-raw.log"
  { printf '%s\n' "$1"; } >> "$LOG_DIR/codex-raw.log" 2>/dev/null || true
}
raw_log "--- $(date '+%T') IN ---"$'\n'"$in"

# Codex cannot show its native terminal approval UI until this PermissionRequest
# hook defers. Native-prompt mode therefore launches a persistent,
# actionable Island and returns immediately so both surfaces appear together;
# Island clicks relay to the native prompt. Set SUDOOR_NATIVE_PROMPT=0 to
# restore hook-owned Allow/Deny decisions.
claude_out="$(printf '%s' "$in" | \
  SUDOOR_NATIVE_PROMPT="${SUDOOR_NATIVE_PROMPT:-1}" \
  CLAUDE_PERMISSION_TIMEOUT="${CLAUDE_PERMISSION_TIMEOUT:-25}" \
  "$HOOK")" || claude_out=""   # a failing hook defers to Codex below
behavior="$(printf '%s' "$claude_out" | /usr/bin/python3 -c 'import json,sys
try:
    print(json.load(sys.stdin).get("hookSpecificOutput", {}).get("decision", {}).get("behavior", ""))
except Exception:
    print("")' 2>/dev/null || true)"

# PermissionRequest uses decision.behavior. Omit the decision entirely when
# the terminal owns the prompt, including on errors or unknown responses.
case "$behavior" in
  allow)
    out='{"systemMessage":"Agentbar allowed this permission request.","hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"allow"}}}'
    ;;
  deny)
    out='{"systemMessage":"Agentbar denied this permission request.","hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"deny","message":"Denied from Agentbar"}}}'
    ;;
  *)
    out='{"systemMessage":"Agentbar opened this permission request in the terminal."}'
    ;;
esac

raw_log "--- OUT ---"$'\n'"$out"
printf '%s' "$out"
