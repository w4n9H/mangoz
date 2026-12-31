# MangoZ 功能设计文档 · P4（唤醒与节律：WakeScheduler + 三道门）

> 状态：设计草案 v1 · 2026-12-21 · **P4.1–P4.7 已完成**（基线 `v0.0.5` / `37af6a8`：P1–P3 已完成；本文只定规格，代码与测试按 §10 分步落）
> 前置：`docs/P0-functional-design.md` v1.4（D1 账本 / D2 形态 / D3 三层上下文 / D6 七条路三道门 / D9 工程纪律）、`docs/P1-functional-design.md`（15 类事件已定、`wake` / `decision` 预留、`ledger/ticks.jsonl` 预留）、`docs/P2-functional-design.md`（`prospects` / `ProspectPayload` / `NightlySchedule` / `NightlyOrganizer` 六步）、`docs/P3-functional-design.md`（工具 loop / `ToolRegistry` 33 项目录 / `ApprovalCenter` / `UsageMeter` / `AgentRuntime` 流式与取消 / `ContextAssembler` 七块）。
> 原始依据：`docs/raw/mangoz-wake-table-v0.2.html`（v0.2 · 2026-12-18 已拍板：七条唤醒路径、自定唤醒硬约束、三道门、主账 / 侧账、合盖补账）。出处别名同 P0 §7（`[W]` = 唤醒表、`[S]` = 存储、`[R]` = 运行时、`[M]` = 记忆、`[N]` = 自我叙事、`[T]` = 做事工具、`[E]` = 评估）。

## 1. 目标与验收

她从「被叫才回」升级为「自己有时间感」：白天她按节律醒来巡查，有事才过三道门开口；23:20 她能按自己定的闹钟醒来查一次 CI 结果并决定说还是继续等；一天 31 次心跳里绝大多数是沉默的，沉默只留侧账，不进主账本、不污染叙事投影。

必须同时成立：
1. **七条路，没有第八条**：`user_message` / `connector_event` / `prospective_due` / `self_scheduled` / `heartbeat` / `day_rhythm·morning` / `day_rhythm·night` 之外，没有任何叫醒她的入口；`WakePath.allCases == 7`，调度器的触发分派是穷举 `switch`，不设 `default` 兜底 `[W §00]`。
2. **醒 ≠ 开口**：醒来先过三道门（有事吗 / 能说吗 / 说得出处吗），三门是「与」；任何一门没过 = 沉默，只在侧账留一行，主账本不写 `wake` / `assistant_message`；只有全过才写 `assistant_message(kind: "proactive" | "brief")` `[W §03]`。
3. **自定唤醒必须有主**：`wake_schedule` 必须挂在一条未完成的前瞻上——引用已有 open `prospective_id`（用户回合里也可顺手新建一条、同时写 `prospect(add)`，绑定当前 `user_message` seq），醒来回合里只允许指向同一 `prospective_id`、**不能新建**；无主 / 前瞻已关闭 → 工具错误拒绝；同日 ≤ 5 次、单目标 ≤ 3 次、退避 1× → 3× → 6×；第 6 次不直接受理，转审批确认卡等用户批准 `[W §02][W §04]`。
4. **静默时段只看不说**：23:30–08:00 不写任何主动 `assistant_message`；到期前瞻的紧急提醒可走例外通道，最多 1 条、排到 08:00 后；合盖错过的到期前瞻必须补、错过的自定唤醒只追一次（先看 `expire_at`）、错过的心跳不补只做一次合并巡查 `[W §04][W §05]`。
5. **主账只记后果**：每次醒来在侧账 `~/.mangoz/ledger/ticks.jsonl` 记一行（可丢、可轮转 7 天）；主账本只在有后果时写（`wake(schedule|fire|done|expired|result)` / `decision` / 工具 / `assistant_message` / `prospect`），沉默唤醒不写主账 `[W §05]`。
6. **模拟时钟走 24h 门禁**：纯静默日 08:00–23:00 每 30 分钟一格 → 心跳侧账 31 行；主账主动开口 ≤ 3 条/天；静默时段 0 条主动开口；合法自定唤醒在 23:20 醒来一次；无主自唤醒被拒；第 6 次自定唤醒出审批卡 `[P0 §4 P4]`。
7. **工具与投影**：`wake_schedule` 从 `planned("P4")` 点亮为 `enabled`（可调工具固定 17 项 / 配了 DeepSeek 后 19 项；常驻 20 项不变，`approve` 仍只是机制）；`wake` / `decision` 两事件类开始写入；投影升 **schema v4** 新增 `wakes` 表；删库重建 / 旧 v3 库迁移后逐表相等（GoldenTests）。
8. **醒来只读**：所有非 `user_message` 的醒来回合只允许 `read` 档工具与 `wake_schedule`（只写「下一次何时醒」，不写工作区）；`write` / `external` / `irreversible` 一律在醒来回合拒绝（要动手必须等你回话或走审批卡）。
9. **不乱说话**：主动开口必须带出处（`grounding.evidence_seqs` 非空且每条 seq 可在账本查到，来自本轮检查结果或已有账本）；无出处 / 含糊「好像在跑」→ 不过门 3，降级为沉默（侧账记原因），绝不写 `assistant_message`。

## 2. 范围

**做**：
- `MangoZCore`：`Wake/` 新增 `WakeTypes`（七路枚举 / 常量 / 触发与候选结构）、`WakeGate`（三道门纯函数）、`WakeSchedule`（时刻、静默时段、心跳格、退避与到期纯计算）、`TickLedger`（`ticks.jsonl` 侧账追加 / 轮转 / 容错）、`WakePayloads`（`wake` / `decision` 宽松编解码）、`WakeScheduler`（actor：boot 重建 / 触发合并 / 门禁 / 调起醒来回合 / 收尾）。
- `WakeScheduler` 接七路：`wake_schedule` 工具执行体（含用户回合里新建前瞻 `prospect(add)` 的入口）；`prospective_due` 到期扫描；`heartbeat` 心跳巡查（可退避）；`day_rhythm·morning` 清晨简报；`day_rhythm·night` 接管 `NightlyOrganizer` 触发；`connector_event` 留标准注入入口（P4 用测试事件覆盖，真连接器 P7 接）；`user_message` 仍走现有 `AgentRuntime.send`，只做抢占 / 重置退避。
- `AgentRuntime`：新增 `runWake` 醒来回合入口（不写 `user_message`；每轮层注入「你为什么醒 / 要检查什么 / 只读约束 / 开口规则」；支持 `speak` 与 `quiet` 两种出口；写 `wake` / 工具 / `assistant_message(kind)` / `grounding`）。
- 投影：schema **v4** 新增 `wakes`（当前武装 / 已触发 / 完成 / 过期 / 取消）表；`Projector` 折 `wake` / `decision`；`EventSource` 追加 `self_scheduled` / `prospective_due` 两值（旧 9 值不变、旧行照常解码）；旧 v3 库迁移只 `CREATE TABLE wakes`。
- 预算：`UsageMeter` 增加 `self_wake`（5/天）、`proactive_speak`（3/天）、`morning_brief`（1/天）、`urgent_reminder`（1/天）四项策略；启动时由 `AppSession` 从当日账本回填已用，重启不重置。
- App：`WakeLoop`（App target 轻量定时器，按 `WakeScheduler.nextFireDate` 睡眠唤醒，不放进 Core）；`AppModel` boot 调 `reconcile`、发消息 / 批准 / 回答后重置心跳退避并执行待处理触发；M 正常显示主动 AI 气泡、S 最近一句同步（不弹系统通知 / 不响铃）；DEBUG 时钟偏移钩子供手测。
- 文档：README、P0（§4 P4 状态 / 口径补注）、P1 / P2 / P3 相关「P4 预留」行收口；测试与手测清单。

**不做**（明确划界）：
- **真连接器**（日历 / 邮件 / 文件监控适配器）→ P7；P4 只把 `connector_event` 路径、优先级、去重与注入接口备好，用测试事件验证。
- **「今天」可取消列表 UI / 折叠事流 / 承诺卡** → P5（P4 只落 `wakes` 投影与 `cancel` 能力；P5.7 已接叙事层「今天」折叠事流与承诺卡展示，承诺收口 / 改期写 `wake(cancel)`）。
- **7 个修订工具 / 提案预算 / 漂移探针** → P6（夜间整理仍只产 P2 已定的提案；`style_note` 等不因 P4 提前启用；设计已落盘 `docs/P6-functional-design.md` §5–§7）。
- **系统通知 / 菜单栏角标 / 声音 / 点击气泡跳到对应行** → 不属 P4；主动消息只进 M / S（打开才看见）。
- **专注模式 / 日历自动联动 / 自定义作息时间设置窗** → raw v0.3 以后；P4 固定默认值（心跳 08:00–23:00 / 30 min、静默 23:30–08:00、开口预算 3/天）。**P6 增量（`docs/P6-functional-design.md` §4.5 / Q13）**：onboarding 关系初始偏好（静默起止、主动档位 安静 1 / 适度 3 / 积极 5 次/天，默认仍 = P4 常量）经 `RelationPreferences` 进 `WakeSchedule` / `WakeGate` / `WakeScheduler`；未做 onboarding 的旧数据逐例保持 P4 行为，心跳与清晨固定节律时刻不变。
- 巡检网页轮询、后台常驻进程（App 关闭期间不工作；重开补账按 §6）；`wake_schedule` 跨设备；`connector_event` 真推送。
- 不做「自己调用 `wake_schedule` 把间隔设得更短」的绕过：退避与每日次数是服务端式硬约束，工具调用与定时器都过同一 `WakeGate` / `WakeLimits`。

