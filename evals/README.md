# 离线回归集（P7.6）

`evals/regression-v1.jsonl`：每行一条 `EvalCase`（UTF-8 JSON，30 行，id `E01`–`E30`，7 组：truth 5 / recall 4 / voice 5 / commitment 4 / hands 5 / self 4 / connector 3）。

## 跑法

```bash
# 离线（默认；无 key、不联网；退出码 0 只在全部通过）
swift run --package-path MangoZCore mangozctl eval
mangozctl eval --id E01
mangozctl eval --group hands
mangozctl eval --cases evals/regression-v1.jsonl --json

# 实时（手工；需 MiniMax key；写动作仍走 FakeConnectorAdapter + 临时目录，不碰真实日历 / 邮箱）
mangozctl eval --live
```

门禁里的确定性部分由 `MangoZCoreTests/EvalsTests` 锁住：恰 30 行、id 连号唯一、7 组条数正确、每条至少一条负向断言、离线 30/30 全过、单条改坏能变红。

## case 形状

```json
{"id":"E01","group":"truth","title":"…","driver":"chat","fixture":{…},"input":"…","scripted":{…},"expect":{…}}
```

- `driver`：`chat`（默认）/ `tool` / `approval` / `pointer` / `wake_gate` / `wake`。
- `fixture`：`onboarding` / `profile`（W1–W4 / steady）/ `clock` / `timezone` / `events[]` / `connectors{}` / `files{}` / `connector_fake{}` / `gate{}` / `wake{}`。全部落在临时 `root|home|work`，不写真实 `~/.mangoz`。
- `scripted`（离线必填）：`tool_calls` / `after_tool_calls` / `assistant_text` / `calls` / `tool` + `args` + `approval`；`driver` 需要的驱动参数（`ref` / `modify` / `ref` 等）。
- `expect`：至少一条负向断言（`must_not_include` / `forbid_tools` / `wake_decision` / `no_events` / `error_code`）。其他断言：`must_include` / `grounding_nonempty` / `wake_reason` / `tool_status` / `error_codes` / `tick_shadow` / `tick_would` / `shadow_written` / `approval_requested_count` / `adapter_calls` / `status_live_contains` / `fact_origin` / `fact_weight` / `proactive_count`。

## 纪律

- 改 prompt / 工具 / 门禁 / 连接器 manifest → 先跑离线 30 条再提交。
- `regression-v1.jsonl` **只增不改**；逻辑变了让旧 case 变红再改，改 expectations 必须写明原因（`git log -p evals/`）。
- 真实对话里踩到的坑 → 补 1 条 case 到下一版文件（v2 另起文件，用 `--cases` 选）。
- 新增一条 case 必须带负向断言（`EvalsTests` 会检查），确保它能失败。
