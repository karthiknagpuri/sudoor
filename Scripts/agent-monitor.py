#!/usr/bin/python3
"""Local, incremental Claude Code and Codex monitor. No model or network calls."""
import datetime as dt
import json
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time

HOME = Path.home()
STATE = HOME / ".island"
CODEX = Path(os.getenv("CODEX_HOME") or HOME / ".codex")
CLAUDE = Path(os.getenv("CLAUDE_CONFIG_DIR") or HOME / ".claude")
PROVIDERS = ("Claude", "Codex")
HOOKS = {"Claude": "claude-permission-hook.sh", "Codex": "sudoor-codex-hook.sh"}
UUID = re.compile(r"[a-fA-F0-9]{8}(?:-[a-fA-F0-9]{4}){3}-[a-fA-F0-9]{12}")
LIMIT_COMMAND = "~/bin/agentbar-limit"
CONFIGS = {"Claude": CLAUDE / "settings.json", "Codex": CODEX / "hooks.json"}


def read(path):
    try:
        value = json.loads(path.read_bytes())
        return value if isinstance(value, dict) else {}
    except (ValueError, OSError):
        return {}


def atomic(path, data):
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as f:
        f.write(json.dumps(data, allow_nan=False).encode())
    os.replace(f.name, path)


def commands(config, event):
    hooks = config.get("hooks")
    if not isinstance(hooks, dict):
        return
    groups = hooks.get(event)
    if not isinstance(groups, list):
        return
    for group in groups:
        if isinstance(group, dict) and isinstance(group.get("hooks"), list):
            for item in group["hooks"]:
                if isinstance(item, dict) and item.get("type") == "command":
                    yield item.get("command", "")


def codex_trust():
    # Use the CLI's own hook resolver. Never compute or edit a trust hash.
    cli = next((p for p in ("/opt/homebrew/bin/codex", "/usr/local/bin/codex",
                str(HOME / ".local/bin/codex"), shutil.which("codex")) if p and os.access(p, os.X_OK)), None)
    if not cli:
        return {}
    def send(proc, method, params, index=None):
        req = dict(method=method, params=params)
        if index:
            req["id"] = index
        proc.stdin.write(json.dumps(req) + "\n")
        proc.stdin.flush()
        if index:
            for line in proc.stdout:
                value = json.loads(line)
                if value.get("id") == index:
                    return value.get("result", {})
            raise OSError("Codex stopped")
    p = subprocess.Popen([cli, "app-server", "--listen", "stdio://"], cwd=HOME,
                         stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                         text=True, env=dict(os.environ, PATH="/opt/homebrew/bin:/usr/local/bin:"+os.defpath))
    def timeout(*_):
        raise TimeoutError()
    previous = signal.signal(signal.SIGALRM, timeout)
    try:
        signal.alarm(8)
        send(p, "initialize", {"clientInfo": {"name": "agentbar", "version": "1"},
             "capabilities": {"experimentalApi": True}}, 1)
        send(p, "initialized", {})
        result = send(p, "hooks/list", {"cwds": [str(HOME)]}, 2)
        return {(h["eventName"], h.get("command")): h["trustStatus"] if h["enabled"] else "disabled"
                for item in result.get("data", []) for h in item["hooks"]}
    finally:
        signal.alarm(0)
        signal.signal(signal.SIGALRM, previous)
        p.terminate()
        try:
            p.wait(timeout=1)
        except subprocess.TimeoutExpired:
            p.kill()
            p.wait()
        p.stdin.close()
        p.stdout.close()


def status(provider, config, trust, limit=False):
    filename = "agentbar-limit" if limit else HOOKS[provider]
    event = "UserPromptSubmit" if limit else "PermissionRequest"
    if config.get("disableAllHooks"):
        return "Hooks disabled"
    path = HOME / "bin" / filename
    valid = (str(path), "~/bin/" + filename, '"$HOME/bin/' + filename + '"')
    match = next((c for c in commands(config, event) if c in valid), None)
    if not match:
        return "Not registered"
    if not os.access(path, os.X_OK) or (not limit and not os.access(HOME / "bin" / HOOKS["Claude"], os.X_OK)):
        return "Script missing"
    if provider == "Codex":
        review = trust.get((event[:1].lower()+event[1:], match))
        if review in ("untrusted", "modified"):
            return "Review in /hooks"
        if review == "disabled":
            return "Disabled in /hooks"
        if review not in ("trusted", "managed"):
            return "Check /hooks"
    return "Registered"


def timestamp(s):
    if not isinstance(s, str):
        return 0
    try:
        return dt.datetime.fromisoformat(s.replace("Z", "+00:00")).timestamp()
    except (ValueError, OverflowError, OSError):
        return 0


def number(v):
    return v if isinstance(v, int) and 0 <= v <= 10**14 else 0


