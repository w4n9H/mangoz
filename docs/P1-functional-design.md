# MangoZ 功能设计文档 · P1（地基：账本 + 投影 + 最小壳）

> 状态：草案 v1 · 2026-12-18 · 进行中（P1.1 ✅ · P1.2 ✅ · P1.3 ✅ · P1.4 ✅ · P1.5 ✅ · P1.6 ✅ · P1.7 ✅ 2026-12-18）
> 前置：`docs/P0-functional-design.md` v1.1（D1–D10）；出处别名同 P0 §7（`[S]` = 技术方案①存储、`[R]` = ②运行时、`[M]` = ③记忆落地、`[P]`/`[W]`/`[T]`/`[E]`/`[L]`/`[U]`）。

## 1. 目标与验收

她第一次能开口：菜单栏点开 S 小窗或 M 面板，输入一句话 → 落账 → 模型回一句 → 写回账本；杀掉重开一切还在；把 SQLite 删了能整库重建。

必须同时成立：
1. **账本是唯一真相**：一条输入 ≤ 4 行账（`user_message` → `context_snapshot` → `assistant_message`）；任何状态都能从 `ledger-*.jsonl` 重放出来。
2. **seq 永不撞**：杀掉 / `kill -9` / 坏尾行之后重启，`seq` 接着 `max(seq)+1` 走，不重复不跳号 `[S §05]`。
3. **投影可丢**：删掉 `db/mangoz.sqlite`，重启后逐表重建出同一份库（GoldenTests 逐行相等）`[S §04]`。
4. **单实例**：已有她在跑时，第二个进程拿不到 `.lock` 就退出，绝不双写 `[S §02]`。

## 2. 范围

**做**：仓库骨架（App + `MangoZKit` + `MangoZCore` + `scripts/gate.sh`）；事件信封与 15 类枚举（P1 只发 4 类）；`EventLog`（追加 / 读 / 坏尾行修复）；`LedgerWriter`；SQLite 投影 9 表 + FTS5 的 v1 DDL（P1 只折 `events` / `messages`）；`Projector` 与整库重建；最小 `AgentRuntime`（单回合、无工具、非流式）；`ContextAssembler`（占位稳定层 + 最近 10 轮 + 输入）；`ModelClient`（协议 + MiniMax M4 实现）；S 小窗 322 pt + M 面板 420 pt；启动流程（锁 → 修尾 → 取号 → 开库 → 追平 → UI）；最小设置窗（只放 MiniMax key）。

**不做**：工具 / 闸门 / 审批（P3）；唤醒 / 心跳 / 三道门 / 侧账 ticks（P4）；叙事六层的数据写入（表先建空着，P2）；语音输入与图片（P2a，输入条麦克风 / 图片按钮不加）；夜间整理、回看叙事层、连接器、导出 / scrub（回看叙事层 / 导出 / scrub 已于 P5 落地；连接器 → P7）；SSE 流式（P3）；onboarding（P6，设计见 `docs/P6-functional-design.md`；P1 用占位人格文本）。

## 3. 工程骨架

```
mangoz.xcodeproj          App target（SwiftUI 壳，@main、NSStatusItem）
MangoZCore/               本地 SPM 包（独立 `--package-path MangoZCore`，照 MangoYCore 布局）
  Package.swift           MangoZKit + MangoZCore
  Sources/
    MangoZKit/            共享底座（P1 只搬 EventLog；PathGate / UrlGuard / Bigram / WebFetch 用到时再搬）
      EventLog.swift      JSONL 追加 / 逐行读 / 坏尾行检测与修复（照 MangoY EventLog 改写）[S §01]
    MangoZCore/           不 import SwiftUI / AppKit，可 headless 单测
      Support/            Clock · IDGen · Paths（全在 ~/.mangoz/）
      Ledger/             LedgerEvent（8 字段信封 + 15 类）· Payload 编解码 · LedgerWriter · LedgerReader · InstanceLock
      Projection/         Schema（v1 DDL）· SQLiteBox · Projector · ProjectionSync（追平 / 重建）
      Runtime/            AgentRuntime · ModelClient（协议）· MiniMaxClient + MiniMaxKeychain · ContextAssembler · SnapshotStore（gzip + 裁剪）
  Tests/
    MangoZKitTests/       EventLog 追加 / 尾行修复
    MangoZCoreTests/      Ledger / Projection / Golden / Runtime / Assembly（mock 模型）
mangoz/                   App target 源码（不进 SPM target）：mangozApp.swift · AppDelegate.swift · Theme.swift · FloatingPanel.swift · AppModel.swift · SView.swift · Icons.swift · MView.swift · EdgeHandleView.swift · PanelController.swift · SettingsView.swift · SettingsWindow.swift
scripts/gate.sh           swift test → xcodebuild build → 打印手测清单
```