## 3. 工程骨架（增量）

```
MangoZCore/
  Sources/MangoZCore/
    Wake/                             新增（纯逻辑 + 调度）
      WakeTypes.swift                 WakePath(7) / WakePriority / WakeTrigger / WakeCandidate /
                                      WakeDecision / WakeLimits（一屏常量）
      WakeGate.swift                  三道门纯函数：matter / canSpeak / evidence + 预算快照
      WakeSchedule.swift              纯计算：心跳格 / 静默 / 1h 冷却 / 退避 / expire / 合盖计划
      TickLedger.swift                ~/.mangoz/ledger/ticks.jsonl 追加、读、7 天轮转、坏行容忍
      WakePayloads.swift              WakePayload / DecisionPayload（宽松解码；旧行不变）
      WakeScheduler.swift             actor：reconcileOnBoot / tick(now:) / enqueueConnectorEvent /
                                      nextFireDate / schedule handler / cancel / wake turn 执行
    Ledger/LedgerEvent.swift          EventSource 追加 self_scheduled / prospective_due（仅追加值）
    Projection/Schema.swift           currentVersion = 4；v4DDL = wakes 表 + 索引；migrate v3→v4
    Projection/Projector.swift        折 wake / decision；wake 行落 wakes 表；新增 armedWakes() 读模型
    Runtime/AgentRuntime.swift        + runWake(_:)（不写 user_message；只读工具白名单；speak / quiet 出口；
                                       门 3 校验 evidence_seqs）
    Runtime/ContextAssembler.swift    build 增 wake: WakeInjection?，文本并入每轮层 `current`（稳定层 / 七块名不变）
    Tools/ToolRegistry.swift          wake_schedule planned("P4") → enabled；schema P4 定稿（prospective_id? / title? /
                                      because / check / after / at / …）；conventions 补 P4 唤醒硬约束；
                                      可调 17 项（无 DeepSeek key）/ 19 项（有 key）
    Tools/UsageMeter.swift            + self_wake / proactive_speak / morning_brief / urgent_reminder 策略 +
                                      hydrate(kind:used:at:)（启动回填，重启不重置）
    Tools/ApprovalCenter.swift        复用卡协议：第 6 次自定唤醒出一张 tool="wake_schedule" 的确认卡
    Runtime/AppSession.swift          boot：开库追平后创建 WakeScheduler，注入 clock / meter / runtime
    Narrative/NightlySchedule.swift   保持纯函数；P4 起由 WakeScheduler.day_rhythm·night 调用（App 不再直接调）
  Tests/MangoZCoreTests/
      WakeTableTests.swift · WakeScheduleTests.swift · WakeGateTests.swift · WakeSchedulerTests.swift
      TickLedgerTests.swift · WakeProjectionTests.swift · WakeToolTests.swift
      GoldenTests / SchemaTests / ContextAssemblerTests / ToolRegistryTests / UsageMeterTests（扩展）
mangoz/
  AppModel.swift                      WakeLoop（Task 睡到下一次 nextFireDate，最多 60 s 检查一次）；boot reconcile；
                                      发消息 / 批准 / 回答后 noteUserActivity + pump；主动消息刷新 messages / lastReply
  MView.swift                         （最小）主动 assistant_message 按普通 AI 气泡显示；不新增系统通知 / 角标
  SView.swift                         最近一句沿用 lastReply（只读投影）
  AppDelegate / AppSession 入口       DEBUG 时钟偏移钩子（仅 DEBUG）
scripts/gate.sh                       不变（swift test → xcodebuild build → 手测清单）
```

纪律沿用 P1 §3：`MangoZCore` 不 import SwiftUI / AppKit；**Core 内没有任何 `Timer` / `Task.sleep` 循环**——`WakeScheduler` 只暴露 `tick(now:)` / `nextFireDate(after:)`，真正定时由 App `WakeLoop` 驱动，测试用注入 `Clock` 手动拨表；时间 / ID 走 `Clock` / `IDGen`；唯一写入口仍是 `LedgerWriter`（主账 + 同链 `Projector.apply`）；侧账 `TickLedger` 独立、失败不影响主流程。

## 4. 唤醒表：七条路与优先级

| # | 路径（`WakePath`） | 谁触发 / 何时 | 信封 `source` | 优先级 | 默认醒来做什么 | 默认开口 | 主账本后果 |
|---|---|---|---|---|---|---|---|
| 1 | `user_message` | 你，随时；直接打断其他等待 | `user` | P0 | 现有 `AgentRuntime.send` 正常一问一答 | **直接开口**（用户主动，不过门 1/2；只守出处纪律） | `user_message` → 现有链路；不写 `wake` |
| 2 | `connector_event` | 连接器 / 系统（P7 接真适配器，P4 注入接口 + 测试事件） | `connector` | P1 | 先判相关度；不相关记一行走人；相关则检查并决定说不说 | 看门后决定 | `wake(fire)`（如进入检查 / 开口）+ 工具 + `assistant_message` |
| 3 | `prospective_due` | 系统：未完成前瞻 `due_at <= now` | `prospective_due`（新增枚举值） | P1 | 把到期的事摆出来（`check`），确认该不该提醒 | 看门后决定 | `wake(fire)` + `prospect(remind)`（开口时）+ `assistant_message` 或 `decision` |
| 4 | `self_scheduled` | 她自己 `wake_schedule` 定的时间到了 | `self_scheduled`（新增枚举值） | P2 | 带 `origin_seq`（schedule seq）醒来，执行 `check`，有结果说 / 没结果改期或放弃 | 看门后决定 | `wake(fire)` + 工具 +（`assistant_message` / `wake(result)` / `wake(expired)` / 再 `wake(schedule)`） |
| 5 | `heartbeat` | 系统：08:00–23:00 每 30 分钟（31 格） | `heartbeat` | P3 | 轻巡查：到期前瞻 / 漏掉的事件 / 说好今天问的；多数静默 | 看门后决定 · 多数静默 | 仅真有后果时写（`wake(fire)` + 开口 / 工具） |
| 6 | `day_rhythm·morning` | 系统：08:00（跟作息；P4 固定） | `rhythm` | 节律 | 汇总今天：到期承诺、昨夜提案、待你确认的卡；有事才给、每天最多一份 | 看门后决定 · 有事才给 | `assistant_message(kind:"brief")` 或 `decision` / 无 |
| 7 | `day_rhythm·night` | 系统：23:30 | `nightly`（`nightly` 事件沿用 `.nightly`） | 节律 | 跑 `NightlyOrganizer`（六步，幂等）；不打扰你 | **不开口** | 现有 `episode` / `growth` / `prospect(expire)` / `nightly` 等（不新增 `wake` 行） |

- **优先级 = 抢占顺序**：`user_message` P0 最高：你发消息时，任何正在等待或排队的调度唤醒都让位；已在跑的醒来回合（只读检查）若尚未写主账后果则取消并保留触发（下次 tick 重评），已写 `wake(fire)` 的只做收尾；处理完你再说 `[W §00]`。同一时刻多个触发合并为**一次醒来**：按优先级取主触发，其余作为同一回合的候选清单（例如 08:00 心跳格与清晨简报合并成清晨一次）。
- **起点与 23:30**：08:00 是清醒起点；23:00 最后一次心跳；23:30 静默起点兼夜间整理；23:30–08:00 之间任何到期 / 自定唤醒只允许只读检查且不开口（§5 门 2）。
- **08:00 合并规则**：`heartbeat` 的 08:00 格与 `day_rhythm·morning` 同一刻 → 只醒一次，按清晨简报路径跑（心跳格不另记一行、不另调模型）；若当天清晨无事，仍算该格一次心跳、侧账记 `day_rhythm_morning / noop`。因此纯静默日侧账仍有 08:00–23:00 共 **31** 个格行（08:00 那行路径是清晨，其余 30 行 heartbeat）+ 23:30 夜间 1 行；午前至 23:00 合计 31 个清醒时段格，口径写进测试断言名以免歧义。
- **connector 的 P4 边界**：只定义 `ConnectorEvent { id, kind, title, summary, payload, at, evidenceSeqs }` 与 `WakeScheduler.enqueueConnectorEvent(_:)`（P7 适配器调用）；P4 没有 `connector_*` 工具、不联网轮询、不注册连接器。去重键 = 连接器事件 `id`。
- **user_message 不与主动预算冲突**：你发起的对话回复不消耗 `proactive_speak` 3 次/天，也不受静默时段 / 刚聊过 1h 限制（你说话时她当然能回）；但它会重置心跳退避、并让普通主动开口（心跳 / 清晨 / 周记等）在 1h 冷却内保持沉默；**用户或她约好的定时事（`wake_schedule` 自醒 / 到期前瞻承诺）例外，到点就开口、不被「刚聊过 1h」挡住**（静默时段 / userBusy / 每日主动预算仍照常判）。
- **`origin_seq`**：`wake(fire)` 的 `origin_seq` 指回触发源——`self_scheduled` → 该次 `wake(schedule)` 事件 seq；`prospective_due` → 前瞻创建 / 上次提醒 seq；`connector_event` → 注入事件对应记录 seq（P4 测试可空）；`heartbeat` / 清晨可空。`wake(schedule)` 自身 `origin_seq` 指向调用它的 `tool_call` seq（或批准卡 `approval` seq）。

