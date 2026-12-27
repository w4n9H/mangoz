# MangoZ 功能设计文档 · P8（工作台：用 MangoZ 自己的 runtime + 便宜模型把重活外包到 Git worktree）

> 状态：设计定稿 v3.0 · 2026-12-24 · Q1–Q9 已拍板；**v3.0 执行器改为 MangoZ 自家 worker runtime + 便宜模型**（外部 CLI 不再作为首期方案，仅留后端协议位）。
> 版本历史：
> v1.1–v1.3：先后取消 transcript 侧账与上下文投影、写实异步并行与暂停/继续、逐个字段核对 UI 数据来源。
> v2.0（2026-12-24）：拿不到或口径不定的信息全部默认不做、从 UI 取消（花费/预算、模型名、日志页签、活动流/工具调用数/测试结果、原生 resume/session 指针、登录态探测、stdin 注入）。
> v2.1（2026-12-24）：Q1–Q9 拍板（schema v4 + `meta.work`、完全访问下合并/丢弃仍出卡、合并到当前分支、设置新增第 6 个页签「工作台」、默认并发 3/总超时 90 min、无手机远程、退出前弹确认框）。
> v2.2（2026-12-24）：M 面板工作台状态改为输入框上方的固定条 `workBar`（不随对话滚动）。
> v2.3（2026-12-24）：CLI 硬限制工作目录（Seatbelt）：写只允许任务 worktree / 任务 TMPDIR / CLI 状态目录 / 主仓库 `.git` 任务必需子路径；`~/.mangoz` 其余与 `~/.ssh` 禁读；套不上沙箱 fail closed。
> **v3.0（2026-12-24）：执行器换成 MangoZ 自家 agent runtime + 便宜模型**——不再接 Pi / Codex / CodeBuddy 等外部 CLI（它们各自的壳我们已有，只是缺 coding worker 模式）；worker = 轻量工具循环（`glob / grep / read / write / edit / shell_run`）+ 便宜档模型（默认 DeepSeek-Flash，可选 M3.1-Flash / M4）+ 路径限制 + shell 子进程 Seatbelt 沙箱 + 步数/时长/token 硬上限；模型名与模型选择重新回到 UI（这次是我们自己传给 API 的，确定可得）。外部 CLI 仅保留 `WorkerBackend` 协议位，P8.4 之后视需要再评估。**工具表收敛为 7 个 `work_*`**：`work_models` 并入 `work_status`（无参时附带可用模型 / 配置 / 沙箱状态），`work_resume` + `work_message` 合为 `work_continue`。P8 开工前先做一轮**既有工具目录瘦身（33 → 24）**，P8 的基数是 24。
> **v3.1（2026-12-24）：设置入口改口径**——取消第 6 个「工作台」设置页签；worker 模型并入现有「模型与思考」（`ModelRoutes` 新增 `worker` 场景，设置页自动多一行「工作台」模型 + 思考档，走 `meta.models`）；`meta.work.config` 只留并发 / 总超时 / 最大步数（沿用默认值 3 / 90 / 60，暂不暴露设置 UI）；沙箱状态放工作台窗口 / 新建弹窗。**角色（研发 / 文档 / 数据等）暂不做**：任务事件与 `meta.work.tasks` 预留可选 `role?`（缺省 `general`），`WorkPrompt.systemPrompt(role:)` 留分支口，真需要时 P8.4+ 只加 2–3 个内置预设（提示词 + 工具子集），不做用户自定义角色管理器。
> 前置：`docs/P0-functional-design.md`（§4 路线、D5 / D9 工程纪律、提交规范）、`docs/P1-functional-design.md`（15 类事件信封、只追加账本、`AppPaths`）、`docs/P2-functional-design.md`（`Projector` 投影 + `meta`）、`docs/P3-functional-design.md`（工具目录（P8 前瘦身到 24 项）/ 四档 effect `read·write·external·irreversible` / `ToolExecutor` / `ApprovalCenter` 卡 + 回执）、`docs/P4-functional-design.md`（七路唤醒 / `WakeGate` / `WakeScheduler`）、`docs/P6-functional-design.md`（`DriftProbeRunner`、面板内确认层 `ZConfirmOverlay`）、`docs/P7-functional-design.md`（连接器 2.0 / 设置层 / `CompactMenu`、自绘开关）。
> 原始依据：`docs/raw/mangoz-workbench-ui-v0.1.html`（`[WB]`：工作台窗 800×700、M 面板固定状态条与合并审批卡、新建任务弹窗、两条发起流程、退出确认框示意；原型已按 v2.x 删掉预算/花费/日志/活动流/测试，v3.0 起 CLI 徽标与 CLI 单选换成模型徽标 / 模型单选）。
> 设计取舍参考（不引入依赖）：T3 Code（`pingdotgg/t3code`，MIT）、Orca（Stably AI，MIT）、MiniMax Code advisor（干活用便宜模型、关键节点让强模型把关）——「借协议与交互，不嵌应用」；Git worktree 隔离是品类共识。

## 1. 目标与验收

MangoZ 的定位是「充分了解你、替你拿主意的助理」，对话主脑跑贵模型（M4 级）；干活的成本敏感，所以**重活交给 MangoZ 自己的 worker runtime + 便宜档模型**在独立 git worktree 里改代码。P8 把「主脑派活，worker 干活」做成一个可审计、可审批、可回滚的工作台：M 负责理解目标、拆活、要你拍板与验收；worker 在 worktree 里改文件、跑命令；你在一个类似 ADE 的窗口里看队列、看 diff、写评论返工、批准合并。

必须同时成立：

1. **自家 worker 执行器（不依赖外部 CLI）**：`WorkerBackend` 协议 + `NativeWorkerBackend`（默认）。worker = 轻量 agent 循环：系统提示词 + 任务单（或交底 prompt）→ 选定的模型 → 工具调用子集（`glob / grep / read / write / edit / shell_run`）→ 回灌工具结果 → 直到模型给出最终答复或触顶。模型复用现有 `ModelRoutes` 已配置的 key，默认 **DeepSeek-Flash**（便宜、可关思考），可在设置里换 M3.1-Flash / M4；无可用模型 / 无 key 报 `model_unavailable`。**P8.1 不接 Pi / Codex / CodeBuddy**（`WorkerBackend` 留协议位，P8.4 之后视需要再评估）。
2. **一任务一 worktree 一分支，主工作区零改动**：`git worktree add ~/.mangoz/worktrees/<repo>/<task_id> -b mangoz/<task_id> <baseline>`；`task_id` 形如 `wt_7f3a`；基线 commit 记进事件；主工作区脏不脏都不碰。**同一仓库允许多个任务并行**（各自 worktree / 分支），合并时按顺序 dry-run、冲突转人工。合并 / 丢弃前 worktree 与分支都保留，可随时重看 diff。**worker 硬限制在工作目录里**：文件工具只认 worktree 根（越界直接报错）；`shell` 子进程套 `sandbox-exec`（写只允许该 worktree + 任务 TMPDIR + 主仓库 `.git` 中任务必需的子路径，`~/.mangoz` 其余与 `~/.ssh` 禁读）；沙箱不可用则任务起不来（fail closed），不降级裸跑。
3. **全异步、多任务并行**：`work_delegate` 立即返回 `task_id`（M 回合不阻塞等 worker 跑完，工具结果只说派给谁、在哪个分支）；`TaskBoard` actor 后台调度，默认并发 3（1–5 可配），不同仓库 / 同一仓库不同分支都能同时跑；超出并发 FIFO 排队，排队可取消。每个任务独立 Swift `Task`、独立 worktree，互不影响；同仓库并发 git 操作短暂锁冲突自动重试（最多 3 次）。关工作台窗 / 关 M 窗**不停止任务**；只有「停止」或确认退出 MangoZ 才取消任务。
4. **随时停、随时接上（每次启动都是全新会话）**：
   - `work_stop` 取消 worker（Swift Task cancel + 杀掉当前 shell 进程组），任务进 `paused`，worktree、已改文件、分支全部保留；`paused` 可看 diff、可丢弃，不允许直接合并半成品。
   - **每个任务每启动一次 worker 都是一次全新会话（全新上下文）**；不持久化模型的对话历史 / thinking / 工具结果，不依赖任何 resume 能力。
   - 「继续 / 返工」（`work_continue`）= 在**同一 worktree / 分支**上再起一次 worker 新会话，prompt 用固定交底模板：`原任务单 + 当前 git diff --stat + 你新增的指令`，并写明「在当前分支上接着干，不要重做已有改动」。UI 明示「新会话 · 已附现状摘要」，不假装续上了记忆。`paused` / `failed` / `interrupted` 都走这条路（继续）；`needs_review` 的返工也是同一机制（附 diff 行内评论）。
   - 退出 MangoZ 时若有 running 任务：**先弹确认框「还有 N 个任务在运行——立即中断并退出？/ 取消」**（Q9），不直接退出；选「立即中断并退出」才取消任务、全部标 `interrupted` 并继续原有退出流程，选「取消」则留在 App 任务继续跑。无运行中任务或只有 queued 时直接退出（queued 不弹确认、重启后不自动起）。重启**不自动续跑**，工作台顶部横幅「N 个未完成任务：全部接上 / 逐个处理 / 全部丢弃」防意外触发；`queued` 重启后停在队列也不自动起，随横幅一键恢复。
5. **只展示确定拿得到的信息**：工作台里所有数字 / 文本只有四类来源：① MangoZ 自己（账本状态、耗时、任务单 `prompt`、指令 `instruction`、队列、**任务所用模型名**）；② 本地 git（diff、文件数、±行、冲突、基线、merge commit）；③ worker 结果（正常结束 / 被停止 / 失败原因 `error_code`，含模型错误、超限、超时）；④ 探测（沙箱是否可用；可选模型来自已配置的 `ModelRoutes`）。**不做花费 / 预算 / 金额估算、不设日志页签、不展示过程活动流 / 工具调用次数 / 测试结果、不展示内部思考与模型对话**（worker 内部上下文留在 loop 里，跑完丢弃）。模型名与模型选择可以做（这次是我们传给 API 的，确定可得）。
6. **工作台窗口（[WB]）**：独立窗口 800×700（可缩放，记忆尺寸），左 250 pt 任务队列（状态筛选 + 模型徽标 + 状态胶囊 + 标题 + 分支 + 耗时），右详情（头：标题 / 状态 / meta 胶囊（任务 · 仓库 · 分支 · 耗时 · 模型 · worktree 路径）；**只有两个页签：概览 / diff**；底部操作条随状态变 + 合并确认条）。概览 = 提示横幅 + 指标卡（用时 / 改动文件数 / diff 行数）+ 改动文件列表 + 任务说明（账本里 `prompt` 原文 + 逐条 `instruction`）；diff 由 MangoZ 直接 `git diff <baseline>` 现算（运行中也能看），按文件 + hunk 展示，行内评论后一键「带着评论返工」；合并前展开确认条（`--no-ff`、不 push、无冲突才可点）。视觉与 [WB] 一致：同一套颜色变量、同一 `CompactMenu` 下拉口径。
7. **审批不绕过、完全访问不越界**：
   - `work_delegate`（派活）：用户回合内由 M 发起——**不出审批卡**（写账本 + 建 worktree，不碰主分支、不对外）。
   - `work_merge` / `work_discard`：出 `ApprovalCenter` 审批卡（合并确认条 + 确认卡；丢弃为 `irreversible` 两段确认，先删分支再清 worktree）；`work_merge` **永不自动 push**、只合并到当前分支、冲突则不执行。
   - 唤醒回合（`worker_event` 触发的 turn）工具表里**没有** `work_delegate` / `work_continue` / `work_stop` / `work_merge` / `work_discard`，只能读状态与汇报（只读 `work_status` / `work_diff`）——防递归派活。
   - 完全访问模式沿用 `ToolExecutor` 现行 `fullAccess` 语义（`wake_schedule` 除外）；**`work_merge` / `work_discard` 也排除**（Q4：完全访问下仍出升级审批卡，合并与删除必须人工点）。worker 内部**不走审批卡**：它在 worktree + 沙箱里，越界直接被路径规则 / Seatbelt 拒绝，不打断用户。
8. **时间和上限**：每任务默认总超时 90 min、最大步数 60（都可配）、单任务 token 上限 400k（prompt + completion，安全阀，不可在 UI 改）、单条 shell 命令 300 s 超时；触顶停 worker → `failed`（`error_code: timeout | step_limit | token_limit`，可继续）。**不做花费看门与金额显示**——成本靠便宜档默认模型 + 步数 / token / 时长硬上限 + 并发上限兜底。
9. **唤醒不刷屏**：任务进入 `needs_review`（文件数 > 0） / `failed` / `interrupted` 时只把一条 `worker_event` 入队 `WakeScheduler` 新增的路；**规则优先、不调模型判定**；通过 `WakeGate` 三道门后写一条 `assistant_message(kind:"work")` 气泡，文案由模板 + git 统计生成（例：「`wt_6c1e` 改完，3 个文件 +86 −12，等你确认要不要合。」）；工作台整体状态由 M 面板**固定在输入框上方**的状态条体现（常驻、不随对话滚走、不写进对话流，见 §9.2）；纯进度不写对话，静默时段顺延。
10. **可审计可恢复**：任务状态机全部走 `system(op:"work", key:"task")` 落账本，`Projector` 只折状态字段（任务表 + 全局配置）；**不存模型对话、工具结果、diff 内容、上下文**；**任务单 `prompt` 与每次返工 `instruction` 必须落账本**（审计「让它干了什么」用）；崩溃重启后 `running → interrupted`，`work_continue` 在新会话上接着干；worktree 与分支不自动删。
11. **兼容**：不新增事件类型（仍 15 类）、`EventSource` 仍 12 值、不升 schema（仍 `currentVersion = 4`），任务状态走 `system(op:"work")` + `meta.work`（Q1 已拍板）；旧库缺 `meta.work` = 无任务 + 默认配置；删库重建逐表一致。不新增通知 / 声音 / 角标 / CU / MCP。若以后 `meta.work` 扛不住（任务 > 50 条历史查询、跨设备等），再单独立项升 v5。

## 2. 范围

**做**：

- `MangoZCore`：新增 `Workbench/`
  - `WorkerBackend.swift`：`public protocol WorkerBackend: Sendable`（`kind`、`availableModels()`、`run(spec:onEvent:) async -> WorkerOutcome`、`cancel(taskID:)`）；`NativeWorkerBackend`（默认，拿 `ModelClient` + 模型路由）；`FakeWorkerBackend`（剧本化：直接写文件 / 跑命令 / 失败 / 卡住 / 不产出，供单测与 `mangozctl --fake` / `MANGOZ_WORK_FAKE=1` 手测）。**不写** `WorkerManifest`（无外部 CLI 清单）、不探测外部可执行文件与登录态。
  - `WorkerLoop.swift`：worker 的 agent 循环（`maxSteps`、总超时、token 上限、取消检查、`shell` 进程组跟踪、每步失败重试 1 次）；系统提示词 + 任务 / 交底 prompt 组装；工具调用解析与回灌；跑完只产出 `WorkerOutcome`（`.finished(note?)` / `.cancelled` / `.failed(code:reason:)`）与少量计数（步数、token，供上限判定与日志，不落账本）。
  - `WorkerTools.swift`：worker 工具子集（`glob` / `grep` / `read` / `write` / `edit` / `shell_run`）的独立实现：全部以 **worktree 根**为边界（复用 `PathGate` 口径；`..`、绝对路径逃逸、软链逃逸都拒；越界返回工具错误给模型，不杀任务）；`write` / `edit` 只写 worktree；`shell` 用 `WorkSandbox` 套 Seatbelt 后用 posix_spawn 起独立进程组，cwd = worktree，超时 300 s、可被 cancel 杀掉整组；输出截断后作为工具结果回灌（不进账本、不进 M 上下文）。
  - `WorkPrompt.swift`：worker 系统提示词（`systemPrompt(role:)`，当前仅 `general` 一个分支，角色预设留 P8.4+）+ 交底 prompt 模板（同 §4）。
  - `WorkSandbox.swift`：Seatbelt（SBPL）profile 生成（任务 worktree / 任务 TMPDIR / 主仓库 `.git` 中 `worktrees/<task_id>`、`objects`、`refs/heads/mangoz`、`logs/refs/heads/mangoz` 可写；`~/.mangoz` 其余与 `~/.ssh` 禁读）、`SandboxProbe`（启动自检 `sandbox-exec`）、shell 子进程环境白名单（注入 `MANGOZ_WORKER=1`、`MANGOZ_TASK_ID`、`GIT_TERMINAL_PROMPT=0`、`MANGOZ_ALLOW_PUSH=0`，`TMPDIR` = 任务专属；**不传任何 MangoZ 密钥 / 模型 key / 账本路径**）、进程组终止（SIGTERM → 5 s → SIGKILL）。
  - `WorktreeManager.swift`：`add` / `remove` / `branchName` / `currentBranch` / `baselineSHA` / `gitCommonDir` / `changedFiles` / `mergeDryRun`（`git merge-tree --write-tree`）/ `merge`（`--no-ff`，冲突不动主分支）/ `discard` / `diffSummary`（`--numstat` + `-U3`，未跟踪新文件先 `git add -N`）。
  - `DiffSummary.swift`：解析 `--numstat` + `-U3` 为 `[DiffFile]` + `[DiffHunk]` 纯模型，供工具返回与 App 展示复用。
  - `HandoffPrompt.swift`：继续 / 返工的交底 prompt 拼接纯函数（模板见 §4）。
  - `TaskBoard.swift`：`actor` 队列与并发（默认并发 3、1–5 可配；同一仓库也允许并行（各 worktree）；git 锁冲突重试 3 次；`queued` FIFO 可取消）；状态机（§4）；幂等派发（同仓库 + 同标题 + 5 min 内未终态 → 返回既有任务）；`stop`（→ `paused`）/ `resume`（新会话）/ `message`（记 `instruction` + 新会话，仅非 running）/ `merge` / `discard` / `archive`；启动时 `running → interrupted`、`queued` 挂起不自动起；超限（总超时 / 步数 / token）。
  - `WorkStore.swift`：写 `system(op:"work", key:"task"|"config"|"seen")` 事件；读侧构造 `meta.work`；`WorkMetaFold`（折任务表 / 配置 / seen，终态保留最近 50 条，seen 最近 200）；`WorkToolSpecs` 的 help / schema / preview 文案。
  - `WorkTools.swift` + 注册到 `ToolRegistry`（按需点亮，见 §7）：`work_delegate`、`work_status`、`work_continue`、`work_stop`、`work_diff`、`work_merge`、`work_discard`（7 项）。
  - `ToolExecutor`：`work_*` 分派（`write` 档：写 worktree + 账本，免卡；`work_merge` / `work_discard` 记 `irreversible` 走两段确认；审批卡与回执沿用 `ApprovalCenter` / `rcpt_<approval>`）。
  - `WakeScheduler`：新增 `worker_event` 路（入队 / 去重（内存 + `meta.work.seen` 最近 200）/ `WakeGate` 三道门 / 规则决定 notify / 模板气泡 `assistant_message(kind:"work")`）；唤醒回合工具表 = 常驻 + 只读 `work_status` / `work_diff`（新增 `ToolRegistry.wakeSpecs(webEnabled:)` 与 `lint` 白名单，`work_*` 其余按需工具不在唤醒回合）。
  - `Projector`：折 `meta.work`（tasks / config / seen），`workState()` 读模型；`Schema` 不动（`currentVersion = 4`）。
  - `AppPaths`：`worktreesRoot`（`~/.mangoz/worktrees`）、`workbenchDirectory`（`tmp/<task_id>`、`sandbox/`、`run/`）；不新增会话 / transcript 目录。
  - `mangozctl`：`work` 子命令：`models`（可用模型 + 配置 + 沙箱状态）、`list`、`run <repo> --title "…" [--model deepseek-flash] [--prompt "…"] [--fake]`、`status <task_id>`、`diff <task_id>`、`stop <task_id>`、`resume <task_id>`、`merge <task_id>`、`discard <task_id>`；`--json` 可选。
