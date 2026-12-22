# MangoZ 功能设计文档 · P5（回看与关系层：折叠事流 / 承诺卡 / 朋友抽屉 / 状态页 / 主权）

> 状态：设计草案 v1.1 · 2026-12-21 · **P5.1–P5.8 ✅（2026-12-21）**（基线 `v0.0.6` / `2427128`：P1–P4 已完成；P5.8 八页签改版文档与代码已对齐）；**2026-12-21：P6 设计草案落盘，P5「归 P6」口径按 `docs/P6-functional-design.md` 收口（解冻按钮 / 待审修订 / 确认卡 / `prospective.add` / `relationship.propose`；onboarding 七题不含朋友 / 承诺）**；**2026-12-21 手测修正：用户模型卡加「提权 / 确认」（最小方案复用 `correction`：推断 0.4 → `user_said` 1.0、已降权条恢复 1.0，面板内二次确认 + 推断·已降权标签，无新事件 / 新 op）**
> 前置：`docs/P0-functional-design.md` v1.4（D1 账本唯一真相 / D2 形态只留 S+M / D3 三层上下文 / D5 人格与叙事六层 / D6 七路三道门 / D9 工程纪律 / Q6 默认项）、`docs/P1-functional-design.md`（15 类事件信封、`messages` 投影、`AppPaths`）、`docs/P2-functional-design.md`（六层投影、`prospects` / `people` / `facts` / `episodes` / `procedures` / `forget` / `correction`、`NightlySchedule.lastFailed`）、`docs/P3-functional-design.md`（`ApprovalCenter` / `ToolFeed` / `MView` 卡壳 / 设置窗）、`docs/P4-functional-design.md`（`WakeScheduler` 七路 / `ticks.jsonl` / `wakes` 表 / `reconcile` / `WakeLoop`）。
> 原始依据：`docs/raw/mangoz-lookback-relationship-v0.1.html`（v0.1 草案：回看三层折叠 / 承诺墙 4 规则 / 朋友抽屉 4 边界 / 8 个状态页 / 主权四件事）。出处别名同 P0 §7（`[L]` = 回看与关系层、`[N]` = 自我叙事、`[S]` = 存储、`[M]` = 记忆、`[W]` = 唤醒表、`[U]` = 原型）。

## 1. 目标与验收

她记得的东西第一次全部摊开给你看，而且每条都回得到账本原文：点 M 右上 `layers` →「今天」往下滚就是过去（心跳 / 后台事折成一行、对话按轮折叠，点开逐行带 `seq` 回原文）；「承诺」把她许你的、你许她的挂成卡，可以完成 / 放弃 / 改期；「朋友」按人聚合，点开就是关于他的时间线；「状态」把 8 种不好看的时刻怎么说定死；所有东西看得见、改得动、关得掉、带得走（`mangozctl scrub` / `export` / `import`）。

必须同时成立：

1. **折叠不改账**：折叠事流是纯读模型（`LookbackFeed.build`），不写任何事件；任何折叠行点开 = 账本原文 + `seq`；同一份账本 + 同一注入时钟造出同一份事流（确定性、可单测）。
2. **「今天」就是全部历史**：叙事层「今天」滚上去就是过去（按日分隔），不设独立「历史」页；空账也有空态文案。侧账 `ticks.jsonl` 缺失 / 被删时折叠仍可只用主账（静默格少显示，不崩、不写账）。
3. **卡片只从投影来**：承诺卡 / 朋友卡 / 状态页全部从投影与账本现读现拼，不另存缓存表；卡上每条带来源 `seq`，点得回原文；`prospect(reschedule)` 改期后排序 / 到期展示立刻变化。
4. **主权写入口唯一**：承诺收口（done / dropped / reschedule）、纠正、提权 / 确认（复用 `correction`）、降权 / 失效 / 软删、偏好（周记开关 / 隐藏朋友抽屉 / 隐藏某人）全部走 `LedgerWriter.append` + `Projector.apply`（**不新增第 16 类事件**，仍 15 类）；关闭 / 改期承诺同时取消该前瞻的 armed 唤醒；单测锁「每次操作账本恰多对应事件且投影正确」。
5. **硬删是真的删**：`mangozctl scrub` 步骤齐——先 `.bak` 原卷 → 追加 `forget(delete)`（受影响派生 id）→ 把目标行重写成「已抹除」壳（`seq` 保留、不重新编号）；随后清 `recall_fts`（重建投影）、删含目标内容的 `snapshots/`、删无引用的目标 blob；原行内容在重写后的账本 / FTS / 快照 / 投影里都消失；之后新事件 `seq` 不回填空号。
6. **带得走**：`mangozctl export` 产出单文件 `.mangozpack`（gzip JSON）；默认带承诺与朋友、不带 blobs；`mangozctl import` 只进空数据目录（非空拒绝，除非 `--force`）；默认选项导出 → 导回后卷字节相同、重建投影与原库逐表相等（roundtrip）；不带承诺 / 朋友时对应源行换成壳、其余行字节不变、重建投影里无对应卡。
7. **周记周一一条、不调模型**：上周（周一 00:00–本周一 00:00 本地）有业务事件才发；每周最多一条 `assistant_message(kind:"weekly")`；内容 = 三行数字 + 一句「这周我学到的事」；走清晨简报同一 08:00 通道（合并在该次醒来内、过门 2、计 `proactive_speak`、录 evidence seqs 且 `grounding` 带 seq）；可在设置里关（`meta.lookback.weekly = false`）；空周 / 已发 / 关闭 → 一条不写。月报热力不做。
8. **8 个状态页文案走查**：`StatusPages` 8 条固定文案（标题 / 正文 / 下一步）逐条有单测；叙事层「状态」列出 8 页，能读到实时态的 4–5 个（静默时段 / 成长冻结 / 被拒绝 / 工具失败 / 合盖补账）带「当前」标记；文案不假装成功、每页都有下一步。

## 2. 范围

**做**：
- `MangoZCore`：新增 `Lookback/`（折叠事流 `LookbackFeed`、周记 `WeeklyReport`、状态页 `StatusPages`、承诺墙 `CommitmentBoard`、朋友抽屉 `PeopleBoard`、偏好 `LookbackConfig`、主权动作 `LookbackActions`、壳行 `LedgerRedaction`、硬删 `Scrubber`、导出导入 `ArchiveBundle`）；`Projector` 补 `prospect(reschedule)` 折叠与 `system(config, key:"lookback") → meta.lookback`，新增读 API（`prospects()` / `facts(about:)` / `armedWakes(prospectiveID:)`）；`WakeScheduler.handleMorning` 加周一清晨周记投递 + `reconcileSummary` 内存摘要。
- SPM 包新增可执行目标 `mangozctl`（`Sources/mangozctl/main.swift` + `Package.swift` product）：`scrub` / `export` / `import` / `rebuild`。
- App：`MView` 头部 `layers` 按钮点亮并切到叙事层第二层；新增 `NarrativeLayerView.swift`（P5.8 起八页签：`今天` / `承诺` / `朋友` / `状态` / `用户模型` / `情景` / `程序` / `工作`，高频前四在前，右侧小三角滑出后四；头部对齐原始原型「她记得的你」）；`SettingsView` 加「叙事层」小段（周记开关 / 朋友抽屉 / 隐藏的人 / 导出包按钮）；`AppModel` 加叙事层状态、读模型装配、主权动作方法、导出。
- 门禁：`scripts/gate.sh` step1 增加 `swift build --package-path MangoZCore`（编出 `mangozctl`）再做 `swift test`。
- 文档：README、P1 / P2 / P4 相关「P5 预留 / 归 P5」口径收口；手测清单。

**不做**（明确划界）：
- **月报热力日历** → 不做（P0 Q6 默认，raw 自己也担心变成「她的业绩表」）；`LookbackFeed` 的日分组已留出以后加月视图的位置。
- **朋友卡建档 / 从聊天自动提取人物 / 扫通讯录** → P6（`relationship.propose` 确认卡经 `growth(apply)` 新建 `people`；onboarding 七题不含朋友；P5 只读 `people` 表现有行）；「朋友卡本身是只读的」`[L §02]`。
- **新建承诺 / 修订提案确认卡**（`growth(propose)` 的 apply / reject UI）→ P6（`prospective.add` 等 6 个需确认工具 + 叙事层「用户模型」页待审面板；设计见 `docs/P6-functional-design.md` §5–§6、§9.4）；P5 只对已挂的前瞻做收口 / 改期 / 放弃；状态页「成长冻结」的解冻按钮也归 P6（`growth.freeze(false)` / 06 卡按钮；§6.2、§9.4），P5 只出文案与当前态。
- **真连接器 / 授权过期真实来源** → P7；状态页 02 文案先定稿，触发态留占位（不放假按钮）。
- **新窗口 / 新面板 / 系统通知 / 角标 / 声音**：叙事层是 M 的第二层（`layers` 按钮切换），不新开窗（设置里的 `NSSavePanel` 导出保存面板除外）。
- **云同步 / 加密导出包 / 增量导出 / 跨设备合并导入**：P5 导出包明文、整包、只进空目录；不做合并与冲突解决。
- 不改 `ContextAssembler` 稳定层 / 七块、不改 `RecallPlanner` / `NightlyOrganizer` / `WakeScheduler` 七路与三道门（周记只走已有 `day_rhythm·morning` 路径）；不做向量召回、TTS、CU、MCP。

## 3. 工程骨架（增量）

```
MangoZCore/
  Package.swift                      + executable product/target `mangozctl`（依赖 MangoZCore）
  Sources/MangoZCore/
    Lookback/                        新增（读模型 + 主权动作 + 打包）
      LookbackFeed.swift             折叠事流：events + ticks → 日 / 组 / 行（带 seq）
      WeeklyReport.swift             周记纯函数：上周统计三行 + 一句 + evidence seqs
      StatusPages.swift              8 个状态页固定文案 + 变量化 + 当前态判定
      CommitmentBoard.swift          承诺墙读模型（open / done / dropped / expired、回执、提醒数）
      PeopleBoard.swift              朋友抽屉读模型（人物卡 + 朋友圈时间线 + 隐藏）
      LookbackConfig.swift           meta.lookback 编解码（weekly / people_hidden / hidden_people）
      LookbackActions.swift          actor：完成 / 放弃 / 改期 / 纠正 / 提权（复用 correction）/ 降权 / 失效 / 软删 / 改偏好
      LedgerRedaction.swift          壳行格式（scrub / export 两类）+ 识别
      Scrubber.swift                 硬删：锁 / .bak / forget(delete) / 换壳 / 重建 / 清快照·blob
      ArchiveBundle.swift            .mangozpack 编解码 + export / import（gzip JSON 单文件）
    Projection/Projector.swift       + `prospect(reschedule)` 折叠；+ config key "lookback" 折 meta；
                                      + 读 API `prospects()` / `facts(about:)` / `armedWakes(prospectiveID:)`
    Wake/WakeScheduler.swift         + 周一清晨周记投递（豁免本次 brief 冷却 / 门 2 / 门 3 / 幂等 / 补发窗口）
                                      + `reconcileSummary`（内存：最近一次补账条数，供状态页）
  Sources/mangozctl/main.swift       新增：参数解析 + scrub / export / import / rebuild；`--home` 默认 AppPaths.defaultRoot
  Tests/MangoZCoreTests/
    LookbackFeedTests.swift · WeeklyReportTests.swift · StatusPagesTests.swift
    CommitmentBoardTests.swift · PeopleBoardTests.swift · LookbackConfigTests.swift
    LookbackActionsTests.swift · ScrubberTests.swift · ArchiveBundleTests.swift
    WakeSchedulerTests.swift（扩周记投递）· GoldenTests / ProjectionTests（扩新事件）
mangoz/
  MView.swift                        layers 按钮点亮 + active 态 + 切叙事层；对话层本体不动
  NarrativeLayerView.swift           新增（加入 mangoz.xcodeproj）：叙事层四段视图
  SettingsView.swift                 +「叙事层」小段（周记开关 / 朋友抽屉 / 隐藏的人 / 导出包…）
  AppModel.swift                     + narrativeOpen / narrativeTab / 叙事层读模型 / 动作方法 / 导出
scripts/gate.sh                      step1 加 `swift build --package-path MangoZCore` → `swift test`
```

