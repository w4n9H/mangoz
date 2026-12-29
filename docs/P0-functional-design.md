# MangoZ 研发总纲（P0：方向、决策与阶段顺序）

> 状态：草案 v1.3 · 2026-12-19（v1：语音与图片入 v1，见 D10 / P2a；v1.2：图片生成作第 33 个工具 `generate_image` 进 P3（Q7 改口），tools 口径照 P3 草案 §4；**v1.3（2026-12-19）：`web_search` / `web_fetch` 改走 DeepSeek 独立 Search & Fetch API（第二把可选 key，设置窗录入；未配则请求 `tools` 不含这两个工具；对话 / 生图 / 语音仍 MiniMax 主线不动），见 Q8 / D4 / D8 / §7**）；**v1.4（2026-12-19）：P3.4 拍板手写 loop 步数上限由 12 改为默认 200（`AgentRuntime.defaultMaxSteps`，可配；绕圈 3 次 / 10 分钟墙钟照旧），D4 / 风险表同步**）；**v1.5（2026-12-21）：P6 设计草案落盘（`docs/P6-functional-design.md` v1.0，待开工 P6.1–P6.7，待拍板 Q1–Q15）；D3 关系初始（L2）改落缓变层 `Narrative.profile` 的 `## 关系初始`（不改稳定层 / `system_version`）；D5 与 P6 行同步合计预算口径（自动修订 ≤3 条/ISO 周、提问与 `ask` 合计 ≤2 次/天）与探针挂 2 自动冻结；Q2 收口为第一封信作她的第一行（通常 seq 3，不抢 `system(start)` 的 seq 1）**）；**v1.6（2026-12-21）：P7 设计草案落盘（`docs/P7-functional-design.md` v1.0，待开工 P7.1–P7.7，待拍板 Q1–Q10）；§4 P7 行口径不变（连接器日历 + 邮件 / 30 条回归集 / 五维记分卡 / W1–W4 闸门与五条红线），schema 保持 v4 / 15 类事件不变**）；**v1.7（2026-12-21）：P7 设计草案 v1.1——把「设置并入 M 第二层（与叙事层同级、分类页签：模型 / 工作区 / 叙事 / 成长 / 连接器 / 评估）、移除独立设置窗」提为 P7.1 最优先；步号顺延 P7.1–P7.8，开放问题 Q1–Q11**）
> 输入：`docs/raw/` 10 份设计稿（2026-12-17 ~ 12-18）+ MangoX 已实现件（§7 末尾）
> 本文档只回答三件事：**定死哪些技术决策、各阶段按什么顺序推、每阶段的通过条件**。实现细节留给各 Pn 文档；正文 `[S §04]` 这类标记 = 该条结论的出处（别名见 §7）。

---

## 1. 定位与边界

**一句话**：macOS 原生、常驻菜单栏的**个人智能体** —— 没有「新建会话」，只有一条只追加的一生流：所有对话、工具调用、定时触发、生活事件都进唯一一本 JSONL 账本；叙事是从账本投影出来的视图；上下文每轮重装。`[N §00–§01]`

**贯穿全产品的主轴**（判定一切功能该不该做的唯一标准）：
> 留下的东西都先变成账本里的一行；SQLite、叙事投影、界面列表全是这一行读出来的视图。**视图可以删，账不能。** `[S §00][N §07]`

**非目标（v1）**：
- 不接视频 / 实时通话；**语音输入（ASR：你说话 → 文字给模型）与图片理解在 v1 内**——MangoX 已验证、MiniMax 原生多模态，见 D10 `[MX]`
- 不让她出声：TTS / 语音时刻 / 音色 v1 不做，语音输出后置 `[P §02]`
- 不上向量召回（FTS5 + bigram；接口留 `RecallIndex`）`[S §04]`
- 不上 computer use（v1 不上线，届时候选参考 MangoX 现成框架）`[T §06]`
- 无 Agent 框架、无 MCP：工具全在 Swift 里，手写 loop `[S §00]`
- 只做 macOS、数据本地、暂不上架（不进沙盒容器）`[S §02]`
- 图片生成作为第 33 个工具 `generate_image` 进 P3（Q7 2026-12-18 改口：`external`、每张确认卡、档位归设置窗；见 `docs/P3-functional-design.md` §8）

> raw 已同步这一口径：`[R §02]` 多模态卡（`MULTIMODAL`，替代原「音频 / 图像 / 视频 v1 不接」）、`[U]` 输入条（图片 + 麦克风）；`[P §02]`「语音音色后置」不动——v1 只做「听你说」，不让她出声。

**三代关系**：MangoX（AI 工作台，任务·回合，主动干活）→ MangoY（画布·知识库，被问才答）→ **MangoZ（个人助理，关系·时间，连续一生、有自己时钟）**。同族栈、复用 `MangoZKit` 底座（EventLog / PathGate / UrlGuard / Bigram / WebFetch），但调度模型是新的：她得自己决定什么时候醒、什么时候才开口。`[N §01][S §01]`

---

## 2. 命名约定

