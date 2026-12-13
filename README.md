# agent-awake

**中文** · [English](./README.en.md)

让 MacBook 在 **Codex / Claude Code / Antigravity** **真正在思考或执行任务**时保持合盖不休眠；一旦任务跑完、被手动中断或进程退出，**立刻恢复正常休眠**（盖子合着时自动休眠），兼顾挂机跑 Agent 与省电安全。

> 零第三方依赖（仅需 macOS 自带 Python 3.9+），闲置时 **0 后台常驻进程**。

---

## 为什么做这个？

在 MacBook 上挂机跑 AI Coding Agent，常见方案都有硬伤：

1. **`caffeinate` 挡不住合盖**：系统自带 `caffeinate` 和多数传统菜单栏工具只防“开盖闲置休眠”，一合盖任务立刻断。
2. **按进程保活不精准**：只要桌面 App 开着发呆就不休眠，白白耗电；而 GPT / Claude 思考等云端返回时本机 CPU 很低，按 CPU 阈值判断也不准。
3. **单改 `pmset disablesleep 0` 不会立刻睡**：macOS 合盖休眠是“合盖瞬间”的事件触发；盖子已经合着时把 `disablesleep` 改回 `0`，机器依然不会立刻睡。

`agent-awake` 直接对接三家 Agent 原生生命周期 **Hooks**，只在“这一轮任务真正运行中”接管系统休眠。

---

## 核心特性

- **三家 Agent 共用一套脚本**：原生支持 **Codex（CLI & 桌面版）**、**Claude Code（CLI & 桌面版 Code 标签页）**、**Antigravity（App & CLI）**。
- **全生命周期精准感知**：
  - Codex：`UserPromptSubmit` → `PostToolUse`（心跳）→ `Stop` / `Interrupt` / `SessionEnd`
  - Claude Code：`UserPromptSubmit` → `PostToolUse`（心跳）→ `Stop` / `Interrupt` / `StopFailure` / `SessionEnd`
  - Antigravity：`PreInvocation`（开始+心跳）→ `Stop`（含正常结束、用户取消与报错）
- **多 Agent 并发引用计数**：同时跑 Codex 和 Antigravity 时，等**全部跑完**才恢复休眠。
- **合盖真正自动休眠**：任务全部结束后改回 `disablesleep 0`；若检测到内核状态为 `AppleClamshellState=Yes` 且 `AppleClamshellCausesSleep=Yes`（确实合盖且未外接显示器），等待 **20 秒宽限期**无新任务后自动触发 `pmset sleepnow`。
- **多层安全熔断**：
  - **长任务不断线 + 崩溃快速回收**：工具调用/模型调用自动续心跳，支持多小时 `/goal`；同时记录宿主进程 PID，App 强退/崩溃后 30 秒内自动回收，无心跳默认 **30 分钟**自动释放。
  - **低电量强制熔断**：拔电且电量 **≤ 20%** 时立即放弃防休眠并恢复休眠。
  - **开机兜底重置**：附带一次性登录 `LaunchAgent`，重启后保证 `SleepDisabled=0`。
  - **零常驻开销**：无活跃任务时 `caffeinate` 和看门狗进程全部退出。

---

## 快速安装（macOS）

```bash
git clone https://github.com/K068/agent-awake.git agent-awake
cd agent-awake

# 方式一：一键安装 + 顺便配好合盖防休眠权限（推荐，会提示输一次开机密码）
./install.sh --with-sudoers

# 方式二：只装脚本和 Hooks（先体验开盖防休眠，稍后按终端提示再授权合盖）
./install.sh
```

> 安装脚本会自动备份并**无损合并**你原有的 `~/.codex/hooks.json`、`~/.claude/settings.json`、`~/.gemini/config/hooks.json`，不会覆盖其他配置。
>
> `--with-sudoers` 写入的 `/etc/sudoers.d/agent-awake` 遵循**最小权限原则**，仅放行 `/usr/bin/pmset -a disablesleep 0` 与 `/usr/bin/pmset -a disablesleep 1` 两条命令，并用 `visudo -cf` 校验语法。

安装完成后，**新开对话（或重启一下对应 Agent）**即可生效。

---

## 日常使用与排错

```bash
# 查看当前活跃任务、SleepDisabled、合盖状态、电量熔断状态
agent-awake status

# 手动一键清空活跃记录并立即恢复正常休眠
agent-awake reset
```

### 可选环境变量

| 变量 | 默认值 | 说明 |
| :--- | :--- | :--- |
| `AGENT_AWAKE_TIMEOUT_SEC` | `1800` | 无心跳超时释放时间（秒，默认 30 分钟） |
| `AGENT_AWAKE_MIN_BATT` | `20` | 电池模式低电量熔断阈值（%） |
| `AGENT_AWAKE_SLEEP_GRACE_SEC` | `20` | 合盖任务结束后触发 `pmset sleepnow` 前的宽限期（秒） |

---

## 卸载

```bash
./uninstall.sh
sudo rm -f /etc/sudoers.d/agent-awake
```

---

## 注意事项

- **硬件散热**：无风扇机型（如 MacBook Air）合盖跑长任务时，建议平放在桌面上，不要塞进密闭电脑包。
- **Claude 桌面版说明**：`~/.claude/settings.json` 的 Hook 仅作用于 **Claude Code**（含桌面版 Code 标签页与 CLI），普通云端 Chat 标签页本身不依赖本机保活。

---

## 协议

[MIT License](./LICENSE)
