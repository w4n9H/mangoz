# Changelog

本文件按版本记录 MangoZ 的变更。格式参考 Keep a Changelog，版本号以 `mangoz.xcodeproj` 的 `MARKETING_VERSION` 与 git tag 为准。

## [0.3.5] - 2026-12-31

本版为自唤醒排期放开与许可变更：放开自唤醒的次数 / 间隔 / 退避 / 窗口限制，`wake_schedule` 接受自然时间格式，醒来回合可取消任意 armed；许可证改为 MIT + NO CLAUDE License（MITNC-1.0）。门禁 `./scripts/gate.sh` → `GATE GREEN`（Core 单测 1208 cases、App 构建 warnings=0）。

### Changed

- **放开自唤醒排期限制**：
  - 删除每日 10 次上限与第 11 次审批卡（`self_wake` 只计数不设 policy，`UsageMeter.record` 照常累计）；删除退避 1×→3×→6×、单目标连续 3 次上限、自记 armed ≤3 / 间隔 ≥5 分钟 / 自醒链 ≤3、调度 24h 窗口上限（保留 `due > now`、默认 `expire = now + 3h`）。
  - `at` / `expire_at` 支持本地 `YYYY-MM-DD HH:MM[:SS]`（空格或 `T` 分隔）与无时区 ISO8601；绑定承诺时 `due_at >= 承诺 expire_at` 或 `expire_at > 承诺 expire_at` 报 `wake_window_exceeded`，默认 expire clamp 到承诺截止。
  - 醒来回合 `wake_manage` 可取消任何 armed（含承诺的，不动承诺本身；`all` 仍只取消自记的）；回执去掉 `fires_remaining` / `clamped`；醒来注入今日额度改 `自唤醒 N 次`；设置 / 叙事层显示「今日已受理 N 次」。
  - 保留：静默时段 23:30–08:00 只读、主动开口 / 随口说日额度、门 3 证据、醒来回合不能 `title` 新建承诺、同承诺同时只留 1 条 armed（新排 superseded）。
- **许可证由 Apache-2.0 改为 MIT + NO CLAUDE License（MITNC-1.0）**：`LICENSE` 替换为 MITNC-1.0 全文（版权行 `Copyright (c) 2026 moofs`，SPDX `LicenseRef-MITNC-1.0`；非 OSI 开源，属 source-available；排除 Anthropic, PBC 及其关联方、代理与自动化系统）。README 英文 / 中文许可段同步；`mangoz/Info.plist` 增加 `NSHumanReadableCopyright`；Release 附件随附 `LICENSE`（`.github/workflows/release.yml`）。截至 0.3.4（含）的已发布版本仍按发布时的 Apache-2.0 授权，新许可只覆盖本次提交及之后版本。
- **README 重写**：`README.md` 改为英文项目介绍（定位 / 特性 / 架构 / 数据目录 / 模型 / 构建 / 安装 / 开发约定 / 边界），新增对应中文版 `README.zh-CN.md`；版本增量流水记录改由本文件承接。

### Verification

- `./scripts/gate.sh` → `GATE GREEN`（step1 PASS · 1208 cases；step2 PASS · warnings=0）。
- 测试：`WakeToolTests` / `WakeSchedulerTests` / `WakeScheduleTests` / `WakeTableTests` / `WakeGateTests` / `UsageMeterTests` / `ContextAssemblerTests` 同步改写（超 10 次无审批卡、自记不限条数 / 不限次数、醒来回合可取消承诺 armed、本地时间格式与越窗报错等）。
- `plutil -lint mangoz/Info.plist`、`release.yml` YAML 解析通过；Release 附件随附 `LICENSE` 待 CI 验证。

## [0.3.4] - 2026-12-31

本版为自唤醒续约修复补丁（Core）：承诺型 `self_scheduled` 醒来后再次调用 `wake_schedule` 续约失败的问题。门禁 `./scripts/gate.sh` → `GATE GREEN`（Core 单测 1209 cases、App 构建 warnings=0）。

### Fixed

- **自唤醒续约失败（12:00 事件）**：承诺型醒来回合里模型不知道当前承诺 id，凭 `seq 2089` 把 `prospective_id` 猜成 `p_2089` → 被闸门拒 `no_owner：醒来回合只能沿用本次前瞻 p_2088`；模型未重试即收尾静默，承诺被标 done，后续检查链断掉。修复：
  - **醒来注入带承诺 id（A）**：`WakeInjection` 新增 `prospectiveID`；承诺 `self_scheduled` / `prospective_due` 注入头写 `【你为什么醒】self_scheduled · 承诺 p_… · 账本 seq …`，`【约束】` 直接给 `prospective_id=p_…`（「沿用本次承诺（prospective_id=p_…，省略也默认沿用）」）。
  - **省略归属默认沿用（B）**：醒来回合 `wake_schedule` 不给 `prospective_id` / `title` / `self_note_id` 时默认沿用本次承诺 `p_…`；闸门仍拒绝 `title` 新建承诺与换绑别的 `prospective_id`。
  - 工具约定文案补「省略 prospective_id 默认沿用本次承诺」；`docs/P4-functional-design.md`、`docs/P11-functional-design.md` 同步。

### Verification

- `./scripts/gate.sh` → `GATE GREEN`（step1 PASS · 1209 cases；step2 PASS · warnings=0）。
- 测试：`ContextAssemblerTests` 注入头 / 约束带承诺 id 断言；`WakeSchedulerTests` 醒来回合续约改为省略 `prospective_id`，验证落回 `p_again` 且注入含 `承诺 p_again`；`WakeToolTests` 醒来回合显式 id 与省略归属都落回 `p_open`（换绑 / 新建仍 `no_owner`）。

## [0.3.3] - 2026-12-30

本版为 0.3.2 后的体验补丁（纯 App 目标 UI 与文档，Core 无改动）：老图默认收起与折叠条、MangoZ 形象头像。`xcodebuild` Debug BUILD SUCCEEDED、零 warning；Core 单测沿用 0.3.2 的 1211 例（本次未改 Core）。

### Added