纪律沿用 P1 §3：`MangoZCore` 不 import SwiftUI / AppKit；时间 / ID 走 `Clock` / `IDGen`；唯一写入口 `LedgerWriter` + `Projector.apply`；`mangozctl` 不复制业务逻辑，只调 Core 的 `Scrubber` / `ArchiveBundle` / `ProjectionSync`；第三方依赖 0（gzip 复用现有 `Gzip`，导出单文件）。

## 4. 回看：折叠事流（「今天」往下滚就是过去）

### 4.1 数据源与不变量

- 主源：账本事件数组（`LedgerReader.readAll()` 或投影 `events`）；辅源：侧账 ticks（`TickLedger` 只读、坏行跳过）。`LookbackFeed.build(events:ticks:now:timeZone:) -> [FeedDay]` 是**纯函数**：不写账、不写库、不做 I/O（ticks 由调用方读好传入）。
- 空账 → `[]`（UI 给空态「今天还没有过什么」）。只读，无任何写账动作。
- 排序：按 `seq` 升序；按本地日历日（注入 `TimeZone`）切日；日标签：今天 / 昨天 / `M月d日 周X`（如 `12月17日 周四`，本地时区）。

### 4.2 折叠规则（三层：日 / 组 / 行）

- **日**：`FeedDay(day, label, groups)`。
- **沉默心跳组**：来自 ticks 的 `decision ∈ {silent, deferred, expired}` 或 `why ∈ {gate.*, backoff, catchup_merged}` 的连续行，相邻间隔 ≤ 30 min 合一组；标题 `HH:mm–HH:mm  ▸ 心跳 ×N · 全部静默`（单一时刻 `HH:mm  ▸ 心跳 · 静默`）；展开逐行 `HH:mm heartbeat no-op 静默`（ticks 行无 `seq`，若有 `ledger_seq` 可点；展开行标「无 seq」）。
- **对话按轮折叠**：同一 `turn` 的 `user_message` + 中间 `tool_call/tool_result/approval/context_snapshot` + `assistant_message` 合成一行 `HH:mm 你问 "…" → 她回 "…"（seq 12–15）`；摘要各取首 32 字 + `…`（无回复 / 无用户文本时有退化文案：`你问 "…" → 她查了 N 步` / `她主动开口 "…"`）；点开逐行原事件（每条带 `seq`、`type`、`source`、首行原文，再点看全文）。
- **不折叠的后果行**（一事件一行）：`prospect(remind/done/dropped/reschedule)`、`wake(fire/schedule/expired/cancel/result)`、`approval`、`correction`、`forget`（demote/expire/delete）、`tool_result(ok:false)`、`nightly`、`system(rebuild)`、壳行。行文案按事件类型映射（例：`09:05 到期承诺 · 交房租 → 提醒你一次（seq 1831）`、`22:50 定下自定唤醒 · 23:20 看 CI（seq 1839）`、`23:20 自定唤醒触发 · 开口（seq 1842）`）。
- **壳行**（`system(op:"scrub"/"redacted")`）：显示 `hh:mm 已抹除 · 原 seq N`（不显示原文，展开只说「已抹除」），单独成行不进心跳组。
- **周记**：本地周一且该周日账本里有 `assistant_message(kind:"weekly")` → 日顶部一张周记组（`kind: .weekly`，展开是消息原文）；同一周只卡一次。
- **ticks 缺失**：只折主账（`wake` / `decision` / 后果行 / 对话轮）；纯沉默心跳不出现（侧账可丢口径不变），不报错；`ticks` 有但坏行 → 跳过坏行。
- **不变量**：展开任何主账行 = 至少 1 条账本事件原始 `seq`（ticks 行除外）；折叠只合并显示，不删事件；同输入两次构建 `Equatable` 相等。

### 4.3 读模型形状（Core）

```swift
public struct FeedDay: Equatable, Sendable { public var day: String; public var label: String; public var groups: [FeedGroup] }
public struct FeedGroup: Equatable, Sendable {
    public enum Kind: Equatable, Sendable { case heartbeatRun, turn, event, weekly, redacted }
    public var id: String            // 稳定：首事件 seq / tick 首 ts，折叠展开状态用
    public var kind: Kind
    public var timeLabel: String     // "07:30–09:00" 或 "12:10"
    public var headline: String
    public var seqRange: ClosedRange<Int64>?   // ticks-only 组为 nil
    public var rows: [FeedRow]       // 展开后的原始行（全算，UI 只控制显示）
    public var canExpand: Bool
}
public struct FeedRow: Equatable, Sendable {
    public var seq: Int64?           // ticks 行 nil
    public var timeLabel: String
    public var kind: String          // user | assistant | tool_result | prospect | wake | tick | …
    public var text: String          // 首行摘要；原文由 UI 按 seq 查账本
    public var source: String?
}
```
- 点原行：「原文与来源」由 UI 按 `seq` 从事件数组 / `LedgerReader` 取整条事件（`type` / `source` / `ts` / payload 全文，可复制；只读）。
- 长度上限：`headline` / 行 `text` 截 200 字（原文不截）；超长事件全文在原文卡里滚看。

## 5. 承诺卡与朋友抽屉

### 5.1 承诺墙 `CommitmentBoard`

- 数据：`prospects` 表（`id / kind / title / due_at / expire_at / status / remind_count / source_seq / created_seq / closed_seq / updated_seq`）+ 该前瞻的 `wakes`（armed 行 → 「下次自醒 HH:mm」；done / expired / cancelled 不显示）+ 事件时间（`closed_seq` 对应事件 ts 算用时）。
- 分组：
  - **挂着的**（`status == open`）：按 `due_at` 升序（nil 最后；同 due 按 `created_seq` 升序、`id` 升序）；`due_at < now` 标「已逾期」。
  - **已兑现**（`done`）：按 `closed_seq` 降序。
  - **已放弃 / 已过期**（`dropped` / `expired`）：按 `closed_seq` 降序。
- 卡片：标题、kind 标签（`promise` →「她许给你」、`todo` →「你许给自己」、其它原样 chip）、到期 `MM-dd HH:mm`、`已提醒 N 次`、`下次自醒 HH:mm`（有 armed wake 时）、`来源 seq N`（点开原文）、创建日；已兑现：`回执 seq N · 用时 X 分钟`；已放弃：`回执 seq N` + `prospect.dropped` 的 `note`（有则显示）。
- `CommitmentBoard.build(projector:now:timeZone:)` 只读投影；状态以投影 `status` 为准（P4 调度器亦以 `status == open` 为准）。
- 对照 raw 4 规则：01 先确认才挂（P5 不能新建，只能收口已有）；02 到期才叫（`due_at` + 调度器，不改）；03 不催命（只显示 `remind_count`，P5 不新增提醒）；04 完成要有回执（完成动作写 `prospect(done)`，`closed_seq` 即回执，卡上展示）。

### 5.2 朋友抽屉 `PeopleBoard`

- `PeopleBoard.build(projector:config:)`：读 `people`（按 `created_seq` 升序）+ 每人 `facts WHERE about = person.id`（只 `status == 'active'`，按 `source_seq` 降序、`observed_at` 降序、`id` 升序）。
- 人物卡：首字圆标、名字、`rel`、`privacy`（`private` →「私密」chip；`normal` 无）、`N 条`；操作「隐藏这个人」（`LookbackConfig.hidden_people += id`）。
- 点开人物卡 = 他的「朋友圈」：关于他的 fact 时间线（`· 不吃辣（你说过 · seq 921 · 11-02）`）；`origin == inference` 行标「推断」且**不**标「你说过」；`tool_output` 标「查到」；空态「只知道名字，你还没细说」；每行可点开原文 `seq`；行尾菜单可「纠正… / 降权 / 失效 / 删除」（走 §7.2）。
- 边界（`[L §02]`）：不主动加人（`people` 只由 P2 / P6 `relationship.propose` 批准后 `growth(apply)` 写——onboarding 七题不含朋友；P5 无新增入口，不扫通讯录）；不替你跟人说话（无 external 动作）；敏感默认私密（显示 `privacy`，不改）；推断不升格（只展示 `origin`，不改权重 / 状态）。
- 隐藏：`config.people_hidden == true` → 整个抽屉空态「朋友抽屉已隐藏」；`config.hidden_people` 内的人不显示（数据仍在、可恢复）；两者都不是删除。

### 5.3 朋友 / 承诺的边界

- 承诺卡的新建（`prospective.add` 修订工具确认后经 `growth(apply)` 折出；P4 `wake.schedule` 顺手 `prospect(add)`）归 P6 / P4，onboarding 七题不含承诺；P5 只在承诺墙上完成 / 放弃 / 改期 / 批量放弃。
- 人物本身不做改名 / 删卡 UI（P6 的 `relationship.propose` 确认卡管新建人与关系；不提供改名 / 改已有人的隐私入口）；人物事实可以走 §7.2 的纠正 / 降权 / 失效 / 删除。
- `people` 表 `privacy` 列 P2 已建，P5 只读展示；P6 `relationship.propose` 可在新建时定 `privacy`（默认 `normal`），已有人的隐私修改不在 P6（7 工具已锁，无第 8 个入口）。

## 6. 状态页 8 条（`StatusPages`）

固定枚举 `StatusPageKind` 8 值 + 文案（标题 / 正文 / 下一步）+ 变量化 + 当前态判定；逐条对照 raw §03 走查，全部可单测：

| # | kind | 标题 | 正文（定稿） | 下一步 |
|---|---|---|---|---|
| 01 | `noResult` | 查不到 | 我查了 3 个地方，没找到。要我换个说法再试一次，还是先放着？ | 换关键词 / 你去问问别人 / 算了 |
| 02 | `authorizationExpired` | 连接器失效 | 日历的授权过期了，我看不了你的日程。重新连一下？ | 重新连接 · 在此之前不会假装还能查（按钮 P7 接） |
| 03 | `catchUpSummary` | 睡眠回来 | 你不在的 8 小时里，我补了 2 条到期承诺，其余没事。 | 点开看那 2 条；错过的其他心跳不补 |
| 04 | `rejected` | 你说不 | 好，这封邮件不发了。我不会换个说法再问一遍。 | 一条拒绝记录进账；这件事结束 |
| 05 | `cannotDo` | 做不到 | 这件事我没有工具做（没接这个连接器）。想的话，我可以教你怎么连。 | 告诉原因 / 给出能做的替代 |
| 06 | `growthFrozen` | 成长冻结 | 成长已冻结：接下来我只会用现在学会的东西。想解冻随时说。 | 解冻 · 旧记录照常装配（P6 解冻：`growth.freeze(false)` / 状态页 06 卡按钮，`docs/P6-functional-design.md` §6.2 / §9.4） |
| 07 | `quietHours` | 静默时段 | 现在是静默时段（23:30–08:00），我把要说的话留到明早。 | 紧急的只留一条，早上第一条说 |
| 08 | `toolFailed` | 工具失败 | 这一步没做成（日历拒绝了：时间冲突）。没留下副作用，要我换个时间再试？ | 说原因 / 说没留下什么 / 给重试选项 |

