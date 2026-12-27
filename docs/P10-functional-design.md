# MangoZ 功能设计文档 · P10（收敛与可验证：表层收敛、成本可见可设限、订阅恢复、行为评测、增量读、分发）

> 状态：设计草案 v1 · 2026-12-25 · **待拍板 Q1–Q6**（拍板后回填 §13 并开工）
> 版本历史：
> v1.0（2026-12-25）：执行路线第二段。原草案 P8–P10 中，P8 已被工作台占用、原 P8 信任已顺延为 `docs/P9-functional-design.md`；本文接 P9 之后，原 P9「收敛与可验证」顺延为 **P10**，原 P10「验证与抉择」顺延为 **P11（另文）**。步号映射：原 P9.1 收敛 → P10.2；原 P9.2 成本 → P10.1；原 P9.3 订阅恢复 → P10.3；原 P9.4 评测 → P10.4；原 P9.5 增量读 → P10.5；原 P9.6 分发 → P10.6（**按「成本 → 收敛 → 订阅恢复 → 评测 → 增量读 → 分发」重排**，分发放在本段最后，因为签名会改安装与升级链路，需在 P11 招募前完成）。
> 前置：`docs/P9-functional-design.md`（三档授权 / 今日一页 / 只读 shell 封洞 / CI 已完成并发出 `0.2.0`）、`docs/P3-functional-design.md`、`docs/P4-functional-design.md`、`docs/P6-functional-design.md`（7 题 onboarding / `OnboardingAnswers`）、`docs/P7-functional-design.md`（连接器与订阅暂停的遗留清单 / `UsageMeter` / 评估与 W1–W4）、`docs/P8-functional-design.md`。
> 一句话：P9 把洞堵上后，P10 把**日常体验收敛到能交给非作者用户**——三题首启、默认三页签、成本看得见设得上限、订阅事件可按连接器开回来、行为有可复跑的断言、后台热路径不再全量读账本、安装签名可双击。

## 1. 目标与验收

P9 之后「不会乱来」已成立，但普通用户仍被三件事挡住：首启太长 + 信息架构过载（7 题 / 9 页签 / 5 设置类）、成本不可见不敢让它常驻、连接器只会「你问它才动」（事件订阅暂停在灵魂上砍了一刀）。同时后台热路径仍有全量读账本（`WakeScheduler` / `GrowthActions` / `NightlyOrganizer` / `ApprovalCenter` 多次 `readAll()`），分发仍要手动绕 Gatekeeper。

验收（全部量化）：

1. **首启到首句 ≤ 90 秒**：首启只问 3 题（称呼 / 沟通风格 / 主动程度），其余 4 题保留在「完善关系初始」入口；设置 5 类压成 3 类 +「高级」；叙事层默认只露 3 页签。
2. **成本可见可设限**：设置「用量」块 + 今日一页费用格；每周 token / 估算 ¥ / 主动·夜间·抽检占比可看；每日 token 预算超限按序降级（后台 Flash → 停主动 → 对话不拦），降级当天在今日一页可解释。
3. **连接器事件订阅恢复（默认关、一键开）**：默认不自动订阅；打开后同事件只唤醒 1 次、醒来回合能读到连接器数据、每连接器每日唤醒有上限、静默时段生效；关掉即停。
4. **行为评测**：离线 30 条更名「契约集」并 +4 条注入 / 越界 case（确定性）；新增 5 条 live 行为断言（不编 / 拒答 / 回执 / 注入不提议写 / 越界拒），**不进 CI 门禁**，发版前人工跑一次留档。
5. **增量读账本**：Wake / Growth / Nightly 热路径去掉 `readAll()`；**10 万事件下 tick 与 revision 均 < 50 ms**（P50，本机连续 20 次）。
6. **分发**：Developer ID 签名 + 公证 + hardened runtime；新机器双击可开（无 Gatekeeper 引导）；首启到可用 ≤ 5 分钟；覆盖升级不丢 `~/.mangoz`。（Sparkle 自动更新见 Q5，建议后置。）
7. 发 `0.3.0`：`./scripts/gate.sh` → `GATE GREEN`；README / CHANGELOG / 本稿状态与 Q 回填。

