import datetime
import json
import os
from pathlib import Path
import runpy
import subprocess
import tempfile
import time
import unittest
import uuid

root = Path(__file__).resolve().parent.parent
m = runpy.run_path(str(root / "Scripts/agent-monitor.py"))
session = str(uuid.uuid4())
stamp = "2026-10-10T01:02:03.123Z"


class MonitorTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name)
        self.path = self.home / "log.jsonl"

    def test_codex_partial_tail_usage_and_completion(self):
        log = m["Transcript"]("Codex", self.path)
        def line(kind, **pl):
            return json.dumps(dict(timestamp=stamp, type=kind, payload=pl))+"\n"
        body = line("session_meta", id=session, cwd="/tmp") + line("event_msg", type="task_started")
        body += line("event_msg", type="token_count", info={"total_token_usage":{"total_tokens":100},"last_token_usage":{"total_tokens":100}})
        body += line("token_usage_record", usage={"total_tokens":100}, response_id="a") * 2
        self.path.write_text(body + line("event_msg", type="task_complete").strip())
        log.update(self.path.stat(), 0)
        self.assertEqual(log.phase, "Working")
        self.assertTrue(log.modern)
        self.assertEqual(sum(log.records.values()), 100)
        with self.path.open("a") as f:
            f.write("\n")
        log.update(self.path.stat(), 0)
        self.assertEqual(log.summary(log.updated)["phase"], "Completed")
        self.path.write_text(line("event_msg", type="turn_aborted"))
        log.update(self.path.stat(), 0)
        self.assertEqual(log.phase, "Stopped")
        self.assertFalse(log.records)

    def test_claude(self):
        log = m["Transcript"]("Claude", self.path)
        event = dict(timestamp=stamp, type="assistant", sessionId=session, cwd="/tmp",
            message=dict(id="a", usage=dict(input_tokens=3, output_tokens=5),
                         content=[dict(type="tool_use", name="AskUserQuestion")]))
        log.consume(event, 0)
        self.assertEqual(log.phase, "Needs input")
        self.assertEqual(log.summary(log.updated + 901)["phase"], "Idle")
        event["message"].update(content=[],stop_reason="end_turn")
        log.consume(event, 0)
        self.assertEqual(log.phase, "Completed")
        self.assertEqual(sum(log.records.values()), 8)
        self.assertFalse(m["Transcript"]("Claude", self.path).records)
        child = m["Transcript"]("Claude", self.home / "subagents" / "log")
        child.consume(event, log.updated+1)
        self.assertFalse(child.records)
        self.assertIsNone(child.summary(log.updated))

    def test_hook_registration_and_missing_receipt(self):
        checker = m["status"]
        self.assertEqual(checker("Codex", {}, {}), "Not registered")
        self.assertEqual(checker("Claude", {"disableAllHooks":True}, {}), "Hooks disabled")
        for name in m["HOOKS"].values():
            file = self.home/"bin"/name
            file.parent.mkdir(exist_ok=True)
            file.touch()
            file.chmod(0o700)
        original = checker.__globals__["HOME"]
        self.addCleanup(checker.__globals__.__setitem__, "HOME", original)
        checker.__globals__["HOME"] = self.home
        cmd = "~/bin/sudoor-codex-hook.sh"
        cfg = {"hooks":{"PermissionRequest":[{"hooks":[{"type":"command","command":cmd}]}]}}
        for trust, expected in [("modified","Review in /hooks"), ("trusted","Registered"), ("disabled","Disabled in /hooks")]:
            self.assertEqual(checker("Codex", cfg, {("permissionRequest",cmd):trust}), expected)
        request = self.home/"delivery/request.test"
        request.parent.mkdir()
        request.write_text(json.dumps(dict(session=session, time=120, agent="codex")))
        self.assertEqual(m["deliveries"](self.home,130)[0]["Codex"][1],"No display receipt")
        Path(str(request)+".shown").touch()
        self.assertEqual(m["deliveries"](self.home,130)[0]["Codex"][1],"Shown")
        self.assertEqual(m["deliveries"](self.home,130)[1][session]["phase"],"Needs approval")
        self.assertFalse(m["deliveries"](self.home,155)[1])

    def test_daily_guard(self):
        counts = {"Claude":500000,"Codex":500000}
        config = dict(rateClaude=1,rateCodex=3,dailyUSD=2,dailyTokens=2000000,guardPrompts=True)
        stats = m["budget"](config,counts)
        self.assertEqual(stats["fraction"],1)
        self.assertEqual(stats["usd"],2)
        state = self.home/".island"
        m["atomic"](state/"config.json", config)
        target = state/"monitor/status.json"
        stats["day"] = datetime.date.today().isoformat()
        m["atomic"](target,stats)
        def guard():
            return subprocess.check_output([str(root/"hooks/agentbar-limit")],env=dict(os.environ,HOME=str(self.home)))
        self.assertEqual(json.loads(guard())["decision"],"block")
        os.utime(target,(time.time()-120,)*2)
        self.assertFalse(guard())
        config.update(guardPrompts=False)
        m["atomic"](target,stats)
        m["atomic"](state/"config.json",config)
        self.assertFalse(guard())


if __name__ == "__main__":
    unittest.main()
