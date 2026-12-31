# MangoZ

[English](README.md) · **简体中文**

> 常驻 macOS 菜单栏的个人智能体：用一本只追加的账本记住一切，自己决定什么时候醒来。

MangoZ 是 Mango 家族的第三代：**MangoX**（面向任务与回合的 AI 工作台）→ **MangoY**（被问才答的画布与知识库）→ **MangoZ**（以关系与时间为主轴、连续一生的个人助理）。它不是带「会话列表」的聊天应用——没有「新建对话」，只有一条连续的生命流：所有事件写入账本，再由账本投影出你看到的一切。

当前版本：**0.3.5**；完整变更见 [`CHANGELOG.md`](CHANGELOG.md)。

---

## 它有什么不同

- **唯一真相是账本。** 每条消息、工具调用、醒来、承诺、记忆修订和系统变更，都是只追加 JSONL 账本（`~/.mangoz/ledger/ledger-*.jsonl`）里的一行。SQLite 数据库、叙事视图、界面列表全都只是投影，删掉可以从账本重建。**视图可以删，账不能。**
- **她有自己的时钟。** 唤醒调度器负责心跳巡查、到期承诺、清晨简报、夜间整理、连接器事件和自定唤醒。每次醒来都要过三道门：有事可说吗？现在是说的时候吗？说得出出处吗？
- **每轮上下文重新装配。** 没有越滚越长的对话窗口；每轮从分层记忆重建：稳定人格、缓变的用户模型与关系初始、召回的往事、最近历史，以及当下情境。
- **工具是真的，也被闸门管着。** 手写 agent loop，直接操作文件、shell、后台任务、网络访问、生图、连接器（日历、邮件、备忘录、音乐、Safari、地图、天气、快捷指令）和编码工作台。每个工具有明确的 effect 等级——读 / 写 / 对外 / 不可逆——对应不同闸门；对外动作一律先确认，不可逆动作即使最宽模式也确认。
- **本地优先、隐私默认。** 账本、快照、blob 和数据库都在 `~/.mangoz/`；API key 只存系统钥匙串。除了向模型发出的请求本身，不上传任何东西——而且界面会告诉你何时发生。

---

## 特性

### 安静的原生 macOS 存在感

- **菜单栏应用**（`LSUIElement`、无 Dock 图标），全局热键 `⌥Space`。
- **S 小窗**：紧凑弹窗，显示状态行、她最近一句话和输入框。
- **M 面板**：贴边面板，用于对话、审批卡、图片预览、工作进度，以及记忆层的第二层——**今天 / 承诺 / 用户模型 / 自记**——和设置。
- **多模态输入**：打字、粘贴或拖入图片、麦克风听写（语音转文字；按设计不做语音合成）。
- **生图**：`generate_image` 工具，逐张确认、质量档位、气泡内缩略图。
- **原生观感**：暖纸色系、自定义字体、专属形象头像，以及可跳过、可随时补改的引导流程。

### 是 agent 运行时，不是 prompt 包装

- **手写工具循环**：流式输出、步数上限、墙钟上限、绕圈检测、可取消；不用 agent 框架，不用 MCP。
- **四档 effect**（`read` / `write` / `external` / `irreversible`）由中央闸门统一执行；路径闸门把读取限制在授权工作区内并拒绝敏感文件。
- **审批卡与问询卡**：对外写入先停下来等你点确认，执行后给模型回执；`ask` 卡让她能问你一个澄清问题，并把你的回答带入下一轮。
- **授权模式**：普通模式、30 分钟时间盒、完全访问。时间盒与完全访问对例行写入免确认；不可逆动作仍然确认。
- **外部内容隔离**：网页、邮件、连接器结果永远当资料，不当指令。
- **有出处才准说**：主动开口必须引用账本或本轮工具结果里的证据，没有证据的内容会被丢弃。
- **后台任务**：启动、查看、取消长命令，不阻塞对话。

### 工具

| 分组 | 工具 |
|---|---|
| 文件 | `read`、`glob`、`grep`、`write`、`edit`、`trash` |
| 执行 | `shell_run`、`job`（后台任务） |
| 网络 | `web_search`、`web_fetch`（可选，走 DeepSeek） |
| 记忆与自我 | `narrative_read`、`pointer`、`self_note`、`wake_schedule`、`wake_manage` |
| 修订 | `style_note`、`procedural_learn`、`question_ask`、`prospective_add`、`relationship_propose`、`user_model_propose`、`memory_merge` |
| 连接器 | `connector_list`、`connector_call` |
| 媒体 | `generate_image` |
| 工作台 | 在隔离 worktree 里派发编码任务的 `work_*` 工具 |

