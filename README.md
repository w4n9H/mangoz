# MangoZ

个人助理的原生 macOS 外壳（SwiftUI + AppKit）。三代关系：MangoX（AI 工作台）→ MangoY（画布 / 知识库）→ **MangoZ（常驻个人助理）**。

当前阶段：**P1 骨架完成**（S 小窗 / M 面板 / 设置窗 / 账本 + 投影 + 单回合对话）。详细规格见 `docs/P1-functional-design.md`，P0 见 `docs/P0-functional-design.md`。

## 构建与门禁

```bash
./scripts/gate.sh          # swift test（MangoZKit + MangoZCore）→ xcodebuild build（MangoZApp）
open .build-app/Build/Products/Debug/MangoZApp.app
```

- 要求：macOS、Xcode（脚本优先用 `/Applications/Xcode.app`）。
- 产物：`.build-app/Build/Products/Debug/MangoZApp.app`（`LSUIElement`，无 Dock 图标，只驻菜单栏 `Z`）。
- 单测不联网（真实 MiniMax live smoke 默认跳过，需 `MANGOZ_LIVE_SMOKE=1` 且 Keychain 有 key）。

## 已实现（P1）

- **S 小窗**：菜单栏图标左键弹出；状态行（在的 / 在写… / 没连上模型：<短因> / 还没配 key / 离线）+ 最近一句 + 输入发送；点外面 / ESC 收起。
- **M 面板**：宽 360 pt、高 500–660 pt 贴右缘；历史消息（按日分隔、用户右绿泡 / AI 左白泡 + 时间）、输入条、钉住、› / ESC / 点外面 / 30 s 闲置缩回；右缘窄标签与 S 的「展开 M →」可打开。
- **热键**：`⌥Space` 唤出 / 收起（M 开 → 收 M；S 开 → 收 S；都没开 → 弹 S）。
- **设置窗**：菜单栏图标右键「设置…」（⌘,），或点 S 的「还没配 key（打开设置…）」；录入 MiniMax API key 存 Keychain，状态行「已配 / 未配 / 校验失败」。
- **运行时**：启动顺序 锁 → 修坏尾（`logs/ledger-corrupt-*`）→ 取号 → `system(start)` → 追平 SQLite 投影 → UI；退出写 `system(stop)`；第二个实例启动只激活旧实例、不写账。
- **数据目录**：`~/.mangoz/`（`ledger/ledger-*.jsonl`、`db/mangoz.sqlite`、`snapshots/*.json.gz`、`logs/`）；API key 只在系统钥匙串，不进账本 / 日志 / 快照。
- **失败口径**：无 key 不落账；网络 / 401 / 429 / 5xx / 超时 / 空回复不写 `assistant_message`，状态行显示短因、草稿保留。

## 已知限制（P1 明确不做）

- 多模态只做语音输入（P2a 起）与图片理解（P2a 起）：**没有 TTS / 语音时刻 / 音色 / 视频 / 实时通话 / 生图**。
- 模型调用为非流式；工具 / 审批 / 朝主动提醒 / 叙事层（layers）/ 设置里的连通性校验属 P2+。
- 钉住状态只在本次展开有效，关面板即复位；不记窗口位置。
- 悬停 450 ms 滑出、菜单栏角标、明暗主题跟随均未做（P7）。
- 手测钩子（仅在 DEBUG 且显式设环境变量时生效）：`MANGOZ_SHOW_S=1` / `MANGOZ_SHOW_M=1` / `MANGOZ_SHOW_SETTINGS=1`、`MANGOZ_HOME=<dir>`、`MANGOZ_SKIP_KEYCHAIN=1`（跳过钥匙串读取，便于截图）。