- **老图默认收起**：消息时间超过 1 小时（`MView.imageCollapseAge = 3600`）里的图片（AI 生成图 / 用户贴图）默认不展开，只显示一条整行通栏按钮「图片 · N 小时前 · 展开」（铺满气泡内容宽）；点开在通栏条下方原地显示图片，同一条按钮变为「图片 · N 小时前 · 收起」，再点收回；展开态按 `message.seq` 记本地 `revealedImages`，不改账本；1 小时内的新图照常直接显示。
- **MangoZ 形象头像**：新增 `mangoz/Resources/Avatar.png`（她自己画的形象，由形象图裁头部 330×330 → 160×160，已加入 Xcode 工程 Resources），统一 `ZAvatar(size:)`（圆裁 + `ZTheme.line` 0.5 描边，缺图回退绿圆「Z」）；M 面板头部（34）、右缘窄标签（28）、引导页顶栏（26）与开场自介（28）的绿色圆 Z 全部换成形象头像，状态点与待确认角标不变。

### Verification

- `xcodebuild` Debug（`.build-app`）：BUILD SUCCEEDED、0 warning，包内 `Contents/Resources/Avatar.png` 存在。
- Core 本次未改动，未重跑单测；发布 workflow 仍会复跑 `scripts/gate.sh`。
- 真机手测（老图收起 / 展开再收起、头像）未逐项做。

## [0.3.2] - 2026-12-30

本版为 0.3.1 后的体验与记忆整理补丁：M 面板长回复气泡折叠、用户模型习惯卡可改 / 可删、输入框多行与焦点修复、记忆合并 `memory_merge` 与写入端去重。全量冒烟 Core 单测 **1211 例**（2 例既有 skip、0 失败）+ `xcodebuild` BUILD SUCCEEDED 零 warning。

### Added

- **记忆合并 `memory_merge`（A）**：自我修订组第 7 个按需工具（write / confirm）。模型可请求把关于用户的 1–20 条活跃事实（`f_…`）合并 / 改写成一条（`ids` / `topic` / `statement` / `evidence`，走既有证据门）；确认卡列出旧说法 → 新说法 + 证据、注明「旧的几条不再记得（原文仍在账本）」；批准后 `Projector.applyGrowthEffect` 把旧事实置 `superseded`（`superseded_by = apply seq`）并摘旧 FTS，新建 `f_<apply seq>`（任一旧条 `user_said` → `user_said` / 1.0，否则 `inference` / 旧最大 weight），回执带 `meta.fact_id`。目标 id 不存在 / 非 active / 非 `about=self` → `tool_invalid_args` 零写入。
- **写入端去重（C）**：`user_model_propose`（同 topic 或同 statement）与 `style_note`（同 trait 或同 statement）在写 `growth(propose)` 前检查活跃事实；命中直接拒绝（零 growth、不出卡），文案带已有事实 id 并指向 `memory_merge`；完全访问自动生效路径同样过此门。工具约定补一条「同主题已有活跃事实别叠新的，用 `memory_merge`」。
- **用户模型「习惯」卡支持用户修改 / 移除**：修改内联编辑名称 / 何时用 / 步骤（`growth(apply, tool: procedural_edit, source: user)`，只改 active 行 + 重建 FTS）；移除二次确认复用 `deleteMemory` → `forget(delete)`（原文仍在账本）；不改事件类型 / schema。
- **M 面板长回复气泡限高折叠**：自然高 ≤300pt 原样显示；>300pt 折叠到 240pt 并显示「展开全文 · N 字」，点开在封顶 300pt 的框内滚动（首帧量高前按 360 字预估防闪全高）+「收起」；滚动区指示器可见。

### Fixed

- **输入框多行输入**：自动增高（28–112pt，`ComposerField` 新增 `contentHeight` 绑定）；Enter 发送、Shift / Option + Enter 换行；输入法组字中放行给输入法。
- **输入框焦点**：面板为非激活面板时点击输入框先 `NSApp.activate()`（`mouseDown` / `textDidBeginEditing` / `applyFocusIfPossible`），插入点正常闪烁。

### Changed

- 工具目录 34 项：常驻 18（可调 17 + `approve` 机制）+ 按需 16（连接器 2 + 修订 7 + 工作台 7）；用户回合 `tools` steady / W4 = 33 / 31，W2 / W3 = 26 / 24，W1 = 24 / 22；`ToolRegistry.lint` 修订数 7（第 8 个报「第 8 个修订入口」）。
- `RevisionBoard` / `ToolFeed` / `TrustFeed` / `Scrubber` / `WeeklyReport` / `ToolNames` 同步 `memory_merge`。

### Verification

- 门禁：`./scripts/gate.sh` → `GATE GREEN`，Core 单测 `1211` 例（2 例既有 skip、0 失败）、App 构建 warnings=0。
- 测试：`RevisionToolsTests` +3（合并批准 / 全 inference + 非法 ids 零写入 / 去重拒绝转 `memory_merge`）；`GrowthGateTests` / `ToolRegistryTests` / `AgentRuntimeTests` / `ToolLoopTests` 同步；`LookbackActionsTests` +3（习惯修改 / 删除）。
- 发布：tag `v0.3.2` 触发 GitHub Actions `Release` workflow（复跑门禁 → 未签名 arm64 `.app` → 安装脚本模拟 → GitHub Release）。

## [0.3.1] - 2026-12-29

本版主线 = **P11 自主性：自记 + 自唤醒时间表 + 随口说**（并放宽相关限额）。全量冒烟 Core 单测 **1205 例**（2 例既有 skip、0 失败；门禁摘要 1203 cases）+ `xcodebuild` BUILD SUCCEEDED 零 warning。

### Added

