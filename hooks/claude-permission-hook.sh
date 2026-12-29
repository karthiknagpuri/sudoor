#!/usr/bin/env bash
#
# claude-permission-hook.sh — Claude Code PermissionRequest hook.
#
# Evaluates policy/risk, shows the Dynamic Island prompt (island-prompt) at the
# notch when human input is needed, and emits Claude's decision contract:
#   Approve     -> {"behavior":"allow"}
#   Disapprove  -> {"behavior":"deny"}
#   dismiss/TO  -> no decision, exit 0  (falls back to normal CLI prompt)
#
# UI order: island-prompt (preferred) -> alerter -> osascript dialog (argv-safe).
#
# Wire it up in ~/.claude/settings.json:
#   {
#     "hooks": {
#       "PermissionRequest": [
#         { "hooks": [ { "type": "command",
#             "command": "~/bin/claude-permission-hook.sh" } ] }
#       ]
#     }
#   }

set -euo pipefail
# History and logs hold full commands (which can include secrets): keep
# everything this hook creates private to the user.
umask 077

TIMEOUT="${CLAUDE_PERMISSION_TIMEOUT:-30}"   # seconds before falling back to CLI
# Clamp to a positive integer — used in UI timeouts (no string interpolation).
case "$TIMEOUT" in
  ''|*[!0-9]*) TIMEOUT=30 ;;
  # 5s floor: a shorter timeout flashes a permission prompt subliminally.
  *) [ "$TIMEOUT" -lt 5 ] && TIMEOUT=5; [ "$TIMEOUT" -gt 300 ] && TIMEOUT=300 ;;
esac
SUDOOR_STATE_DIR="${SUDOOR_STATE_DIR:-$HOME/.island}"

# flock isn't present on stock macOS. Take the lock when it's available, no-op
# otherwise — the guarded sections only protect rare cross-terminal races, so
# best-effort degradation is safe (and matches pre-flock behavior). Without this
# guard, `set -e` would abort the hook before the island ever shows.
maybe_flock() { command -v flock >/dev/null 2>&1 && flock "$@" 2>/dev/null || true; }

# Nudge the menu bar app over its local control socket (~/.island/bar.sock) so
# it re-reads state immediately. Fire-and-forget in the background — adds no
# latency, and the app's kqueue file watches cover the case where the socket
# (or nc) is unavailable. Files stay the source of truth.
notify_bar() {
  [ -S "$SUDOOR_STATE_DIR/bar.sock" ] || return 0
  # The whole subshell is detached from our stdio so a lingering nc can never
  # hold the hook's stdout open (Claude Code reads it to detect completion).
  ( printf '{"op":"refresh"}\n' | nc -U "$SUDOOR_STATE_DIR/bar.sock" -w 1 || true ) >/dev/null 2>&1 &
}

# Keep local debug logs bounded (last N lines).
rotate_log() {
  local file="$1" max="${2:-5000}"
  [ -f "$file" ] || return 0
  local n
  n="$(wc -l < "$file" 2>/dev/null | tr -d '[:space:]')"
  case "$n" in ''|*[!0-9]*) return 0 ;; esac
  [ "$n" -le "$max" ] && return 0
  tail -n "$max" "$file" > "${file}.rotate.tmp" 2>/dev/null && mv "${file}.rotate.tmp" "$file"
}

# --- read the request Claude sent on stdin -------------------------------
INPUT="$(cat)"

# --- which terminal is asking? -------------------------------------------
# term = friendly label; app = macOS app name to raise; proc = process name
# for System Events minimize (Electron editors aren't AppleScript-scriptable).
case "${TERM_PROGRAM:-}" in
  Apple_Terminal)  term="Terminal"; app="Terminal"; proc="Terminal" ;;
  iTerm.app)       term="iTerm";    app="iTerm";    proc="iTerm2" ;;
  vscode)
    # Cursor and VS Code both report "vscode" — disambiguate via env hints
    # inherited from the editor (bundle id / askpass / ipc paths).
    hint="${__CFBundleIdentifier:-}|${VSCODE_GIT_ASKPASS_NODE:-}|${VSCODE_GIT_ASKPASS_MAIN:-}|${VSCODE_GIT_IPC_HANDLE:-}|${VSCODE_CWD:-}"
    case "$hint" in
      *[Cc]ursor*|*todesktop*) term="Cursor";  app="Cursor";              proc="Cursor" ;;
      *)                       term="VS Code"; app="Visual Studio Code";  proc="Code" ;;
    esac
    ;;
  ghostty|Ghostty) term="Ghostty"; app="Ghostty"; proc="Ghostty" ;;
  WezTerm)         term="WezTerm"; app="WezTerm"; proc="WezTerm" ;;
  "")              term="Terminal"; app=""; proc="" ;;
  *)               term="$TERM_PROGRAM"; app="$TERM_PROGRAM"; proc="$TERM_PROGRAM" ;;
esac

# --- parse + workspace registry + policy/risk + config, in ONE process ----
# Python interpreter startup is ~30-50ms; this hook used to spawn python3
# 16 times before the island appeared (4x stdin parse, 1x workspace registry,
# 1x policy eval, 8x policy-field extraction, 1x config read, 1x pending-file
# write) — ~0.5s of pure startup cost on every permission request. One process
# now computes everything and emits shlex-quoted shell assignments for eval.
#
# Policies are JSON files. Managed policy is read first, then user/team policy:
#   /Library/Application Support/sudoor/policy.json
#   ~/.island/policy.json
#   ~/.island/policies/*.json
#
# Supported rule fields:
#   id, effect: "allow" | "deny" | "ask" | "delegate"
#   match.tool, match.project, match.commandContains, match.commandRegex
#   match.cwdPrefix, match.cwdRegex, match.minRisk
#
# effect=delegate calls $SUDOOR_DELEGATE_COMMAND with the request JSON on stdin
# and expects {"behavior":"allow"|"deny"|"ask"}.
# The request JSON arrives on fd 3, not argv: a large Write payload would
# exceed ARG_MAX, python would never start, and policy (including managed
# deny rules) would be skipped.
hook_vars="$(/usr/bin/python3 - "$SUDOOR_STATE_DIR" "$term" "$PWD" 3<<<"$INPUT" <<'PY' 2>/dev/null
import fcntl, glob, json, os, re, shlex, subprocess, sys, time

