from __future__ import annotations

import json
import os
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

BIN = str(Path(__file__).resolve().parent.parent / "agent-awake")


class AgentAwakeTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmpdir = tempfile.TemporaryDirectory()
        self.state_dir = Path(self.tmpdir.name) / "state"
        self.env = os.environ.copy()
        self.env["AGENT_AWAKE_STATE_DIR"] = str(self.state_dir)
        self.env["AGENT_AWAKE_DRY_RUN"] = "1"
        self.env["AGENT_AWAKE_TIMEOUT_SEC"] = "1800"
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

        # Stopping codex keeps antigravity active
        r3 = self.run_cli("stop", "codex", payload={"session_id": "s1", "hook_event_name": "Interrupt"})
        self.assertEqual(r3.returncode, 0)
        self.assertEqual(r3.stdout, "")
        self.assertEqual(len(self.active_files()), 1)

        # Stopping antigravity clears all turns and emits valid protojson
        r4 = self.run_cli("stop", "antigravity", payload={"conversationId": "c1"})
        self.assertEqual(r4.returncode, 0)
        self.assertEqual(json.loads(r4.stdout), {"decision": "allow"})
        self.assertEqual(len(self.active_files()), 0)

    def test_touch_refreshes_only_existing_session(self) -> None:
        # Touching a non-existent session must NOT create one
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
        # Dead host PID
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
        # Expired heartbeat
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

    def test_reset_clears_all(self) -> None:
        self.run_cli("start", "codex", payload={"session_id": "a"})
        self.run_cli("start", "claude", payload={"session_id": "b"})
        self.assertEqual(len(self.active_files()), 2)
        r = self.run_cli("reset")
        self.assertEqual(r.returncode, 0)
        self.assertEqual(len(self.active_files()), 0)


if __name__ == "__main__":
    unittest.main()