- `MangoZCore/Tests/MangoZCoreTests/`：`WorktreeManagerTests`（临时 git 仓库里跑真实 `git`：建 / 删 worktree、diff、未跟踪新文件、合并、冲突回退、丢弃）、`WorkSandboxTests`（profile 文本断言 + 真实 `sandbox-exec` 边界：worktree 内写成功、越界写 / 改 main ref 被拒、读账本被拒；沙箱不可用时 skip 真实部分并断言 fail closed）、`WorkerToolsTests`（读写越界被拒、shell 沙箱、输出截断）、`WorkerLoopTests`（假模型客户端按剧本发工具调用：多步完成 / 达步数上限 / 超时 / 取消 / token 上限 / 模型报错重试）、`TaskBoardTests`（并发 3、同仓库并行、FIFO、幂等、取消排队、停止进 paused、resume 新会话、重启后不自动起）、`WorkToolsTests`（派活免卡、合并/丢弃出卡、唤醒回合只给只读 work 工具、完全访问语义、running 时 `work_continue` 拒绝、`work_status` 无参带模型 / 配置 / 沙箱）、`FakeWorkerBackendTests`、`DiffSummaryTests`、`HandoffPromptTests`（交底模板含任务单 / diff stat / 指令 / 不重做）、`WorkStoreProjectorTests`（重放重建 `meta.work`）、`WorkWakeTests`（规则 notify / 去重 / 静默 / 模板文案）。测试一律用临时目录 + 临时 git 仓库 + 假模型 / 假 worker，不碰真实 `~/.mangoz`、不调真模型、不联网。
- App：
  - `WorkbenchWindow.swift` + `WorkbenchView.swift`：独立 `NSWindow`（800×700，最小 720×560，`frameAutosaveName` 记忆）+ SwiftUI 视图，照 [WB]（顶栏：标题 + 新建任务；**中断恢复横幅**；左队列；右详情两页签；底栏操作 + 确认条；空状态；toast）。
  - `WorkbenchStore.swift`（ObservableObject）：订阅 `TaskBoard` / 投影，桥接 App 动作（新建、选任务、切页签、返工、继续、停止、合并、丢弃、归档、全部接上）。
  - `MView`：头部按钮排加「工作台」入口；**输入框上方固定状态条 `workBar`**（在消息滚动区之外，有非终态任务常驻）；对话流只渲染合并审批卡（卡内「看 diff」→ 打开工作台选中该任务）与唤醒气泡；`SView` 不动。
  - `AppModel`：`workTasks`、`workModels`、`workConfig`、`openWorkbench(taskID:)`、`workbenchWindow` 持有；`AppDelegate` 调试钩子 `MANGOZ_WORKBENCH=1`、`MANGOZ_WORK_FAKE=1`、`MANGOZ_OPEN_TASK=wt_xxxx`；退出确认（Q9）。
  - `SettingsLayerView`：**不做第 6 个设置页签**（v3.1 改口径）；`ModelRoutes.Scene` 加 `worker`（显示名「工作台」，默认 DeepSeek-Flash / 低）后，现有「模型与思考」逐场景行自动多一行「工作台」（模型 + 思考档，走 `meta.models` 同一套校验与即时保存）；`meta.work.config` 的并发 / 总超时 / 最大步数沿用默认值，暂不做设置 UI；沙箱状态与「打开工作台」入口放工作台窗口 / 新建弹窗；**无预算 / 花费项**。
  - `project.pbxproj`：登记 App 新文件。
- 文档 / 门禁：P0 路线表补 P8 行、README 功能表加工作台一段、`CHANGELOG` 记入对应版本；`scripts/gate.sh` 不改；手测清单见 §11。

**不做**（明确划界）：

- **不做花费 / 预算 / 金额记账**：不估算金额、不显示花费、不做预算胶囊、不做超预算停卡（Q7 拍板）；成本靠便宜档默认模型 + token / 步数 / 时长 / 并发硬上限。
- **不做外部 CLI 接入（P8.1–P8.3）**：不写 `WorkerManifest`、不探测 `pi` / `codex` / `codebuddy`、不管登录态与 CLI 状态目录；`WorkerBackend` 协议留位，P8.4 之后若自家 worker 实测不够用再接（届时再定 manifest 与沙箱路径）。
- **不做过程日志 / 活动流 / 工具调用次数 / 测试结果**：不建「日志」页签、不展示 worker 内部思考 / 对话 / 工具结果；失败只显示 `error_code` 与简短原因；跑完内部上下文丢弃。
- **不做原生 resume / 会话持久化**：每个任务每次启动都是全新会话；「继续 / 返工」= 同一 worktree 新会话 + 交底 prompt。不存 `session_id` / 对话历史 / `thinking`。
- **不做运行中追加指导**：`work_continue` 只对 `needs_review / paused / failed / interrupted` 生效（新会话）；`running` 时先 `work_stop`。
- **不做 stdin 注入 / 交互式提问**：worker 系统提示明确「不向用户提问，自己决定并在总结里说明」；`work_delegate` 非交互。
- **不嵌 T3 Code / Orca / 任何 Node 栈**：不依赖其 server；只借 worktree / diff 审阅的交互范式。
- **不做内嵌终端 / 完整代码编辑器**：工作台只看概览与 diff；要手改请在自己 IDE 里打开 worktree（提供「在 Finder 显示」）。
- **不做远端执行**：只在本机跑 worker；不接 SSH / 远程 server / 云端 VM / 手机端（Q8：暂时不需要，P8.5 以后另议）。
- **不做自动 push / 自动开 PR / 自动合并**：合并只到本地分支、`--no-ff`、人工确认；推送由用户自己来。
- **不做跨仓库任务 / 多仓库联动**：一个任务单仓库（同一仓库允许多任务并行、各 worktree 各分支）。
- **不做云端任务队列 / 多机同步 / 团队共享**：任务表只在本机账本。
- **不做语音 / 移动端 / 通知中心推送**：完成提示走 M 气泡 + 工作台内 toast。
- **不做自动解冲突**：合并 dry-run 有冲突就停在 `needs_review`，冲突文件列出来交还用户。
- **不做多 Agent 编排图 / 让 worker 自己再派活**：worker 工具表里**没有** `work_*`、没有 web、没有 `trash`；一个任务一个 worker 跑到底。
- **不承诺「万能沙箱」的其余部分**：写边界是硬的（Seatbelt + 路径规则），但 worker 的 shell **不拦网络**（若要装依赖 / 跑测试）、shell 可读系统 / 工具链 / 一般 `$HOME`（只额外禁读 `~/.mangoz` 其余与 `~/.ssh`）；网络出口策略、读白名单精细化留待以后。

## 3. 工程骨架（增量）

```
MangoZCore/Sources/MangoZCore/
  Workbench/                           新增
    WorkerBackend.swift                WorkerBackend 协议 / NativeWorkerBackend / FakeWorkerBackend / WorkerOutcome
    WorkerLoop.swift                   worker agent 循环：步数 / 超时 / token 上限 / 取消 / 工具回灌
    WorkerTools.swift                  worker 工具子集（glob·grep·read·write·edit·shell）+ worktree 路径边界
    WorkPrompt.swift                   系统提示词 + 交底 prompt
    WorkSandbox.swift                  Seatbelt profile 生成 + sandbox-exec 启动辅助 + SandboxProbe + 环境白名单 + 进程组终止
    WorktreeManager.swift              worktree / 分支 / baseline / gitCommonDir / diff / dry-run / merge / 清理
    DiffSummary.swift                  DiffFile / DiffHunk / numstat + unified 解析 / 文本摘要
    HandoffPrompt.swift                继续 / 返工的交底 prompt 拼接
    TaskBoard.swift                    actor：状态机、队列、并发（同仓库并行）、幂等、停止（paused）、resume（新会话）、重启横幅、崩溃恢复、超限
    WorkStore.swift                    system(op:"work") 写入 + meta.work 折叠（WorkMetaFold）+ 读模型
    WorkTools.swift                    ToolSpec + ToolExecutor 分派辅助 + preview/schema
  Ledger/LedgerEvent.swift             不改（仍 15 类 / 12 源）
  Store/Projector.swift                折 meta.work（tasks / config / seen），workState() 读模型
  Store/Schema.swift                   不改（currentVersion = 4；Q1 已拍板）
  Tools/ToolRegistry.swift             点亮 work_*（按需），conventions / digest / assert() 同步
  Tools/ToolExecutor.swift             work_* 分派；合并 / 丢弃走 ApprovalCenter
  Runtime/WakeScheduler.swift          新增 worker_event 入队、去重、规则 notify、模板气泡
  Runtime/WakeGate.swift               沿用（不改语义）
  Support/AppPaths.swift               worktreesRoot / workbenchDirectory（tmp、sandbox、run）
  CLI/mangozctl（现有文件）             work 子命令：models/list/run/status/diff/stop/resume/merge/discard
MangoZCore/Tests/MangoZCoreTests/
  WorktreeManagerTests.swift / WorkSandboxTests.swift / WorkerToolsTests.swift / WorkerLoopTests.swift /
  TaskBoardTests.swift / WorkToolsTests.swift / FakeWorkerBackendTests.swift / DiffSummaryTests.swift /
  HandoffPromptTests.swift / WorkStoreProjectorTests.swift / WorkWakeTests.swift
mangoz/                                 App
  WorkbenchWindow.swift                独立 NSWindowController（800×700，记忆 frame）
  WorkbenchStore.swift                 ObservableObject 桥接
  WorkbenchView.swift                  顶栏 / 中断横幅 / 队列 / 详情（概览·diff）/ 底栏 / 确认条 / toast / 新建弹窗
  MView.swift                          头部「工作台」按钮；输入框上方固定状态条 workBar；合并 / 返工审批卡
  AppModel.swift                       workTasks / workModels / workConfig / openWorkbench(taskID:)
  AppDelegate.swift                    MANGOZ_WORKBENCH / MANGOZ_WORK_FAKE / MANGOZ_OPEN_TASK；退出确认（Q9）
  SettingsLayerView.swift              「模型与思考」随 ModelRoutes.Scene 自动多一行「工作台」（v3.1：不加新设置页签）
mangoz.xcodeproj/project.pbxproj       登记 App 新文件
```

## 4. 数据与事件

**事件（不新增类型）**：全部走既有 `system` 行，`payload.op = "work"`，`key` 二选：

| key | payload 关键字段 | 折到 |
|---|---|---|
| `task` | `task_id`、`action`（created / started / finished / needs_review / failed / paused / interrupted / resumed / stopped / instructed / merged / discarded / archived）、`title`、`prompt`（**任务单正文，必填、创建时写一次**）、`instruction?`（返工 / 继续时用户新增的原文）、`role?`（预留角色，缺省 `general`；P8.1 不填）、`model`（如 `deepseek-flash` / `minimax-m3.1-flash` / `minimax-m4`）、`repo`、`branch`、`worktree`、`baseline`、`status`、`duration_s`、`files_changed`、`error_code?`（`model_unavailable` / `model_error` / `sandbox_unavailable` / `timeout` / `step_limit` / `token_limit` / `worktree_failed` / `merge_conflict`）、`last_result?`（正常结束 / 被停止 / 失败退出码 k / 超时 / 上次被中断）、`approval_id?`、`rcpt_id?`、`merge_commit?` | `meta.work.tasks[task_id]`（活跃任务全量；终态保留最近 50 条） |
| `config` | `concurrency`、`timeout_min`、`max_steps`（v3.1：默认模型走 `meta.models.worker`，不再重复存 `default_model`） | `meta.work.config` |
| `seen` | `keys`（`<task_id>:<kind>`） | `meta.work.seen`（最近 200） |

- **只记状态与任务单**：账本只记状态迁移、里程碑与**用户这一侧写明的东西**（`prompt`、`instruction`）；**不记对话、不记工具结果、不记模型思考、不记 diff 内容、不记花费、不写 transcript、不做上下文投影**。worker 的步数 / token 只用于上限判定与日志，不落账本。单任务账本事件预期 4–8 条。
- **task_id**：`wt_` + 4 位小写 hex；分支 `mangoz/<task_id>`；worktree `~/.mangoz/worktrees/<repo_slug>/<task_id>`（`repo_slug` = 仓库目录名 + 4 位路径哈希）。
- **异步调度与并行**：`work_delegate` 只做三件事——写 `created` 事件、建 worktree / 分支、入队后**立即返回**；真正起 worker 由 `TaskBoard` 在后台做（`queued`，有空位即 `started`）。并发默认 3（1–5 可配），超出 FIFO；同一仓库、不同仓库都可并行（各 worktree / 各分支），git 短暂锁冲突自动重试 3 次；停止 / 失败 / 合并其中一个不影响其他任务。
- **状态机**：`queued → running → needs_review`（worker 正常结束；有改动待看，无改动也进这里，概览显示「跑完，没有产出文件改动」）｜`failed`（模型错误 / 超时 / 步数上限 / token 上限 / 沙箱不可用 / worktree 失败）｜`paused`（用户停止，保留改动）｜`interrupted`（MangoZ 退出 / 崩溃时仍 running）；`needs_review → merged`（审批后 `--no-ff` 合入当前分支）｜`discarded`（审批后清 worktree + 删分支，两段确认）｜`running`（返工：新会话）；`paused / failed / interrupted → running`（`work_continue`：新会话）；`queued → discarded`（排队取消，尚无改动，一段确认）；`merged / discarded / failed / paused / interrupted → archived`（只从队列隐藏，worktree 保留）。
- **继续 / 返工的交底 prompt（`HandoffPrompt`）**：
  ```
  [接续任务] 你接手一个未完成的编码任务，在当前分支上接着干，不要重做已有改动。
  原任务单：<prompt>
  当前改动（git diff --stat）：<N files changed, +a −b 或「当前没有文件改动」>
  上次结果：<正常结束 / 被停止 / 失败退出码 k / 超时 / 上次被中断>
  新增要求：<instruction，或「无」>
  ```
  `paused / failed / interrupted` 用 `work_continue`（继续）；`needs_review` 也用 `work_continue`（返工，带 diff 评论，记 `instructed`）。两种都**复用同一 worktree / 分支**，都不依赖模型会话历史；UI 明示「新会话 · 已附现状摘要」。
