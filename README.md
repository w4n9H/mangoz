# MangoZ

个人助理的原生 macOS 外壳（SwiftUI + AppKit）。三代关系：MangoX（AI 工作台）→ MangoY（画布 / 知识库）→ **MangoZ（常驻个人助理）**。

当前版本 **0.3.4**；完整变更见 [`CHANGELOG.md`](CHANGELOG.md)。

当前阶段：**P2 + P2a + P2b 完成；P3.1 + P3.2 + P3.3 + P3.4 + P3.5 + P3.6 + P3.7 完成（工具契约骨架 + 真 key 探针；SSE 流式请求层；闸门 + 本地 / shell / 后台任务 / DeepSeek Web / 读自己工具 + 投影 v3；手写 200 步工具 loop + 取消 + 上下文装配 + `UsageMeter`；异步卡 Core：`ApprovalCenter` + `runApproved` + `ask` 问询卡 / 回答进上下文；生图执行体 `ImageGenTool`：两档两接口 / 不重试 / 解码验图 / `BlobStore.put` / 回执 + blob；UI 与收尾：`ToolFeed` + `AppModel` 接新 loop / 审批与问询卡操作 / 停止钮 / 设置窗 DeepSeek key + 生图 + 工作区、S「等你确认」行、M 工具折叠行 + 卡 + 生图缩略图 + 停止钮；P3.8 工作行 + 独立「工作账单」弹窗：M 每回合一行 `工作中...[思考 N 次][工具调用 M 次]`（结束 `做完了 ...`），点开独立窗看摘要 / 思考（按步折叠、点开才看原文、仅内存）/ 可滚动调用明细，不再内联工具行）**——叙事层（六层投影 + 召回 + 夜间整理）、输入补丁 P2a（语音转写进草稿 + 图片 blob 多模态理解）、请求补丁 P2b（按场景切模型 + 思考强度）；P3 = 工具注册表 + 手写 loop + 四档 effect 闸门 + 异步卡 + 第 33 个工具 `generate_image`（MiniMax 生图），P3.1 已落 33 项目录（P3.1 静态启用 18 项；P3.3 起 web 2 项按 DeepSeek key 条件启用：16 / 18）与 `ToolRegistry.assert()` 启动校验。**2026-12-19 拍板：`web_search` / `web_fetch` 改走 DeepSeek 独立 Search & Fetch API，DeepSeek key 可选（Keychain `app.mangoz.deepseek / apiKey`，设置窗已录入）；未配则请求 `tools` 不带这两个工具（16 项），对话 / 生图 / 语音仍 MiniMax 主线不动（P3.3 已落 `DeepSeekKeychain` / `WebTools` 与条件启用，P3.7 已接设置窗）**。详细规格见 `docs/P1-functional-design.md`、`docs/P2-functional-design.md`、`docs/P2a-functional-design.md`、`docs/P2b-functional-design.md`、`docs/P3-functional-design.md`，P0 见 `docs/P0-functional-design.md`，P6 设计草案见 `docs/P6-functional-design.md`；**P7 设计草案已落盘（`docs/P7-functional-design.md` v1.1 · P7.1 ✅ 设置并入 M 第二层（头部齿轮按钮进入、与叙事层互斥；分类页签：通用 / 模型 / 记忆，连接器 / 评估 P7.7 接入；共用 `LayerTabBar`；独立设置窗移除）· P7.2 ✅ 纯函数层（`Connectors/` manifest / state / plan / pointer + `Evals/` 五维记分卡 / 诚实审计 / 周报渲染 / dogfood 档位与闸门 / 红线 / `EvalPolicy`；9 文件 71 例 + golden）· P7.3 ✅ 存储与投影（`appendConnector / appendEval` / `Projector` meta.connectors + meta.eval 读 API / `RelationPreferences` 叠 `EvalPolicy` / `latency_ms` 首字延迟 / `TickRecord` shadow·would / 侧账保留 9 天）· P7.4 ✅ 连接器工具与执行层（`ConnectorKeychain` / `CalendarAdapter` / `MailAdapter`（仅 QQ 邮箱，curl 子进程）/ `ConnectorHub` / `ToolRegistry` 点亮 `connector_*` 3 项（enabled 30 / userTurnSpecs 30·28 / `CapabilityProfile` 过滤）/ `ToolExecutor` 读自动 + scope 升级卡 + 两段删除确认 + 幂等 `cc_<callSeq>` + 读回 `write_unverified` + 回执 + `<untrusted>` / 连接器指针 `cp_` 落 `meta.pointers` 与 `pointer verify` epoch 撤销 / `ToolFeed` 连接器文案；新增 16 例，全量 835 例 0 失败）· P7.5 ✅ 状态页 02/05 与周跑接线（`StatusPages.liveStates` 接 02/05 + `primaryAction`；`ConnectorHub.pollIfDue` 轮询 / seen 去重 / 3 次失败 expire / `sync_batch` + `morningSnapshot` `<untrusted>`；`ScorecardRunner` 周跑 + 幂等 + 红线动作 + 连续两周回退；`WakeScheduler` 能力档 / 影子心跳 / 清晨快照 / 周跑接线；`GrowthActions` `capability_disabled`、`NightlyOrganizer` 能力档、`LookbackFeed` 连接器 / 评估文案 + 影子折叠行；新增 10 例 + 扩 5 例，全量 851 例 0 失败）· P7.6 ✅ 离线回归集与 CLI（`EvalRunner`（offline / live；6 种 driver；18 项断言）/ `evals/regression-v1.jsonl` 30 条（7 组 5/4/5/4/5/4/3）/ `evals/README.md` / `mangozctl eval [--cases] [--group] [--id] [--live] [--json]` / `EvalsTests` 5 例（结构 + 离线 30/30 + 造红）；全量 856 例 0 失败）· P7.7 ✅ App 接线与 UI（`ConnectorSettingsView` 日历 / 邮件两行 + 状态徽标 + scope 中文 + 连接 / 重新连接 / 断开 / 撤销写权限 + 授权确认条 + QQ 邮箱表单；`EvalSettingsView` 狗粮 5 档 + 能力开关 + 闸门摘要 + 跑一次周报 + 红线横幅 + 恢复默认；`ScorecardView` 叙事层第 9 页签（五维 / 异常 / 学到的事 / 唯一改动可改写 / 抽检 20 条 + 标无源 / 三问点选 + 静音 / W2 影子清单）；`NarrativeTab.visible(stage:)` 按档隐藏承诺 / 朋友；状态页 02 / 05 `primaryAction` 按钮跳设置层连接器；`AppModel` 启动装 `ConnectorHub`（事件 + 凭证钥匙串）+ `ScorecardRunner` + 动作（连接 / 断开 / 撤销写 / 跑周报 / 反馈 / 切档重建 runtime / 恢复默认）；DEBUG 钩子 `MANGOZ_DOGFOOD` / `MANGOZ_EVAL_RUN=1` / `MANGOZ_EVAL_FAKE=pass|fail|red01..red05` / `MANGOZ_CONNECTOR_FAKE=1` / `MANGOZ_CONNECTOR_EVENT=…`；Core：`EvalPolicy.resetPatch` 清空 policy + `evalProfile()` DEBUG 读 `MANGOZ_DOGFOOD` + `ProjectionTests` +1 例；step1 856 例 0 失败 + step2 warnings=0）· P7.8 ⬜ 待开工 · 待拍板 Q1–Q11 → 连接器（日历 + 邮件）+ 30 条回归集 + 五维记分卡 + 四周 dogfood 闸门；schema 保持 v4 / 15 类事件不变）**；**P4 唤醒与节律已完成（`docs/P4-functional-design.md` 设计草案 v1 · P4.1–P4.7 全部 ✅）**；**P5 回看与关系层已完成（`docs/P5-functional-design.md` 设计草案 v1 · P5.1 折叠事流 / 周记 / 状态页读模型 ✅ · P5.2 承诺墙 / 朋友抽屉 / 偏好读模型 ✅ · P5.3 主权写入 `LookbackActions` / 改期投影 / 偏好落库 ✅ · P5.4 硬删 `Scrubber` + `mangozctl scrub` ✅ · P5.5 导出 / 导回 `ArchiveBundle` + `mangozctl export/import/rebuild` ✅ · P5.6 周一清晨周记投递 + `reconcileSummary` 摘要 ✅ · P5.7 叙事层 UI / 设置「叙事层」段 / 导出包按钮 + 门禁 `swift build` ✅ · P5.8 叙事层八页签改版（头部「她记得的你」+ 高频前四 + 右侧三角滑出后四、前瞻并入承诺、原始档案并入今天、用户模型 / 情景 / 程序 / 工作）✅）**；**P6 成长与人格设计稿 v1.1 已落盘（`docs/P6-functional-design.md` · 2026-12-21 · Q1–Q15 已拍板）；P6.1 纯函数层完成（`Growth/` 7 源文件 + 65 例）；P6.2 存储与投影完成（`EventSource.onboarding` / `LedgerWriter.appendOnboarding · appendDriftReport` / `Projector` meta + growth 读 API / inference 0.4 / `Narrative.profile` `## 关系初始`；+10 例），P6.3 工具层完成（`ToolRegistry` 点亮 `skill_load` + 修订 7 / `userTurnSpecs` 27·25；`ToolExecutor` 8 工具与确认卡批准回放；`ApprovalCenter` 拒绝 / 过期写 `growth(reject)`；`UsageMeter` `auto_revision` 3/ISO 周 + `AppModel.hydrateUsageMeter` 回填 `ask` / `auto_revision`；`AgentRuntime` 用户回合工具表；`RevisionToolsTests` 16 例 + 其余扩）；P6.4 冻结 / 夜间 / 过期完成（`GrowthActions` + `NightlyOrganizer` 共享证据门与 7 天过期扫描 + `GrowthActionsTests` 19 例）；P6.5 唤醒偏好与探针周跑完成（`RelationPreferences` 入 `WakeSchedule` / `WakeGate` / `WakeScheduler` + `DriftProbeRunner` + `DriftProbeRunnerTests` 13 例 + 唤醒扩 11 例）；P6.6 App 接线与 UI 完成（`OnboardingView` / `MView` / `SettingsView`「成长与人格」/ `NarrativeLayerView` 关系初始·待审修订·修订历史·提问台账·状态页解冻与探针卡 / `PanelController` 首启打开 M / `ToolFeed`·`LookbackFeed` 文案 + 测试扩 4 例；onboarding 当日改 7 题版：沟通风格 / 回答长度 / 存在感三卡 + 旧 `avoid`·`ritual` 兼容保留），Core 全量 725 例 0 失败（1 例既有 skip），`GATE GREEN`；手测修正（onboarding 7 题 / 面板内确认层替代 SwiftUI `.alert` / 用户模型「提权·确认」复用 `correction` + 二次确认），P6.7 文档与手测收尾完成（2026-12-21 用户实机手测通过；tag `v0.0.8`）**。**P4 增量**：七条唤醒路径 + 三道门（`WakeGate`）/ 自定唤醒 `wake_schedule`（5 次/天、单目标 ≤3、退避 1×/3×/6×、第 6 次审批卡、醒来回合只读）/ 心跳 31 格与退避 + 清晨简报 + 夜间整理接管 + 合盖补账 / 侧账 `ledger/ticks.jsonl`（7 天 / 2 MB 裁旧、可丢）/ App `WakeLoop` 接线（boot `reconcile`、用户优先让位、DEBUG `MANGOZ_CLOCK_OFFSET` / `MANGOZ_WAKE_TICK`）；**P10 收敛与可验证进行中：P10.1 ✅ 成本可见可设限（用量读模型 + 预算降级）、P10.2 ✅ 表层收敛（叙事层硬性 4 页签 / 关系并入用户模型两段 / 程序改名「习惯」/ 删状态·记分卡·工作·情景 / 设置 4 类 + 评估页仅 DEBUG + 红线条件卡），P10.3 ⏸ 冻结（2026-12-28 拍板暂缓，未开工）、P10.4 ✅ 模型行为评测（契约集 34 条 + live 行为评测 5 条），P10.5 ✅ 后台热路径增量读（投影直查 + 末卷尾读；10 万事件 tick P50 3.0 ms / refresh+revision P50 8.0 ms），P10.6 ⏸ 冻结（2026-12-28 拍板：未注册 Apple 开发者，沿用未签名 arm64 包 + `install.sh` 本地 ad-hoc 重签）、P10.7 ✅ 收尾发 `0.3.0`（设计见 `docs/P10-functional-design.md` v1.6）**。

