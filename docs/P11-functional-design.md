# MangoZ 功能设计文档 · P11（自主性：自记 + 自唤醒时间表 + 随口说）

> 状态：设计草案 v1 · 2026-12-29 · P11.1 ✅ · P11.2 ✅ · P11.3 ✅ · P11.4 ✅ · P11.4b ✅ · P11.4c ✅ · P11.4d ✅ · P11.4e ✅ · P11.4f ✅ 已落地（随 v0.3.1 发布）· P11.4g ✅（0.3.1 后补）· P11.5 待开工
> 前置：`docs/P4-functional-design.md`（七路唤醒 / 三道门 / `wakes` 投影 / schema v4 / 醒来只读）、`docs/P6-functional-design.md`（关系初始主动档位安静 1 / 适度 3 / 积极 5）、`docs/P7-functional-design.md`（连接器 / W1–W4 / 无系统通知）、`docs/P8-functional-design.md`（工作台 `work_*`）、`docs/P10-functional-design.md`（设置 4 类、叙事 4 页签、schema v4、预算降级）。
> 需求原文（2026-12-29）：
> 1. 给 mangoz 加一个「自记」的概念，以什么形式还要讨论；
> 2. `wake_schedule` 自唤醒的时间表要能在设置中可见，而且 mangoz 可以自己关闭自唤醒——比如她给自己排了 10、11、12 点，10 点醒来觉得太频繁，可以取消掉 11、12 点；
> 3. 允许「突然想说一句」这种场景；
> 4. 总体：让 mangoz 更自主，而不是一个机械化的工具；要的是**自然而然的主动感**，不要固定时段的「问候通道」。
> 一句话：P4 给了「七条路 × 三道门」的骨架，但起念的人只有用户和系统——P11 把「起念 → 记下 → 自己定时间醒 → 说 / 查 / 不说」这条链还给她。
> 编号说明：P10 §16 曾把 P11 预留为「验证与抉择（另文）」；2026-12-29 决定本编号改作「自主性」，验证与抉择顺延为 P12（另文）。

## 1. 目标与验收

P4 之后她有时间感，但自主性仍然被三件事锁死：**没有地方存念头**（只有用户的承诺/前瞻，醒来回合不能新建）、**不能自己取消**（`wake_schedule` 只能约，没有 list / cancel）、**「只是想聊两句」被门 1 直接拒**（`WakeGate.swift:7-13`，问候/分享没有由头通道）。同时现行 `budgetSnapshot` 把 `proactive | brief | weekly | work` 全算进 3 次/天主动额度（`WakeScheduler.swift:1618-1641`），人味一开口就被事务消息挤掉。

**设计原则（先定，后面所有细节服从它）**

1. **不新增固定通道**：`WakePath` 仍是七条，不加「清晨问候通道」「分享通道」；问候、分享、查资料都只是她从上下文泛化出的具体事件，走同一条链——她留一条自记，自己约（或被心跳捞起），醒来决定说不说、查不查。
2. **自记是她的念头，不是欠你的承诺**：自记不进承诺板、不进清晨到期清单、不被催办；承诺（prospect）仍只用于对用户的事。
3. **开口仍要有着落**：门 3 证据纪律不变。变化只在门 1——「由头」可以是自记（自记创建时就必须带账上存在的 `source_seqs`），所以不是回到「随便说」，而是「有由头才准说」。
4. **额度是天花板不是任务**：一天 0 条自记、0 次自唤醒、0 句 share 合法；她不欠每天一句问候。
5. **时间表透明**：她约的所有自唤醒在设置里看得见、可取消；她自己在醒来时也看得见接下来约了什么、能自己取消。
6. **边界不动**：醒来回合仍不写用户工作区、不出审批卡（`wake_schedule` 超日上限出审批卡不变；2026-12-29 上限放宽为 10 次/天，第 11 次起出卡）；静默 23:30–08:00、刚聊过 1h（自定唤醒豁免）、`userBusy`、对外动作审批都不变。

**验收（可测）**

1. **自记**：她能在醒着的回合（用户回合、心跳/自唤起等醒来回合）创建自记（`self_note add`，必填 `kind` / `text` / 有效 `source_seqs`）；能 `close`；过期按 `expire_at` 判失效。自记不出现在承诺板、清晨到期清单、心跳到期候选。
2. **自唤醒挂自记**：`wake_schedule` 支持 `self_note_id` 归属（不再只能挂用户前瞻）；醒来回合可对同一自记追加排期、可建新自记；同一自记同时最多 3 条 armed（支持 10 / 11 / 12 点），同一自记自醒链 ≤3 次、日自唤醒 ≤10 次（与承诺共享）。
3. **10–12 点场景（硬验收）**：给她一条自记排 10:00 / 11:00 / 12:00 三条 armed → 10:00 醒来，注入里列出 11:00 / 12:00 两条（id、时间、理由）；她在本回合调 `wake_manage` 取消这两条 → 写两条 `wake(cancel)`（reason `self_pruned`）；11:00 / 12:00 不再触发、不写 `assistant_message`；已消耗的自唤醒次数不退还。
4. **随口说**：自记驱动的开口写 `assistant_message(kind:"share")`，`grounding.evidence_seqs` 非空且每条在账本 / 本轮工具结果中（主要来自自记 `source_seqs`）；缺证据 → 门 3 拒、写 `decision(gate:"evidence", passed:false)`、不写消息。`kind:"share"` 不计入事务开口额度，单独计 `share` 额度。
5. **时间表可见**：设置 → 记忆与成长 新增「自唤醒」块，按 `due_at` 升序列出全部 armed（HH:mm、自记/承诺、because）；空态有文案；取消后该行消失且写 `wake(cancel)`；今日已受理次数 X / 10 可见。
6. **不加第八条路 / 不加固定问候**：`WakePath.allCases == 7` 不变；无 `morning_greeting` / `share` 之类路径；「早上好」由她自己在自记里写、自己排（或心跳捞起），不是代码排的 cron。
7. **预算口径**：`brief` / `weekly` / `work` 不再计入事务开口额度（各自原限不变：brief 1/天、weekly 1/周、work 事件驱动）；自记 `share` 单独一条额度（档位见 §8.2）；任意主动消息静默时段 0 条不变。
8. **迁移**：schema v4 → v5（新增 `self_notes` 表 + `wakes.owner_kind/self_note_id` 两列）；旧 `wakes` 行默认 `owner_kind='prospect'`、行为逐例不变；删库重建与原地迁移逐表相等。新增第 16 类事件 `self_note`（需同步 P0「15 类事件」口径）。
9. **门禁**：`./scripts/gate.sh` → `GATE GREEN`（warnings=0）；新增用例先红后绿；App target 手测项见 §14。

## 2. 范围

**做**

- `MangoZCore`：新 `SelfNotePayload`（`self_note` 事件）；新 `SelfNotes` 读模型（`projector.selfNotes()`）；`Schema` v5（`self_notes` 表 + `wakes` 两列 + 迁移）；`Projector` 折叠 `self_note` 与扩展 `wake` owner；`WakeTypes` 增 `WakeOwnerKind` 与常量；`WakeGate.matter` 支持自记归属、`canSpeak` 支持 `share`；`WakeScheduler` 支持 self-note owner 的 `self_scheduled` 全链路（调度 / 多条 armed / 触发 / 取消 / 收尾）、心跳候选加未排期自记、`budgetSnapshot` 拆口径；`AgentRuntime.runWake` 允许 `self_note` 与 `wake_manage`（内部写）、写 `kind:"share"`；`ContextAssembler` 注入 open 自记摘要 / 醒来注入「接下来已约」；`ToolRegistry` 新增常驻工具 `self_note`、`wake_manage`，`wake_schedule` 增 `self_note_id`；`WakeInjection` 增已约自唤醒清单；`ToolFeed` / `LookbackFeed` 兼容 `self_note` 事件与 `share` kind。
- App：`SettingsLayerView` 记忆与成长页新增「自唤醒」块（列表 + 取消）；`AppModel` 暴露 `armedWakes`（投影刷新 / tick 后刷新）与取消动作；M / S 对 `share` 气泡沿用普通 AI 气泡（无须新样式）。
- 文档：本稿、`P0`（事件 16 类 / 唤醒口径）、`P4`（七路表内 `self_scheduled` 归属扩展 + 门 1 口径补注）、`README`、`CHANGELOG` 收尾（发版另定）。

**不做**（明确划界）

