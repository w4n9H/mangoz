# MangoZ 功能设计文档 · P2b（模型与思考强度：按场景切模型）

> 状态：草案 v1 · 2026-12-18 · 待开工（P2b.1–P2b.4 均未动）
> 前置：`docs/P0-functional-design.md` v1.1（D8 路由 / D9 纪律）、`docs/P1-functional-design.md`（设置窗、Keychain、`MiniMaxClient`、`ModelClient` 协议）、`docs/P2-functional-design.md`（§8.2 装配 / §8.5 夜间整理 / §8.6 启动）；复用出处 `[MX]` 见 P0 §7（`~/Code/mangox/mangox/Models/ProviderPresets.swift`）。
> 定位：**P2 的请求补丁**（与 P2a 的输入补丁并列）——不改账本结构、不改装配顺序、不改 `ModelClient` 协议形状；只让「每类调用用哪个模型、想多深」成为可配项并在快照里可还原。
> 前提（2026-12-18 boss 确认）：**三个模型都在 MiniMax 官方同一端点、同一把 key 下可选**——`M4` / `DeepSeek-Flash-1214` / `M3.1-Flash`。`DeepSeek-Flash-1214` 是 MiniMax 官方部署的模型，**不是另一套 DeepSeek API、不新增 provider、不新增 key**。

## 1. 目标与验收

设置窗里每个场景各选一个模型和思考强度：对话用一只、夜间整理用一只、心跳判定用一只；换模型不动人格稳定层、不写旧行、重启 / 重建后配置还在；每轮快照说得清「那一轮用的哪个模型、什么强度」。

必须同时成立：
1. **按场景独立路由**：`chat`（对话 + P3 起的工具 loop）/ `nightly`（夜间三次调用）/ `heartbeat`（P4 心跳判定，P2b 只落配置不调用）三场景各自 `{model, thinking}`；改一个不影响另外两个。
2. **配置是账本事件**：每次改动追加 `system(op:"config", key:"models", value:…)` 一行，旧行不动；投影折到 `meta.models`，启动 / 重建 / 删库重放后读回同一份；改回原值也留一行。
3. **模型目录 = MiniMax 官方三只**：`M4` / `DeepSeek-Flash-1214` / `M3.1-Flash`（设置窗这三个名字；实际请求的 model id、支持档位、思考参数名 **P2b.1 用真 key 探针实测后写进目录**，本文不编造）。同一端点 `https://api.minimaxi.com/v1`、同一把 key（Keychain `app.mangoz.minimax / apiKey`）。
4. **思考强度按模型生效**：`ThinkingLevel` 七个契约 token（`off/minimal/low/medium/high/xhigh/max`，同 `[MX] AgentTransport.swift:229–250`）里只展示该模型实测支持的档，不支持的档不出现；请求体字段名 / 取值由每模型编码表写对。
5. **快照可回放**：`SnapshotDocument` 加 `thinking` / `request_params`（不含 key），`model` 沿用并写实际请求的 model id；旧快照缺字段可读（可选字段）。
6. **思考不进账本**：`reasoning_content` 只在内存里（`ModelResponse.reasoning`），P3 tool loop 同回合内原样带回；账本 `assistant_message.text` 只有正文、快照 messages 只有正文；usage 照记。
7. **不自动降级**：路由到的模型调用失败（404 / 401 / 429 / 超时 / 空回复）就按原口径失败并写清原因，不悄悄换另一只——否则快照和实际请求对不上。
8. **key 只有一把**：沿用 `app.mangoz.minimax / apiKey`；账本 / 日志 / 快照 / 导出包里不出现 key；没配 key 时三只模型都不可用，S 状态行仍是「还没配 key（打开设置…）」。

## 2. 范围

**做**：模型目录（3 只：展示名、请求 id、支持思考档、默认档）；`ThinkingLevel` 与每模型思考参数编码表；`ModelRequest` 扩 `thinking / sampling` + 请求体编码；`ModelResponse.reasoning`；`ModelRoutes`（三场景配置，默认值 + 校验）；`system(op:"config")` 事件 + 折叠到 `meta.models`；`SnapshotDocument` 加字段；设置窗重做（三场景行 + MiniMax key）；`AgentRuntime` / `NightlyOrganizer` 从 `routes` 取模型；单测（编码、配置、快照、不降级）。

**不做**：M 输入条 / 气泡上的模型 pill 或临时切换（先只在设置窗，后续看 dogfood 需要再说）；回合中途换模型；按场景拆更细（比如抽检单独选模型——先合在 `nightly`，要拆就多一行场景）；自动 fallback / 降级链；`/models` 动态拉取（目录是代码里 3 条，加模型 = 改表）；token / 费用上限（P4 `UsageMeter`）；工具 / 循环（P3）；心跳本体（P4）；离线回归集模型选择（P7）；第二家 provider / 第二把 key（不做——三只都在 MiniMax 一个端点）。

