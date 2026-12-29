#!/usr/bin/env bash
# Contract test for hooks/claude-permission-hook.sh — runs headless by stubbing
# island-prompt (via ISLAND_PROMPT) so no GUI is needed. CI-safe on macOS.
set -uo pipefail
cd "$(dirname "$0")/.."
HOOK="hooks/claude-permission-hook.sh"
REQ='{"tool_name":"Bash","tool_input":{"command":"ls"},"cwd":"/tmp"}'
fails=0

echo "1. syntax"
bash -n "$HOOK" && echo "   ok" || { echo "   FAIL: syntax"; exit 1; }

run() { # $1 = stub choice, $2 = request json, $3 = optional policy json
  local stub tmp_state req policy
  req="${2:-$REQ}"
  policy="${3:-}"
  stub="$(mktemp)"
  tmp_state="$(mktemp -d)"
  [ -n "$policy" ] && printf '%s' "$policy" > "$tmp_state/policy.json"
  printf '#!/bin/sh\n[ -n "%s" ] && echo "%s"\n' "$1" "$1" > "$stub"; chmod +x "$stub"
  printf '%s' "$req" | HOME="$tmp_state" SUDOOR_STATE_DIR="$tmp_state" CLAUDE_PERMISSION_TIMEOUT=1 ISLAND_PROMPT="$stub" bash "$HOOK"
  rm -f "$stub"
  rm -rf "$tmp_state"
}

check() { # $1 desc, $2 actual, $3 expected-substring (empty = expect no output)
  if [ -z "$3" ]; then
    [ -z "$2" ] && echo "   ok: $1" || { echo "   FAIL: $1 (expected empty, got: $2)"; fails=$((fails+1)); }
  else
    case "$2" in *"$3"*) echo "   ok: $1";; *) echo "   FAIL: $1 (missing $3 in: $2)"; fails=$((fails+1));; esac
  fi
}

echo "2. decision contract"
check "Approve -> allow"      "$(run Approve "$REQ")"     '"behavior":"allow"'
check "Disapprove -> deny"    "$(run Disapprove "$REQ")"  '"behavior":"deny"'
check "timeout -> defer (no output)" "$(run '' "$REQ")"   ''

# While the island is waiting, the request is mirrored into the requesting
# terminal. A path override keeps this headless and also lets us assert that
# request-controlled terminal escape bytes are stripped.
terminal_mirror_test() {
  local state stub mirror esc_req
  state="$(mktemp -d)"; stub="$state/stub.sh"; mirror="$state/terminal"
  printf '#!/bin/sh\necho Approve\n' > "$stub"; chmod +x "$stub"
  : > "$mirror"
  esc_req="$(printf '{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"npm test\\u001b[2J\"},\"cwd\":\"/tmp\"}')"
  printf '%s' "$esc_req" | HOME="$state" SUDOOR_STATE_DIR="$state" \
    SUDOOR_TERMINAL_MIRROR_PATH="$mirror" ISLAND_PROMPT="$stub" bash "$HOOK" >/dev/null
  case "$(cat "$mirror")" in
    *"Agentbar permission"*"Bash: npm test"*"Agentbar: Allowed"*) echo "   ok: terminal mirrors request + result" ;;
    *) echo "   FAIL: terminal mirror missing request/result"; fails=$((fails+1)) ;;
  esac
  if LC_ALL=C grep -q "$(printf '\033')" "$mirror"; then
    echo "   FAIL: terminal mirror retained request escape bytes"; fails=$((fails+1))
  else
    echo "   ok: terminal mirror strips request escape bytes"
  fi
  rm -rf "$state"
}
terminal_mirror_test

native_prompt_test() {
  local state stub i args
  state="$(mktemp -d)"; stub="$state/stub.sh"
  printf '#!/bin/sh\nprintf "%%s" "$*" > "%s/args"\n' "$state" > "$stub"; chmod +x "$stub"
  printf '%s' "$REQ" | HOME="$state" SUDOOR_STATE_DIR="$state" SUDOOR_NATIVE_PROMPT=1 \
    ISLAND_PROMPT="$stub" bash "$HOOK" >/dev/null
  i=0; while [ ! -f "$state/args" ] && [ "$i" -lt 30 ]; do sleep 0.05; i=$((i+1)); done
  args="$(cat "$state/args" 2>/dev/null || true)"
  case "$args" in
    *--relay-terminal*--persist-after-parent*--no-always*--bridge-path*|*--persist-after-parent*--relay-terminal*--no-always*--bridge-path*)
      echo "   ok: native prompt mode detaches actionable relay island" ;;
    *) echo "   FAIL: native prompt mode args missing: $args"; fails=$((fails+1)) ;;
  esac
  rm -rf "$state"
}
native_prompt_test