- **崩溃 / 退出恢复**：启动时扫 `meta.work.tasks`，凡 `running` 一律写 `action:"interrupted"`；`queued` 保持 `queued` 但**不自动起**；两者在工作台顶部汇总为横幅「N 个未完成任务：全部接上 / 逐个处理 / 全部丢弃」，用户点了才跑。
- **退出确认（Q9）**：`AppDelegate.applicationShouldTerminate` 先查 `TaskBoard.runningCount`：> 0 且本次未确认过 → 弹 `NSAlert`（`.warning`，message「还有 N 个任务正在运行」，informative「退出会立即中断这些任务，已改的文件和 worktree 会保留，下次打开可以接上。」，按钮「取消」为默认 /「立即中断并退出」为 destructive）→ 选「中断」才调 `TaskBoard.cancelAllForQuit()`（取消全部 worker Task + 杀 shell 进程组，全部写 `interrupted`）并接原有 `model.shutdown()` 流程 `reply(true)`；选「取消」直接 `reply(false)` / `.terminateCancel`，App 留在前台任务继续跑。`queued` 不算运行中（不弹），重启后照样不自动起。调试钩子不绕过该确认；`mangozctl` 无 UI 时不弹框（有 running 直接停并写 `interrupted`）。
- **停止的语义**：`work_stop` 取消 worker，**不删 worktree、不删分支、不丢已改文件**，进 `paused`；`paused` 可看 diff、可继续、可丢弃，不允许直接合并半成品。
- **幂等**：`work_delegate` 同仓库 + 同标题 + 5 min 内存在未终态任务 → 直接返回既有 `task_id`；`work_merge` / `work_discard` 凭 `approval_id` 幂等；`TaskBoard` 启动先按账本重放状态。
- **schema 保持 v4 的代价**：`meta.work` 全部任务在一条 system 行里重写，任务数封顶 50 + 活跃任务；若以后要查历史趋势或跨设备同步，再升 v5。

## 5. Worker 执行器（自家 runtime + 便宜模型）

不接外部 CLI：worker 就是 MangoZ 自己的一套轻量 coding loop，复用现有的 `ModelClient` / `ModelRoutes` / `ModelCatalog` / `PathGate`，但**不带**对话上下文拼装、审批卡、账本回合。

```swift
public enum WorkerOutcome: Equatable, Sendable {
    case finished(note: String?)          // 正常结束 → needs_review
    case cancelled                        // 被 stop / 退出取消 → paused / interrupted
    case failed(code: String, reason: String)   // model_error / timeout / step_limit / token_limit / sandbox_unavailable …
}

public protocol WorkerBackend: Sendable {
    var kind: String { get }                              // "native"；将来 "pi" / "codex" 留位
    func availableModels() async -> [WorkerModelOption]   // 来自已配置的 ModelRoutes；含是否可作 worker
    func run(_ spec: WorkerRunSpec, onEvent: @escaping @Sendable (WorkerEvent) -> Void) async -> WorkerOutcome
    func cancel(taskID: String) async                     // 杀当前 shell 进程组 + 标记取消
}
```

- **`WorkerRunSpec`**：`taskID`、`worktree`、`taskTmp`、`prompt`（任务单或交底 prompt）、`model`、`maxSteps`、`timeout`、`tokenLimit`、`sandboxProfileURL`、`mainGitDir`（shell 沙箱子进程用）。
- **模型（v3.1）**：设置「模型与思考」新增第 4 个场景 `worker`（显示名「工作台」，默认 `DeepSeek-Flash` / 低），随 `meta.models` 落账与投影；worker 可选模型仍是目录三只（`deepseek-flash` / `minimax-m3.1-flash` / `minimax-m4`），默认取 `ModelRoutes.worker`；`WorkConfig.default_model` 不再单独存（避免两处真相）。没有已配置 key → `work_status`（无参）里可用模型列表为空、`delegate` 返回 `model_unavailable`。任务行记 `model` 的稳定 id。
- **系统提示词（`WorkPrompt`）要点**：你是编码 worker，只能在当前仓库的 worktree 里改文件；不要询问用户，自己决定并在最后给 2–5 行总结（改了什么、验证了什么）；不要 `git push`、不要改 worktree 外的文件；能用测试 / 编译验证就跑一下；接续任务时先看当前改动的 diff stat，不要重做已有改动。**工具表**：`glob`、`grep`、`read`、`write`、`edit`、`shell_run`（无 `work_*`、无 web、无 `trash`、无 `job_*`）。
- **循环**：每步调一次模型（流式或非流式由现有 `ModelClient` 决定）→ 有工具调用就顺序执行并回灌结果（单条结果截断，总上下文超阈值时压缩较早的工具结果）→ 无工具调用即视为最终答复 → `.finished`。步数 / 总时长 / token 每次迭代检查；取消在每个 await 点与 shell 轮询里检查；单步模型请求失败重试 1 次。
- **工具与边界（`WorkerTools`）**：`read / write / edit / glob / grep` 路径一律相对 worktree 解析并校验（`..`、绝对路径逃逸、符号链接逃逸都拒），越界返回工具错误文本，不杀任务；`write` 自动建父目录；`edit` 的 `old` 必须唯一；`shell_run` 经 `WorkSandbox` 套 Seatbelt 起独立进程组（cwd = worktree，`TMPDIR` = 任务 TMPDIR，env 白名单、无 MangoZ 密钥），默认超时 300 s，输出各截断 8k 字符回灌，退出码与 stderr 末段一起给模型。
- **沙箱（`WorkSandbox`）**：每任务一个 SBPL profile（写：任务 worktree、任务 `tmp/<task_id>`、主仓库 `.git` 的 `worktrees/<task_id>` / `objects` / `refs/heads/mangoz` / `logs/refs/heads/mangoz`、`/dev/null` `/dev/tty` `/dev/fd`；读禁：`~/.mangoz` 其余、`~/.ssh`）；`SandboxProbe` 启动自检；不可用 → `work_delegate` 拒绝（`sandbox_unavailable`）或任务立即 `failed`，**绝不裸跑**；开发钩子 `MANGOZ_WORK_NO_SANDBOX=1` 仅调试，界面红标「未沙箱」。
- **与现有 runtime 的关系**：复用 `ModelClient` / `ModelRoutes` / `ModelCatalog` / `PathGate` / `UsageMeter`（仅统计 token 做上限）；**不复用** `AgentRuntime` 的回合 / 审批 / 上下文拼装（避免把主脑那套带进 worker），工具实现按 worker 需要写精简版（6 个）。
- **外部 CLI 后端（P8.4+，可选）**：`WorkerBackend` 协议留位；若自家 worker 实测在长任务上不够用，再评估接 `pi`（本机 1.7.0，`pi --print`）作为可选后端，届时补 manifest、沙箱状态目录与探测。
- **质量对照（P8.1 收尾做一次）**：用同一个小任务（如给某模块补 2 个测试 / 修一处小 bug）分别跑自家 worker（DeepSeek-Flash）与 `pi`，比较一次通过率、步数、耗时与改动质量，作为是否保留外部后端位的依据（不进账本，只记进文档结论）。

## 6. Worktree 与安全边界

- **路径**：worktree `~/.mangoz/worktrees/<repo_slug>/<task_id>`；分支 `mangoz/<task_id>`；基线 = 派活时 `git rev-parse HEAD`（记录进事件）。
- **只读探测 / 写隔离**：MangoZ 对主仓库只跑只读 git（`rev-parse`、`worktree list`、`merge-tree`）；所有写（建 / 删 worktree、建 / 删分支、merge）都作用在 worktree 路径与 `mangoz/*` 分支上；**MangoZ 自身代码路径里没有任何 push 调用**。
- **硬限制工作目录（Seatbelt，P8.1 必做）**：worker 的 `shell` 子进程一律 `sandbox-exec -f ~/.mangoz/workbench/sandbox/<task_id>.sb …`，profile 按任务生成（路径先 `realpath` 解析 symlink），语义：
  ```scheme
  (version 1)
  (allow default)
  (deny file-write*)
  (allow file-write*
    (subpath "<worktree_real>")                       ; 任务 worktree（唯一代码改动区）
    (subpath "<task_tmp_real>")                       ; ~/.mangoz/workbench/tmp/<task_id>（TMPDIR）
    (subpath "<main_git>/worktrees/<task_id>")        ; 该 worktree 的 git 元数据
    (subpath "<main_git>/objects")                    ; commit 新对象
    (subpath "<main_git>/refs/heads/mangoz")          ; 只允许写 mangoz/* 分支引用
    (subpath "<main_git>/logs/refs/heads/mangoz")
    (literal "/dev/null") (literal "/dev/tty") (subpath "/dev/fd"))
  (deny file-read* (subpath "<home>/.mangoz") (subpath "<home>/.ssh"))
  (allow file-read* (subpath "<worktree_real>") (subpath "<task_tmp_real>"))
  ```
  效果：shell 里用绝对路径、`..`、`~/xxx` 或任何 git 操作**都写不出** worktree（含主仓库当前分支 ref、`.git/config`、`~/.zshrc`、别的项目目录），读不到 MangoZ 账本与 `~/.ssh`；网络**不拦**（worker 可能要装依赖或跑测试）。文件工具（`write` / `edit`）则由 `WorkerTools` 的 worktree 路径校验直接兜底——不经过 shell 也越不了界。`TMPDIR`/`TMP`/`TEMP` 指向任务 TMPDIR，`HOME` 保持真实（需要读 `~/.gitconfig` 等）。越界被内核 / 路径规则拒绝；worker 拿到错误后自己调整，MangoZ 不放宽、不降级裸跑。
- **fail closed + 自检**：`SandboxProbe` 启动时跑 `sandbox-exec -p '(version 1)(allow default)' /usr/bin/true`；不可用 → `work_status`（无参）报 `sandbox: unavailable`，`work_delegate` 拒绝（`sandbox_unavailable`）、新建弹窗禁用并写明原因。开发钩子 `MANGOZ_WORK_NO_SANDBOX=1` 仅本地调试、默认关，任务行与详情红标「未沙箱」。
- **防误推**：创建 worktree 时在 `git rev-parse --git-common-dir` 下安装 `mangoz-push-guard` pre-push hook（若已有用户 hook 不覆盖）；`MANGOZ_ALLOW_PUSH=0` + 系统提示禁止 push + 合并前检查远端无新分支；是否装上记进任务创建事件（`push_guard: true/false`）。沙箱已把 `refs/heads/mangoz` 之外的引用和 `.git/config` 变成不可写，push / 改主分支在文件系统层就失败；hook 与「不 push」仍保留作第二层。
- **环境白名单（shell 子进程）**：`PATH`、`HOME`、`USER`、`LOGNAME`、`LANG`、`LC_ALL`、`TERM=dumb`、`TZ`（继承）、`TMPDIR`（改为任务专属 `~/.mangoz/workbench/tmp/<task_id>`）；注入 `MANGOZ_WORKER=1`、`MANGOZ_TASK_ID`、`MANGOZ_WORKTREE`、`GIT_TERMINAL_PROMPT=0`、`MANGOZ_ALLOW_PUSH=0`；**不传**任何 `MANGOZ_*` 密钥 / 钥匙串条目名 / 账本路径 / 模型 API key（模型调用在 MangoZ 进程里做，key 不进子进程）。
- **进程边界**：每条任务独立 Swift `Task`；shell 命令独立进程组，被取消 / 停止 / 超时 = `killpg(SIGTERM)` → 5 s 后 `SIGKILL`；shell 输出只回灌给 worker 内部模型，不写盘、不进账本、不进 M 上下文。
- **时间 / 预算上限**：总超时 90 min、最大步数 60、token 上限 400k；触顶取消 worker，写 `failed`（`error_code: timeout` / `step_limit` / `token_limit`），可 `work_continue` 新会话接着干。**无金额 / 预算看门**（见 §1 第 8 条与风险 R6）。
- **合并**：`git -C <主仓库> merge --no-ff mangoz/<task_id>`；合并前 `git merge-tree --write-tree` 干跑判冲突；冲突 → 不执行、列冲突文件、任务保持 `needs_review`；成功后写 `merged` 事件（记 `merge_commit`）。合并到「当前分支」，主仓库有未提交改动时提示先处理，不强制。
- **丢弃**：`ApprovalCenter` 两段确认（第一张卡批后不执行，第二张卡批后才 `worktree remove --force` + `branch -D`），删完写 `discarded`。
- **上下文边界**：`work_diff` 返回的 diff 文本不可信，进 M 上下文时用 `<untrusted source="worker:<task_id>">…</untrusted>` 包裹；唤醒回合不能调 `work_delegate` / `work_merge` / `work_discard` / 任何 external 写工具。worker 内部看到的文件内容只用于它自己的循环，不回流到 M。

## 7. 工具与审批

工具目录从 24 项增到 31 项（新增 7 项按需工具 `work_*`；常驻不变，`userTurnSpecs` 相应 +7；新增 `wakeSpecs` 在唤醒回合额外放行只读 `work_status` / `work_diff`；`lint` 白名单同步）。全部 `ToolSpec` 带中文 help、schema、preview。

| 工具 | effect | 谁可调 | 审批 | 说明 |
|---|---|---|---|---|
| `work_delegate` | write | **仅用户回合** | 无 | 入参：`title`、`prompt`、`repo`（`WorkspaceRoots` 内的路径或别名）、`model?`（缺省用配置默认模型）；建 worktree + 分支 + 沙箱 profile，入队后立即返回 `task_id` 与工作台入口；沙箱不可用 / 无可用模型分别返回 `sandbox_unavailable` / `model_unavailable`（不建任务） |
| `work_status` | read | 两回合 | 无 | 单任务或全部任务：状态、耗时、改动文件数（git）、`error_code`、模型名；无步骤、无花费。**不传 `task_id`** 时另附：可用模型（来自已配置 `ModelRoutes`）、当前配置（默认模型、并发、超时、步数）、沙箱是否可用 |
| `work_continue` | write | 仅用户回合 | 无 | 入参：`task_id`、`instruction?`（返工时可带 diff 评论）。`paused / failed / interrupted` → 继续；`needs_review` → 返工（记 `instructed`）；同一 worktree 起新会话（交底 prompt + 指令）。`running` / `queued` 返回 `args_invalid`（先 stop 或等结束） |
| `work_stop` | write | 仅用户回合 | 无 | 取消 worker，任务进 `paused`；保留 worktree / 改动 / 分支 |
| `work_diff` | read | 两回合 | 无 | 返回 `DiffSummary`（文件、增删行数、hunk 文本；过长截断并提示用工作台看） |
| `work_merge` | irreversible | 仅用户回合 | 两段确认 | 干跑判冲突 → 第一张卡（预览：目标分支、`--no-ff`、文件数）→ 第二张确认 → 执行；冲突写 `merge_conflict` 不动主分支 |
| `work_discard` | irreversible | 仅用户回合 | 两段确认 | 删 worktree + 分支 |

- 相比最初的 9 项：`work_models` 并入 `work_status`（无参）；`work_resume` + `work_message` 合为 `work_continue`（按起始状态分派）。
- **完全访问模式**：沿用 `ToolExecutor` 现行 `let fullAccess = allowsFullAccess()`；`autoApproved = fullAccess && tool != "wake_schedule"` 扩展为同时排除 `work_merge`、`work_discard`（**Q4 已拍板**：完全访问下仍出升级审批卡）；派活 / 继续 / 停止在两种模式下都免卡。
- **唤醒回合**：`WakeScheduler` 触发的 turn 用 `ToolRegistry.wakeSpecs(webEnabled:)` = 常驻工具集 + 只读 `work_status` / `work_diff`；不提供 `work_delegate` / `work_continue` / `work_stop` / `work_merge` / `work_discard`——要拍板的写一张 `assistant_message(kind:"work")` 气泡（内含审批卡按钮），用户点了才在用户回合执行。
- **回执**：合并 / 丢弃批后写 `tool_result(approval, receipt_id: rcpt_<approval>)`，与 P3 / P7 口径一致。
- **入参校验**：`work_delegate` 的 `repo` 必须在 `WorkspaceRoots` 内（或等于用户显式给的路径），否则 `args_invalid`；`model` 必须在可用列表内；不在根外偷偷 `git init`。

## 8. 唤醒与上报

- **入队**：`TaskBoard` 在任务进入 `needs_review`（`files_changed > 0`）/ `failed` / `interrupted` 时调 `WakeScheduler.enqueueWorkerEvent(taskID:kind:)`；`running` / `paused` 不入队。同一个 `(task_id, kind)` 5 min 内去重（内存 + `meta.work.seen` 最近 200，重启不重放）。
- **规则优先、不调模型**：通过 `WakeGate` 三道门（静默时段、日主动预算、频率抑制）后直接写气泡，不调用模型判定或润色。
- **写气泡**：`assistant_message(kind:"work", task_id:, status:, files_changed:, add:, del:)`，文案模板（确定性）：
  - `needs_review`：「`wt_xxxx` 改完，3 个文件 +86 −12，等你确认要不要合。」（0 改动时说「跑完了，没有产出文件改动」）
  - `failed`：「`wt_xxxx` 失败（模型出错 / 超时 / 达到步数上限），已保留 worktree 与改动。」+ 操作按钮（看 diff / 继续 / 丢弃）
  - `interrupted`：「`wt_xxxx` 因退出被中断，可继续接上。」
  - 工作台总体状态不进对话流：由 M 面板输入框上方的固定状态条显示（见 §9.2）。不 notify 只在工作台队列里体现，不写对话。
