#!/usr/bin/env bash
# Contract test for hooks/sudoor-codex-hook.sh — the Codex adapter.
# This test stubs the underlying island hook (via SUDOOR_HOOK) so no GUI is needed.
set -uo pipefail
cd "$(dirname "$0")/.."
WRAP="hooks/sudoor-codex-hook.sh"
EVENT='{"hook_event_name":"PermissionRequest","tool_name":"Bash","tool_input":{"command":"ls"}}'
fails=0

echo "1. syntax"
bash -n "$WRAP" && echo "   ok" || { echo "   FAIL: syntax"; exit 1; }

# Stub the island hook to emit the real claude-permission-hook.sh output shape
# ({"hookSpecificOutput":{...,"decision":{"behavior":"<b>"}}}) for a given behavior.
run() { # $1 = allow|deny|"" (empty = defer)
  local stub state out
  stub="$(mktemp)"; state="$(mktemp -d)"
  if [ -n "$1" ]; then
    printf '#!/bin/sh\nprintf %s\n' \
      "'{\"hookSpecificOutput\":{\"hookEventName\":\"PermissionRequest\",\"decision\":{\"behavior\":\"$1\"}}}'" > "$stub"
  else
    printf '#!/bin/sh\ntrue\n' > "$stub"  # underlying hook defers (no output)
  fi
  chmod +x "$stub"
  out="$(printf '%s' "$EVENT" | SUDOOR_STATE_DIR="$state" SUDOOR_HOOK="$stub" bash "$WRAP")"
  rm -f "$stub"; rm -rf "$state"
  printf '%s' "$out"
}

native_mode() { # optional $1 overrides the adapter default
  local stub state marker
  stub="$(mktemp)"; state="$(mktemp -d)"; marker="$state/native-mode"
  printf '#!/bin/sh\nprintf "%%s" "${SUDOOR_NATIVE_PROMPT:-}" > "$SUDOOR_TEST_MARKER"\n' > "$stub"
  chmod +x "$stub"
  if [ "$#" -eq 0 ]; then
    printf '%s' "$EVENT" | SUDOOR_STATE_DIR="$state" SUDOOR_HOOK="$stub" \
      SUDOOR_TEST_MARKER="$marker" bash "$WRAP" >/dev/null
  else
    printf '%s' "$EVENT" | SUDOOR_STATE_DIR="$state" SUDOOR_HOOK="$stub" \
      SUDOOR_TEST_MARKER="$marker" SUDOOR_NATIVE_PROMPT="$1" bash "$WRAP" >/dev/null
  fi
  cat "$marker"
  rm -f "$stub"; rm -rf "$state"
}

# Validate output is a Codex-accepted PermissionRequest decision.
codex_decision() { # stdin = wrapper output; echoes allow|deny|defer|INVALID|EMPTY
  /usr/bin/python3 -c '
import json,sys
s=sys.stdin.read().strip()
if not s: print("EMPTY"); sys.exit(0)
try: o=json.loads(s)
except Exception: print("INVALID"); sys.exit(0)
if "hookSpecificOutput" not in o and set(o) == {"systemMessage"}:
    print("defer"); sys.exit(0)
hso=o.get("hookSpecificOutput", {})
if isinstance(hso,dict) and hso.get("hookEventName")=="PermissionRequest" and set(hso)=={"hookEventName","decision"}:
    d=hso["decision"]
    if isinstance(d,dict) and d.get("behavior") in ("allow","deny"):
        print(d["behavior"]); sys.exit(0)
print("INVALID")'
}

codex_message() { # stdin = wrapper output; echoes systemMessage
  /usr/bin/python3 -c '
import json,sys
try: print(json.load(sys.stdin).get("systemMessage", ""))
except Exception: print("")'
}

check() { # $1 desc, $2 actual, $3 expected
  if [ "$2" = "$3" ]; then echo "   ok: $1"
  else echo "   FAIL: $1 (expected '$3', got '$2')"; fails=$((fails+1)); fi
}

echo "2. codex decision contract"
check "allow -> decision.behavior allow" "$(run allow | codex_decision)" "allow"
check "deny  -> decision.behavior deny"  "$(run deny  | codex_decision)" "deny"
check "defer -> no decision"   "$(run ''    | codex_decision)" "defer"