raw 里的 `v0.x` 是**设计稿版本**（已拍板 v0.2：人格宪法 / 唤醒表 / 做事工具 / 自我叙事；仍 v0.1 草案：存储 / 运行时 / 记忆落地 / 评估 / 回看；UI 原型 v0.2），**不是研发阶段**。

| 术语 | 含义 |
|---|---|
| `P1–P7` | 研发阶段（本文 §4）；一阶段一份 `docs/Pn-functional-design.md`、一波提交、不并行 |
| `W1–W4` | dogfood 四周（只读周 / 影子周 / 开口周 / 伸出去周），是**能力开闸顺序**，不是开发阶段 `[E §03]` |
| `M0–M2` | 不用——那是 MangoY 的里程碑叫法，MangoZ raw 未设里程碑 |

---

## 3. 定死的技术决策

每条给：结论 / 理由 / 后果 / 被否决的反方案。这些是后续阶段的地基，**有异议在对应阶段开工前提**。

### D1 · 账本唯一真相：JSONL 只追加，SQLite 只是投影

- **结论**：全部在 `~/.mangoz/`。主账本 `ledger/ledger-000N.jsonl`：append-only，满 64 MB 换卷，`seq = max(seq)+1`，一事件一行、8 字段信封（v / seq / ts / turn / type / source / origin_seq / payload）+ 16 类事件（P11 增 `self_note`）。`ledger/ticks.jsonl` 是侧账（心跳 / 空转，7 天轮转、可丢）。`db/mangoz.sqlite` 是投影（9 张表 + 1 张 FTS5，删了自动从账本重建）。`blobs/` 按 sha256 存大对象、`snapshots/` 存每轮发出去的上下文。**唯一允许改写旧行的是你点名的硬删 `mangozctl scrub`**：追加 `forget(delete)` + 重写该卷把原行换成「已抹除」的壳 + 清 FTS / snapshots。`[S §02–§06][M §06][N §01]`
- **理由**：「她为什么醒 / 为什么这么说 / 为什么变成这样」都要能沿 `seq` 查回原文；只有只追加账本才能让撤销、纠正、回放、重建都是真的。
- **后果**：唯一写入口 `LedgerWriter`（每行 fsync）；启动从卷尾取 seq、**不许 count+1**（MangoY 的坑）；投影失败不回滚账本，启动按 `meta.last_seq` 追平；`GoldenTests` 要求「逐步 apply」与「整库重放」逐表相等。
- **否决**：SQLite 单写 + JSONL 只做导出；两份都当真源；可改旧行。

### D2 · 形态：单进程菜单栏 App + 可 headless 单测的 SPM Core；UI 只留 S + M

- **结论**：`mangoz`（App target，SwiftUI @main、NSStatusItem）+ `MangoZCore`（**不 import SwiftUI / AppKit**）+ `MangoZKit`（从 X / Y 搬来的底座）。依赖方向 App → Core → Kit。UI 只有两态：**S** 菜单栏小窗 322 pt（一行状态 + 至多一件等你确认的 + 输入框）、**M** 贴边面板 420 pt（聊 + 回看，缩回是右缘一枚窄标签）。没有左栏 / 统计 / 展开态；叙事是 M 里第二层（右上 layers）。全屏应用里只留菜单栏图标 + 热键 ⌥Space，不做边缘悬停。`[S §01][U]`
- **理由**：32 工具、装配、投影重建、离线回归集都要能在没有界面时跑单测；界面只是账本与投影的只读视图。
- **后果**：状态变化只走 `LedgerWriter.append`，UI 只订阅投影快照、发命令、不写库；时间与 ID 一律 `Clock` / `IDGen` 注入；第三方依赖 0（系统 libsqlite3 + Foundation）；单实例 `flock .lock`；Keychain（2026-12-21 起两把 key 合并存一条 `app.mangoz.vault / v1`，JSON 逻辑键 `minimax`（对话 / 生图 / 语音）与 `deepseek`（可选联网工具 key），每次重新编译只授权一次；老 `app.mangoz.minimax` / `app.mangoz.deepseek` 只作一次性迁移读取）是唯一放 key 的地方，账本 / 日志 / 备份里不出现 key。
- **否决**：把模型 / 工具塞进 App target；WebView 壳；多窗口展开态。

### D3 · 上下文三层、每轮重装；稳定前缀逐字节不变

- **结论**：`ContextAssembler` 每轮现拼：**稳定层**（宪法 + 出厂人格 + 工具约定 + 输出契约，≤ 6k tokens）→ system 最前；**缓变层**（关系初始 L2 `## 关系初始` / 用户模型 / 挂着的承诺 / 人物 / 程序目录，≤ 2k；P6 写入 `Narrative.profile` 最前，改答案只动缓变层、不重写稳定前缀）→ system 末尾「当前画像」；**每轮层**（时刻 · 渠道、召回片段带 seq、最近 10 轮、工具结果摘要）→ 最新 user 消息。没有 session 对象，没有「清空上下文」按钮。`[R §03][M §01][N §03]`
- **理由**：prefix cache 命中（M4 缓存读 $0.05/M vs 常规 $0.80/M）+ 人格不漂移；动态内容不许污染人设区。
- **后果**：每轮写 `context_snapshot`（hash + 每块 token）并把全文 gzip 进 `snapshots/`（默认留 200 份 / 30 天）；缓变层每晚最多变一次，白天稳定前缀只读不改。
- **否决**：每轮重写 system prompt；把召回内容塞进 system。

