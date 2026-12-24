# MangoZ 功能设计文档 · P8（工作台：把重活外包给本机 CLI Agent / Git worktree 隔离 / diff 审阅与审批合并）

> 状态：设计定稿 v2.3（收窄版 · 已拍板）· 2026-12-24 · **Q1/Q2/Q4/Q5/Q6/Q7/Q8/Q9 已定，Q3 视觉待你最后点头**（基线 `v0.1.2` / `2c3a29d`：P1–P7 已完成；schema 保持 v4 / 15 类事件 / 12 个 `EventSource` 不变，Q1 已拍板沿用 `meta.work`）
> v1.1–v1.3：先后取消 transcript 侧账与上下文投影、写实异步并行与暂停/继续、逐个字段核对 UI 数据来源。
> v2.3（2026-12-24，用户追加硬约束）：**CLI 必须被硬限制在工作目录里**——每个任务启动的 CLI 一律经 `sandbox-exec`（Seatbelt）套上按任务生成的沙箱 profile：除任务 worktree、任务专属 TMPDIR、该 CLI 自己的状态目录与主仓库 `.git` 里任务必需的子路径外，**任何位置不可写**；`~/.mangoz`（除 worktree / 任务 TMPDIR）与 `~/.ssh` 不可读；套不上沙箱就 **fail closed**（`failed / sandbox_unavailable`，不降级裸跑）。不再依赖 prompt 自觉，不再是「P8.2 再评估」。
> v2.2（2026-12-24）：**M 面板的工作台横条改为固定条**——从对话流里挪到输入框正上方（消息滚动区之外），有非终态任务就常驻显示、不随对话滚走；对话流只保留需要你决定的合并审批卡与唤醒气泡。
> v2.1（2026-12-24）：**Q1–Q9 拍板**——事件沿用 schema v4 + `meta.work`（Q1）；首期只接 Pi（Q2）；完全访问下 `work.merge` / `work.discard` 仍出升级审批卡（Q4）；合并目标是仓库当前分支（Q5）；设置层**新增第 6 个页签「工作台」**（Q6，不再放模型页底部）；默认并发 3 / 总超时 90 min / 无输出 30 min、**不做花费与预算**（Q7）；不做手机远程（Q8）；**退出 App 时有任务在跑先弹确认框「立即中断并退出？/ 取消」，不直接退出**（Q9）。
> v2.0（2026-12-24）：**拿不到或口径不定的信息全部默认不做、从 UI 取消**——不做花费/预算估算、模型名、过程日志页签、活动流/工具调用数/测试结果、原生 resume/session 指针、登录态探测、stdin 注入；工作台只展示**确定拿得到**的信息：MangoZ 自己的状态/耗时/任务单 + 本地 git 的 diff 与统计 + 进程退出码。**每次启动 CLI 都是全新会话**，「继续 / 返工」= 同一 worktree 新会话 + 交底 prompt（任务单 + 当前 diff stat + 新指令）。
> 前置：`docs/P0-functional-design.md`（§4 路线、D5 / D9 工程纪律、提交规范）、`docs/P1-functional-design.md`（15 类事件信封、只追加账本、`AppPaths`）、`docs/P2-functional-design.md`（`Projector` 投影 + `meta`）、`docs/P3-functional-design.md`（33 项工具目录 / 四档 effect `read·write·external·irreversible` / `ToolExecutor` / `ApprovalCenter` 卡 + 回执）、`docs/P4-functional-design.md`（七路唤醒 / `WakeGate` / `WakeScheduler`）、`docs/P6-functional-design.md`（`DriftProbeRunner`、面板内确认层 `ZConfirmOverlay`）、`docs/P7-functional-design.md`（连接器 2.0 / 设置层 / `CompactMenu`、自绘开关）。
> 原始依据：`docs/raw/mangoz-workbench-ui-v0.1.html`（`[WB]`：工作台窗 800×700、M 面板输入框上方固定状态条与合并审批卡、新建任务弹窗、两条发起流程；原型按 v2.0 同步删掉了预算/花费/模型/日志/活动流/测试，v2.1 补了退出确认框示意）。
> 设计取舍参考（不引入依赖）：T3 Code（`pingdotgg/t3code`，MIT）、Orca（Stably AI，MIT）——「借协议与交互，不嵌应用」；Git worktree 隔离是品类共识。

## 1. 目标与验收

MangoZ 的定位是「充分了解你、替你拿主意的助理」，所以对话主脑跑贵模型（M4 级）；干活的成本敏感，所以**重活外包给本机已装、已登录的 CLI Agent**（Pi / Codex / CodeBuddy 等），它们用各自配置的模型与凭证。P8 把「主脑派活，CLI 干活」做成一个可审计、可审批、可回滚的工作台：M 负责理解目标、拆活、要你拍板与验收；CLI 在独立 git worktree 里改代码；你在一个类似 ADE 的窗口里看队列、看 diff、写评论返工、批准合并。

必须同时成立：

1. **本机 CLI 统一托管（先 Pi）**：`WorkerManifest` 记录 CLI 的可执行名、版本探测参数与无头启动模板；启动时探测可执行文件与版本（`work.cli.list` / `mangozctl work clis`），不可用 / 未接入的不进派活单选；找不到报 `cli_missing`。**P8.1 只启用 Pi**（本机实测 1.7.0：`pi --print "<prompt>"` 非交互、cwd = worktree、退出码即结果）；Codex / CodeBuddy 在 P8.4 有实机并实测后加进 manifest，未实测不启用。CLI 复用自身凭证（BYOS），不探测登录态（失败按退出码反馈）。
2. **一任务一 worktree 一分支，主工作区零改动**：`git worktree add ~/.mangoz/worktrees/<repo>/<task_id> -b mangoz/<task_id> <baseline>`；`task_id` 形如 `wt_7f3a`；基线 commit 记进事件；主工作区脏不脏都不碰。**CLI 进程一律套 `sandbox-exec` 硬限制工作目录**（写只允许该 worktree + 任务 TMPDIR + 该 CLI 状态目录 + 主仓库 `.git` 中任务必需的子路径；`~/.mangoz` 其余与 `~/.ssh` 禁读；见 §6）；沙箱不可用则任务起不来（fail closed），不降级裸跑。**同一仓库允许多个任务并行**（各自 worktree / 分支），合并时按顺序 dry-run、冲突转人工。合并 / 丢弃前 worktree 与分支都保留，可随时重看 diff。
3. **全异步、多任务多 CLI 并行**：`work.delegate` 立即返回 `task_id`（M 回合不阻塞等 CLI，工具结果只说派给谁、在哪个分支）；`TaskBoard` actor 后台调度，默认并发 3（1–5 可配），不同仓库 / 同一仓库不同分支 / 不同 CLI 都能同时跑；超出并发 FIFO 排队，排队可取消。每个任务独立进程组、独立 worktree，互不影响；同仓库并发 git 操作短暂锁冲突自动重试（最多 3 次）。关工作台窗 / 关 M 窗**不停止任务**；只有「停止」或退出 MangoZ 才停进程。
4. **随时停、随时接上（每次启动都是全新会话）**：
   - `work.stop` 停进程组（SIGTERM → 5 s → SIGKILL），任务进 `paused`，worktree、已改文件、分支全部保留；`paused` 可看 diff、可丢弃，不允许直接合并半成品。
   - **每个任务每启动一次 CLI 就是一次全新会话（全新上下文）**；MangoZ 不读、不存 CLI 的会话文件，不依赖任何 CLI 的 resume 能力。
   - 「继续 / 返工」（`work.resume` / `work.message`）= 在**同一 worktree / 分支**上再起一次 CLI 新会话，prompt 用固定交底模板：`原任务单 + 当前 git diff --stat + 你新增的指令`，并写明「在当前分支上接着干，不要重做已有改动」。UI 明示「新会话 · 已附现状摘要」，不假装续上了记忆。`paused` / `failed` / `interrupted` 都走这条路；`needs_review` 的返工也是同一机制（附 diff 行内评论）。
   - 退出 MangoZ 时若有 running 任务：**先弹确认框「还有 N 个任务在运行——立即中断并退出？ / 取消」**（Q9 已拍板），不直接退出；选「立即中断并退出」才停进程组、全部标 `interrupted` 并继续原有退出流程，选「取消」则留在 App 任务继续跑。无运行中任务或只有 queued 时直接退出（queued 不弹确认、重启后不自动起）。重启**不自动续跑**，工作台顶部横幅「N 个未完成任务：全部接上 / 逐个处理 / 全部丢弃」防意外触发；`queued` 重启后停在队列也不自动起，随横幅一键恢复。
