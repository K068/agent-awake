#!/usr/bin/env bash
set -euo pipefail

INSTALL_BIN="${HOME}/.local/bin/agent-awake"
MONITOR_BIN="${HOME}/.local/bin/agent-awake-monitor"
RESET_AGENT="${HOME}/Library/LaunchAgents/com.local.agent-awake-reset.plist"
MONITOR_AGENT="${HOME}/Library/LaunchAgents/com.local.agent-awake-monitor.plist"
STATE_DIR="${HOME}/.local/state/agent-awake"
CONFIG_DIR="${HOME}/.config/agent-awake"
GUI_DOMAIN="gui/$(id -u)"

if [[ -f "${MONITOR_AGENT}" ]]; then
  echo "==> Stopping assertion monitor LaunchAgent"
  launchctl bootout "${GUI_DOMAIN}" "${MONITOR_AGENT}" 2>/dev/null || true
fi
if [[ -f "${RESET_AGENT}" ]]; then
  launchctl bootout "${GUI_DOMAIN}" "${RESET_AGENT}" 2>/dev/null || true
fi

if [[ -x "${INSTALL_BIN}" ]]; then
  echo "==> Restoring normal macOS sleep"
  "${INSTALL_BIN}" reset || true
fi

echo "==> Removing agent-awake hooks from agent configs"
python3 - <<'PY'
import json
from pathlib import Path

home = Path.home()


def has_agent_awake(group: dict) -> bool:
    for h in group.get("hooks", []):
        if isinstance(h, dict) and "agent-awake" in str(h.get("command", "")):
            return True
    return False


def strip_matcher_hooks(path: Path) -> None:
    if not path.exists():
        return
    data = json.loads(path.read_text(encoding="utf-8"))
    hooks = data.get("hooks")
    if not isinstance(hooks, dict):
        return
    changed = False
    for event_name in list(hooks.keys()):
        groups = hooks[event_name]
        if isinstance(groups, list):
            filtered = [g for g in groups if not has_agent_awake(g)]
            if len(filtered) != len(groups):
                changed = True
                if filtered:
                    hooks[event_name] = filtered
                else:
                    del hooks[event_name]
    if changed:
        if not hooks:
            del data["hooks"]
        path.write_text(json.dumps(data, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
        print(f"  [OK] Cleaned {path}")


strip_matcher_hooks(home / ".codex" / "hooks.json")
strip_matcher_hooks(home / ".claude" / "settings.json")

agy_hooks = home / ".gemini" / "config" / "hooks.json"
if agy_hooks.exists():
    data = json.loads(agy_hooks.read_text(encoding="utf-8"))
    if "agent-awake" in data:
        del data["agent-awake"]
        agy_hooks.write_text(json.dumps(data, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
        print(f"  [OK] Cleaned {agy_hooks}")
PY

rm -f "${INSTALL_BIN}" "${MONITOR_BIN}" "${RESET_AGENT}" "${MONITOR_AGENT}"
rm -f "${PI_CODING_AGENT_DIR:-${HOME}/.pi/agent}/extensions/agent-awake.ts"
rm -rf "${STATE_DIR}"

echo "==> Uninstalled agent-awake."
if [[ -d "${CONFIG_DIR}" ]]; then
  echo "Kept your assertion rules in ${CONFIG_DIR} (remove with: rm -rf ${CONFIG_DIR})"
fi
echo "If you configured /etc/sudoers.d/agent-awake, remove it with:"
echo "  sudo rm -f /etc/sudoers.d/agent-awake"