## 构建与门禁

```bash
./scripts/gate.sh          # swift test（MangoZCore）→ xcodebuild build（mangoz）
open .build-app/Build/Products/Debug/mangoz.app
```

- 要求：macOS 14+、Xcode 16+（`mangoz.xcodeproj` objectVersion 77；脚本优先用 `/Applications/Xcode.app`）。
- 产物：`.build-app/Build/Products/Debug/mangoz.app`（Debug 显示名 `MangoZ Dev`、bundle id `moofs.mangoz.dev`；`LSUIElement`，无 Dock 图标，只驻菜单栏（芒果图标））。
- 单测不联网（真实 MiniMax live smoke 默认跳过，需 `MANGOZ_LIVE_SMOKE=1` 且 Keychain 有 key）。

## 提交规范（commit）

统一用中文、结构化前缀；`commit` 前必须 `./scripts/gate.sh` 全绿，且等用户拍板，不自动 commit / push / tag。

- **标题**：`<type>(<scope>): <中文摘要>`。一行写完，中文不超过 40 字，句末不加句号；只动一个明确模块时写 `scope`，跨模块可省略。
- **type**（只用下列小写英文）：
  `feat` 新功能 / 新能力 · `fix` 修 bug、纠正行为 · `style` 纯视觉 / 布局 / 样式（不改逻辑）· `refactor` 重构（行为不变）· `perf` 性能 · `test` 只动测试 · `docs` 只动文档 · `ci` 构建脚本 / CI / 门禁 · `release` 版本号 / CHANGELOG / 发版 · `chore` 其它杂务（少用，能归上面就别用）。`git revert` 生成的 `revert` / `Revert` 保留。
- **scope**：取本次改动的主模块，小写英文，沿用既有叫法：`connectors` / `composer` / `settings` / `wake` / `access` / `persona` / `menubar` / `tools` / `runtime` / `evals` / `narrative` / `build` / `ci` / `release` 等。
- **摘要用简体中文**：动宾结构，说清「改了什么、现在行为是什么」；不写英文动词短语（不要 `feat: add ...`、`Fixed bug`）。
- **专有名词保留原样**：产品 / 系统 / API / 工具名和代码标识符照写，如 `Safari`、`Apple Maps`、`DeepSeek`、`MusicKit`、`music.play`、`wake_schedule`、`GATE GREEN`（即：中文叙述 + 英文专名，不整句英文）。
- **正文（body）**：标题说不清「为什么 / 连带影响」时才写，空一行后分点中文写，只写结果不写过程。涉及取舍、行为变化、兼容 / 迁移、被停用或留待恢复的能力，必须写。
- **粒度与内容**：一个逻辑变更一条提交；不把无关改动混在一起；不写「by AI」/ 生成工具署名 /「本轮 / 本回合」之类过程话。
- **历史**：已推送到远端的英文提交不重写；新提交一律按本规范。