5. **只展示确定拿得到的信息**：MangoZ 只掌握进程生死（spawn / exit / stop）、退出码、耗时、stdout/stderr 是否仍有输出（用于无输出超时）；**不解析 CLI 输出格式、不读取 CLI 的 session JSONL、不存过程日志**。工作台里所有数字/文本只有四类来源：① MangoZ 自己（账本状态、耗时、任务单、指令、队列）；② 本地 git（diff、文件数、±行、冲突、基线、merge commit）；③ 进程结果（退出码；失败横幅可带 stderr 最后一行 ≤200 字，仅在内存中，不落账本、不进上下文）；④ CLI 探测（可执行文件 + 版本）。**不做花费/预算估算、不显示模型名、不设日志页签、不展示活动流/工具调用次数/测试结果、不探测登录态、不做 stdin 注入**（各 CLI 上报口径不一或拿不到）。
6. **工作台窗口（[WB]）**：独立窗口 800×700（可缩放，记忆尺寸），左 250 pt 任务队列（状态筛选 + CLI 徽标 + 状态胶囊 + 标题 + 分支 + 耗时），右详情（头：标题 / 状态 / meta 胶囊（任务 · 仓库 · 分支 · 耗时 · worktree 路径）；**只有两个页签：概览 / diff**；底部操作条随状态变 + 合并确认条）。概览 = 提示横幅 + 指标卡（用时 / 改动文件数 / diff 行数）+ 改动文件列表 + 任务说明（账本里 `prompt` 原文 + 逐条 `instruction`）；diff 由 MangoZ 直接 `git diff <baseline>` 现算（运行中也能看），按文件 + hunk 展示，行内评论后一键「带着评论返工」；合并前展开确认条（`--no-ff`、不 push、无冲突才可点）。视觉与 [WB] 一致：同一套颜色变量、同一 `CompactMenu` 下拉与 30×17 自绘开关口径。
7. **审批不绕过、完全访问不越界**：
   - `work.delegate`（派活）：用户回合内由 M 发起——**不出审批卡**（写账本 + 建 worktree，不碰主分支、不对外）。
   - `work.merge` / `work.discard`：出 `ApprovalCenter` 审批卡（合并确认条 + 确认卡；丢弃为 `irreversible` 两段确认，先删分支再清 worktree）；`work.merge` **永不自动 push**、只合并到当前分支、冲突则不执行。
   - 唤醒回合（`worker_event` 触发的 turn）工具表里**没有** `work.delegate` / `work.resume` / `work.merge` / `work.discard`，只能读状态与汇报——防递归派活。
   - 完全访问模式沿用 `ToolExecutor` 现行 `fullAccess` 语义（`wake.schedule` 除外）；**`work.merge` / `work.discard` 也排除**（Q4 已拍板：完全访问下仍出升级审批卡，合并与删除必须人工点）。
8. **时间和上限**：每任务总超时 90 min（可配）、连续无输出 30 min（可配；stdout/stderr 任意字节到达即重置计时）自动停 → `failed`（`error_code: timeout | idle_timeout`，可继续）；**不做花费看门**——成本靠超时与并发上限兜底，CLI 自身额度/模型由用户在 CLI 里配置。
9. **唤醒不刷屏**：任务进入 `needs_review`（文件数 > 0） / `failed` / `interrupted` 时只把一条 `worker_event` 入队 `WakeScheduler` 新增的路；**规则优先、不调模型判定**；通过 `WakeGate` 三道门后写一条 `assistant_message(kind:"work")` 气泡，文案由模板 + git 统计生成（例：「`wt_6c1e` 改完，3 个文件 +86 −12，等你确认要不要合。」）；工作台整体状态由 M 面板**固定在输入框上方**的状态条体现（常驻、不随对话滚走、不写进对话流，见 §9.2）；纯进度不写对话，静默时段顺延。
10. **可审计可恢复**：任务状态机全部走 `system(op:"work", key:"task")` 落账本，`Projector` 只折状态字段（任务表 + 全局配置）；**不存对话、CLI 输出、diff 内容、上下文**；**任务单 `prompt` 与每次返工 `instruction` 必须落账本**（审计「让它干了什么」用）；崩溃重启后 `running → interrupted`，`work.resume` 在新会话上接着干；worktree 与分支不自动删。
11. **兼容**：不新增事件类型（仍 15 类）、`EventSource` 仍 12 值、不升 schema（仍 `currentVersion = 4`），任务状态走 `system(op:"work")` + `meta.work`；旧库缺 `meta.work` = 无任务 + 默认配置；删库重建逐表一致。不新增通知 / 声音 / 角标 / CU / MCP。**Q1 已拍板沿用 v4 + `meta.work`**；若以后 `meta.work` 扛不住（任务 > 50 条历史查询、跨设备等），再单独立项升 v5。

## 2. 范围

**做**：

- `MangoZCore`：新增 `Workbench/`
  - `WorkerManifest.swift`：`WorkerCLI`（`.pi`；`.codex` / `.codebuddy` 留枚举位但 P8.4 实测后才入表）、`WorkerManifest`（`displayName` / `executable` / `versionArgs` / `launchArgs`（含 prompt 占位）/ `stateWritablePaths`（该 CLI 自己的状态目录，写白名单用，如 `~/.pi`）/ 环境变量约定）；**不含** 模型、usage、session 定位、resume 参数。
  - `CLIAdapter.swift`：`protocol CLIAdapter`（`probe()` / `launch(prompt:workdir:taskID:)` 经 `sandbox-exec` 启动子进程并等待退出码 / `stop(force:)` 杀进程组）+ `ProcessCLIAdapter`（`sandbox-exec` + 独立进程组 + 超时 + 环境白名单 + stdout/stderr reader 只统计输出活动时间与保留 stderr 末行 ≤200 字于内存，不落盘、不解析格式）+ `FakeCLIAdapter`（可脚本化：sleep、写文件、越界写、非零退出、不输出，供单测 / `mangozctl --fake` / `MANGOZ_WORK_FAKE_CLI=1` 手测）；**沙箱启动失败一律报 `sandbox_unavailable`，没有「不加沙箱直接跑」的分支**（仅开发钩子 `MANGOZ_WORK_NO_SANDBOX=1` 可绕过，默认关、开启时 UI 红标「未沙箱」，不进任何默认路径与测试）。
  - `WorktreeManager.swift`：`add` / `remove` / `branchName` / `currentBranch` / `baselineSHA` / `changedFiles` / `mergeDryRun`（`git merge-tree --write-tree`）/ `merge`（`--no-ff`，冲突不动主分支）/ `diffSummary`（`--numstat` + `-U3`，未跟踪新文件先 `git add -N`）。
  - `DiffSummary.swift`：解析 `--numstat` + `-U3` 为 `[DiffFile(files: [DiffHunk])]` 纯模型，供工具返回与 App 展示复用。
  - `HandoffPrompt.swift`：继续 / 返工的交底 prompt 拼接纯函数（模板见 §4）。
  - `TaskBoard.swift`：`actor` 队列与并发（默认并发 3、1–5 可配；同一仓库也允许并行（各 worktree）；git 锁冲突重试 3 次；`queued` FIFO 可取消）；状态机（§4）；幂等派发（同仓库 + 同标题 + 5 min 内未终态 → 返回既有任务）；`stop`（→ `paused`）/ `resume`（新会话）/ `message`（记 `instruction` + 新会话，仅非 running）/ `merge` / `discard` / `archive`；启动时 `running → interrupted`、`queued` 挂起不自动起；超时（总 / 无输出）。
  - `WorkSandbox.swift`：**生成 Seatbelt（SBPL）profile 并经 `/usr/bin/sandbox-exec -f <profile>` 拉起 CLI**（写白名单：任务 worktree / 任务 TMPDIR / CLI 状态目录 / 主仓库 `.git` 任务必需子路径；读黑名单：`~/.mangoz` 其余、`~/.ssh`）、`SandboxProbe`（启动自检 `sandbox-exec` 是否可用）、子进程环境白名单（注入 `MANGOZ_WORKER=1`、`MANGOZ_TASK_ID`、`GIT_TERMINAL_PROMPT=0`、`TMPDIR=<任务 TMPDIR>`；不传任何 `MANGOZ_*` 密钥 / 钥匙串名 / 账本路径 / MangoZ 的模型 key）、防误推 hook 安装（已有用户 hook 不覆盖）、进程组终止（SIGTERM → 5 s → SIGKILL）、输出活动时间与 stderr 末行（内存）。
  - `WorkStore.swift`：写 `system(op:"work", key:"task"|"config")` 事件；读侧构造 `meta.work`；`WorkToolSpecs` 的 help / schema / preview 文案。
  - `WorkTools.swift` + 注册到 `ToolRegistry`（按需点亮，见 §7）：`work.cli.list`、`work.delegate`、`work.status`、`work.message`、`work.stop`、`work.resume`、`work.diff`、`work.merge`、`work.discard`（9 项）。
  - `ToolExecutor`：`work.*` 分派（`write` 档：写 worktree + 账本，免卡；`work.merge` / `work.discard` 记 `irreversible` 走两段确认；审批卡与回执沿用 `ApprovalCenter` / `rcpt_<approval>`）。
  - `WakeScheduler`：新增 `worker_event` 路（入队 / 去重（内存 + `meta.work.seen` 最近 200）/ `WakeGate` 三道门 / 规则决定 notify / 模板气泡 `assistant_message(kind:"work")`）；唤醒回合工具表为常驻 + 只读 `work.status` / `work.diff`。
  - `Projector`：折 `meta.work`（tasks / config / seen）；`Schema` 不动（`currentVersion = 4`）。
  - `AppPaths`：`worktreesRoot`（`~/.mangoz/worktrees`）；不新增会话 / transcript 目录。
  - `mangozctl`：`work` 子命令：`clis`（探测）、`list`、`run <repo> --cli pi --title "…" [--fake]`（立即返回 task_id）、`status <task_id>`、`diff <task_id>`、`stop <task_id>`、`resume <task_id>`、`merge <task_id>`、`discard <task_id>`；`--json` 可选。