## 3. 工程骨架（增量）

```
MangoZCore/
  Sources/
    MangoZCore/
      Runtime/
        ModelClient.swift          改 ModelRequest 加 thinking / sampling；ModelResponse 加 reasoning
        ModelCatalog.swift         新增 3 只模型表 + ThinkingLevel + 每只支持档 / 默认档
        ThinkingEncoding.swift     新增 每模型思考参数编码表（P2b.1 实测后填）
        ModelRoutes.swift          新增 三场景路由值型 + 默认 + 校验 + 从 meta.models 读
        MiniMaxClient.swift        改 请求体按 ModelRequest 编 thinking / sampling；解析 reasoning_content → reasoning
        AgentRuntime.swift         改 发请求用 routes.chat；快照文档写 model / thinking / params
        SnapshotStore.swift        改 SnapshotDocument 加 thinking / request_params（可选解码）
        Projector.swift            改 system(config) 折叠 meta.models
        LedgerPayloads.swift       改 SystemPayload 加可选 config 段（宽松；旧行无此字段）
      Narrative/
        NightlyOrganizer.swift     改 三次 Flash 调用取 routes.nightly（`ModelCatalog.flash` 退为默认值）
  Tests/MangoZCoreTests/
    ModelCatalogTests.swift · ModelRoutesTests.swift · ThinkingEncodingTests.swift
    （扩展 ProjectionTests 配置事件与 Golden；SnapshotStoreTests 新字段与旧文档兼容；MiniMaxClientTests 请求体）
mangoz/
  SettingsView.swift / SettingsWindow.swift  重做：三场景（模型 + 思考强度）+ MiniMax key；内容约 460×约 360
  AppModel.swift                             改 routes 状态（从投影读 / setRoute 写配置事件）；其余 key 逻辑不变
  PanelController.swift                      改 openSettings 尺寸
```

纪律沿用 P1 §3：Core 不 import SwiftUI / AppKit；网络仍只走 `ModelClient` 协议（`MiniMaxClient` 一个实现，三只模型同一 baseURL / 同一 key）；第三方依赖 0。

## 4. 磁盘 / 配置

- 不新增 Keychain service、不新增 baseURL：三只模型都打 `https://api.minimaxi.com/v1/chat/completions`，同一 `Bearer` key（Keychain `app.mangoz.minimax / apiKey`）。
- `~/.mangoz/` 目录不变；新增的持久态只有 `meta.models`（投影，可重建；来源是账本 `system(op:"config")` 行）。
- 模型目录（代码表，展示名来自设置窗三选一；请求 id / 档位 / 编码 P2b.1 实测填准）：

| 展示名 | 角色 | 备注 |
|---|---|---|
| `M4` | 对话默认 | MiniMax 旗舰；P0/P2 里写的 `MiniMax-M4` 是候选 id，以实测为准 |
| `DeepSeek-Flash-1214` | 夜间整理默认 | MiniMax 官方部署的 DeepSeek Flash（1214 版本）；不是 DeepSeek 直连、不走 DeepSeek key |
| `M3.1-Flash` | 心跳判定默认 | P0/P2 里写的 `MiniMax-M3.1-Flash` 是候选 id，以实测为准 |

- 默认路由（沿用 D8 的「贵活 / 便宜活」并落到三只模型；狗粮后按成本 / 质量再调，改默认 = 改 `ModelRoutes.defaults`）：

| 场景 | 默认模型 | 默认思考 | 用在哪 |
|---|---|---|---|
| `chat` | `M4` | 模型默认档（待探针定，倾向 `medium` 或 `high`） | P1/P2 对话；P3 工具 loop |
| `nightly` | `DeepSeek-Flash-1214` | 低档 | P2 §8.5 三次调用（情景 / 提案 / 抽检） |
| `heartbeat` | `M3.1-Flash` | 低档 / 关（待探针，优先选最低可用档） | P4 心跳「有事吗」31 次/天 |

## 5. 事件与配置折叠

- 事件：`type: system`, `source: system`，payload 在 `SystemPayload` 上**只增**可选段：

```json
{"op":"config","key":"models","value":{
  "chat":{"model":"MiniMax-M4","thinking":"high"},
  "nightly":{"model":"deepseek-flash-1214","thinking":"low"},
  "heartbeat":{"model":"minimax-m3.1-flash","thinking":"low"}}}
```

（上面 `value` 里的 model id 是示意候选，P2b.1 实测后写成实际 id 常量。）