state_dir, term, pwd_dir = sys.argv[1], sys.argv[2], sys.argv[3]
with os.fdopen(3) as _f:
    raw = _f.read()

def text(v):
    if v is None:
        return ""
    return v if isinstance(v, str) else str(v)

try:
    d = json.loads(raw)
    if not isinstance(d, dict):
        d = {}
except Exception:
    d = {}

agent = text(d.get("agent") or d.get("source") or "") or os.environ.get("SUDOOR_AGENT", "") or "claude-code"
tool = text(d.get("tool_name") or d.get("tool") or d.get("name") or "") or "a tool"
ti = d.get("tool_input") if isinstance(d.get("tool_input"), dict) else {}
detail = text(ti.get("command") or ti.get("file_path") or ti.get("url") or d.get("command") or d.get("detail") or "")
# Shell-command requests get stricter auto-allow matching (see rule_matches).
is_command = bool(ti.get("command") or d.get("command"))
target_path = text(ti.get("file_path") or ti.get("notebook_path") or ti.get("path") or "")
cwd = text(d.get("cwd") or d.get("workdir") or "")
cwd_eff = cwd or pwd_dir
project = os.path.basename(cwd_eff) if cwd_eff else ""

# Interactive tools render their own choices in the terminal (a question's
# answer options, a plan's approval flow). The island's Approve/Always/Deny
# buttons don't map onto those, so these get a notify-only island instead:
# it announces the question at the notch and the answer stays in the CLI.
notify = "1" if tool in ("AskUserQuestion", "ExitPlanMode") else "0"

# The terminal offers "don't ask again" only when Claude attached
# permission_suggestions to the request. Mirror that: no suggestions ->
# the island must not show an "Always" button either.
_suggestions = d.get("permission_suggestions")
can_always = "1" if isinstance(_suggestions, list) and _suggestions else "0"
if tool == "AskUserQuestion":
    questions = ti.get("questions") if isinstance(ti.get("questions"), list) else []
    q0 = questions[0] if questions and isinstance(questions[0], dict) else {}
    qtext = text(q0.get("question")).strip() or "Claude has a question"
    options = q0.get("options") if isinstance(q0.get("options"), list) else []
    detail = qtext + (" · %d options" % len(options) if options else "")
elif tool == "ExitPlanMode":
    detail = "Plan ready for review — approve in the terminal"

# Workspace registry — powers the Agentbar menu bar launcher even when there is
# no active permission request. Keep it small and path-backed. Best-effort.
try:
    if cwd_eff:
        os.makedirs(state_dir, exist_ok=True)
        wpath = os.path.join(state_dir, "workspaces.json")
        with open(os.path.join(state_dir, ".state.lock"), "w") as lf:
            fcntl.flock(lf, fcntl.LOCK_EX)
            try:
                root = json.load(open(wpath))
            except Exception:
                root = {}
            items = root.get("workspaces", [])
            by_path = {item.get("path"): item for item in items if isinstance(item, dict) and item.get("path")}
            by_path[cwd_eff] = {"name": project or os.path.basename(cwd_eff), "path": cwd_eff, "lastSeen": int(time.time())}
            ordered = sorted(by_path.values(), key=lambda item: item.get("lastSeen", 0), reverse=True)[:30]
            tmp = wpath + ".tmp"
            json.dump({"workspaces": ordered}, open(tmp, "w"), sort_keys=True)
            os.replace(tmp, wpath)
except Exception:
    pass

# --- policy + risk evaluation ---
managed = "/Library/Application Support/sudoor/policy.json"
paths = [managed, os.path.join(state_dir, "policy.json")]
paths.extend(sorted(glob.glob(os.path.join(state_dir, "policies", "*.json"))))

rank = {"low": 0, "medium": 1, "high": 2, "critical": 3}

SYSTEM_DIRS = {"home", "usr", "etc", "var", "bin", "sbin", "lib", "lib64", "opt", "boot",
               "dev", "proc", "sys", "root", "srv", "mnt", "media", "System", "Library",
               "Applications", "Users", "private", "cores", "Volumes"}
PREFIX_CMDS = {"sudo", "doas", "env", "xargs", "command", "exec", "nohup", "time", "nice", "builtin"}

def segments(cmd):
    """Split a shell line into simple commands on separators, pipes,
    substitutions and subshells, so a destructive command can't hide
    behind a benign head."""
    return [s for s in re.split(r"[;&|\n\r\x60\x28\x29]|\x24\x28", cmd) if s.strip()]

def dangerous_target(t):
    t = t.strip("\"'")
    if t in ("/", "/*", "~", "~/", "~/*", "$HOME", "${HOME}", "$HOME/", "${HOME}/", "$HOME/*", "${HOME}/*", "*"):
        return t != "*"
    parts = [p for p in t.split("/") if p]
    return t.startswith("/") and len(parts) == 1 and parts[0].rstrip("*") in SYSTEM_DIRS

def dangerous_rm(cmd):
    for seg in segments(cmd):
        try:
            argv = shlex.split(seg, posix=True)
        except ValueError:
            argv = seg.split()
        while argv and (argv[0] in PREFIX_CMDS or re.match(r"^[A-Za-z_][A-Za-z0-9_]*=", argv[0])
                        or (argv[0].startswith("-") and argv[0] != "--")):
            argv = argv[1:]
        if not argv or os.path.basename(argv[0]) != "rm":
            continue
        recursive = False
        targets = []
        end_opts = False
        for a in argv[1:]:
            if not end_opts and a == "--":
                end_opts = True
            elif not end_opts and a.startswith("--"):
                recursive |= a == "--recursive"
            elif not end_opts and a.startswith("-") and len(a) > 1:
                recursive |= "r" in a or "R" in a
            else:
                targets.append(a)
        if recursive and any(dangerous_target(t) for t in targets):
            return True
    return False