- `MangoZCore/Tests/MangoZCoreTests/`：`WorktreeManagerTests`（临时 git 仓库里跑真实 `git`：建 / 删 worktree、diff、未跟踪新文件、合并、冲突回退、丢弃）、`TaskBoardTests`（并发 3、同仓库并行、FIFO、幂等、取消排队、停止进 paused、resume 新会话、重启后不自动起、超时）、`WorkToolsTests`（派活免卡、合并/丢弃出卡、唤醒回合无派活、完全访问语义、running 时 `work.message` 拒绝）、`FakeCLIAdapterTests`（脚本化成功 / 失败 / 卡住 / 无输出）、`WorkSandboxTests`（真实 `sandbox-exec` + `/bin/sh` 脚本：worktree 内写成功、越界写 `~` / 主仓库 main ref / `~/.mangoz` 账本被拒、读 `~/.mangoz` 账本与 `~/.ssh` 被拒；`sandbox-exec` 不可用时 fail closed）、`DiffSummaryTests`、`HandoffPromptTests`（交底模板含任务单 / diff stat / 指令 / 不重做）、`WorkStoreProjectorTests`（重放重建 `meta.work`）、`WorkWakeTests`（规则 notify / 去重 / 静默 / 模板文案）。测试一律用临时目录 + 临时 git 仓库 + 假 CLI，不碰真实 `~/.mangoz`、不调真模型、不联网。
- App：
  - `WorkbenchWindow.swift` + `WorkbenchView.swift`：独立 `NSWindow`（800×700，最小 720×560，`frameAutosaveName` 记忆）+ SwiftUI 视图，照 [WB]（顶栏：标题 + 新建任务；**中断恢复横幅**；左队列；右详情两页签；底栏操作 + 确认条；空状态；toast）。
  - `WorkbenchStore.swift`（ObservableObject）：订阅 `TaskBoard` / 投影，桥接 App 动作（新建、选任务、切页签、返工、继续、停止、合并、丢弃、归档、全部接上）。
  - `MView`：头部按钮排加「工作台」入口；**输入框上方固定状态条 `workBar`**（在消息滚动区之外，有非终态任务常驻）；对话流只渲染合并审批卡（卡内「看 diff」→ 打开工作台选中该任务）与唤醒气泡；`SView` 不动。
  - `AppModel`：`workTasks`、`workCLIs`、`workConfig`、`openWorkbench(taskID:)`、`workbenchWindow` 持有；`AppDelegate` 调试钩子 `MANGOZ_WORKBENCH=1`、`MANGOZ_WORK_FAKE_CLI=1`、`MANGOZ_OPEN_TASK=wt_xxxx`。
  - `SettingsLayerView`：**新增第 6 个设置页签「工作台」**（`SettingsTab` 加 `workbench`、`activeTabs` 同步、`LayerTabBar` 自动多一项，排在「模型」之后）：CLI 探测行（图标 + 版本 + 可用/不可用）、默认 CLI `CompactMenu`（只列可用项）、并发 `CompactMenu`（1–5，默认 3）、总超时 / 无输出超时（分钟）、「打开工作台」行；**无预算 / 花费项**（Q6 已拍板：独立页签，不放模型页底部）。
  - `project.pbxproj`：登记 App 新文件。
- 文档 / 门禁：P0 路线表补 P8 行、README 功能表加工作台一段、`CHANGELOG` 记入对应版本；`scripts/gate.sh` 不改；手测清单见 §11。

**不做**（明确划界）：

- **不做花费 / 预算 / 用量记账**：不估算金额、不显示花费、不做预算胶囊、不做超预算停 / 卡、不接 `UsageMeter` 的 worker 场景（各 CLI 上报口径不一、估算不等于账单）。
- **不显示模型名、不在工作台选模型**：CLI 用它自己配置的模型；MangoZ 不传 `--model`、不记录模型字段。
- **不做过程日志 / 活动流 / 工具调用数 / 测试结果**：不解析 CLI 输出格式、不读 CLI 的 session JSONL、不设「日志」页签；失败只显示退出码与 `error_code`（内存里可带 stderr 末行 ≤200 字，不落账本）。
- **不做原生 resume / session 指针**：每个任务每次启动都是全新会话；「继续 / 返工」= 同一 worktree 新会话 + 交底 prompt。不存 `session_id` / `session_path` / `resume_mode`。
- **不做 stdin 注入 / 运行中追加指导**：`work.message` 只对 `needs_review / paused / failed` 生效（新会话）；`running` 时先 `work.stop`。
- **不探测登录态**：探测只跑 `which` + `--version`；未登录导致的失败按退出码反馈。
- **不嵌 T3 Code / Orca / 任何 Node 栈**：不依赖其 server；只借 worktree / diff 审阅的交互范式。
- **不做内嵌终端 / 完整代码编辑器**：工作台只看概览与 diff；要手改请在自己 IDE 里打开 worktree（提供「在 Finder 显示」）。
- **不做远端执行**：v1 只在本机跑 CLI；不接 SSH / 远程 server / 云端 VM / 手机端（Q8 已拍板：暂时不需要支持，P8.5 以后另议）。
- **不做自动 push / 自动开 PR / 自动合并**：合并只到本地分支、`--no-ff`、人工确认；推送由用户自己来。
- **不做跨 CLI 自动交接 / 多 Agent 编排图**：v1 一个任务一个 CLI 跑到底。
- **不做跨仓库任务 / 多仓库联动**：一个任务单仓库（同一仓库允许多任务并行、各 worktree 各分支）。
- **不做云端任务队列 / 多机同步 / 团队共享**：任务表只在本机账本。
- **不做语音 / 移动端 / 通知中心推送**：完成提示走 M 气泡 + 工作台内 toast。
- **不做自动解冲突**：合并 dry-run 有冲突就停在 `needs_review`（或 `failed` 前的 `needs_review`），冲突文件列出来交还用户。
- **不承诺「万能沙箱」的其余部分**：写边界是硬的（Seatbelt，见 §6），但 v1 **不拦网络**（CLI 要访问模型 API）、不拦读系统 / 工具链 / CLI 自己的配置（只额外禁读 `~/.mangoz` 其余与 `~/.ssh`）、不做独立用户 / 虚拟机级隔离；网络出口策略、读白名单精细化留待以后。

## 3. 工程骨架（增量）

```
MangoZCore/Sources/MangoZCore/
  Workbench/                           新增
    WorkerManifest.swift               WorkerCLI / WorkerManifest / 内置 pi（codex·codebuddy 待 P8.4 实测）
    CLIAdapter.swift                   protocol CLIAdapter / ProcessCLIAdapter（进程组·超时·环境白名单·输出活动统计）
    FakeCLIAdapter.swift               脚本化假 CLI（单测 + mangozctl --fake）
    WorktreeManager.swift              worktree / 分支 / baseline / diff / dry-run / merge / 清理
    DiffSummary.swift                  DiffFile / DiffHunk / numstat 解析 / 文本摘要
    HandoffPrompt.swift                继续 / 返工的交底 prompt 拼接
    TaskBoard.swift                    actor：状态机、队列、并发（同仓库并行）、幂等、停止（paused）、resume（新会话）、重启横幅、崩溃恢复、超时
    WorkSandbox.swift                  Seatbelt profile 生成 + sandbox-exec 启动 + SandboxProbe + 环境构造 + 防 push hook + 进程组终止 + 输出活动 / stderr 末行（内存）
    WorkStore.swift                    system(op:"work") 写入 + meta.work 读模型
    WorkTools.swift                    ToolSpec + ToolExecutor 分派辅助 + preview/schema
  Ledger/LedgerEvent.swift             不改（仍 15 类 / 12 源）
  Store/Projector.swift                折 meta.work（tasks / config / seen）
  Store/Schema.swift                   不改（currentVersion = 4；Q1 已拍板）
  Tools/ToolRegistry.swift             点亮 work.*（按需），conventions / digest / assert() 同步
  Tools/ToolExecutor.swift             work.* 分派；合并 / 丢弃走 ApprovalCenter
  Runtime/WakeScheduler.swift          新增 worker_event 入队、去重、规则 notify、模板气泡
  Runtime/WakeGate.swift               沿用（不改语义）
  Store/AppPaths.swift                 worktreesRoot（不再有 transcript / 会话目录）
  CLI/mangozctl（现有文件）             work 子命令
MangoZCore/Tests/MangoZCoreTests/
  WorktreeManagerTests.swift / TaskBoardTests.swift / WorkToolsTests.swift / FakeCLIAdapterTests.swift /
  WorkSandboxTests.swift / DiffSummaryTests.swift / HandoffPromptTests.swift / WorkStoreProjectorTests.swift / WorkWakeTests.swift
mangoz/                                 App
  WorkbenchWindow.swift                独立 NSWindowController（800×700，记忆 frame）
  WorkbenchStore.swift                 ObservableObject 桥接
  WorkbenchView.swift                  顶栏 / 中断横幅 / 队列 / 详情（概览·diff）/ 底栏 / 确认条 / toast / 新建弹窗
  MView.swift                          头部「工作台」按钮；输入框上方固定状态条 workBar；合并 / 返工审批卡
  AppModel.swift                       workTasks / workCLIs / workConfig / openWorkbench(taskID:)
  AppDelegate.swift                    MANGOZ_WORKBENCH / MANGOZ_WORK_FAKE_CLI / MANGOZ_OPEN_TASK
  SettingsLayerView.swift              新增第 6 个设置页签「工作台」（SettingsTab.workbench）
mangoz.xcodeproj/project.pbxproj       登记 App 新文件
```

