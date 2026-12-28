#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INSTALL_BIN="${HOME}/.local/bin/agent-awake"
MONITOR_BIN="${HOME}/.local/bin/agent-awake-monitor"
MONITOR_SRC="${SCRIPT_DIR}/monitor/agent-awake-monitor.m"
PREBUILT_MONITOR="${SCRIPT_DIR}/bin/agent-awake-monitor"
CONFIG_DIR="${HOME}/.config/agent-awake"
ASSERTIONS_CFG="${CONFIG_DIR}/assertions.json"
DEFAULT_ASSERTIONS_CFG="${SCRIPT_DIR}/assertions.default.json"
RESET_AGENT="${HOME}/Library/LaunchAgents/com.local.agent-awake-reset.plist"
MONITOR_AGENT="${HOME}/Library/LaunchAgents/com.local.agent-awake-monitor.plist"
GUI_DOMAIN="gui/$(id -u)"
WITH_SUDOERS=0
WITH_MONITOR=1

for arg in "$@"; do
  case "$arg" in
    --with-sudoers) WITH_SUDOERS=1 ;;
    --no-monitor) WITH_MONITOR=0 ;;
    -h|--help)
      cat <<EOF
Usage: ./install.sh [--with-sudoers] [--no-monitor]

Installs agent-awake to ~/.local/bin/agent-awake, compiles and installs the
lightweight native IOKit assertion monitor (~/.local/bin/agent-awake-monitor)
with ~/.config/agent-awake/assertions.json, configures lifecycle hooks for
Codex, Claude Code, and Antigravity (preserving existing settings), and installs
the macOS LaunchAgents.

Options:
  --with-sudoers   Also configure /etc/sudoers.d/agent-awake for lid-closed sleep
                   control (prompts for your macOS password once).
  --no-monitor     Skip building/installing the native assertion monitor daemon
                   (hooks-only mode).
EOF
      exit 0
      ;;
    *)
      echo "Unknown option: $arg" >&2
      exit 1
      ;;
  esac
done

echo "==> Installing CLI to ${INSTALL_BIN}"
mkdir -p "${HOME}/.local/bin"
cp "${SCRIPT_DIR}/agent-awake" "${INSTALL_BIN}.tmp"
chmod +x "${INSTALL_BIN}.tmp"
mv -f "${INSTALL_BIN}.tmp" "${INSTALL_BIN}"

echo "==> Installing assertion rules config to ${ASSERTIONS_CFG}"
mkdir -p "${CONFIG_DIR}"
if [[ ! -f "${ASSERTIONS_CFG}" && -f "${DEFAULT_ASSERTIONS_CFG}" ]]; then
  cp "${DEFAULT_ASSERTIONS_CFG}" "${ASSERTIONS_CFG}"
  echo "  [OK] Created default ${ASSERTIONS_CFG}"
else
  echo "  [KEEP] Preserved existing ${ASSERTIONS_CFG}"
fi

echo "==> Configuring agent hooks (preserving existing settings)"
python3 - "${INSTALL_BIN}" <<'PY'
from __future__ import annotations

import json
import shutil
import sys
from pathlib import Path

bin_path = sys.argv[1]
home = Path.home()


def load_json(path: Path) -> dict:
    if not path.exists():
        return {}
    return json.loads(path.read_text(encoding="utf-8"))