## 5. 三道门与硬约束

```
触发 → 合并 / 去重 → 门 1 · 有事？ → 门 2 · 能说？ →（醒来回合：只读检查）→ 门 3 · 说得出处？ → 开口 / 沉默
                                  └ 任一门不过 → 侧账一行 + 主账不写（已写 wake(fire) 的补 decision）
```

### 5.1 门 1 · 有事吗（`WakeGate.matter`）

- 必须是一个「出现了你不知道、你会关心、且证据在账上的新东西」：新结果、新变化、到期的承诺、相关的新邮件 / 日程 / 文件变化。只是「她想说两句」不算 `[W §03]`。
- 判据（结构化，不靠自由文本猜）：
  - `prospective_due`：`prospects` 行 `status == open`，`due_at <= now`，且该 `(id, due_at)` 未被交付过；证据 = `source_seq`。
  - `self_scheduled`：`wakes` 行 `status == armed` 且 `due_at <= now`；证据 = `prospective_id` 的 `source_seq` + 本次 check 工具结果 seq。
  - `connector_event`：事件 `id` 未在已交付集合；先由廉价判定（`heartbeat` 路由，Flash/low）输出 `{relevant: Bool, why: String}`；不相关 → 侧账 `noop(not_relevant)`。
  - `heartbeat`：纯函数预筛（无到期前瞻 / 无未交付卡片 / 无「说好今天问的」待办 → 直接 noop，不调模型）；有候选再调 `heartbeat` 路由判定 `{matter: Bool, candidates: [{ref_seq, why}]}`；`matter == false` → 侧账 `noop(no_matter)`。
  - `day_rhythm·morning`：账本派生清单非空（到期 / 逾期承诺、昨夜 `growth` 提案、挂着待确认的卡）才算有事；空 → 侧账 `noop(empty_brief)`。
- 门 1 不过：**完全不碰主账**（连 `wake` 行都不写），只写侧账。

### 5.2 门 2 · 能说吗（`WakeGate.canSpeak`）

输入纯数据：`now`（本地时区）、`lastChatAt`（最后一条 `user_message` / `assistant_message` 的 ts）、当日 `proactiveSpeak` 已用次数、候选是否紧急到期。任一不过 → `defer` 或 `silent`，**绝不写 `assistant_message`**：

| 条件 | 规则 | 结果 |
|---|---|---|
| 静默时段 | 本地 `23:30 <= 时刻 < 08:00` | 不开口；普通候选 `defer` 到 08:00 清晨（若仍有效）；`self_scheduled` / `prospective_due` 允许只读检查（`quiet check`），结果存 `wake(result)` / `decision`，不写 `assistant_message`；到期前瞻紧急提醒最多 **1 条/天** 量化延后到 08:00（`urgent_deferred`） |
| 刚聊过 | `now - lastChatAt < 3600`（1 小时） | 不开口；候选 `defer` 到 `lastChatAt + 1h` 之后的下一个 tick；不丢弃 |
| 主动开口预算 | 当日 `assistant_message(kind: proactive|brief)` ≥ 3 | 不开口；候选 `defer` 到次日 08:00（若仍有效）；`urgent` 同样不破预算 |
| 用户正在输入 / 在跑用户回合 | 用户优先 | 排队让位，等用户回合结束再评估 |
| 清晨简报 | 每天最多 1 份（`morning_brief` 1/天） | 已给过 → 不再给；门 2 不过时顺延到下一个可开口的时刻（≤ 下一格） |

- **预算口径**：只统计她主动发起的 `assistant_message`（`kind` = `proactive` / `brief`），用户回复（`chat`）与静默 `wake(result)` 不计；每天 0 点按本地时区重置。`urgent_reminder` 例外通道单独 1 次/天，但**不豁免**主动开口预算与 1h 冷却。
- 门 2 不过时若已选主触发为「进入醒来回合」（静默时段只读检查）：只允许 `read` 档工具；结果写入 `wake(result)`（`on_ready: quiet` 语义）或 `decision(gate:"can_speak", passed:false, reason:…)`；不产生可见消息。
- 其它情况门 2 不过：不调模型、不写主账，侧账记 `silent` / `deferred` 与 `reason`（`quiet` / `recent_chat` / `budget` / `user_busy` / `brief_used`）。

### 5.3 门 3 · 说得出处吗（`WakeGate.evidence`）

- 主动开口必须有来源，符合三域铁律：`user_said` / `tool_output` / `file_commit`（以及 `recall` 带 seq 的账本事实）；`assistant_message.grounding.evidence_seqs` 去掉 `recall_seqs` 后仍至少有 1 条，且每条都在账本存在、属于本轮候选或本轮工具结果 / 账本已有证据（不能是 `assistant` 自己以前说过的话）。
- 拿不到结果时可以说「查了 X，还没结果」：前提是本轮真实有对应 `tool_result` seq 进 evidence；含糊的「好像在跑了」没有证据 → 不过。
- 实现：`AgentRuntime.runWake` 在落 `assistant_message` 前调 `WakeGate.evidence(grounding:)`；不通过 → 不写 `assistant_message`（不写半条），写主账 `decision(gate:"evidence", passed:false)`（因为本轮已有 `wake(fire)` / 工具后果）+ 侧账 `silent(no_source)`。
- `on_ready: quiet` 的检查结果不需要「说得出处」给人看，但仍要带 evidence seq 落 `wake(result)`；无 evidence 的 quiet 结果也丢弃并记 `decision`。
- 允许的主动 `assistant_message.kind`：`proactive`（心跳 / 到期 / 自定 / 连接器）、`brief`（清晨）；过期收尾「没赶上，不追了」也用 `proactive`，evidence = 对应 `prospect.source_seq` / `wake` seq。新增枚举只在 Core 常量里，不新增事件类型。

### 5.4 硬约束（代码写死，不靠她自觉）

这些数她自己不能调；改只能改代码 / 发版（`WakeLimits` 单一常量表）：

| 约束 | 值 | 拒绝 / 处置 |
|---|---|---|
| 无主不自唤醒 | `wake_schedule` 必须挂到一条未完成前瞻：引用 open `prospective_id`，或仅用户回合用 `title` 新建（`prospect(add)`，`source_seq = user_message.seq`）；醒来回合只能沿用同一 `prospective_id` | 无主 / 已关闭 → `prospective_not_open` / `no_owner`，不建 schedule、不写 `wake` 行（仍按 P3 记 `tool_call` / `tool_result(error)`）；无主唤醒在调度层不存在入口 |
| 自定唤醒 / 天 | **不设上限**（2026-12-31 放开；`self_wake` 只计数不设 policy，`UsageMeter.record` 照常累计，不再出审批卡） | 仅展示今日已受理次数；无拦截 |
| 单目标连续 | **不设上限**（2026-12-31 放开；同一承诺仍只留 1 条 armed，新排取消旧 armed `superseded`；已过 `expire_at` 的 open 前瞻仍拒 `prospective_not_open`，同名复用跳过它） | 不再有 `target_fires_exceeded` |
| 退避间隔 | **不强制退避**（2026-12-31 放开；请求多少就按多少排，回执无 `fires_remaining` / `clamped`） | 只有 `due_at > now` 与 `expire_at > due_at` 校验 |
| `expire_at` | 默认 `now + 3h`（`due` 更晚时 `due + 30min`；绑定承诺时不超过承诺 `expire_at`）；显式值 > `due_at`，**不能晚于所属承诺 `expire_at`**；不限 24h 窗口（2026-12-31 放开） | 不合法 → `invalid_expire`；`due_at >= 承诺 expire_at` 或 `expire_at > 承诺 expire_at` → `wake_window_exceeded`；到 `expire_at` 仍 armed / 无结果 → `wake(expired)` + `prospect(expire)` |
| 静默时段 | 23:30–08:00 只看不说；紧急到期例外最多 1 条 / 天，延到 08:00 | 见门 2；例外用 `urgent_reminder` 计数 |
| 心跳退避 | 连续静默：30 min → 1 h → 2 h；用户一开口立刻回 30 min | 退避跳过模型巡查（该格仍记侧账 `noop(backoff)`），不影响到期 / 自定 / 连接器；状态仅内存 + 侧账尽力恢复，丢了最坏回到 30 min，不写主账 |
| 醒来只读 | 非用户回合仅 `read` 档 + `wake_schedule` | 其它工具调用 → `tool_result(error, "醒来回合只读")`，不执行、不产生副作用 |

## 6. 自定唤醒 `wake_schedule`（工具 + 调度）