- **静默时段**：沿用现有静默；醒来后补一条合并后的工作摘要（多任务合并成一条，不逐任务刷）。
- **合并审批卡**：在 M 气泡内或工作台确认条点「合并 →」后，`ApprovalCenter` 卡照常规出；批准后执行并回写气泡状态（已合并）。
- **以后可选（advisor 式）**：合并前让 M4 先看一遍 `work_diff` 给个「可以合 / 有问题」的短建议——复用现有 diff 与模型调用，不改变状态机；留到 P8.4+ 实测自家 worker 质量后再决定。

## 9. UI

视觉原型：`docs/raw/mangoz-workbench-ui-v0.1.html`（`[WB]`，已按 v2.0 去掉预算 / 花费 / 日志页签 / 活动流 / 测试；v2.2 固定状态条；v2.3 退出确认框；v3.0 把 CLI 徽标 / 单选换成模型徽标 / 单选）。以下为落地口径：

1. **工作台窗**（`WorkbenchWindow`，独立 `NSWindow`，默认 800×700，最小 720×560，`frameAutosaveName` 记忆）：
   - **顶栏**：左 = 窗口标识点 +「工作台」+ 副标 `Workbench` + 状态摘要（`N 个在跑 · M 个等你确认`）；右 = 主按钮「＋ 新建任务」（`primary`）。**无预算胶囊**。
   - **中断恢复横幅**（仅重启后存在未完成任务时显示，顶栏下方琥珀条）：「发现 N 个未完成任务（2 已中断 · 1 排队）— 重启后不会自动开跑」+「全部接上」「全部丢弃」「逐个处理」；点「全部接上」对 interrupted 走 `work_continue`、queued 恢复排队。
   - **左栏**：筛选芯片（全部 / 进行中 / 待确认 / 已结束）；任务项 = 标题 + 模型徽标（`Flash` 绿 / `M3.1` 青 / `M4` 紫，文字即模型短名）+ 状态胶囊（运行中·绿脉冲 / 排队中·灰 / 待你确认·琥珀 / 已暂停·灰蓝 / 已中断·琥珀 / 失败·玫红 / 已合并·绿 / 已丢弃·灰）+ 分支 `mangoz/wt_xxxx` + 耗时；多个任务可同时显示「运行中」；选中项浅绿底 + 深绿左边条。
   - **右栏详情**：头 = 标题 + 状态胶囊 + meta 胶囊（任务 · 仓库 · 分支 · 耗时 · 模型 · worktree 路径可点显示）。**只有两个页签**：
     - **概览**：提示横幅（冲突 / 超时 / 步数上限 / 模型出错 / 已暂停 / 已合并）→ 指标卡（用时 / 改动文件数 / diff 行数）→ 改动文件列表（路径 +A −D）→ **任务说明**（账本 `prompt` 原文 + 逐条返工 `instruction` 与时间）。**无花费、无日志、无活动流、无测试状态、无一句话摘要**。
     - **diff**：按文件分组、hunk 行号、增绿减红；行内评论按钮 → 返工输入框 → 「带着评论返工」；全部由 MangoZ 用 `git diff <baseline>` 现算（运行中也可看）；无改动显示空状态。
   - **底栏**：左侧状态提示；右侧操作随状态：`needs_review` → 输入框 +「返工」「丢弃」（danger）+「合并到 main…」（primary）；`running` → 仅「停止」；`queued` → 「取消排队」；`paused` / `failed` / `interrupted` → 输入框 +「丢弃」+「继续」（primary，走 `work_continue`）；`merged / discarded` → 「归档」+「看 diff」。`paused` 时合并按钮置灰并提示「先继续跑完再合并」。点合并先展开**确认条**（琥珀底）：「合并到 main？把 `wt_6c1e` 以 `--no-ff` 合并（不 push）。当前没冲突。」+「取消」+「批准合并」；有冲突时变玫红并禁用批准，列出冲突文件。
   - **新建任务弹窗**：任务标题 / 目标（多行 textarea）、仓库下拉（`CompactMenu`，来自 `WorkspaceRoots`）、模型单选（可用 worker 模型，带短名与是否默认，如 `DeepSeek-Flash · 便宜`）、提示「仅 worktree 内修改 · 不 push · 合并前再确认」；底部「取消 / 开始任务」。**无预算**。
   - **空状态**：没有任务时显示一句说明 + 「从 M 派一条活」示例 + 「新建任务」按钮。
   - **Toast**：操作结果（如「已合并到 main · 未 push」）右下角 2.4 s。
2. **M 面板**（`MView`）：
   - 头部按钮排加「工作台」按钮（与设置、叙事并排；有运行中 / 待确认任务时带数字小点）。
   - **固定状态条 `workBar`**（v2.2 改）：放在 M 面板内、**消息滚动区之外、输入框正上方**（`mStream` 与 `m-composer` 之间），不随对话滚动、不重复出现。只要有非终态任务（running / queued / needs_review / paused / failed / interrupted）就常驻显示，全部结束 / 归档后整条隐藏（不占位）。内容：状态点 +「工作台」+ 计数分段（`N 个在跑 · M 个待确认 · K 个失败 · P 个已暂停`，只列非零项，最多 4 段）+ 右侧「打开工作台 →」，整条可点（hover 加深）。状态点颜色按需要你注意的程度取最高优先级：待确认（琥珀，不脉冲）> 在跑（绿，脉冲）> 失败（玫红）> 已暂停 / 已中断（灰蓝）；文字随 tone 变色。计数来源同 §9.5：`TaskBoard` 内存状态。
   - 对话流**不放工作行**：需要你决定的事才进对话（合并审批卡「合并到 main？」带「看 diff」与「批准合并」，副标 = 文件数 +±，**无测试结果、无花费**；以及 `needs_review / failed / interrupted` 唤醒气泡）。这样滚多远都能看到任务状态，也不会每轮对话插一条、重复出现。
   - 头部「工作台」按钮保留（无任务时也能进），不带数字小点（计数由固定条承担）；两者点击都打开工作台。
3. **S 面板**不动；**设置不新增页签（v3.1 改口径）**：现有「模型与思考」的逐场景行自动多一行「工作台」（`ModelRoutes.Scene.worker`，模型 + 思考档，与对话 / 夜间整理 / 心跳判定同一套即时保存）；并发（默认 3）/ 总超时（默认 90 min）/ 最大步数（默认 60）沿用 `meta.work.config` 默认值，暂不做设置 UI；沙箱状态（`SandboxProbe`）在工作台新建弹窗与窗口内提示；**无预算 / 花费项**。
   - **退出确认框**（Q9，`AppDelegate` 弹 `NSAlert`）：标题「还有 N 个任务正在运行」，正文说明退出会立即中断、worktree 与改动保留、下次可接上；按钮「取消」（默认）与「立即中断并退出」（destructive）。只在 `runningCount > 0` 时出现。
4. **调试钩子**：`MANGOZ_WORKBENCH=1` 启动即开工作台窗；`MANGOZ_WORK_FAKE=1` 让 worker 走假后端（脚本化成功 / 失败 / 无产出三剧本，不调真模型）；`MANGOZ_OPEN_TASK=wt_xxxx` 自动选中任务。

### 9.5 UI 数据来源与可行性确认（2026-12-24 核对）

规则：**拿不到或口径不定的，一律不做、UI 不出现**。下表每一行都是确定可拿到的：

| UI 位置 | 展示字段 | 来源 |
|---|---|---|
| 顶栏 | 状态摘要 `N 个在跑 · M 个等你确认` | `TaskBoard` 内存 + `meta.work` 状态 |
| 顶栏 | 中断恢复横幅（N 个未完成） | 启动重放 `meta.work.tasks` 的 `interrupted` / `queued` |
| 队列项 | 标题、task_id、仓库、分支、模型徽标、状态胶囊 | MangoZ 账本任务行 + `TaskBoard` 状态机 |
| 队列项 / 详情头 | 耗时 | MangoZ 单调时钟累计（`started_at→finished_at`，不含 `paused` 段） |
| 详情头 | worktree 路径 | 账本字段（MangoZ 自己创建） |
| 概览 | 任务说明 `prompt` / 返工 `instruction` | 账本任务行（用户输入） |
| 概览 / Diff | 文件数、`+增 −删`、改动文件列表、hunk / 行号 | MangoZ 自己 `git -C <worktree> diff <baseline> --numstat` / `-U3`；未跟踪新文件 `git add -N` 后计入 |
| 概览 / 失败横幅 | `error_code`（模型出错 / 超时 / 步数上限 / token 上限 / 沙箱不可用） | worker 循环结果 + `TaskBoard` 计时器 |
| Diff / 合并确认条 | 冲突文件列表、「当前没冲突」 | `git merge-tree --write-tree` |
| 合并后 | merge commit、toast | `git rev-parse HEAD` + 任务行 `merge_commit` |
| 新建弹窗 | 仓库列表 | App 现有 `WorkspaceRoots` |
| 新建弹窗 | 可用 worker 模型 + 默认模型 | 现有 `ModelRoutes.worker`（已配置 key）+ `ModelCatalog`（设置「模型与思考」里的「工作台」行） |
| 新建弹窗 | 基线 commit | `git -C <repo> rev-parse HEAD` |
| M 面板固定条 | 工作台状态条的分段计数与 tone | `TaskBoard` 内存状态（running / queued / needs_review / paused / failed / interrupted） |
| M 面板 | 合并卡文件数 / ±行 | `TaskBoard` + `git diff --stat` |
| 新建弹窗 / 工作台窗口 | 沙箱可用状态 | `SandboxProbe`：`sandbox-exec -p '(version 1)(allow default)' /usr/bin/true` 退出码 |

**明确不做（拿不到或不该拿）**：花费与金额（估算不等于账单）、过程日志页签 / 模型对话 / 内部思考 / 工具调用次数 / 测试通过数（worker 上下文跑完即丢，不落账本）、原生 resume / 会话指针（统一新会话 + 交底 prompt）、一句话摘要（改用 git diff stat 模板）、stdin 注入 / 运行中追加指导。

## 10. 里程碑

| 步 | 内容 | 验收（可手测） |
|---|---|---|
| **P8.1** 自家 worker 单任务打通 + 硬沙箱 | `WorkerBackend` / `WorkerLoop` / `WorkerTools` / `WorkPrompt` / `WorkSandbox`（SBPL + `sandbox-exec` + `SandboxProbe`）/ `WorktreeManager` / `HandoffPrompt` / `WorkStore`（`system(op:"work")` / `meta.work` / `WorkMetaFold`）/ `Projector` 折 `meta.work` / `FakeWorkerBackend` / `mangozctl work models/run/status/diff/stop/resume`；`swift test` 全绿（临时 git 仓库 + 假模型客户端） | **沙箱 smoke test 先过**：在 MangoZ App 内 `SandboxProbe` 可用；shell 越界写 `~/x`、改主仓库 main ref、读 `~/.mangoz` 账本 / `~/.ssh` 全部被拒，worktree 内写成功、`git add/commit` 成功。`mangozctl work run <repo> --model deepseek-flash --title "…"` 建出 `~/.mangoz/worktrees/…` 与 `mangoz/wt_xxxx` 分支、worker 改文件、`diff` 打出摘要、`status` 见任务单 `prompt` 与模型名、`stop` 进 `paused`、`resume` 用交底 prompt 起新会话并续改；`--fake` 不调模型也能走完；`swift test` 覆盖建 / 删 / 合并 / 冲突 / 丢弃 / 交底模板 / 沙箱边界 / worker 循环（步数 / 超时 / 取消 / token 上限）。**收尾做一次自家 worker（DeepSeek-Flash）vs `pi` 的质量对照，把结论写进文档** |
| **P8.2** 异步队列 / 安全 / 唤醒 / 工具 | `TaskBoard` 并发 3 + 同仓库并行（各自 worktree）+ FIFO + 立即返回 + 暂停 / 继续（新会话）+ 重启横幅（不自动续跑）+ 幂等 + 超限（总超时 / 步数 / token）；环境剥离 + 防 push hook + 进程组；`WakeScheduler` `worker_event` 路（规则 notify + 模板气泡）；7 个 `work_*` 工具注册（+ `wakeSpecs` 唤醒回合只读放行）、审批卡（merge / discard 两段）、回执；完全访问语义；「模型与思考」加「工作台」模型行（`ModelRoutes.worker`）；退出确认框 | M 里一次派 3 条活（两条同仓库不同分支 + 一条另一仓库）→ 各自独立 worktree 同时跑 → 停其中一个不影响其他 → 「继续」起新会话且 prompt 含原任务单 + 当前 diff stat；重启 MangoZ → 横幅提示 N 个未完成、不自动跑 → 点「全部接上」；有任务在跑时 ⌘Q 弹确认框（取消不退出 / 确认才中断退出）；派活免卡、完成出待确认气泡 + 合并审批卡、`git log` 见 `--no-ff` 未 push；唤醒回合里让 M「再派一个」被拒；running 时 `work_continue` 被拒；完全访问下合并仍出卡；「模型与思考」的「工作台」行可切换 worker 模型 |
| **P8.3** 工作台窗口 | `WorkbenchWindow` / `WorkbenchStore` / `WorkbenchView` 照 [WB]：队列、**两个页签（概览 / diff）**、diff 行内评论返工、确认条、新建弹窗（模型单选）、中断恢复横幅、暂停 / 继续按钮、空状态、toast、崩溃恢复（interrupted / queued → 接上 / 丢弃）、归档；M 面板固定状态条 `workBar` | 视觉对照 [WB]；新建多条 → 同时运行 → 停止 / 继续 → 待确认 → 看 diff → 写评论返工 → 合并 / 丢弃全流程可点；**界面上没有任何花费 / 预算 / 日志页签 / 活动流 / 测试结果**；M 面板状态条固定在输入框上方、滚动对话不消失、全部结束自动隐藏；退出重开横幅「全部接上 / 全部丢弃」；窗口尺寸记忆；⌘N 新建、Esc 关弹窗 |
| **P8.4**（可选）外部 CLI 后端 / M4 审阅 | 视 P8.1 质量对照结论：若自家 worker 长任务不够用，按 `WorkerBackend` 接一个外部 CLI（优先本机已实测的 Pi）作为可选后端；或加「合并前 M4 看一遍 diff 给建议」（advisor 式），不改状态机；「在 Finder 显示 worktree」 | 每个接入能力各跑通一条真实任务；未验证的后端不出现在模型 / 后端选项里；`swift test` 全绿 |

（手机端 / 远端 worktree / 跨 CLI 交接：P8.5+，不在本轮范围。）

## 11. 手测清单

