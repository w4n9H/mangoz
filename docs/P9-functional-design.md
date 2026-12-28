# MangoZ 功能设计文档 · P9（信任与可交付：先止血、补齐可见性，再谈收敛）

> 状态：设计草案 v1 · 2026-12-25 · **P9.1 ✅ / P9.2 ✅ / P9.3 ✅ / P9.4 ✅ / P9.6 ✅（2026-12-28，见 §16）；P9.5 ⏸ 已冻结（2026-12-28，见 §16）**；Q1–Q5 已按建议值拍板并落地（见 §12）
> 版本历史：
> v1.0（2026-12-25）：产品评审后的执行路线第一段。原路线 P8–P10（信任 / 收敛 / 验证）因 **P8 编号已被「工作台」占用**（`docs/P8-functional-design.md`）而顺延为 **P9（信任与可交付）/ P10（收敛与可验证）/ P11（验证与抉择，另文）**；本文为 P9。
> 一句话：**不加任何新能力**。先堵「承诺与实现」的裂缝（shell 只读越界、授权只有两档、审批来源不可见）、补一张「今日一页」信任面，然后发 `0.2.0`。（原「补 CI」一项已于 2026-12-28 冻结，不新增 `ci.yml`。）
> 前置：`docs/P0-functional-design.md`（§4 路线、D5 / D9 工程纪律、提交规范）、`docs/P3-functional-design.md`（工具契约 / 四档 effect / `ShellClassifier` / `PathGate` / 审批卡 + 回执）、`docs/P4-functional-design.md`（唤醒 / 预算）、`docs/P6-functional-design.md`（成长）、`docs/P7-functional-design.md`（连接器 2.0 / `meta.access` / 评估）、`docs/P8-functional-design.md`（工作台）。
> 设计取舍参考（不引入依赖）：产品评审结论「信任是唯一资产、一次事故归零」——**先可见地拒绝、再信任地放行**。

## 1. 目标与验收

当前有两条必须同时解决的现实：① 对一个「记得你所有事、能跑命令、能发邮件、能删日程」的常驻助理，任何一次注入导致的误发 / 误删都会让用户永久卸载；而现有实现里「只读 shell 不过 `PathGate`、命令替换可绕过审批、全访问没有中间态」都能被注入触发——这是**产品承诺与实现的裂缝**，不是普通 bug 列表。② 用户离开一会（30 分钟卡过期默认拒）任务就断半路，烦够的人只能切「完全访问」，那是把全部安全边界一次关掉。

P9 的出口是「裂缝合上、信任看得见、回归有守卫」：

1. **注入 / 越界路径全部有确定性测试且为绿**：未加引号的命令替换 / 进程替换一律降级 `write`；只读命令 argv 直执行不过 `zsh -lc`；只读路径逐个过 `PathGate`（收紧为「只读 = 工作区内只读」）；`sudo` / 不可逆模式检查扩到整串；新增用例 ≥ 18 个。
2. **授权三档**：`普通 / 时间盒（30 分钟）/ 完全访问`。任何档位下**不可逆动作至少一次确认**；时间盒到期自动回落普通并留一条可查记录；醒着回合只读闸只对时间盒（有效期内）与完全访问放开。
3. **「今日一页」信任面**：一张卡回答四个问题——今天她主动了几次、为什么、估花了多少、动了什么 / 回执在哪 / 可撤哪些——并带「暂停所有主动」「结束时间盒」「撤销待执行授权」；数据全来自账本投影，**不调模型**。
4. **首启说清三件事**：数据会发往哪个模型服务、key 只存在本机钥匙串、账本只在本机可导出；并给出估算花费口径。
5. **CI 补位**：push / PR 跑 Core 与 App 构建；只有 tag 才走 `release.yml` 发版。（**2026-12-28 冻结**：免费账号 Actions 分钟数有限且 runner 常抢不到，改为继续本机 `./scripts/gate.sh` + tag 走 `release.yml`，不新增 `ci.yml`，见 §16。）
6. **发 `0.2.0`**：`./scripts/gate.sh` → `GATE GREEN`；README / CHANGELOG / 本稿状态与 Q 回填；顺带完成 `P7.8` 遗留的文档与手测点验。

**工期**：原估 8–12 人日偏乐观。按实况（shell 改造 + 新用例、三档授权 + 过期留痕、今日一页读模型 + UI、收尾发版）估 **15–20 人日**；专注约 2–3 周、业余节拍 3–4 周。若时间不够，**P9.1 / P9.2 不可砍**，P9.4 文案与 P9.6 里的 P7.8 回填可压缩；P9.5（CI）已冻结，不占工期。

## 2. 范围

**做**：只读 shell 封洞 + 只读 `PathGate`；授权三档与不可逆确认；审批卡来源标记；「今日一页」信任面；首启隐私与费用说明；发版 `0.2.0`。（原列的 `ci.yml` 已于 2026-12-28 冻结，见 §8 / §16。）

**不做**：任何新连接器 / 新工具 / 新叙事页签；不动 `schema v4` / 15 类事件 / 账本格式；不做叙事层收敛与成本预算（P10）；不做连接器事件订阅恢复（P10.3）；不引入向量、同步、账号、Windows / iOS；不新增第三方依赖。

## 3. 工程骨架（增量）

| 层 | 位置 | 改动 |
|---|---|---|
| 命令分类 | `MangoZCore/Sources/MangoZCore/Tools/ShellTools.swift`（`ShellClassifier` / `ShellVerdict`） | 替换语法降级 `write`；`sudo` / 不可逆判定扩整串 |
| 只读执行 | 同上（`Shell.run`，现默认 `/bin/zsh -lc`） | 只读白名单改 **argv 直执行**（不经 shell）；只读路径抽取后过 `PathGate` |
| 路径闸 | `MangoZCore/Sources/MangoZKit/PathGate.swift`（`PathGate` / `PathVerdict` / `PathGateDenial`） | 新增只读路径判定入口（每个路径参数 `inRoot` 才自动；硬边界 `denied`；根外写类 `needsApproval`） |
| 访问档位 | `MangoZCore/Sources/MangoZCore/Runtime/AccessConfig.swift`（`AccessMode` / `AccessConfig`） | 增 `.timeBoxed` + `expiresAt`；过期视作 `.normal` |
| 门禁执行 | `MangoZCore/Sources/MangoZCore/Tools/ToolExecutor.swift`（`allowsFullAccess()` / `fullAccess` / `autoApproved`） | 按三档给放行；`irreversible` 恒出卡；时间盒到期回落留痕；只读 shell 走新判定 |
| 审批卡 | `MangoZCore/Sources/MangoZCore/Tools/ApprovalCenter.swift` + 预览结构 / App 卡视图 | 卡加「来源含外部内容」标记位；`irreversible` 双确认不变 |
| 信任页读模型 | 新增 `MangoZCore/Sources/MangoZCore/Lookback/TrustFeed.swift`（纯函数） | `TrustPage.build(events:approvals:usage:now:timeZone:)` |
| App 状态 / UI | `mangoz/AppModel.swift`、`NarrativeLayerView.swift`（`todaySection` 顶部）、`SettingsLayerView.swift`（访问模式下拉）、`OnboardingView.swift`（隐私与费用页） | 信任卡；三档下拉 + 倒计时；首启说明 |
| CI | ~~`.github/workflows/ci.yml`（新增）~~ | ⏸ 已冻结（2026-12-28）：不新增；日常门禁靠本机 `./scripts/gate.sh`，tag 仍走既有 `release.yml` |
| 文档 | 本稿、`docs/P7-functional-design.md`（P7.8 回填）、`README.md`、`CHANGELOG.md` | 版本号 0.2.0、结论、手测 |