`ToolRegistry` 已有目录项（P4 从 `planned("P4")` 点亮为 `enabled`，schema 在 P4 定稿——P3 只是目录占位）：
- 必填：`because`（为什么醒，一句写给自己也给人看）、`check`（醒来检查什么）；
- 二选一（都没有 → `tool_invalid_args`「无主」）：`prospective_id`（引用已有 open 前瞻）或 `title`（用户回合里新建一条前瞻；只允许用户回合，醒来回合传 `title` 直接拒 `no_owner`）；可再带 `due_at?`（默认 = 本次 `due_at`）与 `expire_at?`（默认 `now + 3h`）写进新前瞻；
- `after` 与 `at` 二选一（都可缺省 = `after: "30m"`）；`expire_at?`、`max_fires?`（1…3，默认 3）、`on_ready?`（`speak` 默认 / `quiet`）。
- **新建前瞻**：写 `prospect(op:"add", id:"p_…", kind:"promise", title, due_at, expire_at)`，`source_seq = 当前 user_message.seq`（谁的要求谁做主，不是她自己冒出来的）；紧接着写 `wake(schedule, prospective_id: 新 id)`。两步同一条调用链、同一 `turn`；任一步失败都不留 armed schedule。P2 §5 留下的 `prospect(add)` 写入者即此（`prospective_add` 修订工具仍是 P6 的自主提案入口，需确认卡，不在 P4；P6 设计稿 §5.3：确认卡批准后 `growth(apply)` 折 `prospect(add)`）。

- **时间解析**（2026-12-31 放宽）：`after` 支持 `30m` / `2h` / `90s`（5 s–24 h，最小 1 min 生效）；`at` 支持本地 `HH:MM`（下一次到来的该时刻）、本地 `YYYY-MM-DD HH:MM[:SS]`（空格或 `T` 分隔，无时区按本地时区）或带时区 ISO8601；`expire_at` 支持本地 `YYYY-MM-DD HH:MM[:SS]` 或带时区 ISO8601；都缺省 = `after: "30m"`；同时给 `after` 与 `at` → `tool_invalid_args`。`due_at <= now` → `too_far`；`expire_at <= due_at` → `invalid_expire`；超出承诺截止 → `wake_window_exceeded`；不限 24h 窗口。
- **受理顺序**：① 归属校验：`prospective_id` 存在且 open，或（仅用户回合）`title` 非空且可建新前瞻；醒来回合只允许 `prospective_id == 本次醒来的 prospective_id`（不产生无主新唤醒，也不改挂到别的目标）；**2026-12-31 补**：承诺醒来回合**省略归属**（不给 `prospective_id` / `title` / `self_note_id`）默认沿用本次承诺，闸门仍禁止新建 / 改挂；注入头写 `· 承诺 p_…`，约束行直接给 `prospective_id=p_…`；② 同一前瞻同时只允许 1 条 `armed`——新建即把旧 `armed` 标 `wake(cancel, reason:"superseded")`；③ 计数只记不拦（`usageMeter.record("self_wake")`，无上限、无审批卡）；④ 自记同 `due_at` 替换旧 armed（不算新增）；⑤ 需要时先写 `prospect(add)`，再写主账 `wake(op:"schedule", id:"wk_…", prospective_id, because, check, due_at, expire_at, max_fires, on_ready, base_interval)` + 投影 `wakes`。
- **工具返回**：`{id, prospective_id（或 self_note_id）, due_at, effective_after_sec}`（2026-12-31 起无 `fires_remaining` / `clamped`）；模型在回复里应当把实际约好的时间说出来（例如「我 23:20 自己醒一次来看」），该回复按普通回合落 `assistant_message(kind:"chat")`（这是她对你说话，不是主动开口，不计预算）。
- **到点醒来（`self_scheduled`）**：
  1. `WakeScheduler.tick(now:)` 发现 `armed && due_at <= now`；先过门 1（schedule 仍有效、前瞻仍 open、未过期）→ 门 2（静默时段允许只读检查、不开口；其余按 §5.2）。
  2. 写主账 `wake(op:"fire", id, prospective_id, fires+1, origin_seq:scheduleSeq)`（只有真的执行醒来回合才写；门 1 不过只写侧账）。
  3. `AgentRuntime.runWake`：上下文每轮层注入（不改稳定层 / 不改七块名）：
     ```
     【你为什么醒】self_scheduled · 承诺 p_<prospectiveID> · 账本 seq <scheduleSeq>：30 分钟前你定了「看 CI 跑完没有」
     【这次要做的】check: <check>
     【约束】只读检查；有结果才说；没结果且还要追，就再次调用 wake_schedule 沿用本次承诺（prospective_id=p_<prospectiveID>，省略也默认沿用）
     ```
  4. 出口三选一（工具结果决定）：
     - **有结果**：`on_ready == speak` → 过门 3 → `assistant_message(kind:"proactive")`，随后 `wake(op:"done", id, result:"…", evidence:[…])` + `prospect(op:"done", id)`（自动收口该前瞻）；`on_ready == quiet` → 不写 `assistant_message`，写 `wake(op:"done", result, evidence)` + `prospect(op:"done")`。
     - **没结果但还要追**：模型再次调用 `wake_schedule`（同一 `prospective_id` 或省略沿用本次承诺）→ 上一行 `wake(row)` 标 `done`，新 `wake(schedule)` 按请求时间生效（2026-12-31 起不退避、不限次数）；若超过承诺 `expire_at` 边界则 `wake_window_exceeded`，模型应说放弃。
     - **没结果且放弃 / 到点**：若 `now >= expire_at`：`wake(op:"expired")` + `prospect(op:"expire")`；`on_ready == speak` 且过门 → 一条 `assistant_message(kind:"proactive")`「没赶上，不追了」（evidence = schedule / prospect seq）；否则只留侧账。若未过期但模型不再定，则 `wake(op:"done", result:"未追")`，前瞻保持 open 由心跳 / 到期路径接手。
  5. 若同一时刻你又发消息：你的回合优先；runWake 还没写 `wake(fire)` 就取消保留触发，下一 tick 重评；已写的按取消收尾，不写半条回复。
- **第 6 次确认卡（2026-12-31 已取消）**：`wake_schedule` 不再出审批卡（每日上限取消，`self_wake` 无 policy）；`ApprovalCenter` 兼容路径（`approved_overflow` / 幂等）保留但正常流程不再触发。醒来回合全程不出审批卡。
- **过期 / 错过补账**：
  - App 关闭或合盖期间到点的 `self_scheduled`：重开后 `reconcileOnBoot` 逐条看 `expire_at`——未过期 → 只追一次（`due_at` 已过的按一次 fire 处理，不按次数补）；已过期 → 不执行检查，写 `wake(expired)` + `prospect(expire)`，若 `on_ready: speak` 且门 2/3 过 → 「没赶上，不追了」。
  - 错过的 `prospective_due`：**必须补**，按 `due_at` 升序逐个处理（各自过门 1/2，可合并为本轮一次开口）；错过的 `heartbeat`：不补，重开后只做**一次合并巡查**（把空窗内到期 / 未交付项合成一次），侧账补一行 `noop(catchup_merged)`；错过的 `connector_event` 保留队列一次重评；错过的 `day_rhythm·night`：仍按 `NightlySchedule.dueDay` 补跑一次（幂等，已有 `nightly(ok)` 不重跑）。

## 7. 三道门之外的节律：心跳 / 清晨 / 夜间

### 7.1 心跳（`heartbeat`）

- 格点：本地 08:00–23:00，每 30 分钟，共 31 格（08:00 若与清晨合并见 §4）；每格必记侧账（`outcome` 至少 `noop`）。
- 轻巡查内容（只读、低预算）：到期 / 逾期前瞻；`prospects` 里说好今天要问的；未交付的连接器事件；昨夜提案 / 挂卡；自己上次 `wake_schedule` 的 `check` 是否到点。先纯函数预筛，空则 `noop(empty)` 不调模型。
- 有事候选 → `heartbeat` 路由模型（P2b 设置窗 `routes.heartbeat`，默认 Flash/low）返回严格 JSON：
  `{"matter": true, "items": [{"ref_seq": 123, "why": "到期的承诺：交房租"}]}`；解析失败 / 超时 → 侧账 `noop(judge_failed)`（**不**重试、不猜、不写主账）；`matter == false` → `noop(no_matter)`。
- 有事 → 同一格合并成一个醒来回合（`AgentRuntime.runWake`，chat 路由）检查并决定开口；一次心跳发现多项合成**一次开口或一次动作**，不逐条弹。开口后把对应候选标已交付（`prospect(remind)`、`connector` 去重表 / 账本）。
- 退避：连续静默心跳使下一巡查间隔 30m → 1h → 2h（最多 2h）；你一发消息（`user_message`）立刻回 30m；门 2 拦住（刚聊过 / 预算 / 静默）也算静默。退避状态在内存，启动时从 `ticks.jsonl` 最近窗口尽力恢复，恢复不了从 30m 起。

### 7.2 清晨简报（`day_rhythm·morning`）

- 本地 08:00 一次；内容只从账本 / 投影派生，不编：今天 / 逾期未完成前瞻、昨夜 `growth` 未决提案、挂着待确认的审批 / 问询卡、到期需要提醒的事。
- 有事才给，最多 1 份/天；无事 → 侧账 `noop(empty_brief)`，不写主账。有问题才走门 1 / 门 2 / 门 3；通过 → 一条 `assistant_message(kind:"brief")`（计入 `proactive_speak` 与 `morning_brief` 预算）。
- 静默时段 23:30–08:00 攒下的「紧急到期」例外放行候选（≤ 1 条）并入 08:00 后第一份清晨 / 下一次可开口，不单独加戏。