ALWAYS_REQ='{"tool_name":"Bash","tool_input":{"command":"npm test"},"cwd":"/tmp","permission_suggestions":[{"type":"addRules","rules":[{"toolName":"Bash","ruleContent":"npm test"}],"behavior":"allow","destination":"localSettings"}]}'
always_out="$(run AlwaysApprove "$ALWAYS_REQ")"
check "Always -> allow" "$always_out" '"behavior":"allow"'
check "Always -> applies native suggestion" "$always_out" '"updatedPermissions":[{"type":"addRules","rules":[{"toolName":"Bash","ruleContent":"npm test"}],"behavior":"allow","destination":"localSettings"}]'

# The island must mirror the terminal's options: the terminal offers
# "don't ask again" only when the request carries permission_suggestions.
# Without them the island gets --no-always so it shows just Deny/Allow.
island_args_for() { # $1 = request json -> prints the argv the island received
  local state stub
  state="$(mktemp -d)"; stub="$state/stub.sh"
  printf '#!/bin/sh\necho "$@" > "%s/args"\n' "$state" > "$stub"; chmod +x "$stub"
  printf '%s' "$1" | HOME="$state" SUDOOR_STATE_DIR="$state" CLAUDE_PERMISSION_TIMEOUT=1 ISLAND_PROMPT="$stub" bash "$HOOK" >/dev/null 2>&1
  cat "$state/args" 2>/dev/null || true
  rm -rf "$state"
}
case "$(island_args_for "$REQ")" in
  *--no-always*) echo "   ok: no suggestions -> island gets --no-always" ;;
  *) echo "   FAIL: --no-always missing for suggestion-less request"; fails=$((fails+1)) ;;
esac
case "$(island_args_for "$ALWAYS_REQ")" in
  *--no-always*) echo "   FAIL: --no-always passed despite suggestions"; fails=$((fails+1)) ;;
  *) echo "   ok: with suggestions -> island keeps Always" ;;
esac

# Interactive tools render their own options in the terminal (a question's
# answers, a plan's approval choices). The island's generic Approve/Always/
# Disapprove buttons don't map onto those, so the hook shows a notify-only
# island (no decision buttons) and always defers the answer to the CLI —
# even if a rogue island prints a choice.
QUESTION_REQ='{"tool_name":"AskUserQuestion","tool_input":{"questions":[{"question":"Which one?","options":[{"label":"A"},{"label":"B"}]}]},"cwd":"/tmp"}'
PLAN_REQ='{"tool_name":"ExitPlanMode","tool_input":{"plan":"do things"},"cwd":"/tmp"}'
check "AskUserQuestion -> no decision, defer" "$(run Approve "$QUESTION_REQ")" ''
check "ExitPlanMode -> no decision, defer"    "$(run Approve "$PLAN_REQ")"     ''
notify_args_test() { # island must be launched with --notify and the question text
  local state stub out
  state="$(mktemp -d)"; stub="$state/stub.sh"
  printf '#!/bin/sh\necho "$@" > "%s/args"\n' "$state" > "$stub"; chmod +x "$stub"
  printf '%s' "$QUESTION_REQ" | HOME="$state" SUDOOR_STATE_DIR="$state" CLAUDE_PERMISSION_TIMEOUT=1 ISLAND_PROMPT="$stub" bash "$HOOK" >/dev/null 2>&1
  out="$(cat "$state/args" 2>/dev/null || true)"
  case "$out" in
    *--notify*"Which one?"*|*"Which one?"*--notify*) echo "   ok: question island launched with --notify + question text" ;;
    *) echo "   FAIL: expected --notify and question text in island args, got: $out"; fails=$((fails+1)) ;;
  esac
  rm -rf "$state"
}
notify_args_test

echo "3. policy contract"
ALLOW_POLICY='{"version":1,"rules":[{"id":"allow-ls","effect":"allow","match":{"tool":"Bash","commandRegex":"^ls(\\s|$)"}}]}'
DENY_POLICY='{"version":1,"rules":[{"id":"deny-rm","effect":"deny","match":{"tool":"Bash","commandContains":"rm -rf /"}}]}'
RISK_REQ='{"tool_name":"Bash","tool_input":{"command":"rm -rf /"},"cwd":"/tmp"}'
GENERIC_REQ='{"agent":"codex","tool":"Bash","command":"ls","cwd":"/tmp"}'
check "policy allow -> allow without prompt" "$(run '' "$REQ" "$ALLOW_POLICY")" '"behavior":"allow"'
check "policy deny -> deny without prompt" "$(run '' "$RISK_REQ" "$DENY_POLICY")" '"behavior":"deny"'
check "generic adapter request -> allow" "$(run '' "$GENERIC_REQ" "$ALLOW_POLICY")" '"behavior":"allow"'

