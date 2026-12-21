# MangoZ 功能设计文档 · P2（叙事与装配：六层投影 + 召回 + 夜间整理）

> 状态：v1.2 · 2026-12-21 · 完成（P2.1–P2.6 ✅ 2026-12-18；人格升 v0.3 2026-12-20：宪法 + 第 9 条「说人话：窄窗聊天，不是写文档」/ seed「说话」改写 / 输出契约加窄窗对话约束，sha256 同步；2026-12-21 UI 收口：M 气泡不再显示可见 `§seq`（只留 hover 提示「账本第 N 行」）、正文 13→12 pt、气泡文字可选中复制）
> 前置：`docs/P0-functional-design.md` v1.1（D3 / D5 / D7 / D8 / D9）、`docs/P1-functional-design.md` v1（已落盘：Schema v1 九表 + `recall_fts`、`Projector` 只折 events / messages、`ContextAssembler` 占位 system、`AgentRuntime` 单回合、`ProjectionSync` 追平/重建、S/M/设置窗）；出处别名同 P0 §7（`[S]`/`[R]`/`[M]`/`[N]`/`[P]`/`[W]`/`[T]`/`[E]`/`[L]`/`[U]`/`[MX]`）。

## 1. 目标与验收

她开始「记得」，而且每条记忆都指得回账本第几行：你说「我爱拿铁」→ 下一个新回合的上下文里带出 `- [seq 12 · … · 你说过] 我爱拿铁`；`recall("拿铁")` 两字词命中；夜里把今天压成 1–5 条情景、最多提 3 条带证据的修订提案；删掉 `mangoz.sqlite` 重启逐表重建，不再调一次模型；人设宪法 / seed 落成只读文件，启动校验 sha256，对不上不启动。

必须同时成立：
1. **每条投影带 seq**：messages.seq / episodes.from_seq..to_seq（事件 seq = created_seq）/ facts.source_seq / procedures.source_seq / prospects.source_seq；召回输出每条带 `seq` 且能在账本里查到；查不到 seq 的孤儿绝不返回 `[M §01][M §04]`。
2. **证据分级**：`origin ∈ {user_said, tool_output, inference}`；`inference` 权重 0.4 且标「推断」，永不自动升格（唯一升格路径 = 你确认的 `growth(apply)` 或新的 `correction`）；她自己的话进 FTS 但 `evidence=false`、权重 0.6 `[N §05][D7]`。
3. **两字词召回**：`bigram("拿铁")` → 单个 token 命中；写入与查询走同一个 `Bigram` 实现 `[S §04]`。
4. **稳定层只读 + 逐字节不变**：宪法 / seed 是 App 包里带版本的只读文件，启动算 sha256 比对代码常量，对不上不启动；同一版本内两轮请求的稳定层逐字节相同（prefix cache）`[D3]`。
5. **缓变层只读投影**：画像每轮从投影现读现拼（一晚最多变一次是数据性质，不靠缓存写回）；空画像 / 截断都有固定文案。
6. **夜间整理幂等**：`nightly(day, ok)` 已写就不再跑；所有派生物都是账本事件（episode / growth(propose) / prospect(expire) / nightly），重建只重放、不调模型；失败不吞（写 `nightly(failed)`）`[M §03]`。
7. **投影可重建**：删库重启 / 主动重建后九表 + `recall_fts` 与逐步 apply 逐表逐行相等（GoldenTests 扩到全部 P2 事件）`[S §04][S §06]`。
8. **无源不进上下文**：召回 0 命中时上下文里不出现任何「想起的事」行；`assistant_message.grounding` 只记本轮真实给出的召回 seq `[N §05][T §00]`。

## 2. 范围

**做**：`MangoZKit/Bigram`（唯一实现）；persona spec 文件 + `PersonaSpec`（sha256 门 + 输出契约 + `system_version`）；P2 六类事件 payload（`episode` / `nightly` / `growth` / `prospect` / `forget` / `correction`）与宽松解码；`Projector` 折满九表 + 维护 `recall_fts`（含 `growth(apply)` 的效果落表、`forget(demote/expire/delete)` 投影态）；`RecallIndex` + `SQLiteRecallIndex` + `RecallPlanner`（bigram / bm25 / weight / recency / 过滤 / top 8 / quote ≤ 240）；`Narrative` 画像读模型；`ContextAssembler` 升级为稳定层 + 缓变层 + 召回块（带 seq）；`AgentRuntime` 写 `grounding`；`NightlyOrganizer` 六步 + `NightlySchedule` 触发判定 + App 钩子；M 气泡尾注时间（`§seq` 不进可见 UI，只留 hover 提示）；右键菜单「重建投影」；单测 / Golden / GroundingTests。

**不做**（归后面阶段，接口先留）：
- 7 个修订工具的入口、确认卡、自动修订 `style.note` + `procedural.learn` 合计 ≤ 3 条 / ISO 周、`question.ask` 与 `ask` 合计 ≤ 2 次 / 天预算、7 天提案过期扫描、5 条漂移探针 → P6（设计已落盘：`docs/P6-functional-design.md` §5–§7；P2 只写 `growth(propose)`、只读 `freeze/unfreeze`、只折 `apply/reject` 的投影效果）。
- `onboarding` 七题 / 关系初始 / 第一封信 → P6（设计见 `docs/P6-functional-design.md` §4；关系初始 L2 落缓变层 `Narrative.profile` 的 `## 关系初始`，P2 无 onboarding 时输出不变）。
- `wake` / `decision` / 心跳 / `ticks.jsonl` 侧账 / 定时器 → P4（P2 的夜间触发是 boot + 回合后的时间判定，不是定时器；P4 接管后只换调用点）。
- 工具 / 审批 / 三道门 → P3；回看 / 叙事层 UI / 朋友抽屉 / 承诺卡 / 状态页 / `mangozctl scrub` 硬删账本行 → P5（已全部落地）；SSE 流式 → P3；ASR / 图片 / `blobs/` / 多模态 content → P2a；按场景切模型 / 思考强度（设置窗，MiniMax 官方三只）→ P2b（`docs/P2b-functional-design.md`）。

## 3. 工程骨架（增量）