- **默认文案常量**：`StatusPages.copy(_ kind:) -> StatusPageCopy { title, body, nextSteps: [String] }`（`nextSteps` 为展示用短句，像「按钮 P7 接 / 解冻工具 P6」这类实现注记不进文案；03 / 08 的默认文案逐字即上表，`nextSteps` 为：01 `["换关键词", "你去问问别人", "算了"]`、02 `["重新连接", "在此之前不会假装还能查"]`、03 `["点开看那 2 条", "错过的其他心跳不补"]`（数量随上下文）、04 `["一条拒绝记录进账", "这件事结束"]`、05 `["告诉原因", "给出能做的替代"]`、06 `["解冻", "旧记录照常装配"]`、07 `["紧急的只留一条，早上第一条说"]`、08 `["说原因", "说没留下什么", "给重试选项"]`；01 / 02 / 05 / 06 / 07 直接取定稿；03 / 04 / 08 带变量：`render(_ kind:, context: StatusPageContext)` 用真实上下文（安静时长、补账条数、失败短因、动作名）替换模板；无上下文回落默认值（默认值即上表逐字）。`StatusPageCopy` 全 `Equatable`，单测逐条断言。
- **当前态**：`StatusPages.liveStates(now:events:reconcileSummary:) -> Set<StatusPageKind>`：
  - `quietHours`：`WakeSchedule.isQuiet(now:timeZone:)`；
  - `growthFrozen`：`RevisionState.isFrozen(events:)`；
  - `rejected`：最近 24h 内存在 `approval` 且 `status == rejected`；
  - `toolFailed`：最近 24h 内存在 `tool_result` 且 `ok == false`；
  - `catchUpSummary`：本次启动 `WakeScheduler.reconcileSummary` 有补账（到期 / 自定 / 心跳合并条数 > 0，内存，不落账）。
  - `noResult` / `authorizationExpired` / `cannotDo` P5 无自动态（只在「状态」页展示文案；P7 接连接器）。
- 文案原则：不假装成功、每页有下一步、错误说人话给原因；「说过没做成的，就是没做成」。
- UI：叙事层「状态」tab = 8 张文案卡（标题 / 正文 / 下一步），命中的卡右上「当前」小 chip。

## 7. 主权四件事

### 7.1 看得见

- 叙事层每行 / 每张卡带 `seq`（事流行、承诺来源 / 回执、朋友 fact 来源）；点击展开「原文与来源」：`type / source / ts / 原文全文`（只读、可复制）。无 seq 的行（ticks）明示「无 seq」。
- 藏起来不等于删掉：`people_hidden` / `hidden_people` 只影响叙事层显示，数据不动（文案写明）。

### 7.2 改得动（`LookbackActions` actor，全部经 `LedgerWriter` + `Projector`）

| 动作 | 写入事件（15 类内） | payload | 投影 / 行为 |
|---|---|---|---|
| 纠正 fact（fact 行菜单「纠正…」） | `correction`（source user） | `target_id = fact.id`, `statement`, `source_seq = 原 fact.source_seq`, `about / topic` 继承 | 旧 fact `superseded`（`superseded_by = 新 seq`）；新 fact `f_<event.seq>`（`origin = user_said`、`weight = 1.0`，FTS 换行）；缺 fact → 报错不写 |
| 提权 / 确认 fact（用户模型卡「提权」/「确认」） | `correction`（最小方案复用；同 `statement`，source user） | 同纠正：`target_id = fact.id`, `statement = 原原文`, `source_seq / about / topic` 继承 | 旧 fact `superseded`；新 fact `f_<event.seq>`（`origin = user_said`、`weight = 1.0`）；推断条确认 = 坐实成你说过的话；已降权条 = 恢复权重；已是 `user_said` 且 `weight >= 0.9` → 幂等零写入；缺 / 非 active → 报错不写 |
| 降权 fact | `forget(demote)` | `ids: [fact.id]` | `weight = 0.3, updated_seq = seq` |
| 失效 fact / episode / procedure | `forget(expire)` | `ids: [id]` | `status = 'expired', updated_seq` |
| 软删（从记忆里删除） | `forget(delete)` | `ids: [id]` | `status = 'deleted'` + 删该 ref 的 FTS 行（P2 已有）；**不动账本原行**（硬删走 §7.4） |
| 完成承诺 | `prospect(done)`（source user） | `id` | `status = done, closed_seq = seq, updated_seq`；对该前瞻 armed 的 wake 先写 `wake(cancel, reason:"prospect_closed")` |
| 放弃承诺 | `prospect(dropped)`（source user） | `id`, `note?` | `status = dropped, closed_seq = seq`；cancel armed wakes（`reason:"prospect_closed"`） |
| 改期 | `prospect(reschedule)`（source user，**P5 新增 op 值**） | `id`, `due_at`, `expire_at?` | 仅 `status == open`：`due_at` 改新值、`expire_at` 若给则改、`updated_seq = seq`；同时 cancel 该前瞻 armed wakes（`reason:"rescheduled"`，下一轮由 `wake.schedule` / 心跳 / 到期路径接管）；非法（无该 open 行 / `due_at` 不合法 / `due_at >= expire_at`）→ 报错且不写任何行 |
| 批量放弃 | 每个 id 一条 `prospect(dropped)`（同一次操作同一 `turn`，便于事流折叠） | 同上 | **先全量校验再逐条写**（任一 id 不存在 / 非 open → 整批拒绝、零写入） |
| 周记开关 / 隐藏朋友抽屉 / 隐藏某人 | `system(op:"config", key:"lookback")` | `value: {weekly: Bool, people_hidden: Bool, hidden_people: [String]}`（canonical JSON；同值不写） | `Projector` → `meta.lookback`（缺省 `{weekly:true, people_hidden:false, hidden_people:[]}`） |

- `prospect(reschedule)` 只给 `ProspectPayload` 的 `op` 加一个新值（不新增 payload 字段；旧解码器忽略未知 op）；`docs/P2-functional-design.md` §5 的 `prospect` 行同步加「`reschedule`（P5）」。
- 每个动作返回 `LookbackActionOutcome { events: [LedgerEvent], refresh: Bool }` 或 `throws LookbackActionError`；App `AppModel` 调完 `refreshFromProjection()` + 刷新叙事层读模型（不关面板、不切回对话、不重开）。
- 不做乐观刷新：等账本 + 投影成功再刷新（账本为真相）；失败 `NSLog` + 界面短提示（不写半条）。

### 7.3 关得掉

- 周记：设置窗「叙事层」开关 → 写 `system(config, key:"lookback")`（`weekly`）；关闭后周一清晨不发，已发的不撤回。
- 朋友抽屉：整个隐藏（`people_hidden: true`）或单个隐藏（`hidden_people += id`）；恢复也写同一条 config；人事实不删。朋友 tab 空态有「去设置里重新显示」提示。
- 承诺：批量放弃（§7.2）；没有「清空全部」一键——勾选后仍需一次确认；放弃 / 完成是写账（可追溯）。
- 恢复入口两处：设置窗「叙事层」段 + 朋友 tab 空态提示（不是只藏在一处）。
- `LookbackConfig` 读写：`LookbackConfig.load(projector:)` / `save(_:via writer:)`（canonical JSON 文本排序键；同值不写新事件）。

### 7.4 硬删 `mangozctl scrub`（`Scrubber`）

```
mangozctl scrub [--home <dir>] [--yes] <seq>...
```
- 缺 `--yes` → 打印将抹除 seq / 摘要并等交互确认（`y`）；`--home` 缺省 `AppPaths.defaultRoot`（其次 `MANGOZ_HOME`）。其余命令同此规则。
- 前置：`prepare(root:)` → `InstanceLock` 抢 `.lock`；抢不到（App 在跑）→ 退出码 2「先退出 MangoZ 再 scrub」，不写任何文件。
- 校验：每个 seq ∈ 账本；拒绝 `system(start/stop/rebuild/scrub/redacted)` 与 `forget` 行（保护审计与壳）；重复 seq 去重；已是壳 → 标 `already` 跳过；全部为壳 / 无目标 → 退出 0 无事。
- 步骤（顺序写死）：
  1. **备份**：受影响卷整卷复制到 `~/.mangoz/backup/scrub-<fileStamp>/ledger-XXXX.jsonl`（先留 `.bak`；stdout 打印路径）。
  2. **派生 id**：读投影 / 事件，收集：`facts.source_seq ∈ targets` 的 fact id + 范围 `[from_seq, to_seq]` 含任一 target 的 episode id + `procedures.source_seq ∈ targets` 的 procedure id；非空 → 追加一条 `forget(op:"delete", ids: [...], source: user)`（无派生跳过）；同时记下目标消息带的 `blob.sha256`。
  3. **换壳**：重写受影响卷（卷内临时文件 + 原子替换）：目标行换成壳行（同一 `seq`、保留 `ts`，其余清空；合法 8 字段信封）：
     ```json
     {"v":1,"seq":1840,"ts":"2026-12-21T10:00:00+08:00","turn":null,"type":"system","source":"system","origin_seq":null,"payload":{"op":"scrub","detail":"redacted"}}
     ```
     非目标行逐字节不变（按原行字符串替换目标下标，不重编码其它行；不重新编号卷）。
  4. **清投影 / FTS**：把 `db/mangoz.sqlite`（+ `-wal` / `-shm`）移入本次 `backup/scrub-<stamp>/` → 用 `ProjectionSync` 从重写后的账本全量重建一次（`meta.last_seq` 正确，`recall_fts` 无被抹行；`forget(delete)` 照常折 `deleted` + 删 FTS）。
  5. **清快照**：`snapshots/*.json.gz` 逐份解压：内容含任一被抹行原文本（按字符串包含）或被抹 `assistant_message.ctx_hash` 对应文件 → 删除；坏文件跳过并记日志。
  6. **清 blob**：目标带 blob 且账本其余行不再引用同一 sha256 → 删 `blobs/<sha>`（仍被引用则保留）。
  7. **报告**：stdout 打印 `scrubbed: N · derived forget: M · snapshots removed: K · blobs removed: B · backup: <path>`；退出 0。
- **seq 空号保留**：壳占原 seq，不重排、不回填；`LedgerWriter` 下次从 `max(seq)+1` 继续（壳是合法信封，自然计入 max）。
- **幂等**：重复 scrub 同一 seq → `already` 跳过，不重复写 forget / 快照。
- **已知边界（写清）**：只抹点名 seq 的原行 + 派生的 `forget(delete)` 投影态；派生事件（如 `episode` / `growth` 事件 payload 里复述过原内容的）若不点名 scrub 仍留在账本——要一并抹就把它们的 seq 也列上（不做 `--cascade` 自动扩散，避免多删）。
- 并发：全程持 `InstanceLock`；结束释放。CLI 失败一律非 0 退出 + 人话原因。

### 7.5 带得走：导出 / 导回（`ArchiveBundle`）

```
mangozctl export [--home <dir>] --out <file.mangozpack> [--without-people] [--without-prospects] [--with-blobs]
mangozctl import [--home <dir>] --in <file.mangozpack> [--force]
```
- 格式：单文件 gzip JSON（复用 `Gzip`）：
  ```json
  {"format":"mangoz-export","version":1,"exported_at":"2026-12-21T10:00:00+08:00",
   "options":{"people":true,"prospects":true,"blobs":false},
   "volumes":[{"name":"ledger-0001.jsonl","lines":["<原行>", "..."]}],
   "blobs":{"<sha256>":"<base64>"}}
  ```
  `lines` 存原始 JSON 行文本（无 `\n`）；`options` 记录实际选项；`blobs` 缺省为 `{}`；版本不带则拒绝；`format` 不符拒绝。