- 宽松解码：旧 `system` 行没有 `key` / `value` → 忽略；未知 `key` 忽略。`detail` 留空字符串。
- 折叠（`Projector`）：`system(op:"config", key:"models")` → `meta['models'] = value 的确定性 JSON`（键序固定），同时 `events` 行照写。`rebuild` 逐条重放后 `meta.models` 回到最后一个配置；`ModelRoutes.load(projector)` 读不到就返回 `defaults`。
- 写入校验：`ModelRoutes.validate()`（model 在目录三只里、thinking ∈ 该模型支持档）；不合法不 append。UI 只给合法选项，单测直接调校验。
- `P0`/`P2` 里写死的 `ModelCatalog.chat` / `ModelCatalog.flash` 保留为默认常量，运行时一律从 `routes` 取。

## 6. 请求与快照

- `ModelRequest`：`model`、`messages`、`stream`（仍 `false`，P3 接 SSE 不改形状）、`thinking: ThinkingLevel?`（nil = 不传该参数，用服务端默认）、`sampling: JSONValue?`（MiniMax 固有参数，如 `{"reasoning_split":true}`——不传思考会混进正文 `[MX ProviderPresets.swift:20,90–97]`）。
- 思考参数：`ThinkingEncoding` 按 model 给 `(field, value)`；字段名 / 取值 **P2b.1 探针实测**（MiniMax 对三只模型不一定同名同档）。探针结论写进表 + 单测；不猜。
- 响应：`ModelResponse.reasoning: String?`（取 `message.reasoning_content`，无则 nil）；`AgentRuntime` 不写入账本、不写快照 messages；P3 tool loop 在同一回合内回传。
- 异常沿用 P1 口径（401 → `unauthorized` 置 `keyRejected`、429、5xx、超时、空回复）；新增一条 `.unknownModel(name:)` 仅用于配置被绕过 / 目录缺项，`shortReason` 给「模型不在目录里」。
- 快照文档：`SnapshotDocument` 加 `thinking: String?`、`request_params: JSONValue?`（旧文件缺字段解码为 nil）；`model` 写实际请求的 model id。`context_snapshot` 事件 payload 不变（hash / system_version / blocks）。
- 缺 key：沿用 P1——没配 key 发消息不落账，状态 `missingKey`，S 状态行「还没配 key（打开设置…）」。

## 7. 交互规格（设置窗重做）

- 窗口：标准 `NSWindow`（P1.7 同款 `.titled,.closable` + `titlebarAppearsTransparent` + 纸色底），内容约 460 × 约 360（窗框 +28 标题栏）；单实例复用；ESC / 关闭按钮关闭。尺寸以最终控件高度定，样式照 `Theme.swift` tokens。
- **区块 1 · 模型与思考**（即时保存，无保存按钮）：三行，一行一个场景：

  | 场景 | 模型（下拉，三选一） | 思考强度（下拉，仅该模型支持档） |
  |---|---|---|
  | 对话 | M4 / DeepSeek-Flash-1214 / M3.1-Flash | 关 / 低 / 中 / 高 / …（该模型支持档） |
  | 夜间整理 | 同上 | 同上 |
  | 心跳判定 | 同上 | 同上 |

  - 切到某模型后，思考下拉按该模型支持档重建（当前强度不在新模型支持档里 → 回落到该模型默认档并随同一次配置事件写下去）。
  - 改动 → 校验 → `AppModel.setRoute(scene:model:thinking:)` → 追加 `system(config)` 折库 → 下一回合 / 下一晚生效；写失败在该行下方小字说明（不吞）。
  - 没配 key 时三行仍显示当前选择，区块底部一行提示「还没配 key，先在上面填 MiniMax key」（灰）。
  - 底注一行：`思考强度影响延迟和用量；对话更换模型不影响她记得的东西。`
- **区块 2 · MiniMax API key**：沿用 P1.7——SecureField + 状态点（已配绿 / 未配灰 / 校验失败红）+ 保存按钮；保存成功清空输入、状态点变绿；401 置红；空串拒绝；`MANGOZ_SKIP_KEYCHAIN=1` 继续有效。
- M 面板 / S 小窗 / 气泡尾注 `§seq` 不改；不加模型 pill。

## 8. 分步与状态