```
MangoZCore/
  Sources/
    MangoZKit/
      EventLog.swift
      Bigram.swift                 新增 中文 bigram：索引 token 化 + 查询表达式（唯一实现）[S §04]
    MangoZCore/
      Narrative/                   新增 · 六层投影读侧 + 夜间整理
        NarrativePayloads.swift    episode / nightly / growth / prospect / forget / correction payload
        RecallIndex.swift          protocol RecallIndex · RecallKind · RecallHit · RecallQuery
        SQLiteRecallIndex.swift    recall_fts 写入（index / unindex / optimize）与 bm25 候选查询
        RecallPlanner.swift        查询表达式 → 候选 64 → 回表过滤 → 重排 → top 8
        Narrative.swift            画像读模型：facts / prospects / people / procedures / profile()
        RevisionState.swift        冻结判定：最后一个 growth(freeze|unfreeze) 说了算
        NightlyOrganizer.swift     actor · 六步（取数 / 情景 / 提案 / 到期 / 抽检 / 落账）
        NightlySchedule.swift      纯函数：dueDay(now:events:) → 该不该跑 / 跑哪一天
      Runtime/
        PersonaSpec.swift          新增 只读 spec 加载 + sha256 门 + render + version
        ContextAssembler.swift     改 稳定层 + 缓变层 + 召回块 + blocks 五块
        AgentRuntime.swift         改 接 Narrative / RecallPlanner；写 grounding
      Projection/
        Projector.swift            改 折九表 + 维护 recall_fts
        ProjectionSync.swift       改 manual rebuild 入口（与 catchUp 同实现）
  Tests/
    MangoZKitTests/BigramTests.swift
    MangoZCoreTests/NarrativePayloadTests.swift · RecallTests.swift · GroundingTests.swift
                     NightlyTests.swift · PersonaTests.swift
                     ContextAssemblerTests.swift（扩展）· ProjectionTests.swift（扩展）
mangoz/
  persona/constitution.md          新增 宪法 v0.3（9 条，只读，随 App 打包）
  persona/seed.md                  新增 出厂人格 v0.3（只读，随 App 打包）
  AppModel.swift                   改 boot 先验 persona；rebuildProjection()；夜间钩子
  AppDelegate.swift                改 右键菜单「重建投影」；persona 校验失败弹错退出
  MView.swift                      改 气泡尾注时间（§seq 仅 hover）
scripts/gate.sh                    不变（swift test → xcodebuild build）
```

纪律沿用 P1 §3：`MangoZCore` 不 import SwiftUI / AppKit；时间 / ID 走 `Clock` / `IDGen`；网络只走 `ModelClient`（`ModelCatalog.chat = MiniMax-M4`、`ModelCatalog.flash = MiniMax-M3.1-Flash`）；第三方依赖 0；状态变化只走 `LedgerWriter.append`，UI 只读投影。

## 4. 磁盘布局（P2 增量）

```
mangoz.app/Contents/Resources/persona/
├─ constitution.md       只读 · 宪法 v0.3（9 条；第 9 条：窄窗聊天不是写文档）
└─ seed.md               只读 · 出厂人格 v0.3（名字 / 底色 / 说话（像发消息）/ 脾气 / 小习惯 / 禁语 / 留白 / 形象）
~/.mangoz/               不变（ledger / snapshots / db / cache / logs / .lock）
├─ ledger/ticks.jsonl    仍属 P4
└─ blobs/                仍属 P2a
```

- 数据库 schema **不升版**：`Schema.v1DDL` 九表 + `recall_fts` 已经是 P2 要用的全部结构，`user_version` 保持 1；P2 只改 `Projector` 折叠逻辑。
- persona 两文件放 **App bundle**（不是 `~/.mangoz`）：随签名分发、用户改不了；sha 常量写在 `PersonaSpec` 代码里（P2.1 落文件后实算填入，**本文不预写假 sha**）。
- `AppPaths` 不动；`Narrative` 不引入新路径。

## 5. 事件与 payload（P2 新增 6 类写入者）

信封不变（8 字段，一行一 JSON）。payload 一律宽松解码：缺字段给默认、未知字段忽略；新字段只增不改。

| type | source | P2 payload | 说明 |
|---|---|---|---|
| `episode` | nightly | `id`, `day`, `title`, `body`, `from_seq`, `to_seq` | 夜间情景摘要；`id = ep_xxxx`（写入方 `IDGen` 生成）；事件 seq 即 `episodes.created_seq` |
| `nightly` | nightly | `day`, `status: "ok" \| "failed"`, `proposals`, `episodes`, `usage: {prompt, completion, calls}`, `audit: {checked, unsupported, citations_wrong, snapshot_missing}`, `due: [id]`, `error?` | 一天至多一条 `ok`；每次失败一条 `failed`（带短因，不吞） |
| `growth` | nightly（`propose`）· P6（`propose` 工具 / `apply/reject/freeze/unfreeze`：工具 `.assistant`、你 / 面板 `.user`、过期扫描与漂移自动冻结 `.system`） | `op`, `tool`, `proposal_id`, `args`, `evidence: [seq]`, `reason?` | P2 只写 `propose`；`apply/reject` 的投影效果在 P2 折好（给 P6 用），`freeze/unfreeze` P2 只读 |
| `prospect` | tool / nightly / 你（P5） | `op: add \| done \| dropped \| remind \| expire \| reschedule`（`reschedule` 为 P5 新增 op 值，不新增 payload 字段）, `id`, `kind?`, `title?`, `due_at?`, `expire_at?`, `note?` | P2 只写 `expire`；`add` 由 P4 `wake.schedule` 顺手写，或 P6 `prospective.add` 确认后经 `growth(apply)` 折出；`done/dropped/reschedule` 由 P5 `LookbackActions` 写（P5 §7.2）；`remind` 由 P4 到期提醒写；P6 不新增 `prospect` 写入入口 |
| `forget` | 你 / 命令 | `op: demote \| expire \| delete`, `ids: [id]` | P2 折投影态；`delete` 的账本换壳 / 清快照归 P5 `scrub` |
| `correction` | 你 | `target_id?`, `about?`, `topic?`, `statement`, `source_seq`, `origin?` | 超集替换：新 fact `f_<event.seq>`；旧 fact `status=superseded, superseded_by=event.seq` |

- **id 规则**：`ep_`（episode）/ `gp_`（提案）/ `pr_`（程序）/ `p_`（人物 / 前瞻）由写入方 `IDGen` 生成并写进 payload；`correction` 派生的新 fact 用 `f_<event.seq>`（重建确定性，payload 不带 id）。重建读 payload，与 `IDGen` 是否随机无关。
- **evidence** 永远是账本 `seq` 数组；夜间写提案前校验每个 seq 真实存在于当天账本集合（孤儿 evidence 丢弃整条提案）。
- `nightly` 是纯账本事件，不折表（幂等判定直接查 `events`：`type='nightly' AND json_extract(payload,'$.day')=:day AND json_extract(payload,'$.status')='ok'`）。