- 纪律（硬）：`MangoZCore` 不 import SwiftUI / AppKit；时间、ID 一律 `Clock` / `IDGen` 注入，不直接 `Date()`；网络只走 `ModelClient` 一处；第三方依赖 0（系统 `libsqlite3` + Foundation / zlib）`[S §01]`。
- 边界：App → Core → Kit；状态变化只走 `LedgerWriter.append`；UI 只读投影快照、只发命令 `[S §01]`。

## 4. 磁盘布局（P1 实际落盘的只有带 ✅ 的）

```
~/.mangoz/
├─ ledger/
│  ├─ ledger-0001.jsonl   ✅ 主账本 · 只追加 · 满 64 MB 换下一卷 · seq 全局递增 [S §02]
│  └─ ticks.jsonl         （P4）
├─ snapshots/             ✅ 每轮真正发出去的上下文 · gzip · 默认留 200 份 / 30 天 [S §02]
├─ db/mangoz.sqlite       ✅ 投影 + FTS5 · 删了自动重建（+ -wal / -shm）
├─ blobs/                 （P2a）
├─ cache/ · logs/         ✅ logs/ 本机诊断日志，7 天滚动 · cache/ 随时可删
├─ backup/                ✅ scrub / import --force 备份（P5）
└─ .lock                  ✅ 单实例 flock 锁
```

路径全进 `Paths` 枚举，代码里不出现散落字符串（将来要换容器只改一处）`[S §02]`。

## 5. 事件信封与 P1 的 4 类事件

信封固定 8 字段（`v=1`, `seq`, `ts`, `turn`, `type`, `source`, `origin_seq`, `payload`），一行一个 JSON + `\n`，旧行永不改 `[S §03]`。15 类事件枚举一次定全（`user_message` / `assistant_message` / `context_snapshot` / `wake` / `decision` / `tool_call` / `tool_result` / `approval` / `prospect` / `growth` / `correction` / `forget` / `episode` / `nightly` / `system`），P1 只写其中 4 类，其余解码器先有、暂无写入者。

| type | source | P1 的 payload | 说明 |
|---|---|---|---|
| `system` | system | `op: start \| stop \| rebuild` · `detail` | 生命周期；启动 `start`、退出 `stop`、删库重建后 `rebuild` |
| `user_message` | user | `text`, `channel: "s" \| "m"` | 输入原文；`turn = t_xxxx` 由 `IDGen` 生成 |
| `context_snapshot` | system | `hash`, `system_version`, `blocks: [{name, tokens}]` | 发请求前写；全文进 `snapshots/<hash>.json.gz` `[S §03]` |
| `assistant_message` | assistant | `kind: "chat"`, `text`, `ctx_hash`, `usage: {prompt, completion}`, `grounding: null` | 说话 = 回合出口 `[R §01]` |

- **P1 不写 `wake` / `decision`**：用户输入直接开一回合（P4 接入 WakeScheduler 后同一条 `user_message` 也走醒来 → 三门，旧行不改，`origin_seq` 指回 `user_message.seq`）。
- `payload` 解码宽松：缺字段给默认值、未知字段忽略（老版本行永远读得懂，新字段只增不改）`[S §04]`。
- id 约定：`turn = t_` + 4 位十六进制；`seq` 全局唯一、跨卷连续。

## 6. 写入路径（六步，只有一条路）`[S §05]`