- **export**：只读快照（不抢锁）；读全部卷原始行；`--without-people` → 把 `growth(op:"apply", tool:"relationship.propose")` 与 `about` 为人物 id（`p_` 前缀）的 `correction` 行换壳（`system(op:"redacted", detail:"export:without_people")`）；`--without-prospects` → 把 `prospect` 与 `wake` 行换壳（`detail:"export:without_prospects"`）；其余行逐字节原样。默认 `people=true, prospects=true, blobs=false`；`--with-blobs` 把账本引用到的 `blobs/<sha>` 读入 base64（缺失跳过并记 `missing_blobs`）。`--out` 写文件（`.atomic`）。
- **import**：抢 `InstanceLock`；目标 root 的 `ledger/` 必须无卷（或不存在），否则退出 2「目标不是空目录（--force 才会覆盖）」；`--force` 先把已有 `ledger/ db/ snapshots/ blobs/` 移入 `backup/import-<stamp>/`；校验 `format` / `version` / 每行可解码信封；按卷名写回；`blobs` 写回 `blobs/`（校验 sha256 与 base64）；删旧 `db/mangoz.sqlite` → `ProjectionSync` 全量重建；**不追加新事件**（导入即还原，账本字节与导出时一致）；stdout 报告 `volumes / events / blobs / rebuilt`。
- **roundtrip 口径**：默认导出 → 新 home 导入 → 卷字节 `==`、重建投影 `tableDump` 逐表 `==`。`--without-prospects` 版：prospect / wake 行成壳、其余行字节不变、导入后 `prospects` 与 `wakes` 表空。`--without-people` 版：对应行成壳、`people` 表空、关于人物的 fact 不出。`--with-blobs` 还原字节；默认包 `blobs` 为空。目标非空拒绝；`--force` 旧数据进 backup；坏 format / version / 坏行拒绝且目标不写。
- **安全边界**：导出包明文（不加密、不含 Keychain、不含 `backup/`）；要加密不在 P5（写进 README 已知限制）。

## 8. 事件、payload 与投影（schema 保持 v4）

### 8.1 P5 落地的写入（不新增事件类型、不升 schema）

| type | 新 op / 新值 | source | payload | 折到 |
|---|---|---|---|---|
| `prospect` | `op:"reschedule"`（新值） | user / assistant | 沿用 `ProspectPayload {op, id, kind?, title?, due_at, expire_at?, note?}`（不加字段） | `prospects.due_at / expire_at / updated_seq`（仅 open 行） |
| `system` | `op:"config", key:"lookback"` | system | `value: {weekly, people_hidden, hidden_people}` | `meta.lookback`（canonical JSON 文本；缺省按默认） |
| `system` | `op:"scrub"` / `op:"redacted"`（壳行；后者只出现在导出包里，导入后成为系统行） | system | `{op, detail}` | 只进 `events`（不折表、不建记录） |
| `assistant_message` | `kind:"weekly"`（新值） | assistant | 现有 `AssistantMessagePayload`（`text / kind / ctx_hash:"" / usage:null / grounding:{recall_seqs:[], evidence_seqs:[…]}`） | `messages`（`kind` 列已有；FTS 照常入、`evidence=false`） |
| `forget` | `op:"demote" \| "expire" \| "delete"`（P2 已定义，P5 起 UI / CLI 真正写） | user | 同 P2 `ForgetPayload` | 同 P2 投影 |
| `correction` | 无新增（P2 已定义，P5 起 UI 写） | user | 同 P2 `CorrectionPayload` | 同 P2 投影 |
| `wake` | `op:"cancel"`（P4 已定义；P5 收口 / 改期时写，`reason:"prospect_closed" / "rescheduled"`） | user | 同 P4 `WakePayload` | `wakes.status = 'cancelled'` |

### 8.2 投影：schema 仍 `currentVersion = 4`

- 不加表、不加列、不升 `meta.schema_version`；`meta` 只多一个键 `lookback`（由 `system(config, key:"lookback")` 折入，缺省读 `LookbackConfig.default`，非法值忽略——与 `models / image / workspace` 同一写法）。
- `Projector.applyProspect` 新分支：`case "reschedule"` → `UPDATE prospects SET due_at = ?, expire_at = COALESCE(?, expire_at), updated_seq = ? WHERE id = ? AND status = 'open'`；行不在 / 已关闭 → 忽略（不出孤儿）。
- 读 API（只读、锁内；不改「只吃事件」）：`ProjectedProspect`（`id / kind / title / dueAt / expireAt / status / remindCount / sourceSeq / createdSeq / closedSeq / updatedSeq`）+ `projector.prospects()`（全量、上层排序）+ `projector.facts(about:)`（事实行）+ `projector.armedWakes(prospectiveID:)`（用于改期 / 收口取消 armed 唤醒与承诺卡「下次自醒」）；P5.2 实际另补 `projector.people()`（`ProjectedPerson`，朋友抽屉）与 `projector.events()`（`ProjectedEvent` 只读行：承诺卡回执用时 / 放弃备注取 ts 与 payload，不重读账本）。
- `GoldenTests` 扩事件集：`prospect(reschedule)`、`system(config lookback)`、`assistant_message(kind:"weekly")`、`wake(cancel)`；逐步 apply == 整库 rebuild 逐表相等（旧金测不变）；旧 v4 库直接打开（不迁移、不拒绝）。
- 壳行在投影里只是 `events` 一行 `system(op:"scrub"/"redacted")`；`Projector.rebuild` 重放时同样跳过原内容（原行已不在账本）。

## 9. 上下文、回合与交互（P5 增量）

### 9.1 M 叙事层（第二层，不新开窗；P5.7 初版 → P5.8 八页签改版）

- **对齐原始原型头部**：叙事层替换 M 对话层的整个视图（仍不新开窗、保留底栏）：左 `‹` 返回对话层（tooltip「返回今天」）、标题「她记得的你」、副标题「Self-Narrative · 第二层 · 可续写 可修订」、右导出图标（打开导出包保存面板，复用 `exportArchive`）；底部小字 `ESC 回对话 · 原文都在 ~/.mangoz/ledger`。`ESC` / 返回箭头回对话层（不收起面板）；面板缩回 / 重开回到对话层（不记状态）。
- **八页签 & 高频排序**：顶部横向可滑动页签条（隐藏滚动条，胶囊选中态沿用 `ZTheme.green` / `greenSoft`），按高频在前排列：
  `今天` · `承诺` · `朋友` · `状态` · `用户模型` · `情景` · `程序` · `工作`
  - 默认完整露出前 4 个高频页签，超出视口宽度的后 4 个隐藏；
  - 溢出时最右侧显示小三角按钮（`▸`，约 22 pt 轨道）：点一下页签条向右滑一屏/下一组露出隐藏页签；滚到末端后按钮翻为 `◂`，再点滑回开头；页签条本身可横向拖动；选中隐藏页签或切换段时自动滚到可见；未溢出不显示三角；
  - **合并决策**：原「前瞻」并入「承诺」（同一 `prospects` + `wakes` 与全部操作，不再单设「前瞻」页签）；原「原始档案」并入「今天」（折叠事流 + 档案概览，不再单设「原始档案」页签）。页签总数 = 8。
- **今天**（= 原「今天」+「原始档案」）：保留折叠事流（按日 / 组折叠、点开逐行带 seq、原文卡 `type / source / ts / payload` 可复制、周记组琥珀边、空态「今天还没有过什么」，默认滚动贴底）并加一条档案概览：`账本 N 卷 · 最后 seq M · 路径 ~/.mangoz/ledger`；保留原型语义：可带走（导出图标 / 设置窗导出包）、可删除（`mangozctl scrub` 硬删写壳留痕、不改旧行）。侧账 `ticks.jsonl` 只属于 `今天` 折叠流，不计入账本卷数。
- **承诺**（= 原「承诺」+「前瞻」）：三组标题（挂着的 N / 已兑现 N / 已放弃 N）+ 卡片（标题 / kind 标签 / 逾期 / 到期 / 已提醒 N 次 / 下次自醒 / 来源 seq / 回执 seq·用时 / 放弃备注）；open 卡按钮「完成」「放弃」（确认）「改期…」（1 小时后 / 今晚 21:00 / 明早 09:00 / 自定义 HH:mm）；顶部「管理」→ 勾选 → 批量放弃（确认）；操作写 `prospect(done|dropped|reschedule)` + cancel armed wakes（§7.2 不变）。
- **朋友**：保持 P5.2 朋友抽屉：人物卡列表（首字圆标 / 名字 / rel / `私密` chip / `N 条` / 行尾 `…` 隐藏这个人）；点开人物 = 时间线（事实句 + 你说过/推断/查到 标签 + seq + 观察日，行尾 `…` 菜单 纠正… / 降权 / 失效 / 删除确认）；`people_hidden` 空态「朋友抽屉已隐藏」+「去设置里重新显示」；空事实「只知道名字，你还没细说」。
- **状态**：保持 P5.6 8 张状态文案卡（标题 / 正文 / 下一步）+ 实时态右上「当前」chip（静默时段 / 成长冻结 / 24h 内拒绝 / 24h 内工具失败 / 本次启动合盖补账）；无自动态的不显示 chip。
- **用户模型**（新；对齐原型）：小标题「她眼中的你」/ 副标「核心层 · 带来源 / 置信度」；数据 = `facts(about: "self")` 的 active 行，按 `source_seq DESC, observed_at DESC, id ASC`；卡面：
  - 正文 `statement`；meta 行 `来源 · MM-dd seq N` · `置信度 高 / 中 / 低` · 有效期标签；
  - 置信度由 `weight` 推导：`≥ 0.9` 高、`≥ 0.5` 中、否则低；有效期标签由 `origin / weight` 推导：`weight < 0.5` →「已降权」、`inference` →「推断 · 待确认」、`user_said` 且高权重 →「长期有效」、其它 →「持续观察」；推断条被降权时显示「推断 · 已降权」（不丢 `inference` 来源）；**不新增 schema 字段 / 不迁移**（schema 无 expires_at / confidence 列）；
  - 操作直接铺在卡上：`纠正`（展开输入改 statement → `correction`）、`提权 / 确认`（`weight < 0.9 || origin != user_said` 时显示：仅「推断 · 待确认」条按钮叫「确认」，已降权 / 其它条叫「提权」，点击先出面板内确认卡（「确认这条推断？」/「提权这条记忆？」），确认后写同原文 `correction` → 新 fact `user_said` 1.0、旧条 `superseded`）、`降权`（确认 → `forget(demote)`）、`删除`（确认 → `forget(delete)`，文案说明只删记忆原文仍在账本）；复用 `LookbackActions` 与 `performLookback`；推断条被降权后标签显示「推断 · 已降权」（不把 `inference` 来源吃掉）；
  - 空态「还没形成关于你的画像」；页脚「每条都带来源、置信度、有效期；改的是叙事投影，原始档案只追加。」（数据要等 P6 确认 `growth(apply)` 才出现——`user_model.propose` 确认卡 / 夜间待审面板接受；P5 只读展示 + 动作；`docs/P6-functional-design.md` §5–§6）。