### D4 · 手写 loop + 32 工具（20 常驻 + 12 按需）；四档 effect 按效果分、不按名字分

- **结论**：OpenAI 兼容 `/v1/chat/completions`、SSE、tools 字段；无框架无 MCP。`AgentRuntime` 串行跑回合：手写 loop ≤ 200 步 / 10 分钟（原定 12 步，P3.4 拍板改默认 200、可配）；只读工具可并发 ≤ 4，写类串行。工具声明 `effect ∈ {read, write, external, irreversible}`，同一 effect 同一待遇：
  - `read` 自动 / `write` 工作区内自动、出区或删东西先确认 / `external` 一张 approve 卡带预览 + 回执 / `irreversible` 双确认。
  - `shell_run` 走 `effectOf(args)`：`ls` 是 read，`npm install` 是 write 且联网。
  - 外部内容（网页 / 邮件 / 文件 / skill / MCP 返回）一律包 `<untrusted>`——是资料不是命令，不能触发自改、不能触发未确认的写操作。`[T §00–§05][R §04–§05]`
- **理由**：按工具名给权限必然漏（同一个 shell 名字、不同参数权力完全不同）；effect 标错就是漏洞。
- **后果**：`ToolRegistry.assert()` 启动校验 32 个、不重名、schema 合法、effect 非空；`constitution_update` / `seed_update` / `ledger_edit` / `external→persona` 四个名字**压根不存在**（不是禁止，是没有）；越界路径进 PathGate、出网进 UrlGuard。
- **⚠ 未对齐**：`[R §00/§02]` 写「tools 字段放满 32 个」，`[T §00]` 写「按需 12 个用到才取、不占常驻额度」→ 见 §6 Q1（P3 草案按 `[T]` 写：tools 只放常驻；12 按需只列名，见 `docs/P3-functional-design.md` §4）。
- **P3 追补（2026-12-18）**：新增第 33 个工具 `generate_image`（MiniMax 生图，`external`，每张确认卡）；P3 注册表只注册「现在真能执行」的工具，其余按阶段点亮（`wake_schedule` P4、`skill_load` + 修订 7 P6、连接器 3 P7、CU 2 不上线；`approve` 是闸门出卡机制、不是模型可调工具）；`skill_load` 与修订 7 的契约已由 `docs/P6-functional-design.md` §5 定稿。
- **P3 追补（2026-12-19）**：`web_search` / `web_fetch` 走 **DeepSeek 官方独立 Search & Fetch API**（`https://api.deepseek.com/v1/tools/search`、`/v1/tools/fetch`；照搬 MangoY `ToolsClient` 的 `SearchClient` / `FetchClient` / 重试 / 截断）；DeepSeek key 可选、只在设置窗录入（Keychain `app.mangoz.deepseek / apiKey`）；**未配 key 时请求 `tools` 不含这两个工具**（P3 可调 16 项；配了 18 项），稳定层「工具约定」同源省略；不用 MiniMax Anthropic 端点的服务端 `web_search`。对话 / 生图 / 语音仍 MiniMax 主线、同一把 key 不动。详见 `docs/P3-functional-design.md` §4 / §10 / §13.5。
- **P7.6 追补（2026-12-24 工具瘦身）**：工具目录 33 → 24（常驻 16 = 可调 15 + `approve` 机制 1；按需 8 = 连接器 2 + 修订 6）：砍 `screen_capture` / `screen_act` / `connector_subscribe` / `ledger_read` / `growth_freeze` / `skill_load`；`job_start/status/cancel` 合为 `job(action:)`；`narrative_recall/project` 合为 `narrative_read`。修订工具 7 → 6（冻结 / 解冻在设置「成长」页开关，账本事件工具名仍 `growth_freeze`）；`web_*` 条件启用后请求工具 15（配 key）/ 13（未配）；用户回合 steady 23 / 21、W1 15 / 13、W2·W3 17 / 15。现行口径见 `docs/P3-functional-design.md` §4。

### D5 · 人格四层 + 自我叙事六层；成长只走 6 个修订工具（P7.6 瘦身后；P0 初稿 7 个）