- 不加第八条 `WakePath`；不做固定时段的「问候 / 分享 / 夸夸」cron；不按「每天必须说 N 次」驱动。
- 不放开醒来回合写用户工作区（`write/edit/trash/shell_run` 非只读、`work_delegate` 仍拒）；不放开醒来回合出审批卡（既有例外不变）。
- 不做系统通知 / 角标 / 弹窗（沿用 P7/P10：主动消息只进 M / S）。
- 不做「用户编辑 / 手写自记」的 UI（自记是她的；设置里只可见自唤醒时间表并可取消）。
- 不做反馈打分 UI / 自动升档学习（P11 二期视数据再议；§8.4 只留数据口径）。
- 不自建大量课题巡逻：`look` 自记必须由她主动写、带由头、受限额；不做定时全网扫。
- 不改承诺（prospect）语义与承诺板；不动 `ApprovalCenter` 流程；不做多设备同步。

## 3. 概念与术语

| 词 | 定义 | 与相邻概念的区别 |
|---|---|---|
| **自记**（self-note，`sn_…`） | 她给自己留的一张纸条：kind（`say` / `followup` / `look`）+ 一句话 + 必填出处 seq + 时限 | 不是**承诺**（prospect 是欠用户的事、进承诺板、到期要提醒）；不是**工作台任务**（work task 是要交付的活）；不是**问询**（ask 是向她人提问） |
| **自唤醒**（armed wake） | `wakes` 表里由某条自记（或承诺）owned 的一次 armed；路径仍是 `self_scheduled` | P4 自唤醒必须挂 open 前瞻；P11 扩展 owner 为 `prospect | self_note` |
| **随口说**（share） | 自记驱动的非事务开口：`assistant_message(kind:"share")` | 不是 `proactive`（事务开口：到期承诺 / 连接器 / 心跳正事）；不是 `brief`（清晨简报）/ `weekly` / `work` |
| **由头** | 一条自记创建时必须带的 `source_seqs`：账本里已存在的 seq（用户消息、情景、事实、工具结果等） | 门 3 的 evidence 来源之一；没有由头的「想说话」仍不过门 |
| **事务开口** | `assistant_message(kind:"proactive")`：提醒、正事、办完回报 | 继续走原主动额度 |
| **节律消息** | `brief` / `weekly` / `work` | 系统节律产生，P11 起不再占事务开口额度 |

**统一心智模型**（全部七路之内）：

```
她醒着：从上下文泛化出某件该做/值得说的事（用户回合 / 醒来回合）
  → self_note add（由头 source_seqs + kind + 时限）
  → 想现在说：可立刻被下一次心跳捞起（未排期自记）
    想稍后说/稍后查：wake_schedule(self_note_id, at/after) 约 1–3 次
  → self_scheduled 醒来：读自记 + 看接下来已约（可 wake_manage 取消）
     → say/followup：只读检查 + 决定说或不说 → share（带 evidence）或 silent
     → look：read / web 只读查 → 有结论 share（带链接/证据），无结论 silent / 再约
  → 说出去了：self_note close（spoken），同自记剩余 armed 自动 cancel；
    取消/过期：wake(cancel)/wake(expired)，自记回到 open（watchdog/heartbeat 可再捞）或 close
```

## 4. 自记（Q1 形态待拍板）

### 4.1 形态选项（留给老板拍板）

| 选项 | 形态 | 优点 | 代价 | 建议 |
|---|---|---|---|---|
| **A（推荐）独立对象** | 新事件 `self_note` + 新表 `self_notes`（schema v5）；`WakePayload` 增 `self_note_id`；`wakes` 增 `owner_kind/self_note_id` | 语义干净：念头 ≠ 承诺；生命周期、限额、TTL、候选过滤各自独立；不污染承诺板 / 清晨清单 / 周报；可审计（事件带 source seqs） | 要升 schema v5 + 第 16 类事件（P0 口径、Golden / Projection 测试要同步）；代码面最大 | ✅ |
| B 复用 prospect | 不加表/事件，给 `prospects` 加 `kind = "self"`（标题当内容，`source_seq` 当由头） | 改动最小（无 schema v5）；wakes 归属、退避、审批全复用 | 承诺板 / 清晨到期 / 心跳候选 / 周报都要按 kind 过滤，漏一处就把念头当承诺提醒；`ProspectPayload` 无多出处 seqs；语义长期混乱 | 不推荐 |
| C 记在 wake 上 / system config | 自记不独立存储，直接塞进 `wakes.because/check` 或 `system(config)` 的 JSON | 零 schema 变更 | 无法存未排期的念头、无法列/关/过期、无 source 绑定、不可审计；等于没有「自记」 | 不推荐 |

推荐 A。若选 A，`EventType` 从 15 类变 16 类（`case selfNote` / rawValue `self_note`），P0 写死的「15 类事件」口径须同步改；12 张表变 13 张表 + FTS 不变。下面 §4.2 起按 A 写；选 B 时把 §4 的 `self_notes` 表映射成 `prospects(kind=self)`、取消 §10 的 schema 变更并补「kind 过滤清单」。

### 4.2 自记字段与 kind

| kind（动作类型，不是场景） | 她打算做什么 | 默认 TTL | 允许什么动作 | 说出后 |
|---|---|---|---|---|
| `say` | 想说出来的一句话（内容任意；问好 / 念叨 / 分享都只是泛化出的例子） | 24h | 只读检查；可立刻说或约时间说 | 说即 close(`spoken`) |
| `followup` | 回头聊的话头（「晚点问问他 X」） | 72h | 同上 | 说即 close(`spoken`) |
| `look` | 想先查/先看再说的事（比如从上下文觉得他可能用得上某个资料） | 72h | 醒来可 read / web 只读多步查（→ runWake 已有） | 有结论 share 后 close；查不到保持 open |

- 不设 `greet` / `share` 等 kind：问候是 `say` 的例子，不是独立通道。
- `text` ≤ 300 字（一句至三句，是她给自己的话，不是给用户的正文）。
- `source_seqs` 必填、≥1 且每条都在账本存在（创建时校验；不合法 → `tool_invalid_args: self_note_source_invalid`）。典型：刚聊完的用户消息 seq、情景/事实 seq、工具结果 seq。
- 默认过期时长、每日创建上限、open 总上限见 §5.5；Q4 可调。

### 4.3 存储与生命周期（方案 A）

```sql
CREATE TABLE self_notes (
  id TEXT PRIMARY KEY,                 -- sn_…
  kind TEXT NOT NULL,                  -- say | followup | look
  text TEXT NOT NULL,
  source_seqs TEXT NOT NULL,           -- JSON int 数组，≥1
  status TEXT NOT NULL DEFAULT 'open', -- open | closed
  close_reason TEXT,                   -- spoken | dropped | superseded | expired | user
  expire_at TEXT,
  created_seq INTEGER NOT NULL,
  closed_seq INTEGER,
  updated_seq INTEGER NOT NULL
);
CREATE INDEX idx_self_notes_open ON self_notes(status, expire_at);
```

- **事件**：`self_note`（第 16 类）——`op: add | close`；payload `SelfNotePayload { op, id, kind, text, source_seqs, expire_at, reason }`（宽松解码；`add` 带全量，`close` 只带 id/reason）。
- **状态**：`open` → `closed`。过期不靠后台任务改状态：读模型把 `status='open' && expire_at <= now` 视为失效（不进候选、不允许再被 `wake_schedule` 引用）；夜间整理把过期 open 行补写 `self_note(close, reason:"expired")`（幂等，一次）。
- **关闭时机**：说出（`spoken`）；她自己 `self_note close`（`dropped`，比如念头没了）；用户回话后她决定不说了（`dropped`）；过期（`expired`）；一夜未用被清理（`expired`）。`user` 保留给未来「用户清理自记」（本期不做 UI）。
- **不进**：承诺板 `CommitmentBoard`、清晨 `morningItems`、周报、进度统计。**进**：上下文当前块（open 摘要）、心跳候选（未排期的 `say`/`followup`）、`self_note` 工具 list、`narrative_read` 不加（自记不是叙事）。

### 4.4 工具 `self_note`（新增常驻，可调）

| 项 | 规格 |
|---|---|
| 名称 / 分组 / 效果 | `self_note`，组「读自己」（与 `narrative_read` / `pointer` 同组）；`effect: .write`，`gate: .auto`；只写她自己的账本（不碰工作区、不发外部请求），所以不走审批卡 |
| 动作 | `action ∈ add | close | list`（同 `job` 的合并工具风格） |
| `add` 参数 | `kind`（enum `say|followup|look`）、`text`（1–300 字）、`source_seqs`（可选 int 数组；缺省自动取本轮锚点：用户回合 = 本轮最新 `user_message.seq`，醒来回合 = 触发源 / `wake(fire)` seq；显式给了就全部校验存在） |
| `close` 参数 | `id`（`sn_…`）、`reason`（`spoken|dropped` 可选，默认 `dropped`） |
| `list` 参数 | `status`（`open|closed|all`，默认 `open`）；返回最多 20 条（id / kind / text / 出处 seq / 过期时间） |
| 回合可写性 | 用户回合 ✅；醒来回合 ✅（内部写白名单：`self_note` 的 add/close/list，不含任何工作区写） |
| 回执 | 成功：`self_note_ok · ssn_xxx · kind · 过期 HH:mm`（醒着回合）或简洁一行；校验失败：`tool_invalid_args: self_note_source_invalid / self_note_text_too_long / self_note_limit_exceeded` |
| 限额 | 见 §5.5（每天新建 ≤12；open 总 ≤20；超限 `self_note_limit_exceeded`；2026-12-29 放宽） |