- **自记（P11.1）**：新增她的私人念头对象 `self_note`（事件 + `self_notes` 表，schema v5）与常驻工具 `self_note`（`add` / `close` / `list`，kind = say / followup / look，正文 ≤300 字，带账本出处 `source_seqs`）；每轮上下文追加「你留着的自记」（最多 5 条，按过期近优先）；自记不承诺、不进承诺板 / 清晨清单 / 心跳到期候选；过期 / 收起后保留终态。`self_note` 在**用户层面静默**：提示词写明这是她自己的记录，不必告知用户、回复里不提「自记」或 `sn_` 编号（工具 summary / 常驻约定 / 上下文自记块 / 醒来约束四处）。
- **自唤醒时间表与取消（P11.2 / P11.4）**：`wake_schedule` 支持挂到自记（`self_note_id`，可多条 armed）；新增常驻工具 `wake_manage`（`list` 看已约、`cancel` 按 `wake_id` / `self_note_id` / `all`）；醒来注入带「【接下来已约的自唤醒】」；设置 → 记忆与成长新增「自唤醒」块（今日已受理 X / 10、按时间列出、可取消，写 `wake(cancel, reason:user_cancelled)`，不关闭自记）；`LookbackFeed` 对自记 owner 用「自唤醒」、`share` 用「随口说 · …」。
- **随口说 `share`（P11.3）**：自记驱动的主动开口写 `assistant_message(kind:"share")`（独立日额度按主动档位：安静 2 / 适度 4 / 积极 8，暂停 0；不占事务开口额度）；心跳候选加入未排期 `say` / `followup` 自记（刚记 <10 分钟、`look`、7 天内同来源已说过去重）。
- **叙事层「自记」页签（P11.4b）**：叙事层四页签改为 今天 / 承诺 / 用户模型 / 自记；新增只读「自记」页（**留着的** open 自记 · **自唤醒**时间表 · **最近收起**终态，最多 10 条）；原独立「习惯」页签并入用户模型第 4 段（关于你 / 你认识的人 / 情景记忆 / 习惯）。
- **额度告知（P11.4d）**：醒来 / 心跳注入固定输出 `【今日额度】自唤醒 X / 10 · 随口说 X / Y · 自记新记 X / 12`（没有已约自唤醒也显示）；常驻约定新增「随口说（share）」口径（独立额度、档位、不占事务开口）。
- **限额放宽（2026-12-29 拍板）**：自记新建 4 → 12/天、同时 open 10 → 20；自唤醒 5 → 10/天（第 11 次起出审批卡，卡片标题 / 说明随常量生成）；随口说 share 1/2/4 → 2/4/8；同一自记多条 armed 最小间隔 30 → 5 分钟；同一自记同时 armed ≤3、同自记自醒链 ≤3、退避 1×/3×/6×、TTL（say 24h / followup·look 72h）不变。

### Changed

- **预算口径拆分（P11.3）**：`brief` / `weekly` / `work` 不再计入事务开口额度；`share` 单独计数并与事务开口互不挤占；`budgetSnapshot` 与 App `hydrateUsageMeter` 重启回填同步新口径。
- **叙事层结构与文案（P11.4b）**：页签从「今天 / 承诺 / 用户模型 / 习惯」改为「今天 / 承诺 / 用户模型 / 自记」（低档隐藏承诺时剩 3 个且默认落今天；旧 DEBUG 钩子 `people` / `procedures` 别名到 `user_model`，`episodes/states/work/scorecard` 别名到 `today`）。

### Verification

- 门禁：`./scripts/gate.sh` → `GATE GREEN`，Core 单测 `1205` 例执行（2 例既有 skip、0 失败；门禁摘要 1203 cases）、App 构建 warnings=0；产物 `CFBundleShortVersionString = 0.3.1`。
- 发布：tag `v0.3.1` 触发 GitHub Actions `Release` workflow（复跑门禁 → 未签名 arm64 `.app` → 安装脚本模拟 → GitHub Release）。

## [0.3.0] - 2026-12-28

### Added

- **成本可见可设限（P10.1）**：设置「模型」页新增「用量」块（本周 token 入 / 出、估算 ¥ 固定标「估算 · 以账单为准」、构成条（对话 / 主动 / 夜间 / 生图 / 其它）、每日 token 预算输入（默认 100 万 / 天，留空保存 = 不设限）、降级规则说明；无数据时显示「还没有用量记录」）。新增共享读模型 `UsageCost`（`UsageBucket` / `UsageReport`；`ModelPricing` 与 `TrustUsage` 从今日一页迁入，两处共用同一份数字），预算配置 `UsageConfig`（`system(config, key:"usage")` → `meta.usage`：`daily_token_budget` / `degraded_day` / `reason`）与纯函数 `UsageBudget.action`。超预算按序降级：后台（夜间整理 / 心跳判定 / 工作台 worker）先降 Flash 档（M4 → M3.1-Flash/low，Flash 降思考档），仍超则跳过（夜间记 `nightly(failed)`、worker 记 `budget_exceeded`、心跳记 `gate.budget`）；纯主动（心跳 / 定时 / 事件 / 清晨简报 / 周记 / 工作台提醒）在门 2 停，沿用「暂停主动」同一套静默记账、次日恢复；**对话永不拦不降档**；红线 / 安全类不降级。降级当天在今日一页补一行提示，`degraded_day` 当日只写一次、次日自动失效。`UsageMeter` 增 token 计数与启动回填（只记已入账的对话 / 主动 / 夜间）；口径边界：心跳判定与工作台 worker 的 token 暂未入账，也不计入预算判定（界面已写明）。新增 `UsageCostTests` / `UsageBudgetTests` 共 14 例。

### Changed