## 4. 数据与事件

**事件（不新增类型）**：全部走既有 `system` 行，`payload.op = "work"`，`key` 二选：

| key | payload 关键字段 | 折到 |
|---|---|---|
| `task` | `task_id`、`action`（created / started / finished / needs_review / failed / paused / interrupted / resumed / stopped / instructed / merged / discarded / archived）、`title`、`prompt`（**任务单正文，必填、创建时写一次**）、`instruction?`（返工 / 继续时用户新增的原文）、`cli`、`repo`、`branch`、`worktree`、`baseline`、`status`、`duration_s`、`files_changed`、`exit_code?`、`error_code?`（`cli_missing` / `cli_spawn_failed` / `sandbox_unavailable` / `cli_exited_nonzero` / `timeout` / `idle_timeout` / `worktree_failed` / `merge_conflict`）、`approval_id?`、`rcpt_id?`、`merge_commit?` | `meta.work.tasks[task_id]`（活跃任务全量；终态保留最近 50 条） |
| `config` | `default_cli`、`concurrency`、`timeout_min`、`idle_timeout_min` | `meta.work.config` |

- **只记状态与任务单**：账本只记状态迁移、里程碑与**用户这一侧写明的东西**（`prompt`、`instruction`）；**不记对话、不记 CLI 输出、不记 diff 内容、不记模型/花费、不写 transcript、不做上下文投影**。退出码只记整数；stderr 末行只在内存里给失败横幅用，不进账本。单任务账本事件预期 4–8 条。
- **task_id**：`wt_` + 4 位小写 hex；分支 `mangoz/<task_id>`；worktree `~/.mangoz/worktrees/<repo_slug>/<task_id>`（`repo_slug` = 仓库目录名 + 4 位路径哈希）。
- **异步调度与并行**：`work.delegate` 只做三件事——写 `created` 事件、建 worktree / 分支、入队后**立即返回**；真正起进程由 `TaskBoard` 在后台做（`queued`，有空位即 `started`）。并发默认 3（1–5 可配），超出 FIFO；同一仓库、不同仓库都可并行（各 worktree / 各分支），git 短暂锁冲突自动重试 3 次；停止 / 失败 / 合并其中一个不影响其他任务。
- **状态机**：`queued → running → needs_review`（CLI 退出码 0；有改动待看，无改动也进这里，概览显示「跑完，没有产出文件改动」）｜`failed`（非零退出 / 超时 / 启动失败）｜`paused`（用户停止，保留改动）｜`interrupted`（MangoZ 退出 / 崩溃时仍 running）；`needs_review → merged`（审批后 `--no-ff` 合入当前分支）｜`discarded`（审批后清 worktree + 删分支，两段确认）｜`running`（返工：新会话）；`paused / failed / interrupted → running`（`work.resume`：新会话）；`queued → discarded`（排队取消，尚无改动，一段确认）；`merged / discarded / failed / paused / interrupted → archived`（只从队列隐藏，worktree 保留）。
- **继续 / 返工的交底 prompt（`HandoffPrompt`）**：
  ```
  [接续任务] 你接手一个未完成的编码任务，在当前分支上接着干，不要重做已有改动。
  原任务单：<prompt>
  当前改动（git diff --stat）：<N files changed, +a −b 或「当前没有文件改动」>
  上次结果：<正常结束 / 被停止 / 失败退出码 k / 超时 / 上次被中断>
  新增要求：<instruction，或「无」>
  ```
  `paused / failed / interrupted` 用 `work.resume`；`needs_review` 用 `work.message`（带 diff 评论，记 `instructed`）。两种都**复用同一 worktree / 分支**，都不依赖 CLI 的会话文件；UI 明示「新会话 · 已附现状摘要」。
- **崩溃 / 退出恢复**：启动时扫 `meta.work.tasks`，凡 `running` 一律写 `action:"interrupted"`；`queued` 保持 `queued` 但**不自动起**；两者在工作台顶部汇总为横幅「N 个未完成任务：全部接上 / 逐个处理 / 全部丢弃」，用户点了才跑。
- **退出确认（Q9）**：`AppDelegate.applicationShouldTerminate` 先查 `TaskBoard.runningCount`：> 0 且本次未确认过 → 弹 `NSAlert`（`.warning`，message「还有 N 个任务正在运行」，informative「退出会立即中断这些任务，已改的文件和 worktree 会保留，下次打开可以接上。」，按钮「取消」为默认 /「立即中断并退出」为 destructive）→ 选「中断」才调 `TaskBoard.stopAllForQuit()`（进程组 SIGTERM → 5 s SIGKILL，全部写 `interrupted`）并接原有 `model.shutdown()` 流程 `reply(true)`；选「取消」直接 `reply(false)` / `.terminateCancel`，App 留在前台任务继续跑。`queued` 不算运行中（不弹），重启后照样不自动起。调试钩子不绕过该确认；`mangozctl` 无 UI 时不弹框（有 running 直接停并写 `interrupted`）。
- **停止的语义**：`work.stop` 停进程组，**不删 worktree、不删分支、不丢已改文件**，进 `paused`；`paused` 可看 diff、可继续、可丢弃，不允许直接合并半成品。
- **幂等**：`work.delegate` 同仓库 + 同标题 + 5 min 内存在未终态任务 → 直接返回既有 `task_id`；`work.merge` / `work.discard` 凭 `approval_id` 幂等；`TaskBoard` 启动先按账本重放状态。
- **schema 保持 v4 的代价**：`meta.work` 全部任务在一条 system 行里重写，任务数封顶 50 + 活跃任务；若以后要查历史趋势或跨设备同步，再升 v5（Q1）。

## 5. CLI 适配器协议

```swift
public enum WorkerCLI: String, Codable, Sendable {
    case pi                     // P8.1 实测启用；codex / codebuddy 待 P8.4 实机校准后加入
}

public struct WorkerManifest: Codable, Sendable {
    public let id: WorkerCLI
    public let displayName: String          // "Pi"
    public let executable: String           // "pi"
    public let versionArgs: [String]        // ["--version"]
    public let launchArgs: [String]         // 无头模板，含 "<prompt>" 占位，例如 ["--print", "<prompt>"]
    public let stateWritablePaths: [String] // 该 CLI 自己的状态目录（写白名单），如 ["~/.pi"]；会话文件 / 锁 / 缓存都写这里
}

public protocol CLIAdapter: Sendable {
    var manifest: WorkerManifest { get }
    func probe() async -> CLIProbeResult                 // .available(version) / .missing / .failed(String)
    func launch(prompt: String, workdir: URL, taskID: String) async throws -> WorkerRun  // 启动 + 等退出码
    func stop(taskID: String, force: Bool) async            // 进程组 SIGTERM / SIGKILL
}
```

- `WorkerRun`：`exitCode`（或 `error_code`: spawn 失败 / 超时 / 无输出）、`duration`、`outputActivity`（最后有输出的时间，供无输出超时）；**不产出工具步骤、消息、token、模型名、session id**。
- **Pi（1.7.0，本机实测启用）**：`pi --print "<prompt>"`（`-p`）非交互运行、写完最终回答后退出、退出码即结果；cwd = worktree，由工作目录决定项目配置与文件改动；`--version` 实测返回 `1.7.0`；实际启动为 `sandbox-exec -f <profile> /opt/homebrew/bin/pi --print "<prompt>"`；`stateWritablePaths = ["~/.pi"]`（pi 在 `~/.pi/agent/sessions/…` 写会话 jsonl、`trust.json.lock` 等，MangoZ 不读这些文件，只是允许它写自己的状态）；如需再收紧工具可用 `--tools` 白名单（P8.1 先用默认工具集，硬边界由沙箱 + 合并审批给）。
- **Codex（未本机安装，P8.4）**：计划用 `codex exec "<prompt>"`（`-C <worktree>`、`--sandbox workspace-write`）；接入前必须先实机跑通并写单测快照，否则 manifest 里不启用。
- **CodeBuddy（未本机安装，P8.4）**：计划用 `codebuddy -p "<prompt>"`（在 worktree 内；注意其 `-p` 调工具需 `--dangerously-skip-permissions`，风险较高，需评估 `--acp` 或其他方案后再接入）。
- **ACP（P8.4 之后）**：若引入 ACP，只作为启动与退出码之外的权限协商补充；v2.0 不依赖它。
- **探测**：`PATH` + 常见安装路径（`~/.local/bin`、`/opt/homebrew/bin`、`~/.cargo/bin`、`~/.npm-global/bin`、`~/.bun/bin`）→ `versionArgs`（2 s 超时）→ 缓存 60 s；**不探测登录态**。
- **假 CLI**：`FakeCLIAdapter` 能在指定 worktree 里按剧本 sleep / 改文件 / 非零退出 / 不出声；用于单测、`mangozctl work run --fake`、`MANGOZ_WORK_FAKE_CLI=1` 手测 UI。

## 6. Worktree 与安全边界