- **结论**：
  - 人格：L0 宪法（9 条，不可改；第 9 条「说人话：窄窗聊天，不是写文档」）/ L1 出厂人格（名字、底色、说话（像发消息、默认一两句）、脾气、禁语；不可改）/ L2 关系初始（onboarding 7 题，可跳过，随时可改）/ L3 成长层（只能走修订工具）。L0 / L1 是带版本的只读 spec 文件，启动校验 sha256，对不上不启动。`[P §00–§04]`
  - 叙事六层：用户模型 `facts(about='self')`、情景 `messages + episodes`、程序 `procedures`、前瞻 `prospects`、工作（只在内存，回合结束丢）、原始档案 `ledger-*.jsonl`。每条投影带 `source_type / source_ref(seq) / observed_at`；`inference` 权重 0.4 且标注、永不自动升格；**她自己说过的话不算证据**。`[M §00][N §05]`
  - 修订工具 6 个（P7.6 瘦身后；原 7 个含 `growth_freeze`，已砍——冻结走设置「成长」页开关，账本事件工具名保留）：自动——`style_note`（必带 evidence）、`procedural_learn`（两者合计 ≤ 3 条 / ISO 周）、`question_ask`（与 `ask` 合计 ≤ 2 次 / 天）；需你确认——`prospective_add`、`relationship_propose`、`user_model_propose`。夜间整理每晚最多 3 条提案、每条 ≥ 1 个 evidence seq。`[P §04][M §05]`（契约与预算口径见 `docs/P6-functional-design.md` §5–§6）
  - 遗忘三档：降权（`weight = 0.3`）/ 失效（`status = 'expired'`）/ 硬删（scrub）。承诺不衰减、到期才触发；5 条漂移探针每周跑，挂 2 个 → 自动冻结成长（可随时解冻；`docs/P6-functional-design.md` §7）。`[M §06][P §05]`
- **理由**：她可以变，但改的是带出处的记录，不是 prompt 原文；每一步落账、可审、可回滚。

### D6 · 只有七条唤醒路径、三道门；醒 ≠ 开口；审批生来异步

- **结论**：七条路、没有第八条：`user_message`（直接开口、随时打断）/ `connector_event` / `prospective_due` / `self_scheduled` / `heartbeat`（08:00–23:00 每 30 分钟，31 次）/ `day_rhythm·morning`（08:00，有事才给、每天最多一份）/ `day_rhythm·night`（23:30 夜间整理，不开口）。醒来先过三道门：**有事吗 / 能说吗（静默 23:30–08:00、刚聊过 1h、预算）/ 说得出处吗**；全过才开口，不过只在侧账留一行。`[W §00–§04]`
- 自定唤醒 `wake_schedule` 必须挂在一个未完成的 `prospective_id` 上（无主驳回）；≤ 5 次/天、单目标 ≤ 3 次、退避 1×→3×→6×、过期放弃。`[W §02][W §04]`
- `approve` / `ask` 立刻回 pending 结束本回合；审批 30 分钟过期默认拒；**批准 = 新一次醒来**（新回合按 `origin_seq` 执行，幂等只做一次）。`[R §06][T §03]`
- **理由**：MangoY 的 30 秒看门狗掐死长等待是反例——模型请求寿命 ≠ 审批寿命；醒来是常态，开口要理由。
- **后果**：五个计时器各管各（流空闲 60s / 请求 300s / 单工具 30s / 审批 30min / 回合 10min·200 步）；取消 = 真的没发生（每个 `await` 后检查，不写 `done`、不写半条回复）；合盖补账：心跳不补、到期前瞻必补、错过的自定唤醒只追一次。`[R §07][W §05]`

### D7 · 检索用 FTS5 + 中文 bigram，v1 不上向量

- **结论**：写入与查询过同一个 `Bigram`（"今天天气不错" → "今天 天天 天气 气不 不错"）；统一一张 `recall_fts`（messages / episodes / facts / procedures）；`bm25 × weight × recency` 重排，top 8，每条 `quote ≤ 240 字`；**没有 seq 的片段进不了上下文**。`[S §04][M §04]`
- **理由**：FTS5 自带 trigram 三字起才命中，「拿铁」「阿哲」这种两字词搜不到；向量带索引更新 / 模型版本 / 重建成本，v1 用不上。
- **后果**：`RecallIndex` 协议先留，v2 换语义召回不动调用方；她的回复进 FTS 但 `evidence = false`、排序权重 0.6。

### D8 · 模型路由：MiniMax M4 干对话，M3.1-Flash 干杂活

- **结论**：对话与工具 loop 用 `MiniMax-M4`；心跳「有事吗」判定、夜间整理、抽检用 `MiniMax-M3.1-Flash`。两条路同一个 `ModelClient`（OpenAI 兼容 `/v1` + SSE，`reasoning_content + tool_calls` 原样带回，再补 `role:"tool"`）。key 只在 Keychain。`[R §02][S §02]`
- **理由**：贵活与便宜活分开——心跳一天 31 次，省下一个量级，随时可把某条线改回 M4。
- **后果**：流错 / 429 / 5xx 退避 1s→2s→4s 最多 2 次；参数错不重试，把校验错误回给模型改一次；视频 v1 不接；语音与图片走 D10。baseURL 沿用 MangoX `https://api.minimaxi.com/v1`（Q3）。
- **P2b 追加（2026-12-18）**：路由改成按场景可在设置窗切（`chat` / `nightly` / `heartbeat`），每场景选模型 + 思考强度；模型目录 = MiniMax 官方同一端点、同一把 key 下的三只（`M4` / `DeepSeek-Flash-1214` / `M3.1-Flash`，后者是 MiniMax 官方部署，不是独立 DeepSeek API、不加 key）；默认值沿用本条的贵 / 便宜切分（对话 M4、心跳 M3.1-Flash、夜间 DeepSeek-Flash-1214）；不自动降级。详见 `docs/P2b-functional-design.md`。
- **P3 追补（2026-12-19）**：对话 / 生图 / 语音的模型接口与 key **不切 DeepSeek**（主线仍 MiniMax）；仅联网两工具 `web_search` / `web_fetch` 走 DeepSeek 独立 Search & Fetch API（第二把可选 key `app.mangoz.deepseek / apiKey`，见 Q8 / D4）。