- **情景**（新）：小标题「情景记忆」/ 副标「带时间 · 衰减快」；数据 = `Projector.episodes()`（`episodes` 表 `status='active'`，按 `created_seq DESC, id ASC`）；行 = 日期 `MM-dd` + 标题 `title` + meta `src seq from–to`（`from == to` 单个 seq）；点行展开 `body` 摘要；空态「还没有情景摘要（夜间整理后出现）」；页脚「事件原样留在原始档案；这里只放带时间、地点、人物的回忆。」（只读，当前无 UI 操作）。
- **程序**（新）：小标题「程序记忆」/ 副标「做事的方式 · 改前确认 · 可回滚」；数据 = `Projector.procedures()`（`procedures` 表 `status='active'`，按 `updated_seq DESC, id ASC`）；行 = `name` + `when_to_use` 说明 + 步骤（`steps` 字符串数组逐条 mono）；空态「还没有提炼出做事程序」；页脚「从反复成功的协作里提炼；自然语言改不动的习惯，才叫程序记忆。」（只读；写入仍归 P6 `procedural.learn` 经 `growth(apply)`，`docs/P6-functional-design.md` §5.3 apply）。
- **工作**（新）：小标题「工作记忆」/ 副标「工作台 · 用完即清」；只展示内存态（不落表、无跨重启历史）：
  - 「当前任务」= 正在写的回合（`liveActivity` / `liveTurnID`）：最后一条 user 文本摘要 + `思考 N 次 · 工具调用 M 次` + 有未决审批卡时标「等你确认」；无则空态「现在没有在做的事」；
  - 「刚刚」= 最近一条回合账单 `TurnBill`（`feedItems` 中最后一个 `.bill`）：`思考 N 次 · 工具调用 M 次 · 失败 K`（无账单不显示）；
  - 页脚「工作台不是长期层：任务结束就清空，只有值得留的才投影进叙事。」
- 视图拆在 `mangoz/NarrativeLayerView.swift`（头部 / 页签条 / 八页）与 Core `Lookback/NarrativeLayers.swift`（`UserModelBoard` / `EpisodesBoard` / `ProceduresBoard`）+ `Projector.episodes() / procedures()`；不发系统通知 / 不改角标 / 不响铃 / 不新开窗（除导出保存面板）。
- **手测数据注入（仅 DEBUG，P5.8 验收用，不属于正常能力 / P6）**：`MANGOZ_SEED_NARRATIVE=1` 启动时 `NarrativeDemoSeed.seed` 以真实账本事件写进当前数据根（默认 `~/.mangoz`，幂等：示例程序 `查日志三步` 已存在即跳过）——用户模型 5 条（长期有效 ×2 / 持续观察 ×1 / 已降权 ×2，含推断与显式降权）、朋友 2 人（阿哲 3 条事实、小满私密 2 条）、承诺 4 条（挂起 2 含 1 逾期 / 已兑现 1 / 已放弃 1 带备注）、程序 2 条、情景 2 条（昨天 + 今天）；只用于把八页签数据态填满供实机点验。

### 9.2 周记投递（`WakeScheduler`，不调模型）

- 触发点：`handleMorning`（P4.6 `day_rhythm·morning` 处理）在 08:00 那次唤醒内：① 原清晨简报逻辑（`morningItems` 非空 → `runWake(kind:"brief")`）；② 周记尝试（仅本地周一）：`weeklyCandidate(now:)`。
- `weeklyCandidate`：`LookbackConfig.from(projector).weekly == true`；本周（本地周一 00:00 起）无 `assistant_message(kind:"weekly")`；上周区间 `[上周一 00:00, 本周一 00:00)` 有业务事件（除 `system` / `nightly` / `context_snapshot` 外）；`WeeklyReport.compose(events:now:timeZone:)` 非 nil。
- 门 2：沿用 `WakeGate.canSpeak(now:timeZone:lastChatAt:budget:userBusy:isMorningBrief:)`，**豁免**「本次醒来刚发出的 brief」造成的 `lastChatAt`（同一次醒来内顺序发 brief → 周记不算刚聊过）；其余（静默 / 用户忙 / 当日 `proactive_speak` 预算 3 / `isMorningBrief:false`）照常。未过 → 侧账 `silent` / `deferred` + `why`（不发消息），周一当天 08:30–23:00 的心跳格可再试（`weeklyPending` 内存标记，仅周一当天；过 23:00 不再补，周记过期，周二起不发）。
- 门 3：`WakeGate.evidence(evidenceSeqs: report.evidenceSeqs, allowedSeqs: 上周账本 seq 集)`；不过 → 侧账 `silent(no_source)`，不写消息。
- 通过 → 写 `assistant_message(kind:"weekly", text: report.text, ctx_hash: "", usage: nil, turn: 新 turn, grounding: {recall_seqs: [], evidence_seqs: report.evidenceSeqs})`；`UsageMeter.record("proactive_speak")`（**不**记 `morning_brief`）；侧账 `kind:.dayRhythmMorning, decision:.acted, why:"weekly.sent", ledger_seq: 消息 seq`；`pumpAfterWake` 刷新 UI（M 对话流按普通 AI 气泡显示；S `lastReply` 若为最后一条同步）。
- `WeeklyReport.compose(events:now:timeZone:) -> WeeklyReport?` 纯函数（无模型、无随机）：
  - 统计上周（本地周一 00:00–本周一 00:00）：`turns`（`user_message` 条数）、`actions`（`tool_result(ok)` 条数）、`proactive`（`assistant_message(kind: proactive|brief|weekly)` 条数）、`mistakes`（`correction` 条数 + 上周 `nightly(ok)` 的 `audit.unsupported` 合计）、`fixed`（`correction` + `growth(apply)` 条数）、`promisesDone`（`prospect(done)` 条数）。
  - 文案固定模板（单测逐字）：`上周：聊了 N 轮，做了 M 件，主动开口 K 次。` / `认错 X 次，修正 Y 次，兑现承诺 Z 条。` / `这周我学到的事：<一句>`（取上周最后一条 `growth(apply)` 的摘要：`style.note → args.note` / `procedural.learn → args.name` / `user_model.propose → args.statement` / `relationship.propose → args.name`；无则取上周最后一条 `episode.title`；再无则省略该行）。
  - 空周（业务事件 0）→ nil，不发。`evidenceSeqs`：从统计涉及的事件里按 seq 取最多 8 个（`user_message` → `tool_result(ok)` → `correction` → `growth(apply)` → `prospect(done)` 依次补到 8 或取完），全在账本内。
- 周一到周日口径：上周 = 上周一 00:00（含）至本周一 00:00（不含）；本地时区注入。
- 若周一 08:00 `morningItems` 为空（原本会写 `gate.empty_brief` 侧账）但周记候选命中 → 该次走 `handleMorning` 的周记分支，侧账只记一条 `acted`（不双写）；两者都无 → 仍记 `gate.empty_brief`。

### 9.3 设置窗「叙事层」段

- 三个开关（同一串控件，改动即写 `system(config, key:"lookback")`）：`周记（周一早一条）`（`weekly`）、`朋友抽屉`（`people_hidden` 的反向显示）、`隐藏的人`（列出 `hidden_people`，每条 × 移除）。
- `导出包…` 按钮 → `NSSavePanel`（默认名 `MangoZ-export-<yyyyMMdd>.mangozpack`）→ `ArchiveBundle.export(...)`（默认带朋友与承诺、不带 blobs；旁边一个 `带图片 blobs` 小勾选）；导出中显示「导出中…」；结果短提示成功 / 失败原因。
- 底部小字：`导入：mangozctl import --in <包>` / `硬删：mangozctl scrub <seq>…`（等宽，可复制；P5 只给命令，不做 App 内一键 scrub / import）。
- 设置窗仍是一屏，不新开窗（保存面板除外）。

### 9.4 调试 / 手测钩子

- 沿用：`MANGOZ_HOME`（隔离数据目录；CLI 同样生效，`--home` 优先）、`MANGOZ_SHOW_M=1`、`MANGOZ_CLOCK_OFFSET`、`MANGOZ_WAKE_TICK=1`、`MANGOZ_RUN_NIGHTLY=1`。
- 新增（仅 DEBUG）：`MANGOZ_SHOW_NARRATIVE=1`（启动直开叙事层）；`MANGOZ_NARRATIVE_TAB=today|commitments|people|states|user_model|episodes|procedures|work`（启动落某页，P5.8 扩后四个）；`MANGOZ_SEED_NARRATIVE=1`（启动写入示例 用户模型 / 朋友 / 承诺 / 程序 / 情景，写当前数据根默认 `~/.mangoz`，幂等）。
- `mangozctl` 路径规则：`--home <dir>` > 环境 `MANGOZ_HOME` > `~/.mangoz`。

## 10. 分步与状态