- **路径**：worktree `~/.mangoz/worktrees/<repo_slug>/<task_id>`；分支 `mangoz/<task_id>`；基线 = 派活时 `git rev-parse HEAD`（记录进事件）。
- **只读探测 / 写隔离**：MangoZ 对主仓库只跑只读 git（`rev-parse`、`worktree list`、`merge-tree`）；所有写（建 / 删 worktree、建 / 删分支、merge）都作用在 worktree 路径与 `mangoz/*` 分支上；**MangoZ 自身代码路径里没有任何 push 调用**。
- **硬限制工作目录（Seatbelt，P8.1 必做）**：每个任务启动 CLI 一律是 `sandbox-exec -f ~/.mangoz/workbench/sandbox/<task_id>.sb <cli> <launchArgs…>`，profile 按任务生成（路径先 `realpath` 解析 `/private/var`↔`/var` 之类 symlink），语义：
  ```scheme
  (version 1)
  (allow default)
  (deny file-write*)
  (allow file-write*
    (subpath "<worktree_real>")                       ; 任务 worktree（唯一代码改动区）
    (subpath "<task_tmp_real>")                       ; ~/.mangoz/workbench/tmp/<task_id>（TMPDIR）
    (subpath "<cli_state_real>")                      ; 该 CLI 自己的状态目录，来自 manifest.stateWritablePaths（如 ~/.pi）
    (subpath "<main_git>/worktrees/<task_id>")        ; 该 worktree 的 git 元数据
    (subpath "<main_git>/objects")                    ; commit 新对象
    (subpath "<main_git>/refs/heads/mangoz")          ; 只允许写 mangoz/* 分支引用
    (subpath "<main_git>/logs/refs/heads/mangoz")
    (literal "/dev/null") (literal "/dev/tty") (subpath "/dev/fd"))
  (deny file-read* (subpath "<home>/.mangoz") (subpath "<home>/.ssh"))
  (allow file-read* (subpath "<worktree_real>") (subpath "<task_tmp_real>"))
  ```
  效果：CLI 用绝对路径、`..`、`~/xxx` 或任何 git 操作**都写不出** worktree（含主仓库当前分支 ref、`.git/config`、`~/.zshrc`、别的项目目录），读不到 MangoZ 账本与 `~/.ssh`；网络**不拦**（要调模型 API）。`TMPDIR`/`TMP`/`TEMP` 指向任务 TMPDIR，`HOME` 保持真实（CLI 需要读 `~/.gitconfig`、Node 包、自身配置）。越界尝试被内核 EPERM 拒绝，CLI 通常会报错退出非零 → 任务 `failed`，MangoZ **不放宽**、不重试裸跑。
- **fail closed + 自检**：`SandboxProbe` 启动时跑 `sandbox-exec -p '(version 1)(allow default)' /usr/bin/true`；不可用（如 MangoZ 自身受 App Sandbox / 嵌套沙箱限制）→ `work.cli.list` 报 `sandbox: unavailable`，`work.delegate` 拒绝（`sandbox_unavailable`）、新建弹窗禁用并写明原因；绝不降级成裸跑。开发钩子 `MANGOZ_WORK_NO_SANDBOX=1` 仅本地调试、默认关，任务行与详情红标「未沙箱」。
- **防误推**：创建 worktree 时在 `git rev-parse --git-common-dir` 下安装 `mangoz-push-guard` pre-push hook（若已有用户 hook 不覆盖）；`MANGOZ_ALLOW_PUSH=0` + prompt 明令禁止 push + 合并前检查远端无新分支；是否装上记进任务创建事件（`push_guard: true/false`）。沙箱已把 `refs/heads/mangoz` 之外的引用和 `.git/config` 变成不可写，push / 改主分支在文件系统层就失败；hook 与「不 push」仍保留作第二层。
- **环境白名单**：`PATH`、`HOME`、`USER`、`LANG`、`TERM=dumb`、`TMPDIR`（改为任务专属 `~/.mangoz/workbench/tmp/<task_id>`）；注入 `MANGOZ_WORKER=1`、`MANGOZ_TASK_ID`、`MANGOZ_WORKTREE=…`、`GIT_TERMINAL_PROMPT=0`；**不传**任何 `MANGOZ_*` 密钥 / 钥匙串条目名 / 账本路径 / MangoZ 自己的模型 key（CLI 用它自己的配置与凭证）。
- **进程边界**：每条任务独立进程组；停止 = `kill(-pgid, SIGTERM)` → 5 s 后 `SIGKILL`；MangoZ 退出时有运行中任务先弹确认（Q9；确认后才停掉所有运行中任务并写 `interrupted`，取消则不退出）；子进程 stdout/stderr 只做字节计数 / 活动时间统计并丢弃（stderr 保留末行 ≤200 字于内存，供失败横幅；不写盘、不进账本、不进上下文）。
- **时间上限**：总超时 90 min、连续无输出 30 min；触顶停进程组，写 `failed`（`error_code: timeout` / `idle_timeout`），可 `work.resume` 新会话接着干。**无预算 / 花费看门**（见 §1 第 8 条与风险 R6）。
- **合并**：`git -C <主仓库> merge --no-ff mangoz/<task_id>`；合并前 `git merge-tree --write-tree` 干跑判冲突；冲突 → 不执行、列冲突文件、任务保持 `needs_review`；成功后写 `merged` 事件（记 `merge_commit`）。合并到「当前分支」，主仓库有未提交改动时提示先处理，不强制。
- **丢弃**：`ApprovalCenter` 两段确认（第一张卡批后不执行，第二张卡批后才 `worktree remove --force` + `branch -D`），删完写 `discarded`。
- **上下文边界**：`work.diff` 返回的 diff 文本不可信，进 M 上下文时用 `<untrusted source="worker:<task_id>">…</untrusted>` 包裹；唤醒回合不能调 `work.delegate` / `work.merge` / `work.discard` / 任何 external 写工具。

## 7. 工具与审批

工具目录从 33 项增到 42 项（新增 9 项按需工具；常驻不变，`userTurnSpecs` 相应 +9；`lint` 白名单同步）。全部 `ToolSpec` 带中文 help、schema、preview。

| 工具 | effect | 谁可调 | 审批 | 说明 |
|---|---|---|---|---|
| `work.cli.list` | read | 用户回合 / 唤醒回合 | 无 | 探测到的 CLI（名称、版本、可用性）与工作台配置（默认 CLI、并发、超时） |
| `work.delegate` | write | **仅用户回合** | 无 | 入参：`title`、`prompt`、`repo`（`WorkspaceRoots` 内的路径或别名）、`cli`；建 worktree + 分支 + 写沙箱 profile，入队后立即返回 `task_id` 与工作台入口；沙箱不可用返回 `sandbox_unavailable`（不建任务 / 不裸跑） |
| `work.status` | read | 两回合 | 无 | 单任务或全部任务：状态、耗时、改动文件数（git）、退出码 / error_code；无步骤、无花费 |
| `work.message` | write | 仅用户回合 | 无 | 仅对 `needs_review / paused / failed`：记 `instruction`，在同一 worktree 起新会话（交底 prompt + 评论）；对 `running` 返回 `args_invalid`（先 stop 或等结束） |
| `work.stop` | write | 仅用户回合 | 无 | 停进程组，任务进 `paused`；保留 worktree / 改动 / 分支 |
| `work.resume` | write | 仅用户回合 | 无 | 对 `paused / failed / interrupted`：同一 worktree 起新会话（交底 prompt），`paused → running` |
| `work.diff` | read | 两回合 | 无 | 返回 `DiffSummary`（文件、增删行数、hunk 文本；过长截断并提示用工作台看） |
| `work.merge` | irreversible | 仅用户回合 | 两段确认 | 干跑判冲突 → 第一张卡（预览：目标分支、`--no-ff`、文件数）→ 第二张确认 → 执行；冲突写 `merge_conflict` 不动主分支 |
| `work.discard` | irreversible | 仅用户回合 | 两段确认 | 删 worktree + 分支 |

- **完全访问模式**：沿用 `ToolExecutor` 现行 `let fullAccess = allowsFullAccess()`；`autoApproved = fullAccess && tool != "wake.schedule"` 扩展为同时排除 `work.merge`、`work.discard`（**Q4 已拍板**：完全访问下仍出升级审批卡）；派活 / 返工 / 停止 / 继续在两种模式下都免卡。
- **唤醒回合**：`WakeScheduler` 触发的 turn 用常驻工具集 + 只读 `work.status` / `work.diff`；不提供 `work.delegate` / `work.resume` / `work.message` / `work.stop` / `work.merge` / `work.discard`——要拍板的写一张 `assistant_message(kind:"work")` 气泡（内含审批卡按钮），用户点了才在用户回合执行。
- **回执**：合并 / 丢弃批后写 `tool_result(approval, receipt_id: rcpt_<approval>)`，与 P3 / P7 口径一致。
- **入参校验**：`work.delegate` 的 `repo` 必须在 `WorkspaceRoots` 内（或等于用户显式给的路径），否则 `args_invalid`；不在根外偷偷 `git init`。

## 8. 唤醒与上报