## 6. 写入与折叠路径

- **白天只记账**：`user_message` → `messages` + `recall_fts(kind=message)`；`assistant_message` → `messages` + `recall_fts(kind=message)`；`context_snapshot` / `nightly` / `system` 只进 `events` `[M §02]`。
- **夜间 / 投影写入**：每一步先 `LedgerWriter.append` 落事件，同一条链上 `Projector.apply`（一个事务）；投影失败不回滚账本，下次启动按 `meta.last_seq` 追平（P1 §6 不变）`[S §05]`。
- **事件 → 表 的折叠全表**（`Projector.upsert` 新增分支）：

| 事件 | 折到 | 规则 |
|---|---|---|
| `user_message` | messages + recall_fts | role=user；`toks = Bigram.index(text)`（证据位查询时按 role 推：user → 1.0 / evidence） |
| `assistant_message` | messages + recall_fts | role=assistant；同样入 FTS（权重 0.6、evidence=false 由回表 role 决定） |
| `episode` | episodes + recall_fts | `INSERT OR REPLACE`；status active；FTS kind=episode、ref_id=id、seq=event.seq、toks=`Bigram.index(title + "\n" + body)` |
| `correction` | facts + recall_fts | 新行 `f_<seq>`（about 默认 `self`、origin 默认 `user_said`、weight=1.0 或 origin=inference 时 0.4、source_seq=payload.source_seq、observed_at=event.ts、updated_seq=seq）；旧行：`target_id` 指定，缺省则同 `about`+`topic` 的全部 active → `status=superseded, superseded_by=seq, updated_seq=seq`；新行入 FTS（about=self → fact；否则 person_fact） |
| `growth(propose)` | growth_proposals | `id=proposal_id, tool, args, evidence`（JSON 文本）, `status=proposed, created_seq=seq, decided_seq=NULL` |
| `growth(apply)` | growth_proposals + 效果表 + recall_fts | 提案 `status=accepted, decided_seq=seq`；按提案的 `tool` 落效果（见下） |
| `growth(reject)` | growth_proposals | `status = reason == "expired" ? "expired" : "rejected"`, `decided_seq=seq`；不改其他表 |
| `growth(freeze/unfreeze)` | 只进 events | `RevisionState.isFrozen` 按最后一个 freeze/unfreeze 判定 |
| `prospect(add)` | prospects | 按 payload id 插入（status open，remind_count 0，source_seq=seq，created_seq=seq，updated_seq=seq） |
| `prospect(done/dropped/expire)` | prospects | 目标行 `status=done|dropped|expired, closed_seq=seq, updated_seq=seq`；行不在则忽略（不出孤儿） |
| `prospect(remind)` | prospects | `remind_count += 1, updated_seq=seq` |
| `prospect(reschedule)`（P5） | prospects | 仅 `status='open'` 行：`due_at = payload.due_at`、`expire_at = COALESCE(payload.expire_at, 原值)`、`updated_seq=seq`；行不在 / 已关闭忽略 |
| `forget(demote)` | facts | ids 里的 fact：`weight=0.3, updated_seq=seq`；其他 id 忽略 |
| `forget(expire)` | facts / episodes / procedures | `status='expired', updated_seq=seq`（episodes / procedures 无 updated_seq 列则不动它） |
| `forget(delete)` | facts / episodes / procedures | `status='deleted'` + 删该 ref 的 FTS 行（P5 `scrub` 再删行 + 换壳账本行 + 清 snapshots） |
| `nightly` / `system` / `context_snapshot` | 只进 events | — |

`growth(apply)` 的效果表（P2 定死，P6 的修订工具只负责产出事件）：

| tool | 落表 | 字段来源 |
|---|---|---|
| `user_model.propose` | facts（about=self，FTS kind=fact） | `args.topic`, `args.statement`；`origin=user_said`（你点头 = 你确认的升格路径）；`source_seq=evidence[0]`；`id=f_<apply seq>` |
| `style.note` | facts（about=self，FTS kind=fact） | `args.trait` → topic、`args.note`（缺省 `args.trait`）→ statement；其余同上 |
| `procedural.learn` | procedures（FTS kind=procedure） | `args.name`, `args.when_to_use`, `args.steps`；`id=pr_<apply seq>`，`source_seq=evidence[0]` |
| `prospective.add` | prospects | `kind=args.kind`（缺省 promise）、`title=args.title`、`due_at`、`expire_at`；`id=p_<apply seq>`，`source_seq=evidence[0]`，status open |
| `relationship.propose` | people | `name=args.name`, `rel=args.rel`, `privacy=args.privacy`（缺省 normal）；`id=p_<apply seq>` |
| `question.ask` | 不折表 | 只留事件 |

> P6 定稿（`docs/P6-functional-design.md` §5.2 / §8.3）：`user_model.propose` 可带可选 `origin: "inference"` → 落 `origin=inference, weight=0.4`（缺省 / `user_said` 仍 `user_said / 1.0`）；其余效果表不变；`growth` payload 形状不变（`conf` / `origin` 只是工具 args 的可选字段）。

## 7. SQLite 投影（v1 不变，九表 + FTS 开始填满）

- DDL / `user_version=1` / WAL / `meta(schema_version, last_seq, rebuilt_at)` 全部不变。
- `recall_fts` 行：`toks` = `Bigram.index(text)` 的输出；`kind ∈ message | episode | fact | person_fact | procedure`；`ref_id`：message = `String(seq)`，其余 = 行主键；`seq` = 该内容来源事件 seq（message = 消息事件 seq；episode = episode 事件 seq；fact / person_fact = `source_seq`；procedure = `source_seq`，为空时取 apply/写入事件 seq）；`ts` = 事件 ts。
- **状态变化不删 FTS 行**：superseded / expired / demoted / deleted 的行在召回时回表过滤（`[M §04]` 第 ③ 步）；只有 `forget(delete)` 与 scrub 删 FTS 行。FTS 行在、表行不在 → 召回侧丢弃（孤儿不返回）。
- 重建确定性：`rebuild(from:)` 清空九表 + FTS 后按 seq 重放全部事件；派生物全在事件里（含 `episode` / `growth(propose)`），**重建不调模型**；`ProjectionSync.catchUp` 不变；新增 `ProjectionSync.rebuildManual(databaseURL:reader:writer:clock:)`（读全量 → 重建 → 追加 `system(op:"rebuild", detail:"manual")` 并折库）供菜单用。
- FTS `optimize` 只在夜间收尾做（`INSERT INTO recall_fts(recall_fts) VALUES('optimize');`）；不在 rebuild 路径里做（否则 Golden 比对 rowid 不稳）。