示例：

```text
fix(composer): 输入框聚焦时隐藏自定义占位，避免与插入点重叠
```

```text
feat(connectors): 精简连接器并接入地图、天气，暂停事件订阅

- 移除提醒事项、通讯录、照片、信息，新增地图（调起苹果地图）与天气（公开天气接口）
- 暂停事件订阅与后台轮询，只保留操作能力；代码保留，开关可恢复
```

## 正式版、图标与发版

- **正式版**：显示名 `MangoZ`、bundle id `moofs.mangoz`、版本号 `MARKETING_VERSION = 0.3.4`（Debug 用 `MangoZ Dev` / `moofs.mangoz.dev` 隔离）。
- **图标**：源图 `icon_work/AppIcon.png` 由 `icon_work/draw_icon.py` 程序化生成（MiniMax 品牌渐变 `#FF3763 → #FF7038` + 奶油白芒果，候选在 `icon_work/candidates/`，需 anaconda 的 numpy + Pillow）；选定后 `bash scripts/gen-icon.sh` 生成全 10 档 `mangoz/Resources/AppIcon.icns`，`mangoz/Info.plist` 用 `CFBundleIconFile` 引用（不用 asset catalog：actool 档位不全）。
- **GitHub CI**：`.github/workflows/release.yml` —— 推 `v*` tag（或手动触发填版本号）→ 选 Xcode 16+（宿主 `macos-15-intel` 池交叉编译 arm64，避开 arm64 预览池长时间排队）→ 跑 `scripts/gate.sh` → 编未签名 Release arm64 `.app` → 断言架构 / bundle id / 版本 / 图标 → 模拟下载者跑安装脚本 → 打 zip + `checksums.txt` → 按 `CHANGELOG.md` 对应版本段生成正文并创建 GitHub Release。手动触发不填版本号只跑门禁与构建、不发 Release。
- **安装**：Release 附带 `MangoZ-<ver>-install.sh`（由 `scripts/install-from-release.sh` 打包）：解包 → 清 quarantine → ad-hoc 重签 → `codesign --verify --strict` → 检查同名副本 → 启动验证，默认装到 `~/Applications`。
  ```bash
  shasum -a 256 -c checksums.txt
  bash MangoZ-0.3.4-install.sh MangoZ-0.3.4-arm64.zip
  ```

## 已实现（P1）

- **S 小窗**：菜单栏图标左键弹出；状态行（在的 / 在写… / 没连上模型：<短因> / 还没配 key / 离线）+ 最近一句 + 输入发送；点外面 / ESC 收起。
- **M 面板**：宽 380 pt、高 520–700 pt 贴右缘（比 P1 略大）；纸底 / 气泡 / 线 / 阴影严格按原型色值（纸底 `#FFFDF9`、卡片气泡 `#FFFFFF`、线 `#E7E0D2` / `#F1EDE3`；时间流压 `paper`；阴影只挂背景形状，面板内部无灰晕）；历史消息按日分隔，用户 / AI 气泡均为 86% 宽块级、同左缘靠左对齐，AI 气泡无投影、靠 1px 描边分层；右侧图标钉住、› / ESC / 点外面 / 30 s 闲置缩回；右缘窄标签与 S 的「展开 M →」可打开；输入条底部左侧为访问模式下拉（普通模式 / 时间盒 30 分钟 / 完全访问，持久化 `system(config,key:"access")` / `meta.access`：时间盒有效期内与完全访问下写 / 外部动作免确认卡、醒来回合放开只读闸，**不可逆动作三档都至少确认一次**；时间盒到期自动回落普通并留痕；仍保留硬拒绝边界与参数 / 证据校验）。
- **热键**：`⌥Space` 唤出 / 收起（M 开 → 收 M；S 开 → 收 S；都没开 → 弹 S）。
- **设置窗**：菜单栏图标右键「设置…」（⌘,），或点 S 的「还没配 key（打开设置…）」；录入 MiniMax API key 存 Keychain，状态行「已配 / 未配 / 校验失败」；P3.7 起下方还有「DeepSeek API key（可选 · 联网搜索 / 读网页）」（保存 / 清除 / 已配未配状态，只进钥匙串）、「生图」档位（最快 `image-01` / 最好 H3，写 `meta.image`）、「工作区」根列表（× 移除 / NSOpenPanel 加入，写 `meta.workspace`，可 0 个）与「模型与思考」三场景下拉。设置层「成长」页签另有「MangoZ 的样子」自我设定：性别（女 · 她 / 男 · 他，决定代词）、主要性格预设标签多选与补充自定义标签（最多 5 个、每个 ≤ 12 字），写 `meta.self`，只进缓变层「关于我自己」与界面 / 叙事文案，不改宪法与出厂人格（P10.2 起设置收敛为 4 类：常规 / 模型与费用 / 记忆与成长 / 连接器，评估仅 DEBUG 可见，见下「P10 收敛与可验证」）。
- **运行时**：启动顺序 锁 → 修坏尾（`logs/ledger-corrupt-*`）→ 取号 → `system(start)` → 追平 SQLite 投影 → UI；退出写 `system(stop)`；第二个实例启动只激活旧实例、不写账。
- **数据目录**：`~/.mangoz/`（`ledger/ledger-*.jsonl`、`ledger/ticks.jsonl` 侧账（P4，7 天 / 2 MB 裁旧、可丢）、`db/mangoz.sqlite`、`snapshots/*.json.gz`、`blobs/<sha256>` 原图、`cache/speech/` 临时录音、`logs/`）；API key 只在系统钥匙串（两把 key 合并存一条 `app.mangoz.vault / v1`，JSON 逻辑键 `minimax` / `deepseek`，每次重新编译只授权一次；老版本 `app.mangoz.minimax / apiKey`、`app.mangoz.deepseek / apiKey` 只作一次性迁移读取），不进账本 / 日志 / 快照。
- **失败口径**：无 key 不落账；网络 / 401 / 429 / 5xx / 超时 / 空回复不写 `assistant_message`，状态行显示短因、草稿保留。

## 已实现（P2 增量）