1. **取号**：启动时从最后一卷尾部读出最后一个 `seq`，之后 `nextSeq += 1`。**永远不按行数推**（MangoY 的 `count+1` 撞号坑）。
2. **编码**：`JSONEncoder` → 一行 JSON + `\n`；当前卷 ≥ 64 MB 就开下一卷 `ledger-000N+1.jsonl`，全局 `seq` 不断。
3. **追加 + fsync**：主账本每行 `fsync`；写盘成功才 `nextSeq += 1`。
4. **投影**：同一条调用链上 `await projector.apply(ev)`（一个事务写 SQLite + 更新 `meta.last_seq`）；投影失败**不回滚账本**，下次启动按 `meta.last_seq` 追平。
5. **通知 UI**：`NotificationCenter` / AsyncStream 发投影变更快照；界面不读账本、不写库。
6. **错了补一行**：P1 只读账本无改历史；任何纠正 / 重建都是新事件（`scrub` 硬删已由 P5 `mangozctl scrub` 另做）。

**启动顺序**（`AppDelegate.applicationDidFinishLaunching` 里串行跑完再起 UI）`[S §05]`：
抢 `.lock` → 修尾行 → 读尾取 seq → 开 `mangoz.sqlite`（WAL）→ 追平投影 → 起 UI。
- `InstanceLock`：`flock(LOCK_EX | LOCK_NB)`；抢不到 → `NSRunningApplication` 激活同 bundle id 的已有实例（失败则什么都不做）→ 本进程 `NSApp.terminate`。
- **修尾行**：读最后一卷尾部，若最后一行无结尾 `\n` 或 JSON 解不出 / 信封字段缺失 → 把坏字节原样拷进 `logs/ledger-corrupt-<ts>.log`，再把文件 `truncate` 到最后一个合法行的 `\n` 处；**不动任何合法旧行**；随后追加一条 `system(op=start, detail: "repaired tail: N bytes")`。
- **追平投影**：`db` 不存在 / 缺 `meta` → 建库全量重放；`meta.last_seq < 账本 max(seq)` → 从 `last_seq` 起补放差额；`meta.last_seq > 账本 max(seq)`（库比账新，异常）→ 原库改名 `mangoz.sqlite.bak`，全量重放；追平后 `rebuild` 计入 `system(op=rebuild)` 仅 `detail` 记原因。

## 7. SQLite 投影（v1 DDL 一次定全；P1 只填 events / messages）

`~/.mangoz/db/mangoz.sqlite`：打开时 `PRAGMA journal_mode=WAL; PRAGMA foreign_keys=ON; user_version=1;`。九张表 + 一张 FTS5，**DDL 照 `[S §04]` 原样落**：`meta`、`events`、`messages`、`episodes`、`facts`、`people`、`procedures`、`prospects`、`growth_proposals`、`recall_fts`（FTS5，`unicode61`）。

- P1 的折叠：`events`（每行一条，读模型镜像）；`messages`（`user_message` / `assistant_message` → `seq, turn, role, kind, text, ts, ctx_hash`）；`meta`（`schema_version=1`、`last_seq`、`rebuilt_at`）。
- P1 其余 7 张表建空；`recall_fts` 建空（`bigram` 在 P2 搬过来时再灌）`[M §02]`。
- `Recorder` 约定：所有写操作 `INSERT OR REPLACE`（按主键幂等），**重建 = 从空库顺序重放**；`Projector.apply` 只吃事件、不读别的状态。
- 启动一致性 + 重建细节见 §6；另给 `mangozctl` 留 `rebuild` 入口（P1 只做菜单「重建索引」调同一函数）。

## 8. 最小回合：`AgentRuntime` / `ContextAssembler` / `ModelClient`