| 步 | 内容 | 状态 |
|---|---|---|
| P5.1 | 读模型纯函数：`LookbackFeed`（日 / 组 / 折叠 / 展开行 / ticks 缺省 / 壳行）、`WeeklyReport`（统计 + 模板 + evidence + 空周）、`StatusPages`（8 条固定文案 + 变量版 + 实时态）；`LookbackFeedTests` / `WeeklyReportTests` / `StatusPagesTests`（先红后绿） | ✅ 2026-12-21（`Lookback/LookbackFeed.swift` · `WeeklyReport.swift` · `StatusPages.swift`；`LookbackFeedTests` 13 + `WeeklyReportTests` 7 + `StatusPagesTests` 11 = 31 例绿 · 全量 `./scripts/gate.sh` **GATE GREEN** 488 cases +1 skipped，xcodebuild warnings=0；先红：测试先落 → 缺 `StatusPageKind` / `LookbackFeed` 等类型编译失败；首轮实现后 3 失败——① `acted` tick 带 `gate.all_pass` 被误判进沉默组（`isSilentNoise` 先排除 `acted/open/nightly`）② 壳行测试夹具混入正常 user 消息（改夹具为正常一轮 + 壳行）→ 还原即绿） |
| P5.2 | 关系读模型：`CommitmentBoard`、`PeopleBoard`、`LookbackConfig`（默认 / canonical / `meta.lookback` 编解码）、`Projector` 读 API（`prospects()` / `facts(about:)` / `armedWakes(prospectiveID:)`）+ `CommitmentBoardTests` / `PeopleBoardTests` / `LookbackConfigTests` | ✅ 2026-12-21（`Lookback/LookbackConfig.swift` · `CommitmentBoard.swift` · `PeopleBoard.swift`；`Projector` 增 `ProjectedProspect` / `ProjectedFact` / `ProjectedPerson` / `ProjectedEvent` + `prospects()` / `facts(about:)` / `people()` / `armedWakes(prospectiveID:)` / `events()`；`LookbackConfigTests` 8 + `CommitmentBoardTests` 12 + `PeopleBoardTests` 13 = 33 例绿 · 全量 `./scripts/gate.sh` **GATE GREEN** 521 cases，xcodebuild warnings=0；先红：类型缺失编译失败；首轮实现后 2 失败——夹具里多条同 `about` 同 `topic` 的 `correction` 按既有投影语义互相覆盖（改测试夹具为不同 topic，实现不改）；`prospect(reschedule)` 后的排序变化留 P5.3 投影分支落地后补测） |
| P5.3 | 主权写入：`LookbackActions`（纠正 / 降权 / 失效 / 软删 / done / dropped / reschedule + cancel armed wakes / 批量放弃 / config）、`Projector` 加 `prospect(reschedule)` 与 config `lookback` 折 `meta`、`LookbackActionsTests` + Golden / 旧 v4 兼容 | ✅ 2026-12-21（`Lookback/LookbackActions.swift`；`LookbackConfig.save(_:via:projector:)`；`Projector` 增 `prospect(reschedule)` 分支、system `config(key:"lookback") → meta.lookback`、`fact(id:)` / `memoryTargetExists(id:)`；`LookbackActionsTests` 13 + `CommitmentBoardTests` +1（改期后排序）+ `LookbackConfigTests` +1（同值不写 / 异值一条）= 15 例绿 · 全量 `./scripts/gate.sh` **GATE GREEN** 536 cases passed（537 含 1 skipped），xcodebuild warnings=0；先红：缺 `LookbackActions` 编译失败；先红后两处测试自身问题——① actor 属性 `nextSequence` 不能直接进 `XCTAssertEqual` autoclosure（先取出局部变量）② `WakePayload(json:).id` 误读 prospect 事件（按 type 过滤）→ 改测试） |
| P5.4 | 硬删：`LedgerRedaction`（壳格式 + 识别）、`Scrubber`（锁 / `.bak` / 派生 `forget(delete)` / 换壳 / 重建投影 / 清 snapshots·blobs）、`Package.swift` + `Sources/mangozctl/main.swift`（`scrub`）、`ScrubberTests` | ✅ 2026-12-21（`Lookback/LedgerRedaction.swift` · `Scrubber.swift`；`Package.swift` 加 `mangozctl` 可执行目标 + `Sources/mangozctl/main.swift`：`scrub [--home] [--yes] <seq>…`（锁被占退出 2、非法 seq 退出 1、交互确认、`already` 幂等、报告行）；`ScrubberTests` 11 例绿 · 全量 `./scripts/gate.sh` **GATE GREEN** 547 cases passed（548 含 1 skipped），xcodebuild warnings=0；首轮失败 7 处均为测试夹具问题——① 已是壳的 `system(op:"scrub")` 按设计走 `already` 而不报 protected（测试改断言）② 备份目录辅助把 `db/` 子目录也数进去（滤目录）③ 快照匹配的是「被抹行原文本」整句（改夹具内容）；CLI 手冒烟：scrub → 壳行 + 报告，第二次 `already` 退出 0，scrub 审计行退出 1） |
| P5.5 | 导出 / 导回：`ArchiveBundle`（`.mangozpack` 编解码 / 选项剥离 / gzip / 空目录 import）、`mangozctl export·import`（+ `rebuild`）、`ArchiveBundleTests`（roundtrip 字节 + 投影逐表相等 / 选项 / 坏包 / 非空拒绝） | ✅ 2026-12-21（`Lookback/ArchiveBundle.swift`：`ArchiveOptions` / `ArchiveVolume` / `ArchiveBundle` / `ArchiveError`（`unsupportedFormat` / `unsupportedVersion` / `badLine` / `invalidVolumeName` / `blobVerifyFailed` / `targetNotEmpty` / `notArchive`）/ `ExportReport` / `ImportReport`；`encode` 只编码（键排序 JSON + `Gzip`），校验集中在 `decode`（gzip / JSON / format / version / 卷名 / 每行信封 / blob base64+sha256）；`export` 只读不抢锁，按选项把 `relationship.propose` + `about:p_` 的 `correction` / `prospect` + `wake` 换壳 `redacted`（`export:without_people` / `export:without_prospects`），坏行不入包，`--with-blobs` 读账本引用 blob、缺失记 `missing_blobs`；`importArchive` 先校验再抢锁，目标 `ledger/` 非空拒绝（`--force` 旧 `ledger/db/snapshots/blobs` 移入 `backup/import-<stamp>/`），写回卷与 blobs、删旧库后 `ProjectionSync.catchUp` 全量重建、不追加新事件；`mangozctl` 加 `export` / `import`（退出码 2：锁被占 / 目标非空）/ `rebuild`；`ArchiveBundleTests` 11 例绿 · 全量 `./scripts/gate.sh` **GATE GREEN** 555 cases passed（556 含 1 skipped），xcodebuild warnings=0；CLI 手冒烟：export → import → 卷字节一致、rebuild 追加 `system(op:"rebuild", detail:"manual")`） |
| P5.6 | 周记投递：`WakeScheduler.handleMorning` 加周记（豁免本次 brief 冷却 / 门 2 / 门 3 evidence / 周一补发到 23:00 / 周一当天幂等）、`reconcileSummary` 内存摘要、`WeeklyDeliveryTests`（扩 `WakeSchedulerTests`）；`StatusPages.liveStates` 接线 `reconcileSummary` | ✅ 2026-12-21（`WakeScheduler.swift`：`handleMorning` 拆 `deliverMorningBrief` + 周一 `weeklyCandidate`（本地周一 / `meta.lookback.weekly` / 本周无 `weekly` / `WeeklyReport.compose` 非 nil）→ `attemptWeekly` / `deliverWeekly`（门 2 豁免本次醒来刚发 brief 造成的 `lastChatAt`、门 3 `evidence ⊆ 上周账本 seq 集`、写 `assistant_message(kind:"weekly", ctx_hash:"", usage:nil, grounding:{recall_seqs:[], evidence_seqs})`、`UsageMeter.record("proactive_speak")` 不记 `morning_brief`、侧账 `dayRhythmMorning/acted/why:"weekly.sent"/ledger_seq`）；`morningItems` 空 + 周记命中 → 只 1 条 `acted`（不双写 `gate.empty_brief`）；`weeklyPending` 内存标记：门 2 延后（`gate.recent_chat` / `gate.budget` 等）在周一 08:30–23:00 心跳格补投、过 23:00 / 周二起 `weeklyPending = false` 不补；`budgetSnapshot` 计入 `weekly`；`reconcile` 先算 `reconcileSummary`（离开 ≥1h 的到场摘要：`absenceHours / duePromises / otherCount`，内存、不落账）；`WakeSchedulerTests` 扩 7 例（周一 08:00 一条 + grounding + 侧账单行 + 不调模型 + 08:30/09:00 幂等；空周 / `weekly:false` / 非周一 / 周二不补；07:30 刚聊 → 09:00 补投；08:00 brief + 周记同醒双发；预算满 → 延后且 23:00 过期不补周二；门 3 `999_999` → `silent(no_source)` 零消息）· 全量 `./scripts/gate.sh` **GATE GREEN** 562 cases passed（563 含 1 skipped），xcodebuild warnings=0） |
| P5.7 | UI 与收尾：`NarrativeLayerView` 四段 + `MView` layers 点亮切换、`AppModel` 叙事层状态 / 读模型 / 动作 / 导出、`SettingsView`「叙事层」段、`gate.sh` step1 加 `swift build`、README + P1 / P2 / P4 口径同步、手测清单；`./scripts/gate.sh` GREEN | ✅ 2026-12-21（`mangoz/NarrativeLayerView.swift`：`今天`（日 / 组折叠、行点开原文卡 seq / type / source / ts / payload / 复制、周记组琥珀边）/ `承诺`（挂着的 / 已兑现 / 已放弃三组 + 完成 / 放弃确认 / 改期菜单 1 小时后·今晚 21:00·明早 09:00·自定义 HH:mm + 管理批量放弃）/ `朋友`（列表 + 详情时间线 + `…` 纠正 / 降权 / 失效 / 删除确认 + 行尾隐藏这个人 + `people_hidden` 空态）/ `状态`（8 卡 + `当前` chip 实时态）+ 底部 `ESC 回对话 · 原文都在 ~/.mangoz/ledger`；`AppModel` 加 `NarrativeTab`、叙事层状态 / `refreshNarrative` / `performLookback` / 动作 / `LookbackConfig` 保存 / `exportArchive`；`MView` layers 按钮点亮切层，`PanelController` ESC 先回对话层并复位，`AppDelegate` DEBUG `MANGOZ_SHOW_NARRATIVE` / `MANGOZ_NARRATIVE_TAB` 钩子；`SettingsView`「叙事层」段（周记开关 / 朋友抽屉开关 / 隐藏的人 × / 导出包 NSSavePanel + 带图片 blobs + 命令行提示）；`project.pbxproj` 纳入 `NarrativeLayerView.swift`；`gate.sh` step1 加 `swift build --package-path MangoZCore`（含 sandbox 降级重试）；`./scripts/gate.sh` **GATE GREEN** 562 cases passed（563 含 1 skipped），xcodebuild warnings=0；首轮失败 1 处：`performLookback` 的 `body` 闭包需 `@escaping`，修正后全绿） |
| P5.8 | 叙事层八页签改版（对齐 raw 原型）：头部「她记得的你」+ 返回 / 导出、八页签高频前四（今天 / 承诺 / 朋友 / 状态）+ 右侧小三角滑出后四（用户模型 / 情景 / 程序 / 工作）；前瞻并入承诺、原始档案并入今天（折叠流 + 档案概览）；Core 增 `Projector.episodes()/procedures()` 与 `UserModelBoard / EpisodesBoard / ProceduresBoard` + `NarrativeLayersTests`；`NarrativeLayerView` / `AppModel` / `AppDelegate` debug tab / 文档 / 门禁 | ✅ 2026-12-21（`Lookback/NarrativeLayers.swift`：`UserModelFactRow` / `UserModelBoard`（置信度 `weight ≥0.9 高 / ≥0.5 中 / 否则低`、有效期 `weight <0.5 已降权 / inference 推断·待确认 / user_said 高权重 长期有效 / 其它 持续观察`、来源 `来源 · MM-dd seq N`）/ `EpisodesBoard`（active、`created_seq DESC`、`MM-dd`、`src seq from–to` 相等单个）/ `ProceduresBoard`（active、`updated_seq DESC`、steps JSON 数组解析回退原文）/ `ArchiveOverview`（`EventLog.volumeIndexes()` 只数 `ledger-XXXX.jsonl`、`ticks.jsonl` 不计、路径家目录缩写 `~`）；`Projector` 增 `ProjectedEpisode` / `ProjectedProcedure` 与 `episodes()` / `procedures()`；`NarrativeLayersTests` 9 例绿；`mangoz/NarrativeLayerView.swift` 重写为头部（`‹` 返回 + 标题「她记得的你」+ 副标 + 导出图标复用 `ExportPanel`）+ 横向可滑页签条（内容 / 视口宽 + 偏移测量，溢出显 22pt `▸/◂` 三角点按 `scrollTo` 末尾 / 开头，切页签自动滚到可见，未溢出隐藏）+ 八页（今天顶部档案概览 `账本 N 卷 · 最后 seq M · 路径` + 折叠流；承诺 / 朋友 / 状态沿用；用户模型卡 来源 · 置信度 · 有效期 + 纠正 / 降权 / 删除确认；情景行点击展开 body；程序卡 name / when_to_use / steps；工作「当前任务」+「刚刚」账单内存态）；`AppModel` 扩 `NarrativeTab` 八值（rawValue `today/commitments/people/states/user_model/episodes/procedures/work`）与三读模型 + `archiveOverview`；`SettingsView` 抽 `ExportPanel.chooseDestination` 共用保存面板；`Icons` 增 `export`；`AppDelegate` `MANGOZ_NARRATIVE_TAB` 八值；`./scripts/gate.sh` **GATE GREEN** 571 cases passed（572 含 1 skipped），xcodebuild warnings=0；首轮红：缺 `UserModelBoard` 等编译失败；实现后 1 处测试夹具 day 笔误（`2026-12-21` 期望 `12-20`）改夹具后绿。**后补（2026-12-21）**：用户模型卡新增「提权 / 确认」（`LookbackActions.promote(factID:)` 复用 `correction`；`AppModel.promoteFact`；`LookbackActionsTests` +1 例 `testPromoteInferenceAndDemotedFactViaCorrection`，Core 全量 725 例 0 失败 / 1 例既有 skip）；界面修正（顶部去 M 顶栏、档案概览单行、折叠流时间 / seq 列 `fixedSize` 防挤压、页签条 `HStack.fixedSize(horizontal: true)` 才能测到真实内容宽让溢出三角出现）+ **手测数据注入**：`Lookback/NarrativeDemoSeed.swift`（`NarrativeDemoSeed.seed`：`correction` → 用户模型 5 / 朋友事实 5，`growth(apply relationship.propose)` → 阿哲 / 小满，`growth(apply prospective.add)` + `prospect(done/dropped)` → 4 条承诺，`growth(apply procedural.learn)` → 2 程序，`appendEpisode` → 2 情景；幂等 `marker = 查日志三步`），`AppModel` boot DEBUG 钩子 `MANGOZ_SEED_NARRATIVE=1`，`NarrativeDemoSeedTests` 1 例；`./scripts/gate.sh` **GATE GREEN** 572 cases passed（573 含 1 skipped），xcodebuild warnings=0；页签条测量再修（macOS 14 上该层级 `PreferenceKey`（`background` + `preference` + `onPreferenceChange`）只收到默认值 0 → 三角永不出现；改 `GeometryReader` 内 `Color.clear.onChange(of: geo.size.width / frame(in: .named).minX, initial: true)` 直接回写状态，视口宽改测横向 `ScrollView` 自身，`tabsAtEnd` 留 12pt 容差（`scrollTo(.trailing)` 停在工作贴右边、不滚完尾部 10pt 内边距）；实机核对默认显 `▸`、滑到末尾翻 `◂`） |