## 8. 叙事：装配 / 召回 / 夜间整理

### 8.1 六层落点（`[M §00][N §05]`）

| 层 | 落哪 | 谁写（P2 实际写入口） | 谁读 | 怎么清 |
|---|---|---|---|---|
| 用户模型 | `facts`（about='self'） | 夜间提案（不直接落表）；`growth(apply)`（P6 触发）；`correction`；`forget` | 缓变层「当前画像」、召回、回看（P5） | demote 改 weight / expire 改 status / delete 标 deleted（P5 scrub 删行） |
| 情景 | `messages` + `episodes` | 每回合消息事件；夜间第 2 步 `episode` | 最近 10 轮、召回、回看 | episode 走 forget；消息随账本（P5 scrub） |
| 程序 | `procedures` | `growth(apply: procedural.learn)` | 缓变层「程序」、召回 | `forget` |
| 前瞻 | `prospects` | `prospect(add)`（P6）；夜间 `prospect(expire)` | 缓变层「挂着的承诺」、召回、到期唤醒（P4） | done / dropped / expired |
| 工作 | `TurnContext`（只在内存） | 每轮装配器 | 本回合 loop | 回合结束即丢 |
| 原始档案 | `ledger/ledger-*.jsonl` + `snapshots/` | `LedgerWriter` 唯一入口 | 召回出处、重建、回放 | 不可清，唯一例外 scrub（P5） |

`people` 不是第七层：只是名字锚（`facts.about='p_xxx'` 挂在人名下）；P2 由 `growth(apply: relationship.propose)` 建锚（`growth(propose)` 不动 people）`[M §00]`。

### 8.2 每轮装配（`ContextAssembler` 升级）

```
turn 装配（AgentRuntime）：
  profile  = narrative.profile()                      // 只读投影（facts / prospects / people / procedures）
  recalled = recallPlanner.plan(query: text, ...)     // top 8，每条带 seq
  ctx      = assembler.build(input:channel:history:profile:recalled:now:)
```

- **① 稳定层**：`PersonaSpec.render()` = `constitution.md` + `\n\n` + `seed.md` + `\n\n` + 输出契约（代码常量：窄窗聊天的「像发消息，不像写文档」——默认 1–3 句 / S 一句话 / M 两三句 / 不写标题长列表 / 不复述工具输出 / 只有明确要「详细」才展开；短不等于编 / 不确定直说 / 分清「你说过」「我查到」「我推测」/ 无来源不陈述 / 记得的事带 seq 出处）。`system_version = "persona@v0.3+seed@v0.3"`（两文件版本各写在自己首行注释里 `<!-- version: v0.3 -->`）；`estimateTokens(stable) ≤ 6000`（D3，单测断言）。关系初始段（L2）P6 落在缓变层 `Narrative.profile` 最前 `## 关系初始`（不改稳定层 / `system_version`；无 onboarding 时输出与 P2 逐字一致）。
- **② 缓变层**（拼在稳定层后面，同一条 system）：`# 当前画像`，四节固定顺序与固定空态：
  ```
  # 当前画像
  ## 关于你
  - 咖啡：爱拿铁（user_said · seq 12 · 2026-12-18）
  ## 挂着的承诺
  - [due 2026-12-20] 给妈妈回电话（promise · seq 30）
  ## 人物
  - 阿哲（朋友）
  ## 程序
  - 周报：先列结论再列明细
  ```
  空节写 `（暂无）`；每节条数上限 20 / 5 / 10 / 10；排序：facts `weight DESC, source_seq DESC, id ASC`；prospects `due_at ASC NULLS LAST, created_seq ASC`；people `created_seq ASC`；procedures `name ASC`。渲染后 `estimateTokens(profile) > 2000` → 从末尾逐条丢并追加一行 `（画像过长，已截断）`。`origin=inference` 的 fact 行尾标 `· 推断`。
- **③ 每轮层**：`history` = 最近 10 轮（P1 不变）；动态 user 消息内容：
  ```
  【此刻】2026-12-18 15:31 · 渠道 M

  【想起的事】
  - [seq 12 · 12-18 15:31 · 你说过] 我爱拿铁
  - [seq 13 · 12-18 15:31 · 她之前说过 ⚠︎非证据] ……（weight 0.6）
  - [seq 14 · 12-18 15:31 · 推断] ……（推测，待核）

  【用户说】我爱喝什么
  ```
  召回 0 条时整段【想起的事】不出现（不是留空标题）；每条一行、带 `seq`、单行 quote ≤ 240 字。行内标签：user_said=「你说过」、tool_output=「查到」、inference=「推断」、assistant_said=「她之前说过 ⚠︎非证据」、episode=「摘要」、procedure=「做法」。
- **blocks（`context_snapshot.blocks`）** 固定五块：`persona` / `profile` / `recall` / `history` / `current`（token 仍 `ceil(chars/4)` 估；真实 usage 取响应）。P1 旧行 `system` / `history` / `current` 原样保留可读。
- `system = stable + "\n\n" + profile`；`messages = [system] + history + [user(dynamic)]`；`hash = sha256(sortedKeys JSON messages)`（公式不变，覆盖召回与画像）；`TurnContext.systemVersion` 进快照。
- **稳定前缀不变性**（测试）：同版本 persona 下，两次不同输入 / 不同召回，两次 `system` 的前 `stable.count` 字节必须逐字节相等。

### 8.3 召回 `RecallIndex` / `RecallPlanner`