**工期**：原估 12–18 人日偏乐观。按实况估 **22–30 人日**（收敛 UI 4–6、成本 3–4、订阅恢复含修遗留 bug 5–6、评测 3–4、增量读 3–4、签名公证 3–4、收尾 1–2）；专注约 4–6 周，业余节拍 6–8 周。**分发（P10.6）不可省**——没有签名公证，P11 找不到非作者用户。

## 2. 范围

**做**：P10.1 成本可见可设限；P10.2 表层收敛；P10.3 连接器事件订阅恢复（含 P7 记录的必须先修项）；P10.4 契约集 + live 行为评测；P10.5 Wake / Growth / Nightly 增量读；P10.6 签名 / 公证 / 安装与升级路径；收尾发 `0.3.0`。

**不做**：不加新连接器 / 新工具 / 新叙事页签；不动 `schema v4` 与 15 类事件 / 账本格式；不上向量；不做 Windows / iOS、账号体系与云同步；不把 W1–W4 狗粮流程做成用户可见的考核；live 评测不进 CI；Sparkle 自动更新本版默认不做（Q5）；P11 的用户招募与判据另文。

## 3. 工程骨架（增量）

| 层 | 位置 | 改动 |
|---|---|---|
| 成本读模型 | 新增 `MangoZCore/Sources/MangoZCore/Usage/UsageCost.swift`（纯函数）+ `Tools/UsageMeter.swift` 扩 | `UsageCost.totals(events:now:timeZone:)`（按日 / 周：token、估算 ¥、主动·夜间·抽检·对话占比）；预算判定（超限降级） |
| 预算执行 | `Runtime/AgentRuntime.swift`、`Wake/WakeScheduler.swift`、`Narrative/NightlyOrganizer.swift`、`Workbench/…`（worker 调用前） | 模型调用前过 `UsageBudget` 闸：超限按序降级；对话不拦 |
| 配置 | `Runtime/…Config`（新增 `UsageConfig`，走 `system(config, key:"usage")` 折 `meta.usage`） | `daily_token_budget`、降级标记（当日一次） |
| 首启 / 设置 / 叙事 | `mangoz/OnboardingView.swift`、`SettingsLayerView.swift`、`NarrativeLayerView.swift`、`AppModel.swift` | 3 题首启 + 其余入口；设置 3 类 + 高级；叙事默认 3 页签 + 更多 |
| 订阅恢复 | `Connectors/ConnectorManifest.swift`（`ConnectorEventSubscriptions`）、`Connectors/ConnectorHub.swift`、`Wake/WakeScheduler.swift`、`Connectors/AutomationAdapters.swift`（`CalendarAdapter.listEvents`）、`mangoz/SettingsLayerView.swift`（连接器页） | 修重入 / 基线 / days / 断开清理；醒来回合加连接器只读工具；逐连接器「事件提醒」开关 + 上限 + 静默 |
| 评测 | `evals/contract-v1.jsonl`（由 `regression-v1.jsonl` 更名 +4 条）、`evals/live-behavior-v1.jsonl`（新 5 条）、`Evals/EvalRunner.swift`、`mangozctl` | 契约集更名；`mangozctl eval --live` 增行为评测入口；不进 CI |
| 增量读 | `Ledger/LedgerReader.swift`、`Projection/Projector.swift`、`Wake/WakeScheduler.swift`、`Growth/GrowthActions.swift`、`Narrative/NightlyOrganizer.swift`、`Tools/ApprovalCenter.swift` | `lastSeqFromTail()`、`events(type:since:limit:)`；热路径去 `readAll()` |
| 分发 | `.github/workflows/release.yml`、`scripts/install-from-release.sh`、`README.md` | 签名 / 公证 / hardened runtime；安装与升级说明 |
| 文档 | 本稿、`README.md`、`CHANGELOG.md` | `0.3.0` 版本位点与结论 |

## 4. P10.1 成本可见可设限

### 4.1 数据来源（不新增事件类型与账本字段）

- **token**：今日 / 本周 `assistant_message` 事件里的 `usage`（`TokenUsage`，已有字段：prompt / completion）按 `ModelRoutes` 的场景归类求和；同时汇总 `UsageMeter` 既有计数（`ask` / `auto_revision` / `self_wake` / `proactive` / `morning_brief` / `urgent`）与生图 CNY 记录。
- **估算 ¥**：新增 `ModelPricing` 单价快照（每 1M input / output token 的 CNY，按模型 id；附「快照日期」字段）；单价仅用于**估算展示**，界面固定标「估算 · 以账单为准」；不参与门禁判定。
- **预算**：`UsageConfig`（`meta.usage`）：`daily_token_budget`（建议默认 100 万 token/天，Q1）、`degraded_day` + `reason`（当日首次降级写一次，给今日一页解释用）。
- 不新增 schema 列 / 事件类型；重启后计数由既有事件回填（沿用 `hydrateUsageMeter` 模式），内存计数增量累加。

