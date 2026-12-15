# quotabeat 🫀

**让 Claude Code 的长任务守在套餐额度之内：到线自动停手存档，窗口重置自动唤醒续跑，等待时用缓存心跳防止上下文过期，并在 Claude Desktop 内存紧张时保护托管会话不被后台驱逐。**

一个轻量的 Claude Code Skill，把**套餐额度守卫**、**提示缓存保温（cachebeat）**与 **Desktop 托管保活**合而为一。整个实现只有一个 `SKILL.md` 和一个 `quotabeat.sh`：纯钩子驱动、不联网、不用 Python、不污染全局 `settings.json`，读用量不多发任何一次请求，同时支持 **CLI 终端**与 **Claude Desktop 桌面端**。

## 为什么需要它

在 Claude Pro / Max / Team 套餐下跑长会话或无人值守任务，最容易踩中三个坑：

1. **撞上 100% 额度直接断档**：5 小时或一周额度一旦在某轮中途耗尽，请求会直接以 429 中断，Claude 连存档收尾的机会都没有。
2. **离开或等重置超过 1 小时，缓存过期付 20 倍代价**：Claude 每一轮都要重发整段对话历史。1 小时内命中提示缓存（Prompt Cache）只需 **0.1×** 输入价；一旦闲置超过 1 小时 TTL，回来发一句话就要按 **2.0×** 写入价重建整段上下文——在一个 50 万 token 的长会话里，冷启动一次相当于凭空烧掉 100 万 token 的套餐额度。
3. **Claude Desktop 内存压力驱逐后台标签页**：Claude Desktop 内置的 `CliGovernor` 每 10 秒检查一次系统可用内存；只要可用内存跌破 **5%**（浏览器、IDE、构建、Docker、WSL2 等均可能触发），后台隐藏且空闲超过 60 秒的普通会话进程会被 `SIGKILL` 回收，导致纯 hook 等待的定时唤醒中断。

`/quotabeat` 在当前会话里挂上静默钩子，把这三件事一并管起来：

1. **到线停手，留出备用。** 5 小时窗口用到 **87%**、一周用到 **97%**（均可调）时，Claude 在下一次工具调用后收到提醒：做完或存档手头这一步，记下下一步，结束本轮。线以上是备用额度，留给收尾、心跳和急用；过了备用的一半还没停，会再提醒一次。
2. **重置后自动唤醒接着做。** 被提醒停下的那一轮结束后，等待窗口重置（留 1 分钟余量）自动叫醒会话继续干活，不用人工盯盘；即便意外因并发会话耗尽预留而直接撞上 429，`StopFailure(rate_limit)` 钩子也会接管等到重置后唤醒。
3. **等待时心跳保温（继承自 cachebeat）。** 每 **47 分钟**一次心跳：钩子叫醒会话，Claude 只回一个 `.`。这次请求按 `0.1×` 缓存价读一遍上下文，整段历史的 1 小时缓存 TTL 就重新续满了。
   - **停在线上等重置**（知道要等到几点）：只有最后一段不超过 53 分钟就够了（1 小时缓存留 7 分钟余量）。因此心跳次数 = `⌈（到叫醒的分钟数 − 53）÷ 47⌉`：等 50 分钟不跳，等 100 分钟跳 1 次，等 5 小时跳 6 次。一次心跳读缓存约 `0.1×` 上下文价，缓存冷了重写约 `2.0×`（比热读多 `1.9×`）。所以**少于 19 次就一路跳到重置，否则一次都不跳**、醒来时冷读一次；如果不跳，停手提醒会附上当前上下文 token 数，让 Claude 简短询问你是否要手动 `/compact`。
   - **平时闲置停下**：默认再跳 **7 次**（`idle=7`，即停下后 7×47 分钟内）。第 k 次严格在停下后 k×47 分钟触发，按真实时钟算。你发话或 Claude 用了真正的工作工具，就从新的停下重新算。
   - **电脑待机防呆**：心跳只在缓存肯定还热时发出（距上次活跃不超过 53 分钟）。电脑休眠睡过了头就不跳，避免对着冷缓存白付 20× 重写费。计时器每次最多睡 1 分钟就看一次墙上时钟，电脑醒来后 1 分钟内即可按真实时间裁决。