```swift
protocol RecallIndex {          // v2 换语义召回不动调用方（D7）
    func plan(_ query: RecallQuery) async throws -> [RecallHit]
}
public struct RecallQuery {
    public var query: String                 // 必填；空/纯空白 → 直接返回 []
    public var kinds: Set<RecallKind>?       // episode | fact | message | procedure | person_fact；nil = 全部
    public var person: String?               // people.id（仅约束 person_fact / facts.about）
    public var since: String?                // ISO8601 ts 下界（含）
    public var until: String?                // ISO8601 ts 上界（含）
    public var limit: Int = 8
}
public struct RecallHit {
    public var kind: RecallKind; public var refID: String; public var seq: Int64
    public var ts: String; public var quote: String; public var origin: RecallOrigin
    public var weight: Double; public var evidence: Bool
}
```
- **Bigram**（`MangoZKit`）：`Bigram.index(_:)` — 中文连续段切成相邻二字组（`"今天天气不错"` → `"今天 天天 天气 气不 不错"`），单字段原样保留，拉丁 / 数字连续段转小写按词保留，标点空白变单空格。`bigram("拿铁")` → `"拿铁"` 单 token。`Bigram.queryExpression(_:)` — 对索引串 token 去重后逐个加双引号、` OR ` 连接（英文字母 / 数字 token 同样加引号）。**对 `[S §04]` 示例的细化**：示例写「整句短语」，但整句短语只在原文逐字包含整句时命中（"我爱喝什么" 召不回 "我爱拿铁"）；改用 OR 后靠 bm25 把命中 token 多的排前，`"拿铁"` 这种两字词仍是单 token 精确命中。
- **查询**：`SELECT kind, ref_id, seq, ts, bm25(recall_fts) AS rank FROM recall_fts WHERE recall_fts MATCH :expr ORDER BY rank LIMIT 64;`
- **回表 + 过滤**（逐条，查不到 / 状态不对 → 丢）：message → `messages WHERE seq = ref_id`（role=user：origin user_said、weight 1.0、evidence true；role=assistant：origin assistant_said、weight 0.6、evidence false）；fact / person_fact → `facts WHERE id = ref_id`（仅 `status='active'`；about=self ↔ fact，否则 person_fact；`person` 给定时 `about = person`；weight = `facts.weight`；origin = `facts.origin`；evidence = origin ∈ {user_said, tool_output}；quote = statement；seq = source_seq）；episode → `episodes WHERE id = ref_id`（仅 active；origin episode、weight 1.0、evidence false、quote = body、seq = created_seq）；procedure → `procedures WHERE id = ref_id`（仅 active；origin procedure、weight 1.0、evidence false、quote = `name：when_to_use`、seq = source_seq ?? 0，seq 为 0 或账本查不到 → 丢）。
- **三条不许**：不返回 `expired` / `deleted`（以及非 active 的 superseded）；不把 `inference` 写成 `user_said`；不返回查不到 seq 的孤儿。
- **重排**：`rel = -bm25`（大者好），`relevance = rel / max(rel)`（候选 ≤0 时取 0）；`recency = 0.5 ** (max(0, now - ts) / 30d)`（30 天半衰，默认值）；`score = relevance × weight × recency`；按 `score DESC, seq DESC, refID ASC` 排序取 `limit`；`quote` 超 240 字截成 `prefix(239) + "…"`。
- `since` / `until` 用解析后的 `Date` 比较（不是字符串字典序）。

### 8.4 证据分级与 grounding

- `RecallOrigin` 六值：`user_said` / `tool_output` / `inference` / `assistant_said` / `episode` / `procedure`。`evidence == true` 仅 `user_said` / `tool_output`。
- `inference`：投影插入 fact 时 `weight = 0.4`（不接受更高）；召回输出保留 `origin=inference`；渲染标「推断」。**永不自动升格**：夜间只写 `growth(propose)`，不写 facts；唯一升格 = 你确认的 `growth(apply)`（落 `origin=user_said`）或新的 `correction`（旧行 superseded）。
- `assistant_message`：进 FTS、可搜，但 `evidence=false`、权重 0.6，不占证据位。
- **grounding**（P2 写入 `assistant_message.payload.grounding`，零额外模型调用）：
  `{"recall_seqs": [12, 14], "evidence_seqs": [12]}` —— 本轮上下文实际给出的召回 seq 与其中 evidence=true 的 seq；无召回时 `{"recall_seqs": [], "evidence_seqs": []}`。`AssistantMessagePayload.grounding` 已存在（`JSONValue`）。
- **夜间抽检**（GroundingTests 的数据来源）：见 §8.5 第 5 步；判分结果汇进 `nightly.payload.audit`（`unsupported` = 无源断言条数，目标 0）。

### 8.5 夜间整理 `NightlyOrganizer`（六步，`[M §03]`）

**触发（P2 无定时器）**：`NightlySchedule.dueDay(now:events:timeZone:) -> String?`
- 本地 23:30 之后（含）→ 候选「今天」；之前 → 候选「昨天」。
- 该天已有 `nightly(ok)` → nil（幂等）；该天已有 `nightly(failed)` → 自动路径返回 nil（**失败不自动重试**，等手动重跑）；该天没有任何业务事件（除 `system`/`nightly`）→ nil（不写空账）。
- 调用点：`AppModel.boot()` 追平之后、以及每个回合成功结束且不处于写状态时，异步调 `nightly.runIfDue(now:)`。P4.7 已由 `WakeScheduler` 接管：boot `reconcile` 补账 + `WakeLoop` 驱动 `.dayRhythmNight` 路径（`runDueNightly` 仍走 `runIfDue`，幂等口径不变）；`MANGOZ_RUN_NIGHTLY=1` 仅 DEBUG 强制手测。
- 手动重跑：`NightlyOrganizer.run(day:force:)`（force 跳过 failed 检查，仍尊重 `nightly(ok)`）；DEBUG 手测钩子 `MANGOZ_RUN_NIGHTLY=1` 启动后强制对 dueDay（否则今天）跑一次。

**步骤**（`day` = 本地日历日，按事件 ts 解析到注入的 `TimeZone` 取 `[00:00, 24:00)` 区间；模型一律 `ModelRequest(model: ModelCatalog.flash, stream: false)`，每晚 ≤ 3 次调用）：