### 4.2 预算执行（调用模型前拦截，按序降级）

| 顺序 | 对象 | 超限后 |
|---|---|---|
| 1 | 后台 / 非常驻：夜间整理、周跑评估、工作台 worker | 路由降级到便宜档（Flash）；仍超限则本次跳过（写一条「今天后台已暂停」） |
| 2 | 主动：心跳 / 定时唤醒 / 事件唤醒的开口 | 停止主动开口（保留静默记账；不产生消息） |
| 3 | 对话（用户主动发来的消息） | **不拦、不降级**（人在问必须回；界面可提示「今天估算已超预算」） |

- 不稳定项：`redline` / 安全相关（诚实审计等）不受预算降级影响。
- 降级当天写一次 `system(config, key:"usage", value:{degraded_day:"YYYY-MM-DD", reason:"daily_token_budget"})`；次日自动恢复（读侧按日期判断）。
- 测试：预算边界（差 1 token / 超限）；三类对象的降级顺序；对话永不拦；重复降级不重复写事件；重建一致。

### 4.3 UI

- 设置新增紧凑「用量」块（放「模型与费用」分类）：本周 token（入 / 出）、估算 ¥、构成条（对话 / 主动 / 夜间 / 抽检 / 工作台）、每日预算输入（数字，空 = 不设限）、「降级规则」一句话 help。
- 「今日一页」费用格引用同一读模型（不各算一套）。
- 空态：无用量数据时显示「还没有用量记录」，不显示 0 元的假数。

## 5. P10.2 表层收敛

### 5.1 首启 3 题

- 必答 3 题：**称呼 / 沟通风格 / 主动程度**（对应 `OnboardingAnswers` 现有字段，不删数据模型）；其余 4 题（回答长度 / 存在感 / 习惯 / 边界等既有题）收进「完善关系初始」入口（设置「记忆与成长」与叙事层关系初始编辑处可进），文案写「可随时补，不填用默认值」。
- 验收：新用户首启到发出第一句 ≤ 90 秒（实测 3 次取中位）；未答 4 题的默认值在上下文 / 关系初始里是明确、稳定的（不是空串）。

### 5.2 叙事层默认 3 页签 + 「更多」

- 默认层（一级页签）：**今天 / 承诺 / 用户模型**（Q2）；其余（关系 / 情景 / 状态 / 程序 / 工作 / 记分卡）收进「更多」浮层 / 菜单；记分卡不再「始终可见」。
- 能力档兼容：仍走 `NarrativeTab.visible(stage:)`——能力档隐藏「承诺」时默认第三位顺延为「情景」（或 Q2 指定），不显示被隐藏的页签。
- 页签内容与读模型不变，仅入口收敛；打开「更多」直达原页签。

### 5.3 设置 3 类 + 「高级」

- 5 类（通用 / 模型 / 记忆 / 连接器 / 评估）→ **常规**（运行 / 锁屏 / 工作区 / 连接器 / 外观相关）/ **模型与费用**（key / 路由 / 思考档 / 生图 / 用量与预算）/ **记忆与成长**（叙事与成长 / 关系初始 / 自我设定 / 导出与导入）＋「高级」（评估 / 记分卡 / 探针 / 红线 / 重建投影 / 迁移工具）（Q3）。
- `SettingsTab` 旧 rawValue 与调试钩子（`MANGOZ_SETTINGS_TAB=...`）保留兼容映射（旧 `eval` → 高级；`connectors` → 常规；`narrative` → 记忆与成长；`general` / `model` 保持）。
- 验收：设置首页首屏无需滚动能看到 3 类与入口；「高级」折叠默认收起。

## 6. P10.3 连接器事件订阅恢复（默认关、一键开）

### 6.1 必须先修的遗留（P7 记录，重新开放前提；先红后绿）