### D9 · 工程纪律（沿用 MangoY P0 D8；raw 未写，本文补）

- **结论**：版本从 `0.1.0` 起；一段做完、门禁全绿 → **停下等拍板再 commit**，不自动 commit；一阶段一份 `Pn-functional-design.md`、一波提交、不并行；门禁三件 = `swift test`（MangoZCore，含 GoldenTests）+ `xcodebuild build`（App）+ 手测清单；每个新断言先造一次红；提交信息规范见 README「提交规范（commit）」（`type(scope): 中文摘要`，2026-12-24 定）。
- **理由**：单人、无 review —— 门禁是唯一第二双眼睛（而它只管一半，剩下一半归逐行读 diff）。

### D10 · 语音输入与图片理解 v1 就做：你说话 / 贴图，走 MiniMax、搬 MangoX 实现

- **结论**：
  - **语音输入（ASR，只做输入）**：M 输入条左侧麦克风 `[U]`；点一下开始、再点结束（不按住、不用 VAD），60 秒自动停且**不丢已说的**；录音 → MiniMax `POST /v1/speech_to_text`（multipart，模型 `asr-1.0`，超时 30 s）→ 文本**只插进草稿光标处、永不自动发送**；识别成功即删录音，失败才临时留到重试成功或放弃；四种失败（无权限 / 无设备 / 服务端错 / 空文本）各有文案。`[MX: SpeechInput.swift, MiniMaxClient.swift]`
  - **图片**：粘贴 / 拖入 → 存 `blobs/<sha256>`，账本消息 payload 只记 `blob` 引用（sha256 / bytes / mime），装配时随该条消息以多模态 content 发给模型；读图是 read 级、自动，不触发写；删 blob 后回看显示「缺 blob」，不崩。`[MX: PiRpcTransport.swift:3495]`
  - **落账形状**：`user_message.payload` 沿用 `channel`（加值 `voice`）+ 可选 `blob`，与现有事件信封和 blob 约定一致 `[S §02–§03]`；**录音不入账本、不进 blobs**。
  - **key**：与对话同一把 MiniMax capability key，放 Keychain；baseURL 沿用 `https://api.minimaxi.com/v1`（`ProviderPresets.swift:88`，同时回答 Q3）。
- **理由**：MangoX 已跑通（ASR / 图片随消息）可直接搬；MiniMax 原生多模态，「听我说 / 看截图」不是加戏，是这套「在场」的基本感官。**只做输入、不做输出**：她开不开口是唤醒表和人格的事，不是嗓音的事。
- **后果 / 已知坑**：ASR 对专名不靠谱（MangoX 实测 12 句错 3 句，`TiDB → tiktok`）→ 只填草稿；录音不长期留（隐私）；ASR 30 s 与生图（以后）耗时差一个量级，超时分开定。
- **否决**：识别结果自动发送；录音常驻留盘或写进账本 blobs；用系统 `Speech.framework` 兜底（MangoX 未测过）；v1 顺带做 TTS / 语音时刻（`[P §02]` 音色后置，不做）。

---

## 4. 阶段顺序