**AgentRuntime（actor，一次只跑一个回合）** `[R §01][R §08]`：
```
user 输入 → Ledger.append(user_message)
  → ContextAssembler.build()  → 写 context_snapshot + snapshots/<hash>.json.gz
  → ModelClient.complete(messages) → 成功: Ledger.append(assistant_message) / 失败: 不写半条，错误交给 UI
```
- P1 没有 tools 字段、没有 12 步循环（一次请求即出口）；回合串行（新输入排队，等当前回合结束）。
- 失败（网络 / 429 / 5xx / 401 / 超时 60 s / 空回复）→ **不写 `assistant_message`**；UI 状态行显示原因、草稿保留；用户重发即新一轮（P1 不自动重试）。
- 请求形状照 `[R §02]`：OpenAI 兼容 `POST {baseURL}/chat/completions`，`model: MiniMax-M4`；P1 **先 `stream: false`**，SSE 流式与 `tool_calls` 一起在 P3 接（`ModelClient` 协议不因此改形状，只多一个流式方法）。
- 模型路由：P1 只有 M4；Flash 留给 P4 心跳 / 夜间。
- `baseURL` = `https://api.minimaxi.com/v1`（沿用 MangoX `ProviderPresets.swift:88`，P0 Q3）；**key 只从 Keychain 读**（原 service `app.mangoz.minimax`、account `apiKey`；2026-12-21 起并入合并条目 `app.mangoz.vault / v1` 的 `minimax` 键，老条目只作一次性迁移读取），不落账本 / 日志 / 快照 `[S §02]`。

**ContextAssembler（struct，纯函数式，只读）** `[M §01][R §03]`：
- `system`（稳定层，占位）：一行身份 + 「你是 AI，不假装记得没记住的事」+ 输出约定（短句、不确定直说）。`system_version = "p1-draft"`；P2 换成带版本的 `persona/constitution.md` + `seed.md`（启动校验 sha256）。
- `history`：从 `messages` 读最近 10 轮（P1 尚无召回，更早的不进上下文）。
- `[此刻]` 一行：当前时间 · 渠道（s / m）；`[用户说]` 当前输入（照 `[R §02]` 的 user 消息形状，去掉召回段）。
- `hash = sha256(system + 序列化 messages)`；`context_snapshot.blocks` 记每块字符 / 估算 token（P1 用 `ceil(chars/4)` 估，usage 以模型返回为准）。

**Snapshots**：`snapshots/<hash前16位>.json.gz`（同 hash 去重不重写）；保留最近 200 份或 30 天，先到先删（启动 + 每回合结束后扫一次）。

## 9. 交互规格