- **入队**：`TaskBoard` 在任务进入 `needs_review`（`files_changed > 0`）/ `failed` / `interrupted` 时调 `WakeScheduler.enqueueWorkerEvent(taskID:kind:)`；`running` / `paused` 不入队。同一个 `(task_id, kind)` 5 min 内去重（内存 + `meta.work.seen` 最近 200，重启不重放）。
- **规则优先、不调模型**：通过 `WakeGate` 三道门（静默时段、日主动预算、频率抑制）后直接写气泡，不调用模型判定或润色。
- **写气泡**：`assistant_message(kind:"work", task_id:, status:, files_changed:, add:, del:)`，文案模板（确定性）：
  - `needs_review`：「`wt_xxxx` 改完，3 个文件 +86 −12，等你确认要不要合。」（0 改动时说「跑完了，没有产出文件改动」）
  - `failed`：「`wt_xxxx` 失败（退出码 1 / 超时），已保留 worktree 与改动。」+ 操作按钮（看 diff / 继续 / 丢弃）
  - `interrupted`：「`wt_xxxx` 因退出被中断，可继续接上。」
  - 工作台总体状态不进对话流：由 M 面板输入框上方的固定状态条显示（见 §9.2）。不 notify 只在工作台队列里体现，不写对话。
- **静默时段**：沿用现有静默；醒来后补一条合并后的工作摘要（多任务合并成一条，不逐任务刷）。
- **合并审批卡**：在 M 气泡内或工作台确认条点「合并 →」后，`ApprovalCenter` 卡照常规出；批准后执行并回写气泡状态（已合并）。

## 9. UI

视觉原型：`docs/raw/mangoz-workbench-ui-v0.1.html`（`[WB]`，已按 v2.0 去掉预算 / 花费 / 模型 / 日志页签 / 活动流 / 测试）。以下为落地口径：

1. **工作台窗**（`WorkbenchWindow`，独立 `NSWindow`，默认 800×700，最小 720×560，`frameAutosaveName` 记忆）：
   - **顶栏**：左 = 窗口标识点 +「工作台」+ 副标 `Workbench` + 状态摘要（`N 个在跑 · M 个等你确认`）；右 = 主按钮「＋ 新建任务」（`primary`）。**无预算胶囊**。
   - **中断恢复横幅**（仅重启后存在未完成任务时显示，顶栏下方琥珀条）：「发现 N 个未完成任务（2 已中断 · 1 排队）— 重启后不会自动开跑」+「全部接上」「全部丢弃」「逐个处理」；点「全部接上」对 interrupted 走 `work.resume`、queued 恢复排队。
   - **左栏**：筛选芯片（全部 / 进行中 / 待确认 / 已结束）；任务项 = 标题 + CLI 徽标（`Pi` 绿；`Codex` 蓝 / `CodeBuddy` 紫仅占位，未接入不显示）+ 状态胶囊（运行中·绿脉冲 / 排队中·灰 / 待你确认·琥珀 / 已暂停·灰蓝 / 已中断·琥珀 / 失败·玫红 / 已合并·绿 / 已丢弃·灰）+ 分支 `mangoz/wt_xxxx` + 耗时；多个任务可同时显示「运行中」；选中项浅绿底 + 深绿左边条。
   - **右栏详情**：头 = 标题 + 状态胶囊 + meta 胶囊（任务 · 仓库 · 分支 · 耗时 · worktree 路径可点显示）。**只有两个页签**：
     - **概览**：提示横幅（冲突 / 超时 / 失败退出码 / 已暂停 / 已合并）→ 指标卡（用时 / 改动文件数 / diff 行数）→ 改动文件列表（路径 +A −D）→ **任务说明**（账本 `prompt` 原文 + 逐条返工 `instruction` 与时间）。**无花费、无模型、无日志、无活动流、无测试状态、无一句话摘要**。
     - **diff**：按文件分组、hunk 行号、增绿减红；行内评论按钮 → 返工输入框 → 「带着评论返工」；全部由 MangoZ 用 `git diff <baseline>` 现算（运行中也可看）；无改动显示空状态。
   - **底栏**：左侧状态提示；右侧操作随状态：`needs_review` → 输入框 +「返工」「丢弃」（danger）+「合并到 main…」（primary）；`running` → 仅「停止」；`queued` → 「取消排队」；`paused` / `failed` / `interrupted` → 输入框 +「丢弃」+「继续」（primary，走 `work.resume`）；`merged / discarded` → 「归档」+「看 diff」。`paused` 时合并按钮置灰并提示「先继续跑完再合并」。点合并先展开**确认条**（琥珀底）：「合并到 main？把 `wt_6c1e` 以 `--no-ff` 合并（不 push）。当前没冲突。」+「取消」+「批准合并」；有冲突时变玫红并禁用批准，列出冲突文件。
   - **新建任务弹窗**：任务标题 / 目标（多行 textarea）、仓库下拉（`CompactMenu`，来自 `WorkspaceRoots`）、CLI 单选（探测到的可用项，带版本）、提示「仅 worktree 内修改 · 不 push · 合并前再确认」；底部「取消 / 开始任务」。**无预算、无模型**。
   - **空状态**：没有任务时显示一句说明 + 「从 M 派一条活」示例 + 「新建任务」按钮。
   - **Toast**：操作结果（如「已合并到 main · 未 push」）右下角 2.4 s。
2. **M 面板**（`MView`）：
   - 头部按钮排加「工作台」按钮（与设置、叙事并排；有运行中 / 待确认任务时带数字小点）。
   - **固定状态条 `workBar`**（v2.2 改）：放在 M 面板内、**消息滚动区之外、输入框正上方**（`mStream` 与 `m-composer` 之间），不随对话滚动、不重复出现。只要有非终态任务（running / queued / needs_review / paused / failed / interrupted）就常驻显示，全部结束 / 归档后整条隐藏（不占位）。内容：状态点 +「工作台」+ 计数分段（`N 个在跑 · M 个待确认 · K 个失败 · P 个已暂停`，只列非零项，最多 4 段）+ 右侧「打开工作台 →」，整条可点（hover 加深）。状态点颜色按需要你注意的程度取最高优先级：待确认（琥珀，不脉冲）> 在跑（绿，脉冲）> 失败（玫红）> 已暂停 / 已中断（灰蓝）；文字随 tone 变色。计数来源同 §9.5：`TaskBoard` 内存状态。
   - 对话流**不放工作行**：需要你决定的事才进对话（合并审批卡「合并到 main？」带「看 diff」与「批准合并」，副标 = 文件数 +±，**无测试结果、无花费**；以及 `needs_review / failed / interrupted` 唤醒气泡）。这样滚多远都能看到任务状态，也不会每轮对话插一条、重复出现。
   - 头部「工作台」按钮保留（无任务时也能进），不带数字小点（计数由固定条承担）；两者点击都打开工作台。
3. **S 面板**不动；**设置层新增第 6 个页签「工作台」**（Q6 已拍板；`SettingsTab` 加 `workbench`，排在「模型」之后）：页内沿用现有紧凑卡片视觉，分三段——① 执行 CLI：探测行「可用（版本 1.7.0）/ 不可用」+ 沙箱行「沙箱：可用 / 不可用（原因）」+ 默认 CLI `CompactMenu`；② 并发与上限：并发 `CompactMenu`（1–5，默认 3）、总超时（分钟，默认 90）、无输出超时（分钟，默认 30）；③ 入口：「打开工作台」行；**无预算 / 花费项**。
   - **退出确认框**（Q9，`AppDelegate` 弹 `NSAlert`）：标题「还有 N 个任务正在运行」，正文说明退出会立即中断、worktree 与改动保留、下次可接上；按钮「取消」（默认）与「立即中断并退出」（destructive）。只在 `runningCount > 0` 时出现。
4. **调试钩子**：`MANGOZ_WORKBENCH=1` 启动即开工作台窗；`MANGOZ_WORK_FAKE_CLI=1` 让 `pi` 走假 CLI（脚本化成功 / 失败 / 无输出三剧本）；`MANGOZ_OPEN_TASK=wt_xxxx` 自动选中任务。

### 9.5 UI 数据来源与可行性确认（2026-12-24 核对）

规则：**拿不到或口径不定的，一律不做、UI 不出现**。下表每一行都是确定可拿到的：

| UI 位置 | 展示字段 | 来源 |
|---|---|---|
| 顶栏 | 状态摘要 `N 个在跑 · M 个等你确认` | `TaskBoard` 内存 + `meta.work` 状态 |
| 顶栏 | 中断恢复横幅（N 个未完成） | 启动重放 `meta.work.tasks` 的 `interrupted` / `queued` |
| 队列项 | 标题、task_id、仓库、分支、CLI 徽标、状态胶囊 | MangoZ 账本任务行 + `TaskBoard` 状态机 |
| 队列项 / 详情头 | 耗时 | MangoZ 单调时钟累计（`started_at→finished_at`，不含 `paused` 段） |
| 详情头 | worktree 路径 | 账本字段（MangoZ 自己创建） |
| 概览 | 任务说明 `prompt` / 返工 `instruction` | 账本任务行（用户输入） |
| 概览 / Diff | 文件数、`+增 −删`、改动文件列表、hunk / 行号 | MangoZ 自己 `git -C <worktree> diff <baseline> --numstat` / `-U3`；未跟踪新文件 `git add -N` 后计入 |
| 概览 / 失败横幅 | 退出码、`error_code`（超时 / 非零退出 / 启动失败） | 子进程 `terminationStatus` + `TaskBoard` 计时器 |
| Diff / 合并确认条 | 冲突文件列表、「当前没冲突」 | `git merge-tree --write-tree` |
| 合并后 | merge commit、toast | `git rev-parse HEAD` + 任务行 `merge_commit` |
| 新建弹窗 | 仓库列表 | App 现有 `WorkspaceRoots` |
| 新建弹窗 / 设置「工作台」页 | CLI 列表 + 版本 + 可用性 | `probe()`：`which` + `--version`（实测 `pi --version` = `1.7.0`） |
| 设置「工作台」页 / 新建弹窗 | 沙箱可用状态 | `SandboxProbe`：`sandbox-exec -p '(version 1)(allow default)' /usr/bin/true` 退出码 |
| 新建弹窗 | 基线 commit | `git -C <repo> rev-parse HEAD` |
| M 面板固定条 | 工作台状态条的分段计数与 tone | `TaskBoard` 内存状态（running / queued / needs_review / paused / failed / interrupted） |
| M 面板 | 合并卡文件数 / ±行 | `TaskBoard` + `git diff --stat` |
| 失败横幅（可选） | stderr 末行 ≤200 字 | 子进程 stderr 末行（仅内存，不落账本、不进上下文） |