check "unknown response -> no decision" "$(run unknown | codex_decision)" "defer"
check "failed hook -> no decision" "$(printf '%s' "$EVENT" | SUDOOR_HOOK=/usr/bin/false bash "$WRAP" | codex_decision)" "defer"

echo "3. terminal acknowledgement"
check "allow acknowledgement" "$(run allow | codex_message)" "Agentbar allowed this permission request."
check "deny acknowledgement"  "$(run deny  | codex_message)" "Agentbar denied this permission request."
check "terminal acknowledgement" "$(run '' | codex_message)" "Agentbar opened this permission request in the terminal."

echo "4. simultaneous prompt mode"
check "native terminal prompt enabled by default" "$(native_mode)" "1"
check "Island-owned decisions remain opt-in" "$(native_mode 0)" "0"

echo "5. detached permission panel"
state="$(mktemp -d)"
printf '%s' '{"showTerminal":false}' > "$state/config.json"
cat > "$state/panel" <<'STUB'
#!/usr/bin/python3
import os, sys
assert os.getpgrp() == os.getpid()
assert "--persist-after-parent" in sys.argv
assert "--relay-terminal" in sys.argv
open(os.environ["AGENTBAR_RECEIPT"] + ".shown", "w").close()
STUB
chmod +x "$state/panel"
result="$(printf '%s' "$EVENT" | SUDOOR_STATE_DIR="$state" SUDOOR_HOOK="$PWD/hooks/claude-permission-hook.sh" ISLAND_PROMPT="$state/panel" bash "$WRAP")"
check "native mode never decides" "$(printf '%s' "$result" | codex_decision)" "defer"
for _ in {1..40}; do
  compgen -G "$state/delivery/request.*.shown" >/dev/null && break
  sleep 0.05
done
check "detached helper confirmed display" "$(find "$state/delivery" -name '*.shown' | wc -l | tr -d ' ')" "1"
rm -rf "$state"

echo "6. answered in the terminal -> island dismissed"
# Codex's PermissionRequest tool_input carries a "description" that its
# PostToolUse omits; the dismiss hook must still recognise the same command.
dismiss_case() { # $1 desc, $2 lifecycle event json, $3 expected: gone|alive
  local state pid i got
  state="$(mktemp -d)"
  printf '%s' '{"showTerminal":false}' > "$state/config.json"
  cat > "$state/island-prompt" <<'STUB'
#!/usr/bin/python3
import time
time.sleep(5)
STUB
  chmod +x "$state/island-prompt"
  printf '%s' '{"hook_event_name":"PermissionRequest","tool_name":"Bash","tool_input":{"command":"npm test","description":"Run the tests?"},"cwd":"/tmp"}' |
    SUDOOR_STATE_DIR="$state" SUDOOR_SESSION_KEY=ttytest SUDOOR_TERMINAL_MIRROR=0 \
    SUDOOR_HOOK="$PWD/hooks/claude-permission-hook.sh" ISLAND_PROMPT="$state/island-prompt" bash "$WRAP" >/dev/null
  pid="$(cat "$state/active/ttytest.pid" 2>/dev/null)"
  /bin/sleep 0.3
  if [ -z "$pid" ] || ! kill -0 "$pid" 2>/dev/null; then
    check "$1" "island never started" "$3"; rm -rf "$state"; return
  fi
  printf '%s' "$2" | SUDOOR_STATE_DIR="$state" SUDOOR_SESSION_KEY=ttytest bash hooks/claude-island-dismiss-hook.sh
  got=alive
  for i in {1..20}; do kill -0 "$pid" 2>/dev/null || { got=gone; break; }; /bin/sleep 0.05; done
  check "$1" "$got" "$3"
  kill -TERM "$pid" 2>/dev/null || true
  rm -rf "$state"
}
dismiss_case "approved command finished" '{"hook_event_name":"PostToolUse","tool_name":"Bash","tool_input":{"command":"npm test"}}' gone
dismiss_case "unrelated parallel command finished" '{"hook_event_name":"PostToolUse","tool_name":"Bash","tool_input":{"command":"ls"}}' alive
dismiss_case "turn interrupted (denied)" '{"hook_event_name":"Interrupt"}' gone
dismiss_case "turn ended" '{"hook_event_name":"Stop"}' gone

echo
[ "$fails" -eq 0 ] && { echo "PASS"; exit 0; } || { echo "$fails FAILED"; exit 1; }