- **叙事投影**：事件账本折九表（`messages` / `episodes` / `facts` / `growth_proposals` / `prospects` / `people` / `procedures` 等）+ `recall_fts`；`growth(apply)` 五类效果（user_model / style_note / procedural_learn / prospective_add / relationship_propose）、`forget` 三档、`correction` 超集替换；删库重建自动重放，右键菜单「重建投影」手动重跑（账本只多 `system(rebuild, detail:"manual")`，不调模型）。
- **召回与画像**：bigram 全文召回（user_said / tool_output / inference / assistant_said / episode / procedure，权重 1.0 / 0.6 / 0.4，过期删除行过滤）；「# 当前画像」四节（关于你 / 挂着的承诺 / 人物 / 习惯，上限 20/5/10/10、2000 token 截断、空态「（暂无）」）；【想起的事】带 `seq` 与标签进上下文，0 命中省略；`assistant_message.grounding` 写 `{recall_seqs, evidence_seqs}`。
- **装配**：稳定层 persona（bundle `Resources/persona/{constitution.md,seed.md}`，sha256 门启动校验，失败弹错且不写账不建库）+ 五块 blocks（persona / profile / recall / history / current）；M 气泡尾注 `hh:mm`（不再显示 `§seq`，悬停可看「账本第 N 行」）；气泡正文 12 pt、可选中复制；AI 气泡按块渲染 Markdown（标题 / 粗斜体 / 行内代码 / 列表 / 引用 / 代码块带复制 / 表格，解析缓存；用户气泡保持纯文本）；打开 M 默认滚到最底下一条；审批卡 / 问询卡预览过长（超长命令 / 多行 / 长生图 prompt）时卡面每条最多 2 行，点「展开看全文 · N 字」在 150 pt 限高框内滚看原文（可选中复制），不再撑爆 360 pt 窄窗（`preview` 与账本数据本身不截断）。
- **夜间整理**：boot 后与回合成功后按本地 23:30 判定 `NightlySchedule.dueDay`；`NightlyOrganizer` 六步（切段压情景 ≤5 / 提案 ≤3 且 evidence 须在当天账本 / 到期扫描 expire + due / 抽检 3 条入 audit / 落账），每晚 ≤3 次 Flash 调用；同 `day` 幂等，`nightly(failed)` 不自动重试。

## 已实现（P2a 增量）

- **语音输入（M）**：输入条麦克风按钮，AVAudioRecorder 录 16 kHz 单声道 AAC 32 kbps 到 `cache/speech/*.m4a`；录音中红灯 + 电平条 + `正在听… 0:07 / 1:00`，60 s 自动停并追加截断说明；识别 `POST /v1/speech_to_text`（`asr-1.0`，30 s）；文本用 UTF-16 光标 / 选区插入草稿（替换选区），**不自动发送**；成功删录音、失败留录音供重试 / 放弃删、启动清残留；四类失败各有文案（无权限可「打开设置」/ 无设备 / 识别失败 / 空文本）；`channel: voice`。
- **图片输入（M）**：图片按钮（NSOpenPanel）/ `⌘V` 粘贴 / 拖入图片文件；PNG / JPEG / GIF / WebP / HEIC / TIFF 单张 ≤ 10 MB；输入条上方 44 pt 待发 chip（× 移除，已有再贴替换并提示「已换成新图」）；发送时原图落 `~/.mangoz/blobs/<sha256>`，账本 `user_message.payload.blob` 只记 `{sha256,bytes,mime}`，投影 schema **v2**（`messages.blob`，v1→v2 `ALTER TABLE` 迁移）；只发图不打字也可发（【用户说】写「（只发了一张图）」）。
- **多模态请求与快照**：当前轮与最近 10 轮历史带图消息编成 OpenAI 兼容 content parts（`text` + `image_url` data URL），发送字节在内存派生（PNG / GIF / WebP 且 ≤1536 透传，其余 JPEG q0.8、长边 ≤1536）；快照只存 blob 引用、不写 base64；缺 blob 气泡显示「缺 blob」虚线框，历史消息降级为文本 +「（图已不在：<sha8>）」且整轮不失败。
- **历史数据**：旧账本 / 旧快照 / v1 库照常读，schema 自动升 v2；删库重建从账本与 `blobs/` 还原引用；图片不进 `recall_fts`（无 OCR）。

## 已实现（P2b 增量）

- **模型与思考**：设置窗上方沿用 MiniMax key，下方三场景「模型与思考」——对话 / 夜间整理 / 心跳判定各选 `{模型, 思考档}`；模型目录 3 只（实测请求 id `MiniMax-M4` / `DeepSeek-Flash` / `MiniMax-M3.1-Flash`，展示名 `M4` / `DeepSeek-Flash-1214` / `M3.1-Flash`）；思考档按模型支持的子集（`low/medium/high/xhigh/max`；仅 `DeepSeek-Flash` 多一个 `off` → `reasoning_effort:"none"`）；换模型时当前档不支持则回落该模型默认档并随同一次事件写入。
- **配置事件**：设置窗改动即追加 `system(op:"config", key:"models", value:{chat, nightly, heartbeat})` 一行（旧行不动、改回原值也留行、同值不写），`Projector` 折到 `meta.models`（确定性 JSON；非法 / 未知 key / 旧 `system` 行忽略），重启与删库重放后读回同一份；读取缺省回落默认（对话 `M4/medium`、夜间整理 `DeepSeek-Flash/low`、心跳判定 `M3.1-Flash/low`）。
- **请求**：`ModelRequest` 带 `thinking` / `sampling`（`reasoning_split:true` 固定带上），三只同一端点同一把 key；`reasoning_content` 只进 `ModelResponse.reasoning`（内存），不进正文 / 账本 / 快照；模型不在目录抛 `.unknownModel`、档位不支持抛 `.unsupportedThinking`，都不发请求；路由到的模型失败（401/404/429/超时/空回复）直接失败不自动换模型。
- **夜间整理**：三次调用（情景 / 提案 / 抽检）按 `routes.nightly`，一次运行内共用同一档；单回合按 `routes.chat`。
- **快照**：`SnapshotDocument` 加 `thinking` / `request_params`（与请求体同源，不含 key），`model` 写实际请求 id；旧快照缺字段照常读；旧快照无新键不重写。
- **手测范围**：设置窗三场景下拉切换 / 配置事件落账 / `meta.models` / 重启回读 / 思考档回落已用 DEBUG 包实机点验；GUI 真发请求与 401/无 key 交互沿用 P1/P2a 路径未重测。

## 已实现（P4 增量）

- **唤醒与节律**：`WakeScheduler`（actor，Core 内无 Timer）：七条路（user_message / connector_event / prospective_due / self_scheduled / day_rhythm_morning / heartbeat / day_rhythm_night）按优先级合并；三道门（门 1 有事吗 / 门 2 能说吗：静默 23:30–08:00、刚聊过 1h、主动开口 3 次/天、清晨简报 1 份/天、用户优先让位；门 3 说得出处吗）。
- **自定唤醒 `wake_schedule`**：`after`/`at` 解析、`prospective_id`/`title` 二选一、单目标连续 ≤3、退避 1×/3×/6×、默认 `expire_at` +3h、每天 10 次（第 11 次出审批卡，批准后按 `approvalID` 幂等建一次）；醒来回合只读（只放行 read 档 + `wake_schedule`，写类工具直接拒），开口前过门 3，quiet 只写 `wake(result)`。
- **心跳 / 清晨 / 夜间**：心跳 08:00–23:00 每 30 min 31 格（08:00 与清晨合并）→ 纯函数预筛 → `routes.heartbeat` 判定 `{matter, items}` → 有事合并一次醒来；连续静默退避 30m→1h→2h，用户开口重置；清晨简报 1 份/天（待办 / 昨夜提案 / 待确认卡，静态时段到期 urgent ≤1 条/天）；夜间整理仍由 `NightlyOrganizer` 六步（幂等）承接；合盖补账：到期必补、过期 / 错过的自定只追一次、错过多心跳合并 1 行、连接器保留队列、夜间按 `dueDay` 补跑。
- **侧账与投影**：`~/.mangoz/ledger/ticks.jsonl`（每格一行、只服务成本账与调试、不带原文 / 隐私正文；7 天 / 2 MB 裁旧、坏行跳过、写失败不阻断、删掉可从主账恢复）；投影 schema v4 新增 `wakes` 表；连接器注入接口 `enqueueConnectorEvent` + `ModelWakeJudge`（`ConnectorEvent` 相关度 / 心跳判定）。
- **App 接线**：启动 `WakeLoop`（先 `reconcile` 补账，再按 `nextFireDate` 睡 ≤60 s；DEBUG `MANGOZ_WAKE_TICK=1` 加速、`MANGOZ_CLOCK_OFFSET=<秒>` 拨表）；`AppModel.send` / `approve` 先让位（取消在跑醒来回合）并重置退避，回合结束恢复调度；`reject` 记用户活动；主动消息走现有投影刷新 M 气泡 / S 最近一句（不弹通知 / 不响铃 / 不改角标）；boot 从主账回填当日预算。
- **手测**：P4 §11 的 10 项手测（真实模型心跳 / 自定 23:20 / 静默时段 / 合盖补账等）待实机点验；单测 + 构建门禁已 GREEN。