class Transcript:
    """Only retain IDs, state, path, timestamps and today's usage counters."""
    def __init__(self, provider, path):
        self.provider = provider
        self.path = path
        self.offset = self.inode = self.updated = 0
        self.session = self.cwd = ""
        self.phase = "Idle"
        self.records = {}
        self.legacy = 0
        self.cumulative = None
        self.modern = False
        self.child = "subagents" in path.parts

    def event(self, when, phase):
        if when >= self.updated:
            self.updated = when
            self.phase = phase

    def consume(self, d, start):
        when = timestamp(d.get("timestamp"))
        kind = d.get("type")
        if self.provider == "Claude":
            if kind not in ("assistant", "user", "system"):
                return
            if d.get("isSidechain"):
                self.child = True
            self.cwd = d.get("cwd") or self.cwd
            self.session = d.get("sessionId") or d.get("session_id") or self.session
            if kind == "user":
                self.event(when, "Working")
            elif kind == "system" and d.get("subtype") in ("turn_duration", "turn_end"):
                self.event(when, "Completed")
            elif kind == "assistant":
                msg = d.get("message") or {}
                usage = msg.get("usage")
                if usage and when >= start:
                    key = (msg.get("id") or self.offset, d.get("requestId"))
                    self.records[key] = sum(number(usage.get(k)) for k in
                        ("input_tokens", "output_tokens", "cache_read_input_tokens", "cache_creation_input_tokens"))
                question = any(isinstance(x, dict) and x.get("type") == "tool_use" and
                               x.get("name") in ("AskUserQuestion", "ExitPlanMode") for x in msg.get("content") or [])
                phase = {"end_turn":"Completed", "stop_sequence":"Completed", "max_tokens":"Stopped"}.get(msg.get("stop_reason"), "Working")
                self.event(when, "Needs input" if question else phase)
            return
        pl = d.get("payload") or {}
        if kind == "session_meta":
            self.session = pl.get("id") or pl.get("session_id") or ""
            self.cwd = pl.get("cwd") or ""
            self.child = isinstance(pl.get("source"), dict) and "subagent" in pl["source"]
        elif kind == "turn_context":
            self.cwd = pl.get("cwd") or self.cwd
        elif kind == "token_usage_record":
            self.modern = True
            if when >= start:
                usage = pl["usage"]
                self.records[pl.get("response_id") or (self.session, self.offset)] = (
                    number(usage.get("total_tokens")) or number(usage.get("input_tokens")) + number(usage.get("output_tokens")))
        elif kind == "event_msg":
            event = pl.get("type")
            phase = {"task_started":"Working", "turn_started":"Working", "task_complete":"Completed",
                     "turn_complete":"Completed", "turn_aborted":"Stopped", "request_user_input":"Needs input",
                     "exec_approval_request":"Needs approval", "apply_patch_approval_request":"Needs approval"}.get(event)
            if phase:
                self.event(when, phase)
            if event == "token_count" and not self.modern:
                info = pl.get("info") or {}
                total = (info.get("total_token_usage") or {}).get("total_tokens")
                if isinstance(total, int):
                    if when >= start:
                        last = number((info.get("last_token_usage") or {}).get("total_tokens"))
                        self.legacy += max(0, total - self.cumulative) if self.cumulative is not None else last
                    self.cumulative = total
        elif kind == "response_item":
            typ = pl.get("type")
            if typ in ("function_call", "custom_tool_call", "function_call_output", "custom_tool_call_output"):
                self.event(when, "Needs input" if pl.get("name") in
                           ("request_user_input", "functions.request_user_input") else "Working")
            elif typ == "message" and pl.get("role") == "user":
                self.event(when, "Working")

    def update(self, stat, start):
        if stat.st_ino != self.inode or stat.st_size < self.offset:
            self.__init__(self.provider, self.path)
            self.inode = stat.st_ino
        if stat.st_size <= self.offset:
            return
        with self.path.open("rb") as f:
            f.seek(self.offset)
            while f.tell() < stat.st_size:
                line = f.readline()
                if not line.endswith(b"\n"):
                    break
                self.offset = f.tell()
                try:
                    self.consume(json.loads(line), start)
                except (ValueError, TypeError, KeyError, AttributeError, RecursionError):
                    continue

    def summary(self, now):
        if self.child or not isinstance(self.session, str) or not UUID.fullmatch(self.session):
            return
        if not isinstance(self.cwd, str) or not self.cwd.startswith("/") or not self.updated:
            return
        phase = self.phase
        if phase in ("Working", "Needs input", "Needs approval") and now-self.updated > 900:
            phase = "Idle"
        return dict(provider=self.provider, id=self.session, cwd=self.cwd, phase=phase, time=self.updated)