## 11. 门禁与手测

`scripts/gate.sh`：step1 `swift build --package-path MangoZCore`（编出 `mangozctl`）+ `swift test`（MangoZCore，含 Golden）→ step2 `xcodebuild build` warnings=0 → 汇总；失败摘要照旧。每个新断言**先造一次红**（P0 D9）。必须有的单测（按文件）：

- **`LookbackFeedTests`**：同输入两次 build 相等且不改事件数组；本地日切分（23:59 / 00:01 跨日）；连续 4 个 silent tick 折 1 组 `count = 4`、标签 `07:30–09:00`；不同段 > 30 min 折两组；同 turn 的 user + assistant + tool 合成 1 行、展开 3 行各带 seq；单独后果行不折叠；`ticks` 为空 / 有坏行不崩且无 tick 组；壳行显示「已抹除」、不泄露原文、单独成行；周一有 `weekly` 消息 → 顶部 weekly 组；空账 → `[]`；摘要 ≤ 32 字截断。
- **`WeeklyReportTests`**：固定上周事件集 → 两行数字 + 学到的事逐字；无 `growth(apply)` 取最后 `episode.title`；都无省略该行；空周 nil；跨周界（上周日 23:59 计入、本周一 00:00 不计）；`evidenceSeqs` ≤ 8 且全在输入事件 seq 集；同输入两次相等；纯事件数组入参（类型层无模型依赖）。
- **`StatusPagesTests`**：8 个 kind 的默认文案逐条逐字（标题 / 正文 / 下一步）；`render(.catchUpSummary, context: 8h / 2 条)` 替换数字；`render(.toolFailed, context: 短因)` 替换原因；缺上下文回落默认；`liveStates`：23:35 → 含 `quietHours`、10:00 → 不含；`growth(freeze)` → 含 `growthFrozen`、`unfreeze` 后不含；24h 内 rejected / toolFailed 命中、超 24h 不命中；`reconcileSummary > 0` → 含 `catchUpSummary`、0 不含。
- **`CommitmentBoardTests`**：open 按 `due_at` 升序（NULLS LAST）、同 due 按 `created_seq`；`due_at < now` 标逾期；有 armed wake → 「下次自醒」有值、cancelled / done 不显示；`done` 带 `closedSeq` 与用时；`remind_count` 显示；`dropped` 的 `note` 显示；空表 → 三组空、不崩；`prospect(reschedule)` 后 due 与排序变化。
- **`PeopleBoardTests`**：人物按 `created_seq` 升序；每人 fact 按 `source_seq` 降序；`inference` 带「推断」且不标「你说过」；`privacy = private` 带私密 chip；`hidden_people` 滤掉、`people_hidden` 给空态标志；无 fact → 空态标志；无写入口（只读 API）。
- **`LookbackConfigTests`**：默认 `{true, false, []}`；canonical 文本排序键稳定；同值不写事件、异值写一条并折 `meta.lookback`；非法 value 忽略、读回默认；重启 / 重建读回同值。
- **`LookbackActionsTests`**（每个动作先红）：done → `prospect(done)` + 状态 done + `closedSeq == seq` + 该前瞻 armed wake 被 `wake(cancel)`；dropped 带 note；reschedule 改 `due_at` / `expire_at`、cancel armed wake、非 open / due 非法 / `due >= expire` → 报错且零写入；批量放弃任一非法 → 整批零写入、合法则逐条 `prospect(dropped)`；correct → 旧 fact `superseded`（`superseded_by`）+ 新 `f_<seq>`（`origin = user_said`、`weight = 1.0`、FTS 换行）；promote（最小方案复用 correction）→ 推断 0.4 同原文确认成 `user_said` 1.0、已降权条恢复 1.0、已是 `user_said` 1.0 幂等零写入、缺 fact 报错零写入；demote → `weight 0.3`；expire → `expired`；delete → `deleted` + FTS 删除；失败路径不写半条。
- **`ScrubberTests`**（临时 home 造 20+ 事件：user / assistant / tool / snapshot / episode / fact / blob）：scrub user_message seq → 原行成壳（`seq` 保留、`ts` 保留、`type = system`、`payload.op = scrub`）、非目标行逐字节不变；`max(seq)` 不变、新 append 接续（空号保留）；派生 fact / episode 写 `forget(delete)` + 投影 deleted + FTS 无；含目标文本的 snapshot 删、无关 snapshot 留；带 blob 目标无引用 → blob 删、有引用 → 留；`backup/scrub-*/` 有原卷备份；锁被占 → 失败且零写入；重复 scrub → `already` 幂等；scrub 前删库 / scrub 后重建投影 == scrub 后现库；拒绝 scrub `system` / `forget` 行。
- **`ArchiveBundleTests`**：默认 export → 新 home import → 卷字节相同 + `tableDump` 逐表相等；`--without-prospects` → prospect / wake 行成壳、其余字节不变、`prospects` / `wakes` 表空；`--without-people` → 关系 / 人物 fact 源行成壳、`people` 空、人物 fact 不出；默认包 `blobs` 为空；`--with-blobs` 还原字节；目标非空拒绝、`--force` 旧数据进 `backup/import-*`；坏 `format` / `version` / 坏行拒绝且目标零写入；gzip 往返；缺 blob 记 `missing_blobs` 不失败。
- **`WeeklyDeliveryTests`**（扩 `WakeSchedulerTests`，用 `ScriptedJudge` / `FixedClock` 同一套）：周一 08:00 有上周活动 → 写 1 条 `assistant_message(kind:"weekly")` + `grounding.evidence_seqs` 非空且全账本有 + 侧账 `acted` + `proactive_speak` 计 1；同日 08:30 / 09:00 心跳不重发（幂等）；周二 08:00 不补；非周一 08:00 不发；`weekly:false` 不发；空周不发；`recent_chat`（07:30 刚聊过）→ 延到 09:00 格；08:00 brief 刚发 → 周记仍可发（豁免本次 brief 冷却）；日预算 3 已满 → 延后并在周一 23:00 后过期（不补到周二）；evidence 不在账本 → 不写消息 + 侧账 `silent(no_source)`；`morningItems` 空 + 周记命中 → 侧账只 1 行 `acted`。
- **`NarrativeLayersTests`**（P5.8）：`UserModelBoard`：来源标签 `来源 · MM-dd seq N`、置信度 `高/中/低`（weight ≥0.9 / ≥0.5 / 其它）、有效期标签（降权 / 推断待确认 / 长期有效 / 持续观察）、按 `source_seq DESC` 排序、空态；`EpisodesBoard`：只取 active、按 `created_seq DESC`、`MM-dd` 日标签、`src seq from–to`（相等单个）、空态；`ProceduresBoard`：name / when_to_use / steps / 来源 seq / 空态；`Projector.episodes()` / `procedures()` 只返回 active 且排序正确、旧库 / 重建后一致。
- **`ProjectionTests` / `GoldenTests` 扩展**：`prospect(reschedule)`、`system(config lookback)`、`assistant_message(kind:weekly)`、`wake(cancel)` 逐步 apply == 整库 rebuild 逐表相等；旧 v4 库直接打开（不迁移不拒绝）；`meta.lookback` 缺省 / 非法值回落默认。
- **`ContextAssemblerTests`**：不改；只确认无回归（稳定层 / 七块 / hash 不变）。

**手测清单（P5 完成时逐项，用户点验）**：
1. 点 M 右上 `layers` → 进入叙事层「今天」：看到今天对话轮折叠行、承诺 / 唤醒 / 夜间后果行、（有侧账时）`HH:mm–HH:mm 心跳 ×N · 全部静默`；点折叠行展开逐行带 seq，点行看得到账本原文（type / source / ts / 全文 / 可复制）；再点 `layers` / ESC 回对话层；面板缩回再开回到对话层。
2. 「今天」往上滚分日（昨天 / 12月17日 周四）；空数据目录打开显示空态不崩。
3. 「承诺」：造一条前瞻，卡在「挂着的」；点「完成」→ 进「已兑现」带回执 seq；点「改期」→ 到期变、排序变；点「放弃」→ 进「已放弃」；「管理」勾选多条批量放弃确认后生效；操作后主账各多对应 `prospect(...)`（+ `wake(cancel)`）一行。
4. 「朋友」：有人物行时显示人物卡，点开时间线带原句 seq；私密 / 推断标签正确；设置里隐藏朋友抽屉 / 隐藏某人 → 列表消隐、恢复可见；「隐藏的人」可 × 移除。
5. 「状态」：8 张文案卡齐全、逐条对照 raw §03；23:35 时「静默时段」有「当前」chip；断网 / 工具失败后「工具失败」有 chip；冻结（如有）「成长冻结」有 chip。
6. 设置窗「叙事层」：周记开关 / 朋友抽屉开关写 `system(config, key:"lookback")` 一行，设回原值不再多写；导出包按钮出保存面板，默认包不带 blobs、带承诺与朋友（`gzip -dc` 看 JSON 可读）。
7. 命令行（`MANGOZ_HOME` 或 `--home` 隔离目录）：`mangozctl scrub <seq> --yes` 后原文本在 ledger / snapshots / sqlite 里 `grep` 0 命中、原 seq 行变壳、再次 scrub 提示 `already`；App 在跑时 scrub 被拒（锁）；导出 → 搬到空 home → `mangozctl import` → 打开 M 历史 / 承诺 / 朋友与导出前一致；`--without-prospects` 包导入后承诺墙空。
8. 把时钟拨到周一 08:00（`MANGOZ_CLOCK_OFFSET` 或系统日期）：M 出现一条周记消息（两行数字 + 一句「这周我学到的事」）；同日 08:30 / 09:00 不重复；关掉后下一周不发；空周不发。
9. 叙事层只看不改：只有点承诺 / 朋友动作、设置开关、命令行才让账本多行；旧行一条没改（除 scrub 目标行）。
10. 视觉走查：叙事层八页签在 380×520–700 面板内不撑爆、长标题 / 长人事实折行或截断；折叠行 / 卡片沿用现有暖纸色 + 1px 边 + `ZTheme` 字阶；不新造配色。
11. P5.8 八页签：叙事层头部显示 `‹` +「她记得的你 / Self-Narrative · 第二层 · 可续写 可修订」+ 导出图标；页签条默认完整显示 今天 / 承诺 / 朋友 / 状态，右侧小三角 `▸` 点击后滑出 用户模型 / 情景 / 程序 / 工作（滑到末尾变 `◂` 可滑回）；各页签点击切换正常，ESC / `‹` 回对话层；「今天」顶部有原始档案概览（卷数 / 最后 seq / 路径），不再有单独「前瞻」「原始档案」页签；用户模型卡显示来源 / 置信度 / 有效期标签，纠正 / 提权·确认 / 降权 / 删除可用（点推断条「确认」→ 变「长期有效」`user_said`；点已降权条「提权」→ 恢复权重 1.0；已长期有效条不显示提权）；情景 / 程序 / 工作页空态与数据态正确。想直接看数据态：退出 DEBUG app 后带 `MANGOZ_SEED_NARRATIVE=1` 重启一次（示例写进 `~/.mangoz`，幂等，只影响手测数据）。

## 12. 待拍板与已知风险