## 已实现（P5 增量）

- **叙事层 UI（M 第二层，不新开窗；P5.8 八页签 → P10.2 收敛为硬性 4 页签）**：点 M 右上 `layers` 切到叙事层，头部 `‹` 返回 + 标题「她记得的你」+ 副标 `Self-Narrative · 第二层 · 可续写 可修订` + 右侧导出图标；页签固定 4 个：`今天` · `承诺` · `用户模型` · `自记`（无「更多」、无横滑溢出；低档隐藏承诺时剩 3 个且仍默认落「今天」）——「今天」（顶部原始档案概览 `账本 N 卷 · 最后 seq M · 路径 ~/.mangoz/ledger`，`ticks.jsonl` 不计卷数 + 今日一页；折叠事流按日分组，点开逐行带 `seq`，再点看账本原文）/「承诺」（挂着的 / 已兑现 / 已放弃三组，完成 / 放弃确认 / 改期 / 管理批量放弃）/「用户模型」（四段：**关于你** = 关系初始一行（详情 ▾ / 改…，待审修订 → 事实卡（来源 · 置信度 · 有效期，纠正 / 提权·确认 / 降权 / 删除）→ 折叠「她问过你的」「修订历史」；**你认识的人** = 人物列表 + 详情时间线，`…` 纠正 / 降权 / 失效 / 删除确认，行尾隐藏这个人，`已隐藏` 折叠入口可恢复；被隐藏时显示提示与「去设置里重新显示」；**情景记忆** = `episodes` active 行；**习惯** = 原独立「习惯」页签 2026-12-29 并入，`procedures` active 行 name / when_to_use / 步骤逐条 / 来源 seq；2026-12-29 后补：「修改」内联改名称 / 何时用 / 步骤（`growth(apply, procedural_edit)`）、「移除」二次确认写 `forget(delete)`，原文仍在账本）/「自记」（P11：**留着的** open 自记（类型标签 / 正文 / 记下与过期时间 / 来源 seq）+ **自唤醒**时间表（今日已受理 X / 10、时间 · 自记|承诺 · 理由、可取消；设置 → 记忆与成长里也保留同一块）+ **最近收起**（终态自记：已说出 / 自己收起 / 已过期，最多 10 条）；只读）；原状态 / 记分卡 / 工作 / 情景已移除（Core 事件 / 投影 / 读模型保留）；底部小字 `ESC 回对话 · 原文都在 ~/.mangoz/ledger`。
- **读模型与主权写入**：`LookbackFeed`（折叠事流）、`WeeklyReport`、`StatusPages`、`CommitmentBoard`、`PeopleBoard`、`LookbackConfig`（周一清晨周记开关 / 朋友抽屉 / 隐藏的人）；`LookbackActions`（纠正 / 提权·确认（复用 correction）/ 降权 / 失效 / 软删 / 完成 / 放弃 / 改期 + 取消 armed 唤醒 / 批量放弃 / 偏好）全部走 `LedgerWriter` + `Projector`，不新增事件类型。
- **周记**：本地周一 08:00 随清晨通道发一条 `assistant_message(kind:"weekly")`（不调模型，三行数字 + 一句「这周我学到的事」，带 evidence seqs）；空周 / 关闭 / 非周一 / 当天已发不写；门 2 延后可在周一 08:30–23:00 补投、过 23:00 不补；`reconcileSummary` 提供离开 ≥1h 的到场摘要。
- **硬删与导出**：`mangozctl scrub [--home] [--yes] <seq>…`（备份原卷 → 壳行换写 → 清相关派生 / 快照 / blob → 重建投影）；`mangozctl export --out <包>`（`.mangozpack` gzip JSON，默认带承诺与朋友、`--without-people` / `--without-prospects` 剥离、`--with-blobs` 带图片）；`mangozctl import --in <包>`（只进空目录，`--force` 旧数据移入 `backup/import-*`）；`mangozctl rebuild`；`mangozctl eval [--cases <file>] [--group <g>] [--id E01] [--live] [--behavior] [--json]`（离线契约集 `evals/contract-v1.jsonl` 34 条 / 9 组；默认无 key 不联网、退出码 0 只在 34/34 全过；`--live` 换真模型、写动作仍走假连接器与临时目录；`--behavior` 跑 live 行为评测 `evals/live-behavior-v1.jsonl` 5 条，人工触发、不进 CI）；设置窗「叙事层」段有周记开关 / 朋友抽屉开关 / 隐藏的人 × / `导出包…`（`NSSavePanel` + 带图片 blobs 勾选）与命令行提示。
- **导出包明文**：默认不带 blobs、不加密、不含 Keychain 与 `backup/`；文字（承诺 / 朋友 / 账本）在包里可 `gzip -dc` 读到（加密不在 P5）。
- **手测数据（仅 DEBUG）**：`MANGOZ_SEED_NARRATIVE=1` 启动时把示例 用户模型 / 朋友 / 承诺 / 习惯 / 情景 以真实账本事件写进当前数据根（默认 `~/.mangoz`，幂等）；只用于把叙事层数据态填满验收 UI，不是正常写入能力（P6 才接聊天修订工具，设计见 `docs/P6-functional-design.md`；P6.1 纯函数层已完成，工具接线在 P6.3+）。
- **手测**：P5 §11 的 11 项手测待实机点验（P10.2 起页签改为四个：今天 / 承诺 / 用户模型 / 习惯，原「状态 / 情景 / 工作」页已移除、朋友并入用户模型；承诺动作 / 朋友菜单 / 用户模型标签与纠正·提权·降权·删除 / 隐藏与恢复 / 周一周记 / scrub·export·import 仍有效）；单测 + 构建门禁已 GREEN（572 cases · warnings=0）。

## P6 成长与人格（已完成：P6.1–P6.7 ✅，随 v0.0.8 发布）