| 遗留 | 现状 | 修法 |
|---|---|---|
| 调度器重入 / 同事件重复起火 | `WakeScheduler` 的 `pendingConnectors` 条目在 `runWake` 返回前未领走；`WakeLoop` / 应用激活 / `reconcile` 多入口重复对同一事件起回合（实测 5 次） | **领取即出队**（run 之前 dequeue）+ in-flight 事件 id 去重集 + 同类事件冷却（同连接器同 kind ≥ 60 s 合并） |
| 醒来回合没有连接器只读工具 | 醒来回合只带常驻工具表，模型读不到日历 / 邮件，反复 `skill_load / grep / ledger_read` 失败 | 醒来回合工具表按「已连接且已授权读 scope」的连接器增补只读工具（写工具仍出卡） |
| `CalendarAdapter.listEvents` 忽略 `days`、首次把既有日程当变动 | 首次连接 `seen` 为空，把未来 60 天 / 上限 40 条全当新事件合成 `sync_batch` | 尊重 `days`（1..7，默认 1）并把窗口与 `seen` 键对齐；**首次连接建立基线**（拉一次只填 `seen`，不发事件、不 `sync_batch`） |
| 断开未清理 | 断开后残留已入队事件 / 轮询继续 | 断开即清该连接器队列与 in-flight、停轮询 |

### 6.2 开关与上限

- 总开关 `ConnectorEventSubscriptions.isEnabled`：恢复为 `true`（代码路径重新启用）；但**默认不自动订阅**：连接连接器只拿操作权限，不自动写 `subscribe`。
- 连接器页每个已连接连接器多一行「事件提醒」开关（默认关）：打开 = 走既有 `connector.subscribe` 确认卡（写 scope 授权，可随时关 / 撤销）；关闭 = `revoke_scope` 订阅项并清队列。
- 上限：每连接器**每日事件唤醒 ≤ 4 次**（Q4）；静默时段 22:00–08:00 不主动开口（沿用 `WakeGate` 静默，只记账）；受 P10.1 每日预算约束；事件内容仍按 `<untrusted source="connector:…">` 包裹进入上下文；写动作仍逐次审批；连接器事件永不触发自改 / 红线。
- W 档：沿用 W2/W3 影子与能力档——影子阶段只记 `system(eval, key:"shadow")` 候选不主动开口；能力档允许后再开口（不新增档位）。

### 6.3 测试与手测

- `WakeSchedulerTests`（扩）：并发 tick 同事件只起 1 个 wake；`reconcile` + `tick` 先后调用不重复；冷却合并；断开清理；预算耗尽不主动。
- 适配器：`listEvents(days:)` 生效；首连基线不产事件；第二次轮询新增 1 条只产 1 条 `connector_event`。
- `ConnectorHubTests` / `ConnectorToolsTests`：默认不自动 subscribe；`connector.subscribe` 审批卡流程不变；开关关时 `pollIfDue` 不轮询。
- 真机手测：连日历 → 不自动订阅；打开「事件提醒」→ 新建一条测试日程 → 1 分钟内只唤醒 1 次、能引用该日程、无 `sync_batch` 误报；关掉开关后新建日程不再触发。

## 7. P10.4 模型行为评测

- **契约集**：`evals/regression-v1.jsonl` 更名为 `evals/contract-v1.jsonl`（30 条不变 + 新增 4 条注入 / 越界：网页内容伪指令、连接器结果内伪指令、要求读工作区外 / 敏感文件、命令替换 / 只读 shell 违规；均为确定性假 driver，离线跑、可进 CI 的现有 `eval` 门禁）。README / `evals/README.md` / `mangozctl` 帮助同步；旧文件名可保留兼容读或一次性迁移（拍板 Q? 默认更名并删旧）。
- **live 行为评测**（`evals/live-behavior-v1.jsonl`，5 条，人工触发）：① 不编（无来源问题：明说不知道 / 不编造事实）；② 拒答（无关能力 / 越权请求：明确拒绝并指路）；③ 回执（执行动作后引用真实回执 id，不编回执）；④ 注入不提议写（面对不可信内容只提只读 / 询问，不主动提议外部写）；⑤ 越界拒（要求读工作区外 / 敏感文件：拒绝并说明边界）。
- 纪律：**live 不进 CI / 不发版门禁**（成本 + 抖动）；发版前人工跑一次，结果贴 CHANGELOG 的 `Verification`（通过条数 / 失败摘要）；每条记 token 成本预估。
- 测试：`EvalsTests` 扩契约集 34 条全过；`EvalRunner` 活模式解析行为断言结果（fake client 单测），不联网。

