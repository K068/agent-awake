# agent-awake

[中文](./README.md) · **English**

Keep your MacBook awake (even with the lid closed) **only while Codex, Claude Code, or Antigravity is actively thinking or executing a turn**, then automatically restore normal sleep (and put an already-closed lid to sleep) the moment all active turns finish or are interrupted.

> Zero external dependencies (macOS built-in Python 3.9+ only), **zero background daemons when idle**.

---

## Why?

1. **`caffeinate` alone doesn't survive lid close**: macOS clamshell sleep overrides `caffeinate` on battery.
2. **Process-based watchers waste battery**: Watching whether Codex/Claude is open keeps your Mac awake while sitting idle; CPU thresholds miss turns waiting on cloud LLM responses.
3. **`pmset -a disablesleep 0` doesn't immediately sleep an already-closed lid**: Lid-close sleep in macOS is edge-triggered—clearing `disablesleep` while the lid is already shut leaves the Mac awake until the idle timer expires.

`agent-awake` hooks directly into native agent lifecycle events across **Codex**, **Claude Code**, and **Antigravity**.

---

## Features

- **Unified across 3 major agents**:
  - **Codex**: `UserPromptSubmit`, `PostToolUse` (heartbeat), `Stop`, `Interrupt`, `SessionEnd`
  - **Claude Code**: `UserPromptSubmit`, `PostToolUse` (heartbeat), `Stop`, `Interrupt`, `StopFailure`, `SessionEnd`
  - **Antigravity**: `PreInvocation` (start + heartbeat), `Stop` (normal completion, user cancel, and errors)
- **Session reference counting**: Run multiple agents in parallel; sleep is restored only after **all** active turns finish.
- **True closed-lid sleep recovery**: Checks kernel `AppleClamshellState` and `AppleClamshellCausesSleep`. If the lid is closed and not in external-monitor clamshell mode, waits a **20s grace period** and invokes `pmset sleepnow`.
- **Failsafe protections**:
  - **Heartbeat + host PID liveness**: Multi-hour `/goal` runs stay awake via tool/model heartbeats, while crashed/force-quit apps are reaped within 30s (30m default idle heartbeat timeout).
  - **Battery floor**: Forces immediate sleep recovery when unplugged at **≤ 20%**.
  - **Boot reset LaunchAgent**: One-shot login reset ensures `SleepDisabled=0` after any crash or reboot.
  - **Verified PID cleanup**: Checks process command line before sending `SIGTERM` to prevent PID-reuse mistakes.

---

## Install (macOS)

```bash
git clone https://github.com/K068/agent-awake.git agent-awake
cd agent-awake

# Install binary, safely merge hooks, LaunchAgent, and minimal-privilege sudoers rule
./install.sh --with-sudoers
```

Or run `./install.sh` without `--with-sudoers` for open-lid keep-awake only (you can add the sudoers rule anytime later).

The sudoers rule is scoped strictly to:
```
<user> ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 0, /usr/bin/pmset -a disablesleep 1
```

## CLI

```bash
agent-awake status   # Inspect active turns, SleepDisabled, lid state, and battery floor
agent-awake reset    # Clear all active turns and immediately restore SleepDisabled=0
```

## Uninstall

```bash
./uninstall.sh
sudo rm -f /etc/sudoers.d/agent-awake
```

## License

[MIT](./LICENSE)