**待拍板（草案先按以下默认写，否决改一处常量 / 规则）**：
- **Q1 周记形态**：按 P0 Q6「周一单条」+ raw 建议走清晨通道——定成周一 08:00 的一条 `assistant_message(kind:"weekly")`，与清晨简报共用一次醒来（豁免本次 brief 冷却）；若你要「并进 brief 同一条」或「单独一个文案类型」，改 `handleMorning` 一处。
- **Q2 周记要不要模型润色**：建议**不调模型**（纯读账模板，确定性、可单测、省成本、不编造）；要更像她说话可在 `WeeklyReport` 加一次 Flash 改写（须带 evidence）。
- **Q3 月报热力**：建议 P5 不做（P0 Q6 默认）；`LookbackFeed` 日分组已为以后留位。
- **Q4 朋友建档来源**：P5 只读现有 `people`（P2 / P6 `relationship.propose` 批准后 `growth(apply)` 建；onboarding 七题不含朋友）；建议不在 P5 做「聊到就自动建档」（raw 也建议留后面）。
- **Q5 硬删粒度**：建议只删点名 seq 的原行 + 其派生 fact / episode / procedure 的投影删除（不递归改派生事件 payload，避免多删）；要抹派生事件原文就把其 seq 也列上。若你要自动 `--cascade` 连带，另加开关。
- **Q6 导出包格式**：建议单文件 gzip JSON `.mangozpack`（零依赖、明文、`gzip -dc` 可看）；不加密。要目录式 zip / 加密包再改。
- **Q7 改期入口**：只给「1 小时后 / 今晚 21:00 / 明早 09:00 / 自定义 HH:mm」四个快捷 + 自定义；不对她说自然语言改期（P6 的 7 个修订工具已锁定、无改期入口，P6 只做新建 `prospective.add`；自然语言改期不在 P6，以后要再做需另开收口）。
- **Q8 叙事层是否保留输入条**：建议不保留（只读第二层，ESC 回对话）；想边看边聊再把 composer 留底。
- **Q9 状态页 02 / 05 实时来源**：P7 连接器前没有真实触发，P5 只定文案 + 列表展示；实时 chip 先接静默 / 冻结 / 拒绝 / 失败 / 合盖补账 5 个。

**已知风险 / 边界**：
- **折叠摘要失真**：折叠行 `你问 "…" → 她回 "…"` 摘要只取首 32 字，可能望文生义；真实内容以点开的原文 seq 为准（折叠行只做导航，不做证据）。
- **ticks 可丢**：侧账被删 / 重建后沉默心跳组少显示；门禁 / 预算不依赖它（P4 口径）；主账后果行仍完整。
- **新增读 API 的并发**：`Projector.prospects() / facts(about:) / armedWakes(...)` 都走 `readLocked`；`LookbackActions` 写仍走 `LedgerWriter` actor 串行取号 + `Projector.apply` 串行，和 `WakeScheduler` 的 tick 不抢写（scheduler 也经同一 writer）。
- **scrub 是唯一改写旧行的操作**：先 `.bak`、只在 App 退出且抢到锁时执行、只由显式 seq 触发；壳行保留 `ts`（「那时有件事」元信息仍在，raw 口径允许）；快照按子串匹配清理可能多删（宁可多删）；派生事件 payload 的复述需单独 scrub（见 §7.4 / Q5）。
- **导出包明文**：默认只护图片（不带 blobs），文字（承诺 / 朋友 / 账本）在包里可读；加密不在 P5（README 写清）。
- **周记在门 2 下的边界**：周一 08:00 刚聊过（< 1h）会被 `recent_chat` 延到 09:00 后；周二起不补；当天其他主动消息用满 `proactive_speak` 3 次 → 周记也延后到过期。
- **导入只进空目录**：不做合并 / 冲突解决；`--force` 旧数据移入 `backup/import-<stamp>/`（多次 `--force` 各按 stamp 保留，不互相覆盖）。
- **不改叙事 / 装配 / 调度口径**：P5 只加读视图与主权动作——`ContextAssembler` 稳定层 / 七块、`RecallPlanner`、`NightlyOrganizer`、`WakeScheduler` 七路与三道门均不变（周记只搭已有 `day_rhythm·morning` 便车）；不因 P5 让召回 / 装配 / 夜间行为漂移。
- **未核对**：raw `[L]` 中周记 / 状态页的示例数字是示意，文案定稿以本文 §6 / §9.2 为准（P0 P5 行「8 个状态页文案走查」= §6 逐条单测 + 手测第 5 项）；P5 设计稿照 P1–P4 惯例与 P5.1 同步落提交。
- **2026-12-22 修复（叙事「朋友」改名「关系」并纳入宠物）**：用户反馈「朋友」太窄，亲朋好友、同事、宠物都应放进来 → `NarrativeTab.people` 页签标题「朋友」→「关系」；关系页空态「朋友抽屉还是空的」→「还没记下你认识的人或宠物」、隐藏态 `PeopleBoard.hiddenNotice`「朋友抽屉已隐藏」→「关系已隐藏」、行菜单「隐藏这个人」→「隐藏 TA」；设置窗同段说明改「人际关系（亲朋好友、宠物）」、开关「人际关系」、隐藏列表「已隐藏的人 / 宠物」；评分开关与 W4 摘要同步「关系页签」。数据键 / 表（`people`、`people_hidden`、`hidden_people`）与读写 API 不变。
- **2026-12-22 修复（用户模型页修订历史过多且挡在事实前面）**：用户反馈「修订历史（最近 20 条）太多，且不该放靠前，提权 / 降权要翻好久」→ `NarrativeLayerView.userModelSection` 调整顺序：头部 → 关系初始摘要 → 待审修订 → **用户模型事实（提权 / 降权卡片）** → 页脚 → 她问过你的 → 修订历史；修订历史移到页尾并默认只显示最近 3 条（`revisionHistoryExpanded`，倒序前 3），超过 3 条时给「展开全部（共 N 条）/ 收起」按钮；`RevisionBoard.historyLimit = 20` 数据口径不变。

- **2026-12-22 修复（承诺卡改期越过原失效时间会报错）**：`NarrativeLayerView` 的「改期…」（1 小时后 / 今晚 21:00 / 明早 09:00 / 自定义 HH:mm）原来只传 `due_at`，而 `LookbackActions.reschedule` 校验 `due_at < expire_at`；像 15:16 到 15:25 的短窗提醒，改到更晚一律报「到期必须早于失效」。修法：新增 `ReschedulePolicy.extendedExpire(dueAt:currentDueAt:currentExpireAt:)`（`LookbackActions.swift`）：新 due 未越过原 expire 返回 nil（保留原值）；越过则顺延为 `新 due + max(原窗口, 1 小时)`；`AppModel.rescheduleCommitment` 现读该前瞻 due/expire 计算并传给 `LookbackActions.reschedule`（Core 校验契约不变）。测试 `LookbackActionsTests.testReschedulePolicyExtendsExpireWhenNewDuePassesIt`。门禁 `GATE GREEN`（869 cases，warnings=0）。

- **2026-12-22 修复（叙事-今天空白 / 只看到旧账本）**：用户反馈「今天」有时整页空白、有时下拉到底只到早上 08:40（seq 79）而顶部档案概览已显示最后 seq 478。用真账本探测 `LookbackFeed.build`：478 条事件 → 216 组，序与内容完整（末尾 seq 478），`archiveOverview` 与 `narrativeDays` 出自同一次 `refreshNarrative`，故不是数据截断，而是 UI 惰性布局 + 自动贴底：`todaySection` 用 `LazyVStack` 并在 `ScrollView` 上挂无条件 `.defaultScrollAnchor(.bottom)` + 单次 `scrollTo("narrative-bottom")`，长事流首次只实例化前几屏，滚动容器按已实例化前缀算「底」（约 08:40 那一段）→ 拖到底停在那里 / 更糟时整页空白。修法：`todaySection` 改全量 `VStack`（行数几百级仍轻量），去掉无条件贴底锚点，`onAppear` / `narrativeDays.count` 变化时 `scrollTo` 贴底并 0.08 s 补一次（与 M 对话流同样的补滚方式）；`AppModel.refreshNarrative` 的 `narrativeDays` / `narrativeEvents` 改成等值不重赋，避免 tick / 刷新把整页反复重算。手测：重启后打开「今天」→ 默认在最底（最新 seq）；往上滚能一路翻到早上；新事件进来后底部跟随。

- **2026-12-22 调整（叙事「今天」改最近窗口 + 页签重排/默认承诺）**：用户反馈「今天」一天几百上千条不该整页铺开、真正关心最近一段（如最近 1 小时），且「今天」不配占叙事第一签（承诺 / 用户模型 / 情景才是高频）。改法：① `FeedGroup` 增 `date: Date?`（各组构建时写入事件/首条 tick 时间）；`LookbackFeed.recentSlice(days:now:hours:minimumGroups:)` 按组时间切最近 `hours` 小时（默认 1，边界含），窗口内不足 `minimumGroups`（默认 8）条时退回最近 8 条并标 `usedMinimum`，返回 `{days, shownGroups, totalGroups, hours, usedMinimum}`；`NarrativeLayerView.todaySection` 顶部新增范围条（`最近 1 小时 · N / M 条`，全部时 `全部 N 条`；稀疏时 `最近 1 小时内容较少 · 先看最近 N 条`），右侧「更早 1 小时」按 `AppModel.nextTodayWindowHours(after:)` 递增窗口（稀疏回退时一次跨到最早一组之前 1 小时），列表只渲染当前切片（全量 `VStack`，不再把整天塞进去）；底部跟随改为 `narrativeGroupCount` 变化触发（原先 `narrativeDays.count` 当天恒为 1，新事件不跟底）。② `NarrativeTab` 顺序改为 `承诺 / 用户模型 / 情景 / 关系 / 状态 / 今天 / 程序 / 工作 / 记分卡`（前六可见，后三溢出三角滑出）；默认签改 `NarrativeTab.defaultTab(stage:)`（可见第一项，正常为承诺；狗粮档隐藏承诺时落到用户模型等），`narrativeTab` 初值、`closeNarrative` / `resetNarrativeState` / `refreshEval` 兜底同步。测试：`LookbackFeedTests.testRecentSliceKeepsLastHourAndExpandsWithHours` / `testRecentSliceFallsBackToLatestGroupsWhenWindowIsSparse` / `testRecentSliceEmptyLedger`。

- **2026-12-22 修复（隐藏的人找不到栏目 / 隐藏列表只显示裸 id）**：用户隐藏人物后反馈「叙事 → 隐藏的人」看不到栏目。真因两处：① 隐藏入口在叙事层「关系」页，但恢复只放在设置层「叙事」，关系页没有已隐藏名单，用户回到叙事层找不到；② 设置层隐藏行用 `peopleBoard.people.first { $0.id == id }` 取名字，而 `PeopleBoard.build` 已把隐藏者从 `people` 滤掉 → 名字恒回退成裸 id（如 `p_282`）。修法：`PeopleBoard` 增 `HiddenPerson{id,name}` 与 `hiddenPeople`（按 `config.hiddenPeople` 顺序，从投影 `people()` 原名表取真名、查不到回退 id；整个抽屉隐藏时也保留），`PeopleBoardTests.testHiddenPeopleKeepNamesInConfigOrder` / `testHiddenPeopleListSurvivesWholesaleDrawerHide`；`NarrativeLayerView.peopleSection` 底部新增「已隐藏的人 / 宠物」块（真名 + × → `unhidePerson`，`people_hidden` 整抽屉隐藏时不显示该块）；`SettingsLayerView.hiddenPersonRow` 名字改从 `peopleBoard.hiddenPeople` 取。数据键 / 表与读写 API 不变。