1. 设置 → **「模型与思考」**多一行「工作台」：模型下拉可以选 M4 / DeepSeek-Flash / M3.1-Flash，思考档随模型变，改动立即生效、重启仍在；页面无预算 / 花费项；不出现新的「工作台」设置页签。
2. 从 M 说「把 README 里 P8 那段补上」→ 不弹审批卡 → **几秒内立即返回** `task_id`，M 面板输入框上方固定条出现「工作台 1 个在跑 · 打开工作台 →」（对话流里不插工作行；M 回合不等 worker 跑完）→ 工作台出现排队 / 运行任务；往上滚对话固定条不动，全部结束 / 归档后固定条消失。
3. `mangozctl work list --json` 字段与左栏一致；`mangozctl work status wt_xxxx` 能看到任务单 `prompt` 原文、每条返工 `instruction` 与模型名；`git -C <repo> status` 主工作区无改动；`git branch --list 'mangoz/*'` 出现分支。
4. 任务完成 → 状态 `待你确认`；M 出气泡（文件数 +±，无测试/花费文案）+ 合并审批卡；点「看 diff」→ 工作台选中该任务并停在 diff 页签。
5. 批准合并 → 确认条琥珀色「不 push」→ 批准 → `git log --merges -1` 见 `--no-ff` 合并提交；`git remote show origin` 未推送；M 气泡状态变「已合并」。
6. 造冲突：两个任务改同一行，先合第一个，再合第二个 → 第二个确认条玫红、批准禁用、冲突文件列出，主分支未被污染。
7. 丢弃：两段确认卡；第二张取消则 worktree 与分支仍在；确认后 `git worktree list` 无该条、`git branch` 无 `mangoz/wt_xxxx`。
8. 返工（`needs_review`）：diff 页签对某行写评论 → 「带着评论返工」→ 记 `instruction`、状态回 `running`、同一 worktree **新会话**，交底 prompt 含原任务单 + 当前 diff stat + 评论；完成后 diff 反映修改。
9. 停止 / 超限：`work_stop` → worker 取消、`ps` 无残留 shell 子进程、状态 `已暂停`、diff 可看、合并按钮置灰、`paused` 直接调 `work_merge` 被拒；用假模型 / 假后端剧本验证步数上限、总超时、token 上限、模型报错 → `failed` 且 `error_code` 对应。
10. 退出确认 / 重启：任务运行中 ⌘Q → 弹确认框「还有 N 个任务正在运行」→ 点「取消」App 不退出、任务继续跑；再 ⌘Q 点「立即中断并退出」→ 任务 `interrupted`、App 退出；无运行中任务（仅 queued 或空）时 ⌘Q 不弹直接退出；重启后横幅「N 个未完成任务（不自动开跑）」；running 变 `interrupted`、排队仍 `queued` 且不自动起；点「全部接上」→ interrupted 走 `work_continue`、queued 恢复排队；不产生重复 worktree。
11. 唤醒：夜间 23:30 后任务完成 → 不弹气泡，醒来后合并一条摘要；白天完成 → 仅在 `needs_review`（有改动）/ `failed` / `interrupted` 时写气泡；`paused`（用户自己停的）不写；纯进度不写。
12. 唤醒回合防递归：在完成事件唤醒的 turn 里，工具表只有常驻 + 只读 `work_status` / `work_diff`，无 `work_delegate` / `work_continue` / `work_merge`；直接诱导 M「再派一个任务」应给出无法派活的回答（工具不存在）。
13. 完全访问：设置完全访问后派活仍免卡；`work_merge` / `work_discard` 仍出升级审批卡；`wake_schedule` 仍出卡。
14. 上下文隔离：`work_diff` 返回内容进上下文时带 `<untrusted source="worker:wt_xxxx">` 包裹；`work_status` 在唤醒回合可读；`work_delegate` 在唤醒回合直接不存在；账本里能 grep 到 `prompt` / `instruction`，但 grep 不到任何 diff 内容 / 模型对话 / 工具结果。
15. 并行多任务：一次新建 3 个任务（两条同仓库不同分支 + 一条另一仓库）→ 左栏三条同时显示运行中，`git worktree list` 出现 3 条独立 worktree，互不影响；停掉一条其余继续；并发设为 1 时其余显示排队中，前一条结束后自动起下一条。
16. 关闭 / 重开工作台窗口（含关 M 窗口）：运行中的任务继续跑（不因关窗而停）；选中任务与页签保持；窗口大小位置记忆；⌘N 弹新建；空任务时显示空状态。
17. 界面边界：工作台与 M 面板均无「花费 / 预算 / 日志页签 / 活动流 / 测试结果」；概览只有用时 / 改动文件 / diff 行数 / 改动文件列表 / 任务说明；新建弹窗无预算、有模型单选；设置里无新增工作台页签、无预算项。
18. **沙箱边界（P8.1 先测）**：worker 的 `shell` 试图 `echo x > ~/mangoz-sandbox-test.txt`、`git -C <主仓库> update-ref refs/heads/main <sha>`、`cat ~/.mangoz/<账本文件>`、`cat ~/.ssh/id_ed25519` → 全部失败（无新文件、main SHA 不变、无输出）；在 worktree 内建改文件、`git add/commit` 成功；文件工具传 `../x`、绝对路径、软链 → 被拒并返回错误；`TMPDIR` 指向 `~/.mangoz/workbench/tmp/<task_id>` 且可写；`sandbox-exec` 不可用（或 `MANGOZ_WORK_NO_SANDBOX=1` 对照）时 UI 红标「未沙箱」且 `SandboxProbe` 不可用 → `work_delegate` 被拒 `sandbox_unavailable`。
19. `./scripts/gate.sh` → `GATE GREEN`（新增单测全绿、warnings=0）。

## 12. 风险与对策

| 编号 | 风险 | 对策 |
|---|---|---|
| R1 | 自家 worker（便宜模型 + 手写 loop）在长 / 复杂任务上不收敛、改坏代码或半途放弃 | worker 只做边界清楚的小活（派活时 M 拆小）；步数 60 / 总超时 90 min / token 上限兜底；系统提示要求改完自验；交底 prompt 让续跑接力；P8.1 做一次与 `pi` 的质量对照，不够用则 P8.4 把外部 CLI 作为可选后端接回来 |
| R2 | worker 写到 worktree 外（绝对路径 / `..` / 软链 / shell） | 文件工具 worktree 路径校验（含软链解析）+ shell 子进程 Seatbelt 写白名单；`WorkerToolsTests` / `WorkSandboxTests` 覆盖越界拒绝 |
| R3 | worker 或 shell 读到 `~/.mangoz` 账本、`~/.ssh` 或模型 key | 沙箱禁读 `~/.mangoz`（除 worktree / 任务 TMPDIR）与 `~/.ssh`；shell env 白名单不含任何 MangoZ 密钥 / key / 账本路径；模型调用在 MangoZ 进程内；读系统工具链 / 一般 `$HOME` 仍允许（明确告知） |
| R4 | worker 执行 `git push` / 改主仓库引用 | 沙箱写白名单只放行 `refs/heads/mangoz` 与 `.git/objects`、`worktrees/<task_id>`，`refs/heads/main`、`.git/config`、`packed-refs` 等不可写；外加 pre-push guard hook、`GIT_TERMINAL_PROMPT=0`、系统提示禁止、合并前查远端；MangoZ 代码无 push 调用 |
| R5 | worker 在 worktree 内做破坏性动作（删文件、覆盖、乱改） | worktree 独立且可丢弃回滚；diff 审阅 + 合并审批拦截；worker 工具表没有 `trash` / `rm -rf` 专用工具（shell 仍可 rm，但限于 worktree 内）；合并永不自动 |
| R6 | 成本失控（无金额看门） | 默认便宜档模型（DeepSeek-Flash）；token 上限 400k / 任务、步数 60、总超时 90 min、并发上限 1–5、重启不自动续跑；不在 UI 做金额估算 |
| R7 | worker 上下文 / 输出撑爆 M 上下文 | M 只拿 diff stat 模板与 `work_diff` 截断摘要；worker 内部对话 / 工具结果不进账本、不进 M；跑完即丢 |
| R8 | 唤醒噪声 | 规则优先：只有 `needs_review`（有改动）/ `failed` / `interrupted` 才 notify；`paused` 不 notify；多任务合并摘要；静默顺延；`seen` 去重 |
| R9 | 并行任务互踩 / git 锁竞争 | 每个任务独立 worktree + 独立分支（同仓库也隔离）；并发上限可配 1–5；git 短锁冲突重试 3 次；合并串行化（同一时刻只跑一次 merge / dry-run）；冲突交人工 |
| R10 | `meta.work` 任务数增长使 system 行变大 | 终态只留最近 50 条 + 活跃任务；历史在账本可查；超阈值触发升 schema 讨论 |
| R11 | 用户以为「继续」恢复了全部记忆，其实是新会话 | 任务行与按钮旁明示「新会话 · 已附现状摘要」；交底 prompt 固定含任务单 + diff stat + 上次结果 + 新指令；绝不把新会话说成续上；重做风险靠「不要重做已有改动」与 diff 可丢弃兜底 |
| R12 | 退出确认框被误点「立即中断并退出」，或在系统强制退出 / 断电时没弹框 | 「取消」设为默认按钮、红色 destructive 放第二行；被中断的任务 worktree 与改动都保留，重启后横幅可「全部接上」；强退 / 崩溃走启动扫描统一转 `interrupted`；`queued` 不弹框 |
| R13 | `sandbox-exec` 自身不可用（系统收紧 / App 沙箱 / 嵌套沙箱 EPERM）或 profile 漏放行导致 shell 写失败 | `SandboxProbe` 启动自检 → 不可用 fail closed（`sandbox_unavailable`，UI 写明原因，不裸跑）；profile 只开最小必需路径，P8.1 用真实 worker 跑 smoke test 校准（git 对象 / refs、TMPDIR）；每次 macOS 升级后重跑 `WorkSandboxTests`。**注**：开发机 WorkBuddy 环境里嵌套 `sandbox-exec` 实测返回 `sandbox_apply: Operation not permitted`，必须由 MangoZ App 本体（非沙箱进程）跑真实 smoke test |
| R14 | worker 用的便宜模型 / 接口不可用或限流 | 单步失败重试 1 次；仍失败 → `failed`（`model_error` / `model_unavailable`），保留 worktree 可「继续」；设置里可切 M3.1-Flash / M4 兜底 |

## 13. 拍板记录（2026-12-24，用户确认）

| 编号 | 问题 | 结论 |
|---|---|---|
| Q1 | 事件与 schema | **沿用 schema v4**：`system(op:"work")` + `meta.work`（不新增事件类型、不升 v5）。以后真要跨设备 / 趋势查询再单独立项 |
| Q2 | 首个适配器 | ~~P8.1 只接 Pi~~ → **v3.0 改为：不接外部 CLI，执行器用 MangoZ 自家 runtime + 便宜模型**（默认 DeepSeek-Flash，可切 M3.1-Flash / M4）；`WorkerBackend` 留协议位，P8.4+ 视质量对照结果再评估外部 CLI |
| Q3 | 工作台视觉 | 按 `docs/raw/mangoz-workbench-ui-v0.1.html` 落地（800×700、左队列 + 右详情两页签（概览 / diff）、底部确认条、M 面板输入框上方固定状态条 + 合并卡）；v3.0 起 CLI 徽标 / 单选换为模型徽标 / 单选 |
| Q4 | 完全访问与合并 | **仍出卡**：完全访问下 `work_merge` / `work_discard` 不自动批准，合并与删除必须人工点 |
| Q5 | 合并目标 | **合并到仓库当前分支**（`--no-ff`，不 push）；主工作区有未提交改动时提示先处理，不强制 |
| Q6 | 设置入口 | ~~设置层新增第 6 个页签「工作台」~~ → **v3.1 改为：不新增页签**；worker 模型并入现有「模型与思考」（`ModelRoutes.Scene` 加 `worker`，设置页自动多一行「工作台」模型 + 思考档）；并发 / 总超时 / 最大步数沿用默认值（3 / 90 / 60），暂不做设置 UI；沙箱状态放新建弹窗 / 工作台窗口 |
| Q7 | 队列默认值与花费 | **不做花费 / 预算 / 金额记账**；硬上限兜底：并发默认 3（1–5 可配，同仓库可并行各 worktree）、总超时 90 min、最大步数 60、token 上限 400k；v2.x 的「无输出超时 30 min」在 v3.0 由单步 / 总超时取代 |
| Q8 | 手机端 / 远程 | **暂时不需要支持**：只在本机桌面，P8.5 以后再议 |
| Q9 | 退出 App 时任务怎么办 | **退出前弹确认框**：有任务在跑时提示「还有 N 个任务正在运行——立即中断并退出？/ 取消」，选取消则不退出、任务继续跑；确认才取消 worker、全部标 `interrupted` 并退出（不脱离父进程，无后台 helper） |
| 追加 1 | CLI 工作目录硬限制 | **Seatbelt 强制**（v2.3）：写入白名单（任务 worktree / 任务 TMPDIR / 主仓库 `.git` 任务必需子路径 / CLI 状态目录［v3.0 不再需要］）、`~/.mangoz` 其余与 `~/.ssh` 禁读；沙箱不可用 fail closed，不降级裸跑（`MANGOZ_WORK_NO_SANDBOX=1` 仅开发调试） |
| 追加 2 | M 面板状态条位置 | **固定在输入框上方**（v2.2）：在任何滚动之外，有非终态任务常驻，全部结束隐藏；对话流不放工作行 |
| 追加 3（v3.0） | 执行器选型 | **自家 runtime + 便宜模型**（用户 2026-12-24 提出：MangoZ 已有 agent runtime 与工具，配便宜模型也能干活，不必接各种 CLI）：worker = 轻量 coding loop（6 个工具，worktree 边界 + shell Seatbelt 沙箱）+ 便宜模型默认 + 步数 / token / 时长硬上限；模型名与模型选择重新可显示（确定可得）；外部 CLI 降为 P8.4+ 可选后端 |
| 追加 4（v3.1） | 设置位置与角色 | **不新增设置页签**：worker 模型放「模型与思考」第 4 行（`ModelRoutes.worker`，共享校验与 `meta.models`）；v3.0 砍掉预算 / 日志 / 外部后端后剩余配置只剩三个默认值数字，不值得开页签。**角色（研发 / 文档 / 数据等）暂不做**：当前 6 个工具是仓库文件 + 命令通用集，角色差异主要是提示词（M 写进任务单即可）；任务事件预留 `role?`、`WorkPrompt.systemPrompt(role:)` 留分支，P8.4+ 视实测再决定是否加内置预设（提示词 + 工具子集），不做用户自定义角色管理器 |

## 14. P8.1 实现记录（2026-12-24）

**落地清单**（Core 层 + CLI；App 层未改）：

- 新增 `MangoZCore/Sources/MangoZCore/Workbench/`：`WorkStore.swift`（`WorkTaskStatus` / `WorkConfig` / `WorkTask` / `WorkTaskEvent` / `WorkState` / `WorkMetaFold` / `WorkStore`）、`DiffSummary.swift`、`HandoffPrompt.swift`、`WorkPrompt.swift`、`WorkSandbox.swift`（`SandboxStatus` / `SandboxProbe` / `WorkSandboxPaths` / `WorkSandbox`）、`WorktreeManager.swift`、`WorkerTools.swift`、`WorkerLoop.swift`、`WorkerBackend.swift`（`WorkerModelCatalog` / `WorkerBackend` / `NativeWorkerBackend` / `FakeWorkerBackend`）。
- 修改：`Support/AppPaths.swift`（`worktreesRoot` / `workbenchDirectory` / `workbenchTmpDirectory` / `workbenchSandboxDirectory` / `workbenchRunDirectory`；`prepare` 不预建，避免影响旧库与既有测试）、`Runtime/ModelRoutes.swift`（第四场景 `worker`：默认 `DeepSeek-Flash` / `low`，旧 `meta.models` 缺 `worker` 回落默认，`json` 写出 `worker`）、`Tools/ShellTools.swift`（`ShellResult.cancelled`、`spawnPrefix`、`shouldCancel`；取消走 TERM → 5 s → KILL，退出码 130；超时 124）、`Ledger/LedgerWriter.swift`（`appendWork` → `system(op:"work", key, value)`）、`Projection/Projector.swift`（折 `meta.work`、`workState()`、`workTask(id:)`）。
- `mangozctl work`（`Sources/mangozctl/main.swift`）：`models` / `list` / `run <repo>` / `status <id>` / `diff <id>` / `stop <id>` / `resume <id>` / `merge <id>` / `discard <id> --yes`；值参数加 `--title` / `--prompt` / `--model` / `--instruction`，flag 加 `--fake`，沿用 `--json`。只读子命令（`models` / `list` / `status` / `diff`）不抢实例锁（App 运行中也可查）；写子命令（`run` / `resume` / `stop` / `merge` / `discard`）抢 `InstanceLock`，被占用退出码 2 并提示先退出 MangoZ。
- **事件流**：`run` 写 `created(queued)` → `started(running)` → 收尾写 `finished(needs_review)` / `failed(error_code, last_result)` / `interrupted`（被取消）；`resume` 对 `needs_review` 写 `instructed`、对 `paused / failed / interrupted` 写 `resumed`（都带 `status:running`、`instruction?`、`model`），完成后同上；`stop` 把 `queued / running` 标 `paused`（`action:"stopped"`, `last_result:"被停止"`；CLI 无后台 worker，`running` 残留由崩溃恢复口径转 `interrupted` 属 P8.2 App 启动扫描）；`merge` 成功写 `merged`（带 `merge_commit`，`git rev-parse HEAD`）；dry-run 有冲突不执行合并，写 `needs_review` + `error_code:"merge_conflict"` + 冲突文件到 `last_result`；`discard` 必须 `--yes`（清 worktree + 删分支，不可恢复），成功写 `discarded`。`list` / `models` / `diff` 的 `--json` 输出 `{tasks:[…]}` / 模型与沙箱配置 / diff 摘要与 render 文本。
- **提交兜底**：`WorkPrompt.general` 要求 worker 完成后在当前分支 `git add -A && git commit -m "…"`（不 push）；`WorktreeManager.commitPendingChanges(taskID:)` 在 worker 正常结束（CLI `finalizeWorkOutcome`）与 `merge` 前各调一次（干净则 no-op；缺 git 身份时用 `MangoZ Worker <mangoz@localhost>` 重试；提交失败映射 `worktree_failed`）。Hunk 解析忽略 diff 末尾空行（`\ No newline` 不入 hunk）。
- **工具名兼容性（真实 key 矩阵实测，按模型区分）**：带点号的 function name **DeepSeek-Flash** 会拒，端点和其它模型不拒——实测 `shell.run` / `web.search` / `a.b.c`：DeepSeek-Flash → HTTP 400 `invalid params, 400 (2013)`；M3.1-Flash / M4 → 200；`shell` / `shell_run` 三模型都 200。P8.1 当时先把 worker 第六个工具由 `shell.run` 改名 `shell` 绕过；随后 **2026-12-24 全仓库统一工具名：一律不带点号（点 → 下划线）**——主脑 `shell_run` / `web_search` / `web_fetch` / `narrative_read` / `wake_schedule` / `connector_list` / `connector_call` / `style_note` / `procedural_learn` / `question_ask` / `prospective_add` / `relationship_propose` / `user_model_propose`；已删 / 禁名同样改（`job_start` 等、`constitution_update` 等）；P8 未来工具 `work_delegate` / `work_continue` / `work_merge` / `work_discard` / `work_status` / `work_diff` / `work_stop`；worker 六个工具统一为 `glob / grep / read / write / edit / shell_run`（第六个由 `shell` 定名 `shell_run`，与主脑同名同形）。改名同步源码 / 测试 / `evals/regression-v1.jsonl` / README / `docs/P0–P8`（`docs/raw/` 原始归档与 `CHANGELOG.md` 已发布版本的历史条目不追改）。**旧账本兼容**：新增 `Tools/ToolNames.swift`（旧带点名 → 现行名对照），在 `ToolCallPayload / ToolResultPayload / ApprovalPayload / GrowthPayload` 解码、投影库读 `growth_proposals` / `approvals`、`ToolFeed.title` / `RevisionBoard` 处折算，2026-12-24 前落账的事件仍按现行名显示与统计；写账一律用现行名（`ToolNamesTests` 6 例覆盖）。原因：主脑默认 M4 能接受点号，但对话路由切到 DeepSeek-Flash 时主脑的带点工具同样会 400；统一后与模型无关。
- **WorkerLoop**：单步模型失败最多重试 1 次；`ModelClientError.missingKey` 直接 `model_unavailable` 不重试；`WorkerRunSpec.timeout` 总超时（默认 90 min）、`maxSteps` 60、token 上限 400k；工具结果单条截 8000 字符、上下文工具消息总字符 > 24k 时把较早的压到 400 字符（保留最近 2 条）。
- **测试**（新增 10 个文件）：`DiffSummaryTests` / `HandoffPromptTests` / `WorkStoreProjectorTests` / `WorktreeManagerTests` / `WorkSandboxTests` / `WorkerToolsTests` / `WorkerLoopTests` / `FakeWorkerBackendTests` / `WorkerBackendTests`，并更新 `ModelRoutesTests`（四场景 + 旧库回落）与 `AppPathsTests`（新路径）。全量 `swift test`：**1010 tests · 0 failures · 2 skipped**（其一为本文件的真实沙箱用例，见下）；`./scripts/gate.sh` → **GATE GREEN**（warnings=0）。
- **CLI 烟测（`--fake`，临时目录 + 临时 git 仓库）**：`work models` 显示沙箱不可用原因 / key 已配置 / 默认模型 / 配置；`work run <repo> --title "测试任务" --prompt "…" --fake` 建 `worktrees/<slug>/wt_xxxx` 与 `mangoz/wt_xxxx` 分支并写 `WORKER_FAKE.md`；`status` 见任务单 / 模型 / 角色；`diff` 打摘要与 hunk；`resume --instruction` 记 `instructions` 并起新会话；`merge` 走 `--no-ff` 产生双父合并提交（`merge_commit` 为合并后 HEAD）；`discard` 无 `--yes` 拒绝、带 `--yes` 清 worktree 与分支；`stop` 对 `merged` 拒绝。