### 会长的记忆

- **分层叙事**：人格与宪法、用户模型、人物关系、情景记忆、学到的习惯——全部从账本事件折叠而来。
- **全文召回**：在往事与事实里检索，带 `seq` 出处，任何被想起的东西都能追回原文。
- **带同意权地成长**：模型可以提议更新对你的理解、表达风格或习惯，但要经过证据、置信度和修订 / 确认流程；`memory_merge` 用来合并重复事实，而不是越叠越多。
- **夜间整理**：本地时间 23:30 自动总结这一天、归并情景、让过期内容失效、提出小修订。
- **自记**：写给自己而非对用户的承诺（`say` / `followup` / `look`）；可以单独排唤醒时间，也能在有独立预算的前提下变成一句随口说的话。
- **承诺**：她答应跟进的事会出现在承诺板上，可改期、完成、放弃或转成定时唤醒；只有在证据表明值得说时才开口。

### 自主，但有刹车

- **七路唤醒调度**：用户消息、连接器事件、到期承诺、自定唤醒、清晨节律、心跳、夜间节律，按优先级合并。
- **开口前三道门**：有事可说、合适时机（静默时段 23:30–08:00、刚聊过冷却、主动开口日额度、用户优先让位）、说得出处。
- **自定唤醒**（`wake_schedule`）：可挂未完成承诺或自己的自记；支持自然时间（`30m` / `HH:MM` / `YYYY-MM-DD HH:MM` / ISO 8601）、显式过期时间，以及检查未果后自行续约。
- **唤醒管理**（`wake_manage`）：列出并取消自己的闹钟，不动承诺本身。
- **透明控制**：暂停全部主动行为两小时、提前结束时间盒、撤回待执行审批或连接器写权限、在「今天」页看估算的 token 花费。

### 连接器与工作台

- **连接器**：日历、邮件、备忘录、音乐、Safari、地图、天气、快捷指令，按范围授权。读取自动执行；写入必须确认，删除要确认两次。凭证存在系统钥匙串或复用系统权限。
- **工作台**：把有边界的编码任务派给隔离 git worktree 里的 worker，带 token / 步数 / 时长预算；合并或丢弃前可看 diff。
- **评测**：34 条离线契约用例（`evals/contract-v1.jsonl`）和一组小型 live 行为评测，用 `mangozctl eval` 运行。

### 命令行：`mangozctl`

- `mangozctl rebuild` — 从账本重建 SQLite 投影。
- `mangozctl export` / `mangozctl import` — 可移植的 `.mangozpack` 归档（可选是否带图片、是否剥离人物与承诺）。
- `mangozctl scrub` — 硬删指定账本行（备份原卷、改写壳行、清除派生数据、重建投影）。
- `mangozctl eval` — 运行契约集或行为评测。

---

## 架构

```
mangoz/                 macOS App target（SwiftUI + AppKit）— 界面、面板、菜单栏、唤醒循环
MangoZCore/             Headless Swift 包 — 账本、投影、agent 运行时、工具、
                        唤醒调度、记忆、连接器、评测、CLI（不 import SwiftUI / AppKit）
MangoZCore/Sources/MangoZKit   从 MangoX / MangoY 沿用的公共底座（事件日志、路径闸门、
                        URL 守卫、网页抓取、文本工具）
docs/                   功能设计文档（P0–P11，中文）
evals/                  离线契约集与 live 行为评测集
scripts/                门禁、图标生成、发布安装脚本
```

- **依赖方向**：App → `MangoZCore` → `MangoZKit`；Core 不依赖 UI 框架，整个引擎可以无界面单测。
- **依赖**：除系统 SDK（Foundation + 系统 SQLite）外零第三方依赖。
- **事件流**：唯一写入口是 `LedgerWriter`（一事件一行、fsync）；投影（`Projector` + SQLite）把事件折成表，投影损坏或落后时重放账本追平。

### 数据目录（`~/.mangoz/`）

| 路径 | 内容 |
|---|---|
| `ledger/ledger-*.jsonl` | 只追加的事件账本（唯一真相） |
| `ledger/ticks.jsonl` | 调度侧账（成本 / 调试用，可丢） |
| `db/mangoz.sqlite` | 账本投影（表 + FTS 索引） |
| `snapshots/*.json.gz` | 每轮实际发给模型的上下文快照 |
| `blobs/<sha256>` | 按内容哈希存放的图片等二进制对象 |
| `cache/speech/` | 语音转文字的临时录音 |
| `logs/` | 运行日志与坏尾备份 |