1. **取数**：当天事件按 seq 升序（除 `nightly`/`system`）。若当天业务事件为 0 → 直接写 `nightly(ok, proposals:0, episodes:0, usage 0, audit checked 0)` 并结束（幂等标记要有）。若已存在 `nightly(ok)` → `.alreadyDone`，不写任何行。
2. **压情景**（分步幂等：当天已有 `episode` 事件则跳过模型、直接用已有的）：把 user_message / assistant_message 按「同一段内首条与末条时间差 ≤ 2 小时、且 ≤ 15 条」切段；所有段一次 Flash 请求，要求严格 JSON：`{"episodes":[{"title":"…","body":"…","from_seq":N,"to_seq":M}]}`；解析出 1–5 条（多于 5 取前 5；0 条或 JSON 不合法 → 失败；from_seq/to_seq 必须落在当天且 from ≤ to，否则丢弃该条；全被丢 → 失败）。每条写 `episode` 事件（`id = ep_<IDGen>`, `day`, `title`, `body`, `from_seq`, `to_seq`，source nightly）→ 折 episodes + FTS。
3. **拟提案**（冻结或无提案需求时整步跳过；分步幂等：当天已有 `growth(propose)` 事件则跳过）：先 `RevisionState.isFrozen`（最后一个 `growth(freeze|unfreeze)`），冻结 → 不调模型、0 条。否则一次 Flash 请求（带当天 episode 摘要 + 现有 active facts 摘要），要求：`{"proposals":[{"tool":"user_model.propose","args":{…},"evidence":[12]}]}`。**硬闸三选**：`tool ∈ {user_model.propose, style.note, procedural.learn, relationship.propose, prospective.add}`；`evidence` 非空且每个 seq ∈ 当天账本 seq 集合；`args` 是非空对象。过滤后取前 3 条，逐条写 `growth(propose, tool, proposal_id: gp_<IDGen>, args, evidence)` → 折 growth_proposals（status proposed）。**只提案不生效**（facts/procedures 不动）。`args` 形状：`user_model.propose {topic, statement}`、`style.note {trait, note}`、`procedural.learn {name, when_to_use, steps:[…]}`、`relationship.propose {name, rel, privacy?}`、`prospective.add {kind, title, due_at, expire_at?}`。
4. **到期扫描**：读 `prospects WHERE status='open'`；`expire_at != nil && expire_at < now` → 写 `prospect(op:"expire", id)`；余下 `due_at != nil && due_at ≤ 当天 24:00` 的 id 列表放进最终 `nightly.due`（次日清晨简报候补，P4 用；P2 不写别的）。
5. **抽检 + 收尾**：当天 assistant_message 按 seq 升序取前 3 条；每条用 `ctx_hash` 找 `snapshots/<hash前16位>.json.gz`（找不到标 `snapshot_missing += 1`）；把最多 3 条的（上下文召回 seq 列表 + 回复原文）合成一次 Flash 判分请求：`{"items":[{"seq":N,"unsupported":0,"citations_ok":true}]}`；聚合 `audit = {checked, unsupported, citations_wrong, snapshot_missing}`。随后 FTS `optimize`；清 `cache/`（当前为空，留钩子）；`ticks` 轮转归 P4。
6. **落账**：汇总本次全部 Flash 调用的 usage（`{prompt, completion, calls}`），写 `nightly(day, status:"ok", proposals, episodes, usage, audit, due)` → 只折 events。任一步抛错 → 停止后续步骤，写 `nightly(day, status:"failed", error: 短因, proposals, episodes, usage, audit)`，返回 `.failed(reason)`；不自动重试、不吞（`AppModel` NSLog；状态页文案 P5 接 `NightlySchedule.lastFailed`）。

**并发**：`NightlyOrganizer` 是 actor；与对话回合共用 `LedgerWriter`（actor 串行取号）与 `Projector`（锁串行）；AppModel 只在回合结束时触发，避免与对话抢 Flash / 抢 key。

### 8.6 启动与 persona 门

- `AppModel.boot()` 顺序变为：**读 bundle `persona/` → `PersonaSpec.load(directory:expected:)`**（文件缺失 / sha256 与代码常量不符 / 版本注释缺失 → 抛错，`.personaInvalid(reason)`；**不抢锁、不写账、不建库**；`AppDelegate` 弹 `NSAlert` 说清哪个文件对不上后退出）→ 原 P1 流程（锁 → 修尾 → 取号 → `system(start)` → 开库追平 → UI）。
- `PersonaSpec`：`version`、`stableText`、`render()`（stable + 输出契约）；`sha256` 用 CryptoKit（`MangoZCore` 已 import）。期望常量 P2.1 从实际文件算出后写进代码，两文件各一个。
- 手测钩子（DEBUG）：`MANGOZ_PERSONA_DIR=<dir>` 让 `AppModel.loadPersona()` 绕过 bundle 读临时 persona 目录（验篡改 / 缺文件不启动，不动正式包）。
- 无 session（persona 失败 / 锁被占）时 `applicationShouldTerminate` 直接 `.terminateNow`，不进异步 `shutdown`。
- 旧账本里 P1 的 `context_snapshot.system_version = "p1-draft"` 原样保留可读；P2 起新行写 `persona@v0.2+seed@v0.2`（2026-12-20 升 v0.3 后写 `persona@v0.3+seed@v0.3`；旧 v0.2 行原样保留）。

## 9. 交互规格（P2 增量）

- **M 气泡尾注（2026-12-21 收口）**：正文旁只显示 `  hh:mm`（mono 9、muted）；**不显示 `§seq`**（普通用户看不懂，像乱码）——账本行号只保留在 hover 提示「账本第 N 行」里。气泡正文 12 pt（原 13）、行距 3；正文可拖选、右键复制（`.textSelection(.enabled)`），用户泡 / AI 泡 / 只发图气泡都适用。不改气泡圆角 / 宽度 / 颜色。
- **右键菜单**：`设置… ⌘,` / `重建投影` / 分隔线 / `退出 MangoZ ⌘Q`。「重建投影」→ `AppModel.rebuildProjection()`：`ProjectionSync.rebuildManual`（读全量 → `Projector.rebuild` → 追加 `system(op:"rebuild", detail:"manual")` 折库）→ `refreshFromProjection()`；失败 NSLog；不弹确认（只动投影、账本只多一行）。
- 叙事层（`layers` 按钮）P5 已接（四段：今天 / 承诺 / 朋友 / 状态）；S 小窗、右缘窄标签、钉住 / 闲置 / 热键全部不变。
- 手测钩子新增：`MANGOZ_RUN_NIGHTLY=1`（启动追平后强制跑一次夜间整理，DEBUG 控制）。

## 10. 分步与状态