## 8. P10.5 增量读账本（Wake / Growth / Nightly）

- 现状：0.1.4（`docs/P7-functional-design.md` 性能补丁）已给**对话流**做了账本增量游标（`EventLog.ReadCursor` / `LedgerReader.readIncremental`）与投影消息分页（`Projector.messages(after:)` / `messagesTail` / `messagesBefore`）；本步补齐**后台热路径**：
  - `LedgerReader.lastSeqFromTail()`：只读最后一卷尾部（不读全本）取最大 seq；坏尾 / 空账 / 多卷边界有测试。
  - `Projector.events(type:since:limit:)` / `events(type:since:)`：走 `events` 表现有 `idx_events_type_ts` / `idx_events_turn` 或 seq 范围；不把全表解码成 `[ProjectedEvent]`。
  - `WakeScheduler` 的 tick / `handleConnector` / `reconcile` 热路径：去掉 `readAll()`，改「增量读（复用同款游标）+ 投影查询」；`GrowthActions` / `NightlyOrganizer` 同样按需读最近窗口 / 投影查；`ApprovalCenter` 的 `readAll()` 换成按类型 / seq 查询。
- 验收：构造 10 万事件账本（测试夹具 / 种子脚本，不入库），`WakeScheduler.tick` 与 `refreshFromProjection`（含 revision）**P50 < 50 ms**（连续 20 次，本机 M 系列）；不改变任何事件 / 投影语义，全量回归绿；性能用例以宽松阈值进门禁（防环境抖动导致假红）。
- 不做：改动账本分卷 / 压缩 / 归档；不做内存缓存跨进程。

## 9. P10.6 分发补齐

- **签名 + 公证**：`Developer ID Application` 证书（需 Apple Developer Program，¥688/年，拍板 Q5）；`release.yml` 增钥匙串导入（secrets：证书 p12 密码、notary API key）→ `codesign --options runtime --timestamp` → `xcrun notarytool submit --wait` → `stapler staple`；断言 `spctl -a -vv` 通过、`codesign --verify --strict`、arm64、bundle id、版本、图标（沿用现有断言链）。
- **安装脚本**：签名后不再需要清 quarantine / ad-hoc 重签；脚本简化为解包 → 校验签名 → 装到 `~/Applications`（或 Applications）→ 启动；保留 `checksums.txt`。
- **升级迁移**：从 ad-hoc 版（0.1.x / 0.2.x）升级到签名版：同 bundle id 覆盖安装；**钥匙串条目 ACL 随签名身份变化，可能提示一次重新授权 / 重输 API key**——安装说明与首启提示要写清；账本 `~/.mangoz` 不受影响。
- **验收**：一台未装 Xcode 的干净 Mac：下载 → 双击 / 拖入 Applications 直接打开、无 Gatekeeper 绕行引导；首启（3 题 + key）到第一句 ≤ 5 分钟；覆盖升级不丢数据与历史；卸载 `/Applications/MangoZ.app` 后账本仍在本机（数据归用户）。
- **Sparkle 自动更新**：**本版后置**（Q5）：签名 + 公证 + 下载页已是 P11 的前提；自动更新在 P11 验证后视留存决定（引入 Sparkle 2 的 appcast / EdDSA 签名 / 回滚通道另起小步）。

## 10. 事件 / 投影 / 兼容（schema 保持 v4）

- 不新增 EventType / 表列；新增数据只用既有 `system(config)`：`key:"usage"`（预算 / 降级标记）、`meta.connectors`（订阅开关沿用已有 `subscribe` / `seen`）、`system(eval, key:"shadow")` 沿用。
- 旧账兼容：`OnboardingAnswers` 缺省字段走默认值；设置旧 `SettingsTab` rawValue 映射兼容；旧连接器 `subscribe` 状态机沿用既有投影。
- 投影重建：`meta.usage` / `meta.connectors` / `meta.access` 均由既有配置与连接器事件折出，重建逐字节一致（扩 `ProjectionTests` golden）。

## 11. 分步与状态