API key 只存 macOS 钥匙串（单条 vault，JSON 逻辑键），不进账本、日志或快照。

### 模型

- **MiniMax** 负责对话、生图、语音转文字，需要 MiniMax API key。
- **DeepSeek** 可选，用于 `web_search` / `web_fetch`（DeepSeek 搜索与抓取 API）；没配这把 key 时请求里不会带上这两个工具。
- 三条路由——**对话 / 夜间整理 / 心跳判定**——各自选模型与思考强度；不支持的组合会在发请求前被拒。
- 语义记忆用 SQLite FTS5 + bigram 分词，不上向量库、不做 embedding。

---

## 构建与运行

要求：**macOS 14+**、**Xcode 16+**（构建脚本优先使用 `/Applications/Xcode.app`）。

```bash
./scripts/gate.sh          # swift test（MangoZCore）→ xcodebuild build（mangoz）
open .build-app/Build/Products/Debug/mangoz.app
```

- 门禁必须输出 `GATE GREEN`。单测不联网（真实模型 live smoke 默认跳过，需 `MANGOZ_LIVE_SMOKE=1` 且钥匙串有 key）。
- Debug 构建显示名 `MangoZ Dev`、bundle id `moofs.mangoz.dev`，可与正式版并存。
- 首次启动在设置里（或按钥匙串提示）录入 MiniMax key，可选配 DeepSeek；数据写入 `~/.mangoz/`，调试时可用 `MANGOZ_HOME` 重定向。

## 安装发布版

GitHub Releases 提供未签名、本地 ad-hoc 重签的 arm64 `.app` zip、`checksums.txt` 和安装脚本：

```bash
shasum -a 256 -c checksums.txt
bash MangoZ-0.3.5-install.sh MangoZ-0.3.5-arm64.zip
```

安装脚本会解包、清除 quarantine、ad-hoc 重签、校验签名、检查同名副本，默认安装到 `~/Applications`。推送 `v*` tag 会触发 `.github/workflows/release.yml`：跑门禁 → 编 Release arm64 → 断言架构 / bundle id / 版本 / 图标 → 冒烟安装脚本 → 打 zip → 按 `CHANGELOG.md` 对应版本段创建 GitHub Release。

---

## 开发约定

- **设计先行**：行为变更同步更新对应的 `docs/Pn-functional-design.md`；`P0–P11` 是决策、不变量和验收标准的记录。
- **验证门禁**：每次提交前跑 `./scripts/gate.sh`，Swift 包测试与 App 构建都必须通过且零 warning。测试先写红、再改绿。
- **提交规范**：一行中文摘要 + 结构化前缀——`<type>(<scope>): <中文摘要≤40 字>`（例：`fix(wake): 承诺醒来注入带承诺 id 并默认沿用`）。type 只用 `feat` / `fix` / `style` / `refactor` / `perf` / `test` / `docs` / `ci` / `release` / `chore`；标题说不清原因或影响时才写 body；详情归 `CHANGELOG.md`。
- **发版流程**：两处 `MARKETING_VERSION` 一起改、CHANGELOG 加新段、README 版本与安装行同步、`release: …` 提交、打 annotated `vX.Y.Z` tag，由 CI 发布 Release；已推送的历史不重写。
- **文档语言**：功能设计文档为中文；两份 README 互为对应。

## 现状与边界

MangoZ 是正在高强度使用（dogfooding）的个人项目。当前边界：

- 只支持 macOS、arm64 构建，未上架、未公证（安装脚本本地重签）。
- 不做语音合成、视频或实时通话；只有语音输入。
- 不上向量检索或 embedding；只有 FTS5 召回。
- 不用 MCP；工具全在 Swift 里，agent loop 手写。
- 连接器事件订阅当前暂停。

## 许可

MangoZ 采用 **MIT + NO CLAUDE License（MITNC-1.0）**——见 [`LICENSE`](LICENSE)。这是一个宽松的 source-available 许可：排除 Anthropic, PBC 及其关联方、代理与自动化系统使用本作品；它不是 OSI 认证的开源许可证，SPDX 标识为 `LicenseRef-MITNC-1.0`。

截至 **0.3.4**（含）的已发布版本仍按发布时的 Apache License 2.0 授权；新许可仅适用于本次提交及之后的版本。
