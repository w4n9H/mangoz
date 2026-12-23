# Changelog

本文件按版本记录 MangoZ 的变更。格式参考 Keep a Changelog，版本号以 `mangoz.xcodeproj` 的 `MARKETING_VERSION` 与 git tag 为准。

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