> `prospective_add`（承诺）走审批卡、`kind` 由模型给（promise/todo）；`self_note` 不走审批卡，两者不合并——避免「念头也要你点头」变回机械感。

### 4.5 上下文注入

- `ContextAssembler.build` 在每轮层 `current` 末尾追加（不进稳定层 / 不改七块名）：
  ```
  【你留着的自记】（只读；要关就 self_note close）
  - sn_ab12 [say] 想问他昨晚说的那个方案后来咋样了（出处 128）
  - sn_ab13 [look] 查一下他周三要讲的 topic（出处 130）
  ```
  最多列 5 条 open（按过期时间近的优先）；没有 open 自记 → 不输出这一段（旧上下文逐字节不变，金测不动）。
- 醒来回合的注入（§9.1）额外带 `【接下来已约的自唤醒】` 与（若有时）触发候选自记 id。

## 5. 自唤醒调度改造（时间表可见 + 她自己能取消）

### 5.1 归属：owner 从「前瞻」扩展到「前瞻 | 自记」

`WakePayload` / `wakes` 行：

| 字段 | 说明 |
|---|---|
| `owner_kind`（新） | `prospect`（默认，旧行自动落这个）\| `self_note` |
| `self_note_id`（新） | `owner_kind = self_note` 时必填 `sn_…` |
| `prospective_id` | 现有列保留（NOT NULL）；self_note 唤醒时写空串 `""` 占位，读取一律按 `owner_kind` 分派 |
| 其余字段 | `because` / `check` / `due_at` / `expire_at` / `on_ready` / `fires`… 不变 |

`wake_schedule` schema 扩展：

- 新增可选 `self_note_id`（与 `prospective_id` / `title` 三选一，互斥；都给 → `tool_invalid_args`）。
- 醒来回合：可以引用**任意一条 open 且未过期的自己的自记**（不再局限当前触发那条），理由：10 点醒来想补约、或给「回头再聊」的自记排时间；同时仍允许沿用当前 target（prospect 或 self_note）。
- 用户回合：`self_note_id` 可引用（她刚在用户回合自记完就排）；`title` 路径（新建承诺）不变。
- 无主校验：三者都没有 → `no_owner`（不变）。

### 5.2 同一自记多条 armed（支持 10 / 11 / 12）与限额

现状：同一前瞻同时只允许 1 条 armed（旧的 `cancel(superseded)`）。P11 区分两种 owner：

| 规则 | 承诺（prospect） | 自记（self-note） |
|---|---|---|
| 同时 armed 数 | ≤1（不变；新排取消旧的） | **≤3**（同自记可一次排 10/11/12）；同 `due_at` 重复登记 → 替换旧的（`superseded`），不算新增 |
| 同一自记 armed 最小间隔 | — | ≥5 min（`selfNoteArmedMinGap`；2026-12-29 由 30min 放宽；10/11/12 合规） |
| 同一 owner 自醒链上限 | 3 次（`targetMaxFires`，不变） | 3 次（链 = 该自记未过期且未取消的 wakes，armed + fired + done 都算；cancel 不算） |
| 退避 1×/3×/6× | 按现有连续链逻辑 | **只对「醒来后再次登记」生效**：已在 10:00 fire 过的，再约 13:00 以 `previousFires` 抬间隔；一次性预排的 10/11/12 不受退避影响（否则排不出 11/12） |
| 每日自唤醒总上限 | **共享 10 次/天**（`selfWakeDailyLimit`；prospect + self_note 一起算；第 11 次出审批卡；2026-12-29 由 5 放宽） | 同左 |
| `max_fires` | 1–3（不变） | 1–3（默认 1；表示「这一条 armed 最多被触发的次数」；self_note 多 armed 与它叠加时以自醒链 3 次封顶） |

限额常量（`WakeLimits` 追加，代码写死，她不能自己调）：

```swift
static let selfNoteMaxArmed = 3
static let selfNoteArmedMinGap: TimeInterval = 5 * 60
static let selfNoteDailyCreateLimit = 12
static let selfNoteMaxOpen = 20
static let selfNoteSayTTL: TimeInterval = 24 * 3600
static let selfNoteFollowupTTL: TimeInterval = 72 * 3600
static let selfNoteLookTTL: TimeInterval = 72 * 3600
static let shareBudgetByLevel: [String: Int] = ... // 见 §8.2
```

（2026-12-29 拍板：自记新建 12/天、open 20；自唤醒 10/天共享、第 11 次出审批卡；share 安静 2 / 适度 4 / 积极 8。同自记 armed ≤3、自醒链 ≤3 不变；间隔 ≥30min 后于同日放宽为 ≥5min。）

### 5.3 取消：新工具 `wake_manage`（新增常驻，可调）

| 项 | 规格 |
|---|---|
| 名称 / 分组 / 效果 | `wake_manage`，组「唤醒」；`effect: .write`、`gate: .auto`（只改她自己的闹钟） |
| 动作 | `action ∈ list | cancel` |
| `list` | 返回全部 armed 自唤醒：id / due（本地 `HH:mm` 或 ISO）/ 自记或承诺 / because（截 40 字）/ 自记 text（若有）。按 `due_at` 升序，最多 20 条 |
| `cancel` | 二选一：`wake_id`（单条）或 `self_note_id`（该自记全部 armed）；`all: true`（只取消 self-note-owned 的全部未来自唤醒，不动承诺的）；`reason` 可选（默认 `self_pruned`） |
| 可取消范围 | **醒来回合**：只能取消 self-note-owned 的 armed（不能擅自取消用户承诺的提醒）；**用户回合**：任何 armed 都可（用户说「别提醒了」时用），写 cancel 记 `source: assistant`（或用户直接操作走 `.user`） |
| 取消效果 | 追加 `wake(cancel)` 事件（带 id / owner / reason / source / turn），Projector 置 `status='cancelled'`；**不退还**已消耗的自唤醒次数；**不自动关闭自记**（自记可继续被心跳捞起/改约/`self_note close`） |
| 取消与自记 | 若该自记已无 armed 且 `self_note` 仍 open → 保持 open；若她连说都不想说了，另调 `self_note close`（`dropped`） |
| 回执 | `wake_cancelled · 2 条` + 剩余 armed 列表（一行一条） |
| 审批 | 取消不涉及外部动作 / 工作区，不出审批卡 |

**10:00 验收路径**：08:00 前后某回合 `self_note add(kind:say, text:"…")` → `wake_schedule(self_note_id:sn_x, at:"10:00"/"11:00"/"12:00")` ×3 → 10:00 `self_scheduled` 醒来 → `WakeInjection` 带 `【接下来已约】11:00 wk_2、12:00 wk_3` → 她判断太频繁 → `wake_manage(action:cancel, wake_id:wk_2)` + `wake_id:wk_3` → 11:00 / 12:00 两个 tick 无 `PendingWake`（投影已 cancelled），不写任何 `assistant_message`；她能说就说（share）或保持沉默；若说了，`self_note close(spoken)` 并自动把该自记剩余 armed 也 cancel（本来就没了）。

### 5.4 醒来注入（`WakeInjection.rendered` 扩展）

在现有三/四行基础上追加（无论路径，只要存在 armed self wake）：

```
【接下来已约的自唤醒】（今日已受理 3 / 5 · 用 wake_manage 可改/可取消）
- wk_…  11:00 自记 sn_…「想问他中午吃啥」· 因为…
- wk_…  12:00 自记 sn_…「想说昨天那个事」· 因为…
```

若本次是 self-note-owned 的 `self_scheduled`，`【你为什么醒】` 与 `【这次要做的】` 追加自记身份与内容：

```
【你为什么醒】self_scheduled · 自记 sn_abc [say] · 账本 seq 128
【这次要做的】按自记内容看要不要说；说说得出处；不想说就 silent
【来自你的自记】想问他昨晚说的那个方案后来咋样了（由头 seq 128）
```

约束行（按 owner 区分 `WakeTurn.constraint`）：