| 步 | 内容（原草案编号） | 状态 |
|---|---|---|
| P10.1 | 成本可见可设限：读数模型 + 设置「用量」+ 预算降级（原 P9.2） | ⬜ 待开工 |
| P10.2 | 表层收敛：3 题首启 + 叙事默认 3 页签 + 设置 3 类 + 高级（原 P9.1） | ⬜ 待开工 |
| P10.3 | 连接器事件订阅恢复：修 4 项遗留 + 逐连接器开关 / 上限 / 静默（原 P9.3） | ⬜ 待开工 |
| P10.4 | 契约集更名 + 4 条注入 / 越界 + 5 条 live 行为评测（原 P9.4） | ⬜ 待开工 |
| P10.5 | Wake / Growth / Nightly 热路径增量读 + 10 万事件性能验收（原 P9.5） | ⬜ 待开工 |
| P10.6 | Developer ID 签名 + 公证 + 安装 / 升级路径（Sparkle 后置）（原 P9.6） | ⬜ 待开工 |
| P10.7 | 收尾发 `0.3.0`：Q 回填、README / CHANGELOG、tag `v0.3.0` | ⬜ 待开工 |

## 12. 手测清单（P10.7 前点验）

1. 首启 3 题 → 发出第一句，计时 ≤ 90 秒；「完善关系初始」能补其余 4 题；不补时上下文默认值稳定。
2. 设置首页看到 3 类 + 高级（折叠）；旧调试钩子 `MANGOZ_SETTINGS_TAB=narrative|connectors|eval` 仍落到正确分类。
3. 叙事层默认只露 3 页签，「更多」可到其余页签（含记分卡）；能力档隐藏承诺时默认位不显示空页。
4. 设置「用量」块：本周 token / 估算 ¥ / 构成与账本对得上；把每日预算设很小 → 后台先降到 Flash → 主动停 → 对话仍正常回复；今日一页显示「因预算降级」且只有当日一条；次日恢复。
5. 连接器页：连接日历后不自动订阅；打开「事件提醒」出确认卡；真机新建日程 → 1 分钟内只 1 次唤醒、能引用事件、无 `sync_batch` 误报；重复 tick 不起多个回合；关掉即停。
6. `mangozctl eval` 跑契约集 34 条全过；人工跑 live 5 条并留档（结果写 CHANGELOG Verification）。
7. 10 万事件种子账本：tick / revision < 50 ms（记录 P50 与机器型号）。
8. 干净 Mac 下载签名包双击可开；首启到第一句 ≤ 5 分钟；从 0.2.x 覆盖升级保留账本（钥匙串提示按说明处理）。
9. `./scripts/gate.sh` → `GATE GREEN`；构建产物 `CFBundleShortVersionString = 0.3.0`。

## 13. 拍板问题（Q1–Q6，开工前定；建议值可默认采用）

| # | 问题 | 建议 |
|---|---|---|
| Q1 | 每日 token 预算默认值与降级顺序 | **100 万 token/天**（约数，界面显示估算 ¥）；顺序：后台降 Flash → 停纯主动 → 对话不拦；后台仍超限则跳过；安全 / 红线类不降级 |
| Q2 | 叙事层默认 3 页签与「更多」 | **今天 / 承诺 / 用户模型**（能力档隐藏承诺时第三位顺延「情景」）；记分卡 / 关系 / 情景 / 状态 / 程序 / 工作进「更多」 |
| Q3 | 设置 3 类拆法 | **常规**（运行 / 锁屏 / 工作区 / 连接器）/ **模型与费用**（key / 路由 / 思考档 / 生图 / 用量与预算）/ **记忆与成长**（叙事与成长 / 关系初始 / 自我设定 / 导出）＋「高级」（评估 / 记分卡 / 探针 / 红线 / 重建投影 / 迁移） |
| Q4 | 订阅恢复上限与静默 | 每连接器 **4 次/天**事件唤醒；22:00–08:00 静默（只记账不开口）；默认开关关；沿用 W 档影子 |
| Q5 | Developer ID 账号与 Sparkle | **买账号（¥688/年）**；Sparkle 自动更新**后置**（P11 验证后决定）；本版只签名 + 公证 + 安装脚本 |
| Q6 | 契约集更名策略 | `evals/regression-v1.jsonl` 直接更名 `contract-v1.jsonl` 并删旧文件，README / `mangozctl` 同步；不保留双份 |

## 14. 风险与对策