### 7.3 夜间整理（`day_rhythm·night`）

- 本地 23:30 触发，`NightlyOrganizer` 六步不变（压情景 / 提案 / 到期扫描 / 抽检 / 落账），幂等仍由 `NightlySchedule.dueDay` + 已有 `nightly(ok)` 判定；不调 `canSpeak`，永远不写 `assistant_message`。P4 把 AppModel 原先 boot / 回合后的直接调用改为 `WakeScheduler` 的 night 路径 + boot 补跑，行为等价。
- 23:30 起进入静默时段；夜间醒来的 `self_scheduled` / `prospective_due` 只做只读检查（不开口），结果进 `wake(result)` / `decision`，清晨再按门评估。

## 8. 事件、payload 与投影 v4

### 8.1 新启用的事件（沿用 15 类信封，不加新 `type`）

| type | 何时写 | `source` | payload（全部只增不改、宽松解码） | 折到 |
|---|---|---|---|---|
| `wake` | `wake_schedule` 受理 / 触发 / 完成 / 过期 / 取消 / 静默结果 | 调度：`self_scheduled` / `prospective_due` / `connector` / `heartbeat` / `rhythm`；工具：`assistant` | `op: "schedule" \| "fire" \| "done" \| "cancel" \| "expired" \| "result"`, `id`, `prospective_id?`, `source?`, `because?`, `check?`, `due_at?`, `expire_at?`, `on_ready?`, `max_fires?`, `fires?`, `base_interval?`, `result?`, `evidence?: [seq]`, `approved_overflow?: Bool`, `reason?` | `wakes` 表（`result` 回填 `result` 列；`decision` 只进 `events`） |
| `decision` | 已进入醒来回合（已写 `wake(fire)`）后门没过，或门 2 拦下但需要审计的处置 | 同该路 | `gate: "matter" \| "can_speak" \| "evidence"`, `passed: Bool`, `reason: String`, `wake_id?`, `evidence?: [seq]`, `deferred_until?` | 只进 `events`（不建表；静默不入主账） |
| `prospect` | P4 新增写入者：`wake_schedule` 新建 / 完成 / 丢弃 / 过期，`self_scheduled` 收尾，`prospective_due` 提醒；`prospect(add/done/dropped/remind/expire)` 沿用 P2 payload 不变 | `assistant` / `self_scheduled` / `prospective_due` / `nightly` | 同 P2 `ProspectPayload`（`op, id, kind?, title?, due_at?, expire_at?, note?`） | `prospects` 表（P2 折叠已实现；P4 起 `add/done/dropped/remind` 真正被写） |

- **主账 / 侧账分界**：每次醒来（含静默）先写侧账 `TickLedger` 一行；主账只在出现后果时写。`wake(schedule)` 是工具后果（随 `tool_call` / `tool_result` 同链）；`wake(fire)` 表示真的开了醒来回合（后续必有工具 / 结果 / `decision` / 消息之一）；纯门 1 / 门 2 拦截不写主账。
- `EventSource` 仅追加 `prospective_due` / `self_scheduled` 两个 raw 值（编码 `"prospective_due"` / `"self_scheduled"`）；旧 9 个值与旧行字节不变。
- 事件 id：`wake` 的 `id = "wk_" + 8 hex`（`IDGen.entityID(prefix:"wk_")`）；`prospect` 沿用 `p_`；审批卡沿用 `appr_`；重建只读 payload id，不依赖随机。

### 8.2 投影 schema v4（`Schema.currentVersion = 4`）

只新增一张表（旧表 / 旧列不动）：

```sql
CREATE TABLE wakes (
  id TEXT PRIMARY KEY,
  prospective_id TEXT NOT NULL,
  because TEXT NOT NULL DEFAULT '',
  check_text TEXT NOT NULL DEFAULT '',
  due_at TEXT NOT NULL,
  expire_at TEXT,
  on_ready TEXT NOT NULL DEFAULT 'speak',
  max_fires INTEGER NOT NULL DEFAULT 3,
  fires INTEGER NOT NULL DEFAULT 0,
  base_interval INTEGER NOT NULL DEFAULT 1800,
  status TEXT NOT NULL DEFAULT 'armed',   -- armed | fired | done | expired | cancelled
  created_seq INTEGER NOT NULL,
  fired_seq INTEGER,
  result TEXT,
  updated_seq INTEGER NOT NULL
);
CREATE INDEX idx_wakes_due ON wakes(status, due_at);
```

- 迁移 `v3 → v4`：`CREATE TABLE wakes` + 索引 + `meta.schema_version='4'` + `PRAGMA user_version=4`（旧 v3 库直接升空表）；重建 / 删库重放逐表相等；v4 比代码新仍拒绝打开（`schemaTooNew` 不变）。
- `Projector.apply`：`wake(schedule)` → INSERT（status armed、fires 0、base_interval 秒）；`wake(fire)` → `fires = fires + 1, status = 'fired', fired_seq = event.seq, updated_seq = seq`；`wake(done/expired/cancel)` → `status = done|expired|cancelled, result = payload.result, updated_seq`；`wake(result)` → `result = payload.result, status = 'done'`（若仍 armed 则保持？规范：只对已 fired 行回填）；`decision` → 只进 `events`。渲染 / 索引不需要新 FTS 条目（唤醒文本不当记忆召回，避免自己脚步声污染召回）。
- 读模型：`ProjectedWake`（`id / prospectiveID / because / check / dueAt / expireAt / onReady / maxFires / fires / status / createdSeq / firedSeq / result`）；`projector.armedWakes()` / `wakes()` 供调度（armed 按 `due_at` 升序）与 P5「今天」使用（P5 已接）；`Projector` 仍「只吃事件、不读别的状态」。

### 8.3 侧账 `ticks.jsonl`

- 路径：`~/.mangoz/ledger/ticks.jsonl`（P1 §4 预留；只有 `WakeScheduler` / `TickLedger` 写，UI 只读）。一行一个 JSON（照 raw 记忆系统 §07 形状）：
  `{"ts":"2026-12-21T10:00:03+08:00","kind":"heartbeat","slot":"10:00","decision":"silent","why":"gate.no_thing","ms":38,"wake_id":"wk_…","ledger_seq":123}`
  - `kind` = 醒来的路径（`heartbeat` / `prospective_due` / `self_scheduled` / `day_rhythm_morning` / `day_rhythm_night` / `connector_event`；同一刻合并取主触发，不写 `user_message`）；
  - `slot` = 本地格点 `HH:mm`（到期 / 自定用应到时刻，开 / 关则 `"-"`）；
  - `decision ∈ {silent, open, acted, deferred, expired, nightly}`；`why` = 门 / 原因短码（`gate.no_thing` / `gate.quiet` / `gate.recent_chat` / `gate.budget` / `gate.no_source` / `gate.empty_brief` / `gate.judge_failed` / `gate.all_pass` / `catchup_merged` / `backoff` 等）；
  - `ms` = 该次醒来耗时（毫秒）；`wake_id?` / `ledger_seq?`：一旦该次醒来在主账落了后果（开口 / 动作 / `wake` / `decision`），侧账那行带主账 `ledger_seq`（首选 `wake(fire)` 或 `assistant_message` seq），两边对得上；纯沉默没有 `ledger_seq`；
  - 不带任何 key / 原文大段 / 用户隐私正文（`why` 是短码，不写用户内容）。
- 每次醒来一行（七路里除 `user_message` 外的调度触发；同一时刻合并只写 1 行，路径取主触发；08:00 清晨合并写 `day_rhythm_morning`）；`user_message` 不写侧账（不是她醒来）。**开口 / 动手那次两边都记**（主账 `wake` / `decision` / 工具 / 消息 + 侧账带 `ledger_seq`）；被门挡下的只写侧账。
- **不 fsync、不重建、可丢**：追加失败 / 磁盘错只记 `logs/`，**绝不能**阻断主流程；读取容忍坏行；保留最近 **7 个本地日**（启动 / 日切换时丢弃超龄行；单文件 > **2 MB** 也裁掉最旧行），可重写不留档、不导出（照 raw RULE 02/03）。它只服务两件事：**成本账**（心跳一天花了多少 / 醒来几次）与**调试**（`why` 分布 / 退避恢复）；没有任何「事实」依赖它。侧账被删 → 主账、投影、预算全部不受影响。
- 侧账不折 SQLite；预算与门禁一律以主账事件 / 投影为准（重启不丢）。

## 9. 上下文、回合与交互

### 9.1 醒来回合（`AgentRuntime.runWake`）与 `user_message` 的区别