| 步 | 内容 | 状态 |
|---|---|---|
| P2b.1 | 探针与目录：真 key 实测三只模型的准确请求 id（`M4` / `DeepSeek-Flash-1214` / `M3.1-Flash` 在 API 里的 model 字段）、支持思考档、思考参数字段名与取值、`reasoning_content` 行为；结果写进 `ModelCatalog` / `ThinkingEncoding` 表 + `ModelCatalogTests` | ⏳ 未开工 |
| P2b.2 | Core 请求层：`ModelRequest.thinking / sampling`、`ModelResponse.reasoning`、请求体编码、错误映射（含 `.unknownModel`）；`ModelCatalogTests` + `ThinkingEncodingTests` + `MiniMaxClientTests` 扩展（请求体含思考字段 / `reasoning_split` / 不落 reasoning） | ⏳ 未开工 |
| P2b.3 | 配置与投影：`ModelRoutes`（默认 / 校验 / load）+ `SystemPayload.config` + `Projector` 折 `meta.models` + Golden / 重建；`AgentRuntime` 用 `routes.chat`、快照新字段、旧快照兼容；`NightlyOrganizer` 用 `routes.nightly` | ⏳ 未开工 |
| P2b.4 | 设置窗与 AppModel：三场景行（模型 + 思考）+ MiniMax key；`setRoute` 追加配置事件；实机手测 + README 更新 | ⏳ 未开工 |

## 9. 门禁与手测

`scripts/gate.sh` 不变。必须有的单测（先红）：
- 目录 / 档位：三只模型都在；每只 `supportedThinking` 非空且 ⊆ 七档、默认档 ∈ 支持档；`ThinkingEncoding` 对每只产出确定字段（P2b.1 表驱动）。
- 配置：`system(config)` 折进 `meta.models`；多次配置取最后一条；旧 `system(start/stop/rebuild)` 行不受影响；删库重建后 `meta.models` 与原库相等（Golden）；非法模型 / 档位被 `validate` 拒、不 append；旧配置（缺字段 / 未知 key）宽松读。
- 请求：`routes.chat` 换成 `DeepSeek-Flash-1214` 时发到同一 host，请求体 `model` 与思考字段正确；`routes.nightly` 三次调用都按夜间模型；`thinking=nil` 不带该字段；未知 model 抛 `.unknownModel`。
- 快照：新文档含 model / thinking / params；旧文档（无字段）解码成功；`reasoning_content` 不出现在快照 messages 与 `assistant_message` payload。
- 不降级：路由模型 404 / 401 直接失败，不出现第二个模型请求（mock 断言只打了一次）。

手测：
1. 设置窗：三场景行 + MiniMax key 显示正常（约 460 宽不挤）；默认路由为 `M4` / `DeepSeek-Flash-1214` / `M3.1-Flash`。
2. 把「对话」切到 `DeepSeek-Flash-1214`：账本多一行 `system(config)`；发一句成功回复；`snapshots/` 新文件 `model` / `thinking` 对得上；`meta.models` 已是新值。
3. 退出重启 / 删 `db/mangoz.sqlite` 重启：设置窗仍显示切后的路由（从 `meta.models` 读回；重建后一致）。
4. 思考档：切换模型后不支持的档不出现 / 回落默认档并落一行配置；请求体按 P2b.1 实测字段带上正确值（日志只打 model + thinking，不打 key）。
5. 不配 key：三只都不可用；发消息不落账，S 状态行「还没配 key（打开设置…）」。
6. 错 key 401：设置窗状态点变红；换正确 key 保存后转绿。

未验（P2b.1 开工前必做）：三只模型在 API 里的准确 model 字符串、支持思考档与参数名 / 取值、`reasoning_content` 行为；真 key 只需现有 MiniMax 一把。

## 10. 已知风险 / 遗留

- **模型 id / 档位是探针产物**：本文不写死；P2b.1 实测结果落表；若某只模型不带思考参数，就只在目录里把它标成「不支持思考」、UI 不显示强度下拉。
- **默认搭配是暂定**：chat=`M4`、nightly=`DeepSeek-Flash-1214`、heartbeat=`M3.1-Flash`；成本 / 质量看 P7 记分卡再调，界面随时可改。
- **切换不保证缓存命中**：换模型后该模型的 prefix cache 是冷的（稳定层字节不变但服务端缓存按模型计），首轮会慢 / 贵一点；提示文案已写清。
- **`reasoning_split` 是 MiniMax 固有参数**：放 `sampling`，由 `MiniMaxClient` 写进请求体；不传给调用方。
- **不自动降级**：路由到的模型挂了（401 / 404 / 429 / 超额）就失败并写清原因，不悄悄换一只——否则快照和实际请求对不上。
- **`heartbeat` 场景 P2b 只备不用**：等 P4 WakeScheduler 接；P2 的夜间触发（`NightlySchedule`）不改，只把三次调用换成 `routes.nightly`。
- **设置窗变高**：P1.7 的 380×204 尺寸被 P2b 改写；P1.7 的单窗口复用 / 透明标题栏坑（内容安全区 28pt 等）继续适用。