def save_json(path: Path, data: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    if path.exists():
        shutil.copy2(path, path.with_suffix(path.suffix + ".bak"))
    path.write_text(json.dumps(data, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")


def has_agent_awake(group: dict) -> bool:
    for h in group.get("hooks", []):
        if isinstance(h, dict) and "agent-awake" in str(h.get("command", "")):
            return True
    return False


def merge_matcher_hooks(root: dict, events: dict[str, list[dict]]) -> dict:
    hooks = root.setdefault("hooks", {})
    for event_name, new_groups in events.items():
        existing = [g for g in hooks.get(event_name, []) if not has_agent_awake(g)]
        hooks[event_name] = existing + new_groups
    return root


# 1. Codex (~/.codex/hooks.json)
codex_dir = home / ".codex"
if codex_dir.exists():
    codex_hooks_path = codex_dir / "hooks.json"
    codex_cfg = load_json(codex_hooks_path)
    merge_matcher_hooks(
        codex_cfg,
        {
            "UserPromptSubmit": [{"hooks": [{"type": "command", "command": f"{bin_path} start codex", "timeout": 5}]}],
            "PostToolUse": [{"matcher": ".*", "hooks": [{"type": "command", "command": f"{bin_path} touch codex", "timeout": 5}]}],
            "Stop": [{"hooks": [{"type": "command", "command": f"{bin_path} stop codex", "timeout": 5}]}],
            "Interrupt": [{"hooks": [{"type": "command", "command": f"{bin_path} stop codex", "timeout": 2}]}],
            "SessionEnd": [{"hooks": [{"type": "command", "command": f"{bin_path} stop codex", "timeout": 2}]}],
        },
    )
    save_json(codex_hooks_path, codex_cfg)
    print(f"  [OK] Codex hooks -> {codex_hooks_path}")
else:
    print("  [SKIP] Codex (~/.codex not found)")

# 2. Claude Code (~/.claude/settings.json)
claude_dir = home / ".claude"
if claude_dir.exists():
    claude_cfg_path = claude_dir / "settings.json"
    claude_cfg = load_json(claude_cfg_path)
    merge_matcher_hooks(
        claude_cfg,
        {
            "UserPromptSubmit": [{"hooks": [{"type": "command", "command": f"{bin_path} start claude", "timeout": 5}]}],
            "PostToolUse": [{"matcher": ".*", "hooks": [{"type": "command", "command": f"{bin_path} touch claude", "timeout": 5}]}],
            "Stop": [{"hooks": [{"type": "command", "command": f"{bin_path} stop claude", "timeout": 5}]}],
            "Interrupt": [{"hooks": [{"type": "command", "command": f"{bin_path} stop claude", "timeout": 3}]}],
            "StopFailure": [{"hooks": [{"type": "command", "command": f"{bin_path} stop claude", "timeout": 3}]}],
            "SessionEnd": [{"hooks": [{"type": "command", "command": f"{bin_path} stop claude", "timeout": 3}]}],
        },
    )
    save_json(claude_cfg_path, claude_cfg)
    print(f"  [OK] Claude Code hooks -> {claude_cfg_path}")
else:
    print("  [SKIP] Claude Code (~/.claude not found)")

# 3. Antigravity (~/.gemini/config/hooks.json)
agy_dir = home / ".gemini" / "config"
if agy_dir.exists() or (home / ".gemini").exists():
    agy_hooks_path = agy_dir / "hooks.json"
    agy_cfg = load_json(agy_hooks_path)
    agy_cfg["agent-awake"] = {
        "PreInvocation": [{"type": "command", "command": f"{bin_path} start antigravity", "timeout": 5}],
        "Stop": [{"type": "command", "command": f"{bin_path} stop antigravity", "timeout": 5}],
    }
    save_json(agy_hooks_path, agy_cfg)
    print(f"  [OK] Antigravity hooks -> {agy_hooks_path}")
else:
    print("  [SKIP] Antigravity (~/.gemini not found)")
PY

PI_AGENT_DIR="${PI_CODING_AGENT_DIR:-${HOME}/.pi/agent}"
PI_EXT_SRC="${SCRIPT_DIR}/integrations/pi/agent-awake.ts"
if [[ -d "${PI_AGENT_DIR}" && -f "${PI_EXT_SRC}" ]]; then
  mkdir -p "${PI_AGENT_DIR}/extensions"
  cp "${PI_EXT_SRC}" "${PI_AGENT_DIR}/extensions/agent-awake.ts.tmp"
  mv -f "${PI_AGENT_DIR}/extensions/agent-awake.ts.tmp" "${PI_AGENT_DIR}/extensions/agent-awake.ts"
  echo "  [OK] Pi extension -> ${PI_AGENT_DIR}/extensions/agent-awake.ts"
else
  echo "  [SKIP] Pi (${PI_AGENT_DIR} not found)"
fi

echo "==> Installing login reset LaunchAgent to ${RESET_AGENT}"
mkdir -p "${HOME}/Library/LaunchAgents"
cat > "${RESET_AGENT}" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.local.agent-awake-reset</string>
    <key>ProgramArguments</key>
    <array>
        <string>${INSTALL_BIN}</string>
        <string>reset</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
</dict>
</plist>
EOF
plutil -lint "${RESET_AGENT}" > /dev/null

if [[ "${WITH_MONITOR}" -eq 1 ]]; then
  MONITOR_INSTALLED=0
  if [[ -f "${MONITOR_SRC}" ]] && xcode-select -p >/dev/null 2>&1 && xcrun --find clang >/dev/null 2>&1; then
    echo "==> Building native assertion monitor to ${MONITOR_BIN}"
    if clang -O2 -Wall -Wextra -fobjc-arc -framework Foundation -framework IOKit \
      "${MONITOR_SRC}" -o "${MONITOR_BIN}.tmp"; then
      chmod +x "${MONITOR_BIN}.tmp"
      mv -f "${MONITOR_BIN}.tmp" "${MONITOR_BIN}"
      MONITOR_INSTALLED=1
    else
      rm -f "${MONITOR_BIN}.tmp"
      echo "  [WARN] Local clang build failed; checking for prebuilt binary..."
    fi
  fi

  if [[ "${MONITOR_INSTALLED}" -eq 0 && -f "${PREBUILT_MONITOR}" ]]; then
    echo "==> Installing prebuilt universal assertion monitor to ${MONITOR_BIN}"
    cp "${PREBUILT_MONITOR}" "${MONITOR_BIN}.tmp"
    chmod +x "${MONITOR_BIN}.tmp"
    xattr -d com.apple.quarantine "${MONITOR_BIN}.tmp" 2>/dev/null || true
    mv -f "${MONITOR_BIN}.tmp" "${MONITOR_BIN}"
    MONITOR_INSTALLED=1
  fi

  if [[ "${MONITOR_INSTALLED}" -eq 1 ]]; then
    echo "==> Installing & starting assertion monitor LaunchAgent (${MONITOR_AGENT})"
    cat > "${MONITOR_AGENT}" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.local.agent-awake-monitor</string>
    <key>ProgramArguments</key>
    <array>
        <string>${MONITOR_BIN}</string>
        <string>--config</string>
        <string>${ASSERTIONS_CFG}</string>
        <string>--bin</string>
        <string>${INSTALL_BIN}</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>ProcessType</key>
    <string>Background</string>
    <key>Nice</key>
    <integer>10</integer>
    <key>StandardOutPath</key>
    <string>/dev/null</string>
    <key>StandardErrorPath</key>
    <string>/tmp/agent-awake-monitor.err.log</string>
</dict>
</plist>
EOF
    plutil -lint "${MONITOR_AGENT}" > /dev/null
    launchctl bootout "${GUI_DOMAIN}" "${MONITOR_AGENT}" 2>/dev/null || true
    if launchctl bootstrap "${GUI_DOMAIN}" "${MONITOR_AGENT}" 2>/dev/null; then
      echo "  [OK] Assertion monitor running (edit ${ASSERTIONS_CFG} anytime; hot-reloads automatically)"
    else
      echo "  [WARN] Could not start LaunchAgent in current session (e.g. non-GUI SSH). It will start on next macOS login."
    fi
  else
    echo "==> [SKIP] Xcode Command Line Tools not installed and no prebuilt binary found."
    echo "    Hooks mode is active. To enable the native assertion monitor, install CLT (xcode-select --install)"
    echo "    or download a prebuilt Release tarball from GitHub."
  fi
fi

SUDO_USER_NAME="$(id -un)"
SUDO_RULE="${SUDO_USER_NAME} ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 0, /usr/bin/pmset -a disablesleep 1"

if [[ "${WITH_SUDOERS}" -eq 1 ]]; then
  echo "==> Configuring /etc/sudoers.d/agent-awake (password required once)"
  printf '%s\n' "${SUDO_RULE}" | sudo tee /etc/sudoers.d/agent-awake > /dev/null
  sudo chmod 0440 /etc/sudoers.d/agent-awake
  sudo visudo -cf /etc/sudoers.d/agent-awake
  echo "  [OK] Lid-closed sleep control enabled!"
elif sudo -n -l /usr/bin/pmset -a disablesleep 0 >/dev/null 2>&1; then
  echo ""
  echo "Done! Lid-closed sleep control is already configured."
  echo ""
else
  echo ""
  echo "Done! Open-lid keep-awake is active now."
  echo "To also enable LID-CLOSED keep-awake, run this one-time sudoers command:"
  echo ""
  echo "  printf '${SUDO_RULE}\\n' | sudo tee /etc/sudoers.d/agent-awake > /dev/null && sudo chmod 0440 /etc/sudoers.d/agent-awake && sudo visudo -cf /etc/sudoers.d/agent-awake"
  echo ""
fi

case ":${PATH}:" in
  *":${HOME}/.local/bin:"*) ;;
  *)
    echo "NOTE: ${HOME}/.local/bin is not in your PATH yet. Add it with:"
    echo "  echo 'export PATH=\"\$HOME/.local/bin:\$PATH\"' >> ~/.zshrc && source ~/.zshrc"
    echo ""
    ;;
esac

echo "Verify anytime with:"
echo "  ${INSTALL_BIN} status"
echo "  ${INSTALL_BIN} assertions"
echo "  ${INSTALL_BIN} doctor"