4. **Claude Desktop 开启即托管（自适应单次 `CronCreate` 护盾）。**
   - 仅在检测到 Claude Desktop（`CLAUDE_CODE_HOST_SESSION_ID` 存在且未禁用 cron）时启用；**CLI 终端零额外工具调用**。
   - 开启 `/quotabeat`（且 `idle > 0`、`beat > 0`）时，立即挂一条有限时长（`idle × beat + 2m`，默认约 5.5 小时）的会话内单次 `CronCreate` 护盾（`recurring: false, durable: false`），让会话立刻进入 Desktop `evictionHold` 的 `"cron"` 高优先级白名单——**全程免疫 `<5%` / `<2%` 内存压力驱逐与闲置回收**，同时在用户坐在屏幕前时前置完成工具加载与权限检查。
   - 正常编码与每次 47 分钟心跳均保持 **0 额外工具调用**（心跳仍由 `Stop` 钩子以 1 次缓存 `.` 请求驱动，成本仅为 `ScheduleWakeup` 的一半）。
   - 到线暂停时，自动升级为精确无抖动的重置唤醒单次 cron（向上取整至重置 +60s 后的整分钟，自动避开 Claude Code 会提前最多 90s 抖动的 `:00`/`:30` 槽位；超过 68 小时的周限暂停自动分段接力，兼容 Desktop 72 小时单条持仓上限）。`Stop` 钩子读取完整 `session_crons`（无 16 KB 截断）闭环确认护盾生效，并在 `wake + 3m` 保留自动去重的兜底定时器；若 cron 被禁用或未建成功，无感降级回原 `Stop` 定时唤醒。
   - 闲置窗口跑完、电脑休眠导致缓存已冷、或用户已停止 `/quotabeat stop` 时，同步 `UserPromptSubmit` 钩子会以 `decision: "block"` 在本地 **0 API token** 拦截到期护盾并释放持仓，绝不留下常驻僵尸 tab 拖累系统内存。

## 安装

1. 把 `SKILL.md` 和 `quotabeat.sh` 放进 `~/.claude/skills/quotabeat/`：

   ```bash
   mkdir -p ~/.claude/skills/quotabeat && cp SKILL.md quotabeat.sh ~/.claude/skills/quotabeat/
   ```

2. 设置三个环境变量（让 Claude Code 把每次 API 响应头写进本地 debug 日志）。

   **Windows（PowerShell）：**

   ```powershell
   'ANTHROPIC_LOG=debug','DEBUG_SDK=1','DEBUG_CLAUDE_AGENT_SDK=1' | % { $k,$v = $_ -split '='; [Environment]::SetEnvironmentVariable($k,$v,'User') }
   ```

   **macOS / Linux（写入 shell 启动文件）：**

   ```bash
   export ANTHROPIC_LOG=debug DEBUG_SDK=1 DEBUG_CLAUDE_AGENT_SDK=1
   ```

3. **重启客户端**：桌面 App 完全退出再打开（连系统托盘图标一起退出），终端开新窗口——已经在跑的进程拿不到新环境变量。

> **环境要求**：`bash` 和 `coreutils`（Windows 上即 Claude Code 自带依赖的 Git Bash）。钩子在当前会话内自包含注册，无需修改全局 `settings.json`。

## 使用

在会话里直接输入斜杠指令：

```text
/quotabeat              启用：5 小时 87%、一周 97%，每 47 分钟一次心跳，停下后跳 7 次（Desktop 自动开启托管护盾）
/quotabeat 85 95        自定义两条停手线（也支持 5h=85 week=95、7d=95、weekly=95 或位置参数 85 off）
/quotabeat week=off     只看 5 小时窗口（5h=off、off 95 同理）
/quotabeat beat=30      心跳间隔，5 到 53 分钟（beat=off 关闭心跳）
/quotabeat idle=3       平时停下后跳几次（idle=0 只在停线等重置时心跳与挂盾）
/quotabeat stop         在当前会话里关掉（Desktop 同步取消护盾 cron 立即释放持仓）
```