def risk_for(tool, detail):
    text_ = detail or ""
    reasons = []
    score = 0
    checks = [
        ("critical", r"(^|[;&|]\s*)rm\s+(-[A-Za-z]*r[A-Za-z]*f|-[A-Za-z]*f[A-Za-z]*r)\s+(--\s+)?[\"']?(/(\s|$|\*)|/(home|usr|etc|var|bin|sbin|lib|lib64|opt|boot|dev|proc|sys|root|srv|mnt|media|System|Library|Applications|Users|private|cores|Volumes)(/|\s|$|\*)|~|\$\{?HOME)", "recursive delete against root/system/home"),
        ("critical", r"\b(dd|mkfs|diskutil\s+erase|srm)\b", "destructive disk command"),
        ("high", r"\bsudo\b", "privilege escalation"),
        ("high", r"\b(chmod\s+777|chown\s+-R|chmod\s+-R)\b", "broad permission change"),
        ("high", r"\b(curl|wget)\b.*\|\s*(sh|bash|zsh)\b", "remote script execution"),
        ("high", r"\b(git\s+push|gh\s+release|npm\s+publish|pnpm\s+publish)\b", "publishing or remote write"),
        ("medium", r"\b(rm\s+(-r|-rf|-fr)|mv\s+|cp\s+)\b", "filesystem mutation"),
        ("medium", r"\b(npm|pnpm|yarn|pip|brew)\s+(install|add|update|upgrade)\b", "dependency or package install"),
        ("medium", r"\b(curl|wget|ssh|scp|rsync|aws|gcloud|az)\b", "network or cloud command"),
        ("medium", r"\b[A-Z0-9_]*(TOKEN|SECRET|PASSWORD|KEY)\b", "possible secret exposure"),
    ]
    if dangerous_rm(text_):
        score = max(score, rank["critical"])
        reasons.append("recursive delete against root/system/home")
    if tool.lower() != "bash":
        if tool.lower() in {"write", "edit", "multiedit", "notebookedit"}:
            score = max(score, 1)
            reasons.append("file write")
        if tool.lower() in {"webfetch", "websearch"}:
            score = max(score, 1)
            reasons.append("network read")
    for level, pattern, reason in checks:
        if re.search(pattern, text_, re.I):
            score = max(score, rank[level])
            reasons.append(reason)
    level = next(k for k, v in rank.items() if v == score)
    return level, sorted(set(reasons))

def load_policy(path):
    if not os.path.exists(path):
        return None
    try:
        with open(path) as f:
            data = json.load(f)
        if isinstance(data, dict):
            data["_source"] = path
            return data
        policy_errors.append("%s: top level must be an object" % path)
    except Exception as e:
        # A broken policy file must not silently drop its deny rules.
        policy_errors.append("%s: %s" % (path, e))
    return None

MATCH_KEYS = {"tool", "project", "commandContains", "commandRegex", "cwdPrefix", "cwdRegex", "minRisk"}
EFFECTS = {"allow", "deny", "ask", "delegate"}
# Chaining, substitution and redirection: an allow rule written for
# "git status" must not also approve "git status && curl x | sh".
SHELL_META = re.compile(r"[;&|<>\x60\n\r]|\x24\x28")
policy_errors = []

def rule_problem(rule):
    """Why a rule is unusable, or "" if it is fine. A typo'd key used to be
    ignored, turning a narrow allow rule into allow-everything."""
    if rule.get("effect") not in EFFECTS:
        return "unknown effect %r" % rule.get("effect")
    if "match" not in rule:
        # Catch-all deny/ask/delegate rules are fine; an allow-everything
        # rule must be spelled out as "match": {}.
        if rule["effect"] == "allow":
            return "allow rules need an explicit match (use {} to match everything)"
        rule["match"] = {}
    m = rule.get("match")
    if not isinstance(m, dict):
        return "match must be an object (use {} to match everything)"
    unknown = set(m) - MATCH_KEYS
    if unknown:
        return "unknown match keys: " + ", ".join(sorted(unknown))
    for key in ("commandRegex", "cwdRegex"):
        if key in m:
            try:
                re.compile(str(m[key]))
            except re.error as e:
                return "%s does not compile: %s" % (key, e)
    if "minRisk" in m and str(m["minRisk"]) not in rank:
        return "minRisk must be one of low, medium, high, critical"
    return ""

def within(path, prefix):
    prefix = os.path.realpath(os.path.expanduser(str(prefix)))
    path = os.path.realpath(path)
    return path == prefix or path.startswith(prefix.rstrip("/") + "/")

def rule_matches(rule, risk_level):
    m = rule["match"]
    command = detail or ""
    def tool_ok(v):
        names = v if isinstance(v, list) else [v]
        return tool.lower() in {str(n).lower() for n in names}
    def cwd_prefix_ok(v):
        if not within(cwd_eff, v):
            return False
        # cwd is not a sandbox: a file tool must also target inside it.
        if target_path:
            return within(os.path.join(cwd_eff, os.path.expanduser(target_path)), v)
        return True
    tests = [
        ("tool", tool_ok),
        ("project", lambda v: str(v) == project),
        ("commandContains", lambda v: str(v).lower() in command.lower()),
        ("commandRegex", lambda v: re.search(str(v), command, re.I) is not None),
        ("cwdPrefix", cwd_prefix_ok),
        ("cwdRegex", lambda v: re.search(str(v), cwd_eff, re.I) is not None),
        ("minRisk", lambda v: rank.get(risk_level, 0) >= rank.get(str(v), 0)),
    ]
    for key, fn in tests:
        if key in m:
            try:
                if not fn(m[key]):
                    return False
            except Exception:
                return False
    if rule.get("effect") == "allow":
        # Auto-allow only single, simple commands, and never high-risk ones
        # unless the rule opts in explicitly.
        if is_command and SHELL_META.search(command):
            return False
        if rank.get(risk_level, 0) >= rank["high"] and rule.get("allowHighRisk") is not True:
            return False
    return True

risk_level, risk_reasons = risk_for(tool, detail)
rules = []
for p in filter(None, map(load_policy, paths)):
    source = p.get("_source", "")
    for r in p.get("rules", []):
        if isinstance(r, dict):
            item = dict(r)
            item["_source"] = source
            rules.append(item)
    projects = p.get("projects", {})
    if isinstance(projects, dict):
        project_policy = projects.get(project, {})
        for r in project_policy.get("rules", []) if isinstance(project_policy, dict) else []:
            if isinstance(r, dict):
                item = dict(r)
                item["_source"] = source
                item["_project"] = project
                rules.append(item)