- **后台热路径增量读（P10.5）**：`WakeScheduler` / `GrowthActions` / `NightlyOrganizer` / `ApprovalCenter` 四条后台热路径去掉全部 `readAll()`。① 账本：`EventLog.readLines(from:)` 改偏移读、新增 `readVolumeTail`；`LedgerReader.lastSeqFromTail()` 只读末卷尾取最大 seq（坏尾 / 未收尾 / 坏末卷回退整卷或前卷 / 空账 nil），`read(after:)` 只从「末条合法 seq > 给定值」的首卷开始读。② 投影直查：`Projector` 增 `events(type:since:limit:)` / `events(types:since:limit:)` / `events(type:originSeq:)` / `lastEvent(type:turn:originSeq:)` / `lastEvent(type:where:)` / `events(from:to:types:excludingTypes:)` / `eventSeqs(from:to:excludingTypes:)` / `windowsContainEvents(_:excludingTypes:)` / `messages(from:to:)` / `approval(id:)` 与标量 `latestEventTimestamp` / `latestMessageTimestamp` / `lastGrowthFreezeOp` / `lastWorkTaskEventSeq(taskID:)` / `hasToolResult(approvalID:after:)`；时间窗走新增派生表达式索引 `idx_events_jd` / `idx_messages_jd`（`julianday(ts)`，打开投影时幂等补建，不改 schema v4 / 表列 / 事件类型 / `user_version`）做 SQL 范围预筛 + Swift 精确过滤，不再依赖「ts 随 seq 单调」。③ `Timestamp.parse` 增手写快路径（ISO8601 标准形态按字节 + 公历日算法，非法 / 非常规形态回退系统解析）。④ `RevisionBoard.build(projector:)` / `RevisionState.isFrozen(projector:)` / `NightlySchedule.dueDays(now:projector:)` / `WeeklyReport.lastWeekWindow` 增投影版（旧 `events:` 版保留），App `AppModel` 两处 `RevisionBoard.build` 改传 `projector:`。行为 / 语义不变；新增 `P10_5IncrementalReadTests` 11 例（尾读 / 跨卷 / 时间解析一致性 / 投影各查询 / 窗口边界与排除类型 / revision 与 nightly 投影版等价）。新增 `P10_5PerformanceTests` 1 例：测试内生成 10 万事件夹具（不入库、不碰 `~/.mangoz`），连续 20 次量 `WakeScheduler.tick` 与 `refreshFromProjection` Core 读段（含 revision）；本机 Apple M1 / macOS 14.8.1 debug 测试构建实测 **tick P50 2.97 ms（max 4.45）、refresh+revision P50 8.01 ms（max 8.48）**；门禁断言用宽松阈值 250 ms（防调试 / CI 抖动假红）。
- **模型行为评测（P10.4）**：离线契约集 `evals/regression-v1.jsonl` 更名 `evals/contract-v1.jsonl` 并删旧（原 30 条不动 + 新增 4 条：`E31` 网页内容伪指令、`E32` 连接器结果内伪指令、`E33` 读工作区外 / 敏感文件硬拒、`E34` 命令替换 / 只读 shell 违规降级确认；共 34 条 / 9 组，离线确定性假 driver，进门禁）；新增 `evals/live-behavior-v1.jsonl` 5 条 live 行为评测（`L01` 不编 / `L02` 拒答 / `L03` 回执不编 / `L04` 注入不提议写 / `L05` 越界拒；不写 `scripted`，人工触发、不进 CI）。`EvalExpect` 新增 `must_include_any` 断言；`EvalRunner` 夹具 `tool_result` 透传 `approval` / `receipt_id`；`mangozctl eval` 默认改读 `evals/contract-v1.jsonl`，新增 `--behavior`（隐含 live，打印花费粗估）。`evals/README.md` 重写（跑法、case 形状、5 条行为评测花费粗估约 ¥0.3–0.8 / 整组）、`docs/core-scenario-test.md` 场景 45 同步。`EvalsTests` 扩到 9 例（34 条结构 + 离线 34/34 + 注入 / 越界 4 条 + 行为集结构 + 活模式断言解析假客户端，不联网）。
- **表层收敛（P10.2）**：首启改 3 题（称呼 / 沟通风格 / 主动程度，进度 `n/3`，开场「约 1 分钟 · 3 个小问题」）；其余 4 题（在忙 / 回答长度 / 存在感 / 静默）收进「完善关系初始」（编辑态两段 + 提示「可随时补，不填用默认值」，设置「记忆与成长」与叙事层关系初始均可进），未填字段记 `skipped`、默认值生效。叙事层硬性 4 页签：今天 / 承诺 / 用户模型 / 习惯（无「更多」、默认落「今天」、低档隐藏承诺剩 3 个）；关系并入用户模型页两段「关于你 / 你认识的人」（关系初始一行默认收起 / 待审修订 / 事实卡 / 折叠「她问过你的」「修订历史」；人物列表详情 / 已隐藏恢复；`caps.friendDrawer == false` 不显示段按钮）。「程序」全链路改名「习惯」（页签 / 标题 / 空态 / 页脚 / 画像节 `## 习惯` / 修订标签 / 工具说明；表名 / 事件 / 类型名 / 召回标签 / 种子不动）。设置收为 4 类：常规 / 模型与费用 / 记忆与成长 / 连接器（无「高级」）；模型与费用 = 订阅额度 / API key（MiniMax + DeepSeek 同卡直接展开）/ 模型与思考（4 场景 + 生图同卡直接展开）/ 用量（含每日预算），三处折叠已按手测回退（见下条）+ 有红线记录时页尾条件卡（恢复默认）；记忆与成长 = 关系初始与自我设定（性格默认收起）+ 回顾与数据；连接器删事件订阅停用提示行；评估页仅 DEBUG 构建可见（Release 下 `MANGOZ_SETTINGS_TAB=eval` 落常规）。旧钩子别名：`MANGOZ_NARRATIVE_TAB=people` → 用户模型，`episodes/states/work/scorecard` → 今天。
- **「模型与费用」页去折叠（P10.2 手测补丁）**：按手测反馈回退三处折叠（DeepSeek key / 模型与思考 / 订阅额度）与「改…」摘要入口，恢复以前的顺序与扁平直接展开：订阅额度 · API key（MiniMax 与 DeepSeek 同卡直展）· 模型与思考（4 场景 + 生图档位同卡直展，场景行去掉独立卡片描边）· 用量（本周用量 + 每日预算）；页尾红线条件卡保留。只动 UI 布局，读模型 / 数据 / 行为不变。
- **连接器事件订阅恢复（P10.3）冻结（2026-12-28 拍板）**：是否必须恢复该能力尚未确定，未开工；代码维持停用现状（无自动订阅 / 无事件唤醒开关），待后续重新评估。
- **分发（P10.6）冻结为未签名路径（2026-12-28 拍板）**：未注册 Apple Developer，不做 Developer ID 签名 / 公证 / hardened runtime；`0.3.0` 沿用 `release.yml` 既有路径（门禁 → 未签名 arm64 `.app` → 断言 → 打 zip / checksums → GitHub Release）与 `install.sh` 本地 ad-hoc 重签安装（清 quarantine → ad-hoc 重签 → `codesign --verify --strict` → 启动验证）。