**壳**（照 `[U]`，P1 只做下面这些）：
- 菜单栏 `NSStatusItem`：Z 字标（template image）；点开 S 小窗（`NSPopover`，322 pt 宽）。
- **S 小窗**：顶部一行状态；中部「等你确认」槽位（P1 恒空，P3 起才放审批卡）；输入行（占位「跟她说一句…」+ ↑ 发送，Enter 发送）；底部「展开 M →」。**无左栏、无统计、无展开态**。
- **M 贴边面板**（P1 时宽 360 × 高 500–660 pt（约 62% 可视高）；2026-12-21 先放宽到 400 × 560–740 嫌大，最终回调为宽 380 × 高 520–700 pt（约 66% 可视高，见 P3 §10「原型对齐」），贴屏幕右缘垂直居中，左侧阴影留白 44 pt；样式同原型）：
  - 打开：点 S 的「展开 M →」/ 点屏幕右缘窄标签；缩回：ESC / 点面板外 / 右上 › / 30 秒无操作自动缩回；可钉住（钉住后不自动缩回）。悬停 450 ms 滑出与动效放 P7；全屏应用下只保留菜单栏图标 + 热键，不做边缘悬停 `[U]`。
  - 头部：日期（今天 / 昨天 / 12月17日 周四）+ 右上：layers（P5 起可切叙事层）、钉住、› 缩回。2026-12-30 头像：M 面板头部（34×34）与右缘窄标签 `EdgeHandleView`（28×28）的圆形头像改用她自己画的形象（`mangoz/Resources/Avatar.png`，由形象图裁头部 330×330 → 160×160；`ZTheme.avatarImage` 从 bundle 读，圆裁 + `ZTheme.line` 0.5 描边；统一用 `ZAvatar(size:)`，缺图回退绿圆「Z」）。引导页 `OnboardingView` 顶栏（26）与开场自介（28）的头像同样换成形象图；右下角在线状态点不变。
  - 消息区：你发的靠右绿色气泡；她的回复左对齐纯文本；每轮下面有极小时间（§ 等 P2 接 seq 出处）；空态一行占位文案（P7 统一走查，P1 不雕）。
  - 消息区（2026-12-29 长回复折叠）：AI 气泡正文自然高 > 300pt 时默认折叠态截到 240pt + 尾行「展开全文 · N 字」；点开后封顶 300pt 在气泡内滚 + 尾行「收起」（不是把气泡拉到全文高度）；展开态按 `message.seq` 记本地视图状态、不改账本；阈值常量 `MView.bubbleFoldThreshold / bubbleCollapsedHeight / bubbleExpandedMaxHeight`（`mangoz/MView.swift`）。2026-12-30 补齐：**用户自己的长输入气泡**同样折叠，但用更短的一套独立阈值（`MView.userBubbleFoldThreshold = 160` / `userBubbleCollapsedHeight = 120` / `userBubbleExpandedMaxHeight = 240`，首帧保护 150 字；不等于 AI 的 300 / 240 / 300）；图片仍在折叠区上方完整显示。2026-12-30 老图收起：**消息时间超过 1 小时**（`MView.imageCollapseAge = 3600`）的消息里的图片（AI 生成图 / 用户贴图）默认不展开，只显示一行紧凑按钮「图片 · N 小时前 · 展开」（整行通栏按钮，铺满气泡内容宽；展开后同一条变「图片 · N 小时前 · 收起」，点一下再收起；展开态按 `message.seq` 记本地 `revealedImages`）；1 小时内的新图照常直接显示。
  - 输入条（P1）：仅 `<input>` + 发送按钮；麦克风 / 图片按钮 P2a 加；发送中禁用输入并显示「在写…」。
  - 底部：左侧权限 chip「替你办 · 先问我」（置灰，P3 开）；右侧「ESC 缩回」。
- **热键**：`⌥Space` 唤出 / 收起（S 弹出或 M 展开）。
- **设置（最小窗）**：只一项——MiniMax API key 输入（`SecureField`，保存进 Keychain）+ 一行状态「已配 / 未配 / 校验失败」；不配 key 时 S 状态行直接说「还没配 key（打开设置…）」，发了也不落账。

**S 的状态行**（P1 五种，全部读投影 / 运行时状态，不现推；文案为占位，P7 统一走查）：`在的`（空闲）/ `在写…`（请求中）/ `没连上模型：<短因>`（失败后）/ `还没配 key` / `离线`。

## 10. 分步与状态

