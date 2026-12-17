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

开箱即用支持 **Codex**、**Claude Code**、**Antigravity**，也支持任意自定义名称的 Agent（`agent-awake start/touch/stop <name>`）：

- Codex：`UserPromptSubmit` → `PostToolUse`（心跳）→ `Stop` / `Interrupt` / `SessionEnd`
- Claude Code：`UserPromptSubmit` → `PostToolUse`（心跳）→ `Stop` / `Interrupt` / `StopFailure` / `SessionEnd`
- Antigravity：`PreInvocation`（开始+心跳）→ `Stop`（含正常结束、用户取消与报错）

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
- **合盖真正自动休眠**：全部任务结束后改回 `disablesleep 0`；若检测到确实合盖且未外接显示器（通过 `system_profiler SPDisplaysDataType` 判断真实外接屏），等待 **20 秒宽限期**无新任务后自动触发 `pmset sleepnow`。
- **多层熔断**：
  - **Transcript 看门狗 + 宿主 PID 存活检测**：App 崩溃或手动取消漏触发 Stop Hook 时秒级回收，无心跳默认 **30 分钟**自动释放。
  - **低电量强制熔断**：拔电且电量 **≤ 20%** 时立即放弃防休眠并恢复休眠。
  - **开机兜底重置**：附带登录 `LaunchAgent`，重启后保证 `SleepDisabled=0`。

---

## 快速安装（macOS）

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
