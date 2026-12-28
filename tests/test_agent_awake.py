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
        self.env.pop("CMUX_SURFACE_ID", None)
        self.env.pop("CMUX_WORKSPACE_ID", None)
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

    def test_cmux_panes(self):
        self.assertNotEqual(self.run_cli("status", "--here").returncode, 0)
        self.env["CMUX_WORKSPACE_ID"] = "ws"
        for pane in ("one", "two"):
            self.env["CMUX_SURFACE_ID"] = pane
            self.run_cli("start", "codex", payload={})
        self.assertEqual(len(self.active_files()), 2)
        result = self.run_cli("status", "--here")
        self.assertIn("cmux=ws/two", result.stdout, result.stderr)
        self.assertNotIn("ws/one", result.stdout)
        self.run_cli("stop", "codex", payload={})
        self.assertEqual([f.name for f in self.active_files()], ["codex-cmux-one.json"])

    def test_cmux_resume_keeps_agent_identity(self):
        for pane in ("one", "two"):
            self.env["CMUX_SURFACE_ID"] = pane
            self.run_cli("start", "claude", payload={"session_id": "saved"})
        self.assertEqual(len(self.active_files()), 1)
        self.assertEqual(json.loads(self.active_files()[0].read_text())["cmux_surface"], "two")
        self.run_cli("stop", "claude", payload={"session_id": "saved"})
        self.assertFalse(self.active_files())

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

    def test_parse_pmset_assertions(self) -> None:
        mod = load_module()
        sample = """
2026-12-17 17:00:00 +0800
Assertion status system-wide:
   PreventUserIdleSystemSleep     1
Listed by owning process:
   pid 64483(ChatGPT): [0x0007f7b70001988d] 00:06:13 NoIdleSleepAssertion named: "Electron"
\tDetails: something
   pid 64483(ChatGPT): [0x0007f7b70001988e] 00:01:00 NoIdleSleepAssertion named: "Playing audio"
   pid 16215(caffeinate): [0x0007f7b70001988f] 00:01:43 PreventUserIdleSystemSleep named: "caffeinate command-line tool"
   pid 30159(WindowServer): [0x0007df160009956f] 00:00:00 UserIsActive named: "com.apple.iohideventsystem.queue.tickle"
Kernel Assertions: 0x100=MAGICWAKE
   id=543  level=255 0x100=MAGICWAKE description=en0
"""
        parsed = mod.parse_pmset_assertions(sample)
        self.assertEqual(len(parsed), 4)
        self.assertEqual(parsed[0]["pid"], 64483)
        self.assertEqual(parsed[0]["process"], "ChatGPT")
        self.assertEqual(parsed[0]["assertion_type"], "NoIdleSleepAssertion")
        self.assertEqual(parsed[0]["assertion_name"], "Electron")
        self.assertEqual(parsed[3]["assertion_type"], "UserIsActive")

    def test_assertion_rule_matching_and_self_exclusion(self) -> None:
        mod = load_module()
        assertions = [
            {"pid": 1001, "process": "ChatGPT", "assertion_type": "NoIdleSleepAssertion", "assertion_name": "Electron"},
            {"pid": 1001, "process": "ChatGPT", "assertion_type": "NoIdleSleepAssertion", "assertion_name": "Playing audio"},
            {"pid": 1002, "process": "caffeinate", "assertion_type": "PreventUserIdleSystemSleep", "assertion_name": "caffeinate command-line tool"},
            {"pid": 1003, "process": "Blender", "assertion_type": "PreventUserIdleSystemSleep", "assertion_name": "Render frame 42"},
            {"pid": 1003, "process": "Blender", "assertion_type": "UserIsActive", "assertion_name": "UI event"},
            {"pid": 1004, "process": "codex", "assertion_type": "PreventUserIdleSystemSleep", "assertion_name": "Codex turn"},
        ]
        paths = {
            1001: "/Applications/ChatGPT.app/Contents/MacOS/ChatGPT",
            1002: "/usr/bin/caffeinate",
            1003: "/Applications/Blender.app/Contents/MacOS/Blender",
            1004: "/usr/local/bin/codex",
        }
        rules = [
            {"id": "codex-desktop", "process": "ChatGPT", "assertion_type": "NoIdleSleepAssertion", "name_equals": "Electron"},
            {"id": "disabled-rule", "enabled": False, "process": "Blender"},
            {"id": "blender-render", "process": ["blender", "handbrake"], "path_contains": "/Applications/Blender.app", "name_prefix": "Render", "name_not_contains": ["audio"]},
            {"id": "broad-caffeinate-guard", "assertion_type": "PreventUserIdleSystemSleep", "process": "caffeinate"},
            {"id": "default-sleep-only", "process": "codex"},
        ]
        # Filter disabled rules via load_assertion_rules behavior
        enabled_rules = [r for r in rules if r.get("enabled", True)]
        matches = mod.match_assertion_rules(assertions, enabled_rules, own_caffeinate_pid=1002, path_lookup=lambda p: paths.get(p, ""))
        ids = [m["id"] for m in matches]
        self.assertEqual(ids, ["blender-render", "codex-desktop", "default-sleep-only"])

    def test_sync_assertions_idempotent_lifecycle(self) -> None:
        # Start a hook turn + sync an assertion turn
        self.run_cli("start", "antigravity", payload={"conversationId": "ag1"})
        r1 = self.run_cli(
            "sync-assertions",
            payload={
                "active": [
                    {
                        "id": "codex-desktop",
                        "pid": os.getpid(),
                        "process": "python",
                        "assertion_type": "NoIdleSleepAssertion",
                        "assertion_name": "Electron",
                    }
                ]
            },
        )
        self.assertEqual(r1.returncode, 0)
        names = [f.name for f in self.active_files()]
        self.assertEqual(names, ["antigravity-ag1.json", "assertion-codex-desktop.json"])

        # Empty assertion sync removes only assertion-*.json, preserving hook turns
        r2 = self.run_cli("sync-assertions", payload={"active": []})
        self.assertEqual(r2.returncode, 0)
        names = [f.name for f in self.active_files()]
        self.assertEqual(names, ["antigravity-ag1.json"])

    def test_stop_reconciles_live_assertions_prevents_race_kill(self) -> None:
        cfg_path = Path(self.tmpdir.name) / "assertions.json"
        cfg_path.write_text(
            json.dumps(
                {
                    "rules": [
                        {
                            "id": "codex-desktop",
                            "process": "python",
                            "assertion_type": "NoIdleSleepAssertion",
                            "name_equals": "Electron",
                        }
                    ]
                }
            )
        )
        mock_path = Path(self.tmpdir.name) / "mock_assertions.json"
        mock_path.write_text(
            json.dumps(
                [
                    {
                        "pid": os.getpid(),
                        "process": "python",
                        "assertion_type": "NoIdleSleepAssertion",
                        "assertion_name": "Electron",
                    }
                ]
            )
        )
        self.env["AGENT_AWAKE_ASSERTIONS_CONFIG"] = str(cfg_path)
        self.env["AGENT_AWAKE_MOCK_ASSERTIONS"] = str(mock_path)

        self.run_cli("start", "antigravity", payload={"conversationId": "ag-race"})
        self.assertEqual(len(self.active_files()), 1)

        # Stopping antigravity while mocked ChatGPT/Codex assertion is active must keep awake
        self.run_cli("stop", "antigravity", payload={"conversationId": "ag-race"})
        names = [f.name for f in self.active_files()]
        self.assertEqual(names, ["assertion-codex-desktop.json"])

        # Simulate monitor stopped (>90s since last heartbeat) AND assertion disappeared -> must reap
        mock_path.write_text(json.dumps([]))
        sf = self.state_dir / "active" / "assertion-codex-desktop.json"
        d = json.loads(sf.read_text())
        d["updated_at"] = time.time() - 120
        sf.write_text(json.dumps(d))
        self.run_cli("status")
        self.assertEqual(len(self.active_files()), 0)

    def test_run_command_wrapper_lifecycle_and_exit_code(self) -> None:
        marker = Path(self.tmpdir.name) / "seen_active.txt"
        py_snippet = (
            f"import glob, pathlib; "
            f"files = sorted(glob.glob({str(self.state_dir / 'active' / 'myjob-*.json')!r})); "
            f"pathlib.Path({str(marker)!r}).write_text(str(len(files))); "
            f"raise SystemExit(42)"
        )
        r = self.run_cli("run", "--name", "myjob", "--", "python3", "-c", py_snippet)
        self.assertEqual(r.returncode, 42)
        self.assertEqual(marker.read_text(), "1")
        # Cleaned up after child exit
        self.assertEqual(len(self.active_files()), 0)

    def test_thermal_release_and_log(self):
        self.run_cli("start", "codex", payload={"session_id":"private-id"})
        self.assertTrue(self.active_files())
        self.env["AGENT_AWAKE_MOCK_THERMAL"] = "critical"
        r = self.run_cli("sync-assertions", payload={"active":[]})
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertFalse(self.active_files())
        self.run_cli("start", "codex", payload={"session_id":"private-id"})
        self.assertFalse(self.active_files())
        log = self.run_cli("log").stdout
        self.assertIn("thermal_critical", log)
        self.assertIn("release", log)
        self.assertNotIn("private-id", log)

    def test_error_retry_window(self):
        mod = load_module()
        tp = Path(self.tmpdir.name) / "events.jsonl"
        for agent, event in [("codex", {"type":"event_msg", "payload":{"type":"error"}}),
                             ("claude", {"type":"assistant", "isApiErrorMessage":True})]:
            tp.write_text(json.dumps(event))
            now = time.time()
            data = dict(agent=agent, updated_at=now, transcript_path=str(tp))
            self.assertFalse(mod.transcript_shows_stopped(data, now))
            self.assertTrue(mod.transcript_shows_stopped(data, now + mod.ERROR_STALE_SEC + 1))
            tp.write_text(json.dumps({"type":"message", "text":"API error"}))
            self.assertFalse(mod.transcript_shows_stopped(data, now + 300))

    def test_doctor_read_only(self):
        result = self.run_cli("doctor")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Thermal:", result.stdout)
        self.assertFalse(self.state_dir.exists())

    def test_native_monitor_once_matches_real_iokit_assertion(self) -> None:
        monitor_src = Path(__file__).resolve().parent.parent / "monitor" / "agent-awake-monitor.m"
        if not monitor_src.is_file():
            self.skipTest("monitor source not found")
        installed = os.environ.get("AGENT_AWAKE_TEST_MONITOR")
        if installed:
            monitor_bin = Path(installed)
        else:
            clang = subprocess.run(["which", "clang"], capture_output=True, text=True)
            if clang.returncode != 0:
                self.skipTest("clang not available")

            monitor_bin = Path(self.tmpdir.name) / "agent-awake-monitor"
            build = subprocess.run(
                [
                    "clang",
                    "-O2",
                    "-Wall",
                    "-Wextra",
                    "-Werror",
                    "-fobjc-arc",
                    "-framework",
                    "Foundation",
                    "-framework",
                    "IOKit",
                    str(monitor_src),
                    "-o",
                    str(monitor_bin),
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(build.returncode, 0, msg=build.stderr)

        token = f"agent-awake-test-{os.getpid()}-{int(time.time())}"
        cfg_path = Path(self.tmpdir.name) / "assertions.json"
        cfg_path.write_text(
            json.dumps(
                {
                    "rules": [
                        {
                            "id": "iokit-live-test",
                            "assertion_type": "PreventUserIdleSystemSleep",
                            "name_equals": token,
                        }
                    ]
                }
            )
        )

        # Spawn a child holding a real IOKit power assertion
        holder_code = f"""
import ctypes, time, sys
cf = ctypes.CDLL('/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation')
iokit = ctypes.CDLL('/System/Library/Frameworks/IOKit.framework/IOKit')
cf.CFStringCreateWithCString.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_uint32]
cf.CFStringCreateWithCString.restype = ctypes.c_void_p
iokit.IOPMAssertionCreateWithName.argtypes = [ctypes.c_void_p, ctypes.c_uint32, ctypes.c_void_p, ctypes.POINTER(ctypes.c_uint32)]
iokit.IOPMAssertionCreateWithName.restype = ctypes.c_int
atype = cf.CFStringCreateWithCString(None, b'PreventUserIdleSystemSleep', 0x08000100)
aname = cf.CFStringCreateWithCString(None, {token.encode()!r}, 0x08000100)
aid = ctypes.c_uint32(0)
rc = iokit.IOPMAssertionCreateWithName(atype, 255, aname, ctypes.byref(aid))
print('READY', rc, flush=True)
sys.stdin.read()
"""
        holder = subprocess.Popen(
            ["python3", "-c", holder_code],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        try:
            ready = holder.stdout.readline().strip()
            self.assertEqual(ready, "READY 0")

            res = subprocess.run(
                [str(monitor_bin), "--config", str(cfg_path), "--state-dir", str(self.state_dir), "--once"],
                capture_output=True,
                text=True,
                timeout=5,
            )
            self.assertEqual(res.returncode, 0, msg=res.stderr)
            data = json.loads(res.stdout)
            self.assertEqual(len(data["active"]), 1)
            self.assertEqual(data["active"][0]["id"], "iokit-live-test")
            self.assertEqual(data["active"][0]["pid"], holder.pid)
            self.assertEqual(data["active"][0]["assertion_name"], token)
        finally:
            if holder.stdin:
                holder.stdin.close()
            holder.wait(timeout=5)
            if holder.stdout:
                holder.stdout.close()
            if holder.stderr:
                holder.stderr.close()

        # After holder exits, assertion must disappear
        res_after = subprocess.run(
            [str(monitor_bin), "--config", str(cfg_path), "--state-dir", str(self.state_dir), "--once"],
            capture_output=True,
            text=True,
            timeout=5,
        )
        self.assertEqual(res_after.returncode, 0)
        self.assertEqual(json.loads(res_after.stdout)["active"], [])

    def test_pi_host_hint_word_boundary_and_lifecycle(self) -> None:
        mod = load_module()
        self.assertTrue(mod._hint_matches("pi", "pi"))
        self.assertTrue(mod._hint_matches("pi", "/Users/demo/.local/bin/pi -e cmux-session.ts"))
        self.assertTrue(mod._hint_matches("pi", "pi --session foo.jsonl"))
        self.assertFalse(mod._hint_matches("pi", "/Applications/magpie.app/Contents/MacOS/magpie"))
        self.assertFalse(mod._hint_matches("pi", "copilot --serve"))
        self.assertFalse(mod._hint_matches("pi", "/usr/bin/python3 pipe.py"))

        r1 = self.run_cli("start", "pi", payload={"session_id": "pi-s1", "transcript_path": "/tmp/pi-s1.jsonl"})
        self.assertEqual(r1.returncode, 0)
        self.assertEqual(r1.stdout, "")
        self.assertEqual([f.name for f in self.active_files()], ["pi-pi-s1.json"])

        r2 = self.run_cli("touch", "pi", payload={"session_id": "pi-s1"})
        self.assertEqual(r2.returncode, 0)
        r3 = self.run_cli("stop", "pi", payload={"session_id": "pi-s1"})
        self.assertEqual(r3.returncode, 0)
        self.assertEqual(self.active_files(), [])

    def test_lid_closed_requests_display_sleep_only_when_active(self) -> None:
        log_path = self.state_dir / "decisions.jsonl"
        # Idle -> must not request display sleep
        r0 = self.run_cli("_lid_closed")
        self.assertEqual(r0.returncode, 0)
        if log_path.exists():
            self.assertNotIn("display_sleep_requested", log_path.read_text())

        # Active turn -> must request display sleep (dry run logs display_sleep_requested)
        self.run_cli("start", "pi", payload={"session_id": "pi-lid"})
        r1 = self.run_cli("_lid_closed")
        self.assertEqual(r1.returncode, 0)
        self.assertIn("display_sleep_requested", log_path.read_text())


if __name__ == "__main__":
    unittest.main()