- self_note `say` / `followup`：`只读检查；可写自记 / 取消自己的自唤醒；有由头才说，说得出处；太频繁就 wake_manage 取消后面的；不想说 silent`
- self_note `look`：`只读检查（可用 read / web_search / web_fetch）；查到了带出处说，查不到 silent 或再约；不写工作区`
- 其它路径约束不变。

`WakeInjection` 新字段：`ownerKind: WakeOwnerKind`、`selfNoteID: String?`（触发自记）、`upcomingSummary: [UpcomingWake]`（渲染用；由 scheduler 在构造时现读投影填入，纯数据）。

### 5.5 触发处理（`handleSelfScheduled` 分支）

以 `wake.ownerKind` 分派：

1. **prospect**：现有逻辑逐例不变（前瞻 open 检查、门 2 `recentChatExempt:true`、证据 `prospect.sourceSeq`、收尾 `closeProspectDone`）。
2. **self_note**：查 `self_notes` 投影：
   - 不存在 / 不是 open / 已过 `expire_at` → 写 `wake(cancel)`（reason `self_note_closed` / `self_note_expired`）+ 侧账 silent（与承诺前瞻 closed 的处理对称）。
   - `evidenceSeqs = selfNote.sourceSeqs`；`readyOnly` 按 `wake.onReady`（quiet → 只读检查，写 `wake(result)`，不写消息）。
   - 门 1：`WakeGate.matter(evidenceSeqs: selfNote.sourceSeqs, existingSeqs: ledgerSeqs, ownerKind: .selfNote)` → 自记本身即由头（§8.1）。
   - 门 2：`canSpeak(..., isShare: true)`（`say` / `followup` / `look` 三种自记的开口都按 `share` 计）；`recentChatExempt: true`（她约好的时间，沿用 self_scheduled 语义）；静默时段允许只读检查（不是开口）。
   - 醒来回合：`tools = wakeSpecs`（含 `self_note` / `wake_manage` / `wake_schedule`；仍无工作区写、无 `work_delegate`）。
   - 结果：
     - **speak**（audience：`say`/`followup` 直接说；`look` 查完有结论才说）：`AgentRuntime.runWake` 写 `assistant_message(kind:"share")`，`grounding.evidence_seqs` = 自记 source seqs ∪ 本轮工具结果 seqs（她必须引至少一条）；`WakeRunOutcome` 增 `selfNoteID`；scheduler 收尾：`self_note(close, spoken)` + 同自记剩余 armed 自动 `wake(cancel, reason:self_note_spoken)` + `wake(done)`。
     - **quiet**（沉默 / 查无结论 / 不想说）：写 `wake(result)`（或 `wake(done)`）；自记保持 open；如果是 `look` 且她决定再等（`wake_schedule` 同 self_note 再次登记）→ 按退避链处理。
     - **门 3 未过**：写 `decision(gate:"evidence", passed:false)` + `wake(done, "没说出处，没开口")`（同现有 evidenceRejected 处理），不写 `assistant_message`。
   - 触发时不再自动 `closeProspectDone`；self_note 关闭规则见上。

### 5.6 心跳候选加入未排期的自记

`heartbeatCandidates(now:)` 追加：

- open、未过期、kind ∈ {say, followup} 且**没有 armed wake** 的自记（即她「念头记下了但没约时间」，等心跳自然捞起）。
- 创建不足 10 分钟的跳过（刚记下的念头不急着同一格心跳就捞，避免打断刚说完的话；她若想立刻说，可在同一回合直接说，或下一次心跳）。
- `refSeq = selfNote.createdSeq`（自记事件 seq，必然在账；满足门 1/3 候选来源），`kind: "self_note"`，`summary: "自记：\(text 前缀 40 字)"`。
- `look` 不自动进心跳（查资料是要花步骤的，必须由她显式排期）。
- 心跳判定（Flash）判 `matter == true` 后进入醒来回合；`WakeInjection` 的 `detail` 带候选自记 id；醒来回合若说（share）→ 关闭该自记 + 取消其 armed；若沉默 → 该格不再重复挑同一条（按 tick 内去重，下次心跳可再挑；自记 TTL 到点自然失效）。
- 心跳退避（连续静默 30m→1h→2h）不变；未排期自记存在时不会直接跳过判定，只在判定为 matter 后仍过门 2 的 `share` 额度。

## 6. 「突然想说一句」（随口说）：从上下文泛化，不是场景清单

### 6.1 是什么：一个泛化机制

不是一条新路径、不是一个固定时段、也不是「问候 / 分享 / 查资料」几类预设通道。它指的是她**每次醒着拿到上下文后，自己从里面泛化出某件「我应该做 / 值得跟他说」的事，并把它记成自记**：

```
上下文（最近对话 / 情景记忆 / 事实与人物 / 承诺与日程 / 工作台任务 /
        连接器与工具结果 / 她自己留着的自记 / 时间间隔 …）
  → 她泛化、判断「这件事值得做 / 值得说——用户没提，但我觉得该做」
  → self_note add（由头 source_seqs + 动作类型 kind + 时限）
  → 此刻就说/做，或 wake_schedule(self_note_id, …) 约时间，或留 open 由心跳捞起
  → 醒来再看一眼：说 / 查 / 改期 / 取消 / 沉默
```

- **泛化主体是模型（她）**，不是规则表：代码与提示词不枚举「问候 / 分享 / 查资料」；那些都只是这条链跑出来的**具体事件**（§6.2 的例子仅说明性质）。
- **泛化时机**：她醒着的模型回合——用户回合、心跳 / 自唤起等醒来回合；不另设后台巡逻，不做夜间批处理自动生成自记。
- **素材不设白名单**：当前上下文里的一切都可以是素材（刚聊的话、记忆、承诺与到期、任务、工具结果、她留着的旧自记、时间间隔……）；但**落地必须带 `source_seqs`**（账上确实存在的由头）——有由头才算事（门 1 / 门 3 仍守）。
- **动作由她定**：想现在说就本轮开口（`share`）；想晚点说 / 想先查就 `wake_schedule(self_note_id, …)`；不确定就先留着（open，心跳可能捞起）；觉得不该做就 `self_note close` 或沉默。
- **kind 只是动作类型**（`say` 说出来 / `followup` 回头聊 / `look` 先查再看），不是场景分类；没有「问候」「查资料」这类 kind 或路径。

### 6.2 这是例子，不是通道（不要为它们写模板）

| 泛化出的具体事 | 怎么落地（同一条链） |
|---|---|
| 早上想打个招呼 | `self_note(say, 由头=… )` → 约 08:30 或等心跳捞起 → 说一句 `share`。不言明就不说，没有「每天必问候」的任务。 |
| 突然想起一件事想问他 | `self_note(say|followup, 由头=上次对话 seq)` → 留 open 或约时间 → 醒来自然提起 → 说即关闭。 |
| 觉得他周三要讲的 topic 用得上 | `self_note(look, 由头=… )` → 约时间 → 醒来只读查（read / web_search / web_fetch）→ 有结论 `share`（带链接/出处），查不到 silent 或再约。 |

这三条走同一条泛化链、同一套门禁与额度；代码与提示词里都没有「问候」「查资料」的类型或通道。

### 6.3 门禁改造（只改门 1 / 门 2 的口径，门 3 不动）

- **门 1 · 有事吗**（`WakeGate.matter` 增 `ownerKind: WakeOwnerKind = .prospect` 缺省参数，旧调用不变）：

  ```swift
  public static func matter(
      evidenceSeqs: [Int64],
      existingSeqs: Set<Int64>,
      merelyWantsToTalk: Bool = false,
      ownerKind: WakeOwnerKind = .prospect
  ) -> WakeGateResult {
      // 自记归属：有由头即可（自记创建时已校验 source 在账上）
      if ownerKind == .selfNote {
          guard !evidenceSeqs.isEmpty,
                evidenceSeqs.allSatisfy({ $0 > 0 && existingSeqs.contains($0) })
          else { return .silent(.noThing) }
          return .pass
      }
      // 其它路径：原逻辑逐字不变
      guard !merelyWantsToTalk else { return .silent(.noThing) }
      guard !evidenceSeqs.isEmpty else { return .silent(.noThing) }
      guard evidenceSeqs.allSatisfy({ $0 > 0 && existingSeqs.contains($0) }) else {
          return .silent(.noThing)
      }
      return .pass
  }
  ```

  即：「只是想聊两句」在没有自记时仍被拒；有自记 + 由头就过——不是放松纪律，是把「由头」定义从「系统事件」扩到「她从上下文泛化出来、有出处的念头」。