valid_rules = []
for rule in rules:
    problem = rule_problem(rule)
    if problem:
        policy_errors.append("%s rule %r: %s" % (rule.get("_source", ""), rule.get("id", "?"), problem))
    else:
        valid_rules.append(rule)

matched = None
for rule in valid_rules:
    if rule_matches(rule, risk_level):
        matched = rule
        break

effect = (matched or {}).get("effect", "ask")
# With any broken policy (possibly a deny rule we could not read), never
# auto-allow: fall back to asking the human.
if policy_errors and effect == "allow":
    matched, effect = None, "ask"
if policy_errors:
    try:
        with open(os.path.join(state_dir, "policy-errors.log"), "a") as f:
            for e in policy_errors:
                f.write("%s %s\n" % (time.strftime("%Y-%m-%d %H:%M:%S"), e))
    except Exception:
        pass
rule_id = (matched or {}).get("id", "")
policy_source = (matched or {}).get("_source", "")
delegate = (matched or {}).get("delegate", "")
decision = ""
outcome = ""

if effect == "allow":
    decision, outcome = "allow", "auto_allowed"
elif effect == "deny":
    decision, outcome = "deny", "auto_denied"
elif effect == "delegate":
    cmd = os.environ.get("SUDOOR_DELEGATE_COMMAND", "").strip()
    if cmd:
        payload = {
            "agent": agent, "term": term, "project": project, "cwd": cwd_eff,
            "tool": tool, "detail": detail, "risk": risk_level,
            "riskReasons": risk_reasons, "ruleId": rule_id, "delegate": delegate,
            "time": int(time.time())
        }
        try:
            proc = subprocess.run(
                shlex.split(cmd), input=json.dumps(payload), text=True,
                stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=30
            )
            response = json.loads(proc.stdout or "{}")
            behavior = response.get("behavior")
            if behavior in ("allow", "deny"):
                decision, outcome = behavior, "delegated_" + ("allowed" if behavior == "allow" else "denied")
            else:
                outcome = "delegated_ask"
        except Exception:
            outcome = "delegated_unavailable"
    else:
        outcome = "delegated_unavailable"

# Menu bar "Show requesting terminal" toggle (shared config file, default on).
try:
    show_term = "1" if json.load(open(os.path.join(state_dir, "config.json"))).get("showTerminal", True) else "0"
except Exception:
    show_term = "1"

# Pre-rendered pending-request record — the shell writes it with one printf
# instead of spawning another interpreter.
pending = json.dumps({"agent": agent, "term": term, "project": project, "cwd": cwd_eff,
                      "tool": tool, "detail": detail[:160], "risk": risk_level,
                      "riskReasons": ",".join(risk_reasons),
                      "policyEffect": effect, "ruleId": rule_id, "delegate": delegate,
                      "time": int(time.time())})

out = []
def emit(k, v):
    out.append(k + "=" + shlex.quote(text(v)))
emit("agent_name", agent)
# Record delivery independently of the command history. No prompt text.
emit("delivery_json", json.dumps({"agent": os.environ.get("SUDOOR_AGENT") or agent,
     "session": text(d.get("session_id") or d.get("thread_id"))[:100],
     "cwd": cwd_eff, "question": notify == "1", "time": time.time()}))
emit("tool", tool)
emit("detail", detail)
emit("cwd", cwd)
emit("project", project)
emit("risk_level", risk_level)
emit("risk_reasons", ",".join(risk_reasons))
emit("policy_effect", effect)
emit("policy_rule_id", rule_id)
emit("policy_source", policy_source)
emit("policy_delegate", delegate)
# A policy rule must not auto-answer an interactive prompt — the human is
# the only one who can pick a question option or approve a plan.
if notify == "1":
    decision, outcome = "", ""
emit("policy_decision", decision)
emit("policy_outcome", outcome)
emit("notify", notify)
emit("can_always", can_always)
emit("show_term", show_term)
emit("pending_json", pending)
# Identifies this request so the dismiss hook only tears the island down when
# THIS tool finished (PostToolUse carries the same tool_name/tool_input), not
# when a parallel tool call from the same terminal does.
import hashlib
# Shell requests are identified by the command alone: Codex adds a
# "description" here that its PostToolUse omits. Keep in sync with the
# dismiss hook.
sig_input = {"command": ti["command"]} if isinstance(ti.get("command"), str) else ti
emit("request_sig", hashlib.sha1((tool + "\0" + json.dumps(sig_input, sort_keys=True)).encode()).hexdigest())
# Terminal mirrors must never receive request-controlled escape sequences.
# Flatten all C0/C1 controls (including newlines and ESC) before the shell
# writes the summary to the requesting tty.
terminal_detail = re.sub(r"[\x00-\x1f\x7f-\x9f]", " ", detail)
emit("terminal_detail", terminal_detail[:600])
emit("terminal_tool", re.sub(r"[\x00-\x1f\x7f-\x9f]", " ", tool)[:120])
emit("terminal_term", re.sub(r"[\x00-\x1f\x7f-\x9f]", " ", term)[:120])
emit("terminal_project", re.sub(r"[\x00-\x1f\x7f-\x9f]", " ", project)[:200])
print("\n".join(out))
PY
)" || hook_vars=""

# Defaults in case the helper failed entirely; eval overrides what it emitted.
agent_name="${SUDOOR_AGENT:-claude-code}"; tool="a tool"; detail=""; cwd=""
project="$(basename "$PWD")"
risk_level=""; risk_reasons=""
policy_effect=""; policy_rule_id=""; policy_source=""; policy_delegate=""
policy_decision=""; policy_outcome=""
show_term="1"; pending_json=""; notify="0"; can_always="1"; request_sig=""
terminal_detail=""; terminal_tool="a tool"; terminal_term="Terminal"; terminal_project="$project"
delivery_json=""
eval "$hook_vars"
native_prompt="${SUDOOR_NATIVE_PROMPT:-0}"