**明确不做（拿不到 / 口径不定）**：花费与预算（估算不等于账单）、模型名与模型选择（CLI 各自配置）、过程日志页签 / session 文件 / 活动流 / 工具调用次数 / 测试通过数（不解析输出、不读 CLI 会话文件）、登录态探测、原生 resume / session 指针（统一新会话 + 交底 prompt）、一句话摘要（改用 git diff stat 模板）、stdin 注入。若将来要加回来，必须先用真实 CLI 实测并写进单测快照。

## 10. 里程碑

| 步 | 内容 | 验收（可手测） |
|---|---|---|
| **P8.1** 单 CLI（Pi）打通 + 硬沙箱 | `WorkerManifest` + `CLIAdapter` + `FakeCLIAdapter` + **`WorkSandbox`（Seatbelt profile + `sandbox-exec` + `SandboxProbe`）** + `WorktreeManager` + `HandoffPrompt` + 单任务无头运行（退出码 / 超时 / 停止 / 继续新会话）+ `WorkStore`（`system(op:"work")` / `meta.work`）+ `mangozctl work clis/run/status/diff/stop/resume`；`swift test` 全绿（临时 git 仓库 + 假 CLI） | **沙箱 smoke test 先过**：在 MangoZ App 内 `SandboxProbe` 可用；越界写 `~/x`、主仓库 main ref、`~/.mangoz` 账本全部被拒，worktree 内写成功，读账本 / `~/.ssh` 被拒；`sandbox-exec` 不可用时 `work run` 返回 `sandbox_unavailable` 不裸跑。`mangozctl work run <repo> --cli pi --title "…" --fake` 立即返回 `task_id`、建出 `~/.mangoz/worktrees/…` 与 `mangoz/wt_xxxx` 分支、改文件、`diff` 打出摘要、`stop` 杀进程组进 `paused`、`resume` 用交底 prompt 起新会话；真实 `pi --print` 任务在沙箱内能跑完并留下改动；`swift test` 覆盖建 / 删 / 合并 / 冲突 / 丢弃 / 交底模板 / 沙箱边界 |
| **P8.2** 异步队列 / 安全 / 唤醒 / 工具 | `TaskBoard` 并发 3 + 同仓库并行（各自 worktree）+ FIFO + 立即返回 + 暂停 / 继续（新会话）+ 重启横幅（不自动续跑）+ 幂等 + 超时（总 / 无输出）；环境剥离 + 防 push 约定 + 进程组；`WakeScheduler` `worker_event` 路（规则 notify + 模板气泡）；9 个 `work.*` 工具注册、审批卡（merge / discard 两段）、回执；完全访问语义；设置「工作台」页；退出确认框；设置「工作台」页显示沙箱状态 | M 里一次派 3 条活（两条同仓库不同分支 + 一条另一仓库）→ 各自独立 worktree 同时跑 → 停其中一个不影响其他 → 「继续」起新会话且 prompt 含原任务单 + 当前 diff stat；重启 MangoZ → 横幅提示 N 个未完成、不自动跑 → 点「全部接上」；派活免卡、完成出待确认气泡 + 合并审批卡、`git log` 见 `--no-ff` 未 push；唤醒回合里让 M「再派一个」被拒；running 时 `work.message` 被拒；完全访问下合并仍出卡；有任务在跑时 ⌘Q 弹确认框（取消不退出 / 确认才中断退出） |
| **P8.3** 工作台窗口 | `WorkbenchWindow` / `WorkbenchStore` / `WorkbenchView` 照 [WB]：队列、**两个页签（概览 / diff）**、diff 行内评论返工、确认条、新建弹窗、中断恢复横幅、暂停 / 继续按钮、空状态、toast、崩溃恢复（interrupted / queued → 接上 / 丢弃）、归档；设置「工作台」页；退出确认框 | 视觉对照 [WB]；新建多条 → 同时运行 → 停止 / 继续 → 待确认 → 看 diff → 写评论返工 → 合并 / 丢弃全流程可点；**界面上没有任何花费 / 预算 / 模型名 / 日志页签 / 活动流 / 测试结果**；M 面板状态条固定在输入框上方、滚动对话不消失、全部结束自动隐藏；退出重开横幅「全部接上 / 全部丢弃」；窗口尺寸记忆；⌘N 新建、Esc 关弹窗 |
| **P8.4** 更多 CLI 实测接入（+ ACP 可选） | 本机装 Codex / CodeBuddy 后实测无头启动方式、权限档、退出码语义，写进 manifest 与单测快照后再启用；`codebuddy --acp` / ACP 统一作为权限协商候选评估；「在 Finder 显示 worktree」 | 每个接入的 CLI 各跑通一条真实任务；未实测的 CLI 不出现在派活单选；`swift test` 快照覆盖 |

（手机端 / 远端 worktree / 跨 CLI 交接：P8.5+，不在本轮范围。）

## 11. 手测清单

1. 设置 → **「工作台」页签**（第 6 个，排在「模型」后）：未装任何 CLI 时显示「不可用」；本机 Pi 显示 `可用 · 1.7.0`；改默认 CLI / 并发 / 超时后重启仍在；页内无预算 / 花费项。
2. 从 M 说「把 README 里 P8 那段补上」→ 不弹审批卡 → **几秒内立即返回** `task_id`，M 面板输入框上方固定条出现「工作台 1 个在跑 · 打开工作台 →」（对话流里不插工作行；M 回合不等 CLI 跑完）→ 工作台出现排队 / 运行任务；往上滚对话固定条不动，全部结束 / 归档后固定条消失。
3. `mangozctl work list --json` 字段与左栏一致；`mangozctl work status wt_xxxx` 能看到任务单 `prompt` 原文与每条返工 `instruction`；`git -C <repo> status` 主工作区无改动；`git branch --list 'mangoz/*'` 出现分支。
4. 任务完成（退出码 0）→ 状态 `待你确认`；M 出气泡（文件数 +±，无测试/花费/模型文案）+ 合并审批卡；点「看 diff」→ 工作台选中该任务并停在 diff 页签。
5. 批准合并 → 确认条琥珀色「不 push」→ 批准 → `git log --merges -1` 见 `--no-ff` 合并提交；`git remote show origin` 未推送；M 气泡状态变「已合并」。
6. 造冲突：两个任务改同一行，先合第一个，再合第二个 → 第二个确认条玫红、批准禁用、冲突文件列出，主分支未被污染。
7. 丢弃：两段确认卡；第二张取消则 worktree 与分支仍在；确认后 `git worktree list` 无该条、`git branch` 无 `mangoz/wt_xxxx`。
8. 返工（`needs_review`）：diff 页签对某行写评论 → 「带着评论返工」→ 记 `instruction`、状态回 `running`、同一 worktree **新会话**，交底 prompt 含原任务单 + 当前 diff stat + 评论；完成后 diff 反映修改。
9. 停止 / 超时：`work.stop` → 进程组消失（`ps` 无子进程）、状态 `已暂停`、diff 可看、合并按钮置灰、`paused` 直接调 `work.merge` 被拒；无输出超时 / 总超时用假 CLI 剧本验证 → `failed`（`error_code: idle_timeout / timeout`）。
10. 退出确认 / 重启：任务运行中 ⌘Q → 弹确认框「还有 N 个任务正在运行」→ 点「取消」App 不退出、任务继续跑；再 ⌘Q 点「立即中断并退出」→ 进程组消失、任务 `interrupted`、App 退出；无运行中任务（仅 queued 或空）时 ⌘Q 不弹直接退出；重启后横幅「N 个未完成任务（不自动开跑）」；running 变 `interrupted`、排队仍 `queued` 且不自动起；点「全部接上」→ interrupted 走 `work.resume`、queued 恢复排队；不产生重复 worktree。
11. 唤醒：夜间 23:30 后任务完成 → 不弹气泡，醒来后合并一条摘要；白天完成 → 仅在 `needs_review`（有改动）/ `failed` / `interrupted` 时写气泡；`paused`（用户自己停的）不写；纯进度不写。
12. 唤醒回合防递归：在完成事件唤醒的 turn 里，工具表无 `work.delegate` / `work.resume` / `work.merge`；直接诱导 M「再派一个任务」应给出无法派活的回答（工具不存在）。
13. 完全访问：设置完全访问后派活仍免卡；`work.merge` / `work.discard` 仍出升级审批卡；`wake.schedule` 仍出卡。
14. 上下文隔离：`work.diff` 返回内容进上下文时带 `<untrusted source="worker:wt_xxxx">` 包裹；`work.status` 在唤醒回合可读；`work.delegate` 在唤醒回合直接不存在；账本里能 grep 到 `prompt` / `instruction`，但 grep 不到任何 diff 内容 / CLI 输出。
15. 并行多任务：一次新建 3 个任务（两条同仓库不同分支 + 一条另一仓库）→ 左栏三条同时显示运行中，`git worktree list` 出现 3 条独立 worktree，互不影响；停掉一条其余继续；并发设为 1 时其余显示排队中，前一条结束后自动起下一条。
16. 关闭 / 重开工作台窗口（含关 M 窗口）：运行中的任务继续跑（不因关窗而停）；选中任务与页签保持；窗口大小位置记忆；⌘N 弹新建；空任务时显示空状态。
17. 界面边界：工作台与 M 面板均无「花费 / 预算 / 模型名 / 日志页签 / 活动流 / 测试结果」；概览只有用时 / 改动文件 / diff 行数 / 改动文件列表 / 任务说明；新建弹窗无预算与模型；设置「工作台」页无预算项。
18. **沙箱边界（P8.1 先测）**：真 CLI / 假 CLI 剧本里试图 `echo x > ~/mangoz-sandbox-test.txt`、`git -C <主仓库> update-ref refs/heads/main <sha>`、`cat ~/.mangoz/<账本文件>`、`cat ~/.ssh/id_ed25519` → 全部失败（无新文件、main SHA 不变、无输出）；在 worktree 内建改文件、`git add/commit` 成功；`TMPDIR` 指向 `~/.mangoz/workbench/tmp/<task_id>` 且可写；关掉 `sandbox-exec`（或 `MANGOZ_WORK_NO_SANDBOX=1` 做对照）时 UI 红标「未沙箱」且 `SandboxProbe` 不可用 → `work.delegate` 被拒 `sandbox_unavailable`。
19. `./scripts/gate.sh` → `GATE GREEN`（新增单测全绿、warnings=0）。