- **门 2 · 能说吗**：`canSpeak` 增参数 `isShare: Bool = false`；预算分支在 `userBusy` / 静默之后：

  ```
  if isShare {
      if budget.shareUsed >= budget.shareLimit { return .deferred(.budget, until: nextMorning) }
  } else if isMorningBrief {
      if budget.morningBriefUsed >= 1 { return .silent(.briefUsed) }
      if budget.proactiveSpeakUsed >= budget.proactiveLimit { deferred(.budget) }
  } else {
      if budget.proactiveSpeakUsed >= budget.proactiveLimit { deferred(.budget) }
  }
  ```

  （`recentChatExempt`：`self_scheduled` 仍豁免；静默时段照旧「只看不说」；`userBusy` 照旧 defer。）

- **门 3 · 说得出处吗**：逻辑不变。`runWake` 落 `assistant_message(kind:"share")` 前校验 `evidence_seqs` 非空且全在允许集合（账本已有 + 本轮工具结果 + 自记 source）。不过 → 写 `decision(gate:"evidence", passed:false)`，不写消息。

- **消息**：`assistant_message.kind = "share"`（新 kind；M 按普通 AI 气泡显示、S 的 `lastReply` 照常更新；`LookbackFeed` / `WorkBillView` 的 kind 分支补 `share` 显示「随口说 · …」或同主动文案，P11.4 定）。

### 6.4 提示词口径（`WakeTurn` / 注入）

- **不写场景清单、不写「每天问候」、不写频率任务**；只给能力与边界：
  - 把所有「上下文里可能有值得做 / 说的事」交给泛化本身：提示词说明「你醒着时可以看看上下文——有没有一件用户没提、但你觉得该做或值得说的事；有就 `self_note` 记下（带出处），再决定现在说、查一查、还是约时间」；不列主题/不列题型/不列模板。
  - self_note `say` / `followup` 醒来 `【约束】`：`只读检查；有由头才说（用自记的出处）；像随口说一句，不写汇报、不列点、不编；不想说/没意思就 silent；觉得后面约得太频繁可用 wake_manage 取消。`
  - self_note `look` 醒来 `【约束】`：`只读检查（read / web_search / web_fetch）；真查到值得说的才说，带链接或出处；查不到就 silent 或再约；不写工作区。`
  - 稳定层「工具约定」补 `self_note` / `wake_manage` 一句 + `wake_schedule` 的 `self_note_id` 说明；**不把问候、查资料等写成固定场景指令**。

### 6.5 防打扰（v1 只做硬规则，反馈学习留二期）

- 全部主动消息仍过：静默 23:30–08:00 不开口、`userBusy` 不开口、刚聊过 1h（自定唤醒豁免）；
- `share` 独立额度（§8.2），超了 defer 到次日 08:00；
- 未排期自记心跳每格只挑一次、同一自记说出即关闭；7 天内同 `source_seqs` 的新自记在心跳候选里去重（防同一个事反复说）；
- `Day 0` 不做「用户没回就降频」的自动学习（Q2 定完额度后观察一周再议，P11 二期）。

## 7. 设置里的「自唤醒」时间表

### 7.1 位置与内容

- 位置：设置 → **记忆与成长** 页签，在「关系初始与自我设定」与「回顾与数据」之间新增一块「自唤醒」（`SettingsLayerView` 的 `.narrative` 分支，新增 `selfWakeBlock` + 分隔线）。
- 数据源：`AppModel.armedWakes`（`projector.armedWakes()`，按 `due_at` 升序；在 `refreshFromProjection` / wake tick 后刷新）。
- 块结构：
  ```
  自唤醒                      今日已受理 3 / 5
  11:00  自记 · 想问他中午吃啥            [取消]
  12:00  自记 · 想说昨天那个事            [取消]
  ```
  - 每行：时间（今天 `HH:mm`；跨日 `明天 HH:mm`）· 归属（`自记` / `承诺`）· `because`（截 18 字，hover `.help` 全文，含 `check` 与自记 text）· 右侧「取消」钮（样式同其它行内 ghost 小钮）。
  - 空态：`还没有约下的自唤醒`（单行，不写解释性长文）。
  - 计数：今日已受理 = 当日已受理的 `wake(schedule)` 次数（含已触发 / 已取消；与 `UsageMeter self_wake` 同口径），`/ 5` 为常量上限。
  - 非 `armed` 的不列（fired / done / expired / cancelled 不进设置）。
- 取消：点「取消」→ `AppModel.cancelArmedWake(id:)` → `LookbackActions` 风格写 `wake(cancel)`（`source: .user`, `reason: "user_cancelled"`）→ `projector.apply` → 刷新 `armedWakes`；行消失。不做二次确认（不是外部动作；账本可审计；可再约）。Q3：是否同时提供「今天别再自醒」总开关（建议先不做，看使用情况）。
- 说明文字：不写长解释，最多一行 `这是她自己定的醒来时间；取消不影响她别的自记。`（符合界面准则：不重复按钮名）。

> 2026-12-29 追加（P11.4b）：叙事层新增同级「自记」页签（`NarrativeTab.selfNotes`）也展示同一份自唤醒时间表（同一 `armedWakes` / `selfWakeUsedToday` / 取消入口）；设置 → 记忆与成长的原块按需求 #2 保留。原「习惯」页签并入「用户模型」页第 4 段（`UserModelSegment.procedures`），页签固定为 今天 / 承诺 / 用户模型 / 自记。

### 7.2 App 侧接线

- `AppModel`：`@Published private(set) var armedWakes: [ProjectedWake] = []`；`refreshFromProjection` 里重读 `projector.armedWakes()`；`WakeLoop` tick 回调刷新；取消后立即刷新。
- 设置页取消后不需要重启；M 气泡不弹（静默更新）。
- `LookbackActions`（或 AppModel 直接走类似 `cancelArmedWakes` 的既有 private 方法）：**已有** `cancelArmedWakes(prospectID:reason:turn:)`（`LookbackActions.swift:275-292`）——P11 增一个按 `wakeID` / `selfNoteID` 的公开取消入口，复用同一 `wake(cancel)` 写账与投影逻辑。

## 8. 门禁、预算与口径

### 8.1 三道门对照

| 门 | 变化 | 细节 |
|---|---|---|
| 门 1 有事吗 | 自记归属放宽 | 由头 = 自记 `source_seqs`（账上存在）；`merelyWantsToTalk` 只对无自记路径生效（见 §6.3 代码） |
| 门 2 能说吗 | 增 `share` 额度分支；`brief/weekly/work` 不计入事务额度 | 见 §8.2；静默 / `userBusy` / 冷却顺序不变 |
| 门 3 说得出处吗 | 不变 | `share` 同样必须带非空 evidence（自记 source / 本轮工具结果） |

### 8.2 预算表（2026-12-29：share 独立额度已拍；onboarding 文案 P11.5 收尾）

| 通道 | 消息 kind | 产生来源 | 上限 | 说明 |
|---|---|---|---|---|
| 事务开口 | `proactive` | 到期前瞻 / 连接器事件 / 心跳正事 / 承诺的自唤醒 | onboarding 档位：安静 1 / 适度 3 / 积极 5 | 不变；**P11 起 `brief/weekly/work` 不再从这里扣**（现 `budgetSnapshot` 一并计数，需改） |
| 随口说 | `share` | 自记（say / followup / look）驱动的自唤醒 / 心跳捞自记 | 安静 2 / 适度 4 / 积极 8（2026-12-29 由 1/2/4 放宽） | 独立计数；`budgetSnapshot` 增 `shareUsed / shareLimit`；`WakeGate.canSpeak` 分支 |
| 清晨简报 | `brief` | 节律 `day_rhythm·morning` | 1 / 天（不变） | 不再占事务开口额度；无「有事」仍可沉默（不变） |
| 周记 | `weekly` | 节律周记（周一补投等不变） | 1 / 周（不变） | 不再占事务额度 |
| 工作台通知 | `work` | worker 事件 | 事件驱动（不变） | 不再占事务额度 |
| 静默 / 冷却 / 忙 | — | — | 静默 23:30–08:00；1h 冷却；`userBusy` | 不变；自定唤醒仍豁免冷却 |

> `OnboardingProactive` 的文案（`Onboarding.swift:25-31`「每天最多 3 次（默认）」）待 Q2 一起改口径：建议改为 `事务提醒 N 次 + 随口说 M 次`，或直接按总数表述；避免「每天 3 次」与实际机会不一致。

## 9. 上下文、回合与交互

### 9.1 醒来回合（`AgentRuntime.runWake`）

