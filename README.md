# MangoZ

个人助理的原生 macOS 外壳（SwiftUI + AppKit）。三代关系：MangoX（AI 工作台）→ MangoY（画布 / 知识库）→ **MangoZ（常驻个人助理）**。

当前阶段：**P2 完成的叙事层**（六层投影 + 召回 + 夜间整理），在 P1 骨架（S 小窗 / M 面板 / 设置窗 / 账本 + 投影 + 单回合对话）之上。详细规格见 `docs/P1-functional-design.md`、`docs/P2-functional-design.md`，P0 见 `docs/P0-functional-design.md`。

## 构建与门禁

```bash
./scripts/gate.sh          # swift test（MangoZCore）→ xcodebuild build（mangoz）
open .build-app/Build/Products/Debug/mangoz.app
```

- 要求：macOS、Xcode（脚本优先用 `/Applications/Xcode.app`）。
- 产物：`.build-app/Build/Products/Debug/mangoz.app`（`LSUIElement`，无 Dock 图标，只驻菜单栏 `Z`）。
- 单测不联网（真实 MiniMax live smoke 默认跳过，需 `MANGOZ_LIVE_SMOKE=1` 且 Keychain 有 key）。

## 已实现（P1）

- **S 小窗**：菜单栏图标左键弹出；状态行（在的 / 在写… / 没连上模型：<短因> / 还没配 key / 离线）+ 最近一句 + 输入发送；点外面 / ESC 收起。
- **M 面板**：宽 360 pt、高 500–660 pt 贴右缘；历史消息（按日分隔、用户右绿泡 / AI 左白泡 + 时间）、输入条、钉住、› / ESC / 点外面 / 30 s 闲置缩回；右缘窄标签与 S 的「展开 M →」可打开。
- **热键**：`⌥Space` 唤出 / 收起（M 开 → 收 M；S 开 → 收 S；都没开 → 弹 S）。
- **设置窗**：菜单栏图标右键「设置…」（⌘,），或点 S 的「还没配 key（打开设置…）」；录入 MiniMax API key 存 Keychain，状态行「已配 / 未配 / 校验失败」。
- **运行时**：启动顺序 锁 → 修坏尾（`logs/ledger-corrupt-*`）→ 取号 → `system(start)` → 追平 SQLite 投影 → UI；退出写 `system(stop)`；第二个实例启动只激活旧实例、不写账。
- **数据目录**：`~/.mangoz/`（`ledger/ledger-*.jsonl`、`db/mangoz.sqlite`、`snapshots/*.json.gz`、`logs/`）；API key 只在系统钥匙串，不进账本 / 日志 / 快照。
- **失败口径**：无 key 不落账；网络 / 401 / 429 / 5xx / 超时 / 空回复不写 `assistant_message`，状态行显示短因、草稿保留。

## 已实现（P2 增量）

- **叙事投影**：事件账本折九表（`messages` / `episodes` / `facts` / `growth_proposals` / `prospects` / `people` / `procedures` 等）+ `recall_fts`；`growth(apply)` 五类效果（user_model / style.note / procedural.learn / prospective.add / relationship.propose）、`forget` 三档、`correction` 超集替换；删库重建自动重放，右键菜单「重建投影」手动重跑（账本只多 `system(rebuild, detail:"manual")`，不调模型）。
- **召回与画像**：bigram 全文召回（user_said / tool_output / inference / assistant_said / episode / procedure，权重 1.0 / 0.6 / 0.4，过期删除行过滤）；「# 当前画像」四节（关于你 / 挂着的承诺 / 人物 / 程序，上限 20/5/10/10、2000 token 截断、空态「（暂无）」）；【想起的事】带 `seq` 与标签进上下文，0 命中省略；`assistant_message.grounding` 写 `{recall_seqs, evidence_seqs}`。
- **装配**：稳定层 persona（bundle `Resources/persona/{constitution.md,seed.md}`，sha256 门启动校验，失败弹错且不写账不建库）+ 五块 blocks（persona / profile / recall / history / current）；M 气泡尾注 `hh:mm · §seq`。
- **夜间整理**：boot 后与回合成功后按本地 23:30 判定 `NightlySchedule.dueDay`；`NightlyOrganizer` 六步（切段压情景 ≤5 / 提案 ≤3 且 evidence 须在当天账本 / 到期扫描 expire + due / 抽检 3 条入 audit / 落账），每晚 ≤3 次 Flash 调用；同 `day` 幂等，`nightly(failed)` 不自动重试。

## 已知限制（P2 明确不做）

- 叙事层 UI（layers 按钮、朋友抽屉、承诺卡、状态页）与 `scrub` 硬删 → P5；工具 / 审批 → P3；按场景切模型 / 思考强度 → P2b；ASR / 图片 → P2a。
- 夜间整理真 Flash 的实际输出 JSON 稳定性未实机验证（mock 覆盖解析路径，手测第 8 项可选）。
- P2 系列不要求 UI 相关测试；本轮只跑单测 + 构建门禁。

## 已知限制（P1 明确不做）

- 多模态只做语音输入（P2a 起）与图片理解（P2a 起）：**没有 TTS / 语音时刻 / 音色 / 视频 / 实时通话 / 生图**。
- 模型调用为非流式；叙事层 UI 之外的工具 / 审批属 P3+。
- 钉住状态只在本次展开有效，关面板即复位；不记窗口位置。
- 悬停 450 ms 滑出、菜单栏角标、明暗主题跟随均未做（P7）。
- 手测钩子（仅在 DEBUG 且显式设环境变量时生效）：`MANGOZ_SHOW_S=1` / `MANGOZ_SHOW_M=1` / `MANGOZ_SHOW_SETTINGS=1`、`MANGOZ_HOME=<dir>`、`MANGOZ_SKIP_KEYCHAIN=1`（跳过钥匙串读取，便于截图）、`MANGOZ_PERSONA_DIR=<dir>`（读临时 persona 目录）、`MANGOZ_RUN_NIGHTLY=1`（启动后强制跑一次夜间整理）。