def deliveries(state, now):
    latest = {}
    waiting = {}
    for p in (state / "delivery").glob("request.*"):
        if p.name.endswith((".shown", ".done")):
            continue
        data = read(p)
        stamp = data.get("time")
        if not isinstance(stamp, (int, float)):
            continue
        age = now - stamp
        shown = p.with_name(p.name + ".shown")
        if age > 86400:
            for file in (p, shown, p.with_name(p.name + ".done")):
                try:
                    file.unlink()
                except OSError:
                    pass
            continue
        agent = "Codex" if data.get("agent") == "codex" else "Claude"
        if stamp > latest.get(agent, (0,))[0]:
            latest[agent] = (stamp, "Shown" if shown.exists() else ("No display receipt" if age > 8 else "Opening"))
        sid = data.get("session")
        if isinstance(sid, str) and UUID.fullmatch(sid) and age < 30 and not p.with_name(p.name + ".done").exists():
            if stamp > waiting.get(sid, {}).get("time", 0):
                waiting[sid] = dict(provider=agent, id=sid, cwd=data.get("cwd") or "",
                    phase="Needs input" if data.get("question") else "Needs approval", time=stamp)
    return latest, waiting


def budget(config, counts):
    # A blended price is set by the user. Never assume a subscription price.
    rates = {k: config.get("rate" + k, 0) for k in PROVIDERS}
    cost = sum(counts[k] * rates[k] / 1_000_000 for k in PROVIDERS)
    tokens = sum(counts.values())
    fraction = max(cost / config["dailyUSD"] if config.get("dailyUSD", 0) > 0 else 0,
                   tokens / config["dailyTokens"] if config.get("dailyTokens", 0) > 0 else 0)
    return dict(tokens=tokens, usd=cost, counts=counts, fraction=fraction,
                unpriced=[k for k in PROVIDERS if counts[k] and not rates[k]])


class Monitor:
    def __init__(self):
        self.files = {}
        self.trust = {}
        self.check_at = self.scan_at = 0
        self.signature = self.day = None

    def snapshot(self, now):
        day = dt.datetime.fromtimestamp(now).replace(hour=0, minute=0, second=0, microsecond=0)
        if self.day != day:
            self.day = day
            self.files.clear()
            self.scan_at = 0
        if now >= self.scan_at:
            paths = {}
            for provider, base in (("Claude", CLAUDE / "projects"), ("Codex", CODEX / "sessions")):
                for path in base.rglob("*.jsonl"):
                    try:
                        if not path.is_symlink() and path.stat().st_mtime >= now-7*86400:
                            paths[path] = self.files.get(path) or Transcript(provider, path)
                    except OSError:
                        continue
            self.files = paths
            self.scan_at = now + 6
        sessions = {}
        indexed = {k: {} for k in PROVIDERS}
        legacy = 0
        for path, item in self.files.items():
            try:
                item.update(path.stat(), day.timestamp())
            except OSError:
                continue
            indexed[item.provider].update(item.records)
            if not item.modern:
                legacy += item.legacy
            row = item.summary(now)
            if row and row["time"] > sessions.get(row["id"], {}).get("time", 0):
                sessions[row["id"]] = row
        counts = {k: sum(v.values()) for k, v in indexed.items()}
        counts["Codex"] += legacy
        signals, waiting = deliveries(STATE, now)
        for sid, row in waiting.items():
            old = sessions.get(sid, {})
            if old.get("time", 0) <= row["time"]:
                sessions[sid] = row
        rows = sorted(sessions.values(), key=lambda v: -v["time"])
        configs = {k: read(path) for k, path in CONFIGS.items()}
        paths = [CODEX / "config.toml", CODEX / "hooks.json", STATE / "monitor" / "refresh"]
        signature = tuple(p.stat().st_mtime_ns if p.is_file() else 0 for p in paths)
        if self.signature != signature or now >= self.check_at:
            self.signature = signature
            try:
                self.trust = codex_trust() if CODEX.is_dir() else {}
            except (OSError, ValueError, KeyError, TypeError, AttributeError):
                self.trust = {}
            self.check_at = now + (900 if self.trust else 120)
        health = []
        for k, config in configs.items():
            last, receipt = signals.get(k, (0, "No recent prompt"))
            health.append(dict(provider=k, registration=status(k, config, self.trust),
                               guardStatus=status(k, config, self.trust, True), last=last, receipt=receipt))
        return dict(day=day.date().isoformat(), health=health, sessions=rows[:100],
                    **budget(read(STATE / "config.json"), counts))


def run():
    monitor = Monitor()
    parent = os.getppid()
    snapshot = STATE / "monitor" / "status.json"
    previous = None
    published = 0
    while os.getppid() == parent and parent > 1:
        now = time.time()
        try:
            current = monitor.snapshot(now)
            if previous != current or now-published >= 30:
                atomic(snapshot, current)
                previous, published = current, now
        except (OSError, ValueError, TypeError, OverflowError):
            # Transient edits or a missing file must not kill the worker.
            pass
        time.sleep(3)


if __name__ == "__main__":
    os.umask(0o077)
    run()