- 工具白名单：`wakeSpecs` = 常驻（含新 `self_note` / `wake_manage`）+ 只读 `work_status` / `work_diff`；`ToolRunning.rejectWakeTool` 放行「只读 + `wake_schedule` + `self_note(add/close/list)` + `wake_manage(list/cancel)`」；其它写 / external / irreversible 仍拒。
- 结果出口：`speak` → 若 `injection.ownerKind == .selfNote` 或本回合由 self-note 驱动，写 `assistant_message(kind:"share")`（仍过门 3）；`quiet` / 无消息 → `wake(result)`；`WakeRunOutcome` 增 `selfNoteID: String?`（本回合依据的自记）。
- 上下文：`current` 块含 `WakeInjection`（含已约清单 + 自记内容，§5.4）与「你留着的自记」摘要（§4.5）。
- 用户回合：可 `self_note` 三个动作 + `wake_schedule(self_note_id)` + `wake_manage`（用户回合取消任意 armed）。提案里 `self_note` 是常驻可调（不需要 P6 修订白名单 / 能力档开关）；`WakeGate`、`ContextAssembler` 的稳定层补工具约定行。
- 夜间整理：允许用内部 writer 写 `self_note(close, expired)` 清理过期自记（幂等）；是否允许夜间自动 `self_note add`？**不做**——泛化发生在她醒着的模型回合，不是夜间批处理；避免「夜间自动生成一堆念头」。

### 9.2 交互与刷新

- `assistant_message(kind:"share")` → 走现有投影刷新（`AppModel.refreshFromProjection` / `pumpAfterWake`）：M 显示为普通 AI 气泡（同上时间同行版式），S `lastReply` 更新。
- `Wakes` / `self_notes` 变化 → 刷新 `armedWakes`（设置页若打开即更新；`onChange` / 通知同现有投影刷新路径）。
- `LookbackFeed` / `ToolFeed`：`self_note` 新事件（「留了张自记 · …」「收起了自记 · …」）、`wake` 文案对 self-note owner 用「自唤醒」，`assistant_message` 的 `share` 显示（「随口说 · …」或同 proactive 文案，P11.4 定稿；不新增事件类型）。

## 10. 事件、payload、投影与迁移（Q1=A 时）

- **新事件类型**：`EventType.selfNote`（第 16 类；`EventSource` 不加值，沿用 `.assistant` / `.nightly`）。`SelfNotePayload`（`NarrativePayloads.swift` 或新 `SelfNotePayloads.swift`）：`op(add|close) / id / kind / text / source_seqs / expire_at / reason`；宽松解码（旧行无影响）。
- **schema v5**（`Schema.currentVersion = 5`）：
  - 新表 `self_notes`（DDL 见 §4.3）+ 索引 `idx_self_notes_open`；
  - `wakes` 加两列：`ALTER TABLE wakes ADD COLUMN owner_kind TEXT NOT NULL DEFAULT 'prospect'; ALTER TABLE wakes ADD COLUMN self_note_id TEXT;` + `CREATE INDEX idx_wakes_owner ON wakes(owner_kind, self_note_id);`（旧行自动 `prospect`，旧数据行为不变；不重建表，`prospective_id` 对 self_note 行写空串）。
  - 迁移 v4→v5：幂等建表/加列；删库重建逐表相等（`GoldenTests` / `ProjectionTests` 更新）；旧 v4 库原地升级后与重放相等。
- **`WakePayload`**：增 `selfNoteID`（json `self_note_id`）与 `ownerKind`（json `owner_kind`；旧行缺省 `prospect`）；`WakePayload` 宽松解码，旧行字节不变。
- **`ProjectedWake`**：增 `ownerKind: String`（默认 `"prospect"`）、`selfNoteID: String?`；`projector.armedWakes()` 字段补充；`ProjectedSelfNote` 读模型（id/kind/text/sourceSeqs/status/closeReason/expireAt/createdSeq/updatedSeq）。
- **`Projector`**：折 `self_note`（add 插入 / close 更新）；折 `wake(schedule)` 按 payload `owner_kind/self_note_id` 落库；折 `wake(cancel)` 状态置 cancelled（已有）；`wakes()` 读取把 `owner_kind` 带出。
- **`Projector.apply` / rebuild**：新事件类型 enum 的穷举 switch（编译期会发现所有点）；`Schema.baseTables` 加 `self_notes`（13 张表）。
- **`LookbackFeed` / `ToolFeed`**：`self_note` 事件与 `share` kind 文案分支；`WakePayload` 的 `prospective_id` 空串对旧读模型容错（按 owner 分派）。
- **P0 文档**：15 类事件 → 16 类（`self_note`）；七路唤醒表 `self_scheduled` 行 owner 扩为「用户前瞻或自记」；`WakeLimits` 常量表更新（新增 self_note 常量、share 档位）；「动态预算」口径更新。

## 11. 分步与状态