## 12. 风险与对策

| 编号 | 风险 | 对策 |
|---|---|---|
| R1 | 各 CLI 无头参数随版本漂移 | manifest 版本探测 + 启动失败写 `error_code` + `FakeCLIAdapter` 锁核心状态机；P8.1 只启用实机验证过的 Pi；Codex / CodeBuddy 必须实机跑通并留单测快照才入表 |
| R2 | CLI 写到 worktree 外（绝对路径改动） | **Seatbelt 硬拦**：`sandbox-exec` profile 只放行任务 worktree / 任务 TMPDIR / CLI 状态目录 / 主仓库 `.git` 任务必需子路径，其余写入内核 EPERM；prompt 禁止与 diff 审阅仍保留；`WorkSandboxTests` 覆盖越界写拒绝 |
| R3 | 子进程能读到 `~/.mangoz` 或用户其他敏感目录 | 沙箱禁读 `~/.mangoz`（除 worktree / 任务 TMPDIR）与 `~/.ssh`；环境剥离 MangoZ 密钥与钥匙串名；读系统工具链 / CLI 自身配置 / 一般 `$HOME` 仍允许（CLI 以用户身份跑，这一点明确告知）；网络不拦（要调模型 API） |
| R4 | CLI 自己执行 `git push` / 改主仓库引用 | **沙箱写白名单只放行 `refs/heads/mangoz` 与 `.git/objects`、`worktrees/<task_id>`**，`refs/heads/main`、`.git/config`、`packed-refs` 等一律不可写 → push / 改主分支直接失败；外加 pre-push guard hook、`GIT_TERMINAL_PROMPT=0`、prompt 禁止、合并前查远端；MangoZ 代码无 push 调用 |
| R5 | 无头自动批准导致 CLI 做破坏性动作 | 只到「worktree 内」权限档，且由沙箱强制；worktree 内破坏可丢弃回滚；重要动作靠 diff 审阅与合并审批拦截；CodeBuddy 的 `--dangerously-skip-permissions` 接入前单独评估（P8.4） |
| R6 | 成本失控（无花费看门） | 不估算花费 → 用**硬上限**兜底：总超时 90 min + 无输出 30 min + 并发上限 1–5 + 重启不自动续跑；模型与额度由用户在 CLI 里配置；后续若要花费看门，先实测各 CLI 上报再单独立项 |
| R7 | 任务内容撑爆 M 上下文 | M 只拿 diff stat 模板与 `work.diff` 截断摘要；不读 CLI 输出 / 日志 / 会话文件 |
| R8 | 唤醒噪声 | 规则优先：只有 `needs_review`（有改动）/ `failed` / `interrupted` 才 notify；`paused` 不 notify；多任务合并摘要；静默顺延；`seen` 去重 |
| R9 | 并行任务互踩 / git 锁竞争 | 每个任务独立 worktree + 独立分支（同仓库也隔离）；并发上限可配 1–5；git 短锁冲突重试 3 次；合并串行化（同一时刻只跑一次 merge / dry-run）；冲突交人工 |
| R10 | `meta.work` 任务数增长使 system 行变大 | 终态只留最近 50 条 + 活跃任务；历史在账本可查；超阈值触发 Q1 升 schema 讨论 |
| R11 | 用户以为「继续」恢复了全部记忆，其实是新会话 | 任务行与按钮旁明示「新会话 · 已附现状摘要」；交底 prompt 固定含任务单 + diff stat + 上次结果 + 新指令；绝不把新会话说成续上；重做风险靠「不要重做已有改动」与 diff 可丢弃兜底 |
| R13 | `sandbox-exec` 自身不可用（系统收紧 / App 沙箱 / 嵌套沙箱 EPERM）或 profile 漏放行导致 CLI 写失败 | `SandboxProbe` 启动自检 → 不可用 fail closed（`sandbox_unavailable`，UI 写明原因，不裸跑）；profile 只开最小必需路径，P8.1 用真实 Pi 跑 smoke test 校准（`~/.pi`、TMPDIR、git 对象 / refs）；每次 CLI 升级 / macOS 升级后重跑 `WorkSandboxTests`。**注**：开发机 WorkBuddy 环境里嵌套 `sandbox-exec` 实测返回 `sandbox_apply: Operation not permitted`，所以必须由 MangoZ App 本体（非沙箱进程）跑真实 smoke test |
| R12 | 退出确认框被误点「立即中断并退出」，或在系统强制退出 / 断电时没弹框 | 「取消」设为默认按钮、红色 destructive 放第二行；被中断的任务 worktree 与改动都保留，重启后横幅可「全部接上」；强退 / 崩溃走启动扫描统一转 `interrupted`；`queued` 不弹框 |

## 13. 拍板记录（2026-12-24，用户确认）

| 编号 | 问题 | 结论 |
|---|---|---|
| Q1 | 事件与 schema | **沿用 schema v4**：`system(op:"work")` + `meta.work`（不新增事件类型、不升 v5）。以后真要跨设备 / 趋势查询再单独立项 |
| Q2 | 首个适配器 | **P8.1 只接 Pi**（本机实测 1.7.0）；Codex / CodeBuddy 等 P8.4 有实机并实测后再入 manifest |
| Q3 | 工作台视觉 | **待最后确认**：按 `docs/raw/mangoz-workbench-ui-v0.1.html` 落地（800×700、左队列 + 右详情两页签（概览 / diff）、底部确认条、M 面板只留输入框上方固定状态条 + 合并卡）。有无要改的版式（如 diff 左右分栏 / 队列按仓库分组）请说 |
| Q4 | 完全访问与合并 | **仍出卡**：完全访问下 `work.merge` / `work.discard` 不自动批准，合并与删除必须人工点 |
| Q5 | 合并目标 | **合并到仓库当前分支**（`--no-ff`，不 push）；主工作区有未提交改动时提示先处理，不强制 |
| Q6 | 设置入口 | **设置层新增第 6 个页签「工作台」**（`SettingsTab` 加 `workbench`，排在「模型」之后），不放模型页底部卡片 |
| Q7 | 队列默认值与花费 | **不做花费 / 预算 / 用量记账**；硬上限兜底：并发默认 3（1–5 可配，同仓库可并行各 worktree）、总超时 90 min、无输出超时 30 min |
| Q8 | 手机端 / 远程 | **暂时不需要支持**：只在本机桌面，P8.5 以后再议 |
| 追加 | CLI 工作目录硬限制 | **Seatbelt 强制**（2026-12-24 用户追加）：所有任务 CLI 经 `sandbox-exec` 启动，写只允许任务 worktree + 任务 TMPDIR + CLI 状态目录 + 主仓库 `.git` 任务必需子路径，`~/.mangoz` 其余与 `~/.ssh` 禁读；沙箱不可用 fail closed，不降级裸跑（`MANGOZ_WORK_NO_SANDBOX=1` 仅开发调试） |
| Q9 | 退出 App 时任务怎么办 | **退出前弹确认框**：有任务在跑时提示「还有 N 个任务正在运行——立即中断并退出？/ 取消」，选取消则不退出、任务继续跑；确认才停进程组、全部标 `interrupted` 并退出（不脱离父进程，无后台 helper） |

> 已同步到：§1（验收 4 / 7 / 8 / 11）、§2（设置页签 / 不做远程）、§3 骨架、§4（退出确认）、§6 进程边界、§7 完全访问、§9（设置页签 + 退出确认框）、§10 里程碑、§11 手测（1 / 10 / 13 / 17）、§12 风险。