| 阶段 | 主题 | 产出（人能看到什么） | 门禁 |
|---|---|---|---|
| **P1** | 地基：账本 + 投影 + 最小壳 | `MangoZCore` 包（Ledger / Projection / Runtime 骨架）+ S 小窗 / M 面板壳 + 发一句 → 落账 → 回一句 | `swift test` 绿（追加 / seq 续号 / 重建 / 取消不落 done）；手测：kill -9 重启 seq 不断、删 `mangoz.sqlite` 重启逐表重建、单实例锁生效 |
| **P2** | 叙事与装配：六层投影 + 召回 + 夜间整理 | 她「记得你爱拿铁（seq 1536）」、每条带 seq；删投影一键重建；persona spec（宪法 + seed）落成只读文件 | 召回单测（两字词 bigram 命中）；GroundingTests（无源断言 0、inference 不升格、自己的话不算证据）；夜间整理幂等（同 day 不重跑）；重建逐表相等 |
| **P2a** | **P2 的输入补丁（D10）**：语音输入 + 图片理解 | M 里对麦克风说一句 → 字落进草稿；贴一张报错截图她读得懂 | 识别成功即删录音 / 失败保留 / 只填草稿不发送（纯函数测）；图片落 blob sha256、账本只存引用、删 blob 显示「缺 blob」不崩；无设备 / 拒权限 / 空文本各有文案 |
| **P2b** | **P2 的输出补丁（D8 追加）**：按场景切模型 + 思考强度（设置窗；MiniMax 官方三只 `M4` / `DeepSeek-Flash-1214` / `M3.1-Flash`） | 设置窗每个场景（对话 / 夜间整理 / 心跳）各选一只模型、一档思考；换对话模型不影响她记得的东西 | 配置事件折 `meta.models` 且重建一致；三只同端点同一把 MiniMax key；不支持的思考档不出现；快照记 model / thinking / params，`reasoning_content` 不落账；不自动降级 |
| **P3** | 工具与闸门：20 常驻 + 7 修订 + 四档 effect + 异步卡 + 第 33 个工具 `generate_image`（MiniMax 生图）+ `web_search` / `web_fetch` 走 DeepSeek 独立 API（可选 key，未配不发这两个 tools） | 让她查文件、跑只读命令；写先出卡、批准才做、留回执；说「画一张…」出确认卡（带单价）、批准后出图；配了 DeepSeek key 能搜网页、读网页正文 | GateTests（越界路径 denied 且盘上无副作用）；ApprovalTests（31 分钟 → 过期默认拒；61 秒流空闲 → 重试）；CancelTests（取消后账本无 done / 半条回复）；生图（两档请求体 / 两套错误体 / 不重试 / 落 blob 不留 base64）；WebToolsTests（DeepSeek 请求形状 / 未配 key 时 tools 16 项不含 web / 配了 18 项） |
| **P4** | 唤醒与节律：WakeScheduler + 三道门 | 23:20 她自己醒来看 CI；白天有事才说；侧账一天 31 行 | 七条路全覆盖 + 负例（无主自唤醒被拒、第 6 次转确认卡）；模拟时钟走 24h：ticks 31 行、主账开口 ≤ 3、静默时段 0 开口 |
| **P5** | 回看与关系层：折叠事流 / 承诺卡 / 朋友抽屉 / 状态页 / 主权 | 「今天」往下滚就是过去、点开回到 seq；承诺挂墙上；导出包带得走 | 折叠不改账（展开 = seq 原文）；scrub 单测（追加 forget + 重写卷换壳 + 清 FTS / snapshots，seq 空号保留）；导出 → 导回 roundtrip 一致；8 个状态页文案走查 |
| **P6** | 成长与人格：onboarding + 7 修订工具 + 预算冻结 + 漂移探针 | 首启 7 题建关系（Day 1；全可跳过、随时可改）；她通过提案长出新习惯、你点头才生效（`docs/P6-functional-design.md` §1 十条验收） | 冻结后自动修订 / 夜间提案全停（假模型可验）；无 evidence 提案写不进；注册表 assert 无第 8 个修订入口；5 条探针各自能红、挂 2 自动冻结；7 天过期扫描 |
| **P7** | 内部先整备 + 对外与 dogfood：设置并入 M 第二层（分类页签）+ 连接器（日历 + 邮件）+ 30 条回归集 + 四周闸门 | 设置从独立窗迁进 M 第二层与叙事层同级（P7.1 最优先）；日历 / 邮件读自动、写走审批卡 + 回执；五维周报；按 W1→W4 一周一闸门放能力 | W1 只读周（50 问、无源 0、有用 ≥60%）→ W2 影子周（误报 ≤1/天、夜间 0 打扰）→ W3 开口周（接受率 ≥80%、被静音 ≤1）→ W4 伸出去周（审批 ≥8/10、回执 100%、0 错误对外动作） |

### 排序理由（有立场）

1. **账本先于一切。** 投影、召回、唤醒、回看、成长全从账本读；P1 不接记忆不接工具，先把唯一写入口和可重建性做扎实。
2. **读先于写、内先于外。** 装配与召回（P2）是每轮都要的底，工具（P3）才有地方挂；写与对外 effect 最高、闸门最厚，押后。
3. **被动先于主动。** 心跳与三道门（P4）要在「有东西可查、说得出处」之后才有意义；否则开门只会开空话。
4. **回看先于成长。** W3 开口周就要承诺卡与周记（P5）；成长修订（P6）涉及自我改写，放在前面每层都可回滚之后。
5. **对外与评估最后。** 连接器是唯一 external / irreversible 的日常通道，W4 才允许伸出去；评估与 dogfood（P7）直接拿 W1–W4 当闸门，不另造一套。
6. **语音与图片不单列大阶段，挂 P2a。** 它们不改账本、不改叙事结构——只是「输入通道 + 一个 blob 引用」；MangoX 已验证，紧接 P2 的装配接上（装配本来就要处理图片引用 / 多模态消息），不阻塞 P3 工具面。

---

## 5. 风险与前置假设