| 步 | 内容 | 状态 |
|---|---|---|
| P11.1 | 自记对象（Q1=A）：`self_note` 事件 / `SelfNotePayload` / schema v5 `self_notes` 表 / `Projector` / `self_note` 工具（add/close/list）/ `ContextAssembler` open 自记注入 / `SelfNoteTests` + `ProjectionTests` 扩展 | ✅ 2026-12-29（`Narrative/SelfNotePayloads.swift`、`Tools/SelfNoteTools.swift`、`ToolRegistry` 常驻 17 / 目录 32、`Schema` v5 含 `self_notes` + `wakes.owner_kind/self_note_id` 两列、`Projector` `ProjectedSelfNote` / `selfNotes()` / `openSelfNotes(now:)`、`ContextAssembler` 每轮层末尾【你留着的自记】≤5、`AgentRuntime` 三处 build 传 open 自记 + 醒来回合放行 `self_note`；`SelfNoteTests` 15 例 + 既有断言同步，全量 1175 例 0 失败，`GATE GREEN`；注：schema v5 一次带齐 `wakes` owner 两列，P11.2 直接使用） |
| P11.2 | 自唤醒 owner 扩展：`wakes.owner_kind/self_note_id`；`wake_schedule(self_note_id)`；同自记 ≤3 armed + 间隔 + 退避口径；`wake_manage`（list/cancel）；醒来回合放行 `self_note`/`wake_manage`；`WakeInjection` 已约清单；`WakeScheduler` self-note owner 全链路（触发/收尾/自动取消）；`WakeToolTests` / `WakeSchedulerTests` 新增（含 10–11–12 场景） | ✅ 2026-12-29（`WakeTypes.WakeOwnerKind`；`WakeTurn` `UpcomingWake` + 自记身份/内容/约束/【接下来已约的自唤醒】；`WakeScheduler` `handleSelfNoteScheduled` / `finishSelfNoteScheduled` / `cancelRemainingSelfNoteWakes` + `manageWakes`（list / cancel：wake_id / self_note_id / all）+ `scheduleWake` 自记链（同自记 armed ≤3、间隔 ≥30min、同 due 替换、退避只对 fire 过的链生效、醒来回合只沿用本次前瞻）；`ToolRegistry` 新增常驻 `wake_manage`（目录 33 / 常驻 18 / 可调 17）、`wake_schedule` 加 `self_note_id`；`ToolExecutor` + `AgentRuntime` 醒来回合放行 `wake_manage` 且只许取消自记；`WakeRunOutcome.selfNoteID`；`WakeToolTests` +4、`WakeSchedulerTests` +3、`ContextAssemblerTests` +1 + 计数断言同步，全量 1185 例 0 失败，`GATE GREEN`） |
| P11.3 | 随口说：`WakeGate.matter` ownerKind；`canSpeak(isShare:)` + `share` 预算；`assistant_message(kind:"share")`；心跳候选加未排期 `say/followup` 自记；`budgetSnapshot` 拆 `brief/weekly/work`；`WakeTurn` 注入口径；`ShareGateTests` / `WakeGateTests` / `WakeSchedulerTests` | ✅ 2026-12-29（`WakeLimits.shareDailyLimit(forProactiveLimit:)`（安静 1 / 适度 2 / 积极 4 / 暂停 0）+ `WakeBudgetSnapshot.shareUsed/shareLimit/shareRemaining`；`WakeGate.matter(ownerKind:)` 自记只要求出处非空且在账、`canSpeak(isShare:)` 独立 share 分支（静默 / userBusy / 最近聊天 / 暂停档次序不变）；`AgentRuntime.finishWake` 自记归属写 `assistant_message(kind:"share")`；`handleSelfNoteScheduled` 补门 1 + 门 2 走 share；`finishSelfNoteScheduled` / 心跳自记开口记 `share` 不记 `proactive_speak`；`budgetSnapshot` 拆口径（proactive 只算 `proactive`，brief 只算 `brief`，share 只算 `share`，`weekly` / `work` 不再挤占事务额度）；心跳候选加入未排期 `say/followup` 自记（无 armed、创建 ≥10min、7 天内同 source_seqs 已 spoken 去重、look 不捞）且判定挑中即按 self-note 归属走 share 并说出关闭 + 取消剩余 armed；`WakeTurn` 自记约束按 §6.4 口径改；`EvalRunner` 支持 owner_kind / is_share / share 预算字段；新增 `ShareGateTests` 6 例 + `WakeGateTests` +1 + `WakeSchedulerTests` +4，`WorkWakeTests` 改新口径，全量 1196 例（2 skip）0 失败，`GATE GREEN`） |
| P11.4 | 设置 → 记忆与成长「自唤醒」块（列表 / 计数 / 取消）；`AppModel.armedWakes` + 取消入口；`LookbackActions` 按 wakeID/selfNoteID 取消；`LookbackFeed` 文案；App 手测 | ✅ 2026-12-29（`LookbackActions.cancelArmedWake(id:)` / `cancelArmedWakes(selfNoteID:)`（写 `wake(cancel, reason: "user_cancelled")`、`source: .user`、带 ownerKind/selfNoteID；不关闭自记；不存在 → `wakeNotFound` / `selfNoteNotFound` 零写入；已非 armed / 无 armed → 幂等零写入）；`LookbackFeed` `share` → 「随口说 · …」、self-note owner 的 `wake` 文案统一用「自唤醒」（prospect 仍「自定唤醒」）；`AppModel.armedWakes` + `selfWakeUsedToday`（当日 `wake(schedule)` 事件数，与 UsageMeter `self_wake` 同口径）+ `cancelArmedWake(id:)` + `selfNoteText(id:)`，`refreshFromProjection` 每次刷新重读 armed；`hydrateUsageMeter` 同步 P11.3 口径（brief / share 独立计数、weekly / work 不再计 `proactive_speak`）；`SettingsLayerView` `.narrative` 在「关系初始与自我设定」与「回顾与数据」间新增 `selfWakeBlock`（标题「自唤醒」+「今日已受理 X / 5」、按 due_at 升序行：今日 `HH:mm` / 明日 `明天 HH:mm` · 自记|承诺 · because 截 18 字（hover 全文含 check 与自记 text）·「取消」ghost 钮不二次确认、空态「还没有约下的自唤醒」、非 armed 不列、说明一行）；`LookbackActionsTests` +3、`LookbackFeedTests` +2，全量 1199 例 0 失败，`GATE GREEN`；App 手测待 boss 重启后看设置页） |
| P11.4b | 叙事层调整（2026-12-29 追加）：习惯页签并入用户模型第 4 段；新增同级「自记」页签（留着的 / 自唤醒 / 最近收起） | ✅ 2026-12-29（`NarrativeTab`：`procedures` → `selfNotes`（标题「自记」），`fromDebugRaw` `procedures` → `userModel`；`UserModelSegment` 加 `.procedures`「习惯」（不受 `friendDrawer` 影响，随 `aboutYou/episodes` 常显）；`NarrativeLayerView` 习惯内容改为 `proceduresContent` 嵌入用户模型页；新增 `selfNotesSection`：**留着的**（open 自记：kind 标签 / 正文 / 记下时间 / 过期时间 / 来源 seq）+ **自唤醒**（今日已受理 X / 5 · 行为时间 · 自记|承诺 · 理由截 18 字 hover 全文含 check 与自记 text · 取消钮，复用 `model.armedWakes` / `cancelArmedWake(id:)`）+ **最近收起**（终态：已说出 / 自己收起 / 已过期，最多 10 条，按 updated_seq 倒序）；新 `SelfNotesBoard`（`MangoZCore/Narrative/SelfNotesBoard.swift`）+ `AppModel.selfNotesBoard` 在 `refreshNarrative` 重读；设置「自唤醒」块保留；`SelfNotesBoardTests` +4（分组/标签/排序/上限/空），全量 1203 例 0 失败，`GATE GREEN`；README 叙事层段同步；P10 页签表为历史基线，以本行为准） |
| P11.4c | 限额放宽（2026-12-29 拍板）：自记新建 / open、自唤醒日上限、随口说 share 档位 | ✅ 2026-12-29（`WakeLimits`：`selfWakeDailyLimit` 5→10（第 11 次起审批卡，`WakeScheduler.approvalPreview` 标题 / note 改为按常量生成）；`shareDailyLimit(forProactiveLimit:)` 安静 1→2 / 适度 2→4 / 积极 4→8（暂停 0 不变）；`selfNoteDailyCreateLimit` 4→12、`selfNoteMaxOpen` 10→20；同自记 armed ≤3、间隔 ≥30min、自醒链 ≤3 不变；`ToolRegistry` summary / conventions、「自记」约定、`UsageMeter` / `WakeScheduler` / `ToolExecutor` 注释同步；测试改按常量断言（`WakeTableTests`、`UsageMeterTests`、`WakeToolTests`、`WakeSchedulerTests`（更新 / 审批卡动态标题、share 4 条 + 第 5 条 defer、`今日已受理 3 / 10`）、`ShareGateTests` 2/4/8、`SelfNoteTests`））；全量 1205 例（2 skip）0 失败、`GATE GREEN`、warnings=0 |
| P11.4d | 额度告知（2026-12-29 追加）：随口说口径进约定行；醒来 / 心跳注入实时今日额度 | ✅ 2026-12-29（`ToolRegistry.conventions` 增「随口说（share）」行：独立日额度按主动档位安静 2 / 适度 4 / 积极 8、暂停 0，不占事务开口，动态用量看【今日额度】；`WakeTurn.WakeInjection` 增 `shareUsedToday / shareLimitToday / selfNoteCreatedToday / selfNoteDailyLimit`，`rendered` 在门禁后固定输出 `【今日额度】自唤醒 X / 10 · 随口说 X / Y · 自记新记 X / 12`（没有已约自唤醒也输出）；`upcomingBlock` 头部去计数改为「（用 wake_manage 可改/可取消）」；`WakeScheduler.todayQuota(now:)` 统一从当天 `assistant_message(kind:"share")` 计数 + `WakeLimits.shareDailyLimit`（按主动档位）+ `SelfNoteTools.createdTodayCount`（改 internal）供 8 处 `WakeInjection` 构造点；`ContextAssemblerTests` / `WakeSchedulerTests` / `WakeToolTests` 断言更新（含 `随口说 1 / 4`、`自记新记 1 / 12` 实测）；全量 1205 例（2 skip）0 失败、`GATE GREEN`、warnings=0） |
| P11.4e | 自记自唤醒最小间隔放宽（2026-12-29 追加）：同一自记多条 armed 最小间隔 30min → 5min | ✅ 2026-12-29（`WakeLimits.selfNoteArmedMinGap` 30×60→5×60；错误串与 `wake_schedule` schema / 约定行同步为「间隔 ≥5 分钟」；`WakeTableTests` 增常量断言、`WakeToolTests` 改 15:00→15:04 拒 / 15:05 通过；其余（同自记同时 ≤3、自醒链 ≤3、退避、10/天）不变；全量 1205 例（2 skip）0 失败、`GATE GREEN`） |
| P11.4f | 自记静默（2026-12-29 追加）：自记是她的私人记录、用户层面静默，写进提示词 | ✅ 2026-12-29（`ToolRegistry` self_note summary / 约定行加「自记在用户层面是静默的：记下、收起、看都不用告诉用户，也别在回复里提自记或 sn_ 编号；要说直接说内容」；`ContextAssembler.selfNotesHeader` 加「你自己的记录，不用向用户提起」；`WakeTurn` 自记醒来 constraint（say/followup 与 look）加「自记是你自己的，不用向用户提起」；`ContextAssemblerTests` / `SelfNoteTests` 断言同步；全量 1205 例（2 skip）0 失败、`GATE GREEN`） |
| P11.4g | 用户模型「习惯」段加用户操作（2026-12-29 后补）：修改（名称 / 何时用 / 步骤）/ 移除 | ✅ 2026-12-29（`NarrativeLayerView.procedureCard` 底部「修改」内联编辑 +「移除」二次确认；`AppModel.updateProcedure`；`LookbackActions.editProcedure` 写 `growth(apply, tool: procedural_edit, source: user)`，`Projector.applyGrowthEffect` 新增 `procedural_edit` 分支（只改 active 行 + 重建 FTS），`RevisionBoard` 标签 / 摘要；移除复用 `deleteMemory` → `forget(delete)`；不新增事件类型 / schema；`LookbackActionsTests` +3） |
| P11.5 | 文案与口径收尾：`OnboardingProactive` 说明文案、工具约定行、P0 / P4 / README / CHANGELOG（发版另定）；实机手测清单 | ⏳ 未开工 |