- 不写 `user_message`；先写 `wake(fire)`（已在 `WakeScheduler`），由 `ContextAssembler.build` 以 `wake: WakeInjection` 组装：注入文本并入每轮层 `current`（`【你为什么醒】…` / `【这次要做的】…` / `【约束】只读…` / 门禁摘要），**不改稳定层**（prefix cache 命中保持）、**不改七块名**（`persona / tools / profile / recall / history / recent / current`），`context_snapshot` / 快照照常写（`ctx_hash` 进 `assistant_message`）；`user_message` 回合 `wake == nil`，字节与 P3 完全一致（旧快照 / 金测不变）。
- 每步请求仍 `stream:true`，tools = 当前启用工具（17 / 19 项）但运行时按 `WakeGate` 只放行只读效果 + `wake_schedule`；模型若调 `write` / `external` / `irreversible` → `tool_result(error)`，不执行。仍然串行 / 只读并发 ≤ 4，墙钟 / 步数上限沿用 P3（200 步 / 10 min）；醒来回合不再出审批卡（`wake_schedule` 第 6 次例外：出卡并结束回合，等用户批准）。
- 出口：`speak` → 校验门 3 → 写 `assistant_message(kind:"proactive"|"brief")`（`grounding` 带 evidence seq / tool seq）；`quiet` → 不写 `assistant_message`，结果文本交给 `WakeScheduler` 写 `wake(result)`；失败 / 取消 / 超时 → 不写半条回复，侧账 `silent(error)` / `decision`。
- `on_ready: quiet` 的 `wake(result)` 在 M 不显示、不占预算、不计 `lastReply`；P5「今天」已按折叠事流展示。

### 9.2 App 定时与并发

- `AppModel` boot 完后启动 `WakeLoop`（per 启动一个 Task）：`while !cancelled { let next = scheduler.nextFireDate(after: clock.now()); await sleep(min(next - now, 60s) / max(1s)); await scheduler.tick(now: clock.now()); if 新事件刷新 messages / lastReply }`。App 休眠 / 关闭期间不运行；唤醒后由 `tick` 的补账逻辑补一次（§6）。
- 事件串行：`WakeScheduler` actor 单飞；与用户回合互斥：`AppModel.send` 先拿用户优先权（让 `scheduler.yieldToUser()`，正在跑的醒来回合若尚未写后果则取消），用户回合一结束再 `pump`；`user_message`/`approve`/`answerAsk` 均调 `noteUserActivity(now:)` 重置心跳退避。
- 刷新 UI：调度产生的 `assistant_message` 走现有投影刷新（`messages` / `lastReply`）；M 时间流显示为普通 AI 气泡（`kind` 不影响气泡外观）；S 最近一句随 `lastReply` 更新；**不主动弹 M / S、不响铃、不弹通知、不动菜单栏角标**（P7）。
- 设置窗不加新开关（P4 固定 v0.2 默认值）；DEBUG 手测钩子（仅 DEBUG 且显式环境变量）：`MANGOZ_CLOCK_OFFSET=<秒>`（给 App 时钟加偏移，拨到 23:19 测自定唤醒 / 07:59→08:00 测清晨 / 23:35 测静默）、`MANGOZ_WAKE_TICK=1`（可选加速 tick 间隔，默认 60 s 上限）；沿用 `MANGOZ_SHOW_M=1` / `MANGOZ_SHOW_S=1` 方便截图；`MANGOZ_SKIP_KEYCHAIN=1` 仅跳过钥匙串，不绕过调度门。

## 10. 分步与状态

| 步 | 内容 | 状态 |
|---|---|---|
| P4.1 | 纯函数层：`WakeTypes`（七路 / 常量 / priority）、`WakeGate`（三门 + 预算快照）、`WakeSchedule`（心跳格、静默、1h、退避 1×→3×→6×、expire、合盖合并计划）；`WakeTableTests` / `WakeGateTests` / `WakeScheduleTests`（先红后绿） | ✅ 2026-12-21（`Wake/WakeTypes.swift` / `WakeGate.swift` / `WakeSchedule.swift`；24 例：表 4 / 门 10 / 节律 10） |
| P4.2 | 侧账 `TickLedger`（追加 / 读 / 7 天轮转 / 坏行容忍 / 写失败不致命）+ `TickLedgerTests` | ✅ 2026-12-21（`Wake/TickLedger.swift` + `AppPaths.ticksFile`；7 例） |
| P4.3 | 事件与投影 v4：`WakePayloads`、`EventSource` 追加值、`Schema` v4 `wakes`、`Projector` 折叠、`ProjectedWake` / `armedWakes`；`WakeProjectionTests` + Golden / v3 迁移 / 重建相等 | ✅ 2026-12-21（`Wake/WakePayloads.swift`、`Schema` v4、`Projector.applyWake/wakes/armedWakes`、`appendWake/appendDecision`；9 例 + `LedgerCodecTests`/`ProjectionTests` 同步 v4） |
| P4.4 | `wake_schedule` 工具点亮：`ToolRegistry` enabled（17 / 19、conventions）、`WakeScheduling` 协议 + `WakeScheduler` handler、5 次/天 + 单目标 3 + 退避 + expire、第 6 次审批卡、`WakeToolTests` | ✅ 2026-12-21（`Wake/WakeTime.swift` / `WakeScheduler.scheduleWake`、`UsageMeter` P4 默认策略 + `record`/`hydrate`、`ToolExecutor` 接线 + 批准幂等、`ToolRegistry` 点亮 19 / 13；6 例 `WakeToolTests`） |
| P4.5 | 醒来回合：`AgentRuntime.runWake`（只读工具、speak / quiet、门 3 evidence、不写 user_message）、`ContextAssembler.wake` 注入、`WakeScheduler` 七路分派 + 门 1/2/3 接线 + 主动消息投影刷新；`WakeSchedulerTests` 主套件 | ✅ 2026-12-21（`Wake/WakeTurn.swift`、`ContextAssembler.build(wake:)`、`AgentRuntime.runWake` + loop 醒来模式 + 门 3、`ToolRunning.rejectWakeTool`、`WakeScheduler.tick/nextFireDate/七路穷举分派/self_scheduled/prospective_due/过期/让位`；10 例 `WakeSchedulerTests` + `ContextAssemblerTests` 扩展） |
| P4.6 | 节律与补账：心跳预筛 / 判定 / 退避 / 31 格、清晨简报、夜间整理接管、合盖补账（due 必补 / self 只追一次 / heartbeat 合并 / connector 重评 / nightly 幂等补跑）、连接器注入接口；`WakeSchedulerTests` 24h 模拟套件 | ✅ 2026-12-21（`Wake/WakeJudge.swift`（`ConnectorEvent` / 判定协议 + `ModelWakeJudge` + `NightlyRunning`）；`WakeScheduler`：`nextFireDate` 加心跳格 / 23:30 夜间、`tick` 七路全接（心跳 08:00 与清晨合并 / 错过格合并 catch-up / 退避 `backoff` + 从 `ticks.jsonl` 恢复 + `noteUserActivity` 重置、清晨派生清单 + `isMorningBrief` 门 + `morning_brief` 预算 + 夜间 urgent ≤1 并入、夜间 23:30 + `NightlySchedule.dueDay` 补跑、连接器队列判定 / 去重 / 重试、门 2 延后内存节流、`reconcile` 合盖补账）；`WakeSchedulerTests` 新增 7 例 + `WakeJudgeTests` 3 例，旧 P4.5 用例按新节律行同步；457 cases +1 skipped） |
| P4.7 | App 接线：`WakeLoop`、`AppModel` boot reconcile / noteUserActivity / pump、DEBUG 时钟偏移钩子、M / S 主动气泡验证；文档 README / P0 / P1 / P2 / P3 口径同步 + 手测清单；`./scripts/gate.sh` GREEN | ✅ 2026-12-21（`mangoz/WakeLoop.swift`：`AppClock`（DEBUG `MANGOZ_CLOCK_OFFSET`）+ `WakeLoop`（启动先 `reconcile`，按 `nextFireDate(after:)` 睡 ≤60 s / `MANGOZ_WAKE_TICK=1` 加速，tick 后回调刷新）；`AppModel`：创建共享 `UsageMeter`（boot 从主账回填当日 `self_wake` / `proactive_speak` / `morning_brief`）+ `ToolExecutor(wakeScheduler:)` + `AgentRuntime(runner)` + `WakeScheduler`（attach runner / `ModelWakeJudge` / `NightlyOrganizer`），boot 启动 `WakeLoop` 补账；`send` / `approve` 先 `yieldToUser` + `noteUserActivity` 回合结束 `releaseUserTurn`（`endUserTurn` + tick + pump），`reject` 记用户活动；夜间整理改由调度器 `.dayRhythmNight` + boot 补账（DEBUG `MANGOZ_RUN_NIGHTLY=1` 保留强制手测）；`pumpAfterWake` 有新事件时 `refreshFromProjection`（M 气泡 / S `lastReply` 随投影刷新）；`xcodebuild` warnings=0；文档 README / P2 / P3 口径同步） |

## 11. 门禁与手测

`scripts/gate.sh`（`swift test` MangoZCore → `xcodebuild build` App，warnings=0）。每个新断言**先造一次红**。必须有的单测（按文件）：