| 步 | 内容 | 状态 |
|---|---|---|
| P2.1 | 底座与只读 spec：`MangoZKit/Bigram`；`mangoz/persona/constitution.md` + `seed.md` 落盘（初版 8 条 / seed v0.2；2026-12-20 升 v0.3：宪法 + 第 9 条 / seed「说话」改写 / 输出契约加窄窗对话约束）；`PersonaSpec`（sha256 门 / version / render / 输出契约）；启动门（AppModel + NSAlert）；单测：Bigram 两字词与中文切分、Persona 匹配 / 篡改抛 hashMismatch / 缺失抛 missing、stable ≤ 6k | ✅ 2026-12-18（95 用例绿 + 1 live smoke 默认跳过 · xcodebuild warnings=0；反例红：Bigram 截断 → BigramTests 4 断言 + Persona 1 断言红，Persona sha 门改恒真 → 1 用例红；实机：篡改 seed.md 启动弹 NSAlert「MangoZ 没有启动 / seed.md 被改过 期望…实际… / 账本未被改动」→ 点「好」进程退出，`MANGOZ_HOME` 临时目录为空无 ledger/db/logs；`Contents/Resources/persona/` 两文件随包且 sha 与源码一致；无 session 退出走 `.terminateNow`） |
| P2.2 | 事件 payload：`NarrativePayloads`（episode / nightly / growth / prospect / forget / correction 宽松解码 + `.json`）+ `LedgerWriter` 追加方法 + `RevisionState`；`NarrativePayloadTests`（往返、缺字段默认、未知字段忽略） | ✅ 2026-12-18（`NarrativePayloadTests` 7 例绿 · xcodebuild warnings=0；反例红：`GrowthPayload` 解码 `evidence = []` → `testGrowthPayloadRoundTripAndDefaults` 1 失败，还原 `cmp` 一致） |
| P2.3 | 投影折满九表 + FTS：`Projector` 折叠 §6 全表（含 `growth(apply)` 效果、`forget` 三档、`correction` 超集替换、`recall_fts` index/unindex）；`ProjectionSync.rebuildManual`；GoldenTests 扩全事件类型（逐步 == 重放，九表 + FTS 逐行相等；删库重建不调模型）；右键「重建投影」菜单 | ✅ 2026-12-18（`GoldenNarrativeTests` 5 例绿 · xcodebuild warnings=0；反例红：`applyGrowth` 状态 `accepted` 改 `proposed` → 2 用例失败（accepted + golden），还原 `cmp` 一致） |
| P2.4 | 召回与证据：`RecallIndex` / `SQLiteRecallIndex` / `RecallPlanner`（§8.3）；`Narrative` 画像读模型；`RecallTests`（两字词 / 过滤 / 权重 / 孤儿 / 状态排除 / quote 240 / since-until / limit）+ `GroundingTests`（inference 0.4 标推断、不升格、assistant 证据 false 0.6、无源不渲染、seq 可查） | ✅ 2026-12-18（`RecallTests` 11 + `NarrativeTests` 5 例绿 · warnings=0；反例红：`RecallPlanner` 去掉 `row.status == "active"` → `RecallTests` 2 失败（superseded 仍返回），还原 `cmp` 一致） |
| P2.5 | 装配升级：`ContextAssembler` 稳定层 +「# 当前画像」缓变层（上限 / 截断 / 空态）+【想起的事】召回块（带 seq / 标签 / 0 命中省略）+ blocks 五块；`AgentRuntime` 接 `Narrative` + `RecallPlanner`、写 `grounding`；M 气泡尾注（现只显时间，`§seq` 仅 hover）；单测（稳定前缀逐字节不变、profile 排序与截断 ≤ 2k、blocks 正确、空画像文案） | ✅ 2026-12-18（`ContextAssemblerTests` 9 + `GroundingTests` 5 + `AgentRuntimeTests` 增例等共 133 用例绿 · xcodebuild warnings=0；反例红：召回标签「你说过」改「你说」→ 3 用例失败，还原 `cmp` 一致；未做 UI 实机——按 boss 口径 P2 不测 UI） |
| P2.6 | 夜间整理：`NightlyOrganizer` 六步 + `NightlySchedule.dueDay` + App 钩子（boot / 回合后 / `MANGOZ_RUN_NIGHTLY=1`）；`NightlyTests`（同 day 幂等、失败写 failed 不吞、冻结跳提案、>3 截断、无 evidence / 孤儿 evidence 丢、分步幂等不重调模型、到期 expire + due、抽检入 audit、空日直接 ok、20:00/23:31 触发判定）；`NightlySchedule` FixedClock 测试；README 更新（P2 功能 / 已知限制 / 手测钩子） | ✅ 2026-12-18（`NightlyTests` 11 例绿 · 全量门禁 144 cases 绿 · xcodebuild warnings=0；反例红：`dueDay` 边界 `>=` 改 `>` → `testNightlyScheduleDueDayBoundaries` 1 失败，还原 `cmp` 一致；未做实机与真 Flash） |

## 11. 门禁与手测

`scripts/gate.sh` 不变：`swift test`（MangoZKitTests + MangoZCoreTests 含 Golden）→ `xcodebuild build`（warnings 逐条看）→ 失败摘要。每个新断言先造一次红（P0 D9）。

必须有的单测（每条都先红过）：
- **Bigram**：`bigram("拿铁") == "拿铁"`；`bigram("今天天气不错") == "今天 天天 天气 气不 不错"`；单字 / 拉丁转小写 / 标点变空格；查询表达式去重加引号 OR。
- **Recall**：两字词「拿铁」命中 user_message 且带 seq；`inference` 权重 0.4 排后并保留 origin；assistant 消息可搜但 evidence=false、权重 0.6；`expired` / `deleted` / `superseded` 不返回；孤儿 FTS 行不返回；`kinds` / `person` / `since` / `until` / `limit` 过滤；quote ≤ 240；降权 weight 0.3 掉到后面；空 query 返回 []。
- **GroundingTests**：`inference` 永不自动升格（nightly 只写 growth_proposals、facts 不变；唯一升格走 `growth(apply)` → user_said 或 correction）；自己的话不算证据（不进 evidence 集）；召回为空时上下文不含【想起的事】/ 画像空态为 `（暂无）`；`grounding.recall_seqs` 每条能在召回结果与账本里查到；夜间 audit 的 `unsupported` 落进 `nightly.payload.audit`。
- **NightlyTests**：同 `day` 第二次 `run` → 不写任何新事件（幂等）；`nightly(failed)` 后自动路径不重跑、force 可重跑；冻结（最后一个 `growth(freeze)`）→ 0 条提案但情景照写；模型返回 4 条提案 → 只写 3 条；无 evidence / evidence seq 不在当天 → 丢弃；当天已有 episode → 不调模型（mock 调用计数断言）；到期 `expire_at < now` 写 `prospect(expire)`，`due_at ≤ 日终` 进 `nightly.due`；空日写 `nightly(ok, proposals:0)` 不调模型；失败写 `nightly(failed)` 且不留半截提案。
- **投影 / Golden**：全事件类型（user/assistant/snapshot/episode/growth propose+apply+reject+freeze/unfreeze/prospect add+expire+remind/forget demote+expire+delete/correction/nightly/system）逐步 apply == 整库 rebuild，九表 + `recall_fts` 逐行相等；删库重建 == 原库；重建过程 mock 模型调用次数为 0；`growth(apply)` 五类 tool 的效果表字段对；`forget(delete)` 删 FTS 行且召回不返回。
- **ContextAssembler**：同版本两轮不同输入 / 不同召回 → `system` 前 `stable.count` 字节相同；`systemVersion == persona@v0.3+seed@v0.3`；`blocks` 恰为 `persona / profile / recall / history / current`；profile 超 2000 token 截断并带「（画像过长，已截断）」；召回行格式带 `seq` 与标签；`origin` 标签映射六种。
- **Persona**：正确目录加载成功且 version / render 含宪法与 seed；篡改一个字节 → `.hashMismatch`；删文件 → `.missing`；缺失 version 注释 → 报错；stable token ≤ 6000。