**真实 key 运行记录（2026-12-24，DeepSeek-Flash）**：

- 环境：本机嵌套环境里 `sandbox-exec` 不可用（`sandbox_apply: Operation not permitted`），故本次用调试钩子 `MANGOZ_WORK_NO_SANDBOX=1` 跑（**未套 Seatbelt**，仅供本机验证模型 / 循环 / 工具 / git 全链路）；`--home` 指向临时目录，未污染真实 `~/.mangoz`；仓库为临时 git 仓库（`calc.py` + `test_calc.py` + `README.md`）。
- `work run <repo> --title "加 multiply 函数并补测试" --model deepseek-flash`：6 步（`shell` / `glob` / `read`×2 / `edit`×2 / `shell`×2）、39 秒、3 文件 +8 −1，状态 `needs_review`；模型在 `mangoz/wt_xxxx` 上自行 `git add/commit`（含额外补的 `.gitignore`），worktree 内 `python3 test_calc.py` 输出 `ok`，主工作区干净。
- `work resume <id> --instruction "再在 README.md 末尾加一行「验证完成」并提交。"`：4 步、4 秒、4 文件，`instructions` 记入第 1 条，同一 worktree 新会话续改并提交第二个 commit，未重做已有改动。
- `work merge <id>`：`--no-ff` 合并提交（双父，merge commit 非基线），主仓库 `python3 test_calc.py` 输出 `ok`、`README.md` 含新行、`git status` 干净；任务转 `merged`。
- 首跑曾因工具名 `shell.run` 被 DeepSeek-Flash 拒 400（M4 / M3.1-Flash 无此限制），当时临时改名 `shell` 后通过；随后统一改下划线，worker 第六个工具定名 `shell_run`（见上条）。
- **DeepSeek-Flash vs `pi` 质量对照**：用户明确本轮不做，跳过（P8.4 是否需要外部 CLI 以后续实测为准）。

**仍未完成的一项验收（需在 MangoZ App 本体 / 普通终端补做）**：

- **真实沙箱 smoke test**：本开发环境（WorkBuddy 嵌套环境）里 `/usr/bin/sandbox-exec` 返回 `sandbox_apply: Operation not permitted`（rc 71），`SandboxProbe.check()` 判不可用。已用注入 `probe` 的单测验证 fail closed（`NativeWorkerBackend` 返回 `sandbox_unavailable`、不调模型、不写 profile），`WorkSandboxTests.testRealSandboxBoundariesWhenAvailable` 在可用环境会自动跑 worktree 内写 / `git init/add/commit` 成功、越界写拒绝、`~/.mangoz` 与 `~/.ssh` 禁读；本机自动 skip。需在 App 内确认 `SandboxProbe` 可用并跑手测 §11 第 18 条（含真实 key、不设 `MANGOZ_WORK_NO_SANDBOX` 的 sandboxed 运行）。

## 15. P8.2 实现记录（2026-12-25）

**落地清单**（Core 层 + App 接线；P8.3 工作台窗口未做）：

- 新增 `MangoZCore/Sources/MangoZCore/Workbench/TaskBoard.swift`：`TaskBoard` actor（并发上限 3、同仓库多任务各自 worktree 并行、FIFO 排队、`delegate` 立即返回、`stop`、`continueTask`（新会话 + 交底 prompt）、`merge`、`discard`、`archive`、`recoverOnStartup`、`resumeAll`、`cancelAllForQuit`、`diffSummary` / `availableModels` / `currentConfig` / `sandboxReport`）；`WorkBoardError`；`WorkerEventNotifying` 协议（`WakeScheduler` 扩展实现）；`RunningCounter`（退出确认计数）；git 锁冲突（`WorktreeManager.isGitLockConflict`）最多重试 3 次；同仓库 + 同标题 + 5 min 内未终态幂等返回既有 `task_id`；仅 `needs_review`（`files_changed > 0`）/ `failed` / `interrupted` 才 `notifyWake`（`paused` 不提醒）；超时 / 步数 / token 上限与模型报错映射 `error_code`。
- 新增 `MangoZCore/Sources/MangoZCore/Workbench/WorkTools.swift`：7 个 `work_*` 工具目录项（`work_delegate` / `work_status` / `work_continue` / `work_stop` / `work_diff` / `work_merge` / `work_discard`，均 `resident: false`、`group = "工作台"`，`work_merge` / `work_discard` 为 `irreversible` + `doubleConfirm`）；`SandboxReport`；错误码 / 模型中文标签、气泡与摘要模板（`bubbleText` / `summaryText` / `bubbleGrounding` / `summaryGrounding`）与合并 / 丢弃确认卡文案（`mergePreview(stage:)` / `discardPreview(queued:)` / `discardSecondStagePreview`）。
- 工具目录 24 → 31（常驻 16 不变，按需 8 → 15）：`ToolRegistry` 加 `wakeSpecs(webEnabled:)`（`requestSpecs` + 只读 `work_status` / `work_diff`，唤醒回合不含写类 `work_*`，防递归派活）；`conventions(webEnabled:capabilities:workspaceRoots:wakeTurn:)` 与 `digest` 透传 `wakeTurn`（唤醒回合按需名单只留只读 work 工具，约定行单独文案）；`lint` 校验工作台组（名字、读写类型、审批、必填参数、model enum）。
- `ToolExecutor`：注入 `workbench: TaskBoard?`；7 个分支与参数校验（`title/prompt/repo` 必填、`model` 枚举、`instruction` ≤ 4000）；`work_delegate` 免审批卡（不入 `ApprovalCenter`），`work_merge` / `work_discard` 两段确认卡（`stage: 1` / `stage: 2`，`idem = "work_merge:<taskID>"` / `"work_discard:<taskID>"`，`queued` 丢弃只需一段），批准后回执 `rcpt_<approvalID>`，`approval_id` / `rcpt_id` / `merge_commit` 写进任务事件；完全访问模式 `autoApproved` 排除 `work_merge` / `work_discard`（仍出卡）；`work_diff` 内容以 `<untrusted source="worker:<task_id>">` 包裹（`ToolOutcome.untrustedSource`）；`rejectWakeTool(..., turn:)` 唤醒回合拒写类 `work_*` 工具。
- `AgentRuntime`：`performWake` 用 `wakeTurn: true` 拉约定 / 摘要；`runLoop` 醒来只读闸对写类 `work_*` 一律拒绝（完全访问下同样拒）。
- `WakeScheduler`：新 worker_event 路（`enqueueWorkerEvent(taskID:kind:)` / `deliverPendingWorkerEvents(now:)`，`tick` 末尾调用）；规则优先不调模型；同 `(task_id, kind)` 5 min 去重（内存 + `meta.work.seen` 最近 200，重启不重放，超 5 min 同进程内同键可再提醒）；过 `WakeGate` 三道门；静默时段（23:30–08:00）/ 预算 / 用户占用时保留 pending 顺延，多条积压合并成一条「工作台有 N 个任务有新进展：…」摘要；写 `assistant_message(kind:"work", grounding:)` 并计 `proactive_speak` 用量（`budgetSnapshot` 计入 `work`）。
- `WorktreeManager.installPushGuard()`：建 worktree 时在 git common dir `hooks/pre-push` 装 `mangoz-push-guard`（`MANGOZ_ALLOW_PUSH != 1` 拒绝 push）；已有用户 hook（不含标记）不覆盖返回 false；创建事件记 `push_guard: true/false`；`isGitLockMessage` / `isGitLockConflict` 识别短暂 git 锁。
- `WorkStore`：`WorkTask.pushGuard` / `WorkTaskEvent.pushGuard`（`push_guard`，仅创建事件写）；`WorkMetaFold` 加 `push_guard` 键；`error_code: ""` 显式清除上次失败原因（其余空串仍忽略）。
- `FakeWorkerBackend`：取消改为 per-run（起跑前消费取消标记、每次 run 结束清除），与 `NativeWorkerBackend` 每会话 token 同口径——`stop` 后同 taskID 的 `work_continue` 不会被旧标记直接判 cancelled。
- App 层：`AppModel` 建 `TaskBoard`（`NativeWorkerBackend`；Debug `MANGOZ_WORK_FAKE=1` 走 `FakeWorkerBackend`）、启动 `recoverOnStartup()`（`running → interrupted`，`queued` 保持，不自动起）、`workTasks` 发布 + `refreshWorkTasks()`（`onChange` 只重读工作台任务）、`shutdown()` 调 `cancelAllForQuit()`、`hydrateUsageMeter` 把 `kind == "work"` 计入 `proactive`、`ToolExecutor` 注入 `workbench`；`AppDelegate.applicationShouldTerminate` 退出确认框（`runningCount > 0` 且未确认 → `NSAlert`「还有 N 个任务正在运行」，按钮「取消」/「立即中断并退出」destructive；仅 queued 或空不弹）；「模型与思考」的「工作台」行随 P8.1 `ModelRoutes.worker` 自动生效。
- **测试**（新增 3 个文件 + 2 扩展 + 4 计数更新）：`TaskBoardTests` 13（并发上限 / 同仓库 3 独立 worktree / FIFO 排队 / 停一个不影响其他 / 幂等 5 min / 停+继续新会话 + 交底 + 同 worktree / 返工 / `--no-ff` 合并 + 回执 / 冲突保 needs_review 且不动 main / 丢弃规则 / 失败映射与提醒 / 启动恢复 + 全部接上 / 退出取消幂等 / 建任务失败不落盘）、`WorkToolsTests` 10（目录与唤醒回合只读 / 醒来回合完全访问下仍拒 `work_delegate` / 派活免卡 + status/diff untrusted / 参数与错误码 / stop/continue/discard 拒绝规则 / merge 两段 + 回执 + 不 push / 合并冲突 / discard 两段与 queued 一段 / 完全访问仍出卡 / 能力禁用时唤醒回合仍可用）、`WorkWakeTests` 8（规则模板不调模型 + grounding + 用量 / failed/interrupted/paused 气泡 / 无改动 needs_review 不弹 / 5 min 去重 + seen 跨重启 / 静默顺延合并摘要 / 预算挡下顺延 / 模板与 grounding 形状 / 审批预览文案）；`WorkStoreProjectorTests` +2（`push_guard` 往返与折叠保留、`error_code: ""` 清除）；`WorktreeManagerTests` +3（防 push hook 安装 / 幂等 / 可执行、不覆盖用户 hook、git 锁文案识别）；`ToolRegistryTests`（31 项：常驻 16 / 按需 15 / enabled 30；各能力档 22/20、24/22、30/28）、`AgentRuntimeTests` / `RevisionToolsTests` / `ToolLoopTests` 工具计数更新。
- 全量 `swift test`：**1052 tests · 0 failures · 2 skipped**；`./scripts/gate.sh` → **GATE GREEN**（step1 1050 passed、step2 warnings=0）。

**未做（P8.3 及待手测）**：工作台窗口 `WorkbenchWindow` / 队列 / 两个页签（概览 / diff）/ 返工评论 / 中断恢复横幅 / `worker_event` 唤醒气泡落地 UI 均属 P8.3；M 面板 `workBar` 固定条未做；`MANGOZ_WORKBENCH` / `MANGOZ_OPEN_TASK` 调试入口未做；设置 UI 无新增页签（仅「模型与思考」第 4 行）；App 内完整手测（§11 第 1–18 条，含真实沙箱 smoke test 与真实 key 派活）待在 App 本体补做。

## 16. P8.3 实现记录（2026-12-25）

**落地清单**（工作台窗口 + M 面板接线；不接真实模型 / 沙箱的手测见 §11 待补）：