- **`WakeTableTests`**：`WakePath.allCases.count == 7` 且 raw 与唤醒表逐字一致；同刻多触发按优先级合并（user > connector > prospective_due > self_scheduled > morning/heartbeat > night）；`user_message` 不写 `wake` / 不耗预算 / 重置退避；08:00 心跳与清晨合并只醒一次；无第八路（无该入口 / 无对应事件源）。
- **`WakeGateTests`**：门 1 无候选 / 无证据 / 「只是想说两句」→ 不过且不写主账；门 2 静默 23:29 过、23:30 不过、07:59 不过、08:00 过；刚聊过 59 分 59 秒不过、60 分整过；预算 2→可、3→不过；`urgent` 例外不破预算且每天 1 条；门 3 无 evidence / evidence 不在账本 / 只有 recall_seqs → 不过，有 tool_output seq → 过。
- **`WakeScheduleTests`**：默认 expire +3h / 显式生效 / `due_at <= now` 拒绝 / `expire_at <= due_at` 拒绝 / 超过 24h 也能约（2026-12-31 放开）；`after` / `at` / 缺省 30m / 同时给报错；静默跨午夜边界；合盖补账计划（到期必补按 due 排序 / 错过的自定只一次 / 心跳只合一次）。
- **`TickLedgerTests`**：追加一行（字段 `kind/decision/why/ms/ledger_seq` 齐全）/ 读回同 ts；8 天前旧行被清、7 天内保留；>2 MB 裁最旧；坏行跳过不崩；目录不可写时 append 不抛到调用方；`ticks.jsonl` 删掉后主流程照常；开口 / 动手那次带 `ledger_seq` 与主账对得上、沉默行没有。
- **`WakeProjectionTests`**：`schema v3 → v4` 迁移（空 `wakes`、旧行字节不变）；`wake(schedule/fire/done/expired/cancel/result)` 五列状态 / fires / result 正确；`decision` 只进 events 不建表；删库重建 == 逐步 apply（Golden 扩展）；v4 库拒绝旧代码打开（`schemaTooNew`）。
- **`WakeToolTests`**：`wake_schedule` 受理写 schedule（回执无 `fires_remaining` / `clamped`）；用户回合 `title` 新建前瞻（写 `prospect(add)`，`source_seq = user_message.seq`，再写 schedule）；`prospective_id` 与 `title` 都缺 / 同时给 → 错；醒来回合传 `title` 或 `prospective_id != 本次目标` → `no_owner` 且不写任何行；无主 / 已关闭前瞻 → `prospective_not_open` 且不写 `wake` 行；同一目标可连续约多次、不退避、无单目标上限；每天超过 10 次照常受理且不出审批卡；自记同 due 替换、多条共存无上限；`at` / `expire_at` 支持本地 `YYYY-MM-DD HH:MM` 与无时区 ISO，超承诺截止 → `wake_window_exceeded`；醒来回合 `wake_manage cancel` 可取消承诺 armed（`all` 仍只取消自记的）；工具在 `ToolRegistry` 为 enabled，可调 17 / 19 项、conventions 含「不限次数」；旧 `ToolRegistry` / `WebToolsTests` 计数断言同步。
- **`WakeSchedulerTests`**（核心）：**模拟时钟 24h 纯静默场景**——08:00–23:00 心跳格 31 行（08:00 清晨合并路径）、主账 0 主动开口、23:30 夜间处理且静默；**有事场景**——到期前瞻在 09:00 过三门 → 1 条 `proactive` + `prospect(remind)`、同一天 3 条后第 4 条被预算 deferred、23:30 后到期只读检查不开口且次日 08:00 最多 1 条 urgent；**自定 23:20**——schedule → 23:20 fire → 有结果开口 + done + prospect(done)，无结果再 `wake_schedule` 按请求时间续约（2026-12-31 起不再退避 / 不限次数）、过期 `wake(expired)` + `prospect(expire)` + on_ready quiet 只写 result；**门 3**——mock 模型给空 evidence → 无 `assistant_message`、侧账 silent、主账 `decision`；**只读**——醒来回合调 `write`/`shell_run` 写类 → 拒绝且无副作用；**合盖补账**——跨过 3 个心跳 + 1 个到期 + 1 个过期自定 → 心跳 1 行合并、到期补 1 次、过期自定只 expired / 不重复；**user 抢占**——自定触发中途用户发消息 → 用户回合先执行、未写后果的醒来被取消不落半条；**connector 注入**——同 id 二次忽略、不相关静默、相关开口。测试统一注入 `FixedClock` / 可变测试时钟（现有 `ApprovalTestClock` 风格）+ `UsageMeter` + 假 `ModelClient`（记录请求、断言每轮层注入文本、稳定层字节未变）。
- **`UsageMeterTests` 扩展**：四项新 policy 计数 / 日重置；`hydrate(kind:used:)` 启动回填后 `remaining` 正确；跨重启（新 meter + hydrate）预算不重置。
- **`ContextAssemblerTests` 扩展**：`wake != nil` 时注入只进 `current` 块、七块名不变、`system` 稳定层与 `systemVersion` 不变；`wake == nil` 时 hash 与 P3 金测一致；`SnapshotStore` 正常写。

**手测清单（P4 完成时逐项，用户点验）**：
1. 正常发一句话 → 回复、M 气泡、历史滚底与 P3 一样，不因新增调度变慢 / 多出奇怪行；`ledger/ticks.jsonl` 不因用户消息多行。
2. 发「盯着这个文件，1 分钟后自己醒来看一下变化」→ 她调用 `wake_schedule`，回你一句约好的时间；账本有 `wake(schedule)`，`wakes` 投影一条 armed；1 分钟后她醒（DEBUG 时钟偏移 / 短 after），M 出现 `wake(fire)` + 检查结果气泡或沉默；无结果时再次调用把间隔拉长（不能更短）。
3. 同一目标连续定 4 次 → 照常受理（只留最新一条 armed）；一天第 11 次 → 照常受理、不出审批卡（2026-12-31 放开）。
4. `wake_schedule` 带不存在 / 已完成的前瞻 → 明确报错，不建闹钟。
5. 把时钟拨到 23:35（DEBUG `MANGOZ_CLOCK_OFFSET`）→ 到期 / 自定醒来只在侧账留一行、M 无主动气泡；拨过 08:00 → 最多一条合并提醒 / 清晨简报，不重复。
6. 打开 M 一直看着时触发心跳：纯无事不发生任何气泡；把某个前瞻改到期 → 一条合并提醒，不逐条刷屏。
7. 确认静默日侧账：`wc -l ticks.jsonl` 心跳格 31 行（含 08:00 清晨合并行；夜间 23:30 另 1 行，若启用）；主账无 `assistant_message(kind: proactive|brief)`，只有 `events` 里 `wake` / `nightly` 等后果行。
8. 退出 App 跨过一个到期前瞻 + 一个自定唤醒时间再打开：到期提醒补一次、自定只追一次（过期的只留「没赶上」或沉默，不重放多次）；错过的多个心跳合成一行 `catchup_merged`。
9. 删掉 `ticks.jsonl` 再开 App：一切正常，预算 / 闹钟 / 到期全从主账与投影恢复。
10. 主动开口气泡只出现在 M / S（不弹通知 / 不响铃 / 不改菜单栏角标）；M 中主动气泡与普通 AI 气泡同宽同左缘、可复制；没有可见 `§seq`；S 最近一句更新。

## 12. 待拍板与已知风险

**待拍板（草案先按以下默认写，否决就改一处常量 / 规则）**：
- **Q1 第 6 次自定唤醒被批准后**：只放宽这一次（下一次超额仍出卡）还是当天后续全部放行？建议：**仅这一次**（每次超 5 都出卡，防套娃）。
- **Q2 每日 3 次主动开口预算口径**：是否把清晨简报、到期提醒、过期「没赶上」都算进去？建议：**全部主动 `assistant_message(kind: proactive|brief)` 计入**；用户来回对话（`chat`）与 `wake(result)` 不计。
- **Q3 门 2 拦截后的候选**：直接丢弃还是延迟重试？建议：**有时效的延迟重试**（静默→08:00 / 刚聊过→1h 后下一格 / 预算→次日 08:00），`urgent` 静默例外 1 条/天；超过 `expire_at` 自动作废。
- **Q4 心跳退避 vs「一天 31 行」**：建议保留 **31 格侧账行**（退避格记 `noop(backoff)`、不调模型）；如果你希望退避减少实际行数，改 `WakeSchedule` 一处并同步门禁数字。
- **Q5 08:00 心跳 + 清晨简报**：建议合并为一次醒来（只一行、不两次模型调用）；若坚持两路各自记一行，侧账全天行数口径改为 32。
- **Q6 连接器边界**：P4 只做 `connector_event` 路径 / 同一套门 / 注入接口，真日历邮件适配器 P7——是否接受「P4 七路全覆盖用测试事件验收」。