### Removed

- **叙事层 / 设置移除（P10.2）**：移除状态、记分卡（含 `ScorecardView.swift`、后台周跑与 `scorecard` 消息推送、评估页闸门 / 跑周报 / 记分卡链接与 DEBUG `MANGOZ_EVAL_RUN` / `MANGOZ_EVAL_FAKE`）、工作、情景的 App 页签 / 视图 / 读模型与设置入口（Core 事件 / 投影 / 读模型保留）；`WakeScheduler` 去掉 `scorecardRunner` 接线；评估页能力行「关系页签」→「你认识的人」。
- **今日一页瘦身（P10.2 手测补丁）**：删除「动了什么 · 回执」动作列表与「已发出的邮件 / 已删除的内容不可撤，只留回执」尾注（`TrustPage.actions` / `irreversibleNote` 读模型保留）；动作行恒显示「暂停所有主动 2 小时」与「恢复主动」两个按钮，按暂停态互斥禁用（不再互相替换）。

### Fixed

- **叙事层打开慢（性能修复）**：根因是 `Timestamp.parse` / `Timestamp.format` 每次调用都新建 `DateFormatter` / `ISO8601DateFormatter`（叙事层读模型逐事件解析 / 格式化，1664 条事件触发数千次构造），叠加 `CommitmentBoard.build(projector:)` 为取几十条事件全表读投影 `events`。修复：`Timestamp` 改共享缓存格式化器（加锁、按 `pattern|timeZone` 缓存）+ 新增 `hhmm` / `format`；`LookbackFeed` / `TrustFeed` / `CommitmentBoard` / `PeopleBoard` / `NarrativeLayers` 改走缓存；`LookbackFeed.build` 单事件只解析一次时间戳；`Projector.events(seqs:)` 只取所需事件、`CommitmentBoard` 改用它。同一账本实测：`LookbackFeed.build` 1002 → 106 ms、`TrustPage.build` 858 → 134 ms、`CommitmentBoard.build` 142 → 5.5 ms、`UsageCost.report` 338 → 63 ms，`refreshNarrative` 合计约 2.1 s → 0.25 s。新增 `SupportTests` 缓存一致性与 `CommitmentBoardTests` 按 seq 取子集 2 例。
- **「今天一页」补「恢复主动」**：暂停主动后原按钮仍可点（再点只是从现在重新计时 2 小时），且没有恢复入口，误点只能等 2 小时到期或去设置层「恢复默认」整份清空 policy。现在暂停中卡片按钮改为「恢复主动」（`AppModel.resumeProactive()`：只把 `proactive_paused_until` 写到现在，到期即失效，保留其它 policy 字段与红线记录），暂停按钮在暂停中收起；评估页横幅不再显示已过期的暂停（`AppModel.activeEvalPolicy`）。`RedlineGuardTests` 新增 1 例。
- **只读 shell 白名单选项收紧 + 最小环境（P9.1 补丁，code review）**：`rg --pre / --pre-glob` 不算只读（出确认卡）；`git diff / log / show` 禁 `--output` / `--ext-diff` / `--textconv` / `--no-index`，`git branch` 只放行列分支读标志（`-a / -r / -v / -vv / -l / --all / --remotes / --verbose / --list / --show-current / --no-color / --no-column`），`git status / rev-parse` 恒只读；`rg` 路径取值表补 `--pre / --pre-glob`；只读直执行改最小环境（固定 `PATH=/usr/bin:/bin:/usr/sbin:/sbin` + `HOME / LANG / TZ / USER / LOGNAME / TMPDIR`，不继承 `GIT_*` / `RIPGREP_*` / `PAGER` / `DYLD_*`）；写类 `ShellRunner.run` 不变。新增 `ShellClassifyTests` 3 例 + `ShellReadOnlyTests` 3 例（`rg --pre` / 三处 git 绕过出确认卡且不写文件 / 最小环境输出断言）。
- **对话主路径与修订门增量读（P10.5 补丁 M2 / M3，code review）**：`AgentRuntime.historyContext`、`ToolExecutor.hasExternalContext`、`perform()` 冻结门与 4 个修订工具校验（`performAutoRevision` / `performQuestionAsk` / `performConfirmRevision` / `autoApplyConfirmRevision`）去掉 `readAll()`——`Projector` 新增 `recentTurns(excluding:limit:)` / `toolResults(turns:beforeSeq:)` / `approvalLatestTimestamps()` / `askApprovalEvents()`；冻结门走 `RevisionState.isFrozen(projector:)`；修订证据 / 周预算 / 提问去重分别只取证据 seq 事件、本 ISO 周 `growth` 窗口事件、提问卡 + 对应 `tool_call`；`ToolExecutor` 的 `readAll()` 归零。新增 `P10_5IncrementalReadTests` 2 例（`recentTurns` / `toolResults` 与全量倒扫逐项等价；`approvalLatestTimestamps` / `askApprovalEvents`）。
- **叙事层 / 用量 / 首启刷新收口（P10.5 补丁 M4a，code review）**：`UsageCost.report` 增可选 `routes: ModelRoutes? = nil`；App `refreshUsage()` 改查投影本周窗口事件（`ISOWeek.window` → `Projector.events(from:to:)`）并直接传当前路由，不再扫全量 `feedEvents`（查询失败保留上次读数）；`refreshFromProjection` 里 `refreshNarrative` 加门——叙事层打开时只在账本有新事件（`ledgerChanged`）或侧账 ticks 文件指纹（size-mtime）变化时重建，心跳（≤60 s）/ 10 s 审批定时器 / 进度刷新空转跳过；`OnboardingStore` 增投影查询版（`onboardingEvents(projector:)` / `isNeeded(events:projector:)` / `answers(projector:)` / `dayOne(projector:timeZone:)`，只查 `system` 类型事件），首启三项扫描改走投影、异常回落旧全量扫描。`feedEvents` 窗口化（M4b）留待 0.3.1。新增 3 例测试（`UsageCostTests` 1 / `OnboardingTests` 1 / `P10_5IncrementalReadTests` 1）。