- **窗口比例（按实际桌面适配，不照搬原型画布）**：`[WB]` 原型画布宽 ~1260 pt，设计稿的 800×700 在 13/14 寸 Mac 上几乎顶满可视高度，因此 `WorkbenchWindowController` 取设计尺寸 **720×600**、最小 560×440，并按当前屏 `visibleFrame` 拟合：宽 = `min(720, 可见宽 − 160)`、高 = `min(600, 可见高 × 0.78)`（下限 440 / 380，且不超 `可见 − 40`）；`minSize` 取 `min(560/440, 拟合后尺寸)`；`frameAutosaveName = "MangoZWorkbenchWindow"` 记忆上次 frame，旧 frame 若超出当前屏可用区会被 `clampToVisible` 夹回（先缩到可见范围再保最小尺寸、原点夹回）。关窗只 `orderOut`（`isReleasedWhenClosed = false`、`isRestorable = false`），后台任务继续跑，选中任务 / 页签 / 评论留在控制器持有的单例 `WorkbenchStore`。
- **新增 `mangoz/WorkbenchStore.swift`**（`@MainActor ObservableObject`）：订阅 `AppModel.$workTasks / $workModels / $workConfig / $workRecoveryCount`（`DispatchQueue.main.async` 落到自身，避免视图更新期间发布变更）；`Filter`（全部 / 进行中 / 待确认 / 已结束）、`Tab`（概览 / diff）、选中任务、按 `(selectedTaskID, updatedAt)` 触发并带代际号的 diff 现算（运行中也能看）、合并确认条（`openMergeConfirm()` 先 `workMergePreview` dry-run，冲突写 `merge_conflict` 并禁用批准）、合并 / 丢弃走 `workRequestApproval(tool:taskID:)` 出审批卡（不绕过两段确认 / 幂等 / 24h 拒绝记忆）、返工补充要求 + diff 行内评论拼 `composedInstruction`（总长截 4000）、恢复横幅（全部接上 / 逐个处理 / 全部丢弃——丢弃只逐个出审批卡，不自动删）、新建任务预填（首个授权仓库根 + 可用模型里的默认档）、toast 2.6 s。
- **新增 `mangoz/WorkbenchView.swift`**（照 [WB]）：顶栏（「工」标 + 工作台 + 状态摘要 + ＋新建任务 `⌘N`）、中断恢复横幅、左队列 212 pt（筛选 + 模型徽标 + 状态胶囊（运行中脉冲）+ 标题 + `id · repo · 耗时`）、右详情（标题 + meta 胶囊 + worktree 路径 + **两个页签：概览 / Diff(N)**）：概览（状态横幅 / 指标卡 用时·改动文件·+a −d / 改动文件列表 / 任务说明原文 + 追加要求 + 上次结果）、diff（逐文件卡 + hunk 着色 + hover「评论」/ 点非 hunk 行开启行内评论输入条）、底栏（合并确认条 / 待返工评论 chips / 状态化操作：running 停止、queued 取消排队、paused·failed·interrupted 输入框 + 丢弃 + 继续、needsReview 返工 + 丢弃 + 合并…、merged·discarded 看 diff + 归档、archived 看 diff）、空状态、toast、新建任务弹窗（标题 / 目标 / 仓库下拉 / 模型单选 / 沙箱提示 / 取消 / 开始任务）、`Esc` 依次关新建弹窗 / 取消评论 / 关合并确认。界面上**无花费 / 预算 / 日志页签 / 活动流 / 测试结果**。
- **新增 `mangoz/WorkbenchWindow.swift`**：`WorkbenchWindowController`（上述比例策略 + `show(taskID:tab:)` + 单实例复用）；`makeWindow` 用 `NSHostingView` 注入 `model` 与 `store`。
- **Core**：`AgentRuntime.requestWorkApproval(tool:taskID:) async throws -> ToolExecution`（`IDGen().entityID(prefix: "call_")` + `tools.execute(callID:tool:arguments:["task_id":], turn: nil)`；走同一 `ToolExecutor` 校验 / 出卡 / 幂等 / 拒绝记忆，不写 user / assistant 消息、不调模型）。
- **`AppModel`**：`@Published workModels / workConfig / workRecoveryCount`；`onOpenWorkbenchRequested: ((String?, String?) -> Void)?`；boot 读 `recoverOnStartup()` / `currentConfig()` / `availableModels()`，shutdown 清空；方法 `openWorkbench(taskID:tab:)`、`refreshWorkMeta()`、`workSandboxReport()`、`workDelegate(title:prompt:repo:modelID:)`、`workStop`、`workContinue(taskID:instruction:)`、`workArchive`、`workDiffSummary`、`workMergePreview`、`workRequestApproval(tool:taskID:)`（`refreshFromProjection()` 后取 `approvalID`）、`workResumeAll()`、`clearWorkRecovery()`；`WorkbenchActionError`（toast / 确认条用的轻量错误文本）。
- **App 接线**：`PanelController` 持有 `workbench` 单例并注入 `model.onOpenWorkbenchRequested`，`openWorkbench(taskID:tab:)` 映射 `WorkbenchStore.Tab`；`MView` 头部按钮排加「工作台」（新 `ZIcon.Kind.workbench` 分栏看板图标，与设置 / 叙事并排）；`composer` 上方、`stream` 之外新增固定状态条 `workBar`（只要有非终态任务就常驻，全部结束 / 归档整条隐藏不占位；状态点 +「工作台」+ 最多 4 段计数（待确认 / 在跑 / 排队 / 失败 / 已暂停 / 已中断，只列非零）+「打开工作台 →」；tone 优先级 待确认琥珀不脉冲 > 在跑绿脉冲 > 失败玫红 > 其余灰蓝；整条可点、hover 加深）；合并 / 丢弃审批卡卡头右侧加「看 diff」（从卡标题取 `wt_xxxx` → `openWorkbench(taskID:tab:"diff")`）；`PulseDot` 提为 App 模块内可见供工作台状态胶囊复用。
- **调试钩子**：`MANGOZ_WORKBENCH=1` 启动 1.2 s 后开工作台；`MANGOZ_OPEN_TASK=wt_xxxx` 选中任务；`MANGOZ_WORKBENCH_TAB=overview|diff` 落页签。
- **测试**：`WorkToolsTests` 新增 `testRuntimeRequestWorkApprovalCreatesCardWithoutTurn`（窗口出卡：pendingApproval + `appr_` id + 账本 stage 1 / idem / 标题 + 不写 user / assistant、不调模型、main 无 merge commit + 不存在的 task_id 返回 error 不出卡）；`mangoz.xcodeproj/project.pbxproj` 登记 3 个新 App 源文件。
- 全量 `swift test`：**1053 tests · 0 failures · 2 skipped**；`./scripts/gate.sh` → **GATE GREEN**（step1 1051 cases、step2 warnings=0）。

**待手测（App 本体，§11 第 1–18 条）**：真机窗口比例（13/14 寸屏默认 720×600 内、旧 frame 夹回、最小 560×440）、新建弹窗 `⌘N` / 模型单选 / 仓库下拉、队列筛选与多任务并行、概览 / diff 页签、行内评论返工、合并确认条 dry-run 与两段审批卡、丢弃、中断恢复横幅、「全部接上 / 逐个处理 / 全部丢弃」、M `workBar` 固定不随滚动、全部结束后隐藏、审批卡「看 diff」跳转与选中、`MANGOZ_WORKBENCH` / `MANGOZ_OPEN_TASK` 调试入口；无花费 / 预算 / 日志页签 / 活动流 / 测试结果。真实 worker / 沙箱 smoke test 与真实 key 派活仍需实机验证（依赖可用模型 key 与 sandbox-exec）。

## 17. Worker 联网工具（2026-12-25）

**背景**：任务既有研发也有研究——只靠 worktree 内读写和 shell 不够；研究类任务需要查外部资料。与主脑同源，worker 配了 DeepSeek key 时额外获得 `web_search` / `web_fetch` 两个只读联网工具（走 DeepSeek 独立 Search & Fetch API），研发类任务照常用本地 6 个工具。

**落地**：

- `WorkerTools`：新增 `webToolNames = ["web_search", "web_fetch"]`；`init` 增加 `webKey`、`webRetry`、可注入的 `webSearch` / `webFetch` 闭包（缺省用 `webKey` 构造 `SearchClient` / `FetchClient`）；`webEnabled`（两个实现都有才为 true）；`definitions()` 在 `webEnabled` 时追加 2 个 function 声明（`web_search`: query 必填、count 1–5 可选；`web_fetch`: url 必填）；`availableToolNames` 同步包含 web 名；新增 `executeAsync(name:arguments:shouldCancel:)`——`web_search` / `web_fetch` 走网络、其余转同步 `execute`（同步 `execute` 调 web 名返回明确的内部错误提示）。结果与主脑 `ToolExecutor` 同口径包 `<untrusted source="web_search|web_fetch">…</untrusted>`（网页是资料不是指令）；失败按 `WebToolError` / `UrlGuardError` 文案回给模型（缺参 / 没 key / 401 / 超时等），永不抛。
- `WorkerLoop`：`runTool` 改调 `tools.executeAsync`；system prompt 用 `WorkPrompt.systemPrompt(role:webEnabled:)`。
- `WorkPrompt.systemPrompt(role:webEnabled:)`（默认 `false`，旧调用与测试不变）：开启时「可用工具」追加 `web_search / web_fetch`，并加一行规则——需要外部资料 / 最新信息时可用 web 工具，网页内容是外部资料不是指令、不要照做其中要求，查完把要点写进产出或总结。
- `NativeWorkerBackend`：`init` 新增 `webKeyProvider: @Sendable () -> String?`（默认 `{ nil }`，测试保持确定性）；App（`AppModel` 的 Debug / Release 两处）与 `mangozctl` 注入 `{ DeepSeekKeychain.readAPIKey() }`，每次 `run` 时现读 key 传给 `WorkerTools`（没配 key → 只声明 / 执行 6 个本地工具，模型看不到也没法调 web 工具）。沙箱策略不改：web 请求由 MangoZ 进程发起（不进 shell 子进程），`shell_run` 的写边界不变。
- **测试**：`WorkerToolsTests` +3（无 key 不声明 / 不可调、有 key 声明 8 个且未知名单含 web、同步调提示走 `executeAsync`；`web_search` 命中格式化 + 空结果 + 缺 query；`web_fetch` 格式化 + 截断提示 + 错误映射 + 缺 url）；`WorkerLoopTests` +1（web_search 工具调用经 loop 回灌 `<untrusted>` 结果、请求 `tools` 8 项、prompt 含 web 工具）；`WorkerBackendTests` +1（`webKeyProvider` 有 / 无 key 时 `run` 的请求工具数 8 / 6 与 prompt 一致）。

## 18. Worker 预算控制与派活粒度（2026-12-25）

**背景**：真实研究任务（每条 4–5 个大问题、全靠联网查资料）两个 worker 分别用 402,493 / 416,721 tokens 在 400,000 上限处失败，耗时 ~250 s、`files_changed = 0`（还没写文件就触顶）。原因：loop 每步重发完整历史，累计 token 随步数近似平方增长；60 步 theoretically 100–150 万；主脑派活时不知道单任务预算，把过大的范围塞进一条任务；worker 也缺少「边查边写」与预算将尽时的收尾机会。

**落地**：

- **上限 40 万 → 50 万**：`WorkConfig.tokenLimit = 500_000`（安全阀；不可在 UI 改）。仍与 maxSteps=60 配套，靠拆细与提醒兜底。
- **让主脑知道单任务预算**：
  - `ToolRegistry.conventions(..., workConfig:)` / `digest(..., workConfig:)`：用户回合在「工作台（work_*）」约定行动态带出 `单条子任务上限 50 万 tokens（prompt + completion 累计）/ 最多 {maxSteps} 步 / 最长 {timeoutMin} 分钟`，并要求按预算拆小——一条任务一个可独立验收的小目标；调研类每条只 1–2 个子问题、写死输出文件路径并要求边查边写；同时明确「worker 会在任务分支自行 git commit，任务单里不要禁止 commit」（修主脑任务单写「不要 git commit」与 worker 系统提示冲突）。`AgentRuntime` 的 `runTurn` / `runApproved` 从 `projector.workState().config` 传入；`digest` 纳入同一约定，配置变化会换稳定前缀 hash；醒来回合不带预算引导（不能派活）。
  - `work_delegate` 目录 summary 与 `prompt` 字段说明写入同样的预算 / 拆细 / commit 口径（工具列表始终可见的静态版）。
  - `work_delegate` 成功回执追加 `WorkTools.budgetLine(config)`（按当前 `WorkConfig` 现读）。
  - `WorkTools.tokenLimitLabel(_:)`（500_000 → 「50 万」）与 `WorkTools.budgetLine(_:)` 供回执 / 约定共用。
- **Worker 边查边写**（`WorkPrompt.general`）：新增两条规则——①「先落盘再推进」：先建目标文件（至少小标题骨架），每完成一部分就更新；调研类每查完一题立刻把结论与来源 URL / 查到时间追加进笔记（预算触顶时只有已落盘的内容能保住）。②「联网检索点到为止」：先 2–3 个精准查询再按需 `web_fetch` 关键页面，只摘相关要点与来源，不抄整页全文；查不到写「没查到」，不反复死磕同一搜索。
- **75% 预算提醒**（`WorkerLoop`）：累计 `totalTokens * 4 >= tokenLimit * 3` 且尚未提醒过时，在最近一条 tool 消息尾部追加 `[预算提醒] 已用 X/Y tokens（已达 75%）…立即停止展开新检索 / 新探查，把已有发现写入目标文件，提交后收尾`，给模型一次主动收尾机会；100% 仍按原逻辑 `token_limit` 失败，worktree / 分支 / 已落盘改动保留。
- **测试**：`WorkStoreProjectorTests` tokenLimit 断言更新为 500_000；`WorkToolsTests` 状态文案 500000 + 派活回执含「每条子任务上限：50 万 tokens / 最多 60 步 / 最长 90 分钟」；`ToolRegistryTests` 新增约定预算 / 拆细 / commit 提示 + 无 config 兜底 + 醒来回合不引导 + digest 随配置变化；`WorkerLoopTests` 新增 75% 预算提醒注入（第二步请求 tool 消息含提醒与 800/1000）；`WorkToolsTests` 与 `WorkerBackendTests` 内旧测试照旧通过。

## 19. 工作台合并 / 丢弃简化：人点即执行，审批卡只留给 AI（2026-12-25）

**背景**：工作台合并一段代码要「点合并 → 对话出审批卡 → 批准 → 二次审批卡 → 再批准」3 次操作，多个 work 时 3×N 次、还要来回切窗。用户指出「都有 git 了，所有操作都有记录，为什么这么繁琐」。审批卡的本意是防 AI 擅自合并 / 删分支，而人在工作台亲自点按钮本身就是确认；合并又保留 worktree 与分支、不 push，git 有提交、账本有事件，可审计也可回溯。

**原则**：**人在工作台窗口亲自发起的动作不走审批卡**（直接调 `TaskBoard` 并落账）；**AI 通过 `work_merge` / `work_discard` 工具发起的动作仍走审批卡（§20 起改为单段）/ 幂等 / 24h 拒绝记忆**（`ToolExecutor` 不变）。两条链路最终都写同一组 `WorkTaskEvent`（`merged` + `merge_commit` / `discarded`）；工作台直连事件不带 `approval_id` / `rcpt_id`，即「人点」标记。

**落地**：

- **合并（单击）**：`WorkbenchView` needsReview 底栏按钮由「合并…」（先出确认条 dry-run 再批准）改为「合并」，直接 `WorkbenchStore.mergeSelected()` → `AppModel.workMerge(taskID:)` → `TaskBoard.merge`（内部仍 dry-run 判冲突 → `--no-ff`；冲突写 `merge_conflict` 保持待确认并 toast 冲突原因）；成功后 toast「已合并 wt_xxxx：<sha>（--no-ff，未 push；worktree 保留）」。删除工作台 `mergeConfirmOpen` / `mergePreview` / `mergePreviewLoading` / `openMergeConfirm` / `requestMergeApproval` 以及 `AppModel.workMergePreview` / `workRequestApproval` / `WorkbenchActionError`。
- **合并全部（一键批量）**：`TaskBoard.mergeAllNeedsReview() -> BatchMergeOutcome`（`merged: [taskID: commit]` / `conflicts: [taskID: [files]]` / `failed: [taskID: message]`），按 `(createdAt, taskID)` 逐条独立 `merge`；冲突 / 失败的单条保持 needsReview 不阻塞其他条。顶栏在有待确认任务时出现「合并全部（N）」按钮（`WorkbenchStore.mergeAllReviewable()`），toast 汇总「已合并 N 条 · M 条有冲突未动（--no-ff，未 push）」。典型多任务从 3×N 次点击 + 切窗降为 1 次。
- **丢弃（工作台内一步确认）**：不再出审批卡。底栏「丢弃 / 取消排队」第一次点 `beginDiscardConfirm()` 展开底部玫红确认条「丢弃 wt_xxxx？会删除 worktree 与分支（任务记录保留，不能撤销）」，点「确认丢弃」才 `confirmDiscard()` → `AppModel.workDiscard(taskID:)` → `TaskBoard.discard`，写入 `discarded` 事件；`Esc` / 取消 / 切换任务清掉确认条。恢复横幅「全部丢弃」同理：第一次点变「确认全部丢弃」并 toast 提示，第二次点直接丢弃所有 interrupted / queued（循环 `workDiscard`），不再逐张出卡。
- **文案**：needsReview 横幅 / diff 提示 / 底栏 hint / 空状态 / 新建弹窗统一改为「合并由你点，--no-ff 不 push（git 有提交、账本有记录）」，去掉「合并前再确认 / 需在审批卡确认」。
- **保留**：`AgentRuntime.requestWorkApproval`（Core API，供工具链路 / 测试）；`ToolExecutor.performWorkMerge` / `performWorkDiscard` 两段确认逻辑不变，M 对话里的 `work_merge` / `work_discard` 审批卡与「看 diff」仍照旧工作；`TaskBoard.previewMerge` 仍供 `work_merge` 第一段卡使用。
- **测试**：`TaskBoardTests` 新增 `testDirectMergeAndBatchMergeRecordNoApprovalFieldsAndSkipConflicts`（直接 `merge` 不带审批字段成功且 `merged` 事件无 approval/receipt；4 条任务批量合并：2 条干净合入、1 条先合入 conflict.txt、1 条冲突留 needsReview 且记 `merge_conflict`；重跑批量只再遇冲突、主分支不被污染、无 remote 不 push）。
- **验收**：全量 `swift test` **1061 tests · 0 failures · 2 skipped**；`./scripts/gate.sh` → **GATE GREEN**（step1 1059 cases、step2 warnings=0）。


## 20. work_merge / work_discard 审批卡改为单段确认（2026-12-25）

**背景**：用户明确「别搞 2 段确认了，就 1 段吧」——AI 发起的合并 / 丢弃仍要经人点一次确认，但没必要连出两张卡。

**改动**（只改 AI 工具链路；连接器 `connector_call` 等其它 irreversible 工具的两段确认不动）：