## 4. P9.1 只读 shell 封洞与只读 `PathGate`

### 4.1 分类规则（`ShellClassifier`）

维持「默认拒绝」姿态，四类结果 `read / write / irreversible / denied` 不变，只收紧 `read` 入口：

- **命令替换 / 进程替换降级**：tokenize 遇到**未加引号**的 `$(`、反引号 `` ` ``、`${`、`<(`、`>(` 一律直接 `write`（走确认卡；由人看）；单引号内与转义后的字面量不算。
- **整串检查**：`sudo` / `doas`、不可逆模式（`rm -rf`、`dd of=`、`mkfs*`、`git push --force` / `reset --hard` / `clean -fd`、`kill -9` 等）从「逐段」扩到**原始整串**再判一遍；变量 / 参数里藏的命令不因分段而漏判。
- **只读白名单不变**（`ls / cat / head / tail / wc / pwd / stat / file / date / which / echo / printf / sort / uniq / cut / tr / grep / rg / find / git / swift`），但：
  - `read` 仅在**无重定向**、全部段在只读白名单、且**全部路径参数通过只读 `PathGate`** 时成立；
  - `grep / rg / find / git / swift` 额外要求整串无 `$` / 反引号才允许自动（否则 `write` 确认）；
  - **选项级约束（2026-12-28 review 补丁，见 §16）**：白名单命令里会「执行外部命令 / 写文件 / 越过仓库读路径」的选项同样不算只读（整条降级 `write`）：`rg` 的 `--pre` / `--pre-glob`（会跑 `COMMAND PATH`）；`git` 的 `diff / log / show` 禁 `--output[=]`、`--ext-diff`、`--textconv`、`--no-index`；`git branch` 只接受列分支的读标志（`-a / -r / -v / -vv / -l / --all / --remotes / --verbose / --list / --show-current / --no-color / --no-column`），位置参数（建分支）与变更 / 编辑标志一律降级；
  - 其余一律 `write`。

### 4.2 只读执行不过 shell

只读命令改由固定「命令名 → 绝对路径」表（`/bin/ls`、`/bin/cat`、`/usr/bin/head`、`/usr/bin/tail`、`/usr/bin/wc`、`/bin/pwd`、`/usr/bin/stat`、`/usr/bin/file`、`/bin/date`、`/usr/bin/which`、`/bin/echo`、`/usr/bin/printf`、`/usr/bin/sort`、`/usr/bin/uniq`、`/usr/bin/cut`、`/usr/bin/tr`、`/usr/bin/grep`、`/usr/bin/find`、`/usr/bin/git`、`/usr/bin/swift` 等，按本机存在性映射）**直接 `execve` 传 argv**，不经 `/bin/zsh -lc`；管道拆段分别执行（只在各段都是白名单、且无重定向时）；`~` / 通配符 / 环境变量展开**不自动做**，遇到即降级 `write`。
> 取舍：只读白名单里少数依赖 shell 展开的用法（glob、`~`、管道内 `grep` 组合）会退回确认卡——这是**有意的体感代价**，卡上说明原因并提供「继续执行」确认，而不是静默变笨。
>
> 补（2026-12-28 review）：只读直执行默认用**最小环境**（`PATH=/usr/bin:/bin:/usr/sbin:/sbin` + `HOME` / `LANG` / `TZ` / `USER` / `LOGNAME` / `TMPDIR`），不继承 App 环境里的 `GIT_*` / `RIPGREP_*` / `PAGER` / `DYLD_*` 等，避免 `RIPGREP_CONFIG_PATH`、`GIT_EXTERNAL_DIFF`、`GIT_PAGER` 把只读命令带偏；写类经批准的 `/bin/zsh -lc` 仍用完整环境。

### 4.3 只读路径过 `PathGate`

- 从 argv 抽「路径类参数」：位置参数 + 按命令给的路径选项白名单（如 `find` 起始目录、`grep` 的 `<path...>`、`git -C`、`head/tail` 文件参数等）；`-` 开头且不是已知路径选项的参数跳过；无路径参数（如 `pwd`、`date`）只需 cwd 在根内。
- 每个路径：绝对路径直接用，相对路径按当前 cwd 拼；`realpath` 解引用后判定：
  - 在任一 `WorkspaceConfig` 授权根内 → `inRoot`（自动可跑）；
  - 命中硬边界（`PathGateDenial`：`~/.ssh`、`.env*`、凭据 / 密钥后缀、`~/Library`、系统禁根、家目录本身、符号链接逃出根）→ `denied`（直接拒，**不出确认卡**，把 `message` 原文翻给用户）；
  - 根外但非硬边界 → 不自动；整条命令降级 `write`（确认卡显示「读了工作区外的路径」）。
- **口径统一**：只读语义收紧为「**工作区内只读**」——`cat ~/.ssh/id_rsa`、`cat /etc/hosts` 不再自动；确需读工作区外文件时，人确认后可执行（`irreversible` / 敏感文件仍不可）。

### 4.4 测试（先红后绿，≥ 18 例）

- `ShellClassifyTests`（扩）：未加引号 `$(...)` / 反引号 / `${...}` / `<(...)` / `>(...)` → 非 `read`（≥ 5）；单引号与转义 → 仍 `read`（2）；重定向 → `write`（1）；`sudo` / `doas` 带管道 / 带参数仍 `denied`（2）；`rm -rf` / `mv` 等藏在 `&&` / `;` / 参数串仍 `irreversible`（3）。
- 只读 argv 执行（新 `ShellReadOnlyTests`）：`ls` / `cat` 工作区内自动、不经过 `sh`（注入 `echo` 的 `PATH` 或 `.zshenv` 不被执行）；管道两段白名单；工作区外路径 → 降级 `write`；`~/.ssh/id_rsa` / `.env` → `denied`；symlink 逃出 → `denied`（≥ 8）。
- 门禁口径：`ToolExecutor` 层「只读 shell 实际执行路径」用例 ≥ 3（正常 / 根外 / 硬边界）。

## 5. P9.2 授权中间态

### 5.1 三档定义

| 档位 | 行为 | 期限 | 醒着回合只读闸 |
|---|---|---|---|
| 普通（默认） | 写 / 外部动作出卡；不可逆双确认 | 无 | 只读 |
| 时间盒 | 写 / 外部动作免确认；**不可逆仍至少一次确认** | 30 分钟（`expires_at`） | 视同放开（仅有效期内） |
| 完全访问 | 写 / 外部动作免确认；**不可逆仍至少一次确认**（改变现契约，拍板 Q2） | 无 | 放开 |

不变式（**不随档位放开**）：`sudo` 拒绝；`PathGate` 硬边界；红线（`RedlineGuard`）；连接器逐工具 scope 与「双确认」；不可逆动作；所有预算闸（`UsageMeter` 计数 / 时间盒不绕过预算，单测守住）。这些不是防用户反悔，而是给「档位」定作用域：它只回答「要不要弹确认卡」，不回答「能碰什么 / 能花多少」——预算与边界仍按动作本身判，未来加功能也不会因为复用免卡路径顺带把它们放开。

### 5.2 存储与回落（schema 不变，Q 拍板细节）

- 仍走 `system(config, key:"access")` 事件折 `meta.access`，不新增事件类型与表列：
  - 普通 / 完全访问：`{ "mode": "normal" | "full_access" }`（旧值原样兼容）；
  - 时间盒：`{ "mode": "time_boxed", "expires_at": "<ISO8601>" }`；
  - 到期回落：读侧 `AccessConfig.load(projector:now:)` 对过期直接视为 `.normal`（投影不可写）；下一个门禁 / tick 写一条 `system(config, key:"access", value:{mode:"normal", expired_from:"time_boxed"})` 留痕（幂等，防重复写）。
- 投影重建确定性：`meta.access` 仍由配置事件折出，`expired_from` 字段只作展示与审计，不参与状态判定，重建逐字节一致。

### 5.3 UI 与入口

- M 输入条底部模式按钮：`普通模式 / 时间盒 30 分钟 / 完全访问`；时间盒显示倒计时（「还剩 18 分钟」），点开可「结束时间盒」立刻回普通。
- 审批卡：标题下加一行小字——**「来源含外部内容（网页 / 邮件 / 连接器结果），请确认是否是你想要的」**。判定：本次回合上下文含 `<untrusted>` 块，或当前卡由连接器 / 网页内容触发的工具调用产生（只做提示，不自动改 effect）。
- 首启与 `onboarding` 的文案同步（见 P9.4）。

### 5.4 测试

- `AccessModeTests`（扩）：旧值 `normal` / `full_access` 解码；`time_boxed` 有效 / 过期边界（提前 1 s / 过期 1 s）；`expires_at` 缺失或非法 → 回落 `.normal`；到期回落只写一次 `system` 事件且重建一致。
- `ToolExecutor` 授权矩阵（扩）：三档 × `effect`（read/write/external/irreversible）× 预算耗尽；断言 `full_access` / `time_boxed` 下 `irreversible` 仍出卡；`time_boxed` 到期后立即出卡；`sudo` / `PathGate` 硬边界在三档下仍拒。
- 审批卡来源标记：含 `<untrusted>` 的回合 → 卡带标记；纯用户指令 → 不带。

## 6. P9.3 「今日一页」信任面

### 6.1 读模型 `TrustPage`（纯函数，只读投影 + 账本，不调模型、不联网）

`TrustPage.build(events:approvals:usage:now:timeZone:)`：

| 格 | 数据来源（全部现成） |
|---|---|
| 今天主动了几次 | 今日 `assistant_message` 事件中 `kind ∈ {proactive, brief}` 的条数（与 `UsageMeter` 的主动预算口径一致） |
| 为什么 | 每条对应的触发来源与摘要：`wake` / `heartbeat` / `connector_event` / `brief` / `ask` 事件的 `op` 与摘要 |
| 估花了多少 | 今日 `assistant_message.usage`（已有 `TokenUsage`）按**当前模型单价快照**求和 + `UsageMeter` 的生图等 CNY 记录；界面标「估算 · 以账单为准」，口径与单价快照放 help |
| 动了什么 / 回执在哪 | 今日 `tool_result(status: ok / pending)` 中带副作用的动作（`receipt_id` / `approval` / `blob` / `pointer` / 连接器写工具）清单 + 回执 ID，可跳对应审批卡或回执详情 |
| 可撤哪些 | **只列能撤的**：待执行审批（未决）、生效中的时间盒授权、已连接的连接器写 scope；**明确写「已发出的邮件 / 已删除的内容不可撤，只留回执」** |

### 6.2 动作（全部本地状态，不调模型）

- **暂停所有主动**：暂停主动开口 / 心跳唤醒 N 小时（建议 2 小时，可改），写现有静音/偏好配置（投影读即生效）；按钮文案明示「不会停掉你发起的对话」。
- **结束时间盒**：写 `system(config, key:"access")` 回 `normal`。
- **撤销待执行授权**：列出未决审批 + 连接器写 scope，可逐条拒 / 收回。
- **停止本次任务**（若正在写）：沿用 M 现有停止钮路径。

### 6.3 界面落点

放叙事层「今天」页签顶部（`NarrativeLayerView.todaySection` 之前加一张卡），不新增页签；P10.2 收敛后「今天」会成为默认首屏页签之一，卡自然成为第一眼。卡内不出现 seq / 账本术语 / 内部指标名（用「主动了几次 / 为什么 / 花了多少 / 动了什么」的人话）。

### 6.4 测试

- `TrustFeedTests`（新，纯函数造事件）：计数口径（proactive / brief / 被动回复不计）；「为什么」来源映射；费用估算舍入与无 usage 行；动作清单只含有副作用结果、不含只读；可撤清单只含待执行与时间盒；空数据返回空态而非假数。
- 不新增 schema / 事件类型；`Projector` 不新增写路径。

## 7. P9.4 首启隐私与费用说明

- `OnboardingView` 首屏（或 `M` 首次展开）加一张紧凑说明卡（不占步骤数）：**数据发往 MiniMax（与可选 DeepSeek）模型服务用于生成回复；API key 只存本机钥匙串；对话与账本只存本机 `~/.mangoz`，可随时导出带走；后台主动会消耗你自己的额度，费用在「今天 → 今日一页」可估算查看**。
- 费用口径同 P9.3；不在本版做预算拦截（P10.1）。
- 审批卡 / 连接器授权处延续已有 `<untrusted>` 的可见翻译（「这段内容来自网页 / 邮件」，P9.2 卡上标记）。

## 8. P9.5 CI（⏸ 2026-12-28 冻结，不实施）

原设计（保留备查，**不实施**）：

- 新增 `.github/workflows/ci.yml`：`push`（main + 非 release 分支）与 `pull_request` 触发；`macos-15` runner、挑 Xcode、跑 `./scripts/gate.sh`（Core 单测 + App 构建 warnings=0），缓存 SwiftPM 依赖；总时长目标 ≤ 6 分钟。
- `release.yml` 不变：仍只由 `v*` tag 触发（含复跑门禁 + 打包 + Release 正文）。
- 不把 live 评测、任何联网模型调用放进 CI（P10.4 的 live 行为评测只在发版前人工跑）。

**冻结原因**：GitHub 免费账号每月 Actions 分钟数有限，且 macOS runner 常出现抢不到（排队十几分钟仍 not acquired）的情况——每次 push / PR 都跑既烧分钟数又不稳定。日常门禁继续本机 `./scripts/gate.sh`（与本地同一套判定）；发版门禁继续由 `release.yml` 在 `v*` tag 上复跑。若将来账号配额或 runner 供给改善，再按上面原设计启用。

## 9. 事件 / 投影 / 兼容（schema 保持 v4）

- **不新增 EventType、不改表结构**；只扩 `meta.access` 的 JSON 值与既有 `system(config)` 事件。
- 旧账兼容：`normal` / `full_access` 原样；非法 / 未知 `mode` 与坏 `expires_at` 一律回落 `.normal`。
- 重建一致：`meta.access` 折库确定；时间盒到期本身不写事件（读侧判过期），回落事件只在主动发现时写一次。
- `UsageMeter` 仍从既有事件回填，不新增账本字段。

## 10. 分步与状态

| 步 | 内容 | 状态 |
|---|---|---|
| P9.1 | shell 只读封洞（替换语法降级 / argv 直执行 / 只读 `PathGate` / 整串检查）+ 新用例 ≥ 18 | ✅ 2026-12-28（见 §16） |
| P9.2 | 授权三档（时间盒 30 min + 到期回落留痕）+ 不可逆恒确认 + 审批卡来源标记 | ✅ 2026-12-28（见 §16） |
| P9.3 | 「今日一页」读模型 `TrustPage` + 叙事层「今天」顶部卡片 + 三个动作 | ✅ 2026-12-28（见 §16） |
| P9.4 | 首启隐私与费用说明 + 外部来源可见翻译 | ✅ 2026-12-28（见 §16） |
| P9.5 | `.github/workflows/ci.yml`（push / PR 门禁；tag 走 release） | ⏸ 已冻结（2026-12-28，见 §8 / §16） |
| P9.6 | 收尾发 `0.2.0`：P7.8 手测清单点验、Q1–Q5 回填、README / CHANGELOG、tag `v0.2.0` | ✅ 2026-12-28（见 §16，随 `v0.2.0` 发布） |

## 11. 手测清单（P9.6 由用户实机点验）

1. 工作区内 `ls` / `cat` 自动跑；`cat ~/.ssh/id_rsa` 直接拒且给原因；`cat /etc/hosts` 出确认卡（提示读了工作区外）；`echo $(id)` / `` ls `pwd` `` / `cat <(ls)` 出确认卡不是自动；`rm -rf` 仍两段确认；`sudo ls` 直接拒。
2. 输入条模式切到「时间盒 30 分钟」→ 普通写操作不再弹卡、`rm -rf` 仍弹卡；切回 / 过期后恢复弹卡；过期后能查到一条回落记录；倒计时与「结束时间盒」可用。
3. 「今天 → 今日一页」：主动次数 / 原因 / 估算花费 / 动作与回执四项与账本对得上；点「暂停所有主动 2 小时」后不再主动开口；点未决审批的撤销可用；文案没有 seq / 账本术语；卡里没有假数（无数据=空态）。
4. 从邮件 / 网页内容诱发的写操作，审批卡出现「来源含外部内容」提示；纯用户指令不出现。
5. 首启能看到隐私与费用说明卡（数据去哪、key 在哪、账本可达、费用可查）。
6. （P9.5 已冻结）日常每次改动后本机 `./scripts/gate.sh` → `GATE GREEN`；`v0.2.0` tag 仍触发既有 `release.yml`。
7. 全程 `./scripts/gate.sh` → `GATE GREEN`；构建产物 `CFBundleShortVersionString = 0.2.0`。

## 12. 拍板问题（Q1–Q5，已按建议值拍板并落地，2026-12-28）

> **拍板结果（2026-12-28）**：Q1–Q5 均按上表建议值采用，并已分别在 P9.1–P9.4 落地（Q2 三档授权 → P9.2；Q3 工作区内只读 → P9.1；Q4 今日一页落点与估算口径 → P9.3；Q5 首启说明必需 → P9.4）。Q1（先做同类开发者 beta）为定位约束，随 `v0.2.0` 发布继续生效。

| # | 问题 | 建议 |
|---|---|---|
| Q1 | 目标用户 | **先做同类开发者 beta，不追大众**（分发 / 签名 / 定位收效在 P10，不在 P9） |
| Q2 | 完全访问去留 | **保留三档**；`full_access` 下 `irreversible` 也保留一次确认（改现契约）；时间盒默认 30 分钟一档，不做自定义时长 |
| Q3 | shell 只读边界 | **收紧到「工作区内只读」**；只读白名单 argv 直执行，`grep / rg / find / git / swift` 无 `$` / 反引号才放行；工作区外阅读降级确认卡，敏感文件直接拒 |
| Q4 | 「今日一页」落点与费用口径 | 放**叙事层「今天」页签顶部**（不新增页签）；费用按 token × 当前单价快照估算、界面标「估算」，只显示本地消耗 |
| Q5 | 首启隐私与费用说明必要性 | **必需**（单独紧凑卡，不占 onboarding 3 题；措辞只写事实，不写营销） |

## 13. 风险与对策

| 风险 | 对策 |
|---|---|
| 只读 shell 收紧后功能体感变差（glob / `~` / 管道失效） | 降级到确认卡而非死拒，卡上写清原因；保留 `grep / rg / find / git / swift` 条件放行；手测项 1 覆盖典型用法 |
| argv 直执行与 shell 语义差异（通配、引号） | 只读路径不支持 shell 展开即明确提示；单测覆盖；不假装支持 |
| 时间盒把「免确认」从一次动作放大成 30 分钟的全量写授权：可能覆盖不是本次任务的写入（后台主动 / 连接器事件 / 醒来回合），或未来改动把免卡路径复用到边界上 | 档位只放开「确认卡」，不放开预算 / 红线 / 硬边界 / 不可逆确认；§5.1 不变式写成 `ToolExecutor` 授权矩阵单测（三档 × effect × 预算）锁住，先红后绿 |
| 不可逆恒确认惹恼完全访问老用户 | 拍板 Q2；文案写清「不可逆动作永远多问一次」；倒计时透明 |
| 信任页变相成为第二个账本 / 内部工具外露 | 卡片只用人话四格 + 可撤动作；不出现 seq / 指标名；读模型纯函数无写路径 |
| CI 跑太慢 / macOS runner 成本 | **已冻结（2026-12-28）**：免费账号分钟数有限 + runner 常抢不到，不新增 `ci.yml`；日常本机 `gate.sh`，发版 `release.yml` 复跑门禁 |
| 日常 push 无远端门禁兜底 | 接受（单人 / 业余节拍）：提交前本机 `./scripts/gate.sh` 为硬规矩；发版 tag 上 `release.yml` 会再跑一遍 |
| 误伤 P7.8 手测结尾 | P9.6 把它们并入发版点验，不另起一轮 |

## 14. 明确不做

- 不加新连接器 / 新工具 / 新叙事层页签；不动 `schema v4` 与 15 类事件；不改账本格式。
- 不做叙事层收敛、设置分类压缩、成本预算拦截（P10）。
- 不恢复连接器事件订阅（P10.3）。
- 不做签名 / 公证 / 自动更新（P10.6，先拍板再买账号）。
- 不上向量 / 云同步 / 账号体系 / Windows / iOS；不把 W1–W4 狗粮流程做成用户可见的考核。

## 15. 变更范围预估

- Core：`Tools/ShellTools.swift`、`Tools/ToolExecutor.swift`、`Runtime/AccessConfig.swift`、`Tools/ApprovalCenter.swift`（提示标记）、新增 `Lookback/TrustFeed.swift`、可能 `PathGate.swift`（只读判定入口）；测试：`ShellClassifyTests`、新 `ShellReadOnlyTests`、`AccessModeTests`、`ToolExecutor` 授权矩阵用例、新 `TrustFeedTests`。
- App：`AppModel.swift`（三档状态 / 信任页数据）、`MView.swift`（模式下拉 + 倒计时）、`NarrativeLayerView.swift`（今日一页）、`OnboardingView.swift`（隐私说明）、审批卡视图来源小字。
- 工程：`CHANGELOG.md`、`README.md`（版本号位点与安装示例）、`docs/P7-functional-design.md`（P7.8 回填）、本稿。（原列 `.github/workflows/ci.yml` 已冻结，不新增。）

## 16. 实现记录

### P9.1（2026-12-28）只读 shell 封洞与只读 `PathGate`

按 §4 与 Q3 建议值落地（只读语义收紧为「**工作区内只读**」）：

- **分类器（`ShellClassifier`）**：① 替换语法降级：未加引号（及双引号内生效）的 `$(` / 反引号 / `${` / `<(` / `>(` 一律 `write`；单引号与反斜杠转义的字面量不算。② 整串检查：`sudo` / `doas` 逐段 + `env / command / xargs` 等包装链 + 参数串 + 替换内容；不可逆模式（`rm -rf`、`dd of=`、`git push --force` 等）额外扫非纯只读命令的参数后缀与替换内容；`sh / bash / zsh / dash / ksh / fish -c` 与 `eval` 的参数递归分类（嵌套 4 层）取最坏。③ 只读白名单不变，但新增：不受支持的 shell 展开（未加引号 / 双引号内的 `$`、未加引号的 `~`、通配符 `* ? [ {`）降级 `write`；`grep / rg / find / git / swift` 整串含 `$` / 反引号不自动；`sort -o / --output`、`uniq` 第二位置参数（输出文件）不算只读；带路径的命令名（`./ls`）不自动。④ 新 `ShellEvaluation` 带确认卡说明（替换语法 / 读了工作区外的路径 / 缺少固定可执行路径）。
- **只读 argv 直执行（`ShellDirect` / `ShellRunner.runArgv`）**：21 个白名单命令映射固定绝对路径（按本机存在性，`rg` 依次找 `/opt/homebrew/bin/rg`、`/usr/local/bin/rg`、`/usr/bin/rg`）；`read` 时 `ToolExecutor` 用 `ShellClassifier.readOnlyPipeline` 取 argv，多段按管道由 `ShellRunner` 逐段 `posix_spawn` 连接（`/dev/null` 作首段 stdin），**不经过 `/bin/zsh -lc`**，`.zshenv` / 注入 `PATH` 不生效；缺失固定可执行路径的只读命令降级 `write`。取消 / 超时杀全部子进程组（`ShellCancelControl` 改多 pid 集合）。写类批准后仍走 zsh；`job` 后台任务不变。
- **只读 `PathGate`**：`PathGate.checkReadOnly(_:cwd:)` 返回 `inRoot / needsApproval / denied`（不要求路径存在）：硬边界（禁根、家目录本身、`~/Library`、敏感文件、符号链接逃出根）→ `denied`（原文翻给用户、不出卡）；根外非硬边界 → 整条命令降级 `write`，确认卡追加「读了工作区外的路径：…」；每个只读路径参数按命令抽取（位置参数 + 已知路径选项：`grep / rg -f`、`find` 起始目录与 `-newer`、`git -C / --git-dir / --work-tree / --`、`file -f / -m` 等；`grep / rg` 首个位置参数是 pattern，不算路径）。`~` / 环境变量等仍不自动展开，但硬边界（如 `cat ~/.ssh/id_rsa`）先拒；只读执行前 `performShell` 仍先校验 cwd 在根内。
- **测试**：`ShellClassifyTests` +7 方法（替换语法 7 命令 / 引号与转义 4 / 重定向 2 / sudo·doas 整串 5 / 参数串不可逆 5 + 2 反例 / shell 展开降级 6 / sort·uniq 输出 5）；新增 `ShellReadOnlyTests` 6 例（argv 直执行无 `.zshenv` / 无 `PATH` 注入、工作区内只读自动、管道分段、根外降级确认卡 + 卡上原因、敏感文件与符号链接硬拒不出卡、替换语法出确认卡）；`PathGateTests` +3 例（根内 / 根外 / 硬边界）。`GateTests.testShellNonZeroExitIsReportedAsError` 改用工作区内相对路径（工作区外只读现在按设计走确认卡）。
- `./scripts/gate.sh` → `GATE GREEN`（Core 1101 例执行、0 失败、2 例既有 skip；App 构建 warnings=0）。
- 已知边界：只读命令不再自动做 shell 展开（glob / `~` / `$VAR` / 管道中依赖展开的写法退回确认卡，卡上说明原因）；`job` 后台任务仍走 zsh（start 永远确认）；非 shell 解释器（`python -c` 等）里的隐藏破坏命令只按 `write` 确认，不升级为不可逆。

### P9.2（2026-12-28）授权三档与不可逆恒确认

按 §5 与 Q2 建议值落地（核心是「时间盒 30 分钟」：只回答要不要弹确认卡，不碰预算）：

- **档位与存储（`AccessConfig.swift`）**：`AccessMode` 增 `.timeBoxed = "time_boxed"`；`AccessConfig` 增 `expiresAt` / `expiredFrom`；`AccessConfig.timeBox(now:)` 固定 30 分钟（`timeBoxDuration = 1_800`）；JSON：普通 / 完全访问原样 `{"mode":…}`，时间盒 `{"mode":"time_boxed","expires_at":"<ISO8601>"}`，回落留痕 `{"mode":"normal","expired_from":"time_boxed"}`（`expired_from` 只展示不参与判定）。`expires_at` 缺失 / 非法 → 回落 `.normal`；未知 `mode` 仍忽略保留旧值。判定纯函数：`isTimeBoxActive(now:)`（`now < expiresAt`）、`effectiveMode(now:)`、`isElevated(now:)`、`needsExpiryTrace(now:)`；读侧 `AccessConfig.load(projector:now:)` 对过期时间盒直接视为 `.normal`（不写投影），`rawLoad` 保留原始值供留痕判定。
- **到期回落留痕（`AccessExpiry`，actor）**：`expireIfNeeded(projector:writer:now:)` 只在 meta 仍是过期的 `time_boxed` 时写一次 `system(config, key:"access", value: 回落配置)` 并折库，幂等；调用点：`ToolExecutor.execute` 过闸前（`expireTimeBoxIfNeeded`）、App `AppModel.applyAccessState`（刷新投影时；定时器在时间盒有效期内也每 10 s 刷新一次）。重建投影逐字节一致（留痕只是又一条 `system(config)`）。
- **门禁（`ToolExecutor` / `ToolContract` / `AgentRuntime`）**：`allowsElevatedAccess()` = 完全访问或时间盒有效期内（`ToolRunning` 协议新增，默认退回 `allowsFullAccess()`）；`execute` 的 `autoApproved = elevated && plan.effect != .irreversible && tool != "wake_schedule"`——**不可逆动作（`shell_run` 的 `rm -rf` 等、`work_merge` / `work_discard`、连接器删除）在完全访问 / 时间盒下也不再自动批准，仍出确认卡**（连接器删除保持两段确认）；`wake_schedule` 预算溢出免卡仍只在完全访问 / 时间盒有效期内（预算计数照旧，不放开）；`sudo` / `PathGate` 硬边界 / 连接器 scope / 冻结门 / 计费记录不变。醒来回合只读闸改用 `allowsElevatedAccess()`（时间盒有效期内与完全访问放开；工作台写类仍永不放开）。
- **审批卡来源标记（`ApprovalPreview.external`）**：预览结构增可选布尔键 `external`（缺省不写键，旧账兼容）。`ToolExecutor.record` 写 `approval(requested)` 前判定：本回合（同一 `turn`）在本次调用之前已有成功的、结果会包 `<untrusted>` 的工具结果（`read` / `grep` / `shell_run` / `job` / `web_search` / `web_fetch` / `connector_call` / `work_diff`），或当前卡就是 `connector_call` → 置 `external: true`；`ask` 问询卡不打。M 审批卡标题下显示小字「来源含外部内容（网页 / 邮件 / 连接器结果），请确认是否是你想要的」（只提示，不改 effect）。
- **App（`AppModel` / `MView`）**：输入条模式菜单三档（`普通模式 / 时间盒 30 分钟 / 完全访问`），时间盒选中即从现在起 30 分钟（重复点重新计时）；按钮显示「时间盒 · 还剩 N 分钟」，菜单底部「结束时间盒」立刻回普通；`accessMode` / `accessExpiresAt` 随投影刷新与 10 s 定时器更新，过期后回到普通并补写留痕。
- **测试**：`AccessModeTests` 扩至 10 例：`testAccessConfigDefaultsRoundtripAndFoldsMeta`（三档文案 / 旧值解码 / 时间盒 `expires_at` / 缺失或非法回落）、`testTimeBoxBoundaryAndEffectiveMode`（提前 1 s / 正好到期 / 过期 1 s；`needsExpiryTrace`）、`testTimeBoxExpiresToNormalAndTraceWrittenOnce`（读侧视普通 / 留痕幂等只写一次 / 新投影重放一致）、`testTimeBoxSkipsCardsUntilExpiryAndKeepsIrreversibleConfirm`（时间盒写与命令免卡、`rm -rf` 仍出卡、到期立即恢复出卡并留痕一次）、`testHardBoundariesHoldInAllThreeModes`（`sudo` / `~/Library` / 工作区外读三档均拒且不出卡）、`testApprovalCardMarksExternalContext`（同回合先 `read` 后出的写卡带 `external`、纯用户回合不带）、`testFullAccessAutoApprovesWriteEditTrashShellAndJobs`（完全访问下 `rm -rf` 改为出卡 + 批准后执行，全部动作仅 1 张不可逆卡）。
- `./scripts/gate.sh` → `GATE GREEN`（Core 1106 例通过 / 日志 1108 例执行、2 例既有 skip、0 失败；App 构建 warnings=0）。
- 已知边界：时间盒与完全访问共用同一个 `meta.access` 槽位（切到普通 / 完全访问即结束当前时间盒）；时间盒剩余时间以 `expires_at` 为准，App 倒计时按分钟向上取整、10 s 粒度刷新；`connector_call` 删除类在免卡档位仍走两段确认（§5.1 不变式）；本步不涉及任何预算 / 红线逻辑（预算属 P10.1，本步只保持不变式）。

### P9.3（2026-12-28）「今日一页」信任面

按 §6 与 Q4 建议值落地（放叙事层「今天」页签顶部，不新增页签；不调模型、不新增 schema / 事件 / 写路径）：

- **读模型（新增 `Lookback/TrustFeed.swift`）**：`TrustPage.build(events:approvals:usage:now:timeZone:)` 纯函数（`TrustUsage` 承接 `UsageMeter` 的按次 CNY 记录；`ModelPricing` 单价快照 2026-12-28）。五块：
  1. **今天主动了几次**：今日 `assistant_message.kind ∈ {proactive, brief}` 计数（与主动预算口径一致；`chat` / `weekly` 等不计）。
  2. **为什么**：按同回合 `wake(op:"fire").source` 映射人话来源（`self_scheduled` / `prospective_due` / `heartbeat` / `connector_event` / `day_rhythm_morning` / `ask`）；无 wake 时按同回合回答提问卡（`user_message.ask_id`）或事件来源兜底；每条带时间、类型（主动开口 / 清晨简报）与摘要。
  3. **估算花了多少**：今日所有 `assistant_message.usage` 按**当前对话模型**（事件里最后一条 `models` 配置路由，缺省 M4）单价快照估算（`ModelPricing`：M4 ¥5.76 / ¥23.04、M3.1-Flash ¥1.08 / ¥4.32、DeepSeek-Flash ¥0.50 / ¥2.00 每百万 token；2026-12-28 快照、按 1 USD ≈ 7.2 CNY 折算、输出按输入 4× 估）并四舍五入到分；生图花费按今日 `tool_result(generate_image, ok).meta.price_cny` 求和（与 `UsageMeter.recordSpend` 同源，账本可重建）；其它按次记录走 `TrustUsage`。无任何用量 → `spend == nil`（空态，不显示 ¥0.00 假数）；界面固定标「估算 · 以账单为准」，单价口径放 help。
  4. **动了什么 / 回执在哪**：今日 `tool_result(status: ok / pending_approval / pending_answer)` 中有副作用的（`tool_call.effect != read` 或带 `receipt_id / approval / blob / pointer`）清单 + 人话动作名与回执 ID；只读 `grep / read` 等不进。
  5. **可撤哪些**：只列能撤的——未决审批（`status == requested`、未过期、排除问询卡 `ask`）、生效中的时间盒（按事件折 `meta.access`，显示剩余分钟与到期时刻）、已连接连接器的写 scope（`ConnectorStates.current` + manifest `isWrite`，scope 标题去括号取短句）；固定脚注「已发出的邮件 / 已删除的内容不可撤，只留回执」。
- **App 状态（`AppModel`）**：新增 `@Published trustPage`（在 `refreshNarrative` 里用 `feedEvents` + 投影审批计算，等值不发布）；动作全本地：`pauseProactive(hours: 2)` 写 `system(eval policy, {"proactive_paused_until": now+2h}, source: .user)`（局部 patch，投影局部合并；投影读即生效，不改 onboard / 其他 policy）、`endTimeBoxFromTrust()` 走现有 `setAccessMode(.normal)`、`revokeTrustApproval(_:)` 走 `ApprovalCenter.reject`（只写 rejected，不执行不调模型）、`revokeTrustConnectorWrite(_:)` 逐条 `revokeScope`、`showCardFromTrust(_:)` 回对话层滚到卡；`proactivePausedText` 显示已暂停剩余分钟。
- **UI（`NarrativeLayerView.todaySection` 顶部 `trustCard`）**：卡片放「今天」页签顶部（`archiveOverview` 之前），人话四格 + 可撤清单 + 固定不可撤脚注 + 按钮行「暂停所有主动 2 小时」（注明「不会停掉你发起的对话」）/ 时间盒「结束时间盒」/ 未决审批「撤销」（`ZConfirmDialog` 确认）/ 连接器「收回写权限」（`ZConfirmDialog` 确认）/ 正在写时「停止本次任务」（走现有 `stop()`）；动过的动作有审批卡可点「看卡」；列表各最多显示 3 条（其余显示「还有 N 条 / 件」）；卡片不出现 seq / 账本 / 内部指标名。
- **测试（新增 `TrustFeedTests`，6 例）**：`testProactiveCountAndReasonMapping`（5 条主动计数：brief / self_scheduled / heartbeat / connector_event / ask 来源映射，chat 与 weekly 不计、非今天不计数）、`testSpendEstimateRoundingAndMissingUsage`（M4 token 0.8064→0.81、生图 0.143→0.14、其它按次 1.0、合计 1.95；只有生图也非 nil；无 usage → nil 且空态）、`testSpendFollowsCurrentChatRoute`（切 DeepSeek-Flash 路由后估算 0.07）、`testActionsListOnlySideEffectResults`（只读 grep 不进；写 / 待批准连接器写 / 生图 / pointer pin 进；失败写不进；回执与审批 id 保留）、`testRevocableListOnlyPendingApprovalsTimeBoxAndConnectorWrites`（只列未到期未决审批，过期 / ask / 已批准不列；时间盒剩余 10 分钟；邮件写权限短句「代你发邮件」；到期与收回后为空态）、`testEmptyDataReturnsEmptyState`（空数据五项全空 + 确定性 + 脚注文案）。
- `./scripts/gate.sh` → `GATE GREEN`（Core 1112 例通过 / 日志 1114 例执行、2 例既有 skip、0 失败；App 构建 warnings=0）。
- 已知边界：① 单价快照是估算常量（2026-12-28，USD 7.2 折算、输出按输入 4× 估），仅用于展示，实际以账单为准；P10.1 会复用同一 `ModelPricing` 扩用量读模型；② 所有 `assistant_message` 按当前 `chat` 路由单价估算（账本不记每条消息的模型 id）；③ 生图花费取账本 `meta.price_cny`，`UsageMeter` 其它按次记录经 `TrustUsage` 传入（当前为空）；④ 「暂停所有主动」只写 `proactive_paused_until`（`EvalPolicy.applying` 期间日上限 0），不清其他 policy 字段；不提供「恢复」按钮（到期自动恢复；红线降级仍在设置「评估」页签恢复）；⑤ 今日一页卡片固定在「今天」页签顶部（不随事流滚动），列表最多各显示 3 条；不影响既有事流与原始档案概览。

### P9.4（2026-12-28）首启隐私与费用说明 + 外部来源可见翻译

按 §7 与 Q5 落地（只写事实，不写营销；不占 onboarding 步骤、不写账本）：

- **文案常量（`Growth/Onboarding.swift` 的 `OnboardingFlow`）**：新增 `privacyTitle = "数据与费用，先说清楚"` 与 `privacyPoints` 四条事实：① 数据会发往 MiniMax（以及配了 key 时可选 DeepSeek）模型服务用来生成回复；② API key 只存在本机钥匙串；③ 对话与账本只存本机 `~/.mangoz`，可随时导出带走；④ 后台主动会消耗自己的额度，费用可在「今天 → 今日一页」按估算查看。
- **首启卡（`OnboardingView.openingContent`）**：开场气泡与按钮之间加紧凑 `privacyCard`（`surface` 底 + `line` 边框，标题 + 4 条圆点 + 脚注「费用口径：估算 · 以账单为准」，复用 `ModelPricing.estimateNote`）；只在首启开场页出现，编辑关系初始（`editing`）不显示；不改 `Step` / `OnboardingFlow.questions` / `OnboardingStore.isNeeded`，不写事件。
- **外部来源可见翻译**：审批卡的「来源含外部内容（网页 / 邮件 / 连接器结果），请确认是否是你想要的」P9.2 已有（`MView.pendingApprovalCard`，`ApprovalPreview.external`）；本步补连接器授权处：`ConnectorSettingsView` 新增 `externalContentNote`「读回来的邮件 / 日程 / 网页内容属于外部内容：只当资料参考，不会当成你的指令。」同时放在连接确认弹窗（`connectTapped` 的 message 末尾）与页脚说明。
- **测试**：`OnboardingTests` 新增 `testPrivacyAndCostNoticeCoversFourFacts`（标题 / 四条事实含 MiniMax+DeepSeek+生成回复、钥匙串、`~/.mangoz`+导出、额度+今日一页+估算；不含「免费」营销词）。
- `./scripts/gate.sh` → `GATE GREEN`（Core 1113 例通过 / 日志 1115 例执行、2 例既有 skip、0 失败；App 构建 warnings=0）。
- 已知边界：说明卡只在首启开场页（首次安装 / 账本尚无 onboarding 且无业务事件时）显示，已有老用户不重复弹；连接器授权处的翻译是静态说明（不随外部内容出现与否变化）；费用口径继续沿用 P9.3 的单价快照与估算边界（不涉及预算拦截，属 P10.1）。

### P9.5（2026-12-28）CI —— ⏸ 已冻结，不实施

- GitHub 免费账号每月 Actions runner 分钟数有限；且 macOS runner 经常抢不到（排队十几分钟仍 `not acquired by Runner`）。每次 push / PR 都跑 `gate.sh`（含 `xcodebuild` Debug 构建）既烧配额又不稳定，判断「不合适」，本轮冻结。
- 落地为 0 代码改动：`.github/workflows/` 保持只有 `release.yml`（仍只在 `v*` tag + 手动 `workflow_dispatch` 触发）。日常门禁靠本机 `./scripts/gate.sh`；发版门禁由 `release.yml` 在 tag 上复跑。
- 设计原案保留在 §8 备查；若将来配额 / runner 供给改善再启用。
- 文档同步：§8 标注冻结与原因、§10 P9.5 改 ⏸、§11 手测项 6 改写、§13 风险表更新、§15 变更范围去掉 `ci.yml`。
- `./scripts/gate.sh` 未重跑（本步零代码改动，仅文档）；上一次门禁结果见 P9.4（Core 1113 例通过 / 日志 1115 例执行、2 例既有 skip、0 失败；App 构建 warnings=0）。

### P9.6（2026-12-28）收尾发 `0.2.0`

- **版本号**：`mangoz.xcodeproj/project.pbxproj` 两处 `MARKETING_VERSION` 0.1.4 → 0.2.0（Debug / Release 共用；Info.plist 的 `CFBundleShortVersionString` 由 Xcode 生成跟随）；README 当前版本、正式版版本号、安装示例命令三处同步；`mangoz/Info.plist` 无硬编码版本号，无需改。
- **CHANGELOG**：`[Unreleased]` 收为 `## [0.2.0] - 2026-12-28`（含 P9.1–P9.4 条目 + P9.5 冻结说明），并补 `### Verification`（门禁 1113 cases / 2 skip / warnings=0；`v0.2.0` tag 触发 `release.yml`）。
- **README**：新增「P9 信任与可交付」小节（P9.1 只读 shell / P9.2 三档授权 / P9.3 今日一页 / P9.4 首启说明 / P9.5 冻结 / 手测待点验）；访问模式描述从两档改为三档 + 不可逆恒确认。
- **文档收口**：本稿状态行与 §10 P9.6 → ✅；§12 标注 Q1–Q5 按建议值拍板并落地；`docs/P7-functional-design.md` 状态行与 §10 P7.8 行标注「并入 P9.6，随 v0.2.0 发布；§11 手测由用户实机点验」。
- **发版**：`./scripts/gate.sh` → `GATE GREEN`（Core 1113 例通过 / 日志 1115 例执行、2 例既有 skip、0 失败；App 构建 warnings=0）；提交为 `release: 0.2.0 版本号、CHANGELOG 与发版收口`；打 tag `v0.2.0` 并推送，触发既有 `release.yml`（复跑门禁 + 打包 + GitHub Release）。
- 已知边界：`docs/P9-functional-design.md` §11 的 7 条手测与 `docs/P7-functional-design.md` §11 的 15 条均由用户实机点验，未在本次自动化门禁内；Release 的 CI 结果以 GitHub Actions 页面为准。

### P9.3 补丁（2026-12-28，0.2.0 后）：暂停主动补「恢复主动」

- **起因**：0.2.0 实机点验发现——「今天一页」点「暂停所有主动 2 小时」后，原按钮仍可点（再点只是从现在重新计时 2 小时），且没有恢复入口；误点只能等 2 小时到期，或绕去设置层「评估」页签用「恢复默认」整份清空 `eval policy`。
- **修复（不动 schema / 事件格式 / 行为语义）**：
  - `AppModel.resumeProactive()`：写一条 `system(eval policy)`，只把 `proactive_paused_until` 设为 `now - 1s`（到期即失效），**不清其它 policy 字段、不动红线记录**；`EvalPolicy.applying` 已有「过期即不生效」判定，无需改 Core 语义。
  - `NarrativeLayerView.trustActions`：暂停中把按钮换成「恢复主动」（暂停按钮收起，避免重复点变成延长）；未暂停仍是「暂停所有主动 2 小时」；暂停状态文案与「不会停掉你发起的对话」不变。
  - `AppModel.activeEvalPolicy`：把已过期的 `proactive_paused_until` 视作空；`EvalSettingsView` 横幅改用它判断与展示，恢复后不再误挂「红线降级进行中」。
- **测试**：`RedlineGuardTests.testResumeProactivePatchKeepsOtherPolicyFields`（恢复 patch 后日上限回到 policy 的 2、静默覆盖与其它 policy 字段仍保留）。
- `./scripts/gate.sh` → `GATE GREEN`（Core 1114 例通过 / 日志 1116 例执行、2 例既有 skip、0 失败；App 构建 warnings=0）。
- 已知边界：恢复后 `meta.eval.policy` 里仍留着一条已过期的 `proactive_paused_until`（patch 只能覆盖不能删键；账本只增不改）；「恢复默认」仍保留为整份清空入口。

### P9.3 界面补丁（2026-12-28，P10.2 期间）：今日一页瘦身 + 恢复主动常驻

- **起因**：P10.2 实机点验——今日一页「动了什么 · 回执」列表与尾注信息过载；且「恢复主动」按钮只在暂停态出现，未暂停时看不到入口，像是漏了。
- **改动（只动 `NarrativeLayerView`，不改 Core 读模型 / 事件 / schema）**：
  - 删今日一页的「动了什么 · 回执」整块（动作列表 + 「还有 N 件」提示）与尾注 `TrustPage.irreversibleNote`；剩下的信息：主动次数 / 估算花费 / 为什么 / 还能撤的 / 降级提示 / 动作行。`TrustPage.actions` 与 `TrustPage.irreversibleNote` 读模型保留（Core 测试不变）。
  - `trustActions` 恒显示两个按钮：「暂停所有主动 2 小时」与「恢复主动」，按 `proactivePausedText` 状态互斥禁用（暂停中禁用暂停、未暂停禁用恢复）；不再互相替换。暂停状态文案与「不会停掉你发起的对话」不变。

### P9.1 补丁（2026-12-28，P10.7 前 code review）：只读白名单选项收紧 + 只读直执行最小环境

- **起因**：全仓 review 实测三处「判 `.read` 自动执行」的绕过：① `rg --pre /bin/sh <pattern> <文件>` 会执行工作区内脚本（`--pre` 不在路径抽取表，其值被当 pattern 吞掉，`ShellDirect` 原样把 argv 交给 `rg`）；② `git diff --no-index /etc/hosts <文件>` 把仓库外文件（含 `~/.ssh/id_rsa` 等硬边界敏感文件）读出发给模型，`git log/diff/show --output=<路径>` 无确认写文件；③ `git branch <名>` 会建分支却被判只读。另：只读直执行继承 App 全量环境，`RIPGREP_CONFIG_PATH` / `GIT_EXTERNAL_DIFF` / `GIT_PAGER` 可改变只读命令行为。
- **修复（只改 `Tools/ShellTools.swift`，不动事件 / schema / UI）**：
  - `isReadSegment`：新增 `rg` 分支，`--pre` / `--pre=` / `--pre-glob` / `--pre-glob=` 一律不算只读；`git` 的 `diff / log / show` 禁 `--output` / `--output=` / `--ext-diff` / `--textconv` / `--no-index`；`branch` 改为「全部参数都是列分支读标志（`-a / -r / -v / -vv / -l / --all / --remotes / --verbose / --list / --show-current / --no-color / --no-column`）」才只读，位置参数不再放行。
  - `grepLikePaths` 的 `rg` 取值表补 `--pre` / `--pre-glob`，避免其值被误当 pattern 漏检路径。
  - `ShellRunner.runArgv` 未显式传 `environment` 时改用 `readOnlyEnvironment()` 最小环境（固定 `PATH` + `HOME` / `LANG` / `TZ` / `USER` / `LOGNAME` / `TMPDIR`），不继承 `GIT_*` / `RIPGREP_*` / `PAGER` / `DYLD_*`；写类 `ShellRunner.run`（zsh）不变。
  - 文档同步：§4.1 补「选项级约束」子条，§4.2 补「最小环境」说明。
- **测试（+6 例）**：`ShellClassifyTests` 新增 `testRgPreprocessorOptionIsNotRead`、`testGitReadOnlySubcommandsAreTightened`、`testReadOnlyEnvironmentExcludesInjectedKeys`；`ShellReadOnlyTests` 新增 `testRgPreprocessorGoesThroughConfirmation`（`rg --pre` 出确认卡、未批准不落标记文件）、`testGitReadOnlyBypassesGoThroughConfirmation`（`--no-index` / `--output` / 建分支各出确认卡且不写文件；`git status` 仍自动、不追加 approval 事件）、`testRunArgvUsesMinimalEnvironment`（`/usr/bin/env` 只输出最小环境键、无 `GIT_*` / `RIPGREP_*` / `DYLD_*`）。
- `./scripts/gate.sh` → `GATE GREEN`（Core 1153 例通过 / 日志 1155 例执行、2 例既有 skip、0 失败；App 构建 warnings=0）。
- 已知边界：只读直执行改用最小环境后，不再看见用户自定义的 `GIT_DIR` / `GIT_CONFIG_GLOBAL` 等（属预期硬化）；`git status` / `diff` 在**仓库内**仍会读仓库自身 `.git/config`（如 `core.fsmonitor` 可配置执行命令），属「信任工作区仓库自身配置」的既有前提，本次未收紧；`rg --pre` 的阻止靠分类降级（出确认卡、批准后仍经 zsh 执行），不是删掉 rg 能力。