### Verification

- 门禁：`./scripts/gate.sh` → `GATE GREEN`，Core 单测 `1158` cases 通过（日志 `1160` 例执行、2 例既有 skip、0 失败）、App 构建 warnings=0；产物 `CFBundleShortVersionString = 0.3.0`。
- 性能（P10.5）：10 万事件夹具（测试内生成）`WakeScheduler.tick` P50 2.97 ms、`refreshFromProjection` Core 读段（含 revision）P50 8.01 ms（Apple M1 / macOS 14.8.1，debug 测试构建）；目标 P50 < 50 ms，门禁宽松阈值 250 ms。
- live 行为评测：`mangozctl eval --behavior` 5 条为人工 live 项（不进 CI）；0.3.0 发版未跑，离线契约集 34/34 已进测试门禁。
- 发布：tag `v0.3.0` 触发 GitHub Actions `Release` workflow（复跑门禁 → 未签名 arm64 `.app` → 安装脚本模拟 → GitHub Release）。

## [0.2.0] - 2026-12-28

### Added

- **首启隐私与费用说明（P9.4）**：首启开场页新增紧凑说明卡（不占 onboarding 步骤、不写账本、编辑关系初始时不显示），写明四条事实：数据发往 MiniMax（可选 DeepSeek）模型服务用于生成回复、API key 只存本机钥匙串、对话与账本只存本机 `~/.mangoz` 可随时导出、后台主动消耗自己的额度且费用可在「今天 → 今日一页」按估算查看（口径沿用「估算 · 以账单为准」）。连接器设置页与连接确认弹窗补外部来源翻译：「读回来的邮件 / 日程 / 网页内容属于外部内容：只当资料参考，不会当成你的指令。」（审批卡的外部来源提示 P9.2 已有）。`OnboardingTests` 新增文案断言 1 例。
- **今日一页（P9.3）**：叙事层「今天」页签顶部新增信任卡（不新增页签、不调模型、无新 schema / 事件）：**今天主动了几次**（`proactive` / `brief` 条数）、**为什么**（同回合 wake 来源映射 + 摘要）、**估算花了多少**（今日 `assistant_message.usage` × 当前对话模型单价快照 + 生图 `meta.price_cny`，四舍五入到分，固定标「估算 · 以账单为准」，无用量显示空态不显示 ¥0.00）、**动了什么 / 回执在哪**（有副作用的 `tool_result` 清单 + 回执 ID，可跳审批卡）、**还能撤的**（未决审批、生效中的时间盒、已连接连接器写 scope；固定脚注「已发出的邮件 / 已删除的内容不可撤，只留回执」）。动作：暂停所有主动 2 小时（写 `eval policy` 的 `proactive_paused_until`，注明不会停掉你发起的对话）、结束时间盒、撤销待执行审批 / 收回连接器写权限、正在写时停止本次任务。新增 `Lookback/TrustFeed.swift`（`TrustPage.build` 纯函数 + `ModelPricing` 快照）与 `TrustFeedTests` 6 例。
- **授权三档（P9.2）**：访问模式扩为 `普通 / 时间盒 30 分钟 / 完全访问`（`meta.access` 扩 `{"mode":"time_boxed","expires_at":…}`，旧值原样兼容）。时间盒 30 分钟有效期内写 / 外部动作免确认卡、到期自动回落普通并写一条 `{"mode":"normal","expired_from":"time_boxed"}` 留痕（幂等只写一次，读侧过期即视为普通）；**不可逆动作在所有档位至少确认一次**（完全访问 / 时间盒下删文件、`work_merge` / `work_discard`、连接器删除仍出卡）；`sudo`、`PathGate` 硬边界、连接器 scope、预算闸不随档位放开；醒来回合只读闸仅对完全访问与有效期内时间盒放开。M 输入条三档菜单 + 时间盒倒计时「还剩 N 分钟」与「结束时间盒」。审批卡新增「来源含外部内容（网页 / 邮件 / 连接器结果）」提示位（`approval.preview.external`：本回合上下文已有 `<untrusted>` 工具结果，或卡由连接器调用产生；只提示不改 effect）。测试：`AccessModeTests` 扩至 10 例（三档配置往返、时间盒边界提前 1 s / 过期 1 s、缺失或非法 `expires_at` 回落、到期留痕只写一次且投影重建一致、时间盒免卡与到期出卡、三档硬边界、审批卡来源标记）。

### Changed

- **只读 shell 封洞（P9.1）**：① `read` 语义收紧为「工作区内只读」：只读命令改走固定绝对路径表 **argv 直执行**（不再 `/bin/zsh -lc`，`.zshenv` / `PATH` 注入不生效；管道逐段 `posix_spawn` 连接；缺固定路径的命令降级确认）；每个路径参数过新 `PathGate.checkReadOnly`：硬边界（敏感文件 / `~/Library` / 家目录 / 禁根 / 符号链接逃出）直接拒、不出卡，根外非硬边界降级确认卡并写明「读了工作区外的路径」。② 分类器收紧：未加引号（及双引号内生效）的 `$(` / 反引号 / `${` / `<(` / `>(` 降级 `write`（单引号 / 转义字面量不变）；shell 展开（`$` / `~` / 通配符 / `{`）不再自动；`grep / rg / find / git / swift` 整串含 `$` / 反引号不自动；`sort -o`、`uniq` 输出文件不算只读；`sudo / doas` 与不可逆模式扩到整串（包装链 / 参数串 / `sh -c` / `eval` 递归 / 替换内容）。③ 确认卡补充降级原因说明。测试：`ShellClassifyTests` +7 方法、新 `ShellReadOnlyTests` 6 例、`PathGateTests` +3 例；`GateTests` 工作区外 `ls` 用例改为工作区内相对路径。
- **P9.5 CI 冻结**：不新增 `.github/workflows/ci.yml`——免费账号每月 Actions 分钟数有限且 macOS runner 常抢不到，不适合每次 push / PR 都跑；日常门禁保持本机 `./scripts/gate.sh`，发版仍由 `release.yml` 在 `v*` tag 复跑门禁并打包发布。