| 风险 | 判断 | 处置 |
|---|---|---|
| 上下文装配与召回质量——她「像不像记得你」不看账本，看装配 | 高（核心体验全在这） | P2 就把「带 seq 才进上下文」写死；每条召回可点回 seq；P7 回归集与周抽检兜底 |
| 模型 tool-calling 不稳定（绕圈、参数错、id 对不上） | 中高 | 200 步封顶（P3.4 拍板改，原定 12）+ 绕圈检测（连续 3 次同名同参收口）；参数校验错回给模型改一次；429 / 5xx 退避 |
| `effectOf(args)` 判错 = 安全洞（同一个 shell、不同参数） | 高 | 默认 deny；只读白名单；写 / 装包 / 联网一律先确认；GateTests 越界拒绝且盘上无副作用 |
| 心跳 31 次 / 天的成本 | 中 | 判定用 Flash；侧账记账；`UsageMeter` 日 / 周预算；红线「心跳日成本 ≤ 对话 1/3」`[E §01]` |
| 尚无一行代码与测试；单人开发无 review | 高 | 每阶段门禁三件；新断言先造红；不自动 commit |
| 唯一改写历史的 scrub | 中（数据丢失） | 先写测试再写代码；只由明确命令触发；「追加 forget + 重写卷换壳 + 清 FTS / snapshots」三步齐；先留 `.bak` |
| 软规则靠模型自觉（防注入 / 不自改） | 中 | 硬边界 = 工具不存在（4 个禁名没有）；`<untrusted>` 是稳定层约定 + 工具层无从触发自改 |
| ASR 专名听错（MangoX 实测 12 句错 3 句） | 中 | 识别只填草稿、不自动发送；失败保留录音可重试；专名可手改 |
| 录音 / 图片的隐私 | 高 | 录音成功即删、不入账本 / blobs / 日志；图片只走 blobs 引用、导出勾选决定带不带 |
| 语音 / 图片的延迟与成本（ASR 30 s、图片 token） | 中 | 入图先压尺寸；ASR 60 s 自动停；用量进 `UsageMeter` |
| raw 自身没对齐（32 工具的 tools 字段、onboarding 第一笔账、模型域名） | 中 | 见 §6 Q1–Q3，对应阶段开工前拍板（onboarding 第一笔账已按 P6 设计稿 Q2 收口：第一封信作她的第一行、通常 seq 3，不抢 `system(start)` 的 seq 1） |

**未核实**：
- `MangoZKit` 要从 X / Y 搬的五个件（`EventLog` / `PathGate` / `UrlGuard` / `Bigram` / `WebFetch`）在 raw 里写「现成、被验证过」，**未对过真实源码与 API 边界**；P1 开工前对一遍，对不上就按 `[S §01]` 的职责补写。
- 「10 万条事件重建是秒级」是估算，**没量过**；P1 用 1 万 / 10 万行样本各测一次。
- 图片理解：MangoX 的图是随 pi RPC `images:[{type,data(base64),mimeType}]` 走的；MangoZ 走 `/v1/chat/completions` 多模态 content part 的**具体形状没在 MiniMax 上实测**；P2a 开工前用真 key 验一次（单图 base64 进去，看回读）。

---

## 6. 开放问题（待拍板）

| # | 问题 | 我的建议 | 影响 |
|---|---|---|---|
| Q1 | 32 工具的 `tools` 字段：每轮放满 32 `[R §00/§02]`，还是 20 常驻 + 12 按需 `[T §00]`？ | 按 T：每轮 20 个；12 个按需的只在 system「工具约定」里列名字 + 一句话，真要用时再取出进当次 tools。按需 12 个全是 external / irreversible / self 高风险，不常驻 schema 少误调 | P3 的形状（`ToolRegistry.specs` 返回什么） |
| Q2 | onboarding 的第一笔账：`system(onboarding)` + 7 题答案，还是再加「第一封信」？ | 要：`system(onboarding)` 存答案，另以 `assistant_message(kind=letter)`「今天第一次见到你……」作她的第一行（新目录 `system(start)` 已占 seq 1，第一封信通常 seq 3；不为此改 P1 启动顺序——已按 `docs/P6-functional-design.md` Q2 收口）——她的 Day 1 得有一行属于自己 | P6 首启 |
| Q3 | 模型端点：raw 写 `api.minimax.io`，MangoX 的 `ProviderPresets.swift:88` 已是 `https://api.minimaxi.com/v1` | **基本关闭**：沿用 MangoX 的 `https://api.minimaxi.com/v1`（同站 key 已验证过 ASR / 生图）；只剩确认 MangoZ 用同一把 key | P1 真模型联调 |
| Q4 | 最小系统版本？raw 未写 | macOS 14（跟 MangoY 一致） | P1 |
| Q5 | 工程门禁沿用 MangoY P0 D8（`swift test` + `xcodebuild` + 手测，新断言先造红）？ | 直接沿用，加 `GoldenTests` | 全程 |
| Q6 | raw 各文档末尾「还没定的」：全部先按推荐值落 v1 再调？ | 是（分卷按 64 MB、快照默认开、导出默认不带 blobs、SQLite 薄封装、周记走周一单条、月报热力先不做、朋友圈按人聚合、朋友卡确认后建档、按时间段折叠、抽检探针 + 你点有用 / 多嘴）——改哪个升 v0.3 | 各阶段 |
| Q7 | 图片**生成**（MangoX `MiniMaxImage` 现成，双接口 `/v1/images/generations` 与 `/v1/image_generation`）要不要进 v1？ | **已拍板（2026-12-18 改口）**：进 P3，作第 33 个工具 `generate_image`——`external`、每张确认卡带预览与单价、档位归设置窗（默认最快 `fast` ¥0.025/张；最好 `best` H3 ¥0.143/张）、不自动重试、图落 `blobs/`（base64 不进上下文）；见 `docs/P3-functional-design.md` §8 | P3 |
| Q8 | 联网能力：MiniMax 只有 Anthropic 端点的服务端 `web_search`、没有网页抓取；要不要换源？ | **已拍板（2026-12-19）**：只把 `web_search` / `web_fetch` 走 **DeepSeek 官方独立 Search & Fetch API**（`/v1/tools/search`、`/v1/tools/fetch`）；第二把可选 key 在设置窗录入（Keychain `app.mangoz.deepseek / apiKey`）；**未配 key 则请求 `tools` 不带这两个工具**（16 项；配了 18 项）；对话 / 生图 / 语音仍 MiniMax 主线不动；见 `docs/P3-functional-design.md` §4 / §10 / §13.5 | P3 |