| 步 | 内容 | 状态 |
|---|---|---|
| P1.1 | 工程骨架：`mangoz.xcodeproj` + `Package.swift`（Kit / Core）+ `scripts/gate.sh` + 占位断言先红 | ✅ 2026-12-18（3 用例绿；断定反例红：`.mangoz-broken` → 2 断言红） |
| P1.2 | 事件信封 + 15 类枚举 + payload 编解码 + `EventLog`（追加 / 读 / 坏尾行修复）+ `LedgerWriter` + `InstanceLock` + 单测 | ✅ 2026-12-18（34 用例绿 · xcodebuild warnings=0；反例红：按行数取号 → 2 用例 3 断言红） |
| P1.3 | SQLite v1 DDL + `Projector`（events / messages）+ `meta.last_seq` + 重建 + GoldenTests（逐步 apply == 整库重放） | ✅ 2026-12-18（44 用例绿 · xcodebuild warnings=0；反例红：assistant_message 不折 messages → 5 用例 5 断言红） |
| P1.4 | `ContextAssembler` + `AgentRuntime`（单回合、非流式）+ `ModelClient`（真 MiniMax + mock）+ 快照 gz 与保留 | ✅ 2026-12-18（71 用例绿 + 1 live smoke 默认跳过 · xcodebuild warnings=0；反例红：拆回合串行闸 → `testTurnsAreSerialized` 1 断言红；**真 MiniMax 未打**——需 Keychain key） |
| P1.5 | S 小窗：状态行 + 输入 + 发送 → 回复显示 + 展开 M | ✅ 2026-12-18（75 用例绿 + 1 live smoke 默认跳过 · xcodebuild warnings=0；反例红：改坏状态行文案与日期分隔 → 2 用例 4 断言红；真 MiniMax live smoke 已通过 1.5 s） |
| P1.6 | M 面板（历史 / 输入 / 缩回 / 钉住 / ESC / 30 s 闲置 / ⌥Space）+ 启动流程（锁 → 修尾 → 取号 → 开库 → 追平 → UI）+ `system(start/stop)` | ✅ 2026-12-18（80 用例绿 + 1 live smoke 默认跳过 · xcodebuild warnings=0；反例红：改坏 `AppSession` 修尾 `detail` → `AppSessionTests` 4 测 1 失败；实机手测：ESC / 点外面 / 钉住 / 30 s 闲置 / ⌥Space / 右缘窄标签 / S 展开 M / 右键退出写 `system(stop)` / 第二实例不写账） |
| P1.7 | 最小设置窗（Keychain key）+ 错误文案（无 key / 断网 / 401 / 超时 / 空回复）+ README（功能 + 已知限制） | ✅ 2026-12-18（82 用例绿 + 1 live smoke 默认跳过 · xcodebuild warnings=0；反例红：改坏 `APIKeyState.configured` 文案 → `SettingsKeyTests` 2 测 1 失败；实机：设置窗 380×176 已配/未配状态、输入保存清空、菜单入口与复用、关闭按钮；错误文案沿用 P1.5 `shortReason` 单测全分支） |

## 11. 门禁与手测

`scripts/gate.sh`：`swift test`（MangoZKitTests + MangoZCoreTests，含 GoldenTests）→ `xcodebuild build`（0 error，warnings 逐条看）→ 打印手测清单。每个新断言**先造一次红** `[P0 D9]`。

必须有的单测（红过的）：`seq` 跳过坏行后继续不重不跳；坏尾行截断后合法行全留；64 MB 换卷后读跨卷连续；`meta.last_seq` 落后追平 == 全量重放；删库重建逐表相等（Golden）；投影失败不回滚账本；同 hash 快照去重；保留 200 份裁剪；`InstanceLock` 二次获取失败；无 key 发消息不落账；S 状态行五种文案 + 短因（`shortReason`）+ 时间文案（`TimeText` 的 `hh:mm` 与日期分隔行）；`AppSession` 启动顺序（锁 → 修尾 → `system(start)` → 追平 → `system(stop)` 幂等、坏尾 detail、第二实例 alreadyLocked 不写账）；`AgentRuntime.send` 的 `onUserAppended` 在 `user_message` 落账之后、模型调用之前触发；`APIKeyState` 三态文案与 isAlert；`MiniMaxKeychain.saveAPIKey` 空串拒绝（不碰钥匙串）。

手测 10 项：
1. 首次启动：目录结构建齐，`ledger-0001.jsonl` 第 1 行是 `system(start)`，`seq` 从 1 起。
2. 发一句 → 回一句：账本多 `user_message` / `context_snapshot` / `assistant_message` 三行，`seq` 连续，`turn` 一致。
3. 发完立刻 `kill -9` 重启：消息还在，`seq` 接着走，再发一句正常。
4. 退出 App 再删 `db/mangoz.sqlite` 重启：重建成功（`system(rebuild)` 一行），M 里旧对话一条不少。
5. 第二个实例启动：新进程退出、不写账；原实例仍在（`.lock` 生效）。
6. 手工把 `ledger-0001.jsonl` 最后一行截掉一半再启动：坏尾进 `logs/`，前面合法行都在，继续发送 `seq` 不撞。
7. 删掉 Keychain 里的 key 后发消息：S 状态行说「还没配 key」，账本无 `assistant_message`。
8. 断网发消息：状态行给出具体原因，输入框草稿还在；恢复网络重发成功。
9. S 弹出 → 展开 M → ESC 缩回 → 再开 → 钉住 → 30 s 不操作自动缩回；`⌥Space` 唤出 / 收起。
10. 重启 App 后 M 里历史消息仍按时间顺序显示（从 `messages` 投影读，不读 JSONL 原文）。

