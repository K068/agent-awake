from __future__ import annotations

import datetime
import importlib.machinery
import importlib.util
import json
import os
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

BIN = str(Path(__file__).resolve().parent.parent / "agent-awake")


def load_module():
    loader = importlib.machinery.SourceFileLoader("agent_awake_mod", BIN)
    spec = importlib.util.spec_from_loader(loader.name, loader)
    mod = importlib.util.module_from_spec(spec)
    loader.exec_module(mod)
    return mod


class AgentAwakeTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmpdir = tempfile.TemporaryDirectory()
        self.state_dir = Path(self.tmpdir.name) / "state"
        self.env = os.environ.copy()
        self.env["AGENT_AWAKE_STATE_DIR"] = str(self.state_dir)
        self.env["AGENT_AWAKE_DRY_RUN"] = "1"
        self.env["AGENT_AWAKE_TIMEOUT_SEC"] = "1800"
        self.env["AGENT_AWAKE_ERROR_STALE_SEC"] = "120"
        self.env["AGENT_AWAKE_MIN_BATT"] = "0"

    def tearDown(self) -> None:
        self.tmpdir.cleanup()

    def run_cli(self, *args: str, payload: dict | None = None) -> subprocess.CompletedProcess:
        stdin_text = json.dumps(payload) if payload is not None else ""
        return subprocess.run(
            ["python3", BIN, *args],
            input=stdin_text,
            text=True,
            capture_output=True,
            env=self.env,
            check=False,
        )

    def active_files(self) -> list[Path]:
        active = self.state_dir / "active"
        return sorted(active.glob("*.json")) if active.exists() else []

    def test_parallel_reference_counting(self) -> None:
        r1 = self.run_cli("start", "codex", payload={"session_id": "s1"})
        self.assertEqual(r1.returncode, 0)
        self.assertEqual(r1.stdout, "")
        self.assertEqual(len(self.active_files()), 1)

        r2 = self.run_cli("start", "antigravity", payload={"conversationId": "c1"})
        self.assertEqual(r2.returncode, 0)
        self.assertEqual(json.loads(r2.stdout), {})
        self.assertEqual(len(self.active_files()), 2)

        r3 = self.run_cli("stop", "codex", payload={"session_id": "s1", "hook_event_name": "Interrupt"})
        self.assertEqual(r3.returncode, 0)
        self.assertEqual(r3.stdout, "")
        self.assertEqual(len(self.active_files()), 1)

        r4 = self.run_cli("stop", "antigravity", payload={"conversationId": "c1"})
        self.assertEqual(r4.returncode, 0)
        self.assertEqual(json.loads(r4.stdout), {"decision": "allow"})
        self.assertEqual(len(self.active_files()), 0)

    def test_touch_refreshes_only_existing_session(self) -> None:
        r0 = self.run_cli("touch", "claude", payload={"session_id": "missing"})
        self.assertEqual(r0.returncode, 0)
        self.assertEqual(len(self.active_files()), 0)

        self.run_cli("start", "claude", payload={"session_id": "c-live"})
        f = self.state_dir / "active" / "claude-c-live.json"
        before = json.loads(f.read_text())["updated_at"]
        time.sleep(0.05)
        self.run_cli("touch", "claude", payload={"session_id": "c-live"})
        after = json.loads(f.read_text())["updated_at"]
        self.assertGreater(after, before)

    def test_stale_and_dead_pid_reaping(self) -> None:
        active = self.state_dir / "active"
        active.mkdir(parents=True, exist_ok=True)
        (active / "codex-dead.json").write_text(
            json.dumps(
                {
                    "agent": "codex",
                    "session": "dead",
                    "started_at": time.time(),
                    "updated_at": time.time(),
                    "host_pid": 999999,
                    "host_hint": "codex",
                }
            )
        )
        (active / "claude-old.json").write_text(
            json.dumps(
                {
                    "agent": "claude",
                    "session": "old",
                    "started_at": time.time() - 5000,
                    "updated_at": time.time() - 5000,
                }
            )
        )
        r = self.run_cli("status")
        self.assertEqual(r.returncode, 0)
        self.assertEqual(len(self.active_files()), 0)
        self.assertIn("Active turns  : 0", r.stdout)

    def test_antigravity_canceled_transcript_reaps_immediately(self) -> None:
        tp = Path(self.tmpdir.name) / "transcript.jsonl"
        now_iso = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        tp.write_text(json.dumps({"type": "PLANNER_RESPONSE", "status": "RUNNING", "created_at": now_iso}) + "\n")

        self.run_cli("start", "antigravity", payload={"conversationId": "ag-cancel", "transcriptPath": str(tp)})
        self.assertEqual(len(self.active_files()), 1)

        # Simulate Antigravity canceling without firing Stop hook
        tp.write_text(json.dumps({"type": "PLANNER_RESPONSE", "status": "CANCELED", "created_at": now_iso}) + "\n")
        r = self.run_cli("status")
        self.assertEqual(r.returncode, 0)
        self.assertEqual(len(self.active_files()), 0)

    def test_antigravity_error_message_respects_retry_window(self) -> None:
        tp = Path(self.tmpdir.name) / "err_transcript.jsonl"
        now = time.time()
        fresh_iso = datetime.datetime.fromtimestamp(now, datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        tp.write_text(json.dumps({"type": "ERROR_MESSAGE", "status": "DONE", "created_at": fresh_iso}) + "\n")

        self.run_cli("start", "antigravity", payload={"conversationId": "ag-err", "transcriptPath": str(tp)})
        # Fresh ERROR_MESSAGE during active retry window must NOT be reaped
        self.run_cli("status")
        self.assertEqual(len(self.active_files()), 1)

        # Once silent past ERROR_STALE_SEC (120s), it MUST be reaped
        old_ts = now - 200
        old_iso = datetime.datetime.fromtimestamp(old_ts, datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        tp.write_text(json.dumps({"type": "ERROR_MESSAGE", "status": "DONE", "created_at": old_iso}) + "\n")
        os.utime(tp, (old_ts, old_ts))
        sf = self.state_dir / "active" / "antigravity-ag-err.json"
        d = json.loads(sf.read_text())
        d["updated_at"] = old_ts
        sf.write_text(json.dumps(d))
        self.run_cli("status")
        self.assertEqual(len(self.active_files()), 0)

    def test_codex_and_claude_transcript_cancel_reaping(self) -> None:
        now = time.time()
        old_ts = now - 10
        old_iso = datetime.datetime.fromtimestamp(old_ts, datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")

        codex_tp = Path(self.tmpdir.name) / "codex.jsonl"
        codex_tp.write_text(json.dumps({"type": "event_msg", "timestamp": old_iso, "payload": {"type": "turn_aborted"}}) + "\n")
        claude_tp = Path(self.tmpdir.name) / "claude.jsonl"
        claude_tp.write_text(json.dumps({"type": "user", "timestamp": old_iso, "message": "[Request interrupted by user]"}) + "\n")

        active = self.state_dir / "active"
        active.mkdir(parents=True, exist_ok=True)
        (active / "codex-c1.json").write_text(json.dumps({"agent": "codex", "session": "c1", "started_at": old_ts, "updated_at": old_ts, "transcript_path": str(codex_tp)}))
        (active / "claude-c2.json").write_text(json.dumps({"agent": "claude", "session": "c2", "started_at": old_ts, "updated_at": old_ts, "transcript_path": str(claude_tp)}))

        self.run_cli("status")
        self.assertEqual(len(self.active_files()), 0)

    def test_external_display_parser(self) -> None:
        mod = load_module()
        internal_only = json.dumps({
            "SPDisplaysDataType": [
                {"spdisplays_ndrvs": [{"_name": "Color LCD", "spdisplays_connection_type": "spdisplays_internal", "spdisplays_display_type": "spdisplays_built-in_retinaLCD"}]}
            ]
        })
        with_external = json.dumps({
            "SPDisplaysDataType": [
                {"spdisplays_ndrvs": [
                    {"_name": "Color LCD", "spdisplays_connection_type": "spdisplays_internal", "spdisplays_display_type": "spdisplays_built-in_retinaLCD"},
                    {"_name": "LG UltraFine", "spdisplays_connection_type": "spdisplays_displayport", "spdisplays_display_type": "spdisplays_display"},
                ]}
            ]
        })
        self.assertFalse(mod.parse_has_external_display(internal_only))
        self.assertTrue(mod.parse_has_external_display(with_external))

    def test_reset_clears_all(self) -> None:
        self.run_cli("start", "codex", payload={"session_id": "a"})
        self.run_cli("start", "claude", payload={"session_id": "b"})
        self.assertEqual(len(self.active_files()), 2)
        r = self.run_cli("reset")
        self.assertEqual(r.returncode, 0)
        self.assertEqual(len(self.active_files()), 0)


if __name__ == "__main__":
    unittest.main()