你也可以直接用自然语言交代 Claude（比如「帮我跑完这批任务，用 quotabeat 看住额度和缓存」），Claude 会在长任务开始前自己调用它。

启用后会返回一行当前状态与实时额度（例如 `quotabeat on: stop at 87% ... Usage now: 5h 34% (12:47), 7d 52% (Wed 10:47).`）；如果环境变量未生效或暂时读不到用量，也会当场直说原因。

## 怎么做的

### 1. 用量从哪里来（不联网，不多发请求）

每次 Claude 请求 `/v1/messages`，Anthropic 返回的 HTTP 响应头里都自带当前账号的实时配额：
- `anthropic-ratelimit-unified-5h-utilization`（如 `0.35` 即 `35%`）与 `-5h-reset`（重置时间戳）
- `anthropic-ratelimit-unified-7d-utilization` 与 `-7d-reset`

开启上面三个环境变量后，Claude Code 会把每个响应头落盘到 `~/.claude/debug/`：
- **CLI 终端会话**：写入 `~/.claude/debug/<session-id>.txt`，每个响应一行。
- **桌面 App 会话**：写入 `~/.claude/debug/sdk-*.txt`，每个响应头一行（同一响应内各行顺序可能打乱）。桌面端会优先扫描 `sdk-*.txt`（跳过数 MB 且不含响应头的 `<session-id>.txt`），提速约 2 倍。

`quotabeat` 先扫日志尾部 128 KB（截断时自动跳过开头半截响应，避免单窗口漏读），同时兼容 2xx 的 `response start {` 与 429 等非 2xx 的 `response error (...) {`；若被突发日志（如会话重载时的大量 `count_tokens` 响应）冲远，则在同一文件内分级扩大回溯窗口（1 MB → 4 MB → 全文），每个字段取最后出现的值、不怕乱序，并自动丢弃所有窗口均已过期超过 1 小时的陈旧旧日志（避免把陈旧读数误报成 `0%`）。终端会话只读自己的日志；桌面会话通过环境变量 `CLAUDE_CODE_ORGANIZATION_UUID` 校验组织 ID，只认同一账号的响应，即使终端和桌面同时登录不同账号也绝不串台。

### 2. 五个钩子怎么配合

| 钩子 | 时机 | 做什么 |
| --- | --- | --- |
| `!` 指令（`SKILL.md`） | 调用 `/quotabeat` 时 | 执行 `quotabeat.sh arm`：写入会话停手线与心跳参数，返回现状（重载后重跑自动保留未过期的停线等待）；Desktop 下触发托管单次护盾建/删指令 |
| `PostToolUse`（后台，`asyncRewake`） | 每次工具调用后 | 从 debug 日志读用量，到线以退出码 `2` 提醒 Claude 收尾并在 Desktop 下升级为精确重置唤醒 `CronCreate`；记下这一轮是真正的工作（护盾续期自身工具调用不重置 `SINCE`） |
| `Stop`（后台，`asyncRewake`） | 每一轮结束时 | 读取完整 `session_crons` 闭环记录 `CRON_ID`；负责全部 47m 低成本心跳；到线暂停且有已确认的唤醒 cron 时退为 `wake + 3m` 去重兜底定时器，否则直接在 `wake` 唤醒；有新一轮、发话、`stop` 或关闭时 1 分钟内静默让位 |
| `StopFailure`（后台，`asyncRewake`，`matcher: rate_limit`） | 意外撞 429 时 | 兜底接管进入重置等待队列（不发心跳），窗口重置后自动唤醒 |
| `UserPromptSubmit`（同步） | 发话或 `[quotabeat-cron]` 触发时 | 用户发话时让旧计时器让位；`[quotabeat-cron]` 触发时当场裁决：已结束/已关闭/缓存已冷/已被覆盖则以 **0 API token** 静默拦截，需续期或恢复则注入上下文指引 |
| `SessionEnd` | 会话结束 | 清理状态文件，防止残留计时器打扰新会话 |

## 额度与日志开销