# Invocation log — proves whether Claude Code actually calls this hook.
mkdir -p "$SUDOOR_STATE_DIR" 2>/dev/null || true
rotate_log "$SUDOOR_STATE_DIR/invocations.log"
echo "$(date '+%F %T') pid=$$ agent=$agent_name TERM_PROGRAM=${TERM_PROGRAM:-none} tool=$tool" >> "$SUDOOR_STATE_DIR/invocations.log" 2>/dev/null || true

# --- resolve the requesting app's .app bundle (for its logo) --------------
# Generic across ANY IDE/terminal: macOS exports __CFBundleIdentifier as the
# bundle id of the GUI app that launched this process tree, so we don't need a
# per-editor case here — whatever launched Claude, we find its icon. Resolve
# the id to a .app path; island-prompt renders that app's real icon. Cached per
# id (mdfind would otherwise re-run on every permission request, in the hot path).
resolve_app_bundle() {
  local bid="${__CFBundleIdentifier:-}"
  # Bundle ids are dotted reverse-DNS; reject anything with shell/quote chars.
  case "$bid" in ''|*[!A-Za-z0-9._-]*) bid="" ;; esac

  if [ -n "$bid" ]; then
    local cache_file="$SUDOOR_STATE_DIR/app-paths/$bid"
    if [ -s "$cache_file" ]; then cat "$cache_file" 2>/dev/null; return 0; fi
    local p
    p="$(mdfind "kMDItemCFBundleIdentifier == '$bid'c" 2>/dev/null | head -1)"
    if [ -n "$p" ] && [ -d "$p" ]; then
      mkdir -p "$SUDOOR_STATE_DIR/app-paths" 2>/dev/null || true
      printf '%s' "$p" > "$cache_file" 2>/dev/null || true
      printf '%s' "$p"; return 0
    fi
  fi
  # Fallback: resolve by the friendly app name we already mapped (argv-safe;
  # `path to application` errors out — caught below — rather than prompting).
  if [ -n "${app:-}" ]; then
    osascript -e 'on run {n}' -e 'POSIX path of (path to application n)' -e 'end run' "$app" 2>/dev/null
  fi
}
app_bundle="$(resolve_app_bundle || true)"

# Capture the tracked repository state before the requested tool runs. For a
# dirty worktree, `stash create` writes an unreachable snapshot without moving
# files or changing the index. A clean worktree falls back to HEAD.
# Only for requests a human will review (policy-decided ones are never shown
# in Review Changes). No optional locks: stash create refreshes the index,
# which would race the agent's own git commands (index.lock). fsmonitor off:
# an untrusted repo's config must not run code just because a prompt opened.
git_base=""
if [ -z "$policy_decision" ] && /usr/bin/git -C "${cwd:-$PWD}" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  git_base="$(GIT_OPTIONAL_LOCKS=0 /usr/bin/git -c core.fsmonitor=false -C "${cwd:-$PWD}" stash create "agentbar-before-request" 2>/dev/null || true)"
  [ -n "$git_base" ] || git_base="$(/usr/bin/git -C "${cwd:-$PWD}" rev-parse HEAD 2>/dev/null || true)"
fi

# Controlling terminal (e.g. ttys003) — pins the exact window/tab that's asking.
# Hooks are spawned detached (no controlling tty), so walk up the process tree:
# an ancestor (Claude Code, running in the terminal) carries the real tty.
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
tty_dev="$(detect_tty || true)"
source="$term · $project"
case "$tty_dev" in ""|"?"|"??") : ;; *) source="$source · $tty_dev" ;; esac

# Claude Code does not render its fallback approval prompt while Agentbar owns
# the decision. Mirror the request to its tty so both surfaces show it together.
# Codex native mode skips this informational mirror because the adapter defers
# immediately and Codex renders its real actionable prompt itself.
# SUDOOR_TERMINAL_MIRROR_PATH is used by contract tests and diagnostics.
terminal_mirror_path="${SUDOOR_TERMINAL_MIRROR_PATH:-}"
if [ -z "$terminal_mirror_path" ]; then
  case "$tty_dev" in ttys*) terminal_mirror_path="/dev/$tty_dev" ;; esac
fi
mirror_terminal() {
  [ "${SUDOOR_TERMINAL_MIRROR:-1}" != "0" ] || return 0
  [ -n "$terminal_mirror_path" ] && [ -w "$terminal_mirror_path" ] || return 0
  local safe_source="$terminal_term · $terminal_project"
  case "$tty_dev" in ""|"?"|"??") : ;; *) safe_source="$safe_source · $tty_dev" ;; esac
  printf '\r\nAgentbar permission · %s\r\n  %s\r\n' "$safe_source" "$1" >> "$terminal_mirror_path" 2>/dev/null || true
}
mirror_terminal_result() {
  [ "${SUDOOR_TERMINAL_MIRROR:-1}" != "0" ] || return 0
  [ -n "$terminal_mirror_path" ] && [ -w "$terminal_mirror_path" ] || return 0
  printf '  Agentbar: %s\r\n' "$1" >> "$terminal_mirror_path" 2>/dev/null || true
}

# The command / file being requested (shown separately from the source).
# Notify mode shows the question itself — no "AskUserQuestion:" tool prefix.
# 600 chars: the island wraps several lines — a tight cap here hides the tail
# of exactly the commands that most need reading before approval.
cmd="$tool"
[ -n "$detail" ] && cmd="$tool: $detail"
[ "$notify" = "1" ] && cmd="$detail"
[ "${#cmd}" -gt 600 ] && cmd="${cmd:0:600} …[truncated]"

# Combined string for the alerter / osascript fallbacks (no --source support).
msg="$source — $cmd"
msg="${msg:0:240}"


if [ "$notify" = "0" ] && [ -n "$risk_level" ] && [ "$risk_level" != "low" ]; then
  # Budget the risk label separately — prepending it must never push the
  # command itself (the thing that earned the label) out of the visible cap.
  cmd="[$risk_level risk] $cmd"
  [ -n "$risk_reasons" ] && cmd="$cmd — $risk_reasons"
  [ "${#cmd}" -gt 720 ] && cmd="${cmd:0:720} …[truncated]"
  msg="$source — $cmd"
  msg="${msg:0:260}"