## 12. 已知风险 / 遗留

- **`EventLog` 搬自 MangoY**：raw 写「Y 的 EventLog 改写」`[S §01]`；P1 动手前须先读一遍 MangoY 现成实现（接口 / 坏尾行处理 / 测试）再改写——**未核对源码**。
- **非流式先行**：P1 的 `ModelClient` 先走 `stream:false`，与 raw 的 `stream:true` 有出入；P3 接 SSE 时只换实现、不改 `ModelClient` 协议与消息形状（P1 先把形状定死 `[R §02]`）。
- **稳定层占位**：P1 的 system prompt 不是宪法 / seed 正式版（P2 落 spec），发出去的东西会像「没性格的助手」——P1 验收只看链路，不看语气。
- **token 估算**：`context_snapshot.blocks` 的 token 用 `chars/4` 估，仅作预算；真实 `usage` 取模型响应。
- **P1 不写 wake/decision**：P4 接入后历史轮次没有 wake 行，属预期；`origin_seq` 将来指回 `user_message.seq`。
- **S 小窗不用 `NSPopover` 壳**：系统气泡自带箭头与边框，和原型 `.s-pop` 对不上；改用无边框 `FloatingPanel`（透明窗口自绘圆角 / 边框 / 阴影），居中挂在状态栏图标下方。已实测能成为 key、输入框自动聚焦；`MANGOZ_SHOW_S=1` 启动直弹 S 供手测 / 截图。菜单栏左键开合（点外收起的同一次点击不会把 S 再弹回来）、右键「退出」，ESC / 点外面收起走 `cancelOperation` + `windowDidResignKey`。「展开 M →」直接开 M。
- **M 面板从 420 pt 改 360×660**：实机首版 420 满高太宽太高，boss 反馈后收敛为 360×660（高 500–660，约 62% 可视高），不改原型文件、只改实现（`ZLayout`）。内容填满面板高度（头部贴顶 / 流撑满 / 输入贴底）——首版误用工具条 `.frame(maxHeight:.infinity)` 导致头部把流挤到中间，已去掉。
- **非 key 窗口第一下点击**：钉住后点外面 M 失焦（不收起），再点 › / 图钉原本会被第一下点击吃掉；`FirstMouseHostingView` 覆写 `acceptsFirstMouse` 后一次生效。
- **设置窗落点（P1.7）**：独立标准 `NSWindow`（内容 380×176，窗框 380×204，透明标题栏 `titlebarAppearsTransparent` + 原生关闭按钮，居中、单实例复用，关掉只 orderOut）。入口两处：菜单栏右键「设置… ⌘,」与 S 状态行（`missingKey` 或 `keyRejected` 时整行可点）。key 走 `MiniMaxKeychain.saveAPIKey`（存在则 `SecItemUpdate`，否则 `SecItemAdd`）；状态行「已配 / 未配 / 校验失败」——`keyRejected` 仅由发消息收到 401 置位，保存成功或发送成功清除。`MANGOZ_SHOW_SETTINGS=1` 直开设置窗供截图；DEBUG `MANGOZ_SKIP_KEYCHAIN=1` 下保存只做内存态以便安全演示（不覆盖真实钥匙串）。
- **⌥Space 走 Carbon `RegisterEventHotKey`**（无需辅助功能权限）；开窗后 0.45 s 宽限期内 `resignKey` 不缩回，0.16 s 补一次 `NSApp.activate()` / `makeKey()` 防止刚开窗就被前台 App 抢走焦点。手测钩子：`MANGOZ_SHOW_S=1` / `MANGOZ_SHOW_M=1` / DEBUG 下 `MANGOZ_SKIP_KEYCHAIN=1`（新签名 App 首次读 Keychain 会弹系统授权框，跳过它才能自动化截图）。
- 键值存储 / 日志 / 快照里**不得出现 API key**（走 Keychain）；单测用 mock，不联网。