### 额度花在哪里
- **钩子、读用量与 0-token 拦截：0 token。** 全部是本机脚本，不发网络请求；过期/已冷/已取消的 `[quotabeat-cron]` 护盾在进入模型前直接拦截，不消耗 API 额度。
- **启用 Skill：** `SKILL.md` 正文约 500 token 进入上下文；Desktop 托管模式下启动与进入暂停时各 1 次极轻量的 `CronCreate` 调用（其余工作回合与每次心跳均为 0 额外工具调用）；CLI 下全程 0 额外工具调用。
- **心跳与唤醒：** 每次心跳按缓存价（`0.1×`）读一遍历史上下文，外加一行提醒和一个 `.` 回复；停在线上只在比冷重建便宜时跳，平时闲置最多跳 7 次。窗口重置后唤醒消耗一次正常请求。

### 开着三个环境变量的副作用与处理
- **`claude -p` 单次命令模式**：stdout 前面会多印出 SDK 的请求/响应调试记录（且 `-p` 模式不写 debug 文件）。如果有脚本解析 `claude -p` 的输出，可以加 `-d2e`（`--debug-to-stderr`）把调试记录改印到 stderr，或临时加前缀 `ANTHROPIC_LOG=warn claude -p ...`。
- **debug 日志体积增长**：Claude Code 默认只清理 30 天前的日志（`cleanupPeriodDays`），单文件不按大小轮转；实测桌面端连续高强度工作时 `sdk-*.txt` 每分钟约增长 60 KB。可以定期删掉一天前的旧日志（正在跑的会话一直在写入，不会被删）：

  ```bash
  find ~/.claude/debug -name '*.txt' -mtime +1 -delete
  ```

- **桌面 App 兼容性**：桌面版里这些调试行从内置 Claude Code 子进程的 stdout 流出，App 会自动把非 JSON 行归入日志并照常工作（已验证 Claude Code CLI `2.1.337`、内置 `2.1.309`–`2.1.330` 与 Claude Desktop `6.28899.6.0` / `18.35363.2.0`）。

## 限制与注意事项

- **客户端进程完全重启后需重新启用**：Skill 钩子与会话内单次 cron 随 Claude Code 进程注册；如果整个终端/Desktop App 被彻底退出或崩溃重启，或用 `--resume` 打开历史会话，需再跑一次 `/quotabeat` 重新挂钩（未过期的停线等待会自动保留并在 Desktop 下补建唤醒护盾）。
- **`auto` 权限模式说明**：Claude Code `2.1.330`–`2.1.337` 在 `default` / `acceptEdits` / `plan` / `bypassPermissions` 模式下对 `CronCreate` 直接放行；唯独 `auto` 模式会经过自动安全分类器审核。由于托管模式在 `/quotabeat` 启动当下即建盾，若分类器需要确认会在启动时立刻提示（不会拖到半夜暂停时卡住）；即便环境禁用了计划任务（`CLAUDE_CODE_DISABLE_CRON=1` 或组织策略关闭），`Stop` 钩子也会自动降级为原定时唤醒路径。
- **只管 5 小时和一周两个主窗口**：不跟踪额外按量计费（Extra Usage）池。
- **5 分钟短缓存自动停跳**：非订阅账号或掉入按量计费（Overage）时，提示缓存 TTL 只有 5 分钟，心跳留不住它，`quotabeat` 会在首次检测到 `ephemeral_5m` 写入时自动关掉心跳并告知你。

## 测试与排错

运行完整回归测试套件（145 项断言，覆盖 CLI 与 Desktop 托管护盾全生命周期、多窗口与夏令时回拨防提前唤醒、竞争态与 `>16 KB` `session_crons` 解析、429 响应错误解析、0-token 拦截与 `StopFailure` 兜底，通过 `QUOTABEAT_UNIT=1` 将 1 分钟压缩为 1 秒）：

```bash
bash tests/run.sh
```

排查问题时，只需建一个空文件开启钩子轨迹日志：

```bash
touch ~/.claude/quotabeat/debug
```

此后钩子每次触发的完整决策都会追加记录到 `~/.claude/quotabeat/debug.log`。

## 致谢与来历

- `Stop` 钩子 `asyncRewake` 心跳保活的思路来自 [cachebeat](https://github.com/ARahim3/cachebeat)（MIT）。
- 从本地响应头日志无感读取配额的做法来自用户的 `quota_headers.sh`。早期演进版本保留在 `archive/`。