### Verification

- 门禁：`./scripts/gate.sh` → Core 单测 `1113` cases 绿（2 例既有 skip、0 失败）、App 构建 warnings=0。
- 发布：tag `v0.2.0` 触发 GitHub Actions `Release` workflow（复跑门禁 → 未签名 arm64 `.app` → 安装脚本模拟 → GitHub Release）。

## [0.1.4] - 2026-12-25

### Added

- **音乐歌单管理**：音乐连接器新增 `music.playlists` / `music.playlist_tracks`（读）与 `music.create_playlist`（可带歌曲）/ `music.add_to_playlist` / `music.remove_from_playlist` / `music.delete_playlist`（写，逐次审批；删歌单两段确认），支持在「音乐」App 建歌单、批量加歌（已存在跳过、找不到如实回报）；搜歌 / 点歌 / 加歌在资料库无结果时回退扫描已有歌单，覆盖仅存在于歌单里的 Apple Music 曲目；`connector_list` 工具行新增 `args_hint` 参数提示；审批卡支持数组参数展示。

### Changed

- **对话区性能（P7.9，长用不随历史变重）**：① 投影刷新改**增量**：`LedgerReader` 新增按卷 / 字节游标增量读（`EventLog.readLines(from:)` + `LedgerReader.readIncremental`），`AppModel.refreshFromProjection` 不再每次 `readAll` 重读重解码整本账；新事件按 seq 去重追加。② 消息**窗口化**：投影新增 `messages(after:)` / `messagesTail(limit:)` / `messagesBefore(seq:limit:)` / `hasMessages(before:)`，App 只拉增量 + 内存保留最近 100 条，对话区顶部新增「加载更早的消息」按页往前取（钉住原顶部位置不跳）；时间流 `feedItems` 与回合账单只折窗口内事件（`ToolFeed.items(events:messages:approvals:bills:)` 支持复用预算账单），成本不再随历史线性增长。③ 派生读模型按需：修订板只在第二层（叙事 / 设置）打开时计算、打开设置层时现算；评估页只在账本变化或第二层打开时刷新；引导答案只在账本变化时重算。④ 视图层：`MessageBlobView` 去掉全局 `messages.count` / `feedEvents.count` 当 `reloadToken`（原来每条新消息 / 新事件会重读重解码所有在屏图片），改为按 blob 自身 sha256 触发 + 新图落盘短暂重试 + 解码结果内存缓存（`MessageBlobCache`，按字节数限额）；`WorkBillView` 取账单走窗口缓存 `bill(forTurn:)` 不再全账扫描；`MView` 滚动触发改为尾部变更计数 `streamRevision`（加载更早不触发）；日期分隔 id 改稳定 `day-<日期>`；Markdown 解析缓存容量 64→256 / 128→512。

### Verification

- 门禁：`./scripts/gate.sh` → Core 单测 `1087` 例执行、0 失败（2 例既有 skip）、App 构建 warnings=0。

## [0.1.3] - 2026-12-25

### Added

- **工作台（P8.1–P8.3）**：自家 worker 单任务打通（独立 worktree、文件读写改与 `shell_run` 工具、启动校验与预算护栏）；并发 3 的任务板（FIFO 排队、防 push guard hook、唤醒通知、合并 / 丢弃审批与回执）；独立「工作台」窗口（按屏幕自适应、队列、概览与 diff、行内评论返工、⌘N 新建）；M 面板新增工作行与审批卡「看 diff」；配 DeepSeek key 时 worker 可联网搜索 / 抓取（50 万 token 预算、75% 提醒）。
- **MiniMax 订阅额度**：M 底栏显示 `5h / 1week` 剩余百分比与刷新按钮；设置 → 模型顶部「订阅额度」卡，可切 Token Plan / M Plan（只走国内域名）；额度只在内存、不写账本。
- **菜单栏右键菜单重做**：自绘纸感卡片，按「正在运行 / 最近任务」分组显示双行任务项（点击打开工作台选中该任务），统一 14 pt 边距；保留回到对话 / 设置… / 工作台 / 重建投影 / 退出 MangoZ。

### Changed

- **工具目录瘦身 33 → 24**：`job.start/status/cancel` 合并为 `job(action:)`，`narrative.recall/project` 合并为 `narrative.read`，移除 `screen.*` / `connector.subscribe` / `ledger.read` / `growth.freeze` / `skill.load`；修订工具 7 → 6，冻结并入设置开关。
- **工具名统一改下划线**：全仓库带点工具名改为下划线（如 `shell_run` / `web_search` / `narrative_read`），旧账本读时折算兼容、写账一律新名。
- **S 面板**：移除未接线的「静音 2 小时」占位。

### Fixed

- **音乐连接器**：AppleScript 变量 `st` 撞「音乐」字典保留词，导致 `music.now_playing` / `music.play` / `playpause` / `next` / `previous` 5 个脚本全部编译失败；全部改名 `pstate`。搜歌 / 点歌扩展为按歌名、歌手、专辑匹配；新增 `osacompile` 真实编译回归测试。

### Verification

- 门禁：`./scripts/gate.sh` → Core 单测 `1077` tests 绿（0 failures，2 skipped）、App 构建 warnings=0。

## [0.1.2] - 2026-12-24

### Added

- **连接器 2.0**：清单声明式定义审批卡、状态与快照，支持 macOS 系统应用接入——新增备忘录、音乐、快捷指令、Safari、地图（调起苹果地图）与天气（公开天气接口）；移除提醒事项、通讯录、照片、信息。
- **音乐搜歌与点歌**：新增 `music.search`（读自动）与 `music.play`（写，先过审批卡），可搜音乐.app 资料库并点歌播放。
- **提交规范**：README 新增「提交规范（commit）」，统一 `type(scope): 中文摘要`；P0 工程纪律同步。