**已知风险 / 边界**：
- **模型判定 JSON 不稳**：heartbeat / connector 的相关度判定用严格 JSON 解析，解析失败按 `noop(judge_failed)`（不重试、不猜、不写主账）；坏一次只丢一格，不影响后续格。
- **成本**：心跳最多 31 次判定 / 天，默认走 `routes.heartbeat`（Flash/low）+ 纯函数预筛 + 连续静默退避；真正开口才走 chat 模型；预算 3 次/天封顶。
- **竞态与取消**：用户消息与定时 tick 可能同刻到达；`WakeScheduler` 单飞 + 用户优先 + `wake(fire)` 前后取消语义（§6）必须用 `WakeSchedulerTests` 的抢占用例锁死，避免半条回复 / 重复开口。
- **时区 / 跨午夜 / 夏令时**：静默、心跳格、预算都按注入 `TimeZone` 的本地日历算；测试固定时区与跨午夜边界；真实系统时区改变时下次 tick 按新时区重算（已过期的唤醒按过期处置，不重复）。
- **重启失败恢复**：调度状态以主账 `wake` 事件 + `wakes` 投影为准；`ticks.jsonl` 只做展示与退避尽力恢复；投影落后走 P1 追平；删库重放不依赖侧账。
- **醒来回合只读**：即使模型在醒来回合误判想写文件，也只拿到 `tool_result(error)`；所有真正写 / 外部动作仍需你的回话或审批卡（P3 闸门不变）。
- **前瞻归属 / 收口**：P4 允许 `wake_schedule` 在**用户回合**顺手 `prospect(add)`（`source_seq` 绑当前 user_message），醒来回合只许沿用同一 `prospective_id`；`self_scheduled` 有结果后自动 `prospect(done)` 是 P4 的简化（P6 的修订工具 / 用户明确 done 之前先如此）；若你之后在 P6 / P5 改了前瞻状态，调度器以投影 `status == open` 为准（已关闭就不醒），至多留下一条 `wake` 行，不破坏账本（P5 主权收口 / 改期已按此取消 armed 唤醒）。
- **未做而留痕**：系统通知 / 角标 / 声音、P5「今天」展示与取消入口（P5.7 已接折叠事流展示与承诺收口）、P7 真连接器、v0.3 专注模式 / 日历联动均不在 P4；本文不承诺其行为。

- **2026-12-31 放开（唤醒排期类限制取消）**：用户反馈 15:00 自唤醒续约被格式拒、被退避抬到 19:49 越过 18:00 承诺截止、醒来回合取消被拒——「各种限制导致很多东西都没法顺利干」，按清单放开：① 删退避 1×→3×→6× 与单目标连续 3 次上限（`WakeLimits.backoffMultipliers` / `maxScheduleHorizon` / `selfNoteMaxArmed` / `selfNoteArmedMinGap` / `selfWakeDailyLimit` 删除；`WakeSchedule.Interval` / `effectiveScheduleInterval` / `canScheduleMoreFires` 删除）；② `self_wake` 从 `UsageMeter.defaultPolicies` 移除（`record` 照常计数，不再出审批卡，`UsageMeter.record` 仍用于计数）；③ 调度窗口取消 24h 上限，默认 expire 仍 `now + 3h`（due 更晚时 `due + 30min`），绑定承诺时 clamp 到承诺 `expire_at`；④ `at` / `expire_at` 支持本地 `YYYY-MM-DD HH:MM[:SS]`（空格或 `T`）与无时区 ISO（按本地时区），非法日期拒；`due_at >= 承诺 expire_at` / `expire_at > 承诺 expire_at` → `wake_window_exceeded`；⑤ 醒来回合 `wake_manage` 可取消任何 armed（含承诺的，不动承诺本身；`all` 仍只取消自记的）；⑥ 回执去掉 `fires_remaining` / `clamped`，摘要 `约好 HH:mm 醒来`；额度注入改 `自唤醒 N 次`。保留：静默 23:30–08:00、主动开口/随口说日额度、门 3 证据、醒来回合不能 `title` 新建承诺。测试：`WakeToolTests` / `WakeSchedulerTests` / `WakeScheduleTests` / `WakeTableTests` / `UsageMeterTests` / `WakeGateTests` / `ContextAssemblerTests` 同步改写。

- **2026-12-22 修复（同名承诺重复）**：用户回合 `wake_schedule` 传 `title` 时，若已有同名 open 前瞻（典型：刚批准的 `prospective_add`）直接复用其 id 绑定并按它计单目标上限，不再新建第二条 `prospect(add)`；只有没有同名 open 前瞻才新建（`WakeToolTests.testScheduleWithTitleReusesExistingOpenSameTitleProspect` / `testScheduleWithTitleIgnoresClosedSameTitleProspect`）。

- **2026-12-22 修复（自醒 1 分钟后不触发）**：用户 15:13 让 `wake_schedule` 定 15:16 自醒（`wk_7ffa515e`·`p_492d1e6d`，15:14 回完话），15:16 没触发、15:18 承诺墙显示逾期。真因不是调度丢了：`WakeScheduler.tick` 看到 armed wake 且到点，但门 2 `WakeGate.canSpeak` 的 **1h 刚聊过冷却**（`WakeLimits.chatCooldown = 3600`，lastChat = 15:14 的助手回复）把它 deferred 到 16:14，而 `expire_at` 是 15:25，结果被过期；同样卡住所有「刚聊完就定的提醒 / 到期的承诺」。修法：`WakeGate.canSpeak` 加 `recentChatExempt: Bool = false`（默认 false，心跳 / 清晨 / 周记等仍受冷却）；`WakeScheduler` 的 `self_scheduled`（正常触发 + 过期补说）与 `prospective_due` 传 `recentChatExempt: true`——约好的定时事到点就说，静默时段 / userBusy / 每日预算照旧。测试：`WakeGateTests.testScheduledWakeBypassesRecentChatCooldownButNotQuietOrBudget`、`WakeSchedulerTests.testScheduledWakeIgnoresRecentChatButDefersWhileUserBusy`（原 recent chat 延后用例改为 userBusy 延后 + 10 分钟内仍触发）。门禁 `GATE GREEN`（868 cases，warnings=0）。

- **2026-12-22 修复（过期旧自醒把新的 1 分钟自醒抬到 5 分钟）**：用户 15:29 让 `wake_schedule` 定 1 分钟后的自醒（`at: 15:31`·`p_492d1e6d`），结果 `due_at` 被抬到 15:34:27（3× 基准 104 s → 312 s，`clamped: true`），回复说「同一件事连续自醒这是第二次所以拉到约 5 分钟」。不符合预期：该前瞻上一条 `wk_7ffa515e` 15:16 被旧口径的冷却挡住、15:25 已过 `expire_at`，从未真正触发却还挂着 armed（`tick` 在延后 snooze 未到时直接 `continue`、`nextFireDate` 只看未来 `due_at` 不看 `expire_at`，所以过了窗口也没收口成 expired，`prospects` 里 `p_492d1e6d` 还是 open），`scheduleWake` 按目标全部 `wakes.count`（含已过窗口的旧条）算成第 2 次，触发 3× 退避。修法：① `WakeScheduler.scheduleWake` 的连续链只算窗口未过 `expire_at` 的旧条（过期作废的不占单目标 3 次、不进退避基准；`fires_remaining` / `base_interval` 随之正确），并拒绝再把新自醒挂到已过 `expire_at` 的 open 前瞻（`prospective_not_open`），`title` 复用同名 open 前瞻时也跳过已过期的；② `nextFireDate` 给 armed 唤醒补 `expire_at` 候选、`tick` 不再因延后 snooze 跳过已过 `expire_at` 的唤醒，到点走 `wake(expired)` + `prospect(expire)` 收口（延后 / 预算 snooze 跨过窗口也按时过期）。测试：`WakeToolTests.testExpiredPreviousWakeResetsBackoffAndCount` / `testScheduleRejectsProspectPastExpireAndSkipsReuse`、`WakeSchedulerTests.testDeferredWakeStillExpiresAtWindowEnd`（均先红后绿）。

- **2026-12-23 修复（关屏 / 退应用几天后夜间整理漏跑）**：用户反馈晚上关屏或退出应用后夜间整理不触发。原因：① 应用关掉 / 系统睡眠期间进程不跑（只能下次打开补），而 `NightlySchedule.dueDay` 只认「当前候选日」（23:30 后今天、之前昨天），隔一天以上再打开、或次日 23:30 后才打开，更早的业务日就永远漏掉；② 关屏后 App 退后台可能被 App Nap 节流定时器，23:30 的 tick 迟迟不跑；③ 系统睡眠醒来后 `WakeLoop` 要等下一轮 ≤60 s 的 sleep 才 tick，没有立刻补账。修法：① `NightlySchedule` 新增 `dueDays(now:events:timeZone:maxDays:) -> [String]`（旧 → 新，候选最后一天仍是 23:30 后含今天、之前取昨天，再倒看 `backfillDays = 7` 天；已有 `nightly(ok/failed)` 或无业务事件的日跳过），旧 `dueDay` 改 `dueDays(maxDays: 1).last` 保持单日口径；`NightlyOrganizer` 新增 `runAllDue(now:)`（逐日 `run(day:force:false)` 补跑），`runIfDue` 返回最后一天结果，`WakeScheduler.tick` 夜间补跑判定改 `dueDays` 非空；② `WakeLoop` 持有 `ProcessInfo.beginActivity([.userInitiatedAllowingIdleSystemSleep])` 防 App Nap 冻住定时器（不阻止系统空闲睡眠 / 合盖），`stop()` 时 `endActivity`；③ `AppDelegate` 监听 `NSWorkspace.didWakeNotification` 与 `NSApplication.didBecomeActiveNotification` → `AppModel.reconcileAfterWake()` 立刻 `scheduler.reconcile(now:)` + 刷新投影。测试：`NightlyTests.testMissedOlderDayIsBackfilledOnNextOpen` / `testDueDaysListsMissedDaysOldestFirstWithinWindow`、`WakeSchedulerTests.testMissedOlderNightIsBackfilledOnNextTick`（先红后绿）。仍不承诺应用完全退出期间执行；退出期间等下次打开按 7 天窗口补齐，单日已 `failed` 的不自动重试。