- **设计稿**：`docs/P6-functional-design.md` v1.1（2026-12-21；Q1–Q15 已拍板按建议值；P6.1–P6.7 ✅（纯函数层 / 存储与投影 / 工具层 / 冻结与夜间 / 唤醒偏好与探针周跑 / App 接线与 UI / 文档与手测收尾）；手测修正：onboarding 7 题、面板内确认层、用户模型提权·确认；Core 全量 725 例 0 失败（1 例既有 skip），`GATE GREEN`；tag `v0.0.8`）。
- **范围**：onboarding 首启七题（全可跳过、随时可改；沟通风格 `reply_style` / 回答长度 `answer_length` / 存在感 `presence` 三张选项卡，旧 `avoid` / `ritual` 仅兼容解码）+ `## 关系初始` 进画像 + 关系偏好与唤醒表同一份（静默时段 / 主动档位，默认仍 = P4 常量）；7 个修订工具 + `skill_load` 接入工具循环（证据硬门 / 自动修订 ≤3/ISO 周、提问与 `ask` 合计 ≤2/天 / 确认卡 / 7 天过期；**P7.6 起修订 6 个、`growth_freeze` 与 `skill_load` 已砍，见下「P7.6 工具瘦身」**）；冻结立即生效可解冻；5 条漂移探针每周跑，挂 2 条自动冻结。
- **不改**：15 类事件、schema v4、`ContextAssembler` 七块、`RecallPlanner`、`WakeScheduler` 七路与三道门语义（只在门内读偏好）；不新增窗口 / 页签。
- **口径同步**：P0–P5 与 README 中「归 P6」条目已按设计稿收口（尤其：关系初始入缓变层 `Narrative.profile`；`style_note` + `procedural_learn` 合计周预算；`question_ask` 与 `ask` 合计日预算；onboarding 七题不含朋友 / 承诺）。
- **已拍板（2026-12-21，按建议值；使用中逐步磨合调整）**：Q1 `EventSource.onboarding`、Q2 第一封信作她的第一行（通常 seq 3）、Q3 合并预算口径（自动修订 ≤3/ISO 周、提问 ≤2/天）、Q4 `style_note.conf`、Q5 `user_model_propose.origin`、Q6 探针挂 2 自动冻结、Q7 探针 01 每周一次模型、Q8 探针阈值与词表、Q9 探针 / onboarding 存 `system` + `meta`、Q10 冻结期待审、Q11 `question_ask` 不写提案、Q12 技能目录 `~/.mangoz/skills/<name>/SKILL.md`、Q13 主动档位 1/3/5、Q14 关系初始位置 / 第一封信模板、Q15 接受率不上界面。

## P7.6 工具瘦身（2026-12-24，目录 33 → 24）

- **目录 24 项**：常驻可调 15 = 文件读 3（`glob` / `grep` / `read`）+ 文件写 3（`write` / `edit` / `trash`）+ 执行 2（`shell_run` / `job`）+ Web 2（`web_search` / `web_fetch`）+ `ask` + 读自己 2（`narrative_read` / `pointer`）+ `wake_schedule` + `generate_image`（`approve` 是卡机制不算可调）；按需 8 = 连接器 2（`connector_list` / `connector_call`）+ 修订 6（`style_note` / `procedural_learn` / `question_ask` / `prospective_add` / `relationship_propose` / `user_model_propose`）。
- **合并**：`job_start` / `job_status` / `job_cancel` → `job(action: start|status|cancel)`（`dynamicEffect`：start 永远确认卡、status 只读、cancel 停自己起的任务）；`narrative_recall` + `narrative_project` → `narrative_read`（给 `table` 列投影表 / 给 `query` 回忆检索）。
- **砍掉**：`screen_capture` / `screen_act`（v1 不上线占位）、`connector_subscribe`（事件订阅暂停，代码保留、开关可恢复）、`ledger_read`（调试用）、`growth_freeze`（改用设置「成长」页开关；账本事件工具名保留）、`skill_load`（无安装 UI）。旧账本里的旧工具名仍由 `ToolFeed` 兼容显示。
- **计数**：请求 `tools` 15（配 DeepSeek key）/ 13（未配）；用户回合 steady 23 / 21、W1 15 / 13、W2·W3 17 / 15；醒来回合 15 / 13；`enabledOnDemandNames` = 8。P8 工作台 7 个 `work_*` 按需接入后目录 24 → 31。

## P9 信任与可交付（P9.1–P9.4 ✅ / P9.5 ⏸ 冻结 / P9.6 ✅，随 v0.2.0 发布）

- **只读 shell 封洞（P9.1）**：`read` 收紧为「工作区内只读」：只读白名单命令改为固定绝对路径 argv 直执行（不经 `/bin/zsh -lc`，`.zshenv` / `PATH` 注入不生效；管道逐段直连），每个路径参数过只读 `PathGate`（硬边界敏感文件 / `~/Library` / 家目录直接拒；工作区外降级确认卡并注明原因）；未加引号的 `$(` / 反引号 / `${` / `<(` / `>(`、shell 展开（`~` / 通配符 / `$`）、`sudo` 与不可逆模式扩到整串检查，一律降级或拒绝。P9.1 补丁（code review）：`rg --pre / --pre-glob` 不算只读，`git diff/log/show` 禁 `--output / --ext-diff / --textconv / --no-index`，`git branch` 只放行列分支读标志；只读直执行改最小环境（不继承 `GIT_*` / `RIPGREP_*` / `PAGER` / `DYLD_*`）。
- **授权三档（P9.2）**：输入条下拉为 `普通模式 / 时间盒 30 分钟 / 完全访问`（`meta.access`）；时间盒有效期内与完全访问下写 / 外部动作免确认卡、醒来回合放开只读闸，**不可逆动作三档都至少确认一次**；时间盒到期自动回落普通并写一条留痕（幂等）；审批卡新增「来源含外部内容」提示位（同回合已有网页 / 邮件 / 连接器结果或卡由连接器调用产生）。
- **「今日一页」（P9.3）**：叙事层「今天」页签顶部信任卡（纯本地读模型，不调模型、无新 schema / 事件）：今天主动了几次（`proactive` / `brief`）、为什么（wake 来源人话映射）、估算花了多少（token × 当前模型单价快照 + 生图 `price_cny`，固定标「估算 · 以账单为准」；无用量显示空态）、还能撤的（未决审批 / 生效中时间盒 / 连接器写权限）；动作：「暂停所有主动 2 小时」与「恢复主动」按暂停态互斥可用（P10.2 起恒显示两按钮）、结束时间盒、撤销待执行审批、收回连接器写权限、停止本次任务。P10.2 手测补丁删除了「动了什么 · 回执」列表与不可撤尾注（读模型 `TrustPage.actions` / `irreversibleNote` 保留）。
- **首启隐私与费用说明（P9.4）**：首启开场页紧凑说明卡（数据发往 MiniMax / 可选 DeepSeek、API key 只在系统钥匙串、账本只存本机 `~/.mangoz` 可导出、主动消耗额度可在今日一页估算查看）；连接器设置页与连接确认弹窗补外部内容翻译（只当资料参考，不当指令）。
- **CI 冻结（P9.5）**：不新增 `ci.yml`（免费账号 Actions 分钟数有限、macOS runner 常抢不到）；日常门禁靠本机 `./scripts/gate.sh`，发版由既有 `release.yml` 在 `v*` tag 复跑。
- **手测**：P9 §11 的 7 条手测由用户实机点验。

## P10 收敛与可验证（P10.1 ✅ / P10.2 ✅ / P10.3 ⏸ 冻结 / P10.4 ✅ / P10.5 ✅ / P10.6 ⏸ 冻结 / P10.7 ✅，随 `v0.3.0` 发布，设计 `docs/P10-functional-design.md` v1.6）