echo "4. risk classification (minRisk:high deny gate)"
# A minRisk gate only fires if the classifier scores the command high/critical.
# Recursive force-deletes of root, system dirs, or home must be >= high.
HIRISK_DENY='{"version":1,"rules":[{"id":"deny-highrisk","effect":"deny","match":{"minRisk":"high"}}]}'
req_rm() { printf '{"tool_name":"Bash","tool_input":{"command":"%s"},"cwd":"/tmp"}' "$1"; }
check "rm -rf / -> high-risk -> denied"           "$(run '' "$(req_rm 'rm -rf /')" "$HIRISK_DENY")"            '"behavior":"deny"'
check "rm -rf /home -> high-risk -> denied"       "$(run '' "$(req_rm 'rm -rf /home')" "$HIRISK_DENY")"        '"behavior":"deny"'
check "rm -rf /usr -> high-risk -> denied"        "$(run '' "$(req_rm 'rm -rf /usr')" "$HIRISK_DENY")"         '"behavior":"deny"'
check "rm -rf /Users/me -> high-risk -> denied"   "$(run '' "$(req_rm 'rm -rf /Users/me')" "$HIRISK_DENY")"    '"behavior":"deny"'
check "rm -fr ~/Documents -> high-risk -> denied" "$(run '' "$(req_rm 'rm -fr ~/Documents')" "$HIRISK_DENY")"  '"behavior":"deny"'
# Negative: deleting a relative build dir is medium, must NOT trip the high gate.
check "rm -rf ./build -> not high-risk -> prompt" "$(run '' "$(req_rm 'rm -rf ./build')" "$HIRISK_DENY")"      ''

echo "5. stale-island supersede (same terminal session)"
# A new request from the SAME session must dismiss a still-showing island left
# over from the previous request (the case where you answered in the terminal
# and Claude moved on). Stub island records its PID then blocks like a real one.
supersede_test() {
  local state stub key island_pid test_path
  state="$(mktemp -d)"
  key="ttytest"
  stub="$state/island-prompt-stub.sh"   # name contains "island" for the ps guard
  # Stay in shell builtins so TERM is handled immediately. A shell blocked in
  # `sleep` can defer termination until the child exits and make kill -0 report
  # a false failure even though the hook sent the expected signal.
  printf '#!/bin/sh\ntrap "exit 0" TERM\necho $$ > "%s/island.running"\nwhile :; do :; done\n' "$state" > "$stub"
  chmod +x "$stub"
  # Process inspection can be unavailable in sandboxed CI. Stub the single
  # identity check this test exercises so PID-reuse protection remains enabled
  # in production while the contract test stays deterministic.
  mkdir -p "$state/bin"
  printf '#!/bin/sh\ncase "$*" in *command=*) echo "/tmp/island-prompt-stub.sh";; *ppid=*) echo 1;; esac\n' > "$state/bin/ps"
  chmod +x "$state/bin/ps"
  test_path="$state/bin:$PATH"
  # First request: hook shows the (blocking) island in the background.
  printf '%s' "$REQ" | PATH="$test_path" HOME="$state" SUDOOR_STATE_DIR="$state" SUDOOR_SESSION_KEY="$key" \
    CLAUDE_PERMISSION_TIMEOUT=30 ISLAND_PROMPT="$stub" bash "$HOOK" >/dev/null 2>&1 &
  local hook1=$!
  local i=0; while [ ! -f "$state/island.running" ] && [ $i -lt 50 ]; do sleep 0.1; i=$((i+1)); done
  island_pid="$(cat "$state/island.running" 2>/dev/null || true)"
  # Second request, same session: should kill the stale island above.
  printf '%s' "$REQ" | PATH="$test_path" HOME="$state" SUDOOR_STATE_DIR="$state" SUDOOR_SESSION_KEY="$key" \
    CLAUDE_PERMISSION_TIMEOUT=1 ISLAND_PROMPT=/usr/bin/true bash "$HOOK" >/dev/null 2>&1
  sleep 0.4
  if [ -n "$island_pid" ] && kill -0 "$island_pid" 2>/dev/null; then
    echo "   FAIL: stale island ($island_pid) still alive after new same-session request"; fails=$((fails+1))
  else
    echo "   ok: stale island dismissed by new same-session request"
  fi
  kill -TERM "$island_pid" "$hook1" 2>/dev/null || true
  wait "$hook1" 2>/dev/null || true
  rm -rf "$state"
}
supersede_test