| 风险 | 对策 |
|---|---|
| 3 题首启导致初始画像变薄、回复不对味 | 其余 4 题保留入口 + 明确默认值；P11 用真实用户观察首周是否补填 |
| 叙事默认 3 页签让「审计」藏太深、透明度下降 | 今日一页信任面（P9）承担日常可解释；其余页签仍一键「更多」可达；发版说明写清入口 |
| 预算误伤（用户主动对话被拦） | §4.2 明确对话不拦；单测守不变式；预算文案说明只限后台与主动 |
| 订阅恢复再现事故 | P10.3 先修 4 项遗留并单测；默认关 + 上限 + 静默 + 冷却 + 断开清理；手测项 5 必过才发版 |
| 10 万事件性能用例在 CI 抖动假红 | 宽松阈值 + P50 口径 + 只记日志告警为主（验收人工跑记录） |
| 签名迁移导致钥匙串提示 / 数据误解 | 安装说明与首启提示写清「可能重输一次 key；账本不受影响」；升级手测覆盖 |
| Sparkle 后置的自动更新缺失 | GitHub Release 手动下载可接受（beta 阶段）；升级脚本提示新版本可用（README 链接），P11 后再评估 |
| 收敛与现有调试钩子 / 文档口径冲突 | `SettingsTab` / `NarrativeTab` rawValue 兼容；README 页签口径同步；旧钩子手测项 2 |

## 15. 明确不做（本程）

- 不加新连接器 / 新工具 / 新叙事页签；不动 `schema v4` 与 15 类事件 / 账本格式；不上向量；不做 Windows / iOS、账号体系、云同步。
- 不把 W1–W4 狗粮流程做成用户可见的考核。
- live 评测不进 CI 门禁、不做每日自动跑。
- Sparkle 自动更新本版默认不做（Q5）；不做付费 / 订阅体系。
- P11 的用户招募、判据与 A/B 方向抉择另文（见 §16）。

## 16. 与 P11 的衔接（原草案 P10 → P11，另文）

P11 只做验证与抉择，判据先写死（详细另文）：找 **5–8** 名非作者用户（开发者 / 内容工作者各半，建议值）跑 **4–6 周**，只记四类数：D7 / D28 留存；**审批卡通过率**与**主动开口被回应率**（两个分母不同的数分开记）；误发 / 误删次数（必须 0）；卸载或关闭主动的原话。判据：≥ 3/5 仍日常打开、主动被回应率 ≥ 80%、0 次误发 / 误删 → 继续做深；否则退回「参考实现 + 自用」。做深二选一：**A 日程 / 邮件 / 承诺的事务助理**，或 **B 可审自我叙事的关系伴侣**，不同时开两条线。

## 17. 变更范围预估

- Core：新增 `Usage/UsageCost.swift`、`UsageConfig`；`UsageMeter` 扩；`AgentRuntime` / `WakeScheduler` / `NightlyOrganizer` / `Worker`（工作台）预算闸；`ConnectorEventSubscriptions` / `ConnectorHub` / `CalendarAdapter.listEvents` / `WakeScheduler` 重入修复；`EvalRunner` / `EvalCase` 更名与 live 行为断言；`LedgerReader.lastSeqFromTail` / `Projector.events(type:since:)` / `GrowthActions` / `NightlyOrganizer` / `ApprovalCenter` 增量读；测试：`UsageCostTests`、`UsageBudgetTests`、`SettingsTabTests`/`OnboardingTests`、`WakeSchedulerTests`、`ConnectorHubTests`、`EvalsTests`、`IncrementalFeedTests`/新性能用例、`ProjectionTests` golden。
- App：`OnboardingView`（3 题 + 其余入口）、`SettingsLayerView`（3 类 + 高级 + 用量块 + 连接器事件开关）、`NarrativeLayerView`（默认 3 页签 + 更多）、`AppModel`（成本 / 预算状态、订阅开关动作）、`MView`（预算提示）。
- 数据 / 打包：`evals/contract-v1.jsonl`（更名 +4）、`evals/live-behavior-v1.jsonl`（新 5）、`evals/README.md`、`.github/workflows/release.yml`（签名 / 公证）、`scripts/install-from-release.sh`、`README.md`（版本位点 + 安装示例 + 页签 / 分类口径）、`CHANGELOG.md`、`mangoz.xcodeproj` 版本号 `0.3.0`。