手测：
1. 首启：`ledger-0001.jsonl` 第 1 行仍是 `system(start)`；M 气泡尾注只有 `hh:mm`（不显示 `§seq`；hover 提示「账本第 N 行」）；正文 12 pt、可选中复制。
2. 发「我爱拿铁」→ `MANGOZ_RUN_NIGHTLY=1` 启动（或等 23:30 后）：账本多 `episode` / `growth(propose)` / `nightly(ok)`；再重启不重复跑（无第二条 `nightly(ok)`）；`db` 里 `episodes` 有行、`growth_proposals` status=proposed。
3. 新回合发「我爱喝什么」→ 最新 `snapshots/<hash>.json.gz` 里 system 以宪法 + seed + `# 当前画像` 开头、user 消息里有【想起的事】且带 `[seq N · … · 你说过]`；回复提到拿铁；`assistant_message.grounding.recall_seqs` 含该 seq。
4. 退出 → 删 `db/mangoz.sqlite` → 重启：`system(rebuild, detail "database missing")`，M 历史一条不少，召回命中照旧（不调模型）；右键「重建投影」再跑一次 `system(rebuild, detail "manual")`。
5. 改 `mangoz.app/Contents/Resources/persona/seed.md` 一个字节重启：弹错说明文件对不上、不写账、不建库、进程退出。
6. 断网/占位 key 触发夜间失败：账本多 `nightly(failed, error)`，不重试；恢复后 `MANGOZ_RUN_NIGHTLY=1` 可重跑补上 `nightly(ok)`。
7. 截图核对 M 气泡尾注（仅时间）与右键菜单「重建投影」；S / 右缘窄标签 / 钉住 / 30 s 闲置 / ⌥Space 回归不变。
8. （真 Flash，可选）真 key 跑一次夜间：`episodes` 1–5 条、提案 ≤ 3 条且每条 evidence 都在账本里、`nightly.usage` 有数。

未验：真 Flash 夜间整理的实际输出 JSON 稳定性（mock 覆盖解析路径，真模型只在手测第 8 项验）。已验（P2.1）：`mangoz/persona/` 作 folder reference 会拷进 `Contents/Resources/persona/`，目录结构保留。

## 12. 已知风险 / 遗留

- **召回查询是 OR 不是整句短语**：对 `[S §04]` 示例的细化（见 §8.3）；单句里「什么」「我」这类高频 bigram 会带进噪音候选，靠 bm25 + weight + recency + top 8 兜；dogfood 第一周按真实问法调（必要时加停用 bigram 表）。
- **默认值先按推荐落盘**（都可调，改就是新默认）：切段 2 小时 / 15 条、情景 1–5 条、提案 ≤ 3 条、recency 半衰 30 天、画像上限 20/5/10/10 与 2000 token、抽检 3 条、`nightly` 23:30。来源：`[M §09]` 的未定项本轮全部取默认。
- **`growth(apply/reject)` 的投影效果在 P2 定死**，P6 的工具 / 确认卡 / 预算 / 7 天过期只负责产出事件（`reject(reason:"expired")` → status `expired`）；P6 已按此定稿（`docs/P6-functional-design.md` §5 / §8.3，payload 形状不变，仅工具 args 增可选 `conf` / `origin`）；若要改 args 形状，改 `Projector` 一处 + 测试，payload 只增不改。
- **`people` 锚**：P2 只由 `growth(apply: relationship.propose)` 建；P6 的 `relationship.propose` 确认卡与 P5 朋友读模型接同一张表（onboarding 七题不含朋友；见 `docs/P6-functional-design.md` §4.2 / §5.3）。
- **夜间触发不是定时器**：P2 只在 boot + 回合结束时用时间判定补跑/触发；P4.7 的 `day_rhythm·night` 已接管调用点（`WakeLoop` + boot `reconcile`），`NightlyOrganizer` 接口不动；`ticks` 轮转与侧账归 P4（已落）。
- **抽检依赖快照**：`snapshots/` 30 天 / 200 份裁剪下当天快照一定在；若被手动删 → 计入 `snapshot_missing` 不失败整晚。判分本身用 Flash，失败按第 5 步失败走 `nightly(failed)`。
- **`recall_fts` 不加列**：evidence / 状态靠回表推（`messages.role`、`facts.origin/status`），FTS 行不随状态删；孤儿行只增不减（除 delete/scrub），查询侧丢弃。
- **真模型未验**：夜间 3 次 Flash 调用的提示词与 JSON 解析用 mock 全覆盖，真 Flash 只到手测第 8 项；`MANGOZ_LIVE_SMOKE` 的 P1 模式不变。
- **P2a 接口**：`ChatMessage` 现只 `{role, content: String}`；P2a 要把带 blob 的消息扩成多模态 content part，装配顺序 / 稳定层 / 画像不受影响；`blobs/` 目录归 P2a 的 `AppPaths.prepare`。
- **旧快照兼容**：P1 的 `context_snapshot` 行 `system_version=p1-draft`、blocks 为 `system/history/current`；P2 起五块，回放按行读，不改旧行。
- **未核对源码**：`Bigram` 在 raw 写「Y 验证过」，MangoX 仓库不在本工作区，P2.1 按 `[S §04]` 的规格自己实现（不依赖 MangoY 现成文件）。
- **模型与思考强度**：P2 的 `ModelCatalog.chat / flash` 是固定两线；按场景切模型 / 选思考强度归 `docs/P2b-functional-design.md`（设置窗，作为 P2 的请求补丁；三只都在 MiniMax 同一端点、同一把 key：`M4` / `DeepSeek-Flash-1214` / `M3.1-Flash`）。P2 的 `SnapshotDocument.model` 会被 P2b 扩为 model / thinking / params；P2.1 不改协议形状。