---

## 7. 来源索引（`docs/raw/`）

| 别名 | 文件 | 版本 / 状态 | 覆盖 |
|---|---|---|---|
| S | mangoz-tech-storage-v0.1.html | v0.1 · 12-18 · 四件事已拍板 | 分包与边界、磁盘布局、事件信封 15 类、SQLite 9 表 + FTS DDL、重建 / 导出 / scrub、MangoY 六个坑 |
| R | mangoz-agent-runtime-v0.1.html | v0.1 · 12-18 | 回合八步、手写 loop、请求形状、上下文三层、工具注册表、闸门、异步审批、计时器、并发角色 |
| M | mangoz-memory-system-v0.1.html | v0.1 · 12-18 | 六层落地、装配、实时写入、夜间整理、召回 SQL、修订预算冻结、遗忘三档、侧账、评估回放 |
| N | mangoz-self-narrative-architecture-v0.2.html | v0.2 · 定稿对齐 | 一生流、三层分工、三域防幻觉、冲突版本、伪代码、六层、三种遗忘、v0.2 增补七件事 |
| P | mangoz-persona-constitution-v0.2.html | v0.2 · 已拍板 | 四层人格、宪法 8 条、seed v0.2、onboarding、修订工具 7 个 + 4 个禁名、漂移探针 |
| W | mangoz-wake-table-v0.2.html | v0.2 · 已拍板 | 七条唤醒路径、自定唤醒参数与硬约束、三道门、主账 / 侧账、合盖补账 |
| T | mangoz-tools-v0.2.html | v0.2 · 已拍板 | 32 工具（20 常驻 + 12 按需）、四档 effect、读自己四件套 + pointer、ask / approve 卡、连接器 vs CU、不可信内容 |
| E | mangoz-evals-dogfood-v0.1.html | v0.1 · 草案 | 五维记分卡与阈值、四种测法、四周 dogfood、五条红线、周报样例 |
| L | mangoz-lookback-relationship-v0.1.html | v0.1 · 草案 | 折叠事流 / 周记 / 月报、承诺卡与 4 条规则、朋友抽屉、8 个状态页文案、主权四件事 |
| U | mangoz-ui-prototype-v0.2.html | 12-17 原型 | S 322 pt + M 420 pt、无左栏 / 无统计 / 无展开态、叙事是 M 的第二层、⌥Space、M 输入条麦克风按钮 |

**MangoX 复用出处（`[MX]`，不在 `docs/raw/`，本机仓库 `~/Code/mangox`）**：

| 内容 | 位置 |
|---|---|
| 语音输入（点一下开始 / 再点结束、只填草稿不发送、失败保留录音、60 s 自动停） | `mangox/Sound/SpeechInput.swift` |
| 语音识别 API：`POST /v1/speech_to_text`，multipart，模型 `asr-1.0`，超时 30 s | `mangox/Agent/MiniMaxClient.swift:36–57, 145` |
| 生图（Q7 改口：P3 第 33 个工具 `generate_image`）：`/v1/images/generations` + `/v1/image_generation` 双接口、两套错误体、档位与单价 | `mangox/Agent/MiniMaxImage.swift` · `mangox/Models/ImageQuality.swift` |
| 图片随消息（`images:[{type,data(base64),mimeType}]`） | `mangox/Agent/PiRpcTransport.swift:3495` |
| baseURL：minimax preset = `https://api.minimaxi.com/v1` | `mangox/Models/ProviderPresets.swift:88` |

**MangoY 复用出处（本机仓库 `~/Code/mangoy`）**：

| 内容 | 位置 |
|---|---|
| 闸门 / URL 守卫 / 本地工具 | `MangoYCore/Sources/MangoYCore/Agent/{PathGate,UrlGuard,LocalTools}.swift` |
| DeepSeek Search / Fetch 客户端（重试 `RetryPolicy` · 截断 `ToolLimits` / `TextBudget` · `SearchClient` / `FetchClient` · 错误文案） | `MangoYCore/Sources/MangoYCore/Agent/{ToolsClient,DeepSeekClient}.swift` |
| DeepSeek 独立 API：`POST https://api.deepseek.com/v1/tools/search` / `/v1/tools/fetch`（Bearer key 存 `app.mangoz.vault / v1` 的 `deepseek` 键，与 MiniMax 合用一条、不共用 mangoy 的 `cn.mangoy.secrets`） | 官方文档 `api-docs.deepseek.com/guides/search`（2026-12-19 探针，P3 §13.5） |