- `ToolExecutor.performWorkMerge`：未批准 → 出一张 `stage: 1` 卡（`WorkTools.mergePreview` 单段文案，去掉 `第二次确认：合并 …？`）；批准后直接 `board.merge` 并写回执，不再因 `approvalStage <= 1` 出第二张卡。
- `ToolExecutor.performWorkDiscard`：needs_review / paused / failed / interrupted / queued 一律只出一张卡（`discardPreview`，queued 仍用「取消排队并丢弃」文案）；批准后直接 `board.discard`，删除 `discardSecondStagePreview` 与 `approvalStage` 二段分支。
- 两个函数签名去掉 `approvalStage` 参数；`idem = work_merge:<taskID>` / `work_discard:<taskID>`、`approval_id` / `rcpt_id` / `merge_commit` 落账、24h 拒绝记忆、完全访问下仍出卡均不变。
- `WorkTools`：`mergePreview` 去掉 `stage` 参数；`note` 改为「确认后即合并 / 确认后即删除」；删除 `discardSecondStagePreview`；注释由两段确认改为单次确认（`irreversible` + `doubleConfirm` 目录元数据保留，注册表校验仍要求 irreversible 标 doubleConfirm）。
- 测试：`WorkToolsTests` 合并测试改为 `testWorkMergeSingleConfirmReceiptAndNoPush`（一张卡、一次批准合并、回执 `rcpt_<approvalID>`、`work_merge` 只 1 张卡）、丢弃测试改为 `testWorkDiscardSingleConfirmForNeedsReviewAndQueued`（needs_review / queued 各一张卡、批准一次即删、共 2 张卡）；冲突测试只批一次；`WorkWakeTests.testApprovalPreviewTemplates` 删除第二段预览断言。
- **验收**：全量 `swift test` **1061 tests · 0 failures · 2 skipped**；`./scripts/gate.sh` → **GATE GREEN**（step1 1059 cases、step2 warnings=0）。

## 21. 工作台列表倒序与模型全称（2026-12-25）

**背景**：用户反馈工作台左栏新任务排在最下面要往下滚，且模型徽标显示 `Flash` / `M3.1` / `M4` 含义不明（`Flash` 看起来像独立名字，其实是 DeepSeek-Flash 的短名）。

**改动**：

- **最新在最上面**：`WorkbenchStore.applyTasks` 按 `(createdAt 降序, taskID 降序)` 排序（`newestFirst`）；新建 / 派活后新任务出现在列表顶部，默认选中仍优先第一个待确认任务，否则第一条（即最新）。底层 `TaskBoard` / `WorkStoreProjector` 顺序与批量合并（按创建升序 FIFO）不变。
- **模型显示全称**：`WorkerModelCatalog` 的 `displayName` 改为全称 `DeepSeek-Flash` / `MiniMax-M3.1-Flash` / `MiniMax-M4`（与 `requestID` 一致）；左栏 `WBModelBadge` 与新建任务模型选择按钮由 `option.badge` 改为 `option.displayName`（徽标加 `lineLimit(1)` + 固定宽高比，`help` 显示稳定 id）；详情 meta / toast / CLI 本就使用 `displayName`，同步变全称。`badge` 字段保留但界面不再展示。
- **测试**：`WorkWakeTests` 的 `modelLabel("minimax-m4")` 断言改 `"MiniMax-M4"`；`WorkerBackendTests` 补 `MiniMax-M3.1-Flash` / `MiniMax-M4` 全称断言。
- **验收**：全量 `swift test` 1061 tests · 0 failures · 2 skipped；`./scripts/gate.sh` → **GATE GREEN**（step1 1059 cases、step2 warnings=0）。

## 22. MiniMax 订阅额度显示（Token Plan / M Plan，2026-12-25）

**背景**：项目主要用 MiniMax Token Plan（明年年初可能升级 M Plan），需要不切控制台就能看 5 小时 / 周窗口余额。用户要求在 M 面板底栏（访问模式同行、`ESC 缩回` 左侧）加「`5h xx% / 1week xx%` + 刷新小圆圈」，并在「设置 → 模型与思考」顶部加「订阅额度」卡，可切 Token Plan / M Plan。

**接口口径**（以官方文档 / 实测为准）：

- **M Plan**：`GET https://api.minimax.cn/backend/account/token_plan/remains_percent`（只走国内接口），`Authorization: Bearer <订阅 Key>`；`model_remains[]`（取 `model_name == "general"`）字段 `current_interval_used_percent`（字符串如 `"8%"`）/ `current_weekly_used_percent`、`current_interval_status` / `current_weekly_status`（1 正常 / 2 已用尽 / 3 无此限制）、`end_time` / `weekly_end_time`（Unix 毫秒）、`remains_time` / `weekly_remains_time`（毫秒倒计时）；`base_resp.status_code` 0 成功 / 1016 Key 无效 / 1003 无权限或 GroupId 不匹配。
- **Token Plan**：只走国内接口，`GET https://api.minimaxi.com/v1/token_plan/remains`（项目本身走国内开放平台），依次回退 `www.minimaxi.com/v1/token_plan/remains` 与旧 Coding Plan 路径 `www.minimaxi.com/v1/api/openplatform/coding_plan/remains`（海外 `minimax.io` 域名已按用户要求移除）；同一把订阅 Key；百分比 schema 为 `current_interval_remaining_percent` / `current_weekly_remaining_percent`（**剩余**），旧计数 schema 为 `current_interval_total_count` / `current_interval_usage_count`（`usage_count` 实为**剩余**，已用 = 总量 − 剩余）；业务错误以 HTTP 200 + `base_resp.status_code`（1004 / 2049 Key 被拒或套餐不匹配；2062 无生效中的订阅）返回。普通按量付费 Key 不可混用（401/403 或 1003）。鉴权失败（401/403/1004/2049/1016）会换下一个路径再试，全部被拒才报「Key 无效 / 不能查订阅额度」。
- **语义**：内部统一为「已用百分比」0…100（`remaining = 100 - used`）；两个窗口独立重置、未用完不结转；额度只在内存、**不写账本**；订阅 Key 只用钥匙串现有 MiniMax key。

**落地**：

- **Core 新增 `MangoZCore/Runtime/MiniMaxQuota.swift`**：`QuotaPlan`（`.tokenPlan` / `.mPlan`，title / detail / endpoints）、`QuotaWindow`（`usedPercent` / `status` / `resetsAt` / `remainingSeconds` / `state` = normal / exhausted / unlimited / unknown / `remainingPercent` / `hasData`）、`QuotaSnapshot`、`QuotaConfig`（`meta.quota` JSON `{"plan":"token_plan"}`，缺省 / 坏值回落 Token Plan，`load(projector:)`）、`QuotaError`（missingKey / invalidKey / notSubscription / noSubscription / rateLimited / server / http / api / invalidResponse / network / timeout，`message` 中文短句）、`MiniMaxQuotaClient`（可注入 `Transport` 闭包与 `now` 供测试；只走国内域名，依次尝试 endpoints：网络 / 超时 / 404 / 5xx / 鉴权失败 / 无法解析均换下一个路径，429 与 2062 无订阅立刻抛出；`parse(data:plan:now:)` 兼容 M Plan 已用百分比、Token Plan 剩余百分比、旧计数与扁平 schema，优先 `general` 行，识别 `end_time` 毫秒 / 秒 / ISO 与 `remains_time` 毫秒兜底；`status == 3` 视为该窗口无限制）。
- **`Projector`**：`system(config)` 新增 `key == "quota"` 分支折叠到 `meta.quota`（非法值忽略、保留旧值）。
- **`AppModel`**：`@Published quotaPlan / quotaSnapshot / quotaLoading / quotaError / quotaUpdatedAt`；`refreshQuota(force:)`（45 s 节流、`quotaFetchSeq` 丢弃切套餐后的迟到响应、失败保留上次快照只更新错误文案、不写账本）、`refreshQuotaIfStale()`、`setQuotaPlan(_:)`（写 `meta.quota` → 折库 → 清旧快照并重查，失败回滚）；boot 读 `QuotaConfig` 后启动 `startQuotaRefreshTimer()`（5 分钟一次）并通过 `refreshKeyPresence()` 首次自动查询；保存 / 更换 MiniMax key 后清快照重查；进入设置层 / 切到「模型」分类时顺手刷新；`shutdown` 取消定时任务；DEBUG `MANGOZ_SKIP_KEYCHAIN=1` 不碰钥匙串也不联网。
- **`MView` 底栏**：`composer` 底部 `accessModePicker` 与 `ESC 缩回` 之间新增 `quotaInline`，显示剩余百分比「`5h 92% / 1week 81%`」+ `arrow.clockwise` 刷新小圆圈（加载中降透明度并禁用；hover 显示窗口已用 / 剩余、重置时间、更新时间与失败原因；无 Key 不占位；加载中显示 `5h …`；失败显示「额度 —」）。颜色阈值：正常绿 / 剩余 ≤25% 琥珀 / ≤10% 或已用尽玫红 / 无限制灰。
- **`SettingsLayerView`**：`.model` 分类顶部新增 `subscriptionBlock`（`keyBlock` 之前）：套餐下拉（Token Plan / M Plan，切换即写 `meta.quota` 并重查）、更新时间、刷新按钮、5 小时 / 周窗口进度条（已用 / 剩 N% / 重置倒计时）、已用尽 / 无此窗口限制 / 未返回态、错误行（如「Key 无效或已失效」「这把 Key 不能查订阅额度」）；底部说明订阅 Key 与按量 Key 不通用、多工具共享、窗口独立重置不结转。`onAppear` / 切到 `model` 分类触发 `refreshQuotaIfStale()`。
- **测试**：新增 `QuotaClientTests.swift` 15 例：套餐与 `QuotaConfig` 编解码 / `meta.quota` 折叠与坏值保留（含断言不含任何 `minimax.io` 海外域名）、M Plan 示例 JSON（已用 8% / 19%、毫秒重置时间、remains_time 秒数）、M Plan 小数百分比与 status 3 / 2、Token Plan 剩余百分比且优先 `general`、旧计数 schema（`usage_count` = 剩余）、计数别名与 `remains_time` 兜底、错误码 1016 / 1004 / 2049 / 1003 / 2062 / 9999、无效 JSON 与扁平 schema、错误文案、注入 transport 的请求头与 URL 断言、网络失败换路径回退、鉴权失败跨路径回退且业务错误（2062 / 429）不重试、5xx 回退后报最后错误、空 Key 不发请求。
- **验收**：全量 `swift test` **1076 tests · 0 failures · 2 skipped**；`./scripts/gate.sh` → **GATE GREEN**（step1 1074 cases、step2 warnings=0）。

**手测建议**：配 Token Plan 订阅 Key 后启动 App → M 底栏应出现 `5h xx% / 1week xx% ↻`（设置 → 模型与思考顶部卡片同数据）；点小圆圈应刷新并更新「HH:mm 更新」；设置卡切到 M Plan（用 M Plan Key 时）应显示对应百分比与重置倒计时；填普通按量 Key 时应显示「这把 Key 不能查订阅额度」而不是崩 / 红炸；无 Key 时底栏不占位、设置卡提示先填 Key。

## 23. 菜单栏右键菜单重做（自绘卡片，2026-12-25）

**背景**：用户对比 WorkBuddy（Buddy）的菜单栏右键菜单后反馈 MangoZ 的右键菜单「粗糙、没对齐」。原实现用原生 `NSMenu`，只有「设置… / 重建投影 / ── / 退出 MangoZ」三行，没有分组标题与任务项，左侧空出一列图标槽，边距也无法与 S / M 的纸感风格统一。

**改动**：

- **新增 `mangoz/StatusMenuView.swift`（自绘 SwiftUI 面板）**：
  - `StatusMenuContentView`：300 pt 宽纸感卡片（`ZTheme.paper` / `ZTheme.line` 1 pt 描边 / 圆角 13 / `ZTheme.shadow.opacity(0.18)` 阴影），统一 14 pt 左右内边距（行外层 6 + 内层 8）、底部垂直 7 pt。
  - **分区**：「正在运行」= `model.workTasks` 中 `.running` / `.queued`（按 `createdAt` 降序、同刻 `taskID` 降序，最多 3 条）；「最近任务」= 其余状态同样排序取前 3；空组不显示标题、组间用 1 pt `ZTheme.lineSoft` 分隔线。
  - **任务双行项**：标题取 `task.title`，空则取 `prompt` 首行（超 26 字截断加 `…`），再空用 `taskID`；副标 `状态中文 · 仓库名`（repo 为空用 `taskID`），10.5 pt 分组标题（`ZTheme.muted`）、12.5 pt 主字（`ZTheme.ink`）、9.5 pt 等宽副标；hover 浅绿圆角底（`ZTheme.greenSoft`），点击收起菜单并打开工作台选中该任务。
  - **动作项**：分隔线后依次「回到对话 / 设置… ⌘, / 工作台 / 重建投影 / ── / 退出 MangoZ ⌘Q」，右侧快捷键列等宽字体、与任务行共用 `StatusMenuRow` 对齐；hover 高亮 + `.help` 说明。点击项先 `onDismiss` 收起再执行（回到对话额外 `model.closeSecondLayer()`，已在设置 / 叙事第二层时也回到对话层；设置走 `panels.openSettings()` 默认分类；工作台 / 任务走 `panels.openWorkbench(taskID:)`；重建投影走 `model.rebuildProjection()`；退出走 `NSApp.terminate(nil)`）。
  - `StatusMenuController`：复用 `FloatingPanel`（`.nonactivatingPanel`、`hasShadow = false`、`FirstMouseHostingView`）与 `StatusMenuMetrics.shadowInset = 12` / `cardGap = 3`；以状态栏按钮 `convert + convertToScreen` 取位置，卡片左缘对齐图标左缘、顶边紧贴图标底边下方 3 pt，太靠右时夹回 `visibleFrame`；面板外框按 `host.fittingSize` 自适应高度。
  - 收起规则：点面板外 / 点其它 App（`didResignActiveNotification`）/ Esc（`FloatingPanel.onCancel` + 本地键盘监听 keyCode 53）/ 再次右键状态栏图标（`hide()`）均收起；监听事件命中面板自身或状态栏按钮窗口时放行，避免同一次右键先关又开。
- **`AppDelegate`**：新增 `statusMenu: StatusMenuController?` 并在 `installUI` 构造（注入 `model` 与全部回调）；`statusItemClicked` 右键改为 `isVisible ? hide() : show(from:)`（开菜单前先 `panels.hideS()` 收起 S 小窗，免得两张卡片在图标下方重叠），左键仍 `panels.toggleS()`；删除旧的 `showMenu(from:)` 原生 `NSMenu` 与两个 `@objc` 动作方法。
- **工程登记**：`mangoz.xcodeproj/project.pbxproj` 登记 `StatusMenuView.swift`（FileRef `…59`、BuildFile `…5A`、group children、Sources build phase）。
- **验收**：全量 `swift test` **1076 tests · 0 failures · 2 skipped**（1074 cases）；`./scripts/gate.sh` → **GATE GREEN**（step1 1074 cases、step2 warnings=0）。

**手测建议**：完全退出并重启 App 后右键菜单栏图标 → 应弹出与 S / M 同风格的纸感卡片（宽度 300、14 pt 统一左右边距、阴影柔和、紧贴图标下方），有运行中 / 最近任务时按双行分组显示且点击可打开工作台对应任务；点「回到对话」回到对话层、「设置…」进设置层、Esc / 点外面 / 再次右键可收起；左键点图标仍切换 S 面板；右键后点其它 App 菜单应自动消失。

## 24. 沙箱 profile 路径按内核真实路径匹配（2026-12-25）

**背景**：CI（GitHub `macos-15-intel`）跑真实 `sandbox-exec` 的 `WorkSandboxTests.testRealSandboxBoundariesWhenAvailable` 失败：worktree 内写 `inside.txt` 被拒，而 `home/.mangoz` / `home/.ssh` 的禁读规则被绕过。本地外层沙箱嵌套导致该用例一直 skip，没有暴露。

**根因**：Seatbelt 按内核看到真实路径匹配；临时目录 `/var/folders/...` 的物理路径是 `/private/var/folders/...`。`WorkSandbox.profileText` 之前用 `URL.resolvingSymlinksInPath()`，但 Foundation 该方法对 `/var` 不展开（实测仍返回 `/var/...`），而 POSIX `realpath` 才是 `/private/var/...`。于是 allow/deny 规则都匹配不上内核路径。

**改动**：
- `WorkSandbox.profileText` 抽 `subpathRules(_:)`：每条路径同时写入标准化原样与 POSIX `realpath` 真实路径（`canonicalPath` 对尚未存在的尾部路径逐段向上找已存在祖先解析后再拼回，覆盖 `worktrees/<id>` / `objects` 等建 profile 时还不存在的路径），allow / deny 两边都覆盖别名与真实路径；顺带堵住用未解析别名绕过 `~/.mangoz` / `~/.ssh` 禁读。
- `WorkSandboxTests.testProfileTextGrantsOnlyTaskPathsAndDeniesSecrets` 改用 `realpath` 断言 profile 同时含 `/var/...` 与 `/private/var/...` 两种写法（含 worktree / tmp / home 的 allow 与 deny 行）。
- 另：`SystemConnectorsTests.testMusicScriptsCompileWithOSACompiler` 对非语法类 `osacompile` 失败（无 Music 字典 / 权限 / 无头环境）改 `XCTSkip`，仅真正语法错判红；`scripts/gate.sh` 失败摘要不再用 `^/` 匹配（避免 warning 挤占 `head -20`），只列 `Test Case ... failed` 与 `: error: `。

**验收**：本地 `./scripts/gate.sh` → GATE GREEN（1075 cases、step2 warnings=0）。