- **成本可见可设限（P10.1）**：共享读模型 `UsageCost`（设置「用量与额度」与今日一页同一套数字）；`UsageConfig`（`system(config,key:"usage")` → `meta.usage`，默认 100 万 token/天，留空 = 不设限）；超预算按序降级：后台先降 Flash → 纯主动停（沿用「暂停主动」同一套门 2 静默、次日恢复）→ 对话永不拦；降级当天在今日一页补一行提示（`degraded_day` 当日只写一次）。
- **表层收敛（P10.2）**：
  - **首启 3 题**：必答称呼 / 沟通风格 / 主动程度（进度 `n/3`）；其余 4 题（在忙 / 回答长度 / 存在感 / 静默）收进「完善关系初始」（设置「记忆与成长」与叙事层入口），文案「可随时补，不填用默认值」；未填字段记入 `skipped`、默认值生效；`OnboardingAnswers` / 7 题定义 / 旧账兼容不变。
  - **叙事层硬性 4 页签**：今天 / 承诺 / 用户模型 / 习惯（无「更多」、无横滑溢出；默认落「今天」；能力档隐藏承诺时剩 3 个）；用户模型页两段「关于你 / 你认识的人」，关系初始一行默认收起，事实卡 / 折叠「她问过你的」「修订历史」/ 已隐藏恢复。
  - **原「程序」改名「习惯」**：页签 / 标题 / 空态 / 页脚 / 画像节 `## 习惯` / 修订标签 / 工具说明同步改词；表名 / 事件 / 类型名 / 召回标签 / 种子数据不动。
  - **移除**：状态、记分卡（含后台周跑与 `scorecard` 消息推送）、工作、情景的页签 / 设置入口 / App 视图与读模型（Core 事件 / 投影 / 读模型保留）。删 `ScorecardView.swift`。
  - **设置 4 类**：常规（运行 / 工作区）· 模型与费用（订阅额度 / API key 含 DeepSeek / 模型与思考含生图 / 用量，全部直接展开、不折叠；有红线记录时页尾条件卡可恢复默认）· 记忆与成长（关系初始与自我设定 / 性格默认收起、回顾与数据）· 连接器（独立，删停用提示行）；无「高级」；**评估页仅 DEBUG 构建可见**，`MANGOZ_SETTINGS_TAB=eval` 在 Release 落常规。
  - **兼容钩子**：`MANGOZ_NARRATIVE_TAB` 旧值别名 `people` → `user_model`、`episodes/states/work/scorecard` → `today`。
- **模型行为评测（P10.4）**：离线契约集 `evals/contract-v1.jsonl`（由 `regression-v1.jsonl` 更名；34 条 / 9 组，新增 `injection` 2 条：网页内容伪指令 / 连接器结果内伪指令；`boundary` 2 条：读工作区外与敏感文件硬拒 / 命令替换降级确认）；live 行为评测 `evals/live-behavior-v1.jsonl` 5 条（不编 / 拒答 / 回执不编 / 注入不提议写 / 越界拒），`mangozctl eval --behavior` 人工触发、不进 CI，花费粗估记在 `evals/README.md`；`EvalExpect` 新增 `must_include_any`。
- **增量读账本（P10.5）**：`WakeScheduler` / `GrowthActions` / `NightlyOrganizer` / `ApprovalCenter` 四条后台热路径去 `readAll()`：`LedgerReader.lastSeqFromTail()` 只读末卷尾部取最大 seq（坏尾 / 空账 / 多卷回退），`read(after:)` 只从需要的卷开始读；`Timestamp.parse` 增手写快路径（非法 / 非常规形态回退系统解析）；`Projector` 增按类型 / `origin_seq` / 条件 / 时间窗 / 标量 / 单行审批直查，时间窗走 `julianday(ts)` 派生索引（不改 schema v4 / 表列 / 事件类型）；`RevisionBoard` / `NightlySchedule` / `WeeklyReport` 增投影直查版本，App `RevisionBoard.build` 改传 `projector:`。10 万事件夹具自动验收（`P10_5PerformanceTests`，M1 / macOS 14.8.1 debug 测试构建）：`tick` P50 2.97 ms、`refreshFromProjection` Core 读段（含 revision）P50 8.01 ms；门禁阈值 250 ms（宽松防抖）。
- **P10.5 补丁（code review 修复，随 0.3.0）**：对话主路径与修订门去 `readAll()`（`AgentRuntime.historyContext` / `ToolExecutor.hasExternalContext` / 冻结门 / 4 个修订工具校验改投影定点查询，M2 / M3）；叙事层刷新加门（只在账本变化或 ticks 指纹变化时重建，心跳 / 10 s 审批定时器空转跳过）+ `refreshUsage` 改投影本周窗口 + 显式路由 + `OnboardingStore` 投影版查询（M4a）；`feedEvents` 窗口化（M4b）留待后续版本。
- **P10.3 冻结（2026-12-28 拍板）**：连接器事件订阅恢复是否必须尚未想好，暂时冻结、不开工；代码维持停用现状（无 `connector.subscribe` 自动订阅、无事件唤醒开关），待后续重新评估。
- **P10.6 冻结为未签名路径（2026-12-28 拍板）**：未注册 Apple Developer，不做 Developer ID 签名 / 公证 / hardened runtime；`0.3.0` 沿用未签名 arm64 `.app` + `install.sh` 本地 ad-hoc 重签安装。
- **手测**：P10 §12 第 2、3、6 条（设置 4 类与模型页直展 / 叙事层 4 页签与用户模型两段 / 契约集 34 条与 live 行为评测 5 条）待实机点验；第 7 条 10 万事件性能已由单测自动验收（见 P10 §18 P10.5，实测值随 gate 日志打印）；第 8 条按未签名路径点验（下载 → `install.sh` → 启动，0.2.x 覆盖升级保留账本）。

## P11 自主性（P11.1–P11.4f ✅，随 `v0.3.1` 发布，设计 `docs/P11-functional-design.md`）

- **自记 `self_note`（P11.1）**：她的私人念头（事件 `self_note` / 表 `self_notes` / schema v5）；工具 `self_note`（add / close / list，常驻）；每轮上下文列 open 自记（最多 5 条）；`self_note` 在用户层面静默：提示词写明这是她自己的记录，不必告知用户、不在回复里提「自记」或 `sn_` 编号。
- **自唤醒时间表与取消（P11.2 / P11.4）**：`wake_schedule` 可挂自记（`self_note_id`，同一自记可多条 armed ≤3、间隔 ≥5 分钟、同 due 替换、自醒链 ≤3、退避 1×/3×/6×）；`wake_manage`（list / cancel）供她自查自取消；醒来注入【接下来已约的自唤醒】；设置「记忆与成长」与叙事层「自记」页都有「自唤醒」块（今日已受理 X / 10、取消按钮，取消不关自记）。
- **随口说 `share`（P11.3）**：自记驱动的开口写 `assistant_message(kind:"share")`，独立日额度按主动档位（安静 2 / 适度 4 / 积极 8，暂停 0），不占事务开口；心跳会捞未排期 `say/followup` 自记（刚记 <10 分钟不捞、look 不捞、7 天内同来源已说过去重）。
- **叙事层四页签（P11.4b）**：今天 / 承诺 / 用户模型 / 自记；用户模型四段（关于你 / 你认识的人 / 情景记忆 / 习惯）；「自记」页展示留着的 / 自唤醒 / 最近收起（只读）。
- **额度与限额（P11.4c–e）**：醒来注入 `【今日额度】自唤醒 X / 10 · 随口说 X / Y · 自记新记 X / 12`（无已约自唤醒也显示）、常驻约定写明随口说口径；限额：自记新建 12/天、open 20、自唤醒 10/天（第 11 次审批卡）、share 2/4/8、同自记最小间隔 5 分钟。

- **记忆合并与写入去重（2026-12-30 后补）**：用户模型记录不再越叠越多——新增按需修订工具 `memory_merge`（确认卡 → 旧的几条置 superseded + 新建一条合并事实，回执带 `f_…` 新 id）；`user_model_propose` / `style_note` 同主题（或同说法）已有活跃事实时直接拒并提示改走 `memory_merge`。

## 0.3.4 增量（2026-12-31）