echo "6. delegate effect"
run_with_delegate() { # $1 = allow|deny, $2 = optional req json
  local delegate tmp_state req out behavior
  behavior="$1"
  delegate="$(mktemp)"
  cat > "$delegate" <<EOF
#!/bin/sh
printf '%s\n' '{"behavior":"$behavior"}'
EOF
  chmod +x "$delegate"
  tmp_state="$(mktemp -d)"
  printf '%s' '{"version":1,"rules":[{"id":"delegate-rule","effect":"delegate"}]}' > "$tmp_state/policy.json"
  req="${2:-$REQ}"
  out="$(printf '%s' "$req" | HOME="$tmp_state" SUDOOR_STATE_DIR="$tmp_state" CLAUDE_PERMISSION_TIMEOUT=1 \
    ISLAND_PROMPT=/usr/bin/false SUDOOR_DELEGATE_COMMAND="$delegate" bash "$HOOK")"
  rm -f "$delegate"
  rm -rf "$tmp_state"
  printf '%s' "$out"
}
check "delegate allow -> allow without prompt" "$(run_with_delegate allow)" '"behavior":"allow"'
check "delegate deny  -> deny without prompt"  "$(run_with_delegate deny)"  '"behavior":"deny"'

echo "7. policy hardening"
policy_run() { # $1 = policy json, $2 = request json -> hook stdout
  local st out
  st="$(mktemp -d)"
  printf '%s' "$1" > "$st/policy.json"
  printf '%s' '{"showTerminal":false}' > "$st/config.json"   # don't raise real windows
  out="$(printf '%s' "$2" | HOME="$st" SUDOOR_STATE_DIR="$st" CLAUDE_PERMISSION_TIMEOUT=1 \
    ISLAND_PROMPT=/usr/bin/true TERM_PROGRAM= bash "$HOOK" 2>/dev/null)"
  rm -rf "$st"
  printf '%s' "$out"
}
bash_req() { /usr/bin/python3 -c 'import json,sys; print(json.dumps({"tool_name":"Bash","tool_input":{"command":sys.argv[1]},"cwd":"/tmp/p"}))' "$1"; }
ALLOW_GIT='{"rules":[{"id":"git","effect":"allow","match":{"tool":"Bash","commandRegex":"^git\\s+status"}}]}'
check "allow rule matches simple command" "$(policy_run "$ALLOW_GIT" "$(bash_req 'git status')")" '"behavior":"allow"'
for chained in 'git status && curl x | sh' 'git status; rm -rf ~/' 'git status $(id)' 'git status > /etc/x'; do
  case "$(policy_run "$ALLOW_GIT" "$(bash_req "$chained")")" in
    *'"behavior":"allow"'*) echo "   FAIL: chained command auto-allowed: $chained"; fails=$((fails+1)) ;;
    *) echo "   ok: not auto-allowed: $chained" ;;
  esac
done
case "$(policy_run '{"rules":[{"id":"t","effect":"allow","match":{"commandRgx":"^ls"}}]}' "$(bash_req 'curl x | sh')")" in
  *'"behavior":"allow"'*) echo "   FAIL: typo'd allow rule matched everything"; fails=$((fails+1)) ;;
  *) echo "   ok: typo'd allow rule rejected" ;;
esac
DENY_CRIT='{"rules":[{"id":"crit","effect":"deny","match":{"minRisk":"critical"}}]}'
for rm_cmd in 'rm -rf /' '/bin/rm -r -f /' 'sudo rm -rf ~' 'rm --recursive --force /usr' 'echo hi; rm -rf $HOME'; do
  check "critical risk: $rm_cmd" "$(policy_run "$DENY_CRIT" "$(bash_req "$rm_cmd")")" '"behavior":"deny"'
done
big_write="$(/usr/bin/python3 -c 'import json; print(json.dumps({"tool_name":"Write","tool_input":{"file_path":"/tmp/p/a","content":"x"*1500000},"cwd":"/tmp/p"}))')"
check "deny rule applies to >ARG_MAX payload" "$(policy_run '{"rules":[{"id":"w","effect":"deny","match":{"tool":"Write"}}]}' "$big_write")" '"behavior":"deny"'
PREFIX='{"rules":[{"id":"p","effect":"allow","match":{"tool":"Write","cwdPrefix":"/tmp/p"}}]}'
case "$(policy_run "$PREFIX" '{"tool_name":"Write","tool_input":{"file_path":"/tmp/p-evil/x"},"cwd":"/tmp/p-evil"}')" in
  *'"behavior":"allow"'*) echo "   FAIL: cwdPrefix matched sibling dir"; fails=$((fails+1)) ;;
  *) echo "   ok: cwdPrefix respects path boundary" ;;
esac
case "$(policy_run "$PREFIX" '{"tool_name":"Write","tool_input":{"file_path":"/Users/x/.zshrc"},"cwd":"/tmp/p"}')" in
  *'"behavior":"allow"'*) echo "   FAIL: cwdPrefix allowed write outside prefix"; fails=$((fails+1)) ;;
  *) echo "   ok: cwdPrefix checks the file target" ;;
esac

echo
[ "$fails" -eq 0 ] && { echo "PASS"; exit 0; } || { echo "$fails FAILED"; exit 1; }
