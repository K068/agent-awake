# agent-awake

[中文](./README.md) · **English**

Keep your MacBook awake (even with the lid closed) **only while Codex, Claude Code, Antigravity, or any configured desktop app / CLI job is actively working**, then automatically restore normal sleep (and put an already-closed lid to sleep) the moment all active work finishes or is interrupted.

> Zero third-party dependencies (macOS built-in Python 3.9+ and optional Xcode CLT `clang`). The native IOKit assertion monitor uses **~6 MB RAM and ~0% idle CPU**.

---

## Why?

1. **`caffeinate` and app-level assertions don't survive lid close**: macOS clamshell sleep overrides `NoIdleSleepAssertion` / `PreventUserIdleSystemSleep` on battery.
2. **Hooks alone are a single point of failure**: If an agent skips a hook (e.g., untrusted hook config, renamed session working directory causing `ENOENT`, or a sub-session without hooks), a hook-only daemon goes blind—and may even force `pmset sleepnow` when another agent finishes.
3. **`pmset -a disablesleep 0` doesn't sleep an already-closed lid**: Clamshell sleep is edge-triggered—clearing `disablesleep` while the lid is already shut leaves the Mac awake unless explicitly put to sleep.

`agent-awake` unifies **Lifecycle Hooks**, **Configurable IOKit Power-Assertion Escalation**, and **`agent-awake run` Command Wrapping** under one reference-counted, battery-safe state machine.

---

## Three Ways to Integrate Anything

### 1. Config-Driven Power-Assertion Escalation (Zero-Code Extensibility)

`agent-awake-monitor` watches macOS power assertions via the public `IOPMCopyAssertionsByProcess` API and hot-reloads `~/.config/agent-awake/assertions.json`. Whenever a matching app holds an idle-sleep assertion, `agent-awake` escalates it to lid-closed keep-awake (`SleepDisabled=1`) and automatically releases it when the assertion drops.

- Ships with built-in rules for **Codex Desktop** (`ChatGPT` `NoIdleSleepAssertion "Electron"`) and **Codex CLI** (`codex` `PreventUserIdleSystemSleep` with `features.prevent_idle_sleep = true`).
- To add any future app (Claude Desktop, Cursor, downloaders, video renderers, etc.), run `agent-awake assertions` while it is busy and add a rule to `~/.config/agent-awake/assertions.json`—no code changes or recompilation needed.

### 2. Native Agent Lifecycle Hooks

Built-in integration for **Codex**, **Claude Code**, **Antigravity**, and **Pi** (`~/.pi/agent/extensions/agent-awake.ts`), plus generic `agent-awake start/touch/stop <name>` support for any custom agent.

### 3. Generic Command Wrapper (`agent-awake run`)

For any long-running CLI job that has neither hooks nor macOS power assertions:

```bash
agent-awake run --name build -- ./gradlew assembleRelease
```

---

## Safety & Failsafes

- **Unified reference counting**: Sleep is restored only after **all** hook turns, matched assertions, and wrapped commands finish.
- **Pre-sleep assertion double-check**: Re-verifies live macOS assertions before clearing `SleepDisabled` or invoking `pmset sleepnow` to prevent race-condition kills.
- **Self-lockout immunity**: Always ignores `agent-awake`'s own `caffeinate` process.
- **Instant display off on lid close while awake**: When the lid transitions from open to closed with no external monitor attached and keep-awake is active, triggers `pmset displaysleepnow` to turn off the backlight while agents keep running (leaving external-display clamshell mode untouched).
- **True closed-lid sleep recovery**: Checks `AppleClamshellState` and real external monitors via `system_profiler SPDisplaysDataType`, then runs `pmset sleepnow` after a 20s grace period.
- **Battery floor**: Forces immediate sleep recovery when unplugged at **≤ 20%**.
- **Boot reset LaunchAgent**: Ensures `SleepDisabled=0` after any crash or reboot.

---

## Install (macOS)

### Option 1: Prebuilt Release Tarball (No Xcode CLT Required)

Download `agent-awake-*-macos-universal.tar.gz` (includes a universal `arm64 + x86_64` native monitor binary) from [GitHub Releases](https://github.com/K068/agent-awake/releases/latest):

```bash
tar -xzf agent-awake-*-macos-universal.tar.gz
cd agent-awake-*
./install.sh --with-sudoers
```

### Option 2: From Source

```bash
git clone https://github.com/K068/agent-awake.git agent-awake
cd agent-awake

# Install CLI, build native assertion monitor, merge hooks, LaunchAgents, and sudoers
./install.sh --with-sudoers
```

Options:
- `./install.sh` — open-lid keep-awake without sudoers
- `./install.sh --no-monitor` — hooks-only mode without the native assertion monitor daemon

---

## CLI

```bash
agent-awake status                      # Inspect active turns, SleepDisabled, lid, battery, and monitor
agent-awake assertions                  # List live macOS power assertions and rule matches
agent-awake run --name job -- <cmd>     # Keep awake while running an arbitrary command
agent-awake reset                       # Clear all active turns and immediately restore SleepDisabled=0
```

## Uninstall

```bash
./uninstall.sh
sudo rm -f /etc/sudoers.d/agent-awake
```

## License

[MIT](./LICENSE)

## cmux

Start hook-enabled agents normally. New hooks and wrapped commands inherit CMUX_WORKSPACE_ID and CMUX_SURFACE_ID without socket access. Agent session IDs take precedence. Anonymous hooks for the same agent share one record per surface. Use `agent-awake status --here` for that surface or `agent-awake status` for all records. Power readings are global. System assertions cannot be attributed to a pane. For batch jobs use `agent-awake run --name job -- ./job.sh`; only the executable name is recorded.

### Diagnostics and safeguards

Use `agent-awake doctor` for read-only checks and `agent-awake log` for the latest 30 decisions (256 KiB plus one rotated file). CHECK may indicate sandbox restrictions. Structured Codex errors and Claude API errors expire after 120 seconds of silence. Critical macOS thermal pressure or battery power at 20% or lower releases holds and can suspend closed-lid jobs without an external display. Wrapped jobs do not automatically re-register. Power notifications are backed by an 8-second fallback scan in the default configuration.