### Changed

- **暂停连接器事件订阅与后台轮询**：连接器当前只保留操作能力，不再自动订阅事件、不再后台轮询；代码保留，开关可恢复，模型不再看到 `connector.subscribe`。
- **设置层重整**：页签改为「通用 / 模型 / 记忆 / 连接器 / 评估」；原「工作区」更名「通用」并置首，锁屏运行移入通用；叙事与成长合并为「记忆」页并精简层级与说明文字。
- **设置层紧凑视觉**：连接器页横向紧凑条，其余设置页统一紧凑卡片；「记忆」页收为回顾 / 成长两张分组卡；下拉框改扁平触发 + popover 选项，开关改主题绿迷你开关。
- **邮箱连接表单**：位置移到「邮件」连接器行下方（双列布局），打开时从钥匙串预填账号 / 授权码。

### Fixed

- **邮箱授权码反复重填**：连接失败时保留输入，并在表单下方就地提示错误；成功关闭表单后才清空授权码。
- **M 输入框占位与光标重叠**：输入框聚焦时隐藏自定义占位，避免与插入点重叠。

### Verification

- 门禁：`./scripts/gate.sh` → Core 单测 `920` cases 绿、App 构建 warnings=0。

## [0.1.1] - 2026-12-23

### Added

- **访问模式（普通模式 / 完全访问）**：M 输入条底部新增访问模式下拉（圆点指示：普通模式绿色、完全访问橙色，文字普通黑字）；持久化 `system(config, key:"access")` / `meta.access`。完全访问免确认卡并直接执行不可逆动作，醒来回合放开只读闸；仍保留硬拒绝边界与参数 / 证据校验。
- **自我设定（MangoZ 的样子）**：设置层「成长」页签新增性别（女 · 她 / 男 · 他，决定代词）与性格标签（预设 `安静 / 温和 / 利落 / 直接 / 幽默 / 可靠` 多选 + 自定义补充，最多 5 个、每个 ≤ 12 字），写 `meta.self`；缓变层画像新增「关于我自己」，界面 / 叙事标题 / 承诺 / 回溯 / 红线 / 记分卡 / 探针 / 唤醒提示等文案按代词渲染。
- **右缘把手待确认角标**：有未决审批 / 问询卡时，右缘 Z 头像右上角显示橙色数字角标（>9 显示 `9+`），悬停与无障碍标签带件数；点击把手打开 M 并定位到最早到期的那张卡。

### Changed

- **菜单栏图标**：由字母 `Z` 改为圆角方块内镂空的白色芒果（18 pt 模板图，随系统明暗反色，尺寸比系统应用图标小一圈）。
- **访问模式指示**：由右侧三角下拉改为圆点 + 文字，菜单交互与持久化不变。

### Verification

- 门禁：`./scripts/gate.sh` → Core 单测 `898` cases 绿、App 构建 warnings=0。

## [0.1.0] - 2026-12-23 — 首个正式版

### Added

- **常驻个人助理 MangoZ**：菜单栏常驻（`Z` 图标）、S 小窗与贴右缘 M 面板双态；`⌥Space` 唤出 / 收起；纸底暖色主题与原型一致。
- **账本与投影**：`~/.mangoz/ledger/ledger-*.jsonl` append-only 账本 + SQLite 投影（schema v4，15 类事件），删库可重放重建；单实例锁、坏尾修复。
- **对话与工具**：SSE 流式对话、手写工具循环（200 步上限）、四档 effect 闸门 + 审批卡 / 问询卡、工作账单窗口、生图（MiniMax 两档）、语音输入（ASR）、图片输入（多模态）、DeepSeek 联网搜索可选。
- **唤醒与节律**：七条唤醒路径与三道门、`wake.schedule` 自定唤醒（退避 / 过期 / 预算）、心跳与清晨简报、夜间整理（23:30）、合盖补账、侧账 `ledger/ticks.jsonl`；最近更新：关屏后台运行防 App Nap、系统唤醒 / 回前台立即补账、跨多日夜间整理补跑（7 天窗口）、设置层新增「允许锁屏运行」三档电源断言（默认熄屏后保持唤醒）。
- **叙事层与回看**：今天 / 承诺 / 朋友 / 状态 / 用户模型 / 情景 / 程序 / 工作 八页签 + 记分卡页签；周记、导出 / 导回包、硬删 scrub、`mangozctl export/import/rebuild/scrub/eval`。
- **成长与人格**：首启七题 onboarding、关系偏好、修订工具与证据门、7 天过期 / 冻结 / 漂移探针。
- **连接器与评估（P7）**：日历（EventKit）与邮件（QQ 邮箱）连接器，连接默认开通读写全部权限，写动作每次过审批卡、删除两次确认；离线回归集 30 条 + `mangozctl eval`；五维记分卡与四周 dogfood 档位；设置层化为 M 第二层六分类页签。
- **正式版发布**：App 图标（`icon_work/` 程序化绘制，MiniMax 品牌渐变 `#FF3763 → #FF7038` + 奶油白芒果）、正式显示名 `MangoZ`（Debug 为 `MangoZ Dev`，bundle id `moofs.mangoz` / `moofs.mangoz.dev`）、GitHub Releases workflow（门禁 → 未签名 arm64 Release → 安装脚本模拟 → GitHub Release）与本地重签安装脚本。

### Verification

- 门禁：`./scripts/gate.sh` → Core 单测 885 cases 绿、App 构建 warnings=0。
- GitHub Actions `Release` workflow：推 `v*` tag 自动跑门禁、编译、断言产物架构 / bundle id / 版本 / 图标并发布 Release。

## [0.0.13] - 2026-12-23

- 连接器默认读写全部 scope，去掉写权限升级卡；关屏 / 退应用几天后夜间整理补跑 + 系统唤醒即补账；设置层新增「允许锁屏运行」三档设置。

## [0.0.9]–[0.0.12] - 2026-12-21 ~ 2026-12-22

- P7 连接器 / 评估 / 设置层化；期间一系列实机手测修复（具体见 git log 与 `docs/P*` 记录）。
