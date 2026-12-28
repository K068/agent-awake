# agent-awake

**中文** · [English](./README.en.md)

让 MacBook 在 **Codex / Claude Code / Antigravity** 以及**任意配置好的桌面 App 或命令行任务**真正运行期间保持合盖不休眠；一旦全部任务跑完、被手动中断或进程退出，**立刻恢复正常休眠**（盖子合着时自动休眠），兼顾挂机跑任务与省电安全。

> 零第三方依赖（仅需 macOS 自带 Python 3.9+ 与可选 Xcode CLT `clang`），原生断言监听常驻仅占 **~6MB 内存、接近 0% CPU**。

---

## 为什么做这个？

在 MacBook 上挂机跑 AI Coding Agent 或长任务，常见方案都有硬伤：

1. **`caffeinate` 与应用自带防休眠挡不住合盖**：系统自带 `caffeinate` 以及 Codex 桌面版自带的 `NoIdleSleepAssertion` 只防“开盖闲置休眠”，一合盖任务立刻断。
2. **纯 Hook 存在单点脆弱性**：如果某个会话因工作目录改名（`ENOENT`）、升级后新增 Hook 信任校验或子会话禁 Hook 导致 Hook 没跑起来，单靠 Hook 的脚本就会对它失明，甚至在别的任务结束时把还在运行的它主动送进睡眠。
3. **单改 `pmset disablesleep 0` 不会立刻睡**：macOS 合盖休眠是“合盖瞬间”的事件触发；盖子已经合着时把 `disablesleep` 改回 `0`，机器依然不会立刻睡。

`agent-awake` 采用 **「Agent 原生 Hook + macOS 电源断言提升 + 命令行包装」** 三合一统一架构，全部汇入同一套引用计数、低电量熔断和合盖自动休眠状态机。

---

## 三种通用接入方式

### 1. 配置驱动的「电源断言提升」（无需改代码、无需重编）

原生轻量监听进程 `agent-awake-monitor` 基于 macOS 公开 `IOKit` API（`IOPMCopyAssertionsByProcess`）监控系统电源断言，并按 `~/.config/agent-awake/assertions.json` 中的规则**自动将普通 App/CLI 的防闲置断言提升为合盖保活（`SleepDisabled=1`）**，修改配置文件后自动热加载：

- 默认已内置 **Codex 桌面版**（`ChatGPT` 的 `NoIdleSleepAssertion "Electron"`）与 **Codex CLI**（`codex` 的 `PreventUserIdleSystemSleep`，需在 `~/.codex/config.toml` 的 `[features]` 中开启 `prevent_idle_sleep = true`），彻底免疫 Codex Hook 未信任、目录改名失效等问题。
- 未来想接入任何其他软件（如 Claude Desktop、Cursor、下载工具、视频渲染器等），只需在它干活时跑一下 `agent-awake assertions` 查看其进程名与断言名，然后往 `~/.config/agent-awake/assertions.json` 追加一条规则即可：

```json
{
  "id": "my-app",
  "enabled": true,
  "process": "MyApp",
  "assertion_type": "NoIdleSleepAssertion",
  "name_contains": "Rendering",
  "name_not_contains": ["Playing audio"]
}
```

支持字段：`process`（字符串或数组）、`process_contains`、`path_contains`、`assertion_type`（字符串或数组，默认睡眠类断言）、`name_equals`、`name_prefix`、`name_contains`、`name_not_contains`、`enabled`。

### 2. Agent 原生生命周期 Hook

开箱即用支持 **Codex**、**Claude Code**、**Antigravity**、**Pi**，也支持任意自定义名称的 Agent（`agent-awake start/touch/stop <name>`）：

- Codex：`UserPromptSubmit` → `PostToolUse`（心跳）→ `Stop` / `Interrupt` / `SessionEnd`
- Claude Code：`UserPromptSubmit` → `PostToolUse`（心跳）→ `Stop` / `Interrupt` / `StopFailure` / `SessionEnd`
- Antigravity：`PreInvocation`（开始+心跳）→ `Stop`（含正常结束、用户取消与报错）
- Pi（`~/.pi/agent/extensions/agent-awake.ts`）：`before_agent_start` / `agent_start` → `turn_start` / `tool_execution_end` / `turn_end` / `session_*compact`（心跳）→ `agent_settled` / `session_shutdown`

### 3. 通用命令行包装：`agent-awake run`

遇到既不支持 Hook、也不会发 macOS 断言的命令行长任务，直接套一层：

```bash
agent-awake run --name build -- ./gradlew assembleRelease
```

运行期间自动续心跳并保持合盖不休眠，命令退出或 `Ctrl+C` 中断后立刻释放并原样返回子进程退出码。

---

## 安全与可靠性特性