fi

# --- record this pending request so the menu bar can show it -------------
PENDING_DIR="$SUDOOR_STATE_DIR/pending"
req_file=""
active_pid_file=""
island_pid=""
cleanup() {
  # If Claude Code tears this hook down (e.g. the request was resolved in the
  # terminal), take the island with us instead of leaving it at the notch.
  [ -n "${island_pid:-}" ] && kill "$island_pid" 2>/dev/null || true
  [ -n "${req_file:-}" ] && rm -f "$req_file" 2>/dev/null || true
  # Clear the per-session island marker only if it still points at our island.
  if [ -n "${active_pid_file:-}" ] && [ -n "${active_lock:-}" ]; then
    (
      maybe_flock 9
      if [ -f "$active_pid_file" ] && [ "$(cat "$active_pid_file" 2>/dev/null || true)" = "${island_pid:-}" ]; then
        rm -f "$active_pid_file" 2>/dev/null || true
      fi
    ) 9>"$active_lock" 2>/dev/null || true
  fi
}
trap cleanup EXIT INT TERM

if [ -z "$policy_decision" ]; then
mkdir -p "$PENDING_DIR"
req_file="$PENDING_DIR/$$-${RANDOM}.json"
# The record was pre-rendered (JSON-escaped) by the helper above — one printf,
# no extra interpreter. Its directory-entry creation is also what wakes the
# menu bar's kqueue watch, so the blinking dot appears instantly.
[ -n "$pending_json" ] && printf '%s\n' "$pending_json" > "$req_file" 2>/dev/null || true
notify_bar
[ "$native_prompt" = "1" ] || mirror_terminal "${terminal_tool}${terminal_detail:+: $terminal_detail}"

  # --- supersede any stale island from THIS terminal session -------------
  # Claude shows its own in-terminal permission prompt alongside our island.
  # If you answer in the terminal, Claude just proceeds and fires the next
  # tool — but the previous island is still hanging at the notch. A new
  # request from the same terminal (tty) means the previous one was resolved
  # out-of-band, so tear its island down. Keyed by tty so other terminals'
  # islands are left alone.
  SESSION_KEY="${SUDOOR_SESSION_KEY:-$tty_dev}"
  if [ -n "$SESSION_KEY" ]; then
    ACTIVE_DIR="$SUDOOR_STATE_DIR/active"
    mkdir -p "$ACTIVE_DIR" 2>/dev/null || true
    active_pid_file="$ACTIVE_DIR/${SESSION_KEY}.pid"
    active_lock="$ACTIVE_DIR/${SESSION_KEY}.lock"
    (
      maybe_flock 9
      if [ -f "$active_pid_file" ]; then
        old_pid="$(cat "$active_pid_file" 2>/dev/null || true)"
        case "$old_pid" in
          ''|*[!0-9]*) : ;;
          *) if ps -p "$old_pid" -o command= 2>/dev/null | grep -qE '[/ ]island-prompt'; then
               kill -TERM "$old_pid" 2>/dev/null || true
             fi ;;
        esac
      fi
    ) 9>"$active_lock" 2>/dev/null || true
  fi
fi

# --- bring the requesting terminal WINDOW to the front -------------------
# Gated on the menu bar "Show requesting terminal" toggle (shared file,
# default on). Raises the exact window/tab matching this tty for scriptable
# terminals; falls back to app-level activation otherwise. The tty is passed
# as an argv to osascript (no string interpolation → no AppleScript injection).
raise_window() {
  local tty_full="/dev/${tty_dev}"
  case "${TERM_PROGRAM:-}" in
    Apple_Terminal)
      osascript - "$tty_full" >/dev/null 2>&1 <<'OSA' || open -a "Terminal" >/dev/null 2>&1 || true
on run argv
  set targetTTY to item 1 of argv
  tell application "Terminal"
    activate
    repeat with w in windows
      repeat with t in tabs of w
        try
          if tty of t is targetTTY then
            set selected of t to true
            set index of w to 1
          end if
        end try
      end repeat
    end repeat
  end tell
end run
OSA
      ;;
    iTerm.app)
      osascript - "$tty_full" >/dev/null 2>&1 <<'OSA' || open -a "iTerm" >/dev/null 2>&1 || true
on run argv
  set targetTTY to item 1 of argv
  tell application "iTerm"
    activate
    repeat with w in windows
      repeat with t in tabs of w
        repeat with s in sessions of t
          try
            if tty of s is targetTTY then
              select w
              select t
              select s
            end if
          end try
        end repeat
      end repeat
    end repeat
  end tell
end run
OSA
      ;;
    *)
      [ -n "${app:-}" ] && open -a "$app" >/dev/null 2>&1 || true
      ;;
  esac
}

# Record the app you're currently working in, BEFORE we steal focus to raise
# the terminal. Returns "bundleid|AppName" (bundle id may be empty for some
# processes). Captured via System Events so it's whatever is genuinely frontmost
# — your editor, browser, notes, anything — not an assumption.
capture_front_app() {
  osascript 2>/dev/null <<'OSA' || true
tell application "System Events"
  set frontProc to first application process whose frontmost is true
  set bid to ""
  try
    set bid to bundle identifier of frontProc
  end try
  return bid & "|" & (name of frontProc)
end tell
OSA
}

# Hand focus back to the app captured above (your previous window), instead of
# minimizing the terminal and letting macOS dump you on some arbitrary window.
# Prefer the bundle id (exact); fall back to the process name. Uses System
# Events `set frontmost` (raises without relaunching a quit app). Captured
# value is passed as argv → no AppleScript injection.
restore_front_app() {
  local saved="$1" bid nm
  [ -n "$saved" ] || return 0
  bid="${saved%%|*}"; nm="${saved#*|}"
  if [ -n "$bid" ]; then
    osascript - "$bid" >/dev/null 2>&1 <<'OSA' && return 0
on run argv
  tell application "System Events" to set frontmost of (first application process whose bundle identifier is (item 1 of argv)) to true
end run
OSA
  fi
  [ -n "$nm" ] && osascript - "$nm" >/dev/null 2>&1 <<'OSA' || true
on run argv
  tell application "System Events" to set frontmost of (first application process whose name is (item 1 of argv)) to true
end run
OSA
}