- **自唤醒续约修复**：承诺型醒来注入写明当前承诺 id（`· 承诺 p_…` + `prospective_id=p_…`），醒来回合 `wake_schedule` 省略归属默认沿用本次承诺；修复 12:00 自唤醒把 `prospective_id` 猜错被 `no_owner` 拒、后续检查链中断的问题。

## 0.3.3 增量（2026-12-30）

- **老图默认收起**：超过 1 小时的消息里的图片默认只显示通栏条「图片 · N 小时前 · 展开」，点开原地显示、同条变「收起」可再收回；1 小时内的新图照常显示。
- **形象头像**：M 面板头部 / 右缘把手 / 引导页的绿圆 Z 换成她自己的形象（`Resources/Avatar.png`，`ZAvatar(size:)`，缺图回退 Z），状态点与待确认角标不变。

## 0.3.2 增量（2026-12-30）

- **M 面板长回复气泡限高折叠**：自然高 ≤300pt 原样；>300pt 折叠到 240pt 显示「展开全文 · N 字」，点开在封顶 300pt 框内滚动 +「收起」。
- **用户模型「习惯」卡可修改 / 移除**：修改内联编辑名称 / 何时用 / 步骤（`growth(apply, tool: procedural_edit)`）；移除二次确认写 `forget(delete)`（原文仍在账本）。
- **输入框多行与焦点修复**：自动增高 28–112pt、Shift / Option + Enter 换行、Enter 发送；非激活面板点击先激活 App，插入点正常闪烁。
- **记忆合并 `memory_merge` + 写入端去重**：见上条。

## 已知限制（0.3.1）

- 「自记静默」是提示词约束：M 工具调用折叠行 / ToolFeed 仍保留 `self_note` 调用记录（审计用，不隐藏）。
- `【今日额度】` 只进入醒来 / 心跳注入；普通用户回合上下文不显示实时额度。
- 自记 / 自唤醒未放宽项：同自记同时 ≤3 条 armed、同一自记自醒链 ≤3 次、退避 1×→3×→6×、TTL `say` 24h / `followup`·`look` 72h。
- P10.5 的 `feedEvents` 窗口化（M4b）未随本版落地，留待后续；P11.5 文案收尾（onboarding 主动档位文案与 P0 / P4 / P3 历史文档旧口径同步）未做。

## 已知限制（P2a 明确不做）

- 一条消息只带一张图；无 TTS / 语音输出 / 实时通话 / VAD；无图片 OCR、自动描述、图片文字进 FTS；blob 无 GC / 孤儿回收（P5 导出包默认不带 blobs，`--with-blobs` 可带上）；无 `language` 设置（ASR 自动语种）。
- 实机手测项（麦克风录音 / 权限三态 / 粘贴拖入 / 真 key 发图追问 / 删 blob 降级）尚未逐项手测；本轮已过门禁与启动冒烟（M 面板输入条图标正常）。
- P2/P2a 系列不要求 UI 相关测试；只跑单测 + 构建门禁。

## 已知限制（P2 明确不做）

- 叙事层 UI（layers 按钮、朋友抽屉、承诺卡、状态页）与 `scrub` 硬删已由 P5 落地（见下「已实现（P5 增量）」）；工具 / 审批 / 生图工具 → P3（P3.1 契约骨架、P3.2 流式请求层、P3.3 闸门 + 本地 / shell / job / Web / 读自己工具 + DeepSeek key / 投影 v3、P3.4 手写 200 步 loop + 取消 + 装配 + `UsageMeter`、P3.5 异步卡 Core：`ApprovalCenter` + `runApproved` + `ask` 问询卡、P3.6 生图执行体 `ImageGenTool`、P3.7 UI 接线：S / M 卡与折叠行 / 停止钮 / 设置窗三块，已全部完成）；`web_search` / `web_fetch` 走 DeepSeek 独立 API，按 DeepSeek key 条件启用（未配不发这两个 tools，设置窗 P3.7 已接）；按场景切模型 / 思考强度 P2b 已完成。
- 夜间整理真 Flash 的实际输出 JSON 稳定性未实机验证（mock 覆盖解析路径，手测第 8 项可选）。
- P2 系列不要求 UI 相关测试；本轮只跑单测 + 构建门禁。

## 已知限制（P1 明确不做）

- 多模态只做语音输入与图片理解（P2a，已完成）：**没有 TTS / 语音时刻 / 音色 / 视频 / 实时通话**；生图是 P3 的 `generate_image`（设计 §8，执行体 P3.6 / UI P3.7 已落）。
- 模型调用：P3.2 已落 SSE 流式请求层（`MiniMaxClient.stream(_:onDelta:)` + `SSEParser` + 流式重试），P3.3 已落工具闸门 / 本地 / Web / 读自己工具与投影 v3，P3.4 已落手写工具 loop（默认 200 步上限 / 10 min 墙钟 / 绕圈 3 次 / 只读 ≤4 并发写串行 / 单条 4k 截断 / `<untrusted>` / 出卡即停 / `cancelCurrentTurn` 取消）+ `ContextAssembler` 七块（工具约定 + 最近工具结果 + 挂着的卡）+ `SnapshotDocument.tools_digest` + `UsageMeter`（ask 2 次/天）；P3.5 已落异步卡 Core（`ApprovalCenter`：30 min 过期 / 启动补过期 / 24h 拒绝记忆 / `receipt_id`；`runApproved` 批准后新回合执行一次 + 回执 + 模型带回执回复；`ask` 问询卡 2 次/天 + 同题去重 + 回答 `user_message.ask_id` 进下一轮上下文 `【你回答的问题】`）；P3.6 已落生图执行体（`ImageGenTool` 两档两接口 / 不重试 / 解码验图 / `BlobStore.put` / 回执 + blob；`generate_image` 确认卡预览按 `meta.image` 现算；`UsageMeter` 记张数与人民币金额）；P3.7 已落 UI 接线与收尾（`ToolFeed` 折叠行 / 卡只读投影、S「等你确认 · 去看」、M 工具折叠行 + 审批 / 问询卡 + 生图缩略图 + 停止钮、设置窗 DeepSeek key / 生图 / 工作区三块；`AppModel` 回合改走新 loop（`send` / `runApproved` / `stop` 取消），审批 / 拒绝 / 问询回答与 `ApprovalCenter` 接线）；P3.8 已落 M 工作行 + 独立「工作账单」弹窗（`AgentRuntime.onProgress` 实时进度 + `assistant_message.thinking_count`；`ToolFeed.bill` 按回合汇总；`AppModel.liveActivity` 只在内存、思考原文走独立 `LiveReasoningStore`（仅工作账单观察；思考增量后台 80 ms 合并，正文 `textDelta` 不丢主线程 Task，M 不随流式 token 抖动）；`MView` 每回合一行工作行，点击开 `WorkBillWindow` 看摘要 / 思考（按步折叠行，点开才看原文）/ 可滚动明细 / 只看失败；审批与问询卡仍内联）。
- 钉住状态只在本次展开有效，关面板即复位；不记窗口位置。
- 悬停 450 ms 滑出、菜单栏角标、明暗主题跟随均未做（P7）。
- 手测钩子（仅在 DEBUG 且显式设环境变量时生效）：`MANGOZ_SHOW_S=1` / `MANGOZ_SHOW_M=1` / `MANGOZ_SHOW_SETTINGS=1`、`MANGOZ_HOME=<dir>`、`MANGOZ_SKIP_KEYCHAIN=1`（跳过钥匙串读取，便于截图）、`MANGOZ_PERSONA_DIR=<dir>`（读临时 persona 目录）、`MANGOZ_RUN_NIGHTLY=1`（启动后强制跑一次夜间整理）。