- **多来源统一引用计数**：Hook 会话、系统断言规则、`run` 命令并行运行时，等**全部结束**才恢复休眠。
- **防误杀双保险**：释放 `SleepDisabled=0` 或触发 `pmset sleepnow` 前，会再次实时核查 `assertions.json` 规则，杜绝竞态窗口误睡。
- **绝不自锁**：强制忽略 `agent-awake` 自己启动的 `caffeinate` 进程。
- **合盖保活自动熄屏**：保活期间检测到合盖（`AppleClamshellState` 从开→合）且未外接显示器时，自动触发 `pmset displaysleepnow` 仅关闭屏幕背光，Agent 继续运行更省电（不影响接外接屏的合盖模式）。
- **合盖真正自动休眠**：全部任务结束后改回 `disablesleep 0`；若检测到确实合盖且未外接显示器（通过 `system_profiler SPDisplaysDataType` 判断真实外接屏），等待 **20 秒宽限期**无新任务后自动触发 `pmset sleepnow`。
- **多层熔断**：
  - **Transcript 看门狗 + 宿主 PID 存活检测**：App 崩溃或手动取消漏触发 Stop Hook 时秒级回收，无心跳默认 **30 分钟**自动释放。
  - **低电量强制熔断**：拔电且电量 **≤ 20%** 时立即放弃防休眠并恢复休眠。
  - **开机兜底重置**：附带登录 `LaunchAgent`，重启后保证 `SleepDisabled=0`。

---

## 快速安装（macOS）

### 方式一：下载 Release 预编译包（免编译，适合未装 Xcode CLT 的 Mac）

从 [GitHub Releases](https://github.com/K068/agent-awake/releases/latest) 下载 `agent-awake-*-macos-universal.tar.gz`（内置 `arm64 + x86_64` 通用二进制），解压后执行：

```bash
tar -xzf agent-awake-*-macos-universal.tar.gz
cd agent-awake-*
./install.sh --with-sudoers
```

### 方式二：从源码安装

```bash
git clone https://github.com/K068/agent-awake.git agent-awake
cd agent-awake

# 推荐：一键安装脚本、编译原生断言监听、配置 Hooks 与合盖权限（仅提示输一次开机密码）
./install.sh --with-sudoers

# 可选参数：
#   ./install.sh                # 不配 sudoers（仅开盖防休眠）
#   ./install.sh --no-monitor   # 跳过原生断言监听，仅纯 Hook 模式
```

> 安装脚本会自动备份并无损合并现有 Hook 配置，且不会覆盖已存在的 `~/.config/agent-awake/assertions.json`。
>
> `--with-sudoers` 写入的 `/etc/sudoers.d/agent-awake` 遵循**最小权限原则**，仅放行 `/usr/bin/pmset -a disablesleep 0` 与 `/usr/bin/pmset -a disablesleep 1` 两条命令，并用 `visudo -cf` 校验语法。

---

## 日常使用与排错

```bash
# 查看活跃任务、SleepDisabled、合盖状态、电量熔断与断言监听状态
agent-awake status

# 列出当前系统所有活跃电源断言及命中的规则（用于给新 App 写规则）
agent-awake assertions

# 包装运行任意命令行任务并保持合盖不休眠
agent-awake run --name job -- <command> [args...]

# 手动一键清空活跃记录并立即恢复正常休眠
agent-awake reset
```

### 可选环境变量

| 变量 | 默认值 | 说明 |
| :--- | :--- | :--- |
| `AGENT_AWAKE_ASSERTIONS_CONFIG` | `~/.config/agent-awake/assertions.json` | 电源断言规则配置文件路径 |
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
- **Codex CLI 断言兜底**：建议在 `~/.codex/config.toml` 的 `[features]` 中开启 `prevent_idle_sleep = true`，让终端版 Codex 也能走系统断言兜底。

---

## 协议

[MIT License](./LICENSE)

## cmux 多分屏

在 cmux 中照常启动已配置 Hook 的 Agent。新任务从环境变量读取 CMUX_WORKSPACE_ID 和 CMUX_SURFACE_ID，无需访问 socket 或修改 cmux 配置。优先使用 Agent 会话 ID，缺失时按分屏区分。同一分屏内同类、无 ID 的并发 Hook 仍会共享记录。

- `agent-awake status` 查看全局记录，包括系统电源断言。同一任务可能同时对应 Hook 和断言。
- `agent-awake status --here` 只列当前分屏的 Hook 和 run 记录。顶部电源信息仍为全局，单独的系统断言无法定位到分屏。
- 普通长命令用 `agent-awake run --name job -- ./job.sh`。只记录可执行文件名。不要包装整个交互式 shell，否则等待输入时也会保活。

### 诊断与保护

- `agent-awake doctor` 只读检查 Hook 配置、规则、监听服务、进程可见性、免密权限和系统热状态。CHECK 也可能是当前终端权限不足。Hook 配置存在不保证实际触发。
- `agent-awake log` 查看最近 30 条决策。状态目录下的 decisions.jsonl 达到 256 KiB 后保留一份上期日志。不记录对话内容、命令参数或会话编号。enable 和 release 的 pmset_ok 表示修改系统设置是否成功。
- Codex 的结构化错误事件和 Claude 的 API 错误标记在末条事件及心跳均静默 120 秒后才触发清理。其他有效任务或断言仍可保持唤醒。
- 系统热状态达到 critical 或电池供电且电量不高于 20% 时，保护机制会清除保活记录并解除防睡眠。合盖且未检测到外接屏时尝试立即休眠，任务可能暂停。已有 run 任务不会自动重新登记。热状态不可用时继续使用电量保护。
- 原生监听器接收电源事件。默认配置将补漏扫描设为 8 秒，漏报时可能比原来的 3 秒更晚识别。需要更快响应时可调整 assertions.json 的 poll_interval_sec。

分屏识别只读取终端环境变量。保活不依赖 cmux 进程或 Socket，普通终端也可使用。