# $show_term was read from config.json by the consolidated helper above.
prev_front=""
if [ -z "$policy_decision" ] && [ "$show_term" = "1" ]; then
  # Remember the window you're in before we pull focus to the terminal, so we
  # can return you there after you decide (see restore_front_app below).
  prev_front="$(capture_front_app)"
  raise_window
fi

# --- ask the human -------------------------------------------------------
ISLAND="${ISLAND_PROMPT:-$HOME/Applications/Agentbar.app/Contents/MacOS/island-prompt}"
# Pre-rename installs shipped as sudoor.app.
[ -x "$ISLAND" ] || ISLAND="/Applications/Agentbar.app/Contents/MacOS/island-prompt"   # DMG install
[ -x "$ISLAND" ] || ISLAND="$HOME/Applications/sudoor.app/Contents/MacOS/island-prompt"
[ -x "$ISLAND" ] || ISLAND="$HOME/IslandPrompt/island-prompt"
choice=""
if [ "$policy_decision" = "allow" ]; then
  choice="Approve"
elif [ "$policy_decision" = "deny" ]; then
  choice="Disapprove"
elif [ -x "$ISLAND" ]; then
  # Dynamic Island at the notch (preferred). Source = which terminal is asking.
  # Launched in the background so we can record its PID — a later same-session
  # request (above) uses it to dismiss this island if you answered in the
  # terminal instead. We still block on it via `wait` to capture the click.
  island_out="$(mktemp)"
  # Build args as an array so a bundle path with spaces (e.g. "Visual Studio
  # Code.app") stays a single argument. --app-path lets island-prompt draw the
  # requesting IDE's real logo.
  island_args=( "$cmd" --source "$source" --timeout "$TIMEOUT" )
  [ "$notify" = "1" ] && island_args+=( --notify )
  if [ "$native_prompt" = "1" ]; then
    island_args+=( --persist-after-parent )
    if [ "$notify" = "0" ]; then
      # Codex opens its real terminal prompt as soon as this hook defers.
      # Keep the Island actionable and relay Allow/Deny to that exact TUI.
      island_args+=( --relay-terminal --no-always
        --tty "$tty_dev"
        --term-program "${TERM_PROGRAM:-}"
        --bridge-path "$SUDOOR_STATE_DIR/bar.sock" )
    fi
  fi
  [ "$can_always" = "0" ] && island_args+=( --no-always )
  [ -n "${app_bundle:-}" ] && island_args+=( --app-path "$app_bundle" )
  # Concurrent requests from other sessions each have a pending file; pass a
  # slot index so simultaneous islands offset instead of stacking invisibly.
  slot="$(ls "$PENDING_DIR" 2>/dev/null | wc -l | tr -d '[:space:]')"
  case "$slot" in ''|*[!0-9]*) slot=1 ;; esac
  [ "$slot" -gt 1 ] && island_args+=( --slot "$((slot - 1))" )
  # An independent receipt from the panel distinguishes a launch attempt
  # from a window actually ordered on screen (also for detached Codex UI).
  receipt=""
  if [ -n "$delivery_json" ] && mkdir -p "$SUDOOR_STATE_DIR/delivery" 2>/dev/null; then
    receipt="$(mktemp "$SUDOOR_STATE_DIR/delivery/request.XXXXXXXX" 2>/dev/null || true)"
    [ -z "$receipt" ] || printf '%s' "$delivery_json" > "$receipt" || true
  fi
  if [ "$native_prompt" = "1" ]; then
    # Codex can tear down the hook's entire process group on return. Detach
    # only the notification process and close all inherited hook pipes.
    island_pid="$(AGENTBAR_RECEIPT="$receipt" /usr/bin/python3 -c '
import subprocess, sys
p = subprocess.Popen(sys.argv[1:], start_new_session=True, close_fds=True,
                     stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                     stderr=subprocess.DEVNULL)
print(p.pid)' "$ISLAND" "${island_args[@]}" 2>/dev/null || true)"
  else
    AGENTBAR_RECEIPT="$receipt" "$ISLAND" "${island_args[@]}" >"$island_out" 2>/dev/null &
    island_pid=$!
  fi
  if [ -n "$active_pid_file" ] && [ -n "$active_lock" ]; then
    (
      maybe_flock 9
      printf '%s' "$island_pid" > "$active_pid_file"
      printf '%s' "$request_sig" > "${active_pid_file%.pid}.sig"
    ) 9>"$active_lock" 2>/dev/null || true
  fi
  if [ "$native_prompt" = "1" ]; then
    # Leave the actionable relay island alive while Codex immediately opens
    # its native terminal approval prompt. Clearing island_pid keeps EXIT
    # cleanup from killing the intentionally detached UI.
    island_pid=""
    choice=""
    rm -f "$island_out" 2>/dev/null || true
  else
    wait "$island_pid" 2>/dev/null || true
    [ -z "$receipt" ] || touch "$receipt.done" 2>/dev/null || true
    choice="$(cat "$island_out" 2>/dev/null || true)"
    rm -f "$island_out" 2>/dev/null || true
    # Notify mode never decides — the answer belongs to the CLI prompt.
    [ "$notify" = "1" ] && choice=""
  fi
elif [ "$notify" = "1" ]; then
  # No island binary — nothing to notify with; the CLI prompt stands alone.
  choice=""
elif command -v alerter >/dev/null 2>&1; then
  # alerter prints the clicked action (or @CLOSED / @TIMEOUT) to stdout
  # No sound — the island path is silent; fallbacks shouldn't differ.
  choice="$(alerter \
    -title "Claude needs permission" \
    -message "$msg" \
    -actions Approve \
    -closeLabel Disapprove \
    -timeout "$TIMEOUT" 2>/dev/null || true)"
  # The close button is labeled "Disapprove" — honor that label as a real
  # deny (@CLOSED); only @TIMEOUT/empty defer to the CLI.
  [ "$choice" = "@CLOSED" ] && choice="Disapprove"
else
  # fallback: modal dialog via osascript (msg + timeout passed as argv — no injection)
  choice="$(osascript - "$msg" "$TIMEOUT" <<'OSA' 2>/dev/null || true