> 2026-12-29 后补 P11.4g「用户模型 → 习惯」用户操作（boss 需求：给习惯加用户能操作的选项，比如移除或修改某个习惯）：
> - 界面（`mangoz/NarrativeLayerView.swift` `procedureCard`）：卡片底部「修改」/「移除」；修改 = 内联编辑（习惯名 / 什么时候用 / 步骤一行一步）→ 保存 / 取消；名称空禁保存；移除走 `ZConfirmDialog` 二次确认（「移除后她不再按这套步骤做事；原文仍在账本」）。切段 / 切页签收起编辑态。
> - Core（`LookbackActions.editProcedure(id:name:whenToUse:steps:)`）：校验 active 习惯存在（否则 `.procedureNotFound`）、名称非空（否则 `.emptyProcedureName`）→ 写 `growth(apply, tool: procedural_edit, source: user)`；`Projector.applyGrowthEffect` 新增 `procedural_edit` 分支 UPDATE active 行（name / when_to_use / steps / updated_seq）并重建该 ref 的 FTS；不新增事件类型 / schema，不写 `growth_proposals`（不进待审修订）。移除复用 `deleteMemory` → `forget(delete)`（`memoryTargetExists` 原本就覆盖 procedures）。
> - 文案：`RevisionBoard.label/summary` 增 `procedural_edit` → 「习惯」/「改了一个习惯：name」；`AppModel.updateProcedure` 接 `performLookback`。
> - 测试：`LookbackActionsTests` +3（改后字段 / 排序 / FTS 替换 / 不重复；缺习惯与空名零写入；删后看板空 + FTS 删 + 不能改）。


**工期粗估**：P11.1 2–3 人日；P11.2 3–4；P11.3 2–3；P11.4 1–2；P11.5 1；合计约 **9–13 人日**（不含反馈学习二期）。测试先红后绿，每步 `./scripts/gate.sh` → `GATE GREEN`。

## 12. 待拍板（Q）

| # | 问题 | 选项 / 建议 |
|---|---|---|
| **Q1** | 自记的形态 | **A（推荐）** 独立 `self_note` 事件 + `self_notes` 表（schema v5，16 类事件）；**B** 复用 `prospects` 加 `kind=self`（无 schema 变更但所有承诺/清晨/统计处补过滤）；**C** 塞进 wakes / system config（不推荐，能力残缺）。**建议 A**——念头和承诺语义不同，混用迟早漏过滤。 |
| **Q2** | 预算口径与 `share` 额度 | 建议：`brief/weekly/work` 从 `proactive` 计数中拆出（各按原限）；`share` 独立额度按档位 安静 2 / 适度 4 / 积极 8（2026-12-29 放宽）；同步改 onboarding 文案「每天最多 3 次」待 P11.5。备选：先不动 `brief` 计数，只加 `share`（更保守但简报仍挤占事务额度）。 |
| **Q3** | 设置里用户能取消吗 | 建议：用户可逐行「取消」（写 `wake(cancel), source:user, reason:user_cancelled`），不做「今天别再自醒」总开关（先看使用）。只读展示+她自取消也是一档。 |
| **Q4** | 限额与 TTL 初值 | ✅ 2026-12-29 拍板：自记新建 ≤12/天、open ≤20；TTL `say` 24h / `followup` 72h / `look` 72h；同自记 armed ≤3、间隔 ≥5min（2026-12-29 由 30min 放宽）、自醒链 ≤3；自唤醒 10/天共享（第 11 次出审批卡）；share 安静 2 / 适度 4 / 积极 8（暂停 0）。 |
| **Q5** | 醒来回合是否允许新建自记 / 取消自唤醒 | 建议允许（否则「10 点醒来取消 11/12」「查资料时记一条回头再聊」都做不了）；仅限内部对象（self_note / wake），不碰工作区、不碰用户承诺的取消。 |

## 13. 风险与边界

| 风险 | 处置 |
|---|---|
| 自记变成第二待办 / 纸条堆积 | 不进承诺板、不进清晨到期；TTL + open 上限 + 每日新建上限；夜间清理过期 |
| 「随口说」回到打扰 | 独立 `share` 额度（不是无限）；静默 / userBusy / 自定唤醒冷却规则不变；用户可见时间表并可取消；`share` 不占事务额度也不挤掉提醒 |
| 自记被当成用户承诺 | 文案区分「自记」与「承诺」；`CommitmentBoard` / `morningItems` / `heartbeatCandidates` 明确过滤 owner；设置行标「自记 / 承诺」 |
| 模型编来源 | 创建自记时校验 `source_seqs` 全部在账本；门 3 再校验 evidence；不在账 → 拒 |
| 过度起念刷 token（尤其 `look`） | 自唤醒 10/天共享、自醒链 ≤3；`look` 必须显式排期（不自动心跳捞）；P10.1 预算降级对后台/心跳判定继续生效；醒来回合 200 步 / 10 分钟墙钟不变 |
| schema v5 + 第 16 类事件牵动面大 | Q1 先拍；金测 / 迁移 / 删库重建一起改；按 §11 分步先红后绿 |
| 用户觉得「自唤醒」字样机械 | 设置块标题可改为「她的闹钟」/「自唤醒」（文案层面，P11.4 定）；名单与理由仍是「她自己约的」不是定时器任务 |
| 醒来取消错用户的承诺 | 醒来回合取消只限 self-note-owned；prospect-owned 只能在用户回合（用户明确要求）取消，且都写 `wake(cancel)` 留痕 |

## 14. 测试与手测清单

**单测（新 / 扩展）**

- `SelfNoteTests`：`self_note add` 校验（缺 kind / text 过长 / source_seqs 空 / 不在账本 → `tool_invalid_args`）；`close`；`list`；限额；TTL 过滤；`Projector` 折 `self_note`；旧金测不变（无自记时上下文逐字节不变）。
- `WakeGateTests`：`matter(ownerKind:.selfNote)` 有/无由头、非账 seq；prospect 逻辑逐例不变；`canSpeak(isShare:)` 超限 / 静默 / userBusy。
- `WakeToolTests`：`wake_schedule(self_note_id)` 合法 / 不存在 / 已关闭 / 过期；同自记 ≤3 armed、最小间隔、同 due 替换；退避只对 fire 后再约；日上限超限（第 11 次）审批；`wake_manage` list/cancel（单条 / 按 self_note / all）与回执；醒来回合不允许取消 prospect-owned。
- `WakeSchedulerTests`：self_note self_scheduled fire → share / silent / evidenceRejected / quiet；**10–11–12 场景**（10 点注入含 11/12 → cancel → 11/12 无 fire 无消息）；self_note closed at fire → wake(cancel)；说出后自动关自记 + 取消剩余 armed；心跳捞未排期 `say/followup`（<10min 不捞、look 不捞、说出即关）；`budgetSnapshot` 拆口径（brief/weekly/work 不再计 proactive）；`share` 超限 defer；`WakeInjection.rendered` 已约清单。
- `ContextAssemblerTests`：open 自记摘要（0 条不变 / 最多 5 条）；wake 注入段落。
- `ProjectionTests` / `SchemaTests` / `GoldenTests`：v4→v5 迁移（加列默认 prospect）、重建相等、旧行 byte 不变；`LookbackFeed` self_note 文案。
- `ToolRegistryTests`：工具数（目录 24 → 26；常驻可调 15 → 17；按需 8 不变）、`userTurnSpecs` / `wakeSpecs` 数量、wake 回合放行白名单。
- App：`xcodebuild` warnings=0。

**手测（真机）**

1. 设置 → 记忆与成长：给一条自记排 10 / 11 / 12 三个唤醒（DEBUG 时钟偏移或真实等），设置块按 11→12 排序、显示「今日已受理 3 / 10」；点取消某行 → 行消失、账本出现 `wake(cancel, reason:user_cancelled)`；重启后仍在/已消失一致。
2. 10:00 醒来：M 气泡 / 工作账单里能看到 share 消息带出处；若在醒来回合调 `wake_manage cancel`，11 / 12 点无消息；「觉得太频繁」确实能停。
3. 自然感抽检：一天内 0 条「机械问候」也合法；她留自记后可能在下一次心跳自己提起（不是固定 8 点必弹）；随口说 1 句读起来像人话、不是汇报。
4. 静默 23:30–08:00 无 share；用户正在打字/回合中不打断；刚聊完 1h 内自定唤醒豁免仍生效。
5. 设置页「取消」后不弹任何二次确认；空态文案；不出现长解释段落。

---

- **2026-12-31 补（承诺醒来续约修复）**：承诺 `self_scheduled` 醒来时 `WakeInjection.prospectiveID` 写进注入头（`【你为什么醒】self_scheduled · 承诺 p_… · 账本 seq …`），`【约束】` 直接带 `prospective_id=p_…`（不再只写「同一 prospective_id」让模型猜）；醒来回合 `wake_schedule` 省略归属（无 `prospective_id` / `title` / `self_note_id`）默认沿用本次承诺，闸门仍拒绝 `title` 新建与换绑别的 `prospective_id`。