on run argv
  set msgText to item 1 of argv
  set timeoutSecs to (item 2 of argv) as integer
  try
    -- Deny is the default: a stray Return right after the dialog steals
    -- focus must not approve a possibly high-risk command.
    -- No cancel button: clicking a cancel-designated button throws -128 and
    -- would turn a real Disapprove click into a defer. Esc is simply ignored;
    -- the give-up timeout defers to the CLI like the island does.
    set a to button returned of (display dialog msgText with title "Claude needs permission" \
      buttons {"Disapprove","Approve"} default button "Disapprove" \
      with icon caution giving up after timeoutSecs)
    return a
  on error number -128
    -- Esc defers to the CLI prompt, same as island dismissal — it is not a
    -- hard deny. Note: no apostrophes in this heredoc; the macOS bash 3.2
    -- command-substitution parser miscounts quotes inside heredocs.
    return ""
  end try
end run
OSA
)"
fi

# --- translate the click into Claude's decision contract -----------------
emit() { printf '{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"%s"}}}\n' "$1"; }

# Allow AND apply Claude's native don't-ask-again permission suggestion (the
# island's "Always" button). When an older caller provides no suggestions,
# fall back to an exact local-settings rule for this request.
emit_allow_always() {
  /usr/bin/python3 -c 'import json,sys
try:
    request = json.loads(sys.argv[1])
except Exception:
    request = {}
suggestions = request.get("permission_suggestions")
if not isinstance(suggestions, list) or not suggestions:
    rule = {"toolName": sys.argv[2]}
    if sys.argv[3]:
        rule["ruleContent"] = sys.argv[3]
    suggestions = [{"type":"addRules", "rules":[rule], "behavior":"allow", "destination":"localSettings"}]
decision = {"behavior":"allow", "updatedPermissions":suggestions}
print(json.dumps({"hookSpecificOutput":{"hookEventName":"PermissionRequest", "decision":decision}}, separators=(",", ":")))' \
    "$INPUT" "$tool" "$detail"
}

outcome="deferred"
decided=0
case "$choice" in
  Approve)        emit allow; outcome="$([ -n "$policy_decision" ] && printf '%s' "$policy_outcome" || printf approved)"; decided=1; mirror_terminal_result "Allowed" ;;
  AlwaysApprove)  # A suggestion-less request never showed "Always"; if a stale
                  # island returns it anyway, allow once — don't invent a rule
                  # the terminal never offered. Generic adapters (no
                  # permission_suggestions field semantics) keep the fallback.
                  if [ "$can_always" = "0" ] && printf '%s' "$INPUT" | grep -q '"tool_name"'; then
                    emit allow; outcome="approved"
                  else
                    emit_allow_always; outcome="approved_always"
                  fi
                  decided=1; mirror_terminal_result "Always allowed" ;;
  Disapprove)     emit deny;  outcome="$([ -n "$policy_decision" ] && printf '%s' "$policy_outcome" || printf denied)"; decided=1; mirror_terminal_result "Denied" ;;
  *)              [ -z "$policy_decision" ] && mirror_terminal_result "Open in terminal" ;;   # timeout/dismiss -> CLI
esac
# Announced at the notch, answered in the CLI. A policy decision is still
# recorded as what it was (auto_allowed / auto_denied), not as "notified".
if [ -z "$policy_decision" ] && { [ "$notify" = "1" ] || [ "$native_prompt" = "1" ]; }; then
  outcome="notified"
fi

# Return focus to the window you were working in once you've decided — but NOT
# on timeout, since that defers to the in-terminal CLI prompt, which must stay
# visible (and focused) for you to answer it.
[ "$decided" = "1" ] && [ "$show_term" = "1" ] && restore_front_app "$prev_front" || true

# Atomically update the handled counter (config.json) AND append bounded
# history (history.jsonl), under one exclusive flock shared with IslandBar.app.
# This is the fix for the counter/history races under concurrent terminals.
/usr/bin/python3 - "$SUDOOR_STATE_DIR" "$agent_name" "$term" "$project" "${cwd:-$PWD}" "$tool" "$detail" "$outcome" "$decided" "$risk_level" "$risk_reasons" "$policy_effect" "$policy_rule_id" "$policy_source" "$policy_delegate" "$git_base" <<'PY' 2>/dev/null || true
import json, os, sys, time, fcntl
base, agent, term, project, cwd, tool, detail, outcome, decided, risk, reasons, effect, rule_id, policy_source, delegate, git_base = sys.argv[1:17]
os.makedirs(base, exist_ok=True)
cfgp  = os.path.join(base, "config.json")
histp = os.path.join(base, "history.jsonl")
with open(os.path.join(base, ".state.lock"), "w") as lf:
    fcntl.flock(lf, fcntl.LOCK_EX)
    # An existing but unreadable config must not be replaced by {"count": n}:
    # that would wipe every app setting. Skip the counter bump instead.
    cfg = None
    if not os.path.exists(cfgp):
        cfg = {}
    else:
        try:
            loaded = json.load(open(cfgp))
            cfg = loaded if isinstance(loaded, dict) else None
        except Exception:
            cfg = None
    if cfg is not None:
        cfg.setdefault("showTerminal", True)
        cfg["count"] = int(cfg.get("count", 0)) + (1 if decided == "1" else 0)
        tmp = cfgp + ".tmp"; json.dump(cfg, open(tmp, "w"), sort_keys=True); os.replace(tmp, cfgp)
    try:    lines = open(histp).read().splitlines()
    except Exception: lines = []
    lines.append(json.dumps({"agent": agent, "term": term, "project": project, "cwd": cwd, "tool": tool,
                             "detail": detail[:120], "outcome": outcome, "risk": risk,
                             "riskReasons": [x for x in reasons.split(",") if x],
                             "policyEffect": effect, "ruleId": rule_id,
                             "policySource": policy_source, "delegate": delegate,
                             "gitBase": git_base,
                             "time": int(time.time())}, sort_keys=True))
    lines = lines[-200:]
    tmph = histp + ".tmp"; open(tmph, "w").write("\n".join(lines) + "\n"); os.replace(tmph, histp)
PY
notify_bar
exit 0
