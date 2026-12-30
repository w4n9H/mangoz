# MangoZ 功能设计文档 · P2a（输入补丁：语音输入 + 图片理解）

> 状态：草案 v1 · 2026-12-18 · 完成（P2a.1–P2a.4 ✅ 2026-12-18）
> 前置：`docs/P0-functional-design.md` v1.1（D10 语音 / 图片、D9 纪律、§5 未核实项）、`docs/P1-functional-design.md`（M 输入条、`ModelClient`、`Keychain`、`AppPaths`）、`docs/P2-functional-design.md`（§8.2 装配 / §8.4 召回 / §9 交互 / §12 P2a 接口）；MangoX 出处：`mangox/Sound/SpeechInput.swift`、`mangox/Views/Chat/SpeechButton.swift`、`mangox/Agent/MiniMaxClient.swift:36–37,145–186`、`mangox/Agent/ImagePipeline.swift`、`mangox/Models/Attachment.swift`、`mangox/Agent/PiRpcTransport.swift:3495`。
> 定位：**P2 的输入补丁**（与 P2b 的请求补丁并列）——不改叙事结构、不改装配顺序、稳定层 / 画像 / 召回逻辑；只加「语音转写进草稿」与「图片 blob 引用随消息走多模态」。
> 关系：P2 已完成为 P2.1–P2.6；P2a 是 P0 §4 表里的独立阶段，不依赖 P2b，也不阻塞 P3。

## 1. 目标与验收

M 里对麦克风说一句，字落进草稿；贴一张报错截图，她读得懂。

必须同时成立：
1. **语音只填草稿，永不自动发送**：识别结果插到输入框光标处（有选区就替换选区），光标落在插入文本末尾；用户自己按发送。
2. **录音不留存**：录音只进 `cache/speech/` 临时文件；识别成功立即删；失败才留到重试成功或用户主动放弃；启动时清掉残留；**不进账本、不进 `blobs/`、不进日志**。
3. **四种失败各有文案**：无权限 / 无输入设备 / 识别链路失败（网络 / key / 429 / 5xx / 超时）/ 识别成功但空文本；失败后可点同一按钮用留存录音重试，不用重说。
4. **图片按内容寻址**：粘贴 / 拖入 / 选图 → 校验通过后，发送时原图落 `~/.mangoz/blobs/<sha256>`；账本 `user_message.payload` 只记 `blob` 引用（sha256 / bytes / mime）；旧 payload 无字段照常读。
5. **多模态随消息发**：当前带图消息与最近历史里的带图消息（最近 10 轮）以多模态 content 发给模型；图片的发送字节按规则派生（PNG 透传或 JPEG q0.8 ≤ 1536），派生字节不落盘。
6. **快照可回放且不胀**：`snapshots/*.json.gz` 里的消息只记 blob 引用，**不写 base64**；无图消息编码与 P2 完全一致（旧快照可读、文本轮 hash 不变）。
7. **缺 blob 不崩**：删掉 `blobs/<sha>` 后，M 气泡显示「缺 blob」占位；下一轮装配把历史该条降级为纯文本 + 缺图标记，不失败整轮、不重写账本。
8. **边界不动**：稳定层 / 画像 / 召回 / grounding / 夜间整理 / 投影重建逻辑不变；无 key 不写 blob 也不落账；`MangoZCore` 不 import SwiftUI / AppKit；`MangoZCore` 仍只依赖系统框架。

## 2. 范围

**做**：
- `BlobStore`（`blobs/<sha256>` 原图读写、内容寻址、缺失返回 nil）；`ImageNormalizer`（ImageIO 嗅探 / 像素尺寸 / 发送编码 PNG 透传或 JPEG q0.8 ≤1536）；`MultipartForm`（确定性 multipart，CRLF、字段序固定）；`MiniMaxSpeechClient`（`POST /v1/speech_to_text`，模型 `asr-1.0`，超时 30 s，复用同一把 key）。
- 语音纯逻辑：`SpeechFailure` 四类与文案、`SpeechState`、`meterLevel`、`clockText`、`TextInsertion`（UTF-16 光标插入）、60 s 自动停 + truncated 文案、`SpeechAssetPolicy`（成功删 / 失败留 / 放弃删）。
- 账本 / 投影：`UserMessagePayload` 可选 `blob`；`schema v2`（`messages` 加 `blob` 列 + v1→v2 迁移）；`ProjectedMessage.blob`。
- 消息与请求：`ChatMessage` 支持可选图片引用（`ChatImageRef`）+ 仅内存的派生字节；`ContextAssembler` 当前 / 历史带图；`MiniMaxClient` 请求体多模态编码；`AgentRuntime` 带图发送（先落 blob 再落账 → 装配 → 派生发送 → 请求）、历史缺 blob 降级。
- App：`MView` 输入条左侧图片 + 麦克风按钮、录音状态条、待发图片缩略图 chip、气泡图片缩略图 /「缺 blob」占位；`ComposerField`（NSViewRepresentable，暴露光标 / 选区）；`SpeechInput`（AVAudioRecorder 桥接）；`ImageIntake`（剪贴板 / 拖入 / NSOpenPanel）；`AppModel.send` 带图参数；`Icons` 加 image / mic / stop；`Info.plist` 麦克风用途文案。

**不做**：
- TTS / 语音输出 / 音色 / 实时通话 / VAD / 按住说话；系统 `Speech.framework` 兜底（MangoX 未测过）。
- 录音进账本 / `blobs/` / 日志；识别结果自动发送。
- 图片生成、多图（一条消息只带一张图）、图片 OCR / 自动描述 / 图片文字进 FTS（召回只按正文文字）；图片贴纸 / 标注。
- 语种设置 UI（P2a 固定自动，不传 `language` header）；ASR / 图片用量记账（P4 `UsageMeter`）；导出包带不带 blobs（P5）；blob 孤儿回收 / GC（P2a 不做）。
- P2b 的按场景切模型 / 思考强度 / 设置窗改造；P3 工具读图。

### MangoX 已有实现对照（搬什么、改什么）

P2a 大部分在 MangoX 已跑通，**先搬再改，不重新发明**。以下逐文件对过源码：

| MangoX（本机源码） | 已有实现 | MangoZ 落点 | 搬 / 改 |
|---|---|---|---|
| `mangox/Sound/SpeechInput.swift` | 录音链路：AVAudioRecorder 16 kHz 单声道 AAC 32 kbps `.m4a`；`maxSeconds = 60` 硬上限；`meterLevel(fromAveragePower:)` -50…0 dB 线性；`clockText`；权限三态 `permission(from:)`；`hasInputDevice`；`SpeechFailure` 四类文案 `face`；成功才删音频 / 失败留着重试 / `cancel()` 放弃删；`truncated` 标记；`TextInsertion.insert`（UTF-16 选区替换、越界夹末尾） | Core `Speech/{SpeechTypes,SpeechRules,SpeechAssetPolicy}.swift` + App `SpeechInput.swift` | 逻辑照搬（常量、公式、文案、顺序）；只拆两处：纯函数进 Core（SwiftPM 单测），AVAudioRecorder 留 App；`L()` 运行时取词去壳成中文常量；临时目录 `NSTemporaryDirectory()/mangox-speech` → `~/.mangoz/cache/speech`；不带 MangoX 的 `asrEnabled` 设置开关 |
| `mangox/Views/Chat/SpeechButton.swift` | 三态按钮（mic / 红 stop / waveform）；录音三件可见（红灯、电平条、计时）；失败再点 = 重试；识别中禁用；`SpeechInserter.insert` 截断追加「（到 60 秒自动停了，后面的没录上）」，无输入框锚点退化追加草稿 | App `MView` + `ComposerField` | 交互、图标语义、文案照搬；配色换 `ZTheme`；只放 M（S 小窗不做） |
| `mangox/Agent/MiniMaxClient.swift:36–37,145–186` | `speech_to_text` 路径、`asr-1.0`、`.transcribe` 超时 30 s、multipart 字段序固定 `model` → `file`、`speech.m4a` / `audio/m4a`、CRLF（RFC 7578）、`language` 走 HTTP header（auto 不传）、响应取顶层 `text` + trim + 空即错 | Core `Speech/{MultipartForm,MiniMaxSpeechClient}.swift` | 请求体构造逐字节照搬（边界可注入，便于 fixture 断言）；接入 MangoZ 的 `apiKeyProvider` 与 `ModelClientError`；`language` 固定 auto |
| `mangox/Agent/ImagePipeline.swift` | `pasteboardImage`（PNG/TIFF/图片文件 URL）、`sniffExtension`（CGImageSource + UTType）、`pixelSize`（只读元数据）、`compressForSend`（长边 1536 / JPEG q0.8 / `noneSkipLast`）、`outgoingPayload`（png/gif/webp 且 ≤1536 透传，其余压 JPEG）、`mimeType` | Core `Media/{BlobStore,ImageNormalizer}.swift` | 嗅探 / 尺寸 / 压缩 / 透传规则照搬（`maxSendSide=1536`、`jpegQuality=0.8`）；落盘改内容寻址 `blobs/<sha256>` 原图（MangoX 是 `~/.mangox/attachments/<sessionId>/<uuid>.<ext>`）；不搬 `maxPerMessage = 4`（P0 D10 定死单 `blob`） |
| `mangox/Models/Attachment.swift` + `mangox/State/ChatStore.swift:2381–2406` + `mangox/Views/Chat/ChatComposer.swift` | `PendingImage{data, ext, pixelWidth, pixelHeight}` 内存暂存；`addPendingImage` 白名单 + `pixelSize` 校验；移除；64 pt 缩略 chip + ×；`.onDrop(of: [UTType.image])`；`NSOpenPanel` 单文件；`PasteInterceptTextView` 双路由拦 ⌘V（`paste(_:)` + `performKeyEquivalent` 拦截 ⌘，无图放行文本粘贴） | App `ImageIntake.swift` + `ComposerField.swift` + `MView` | 入口与交互照搬（三入口、双路由拦截、无图放行）；MangoZ 单图槽（已有再贴替换），chip 缩到 44 pt；不搬 MangoX composer 的 plusMenu / approval / mode / knowledge / computer 一堆工具 | 
| `mangox/Agent/PiRpcTransport.swift:2584–2593,5713` | 发图经 pi RPC `images: [{type:"image", data:<base64>, mimeType}]`；客户端必须先压（`autoResize` 不覆盖 base64） | Core `Runtime/MiniMaxClient.swift` 请求体 | **只有「客户端预压 + base64 + mime」这条判据可搬**；MangoX 由 pi 引擎转成模型 content，MangoZ 直连 `/v1/chat/completions`，content part 形状仍走 P2a.1 探针（不猜） |

**不能从 MangoX 直接搬的只有三件**：
1. 发往 `/v1/chat/completions` 的多模态 content part JSON（MangoX 中间隔着 pi 引擎，Swift 侧只有 RPC 形状）→ P2a.1 真 key 探针。
2. 存储层：MangoZ 是账本 + `blobs/<sha256>` + 投影（schema v2 加列），MangoX 是 `attachments/<sessionId>/` 目录 → `BlobStore` / `Projector` / payload 按本文件新写；`ImagePipeline` 的压缩逻辑照搬。
3. MangoX 的 ChatStore 多会话 / 附件会话回收 / pi 工具循环上下文全部不在 MangoZ P2a 范围。

**开放点（待 boss 拍板）**：MangoX 单条消息可带最多 4 张图（`PendingImage` 数组）；P2a 按 P0 D10 的「可选 `blob`」定单张。若要跟 MangoX 一致，需把 payload 改成 `blobs` 数组（`{sha256,bytes,mime}` 列表）、`messages.blob` 存 JSON 数组、输入条多槽 chip——改动只增但会牵动 P0 D10 口径，先按单张写。

## 3. 工程骨架（增量）

```
MangoZCore/
  Sources/MangoZCore/
    Media/
      BlobStore.swift            新增 BlobRef{sha256,bytes,mime}；put(data:mime:) / read(_:) / url(for:) /
                                exists(_:)；blobs/<64hex>；原子写（tmp+rename）；同内容跳过
      ImageNormalizer.swift      新增 ImageIO 嗅探 / 像素尺寸 / 校验（10 MB 上限 / 可解码）/
                                 sendBytes（PNG ≤1536 透传，其余 JPEG q0.8 长边 ≤1536、动图取首帧）
    Ledger/
      LedgerPayloads.swift       改 UserMessagePayload 加 blob: BlobRef?（无则 json 不写 key，旧行解码 nil）
      LedgerWriter.swift         改 appendUserMessage(text:channel:turn:blob: = nil)
    Projection/
      Schema.swift               改 currentVersion = 2；messages 加 blob TEXT；v1→v2 ALTER TABLE 迁移
      Projector.swift            改 user_message 折叠写 messages.blob（BlobRef JSON）；ProjectedMessage + blob
    Runtime/
      ModelClient.swift          改 ChatMessage 加 image: ChatImage?（ref + 内存 data，手动 Codable）；
                                 新增 ChatImageRef / ChatImage；ModelClientError 加 .missingImage
      ContextAssembler.swift     改 build：当前输入可带图；history 带 blob 引用；无字仅有图时【用户说】占位
      AgentRuntime.swift         改 send(text:channel:image:)：put blob → append(user_message,blob) → 投影 →
                                 装配 → 读 blob 派生发送字节 → 请求；历史缺 blob 降级文本
      MiniMaxClient.swift        改 encodeBody：无图消息保持 string content；带图消息编 content parts
      SnapshotStore.swift        不新增字段（ChatMessage 编码只写 image 引用，不写 base64 / 派生字节）
    Speech/
      SpeechTypes.swift          新增 SpeechFailure / SpeechState / 文案 face
      SpeechRules.swift          新增 meterLevel / clockText / TextInsertion / autoStopThreshold 60 s
      SpeechAssetPolicy.swift    新增 成功删 / 失败留 / 放弃删 / 启动清残留（目录可注入）
      MultipartForm.swift        新增 确定性 multipart（fields 序固定、文件段、CRLF）
      MiniMaxSpeechClient.swift  新增 transcribe(audio:audioMime:language:)；复用同一 apiKeyProvider / baseURL
  Tests/MangoZCoreTests/
    BlobStoreTests.swift · ImageNormalizerTests.swift · MultipartFormTests.swift
    MiniMaxSpeechClientTests.swift · SpeechRulesTests.swift
    （扩展 NarrativePayloadTests / ProjectionTests / Golden / ContextAssemblerTests /
      MiniMaxClientTests / AgentRuntimeTests / SnapshotStoreTests）
mangoz/
  SpeechInput.swift              新增 AVAudioRecorder（16 kHz 单声道 AAC 32 kbps 到 cache/speech/*.m4a）
                                 + 0.1 s 电平 / 计时 + 调 Core 识别；不 import 到 Core
  ComposerField.swift            新增 NSViewRepresentable（NSTextField/NSTextView）暴露光标 / 选区、插入文本
  ImageIntake.swift              新增 剪贴板取图（png/tiff/图片文件 URL）、拖入、NSOpenPanel（单张）
  MView.swift                    改 输入条左侧图片 / 麦克风按钮、录音状态条、待发图缩略图、气泡带图 /「缺 blob」
  AppModel.swift                 改 send(text:channel:image:)：有图走带图发送；无 key 不写 blob 不落账
  Icons.swift                    改 加 image / mic / stop 线形图标（24 viewBox，同款 stroke）
  mangoz.xcodeproj               改 INFOPLIST_KEY_NSMicrophoneUsageDescription 说明文案
```

纪律沿用 P1 §3 / P2：Core 不 import SwiftUI / AppKit；网络只走 Core 客户端；第三方依赖 0；状态变化只走 `LedgerWriter.append`，UI 只读投影。

## 4. 磁盘 / 配置

- `~/.mangoz/blobs/<64 位小写 sha256 hex>`：**原图字节**，无扩展名，mime 记在引用里（不靠后缀猜）。同一内容重复放入幂等跳过；写入走临时文件 + rename；P2a 不删除 blob（无 GC）。
- `~/.mangoz/cache/speech/speech-<uuid8>.m4a`：录音临时文件（AAC 16 kHz 单声道 32 kbps，60 s 约 60–100 KB）。启动时清空 `cache/speech/`；成功识删、失败留到重试成功 / 用户放弃；**永不进 `ledger/` / `blobs/` / `snapshots/` / `logs/`**。
- 投影 schema 升到 **v2**：`messages` 加可空列 `blob TEXT`（存 `BlobRef` JSON 或 NULL）；`PRAGMA user_version 1 → 2` 走 `ALTER TABLE messages ADD COLUMN blob TEXT`。新库直接建 v2；旧行 NULL；库比代码新照样报 `schemaTooNew`。删库重建从账本重放得到相同结果（带图消息 blob 引用还原）。
- Keychain 不新增项：语音与多模态都用同一把 `app.mangoz.minimax / apiKey`。不新增 `meta` 配置键；无新环境变量钩子（沿用 `MANGOZ_HOME` / `MANGOZ_SKIP_KEYCHAIN` / `MANGOZ_SHOW_M`）。

## 5. 事件与消息形状

- `user_message.payload`（只增可选字段，旧行宽松读）：
  - 纯文字（与 P2 字节一致）：`{"text":"今天有点累","channel":"m"}`
  - 语音草稿发出：`{"text":"帮我查下报错","channel":"voice"}`（`channel` 新增值 `voice`；仅当该条草稿最近一次内容来源是语音转写；手输 / 粘贴为 `m`，S 为 `s`）
  - 带图：`{"text":"这报错什么意思","channel":"m","blob":{"sha256":"7c2e…（64 hex）","bytes":19222,"mime":"image/png"}}`
  - 只发图不打字：`{"text":"","channel":"m","blob":{…}}`（允许发送；`text` 不自动补字）
- 解码：旧 payload 无 `blob` → nil；无图 `.json` 不输出 `blob` 键。`Projector` 把 `blob` 原样 JSON 写进 `messages.blob`；`ProjectedMessage` 加 `blob: BlobRef?`；`recall_fts` 仍只索引 `text`（图片不产生召回 token，空文本消息无有效召回）。
- `ChatMessage`（P2a 扩成多模态能力，文本轮形状不变）：
  - `ChatImageRef { sha256, bytes, mime }`；`ChatImage { ref: ChatImageRef, data: Data? }` —— `data` 是发送前从 blob 读出的派生字节，**仅内存**，不参与 Codable / 相等 / hash。
  - 快照编码：无图 `{"content":"…","role":"user"}`（与旧完全一致）；有图多一个键 `"image":{"bytes":19222,"mime":"image/png","sha256":"7c2e…"}`，**不写 base64、不写派生字节**。旧快照 / 旧 `ChatMessage` 解码照常。
  - 请求编码（`MiniMaxClient`）：无图保持 string content；带图消息（当前轮与历史带图轮）content 变数组，形状以 P2a.1 实测为准，预期 OpenAI 兼容多模态：
    ```json
    {"role":"user","content":[
      {"type":"text","text":"【此刻】…\n\n【用户说】这报错什么意思"},
      {"type":"image_url","image_url":{"url":"data:image/jpeg;base64,<派生字节>"}}
    ]}
    ```
    `system` / `assistant` 永不带图；`data == nil` 时抛 `.missingImage`（内部错误，运行时装配前已补齐）。
  - `ContextAssembler.hash(messages:)` 含 `image` 引用（排序键 JSON），所以不同 blob → 不同 hash；稳定层 `system` 前 `stable.count` 字节仍逐字节不变；`blocks` token 估算仍只按文本（图片 token 以响应 usage 为准）。
- `AgentRuntime.send(text:channel:image: PendingImage? = nil)`（`PendingImage { data, mime }` 为已校验原图）：
  1. 有图：`BlobStore.put` 写原图 → 读回校验 sha256；失败则不落账、抛错（草稿与图保留）。
  2. `appendUserMessage(text, channel:, blob: ref?)` → 投影。
  3. 装配：当前轮 `user` 消息带 `ChatImage`（`data` 由 blob + `ImageNormalizer.sendBytes` 派生）；无文字仅有图时【用户说】段写 `【用户说】（只发了一张图）`。
  4. 历史（最近 10 轮）：`ProjectedMessage.blob` 存在 → 读 blob 派生带图 part；blob 已缺 → 只发文本并在末尾加 `\n（图已不在：<sha 前 8 位>）`，不失败、不崩。
  5. 快照写 `context.messages`（只含引用）；请求发 materialized 消息（含 base64）。两处共用同一 hash。

## 6. 语音输入规格

- 客户端：`MiniMaxSpeechClient.transcribe` → `POST {baseURL}/speech_to_text`（`https://api.minimaxi.com/v1/speech_to_text`），`Authorization: Bearer <key>`，HTTP 超时 30 s；multipart 字段序固定：`model=asr-1.0` 在前、`file` 段（filename `speech.m4a`、mime `audio/m4a`）在后，换行必须 `\r\n`；不传 `language` header（自动语种）。响应取顶层 `text` 并 trim；缺失或空白 → `.emptyText`；HTTP 401 / 429 / 5xx / 超时 / 传输错误复用 `ModelClientError`（`shortReason` 文案）。
- 状态机：`idle → recording → transcribing → idle | failed`；`recording` / `transcribing` 中禁用发送与图片按钮。
- 开始（点一下）：无 key → 按钮禁用 + tooltip「还没配 key，先配置」；无输入设备 → 文案「没有可用的麦克风」；权限未定 → 系统弹授权；已拒 → 「没有麦克风权限」。通过后建录音文件、开 0.1 s tick：红灯 + stop 图标、实时电平条（`meterLevel(db)`：≤ -50 dB → 0，≥ 0 → 1，线性）、计时「正在听… 0:07 / 1:00」。
- 结束（再点一下 / 60 s 自动停）：停止录音 → `.transcribing`（waveform 图标 + 「正在识别…」）→ 调识别。60 s 自动停设 `truncated = true`，已说的照常识别，不丢。
- 成功：文本插到 `ComposerField` 光标处（UTF-16 `TextInsertion`：有选区替换，越界夹到末尾）；`truncated` 则末尾追加 `（到 60 秒自动停了，后面的没录上）`；无输入框锚点退化为追加到 `draft`；删除录音文件、回 `idle`、草稿标记为语音来源（发送时 `channel: "voice"`）；**不触发发送**。
- 失败：保留录音文件，状态 `failed`，状态条显示文案；再点麦克风 = 用留存录音重试；点「×」放弃 = 删录音回 `idle`。失败文案表：

| 失败 | 标题 | 说明 | 可重试 |
|---|---|---|---|
| `permissionDenied` | 没有麦克风权限 | 去「系统设置 → 隐私与安全性 → 麦克风」里勾上 MangoZ | 否 |
| `noInputDevice` | 没有可用的麦克风 | 插一个输入设备再试 | 否 |
| `recognition(err)` | `ModelClientError.shortReason`（如「被限流了（429），稍后再试」） | 录音还在，可直接重试 | 是 |
| `emptyText` | 没听清，再说一次？ | 这段录音还在，可以直接重试 | 是 |

- 权限声明：`mangoz.xcodeproj` 增 `INFOPLIST_KEY_NSMicrophoneUsageDescription = "MangoZ 用麦克风听你说话；录音只用于识别，成功后立即删除。"`。

## 7. 图片输入规格

- 入口：M 输入条左侧图片按钮（`NSOpenPanel` 单选图片文件）、`⌘V` 粘贴（剪贴板 PNG / TIFF / 图片文件 URL；非图片回落原文本粘贴）、把图片文件拖进 M 面板 / 输入条。
- 校验与规格（`ImageNormalizer`）：ImageIO 嗅探类型，仅接受 `image/png` / `jpeg` / `gif` / `webp` / `heic` / `tiff`；单张 ≤ 10 MB；元数据能读出像素宽高；不通过文案分别：「只支持图片（PNG / JPEG / GIF / WebP / HEIC / TIFF）」「图片太大（上限 10 MB）」「打不开这张图」。一条消息只带一张图：已有待发图时再贴 → 替换（旧的只留在内存，不落盘），提示一行「已换成新图」。
- 待发态：输入条上方出现图片 chip（44×44 缩略图 + 字节大小 + × 移除）；有文字可发、无文字只有图也可发（`canSubmit = 草稿非空 || 有待发图`）；无 key 点发送仍按 P1 口径不落账不写 blob，草稿与图保留。
- 落盘时机（**发送时**，避免未发送孤儿）：发送 → 原图 sha256 → `BlobStore.put`（幂等）→ 读回校验 → `appendUserMessage(..., blob:)`。写失败 → 不落账、报错「图片没存住，再试一次」、保留草稿与图。
- 发送字节派生（只在内存，照搬 `ImagePipeline.outgoingPayload`）：PNG / GIF / WebP 且长边 ≤ 1536 px 原样透传（对应 mime）；其余（超限 PNG / JPEG / HEIC / TIFF / 超限动图）重编码为 JPEG q0.8、长边 ≤ 1536（动图取首帧，`image/jpeg`）。P2a.1 探针若证实 MiniMax 只收 PNG / JPEG，则收窄为只透传 PNG（GIF / WebP 改压 JPEG），只改 `ImageNormalizer` 一处 + 对应单测。
- 请求：按 §5 的 content parts 发（当前轮 + 历史带图轮）。P2a.1 探针结果若不是 `image_url` data URL 形状，只改 `MiniMaxClient.encodeBody` 一处 + 对应 fixture，快照 / 账本 / 装配不动。
- 显示：M 用户气泡在原文字上方显示图片缩略图（读 `blobs/<sha>`，宽 ≤ 200 pt 等比；只发图时只有图 + `hh:mm` 尾注（`§seq` 仅 hover 提示））；blob 缺失 → 虚线灰框「缺 blob」，不崩、不阻止别的消息；不改 assistant 气泡。
- 不产生文本索引：图片不写 `recall_fts`、不自动生成描述；召回只命中同条消息的文字（纯图消息不参与文字召回）。

## 8. 交互规格（M 面板增量）

- 输入条：左侧两枚小图标（图片 / 麦克风，stroke 同 `Icons.swift` 风格），中间输入框换成 `ComposerField`（外观、占位「跟她说点什么…」、`onSubmit` 发送、禁用态照旧），右侧「发送」不变；`model.isWriting` 时两枚图标一并禁用。
- 输入条后补（2026-12-30）：`ComposerField` 随内容自动增高（`ComposerField.minHeight` 28pt 单行 → `maxHeight` 112pt 约 6 行，再高框内滚；高度由 `NSTextView` 排版 `usedRect` 算出来经 `contentHeight` 绑定回写 `MView`）；Enter 发送、Shift / Option + Enter 换行（输入法组合有 marked text 时 Return 让给输入法；`insertLineBreak` / `insertNewlineIgnoringFieldEditor` 也按换行处理）；输入条按钮 `HStack(alignment: .bottom)` 随输入框变高贴底。非激活面板（`.nonactivatingPanel`）上点击 / 聚焦输入框时先 `NSApp.activate()`（`ComposerTextView.mouseDown` / `textDidBeginEditing` / `applyFocusIfPossible`）——修 App 在后台时「能打字但插入点竖线不闪」。
- 录音 / 识别期间：输入条下方状态条显示录音态三件套（红灯 stop 图标、电平条、计时）或识别态「正在识别…」或失败文案 + 「重试 / 放弃」；成功无提示，字直接落草稿。
- 图片按钮 tooltip「贴一张图（也可以直接粘贴或拖进来）」；麦克风 tooltip 随状态：「点一下开始」「点一下结束并识别」「正在识别…」「点一下重试」「没有可用的麦克风」「还没配 key，先配置」。
- 待发图片 chip 在输入条上方，带 ×；发送成功清草稿 + 清 chip；发送失败保留两者。
- S 小窗、右缘窄标签、设置窗、消息流分隔日、钉住 / 闲置 / 热键全部不变；不加模型 pill。

## 9. 分步与状态

| 步 | 内容 | 状态 |
|---|---|---|
| P2a.1 | **探针与底座**：真 key（沿用 MiniMax key）实测 `/v1/chat/completions` 多模态 content part 形状（`image_url` data URL 的字段名 / mime 限制 / 单图大小）与 `/v1/speech_to_text`（字段名 `model` / `file`、`asr-1.0`、响应 `text`、`language` header 是否生效）；结果写进 `MiniMaxClient` 编码表 / `MiniMaxSpeechClient` 常量 + 测试。同时落 `BlobStore`、`ImageNormalizer`、`MultipartForm`、`MiniMaxSpeechClient` 与各自单测 | ✅ 2026-12-18（真 key 探针：`POST /v1/chat/completions` 接受 OpenAI 兼容 `messages[].content` parts `[{type:text},{type:image_url,image_url:{url:"data:image/png;base64,…"}}]` → 200 且读图正确；`POST /v1/speech_to_text` multipart `model=asr-1.0` + `file`（`speech.m4a` / `audio/m4a`）→ 200 顶层 `text` + `duration`；`BlobStore` 4 + `ImageNormalizer` 6 + `SpeechTests` 10 例绿；提交 `e43d25f`） |
| P2a.2 | **账本 / 投影 / 多模态**：`UserMessagePayload.blob`；schema v2 + v1→v2 迁移；`ProjectedMessage.blob`；`ChatMessage` + `ChatImageRef`；`ContextAssembler` 当前 / 历史带图与占位；`AgentRuntime` 带图发送与历史缺 blob 降级；`MiniMaxClient` 多模态请求体；Golden / 投影 / 快照 / 请求体测试 | ✅ 2026-12-18（`ProjectionTests` 升 v2 + v1→v2 迁移用例；`MultimodalTests` 10 例；全量 176 例绿 / 1 live smoke skipped；反例红：`ContextAssembler` 只发图占位丢右括号 → `testContextAssemblerCarriesImageRefAndOnlyImagePlaceholder` 1 失败，还原 `cmp` 一致；提交 `002a0c7`） |
| P2a.3 | **语音输入（App）**：`SpeechTypes/Rules/AssetPolicy` 纯函数测试；`SpeechInput`（AVAudioRecorder + Core 识别）与 `ComposerField`（光标插入）；M 输入条麦克风 + 状态条 + 四类失败 + 重试 / 放弃 + 60 s 截断；`Info.plist` 麦克风文案；单测 + 实机手测（麦克风 / 权限 / 无设备） | ✅ 2026-12-18（`SpeechInput.swift` / `ComposerField.swift` / `Icons` mic·stop·waveform / `MView` 输入条与录音·识别·失败条 / `AppModel` 语音 key 与启动清 `cache/speech/` / `INFOPLIST_KEY_NSMicrophoneUsageDescription`；门禁绿 warnings=0；启动冒烟 M 面板输入条正常；**实机麦克风 / 权限 / 无设备手测未做**；提交 `b4025d7`） |
| P2a.4 | **图片输入（App）与收尾**：图片按钮 / 粘贴 / 拖入、待发 chip、M 气泡缩略图与「缺 blob」、`AppModel.send` 带图；实机粘贴 / 拖入 / 发图 / 追问 / 删 blob；README 与 P0/P2 状态行同步（P2a ✅ 后填读数与反例） | ✅ 2026-12-18（`ImageIntake.swift` 剪贴板 / NSOpenPanel / 拖入 + `ComposerField` ⌘V 拦截；待发 44pt chip + 替换提示；`MessageBlobView` 缩略图 / 缺 blob；只发图尾注；`AppModel.send(text:channel:image:)` 与 `channel: voice`；门禁绿 warnings=0；启动冒烟 M 面板正常；**实机粘贴 / 拖入 / 发图 / 删 blob 手测未做**） |

## 10. 门禁与手测

`scripts/gate.sh` 不变。必须有的单测（先造红）：
- **BlobStore**：put 返回每字节 sha256 与 bytes / mime；文件落在 `blobs/<hex>`；同内容二次 put 幂等（mtime 不变）；read 回来逐字节相等；缺失返回 nil（不抛）；mime 不从扩展名猜。
- **ImageNormalizer**：嗅探 png / jpeg；非图片拒绝；> 10 MB 拒绝；小 PNG / GIF / WebP（≤1536）透传原字节与原 mime；> 1536 长边缩到 1536 出 JPEG q0.8；JPEG / HEIC / TIFF 转 JPEG；动图只取首帧；像素尺寸读对。
- **MultipartForm / MiniMaxSpeechClient**：body 字节固定（字段序 `model` → `file`、`\r\n`、boundary 可注入）；请求为 `POST /v1/speech_to_text`、带 Bearer、超时 30 s；响应 `{"text":" 你好 "}` → `你好`；空文本 / 缺字段 → `emptyText`；401 / 429 / 500 / 超时 / 传输错映射到 `ModelClientError`；缺 key → `.missingKey`；mock 断言只打一次。
- **语音纯函数**：`meterLevel` 边界（-160 / -50 / -25 / 0）；`clockText(7) == "0:07 / 1:00"`、`clockText(60) == "1:00 / 1:00"`；`TextInsertion` 中文 / emoji / 选区替换 / 越界夹取 / 光标位置；`SpeechAssetPolicy` 成功删、失败留、放弃删、启动清残留；四类失败文案互不相同且 `canRetry` 正确；60 s 阈值与 truncated 后缀。
- **账本 / 投影**：`UserMessagePayload` 带 blob 往返、无 blob 解码 nil、无 blob `.json` 无该键；GoldenEvent 含带图 `user_message`；schema v1 旧库迁移到 v2 后旧行 `messages.blob` 为 NULL、数据不丢；带图消息折出 `messages.blob` JSON；逐步 == 重建逐行相等；删库重建 blob 引用还原。
- **快照 / 消息**：无图 `ChatMessage` 编码与旧字节一致；带图快照编码含 `image.sha256` 且**不含** base64 字符串 / 原始字节；旧快照文档解码；不同 blob 的 hash 不同；同文本同图 hash 稳定。
- **ContextAssembler / AgentRuntime**：带图当前轮 `messages` 的 user 消息有 image 引用，稳定层前 `stable.count` 字节不变，blocks 五块仍在；无字有图时【用户说】为「（只发了一张图）」；历史带图引用保留在 `history`；历史 blob 缺失 → 文本带「（图已不在：…）」且无图 part、整轮不失败；发送带图：先写 blob 再落账（账本 payload 有 blob、投影有 blob、快照无 base64、请求含 base64 且解码等于派生字节）；无 key（App 层手测）不写 blob 不落账。
- **请求体（MiniMaxClient）**：文本消息请求体与 P2 一致（string content、排序键）；带图消息 content 为 parts 数组、text 在前图在后、data URL 前缀正确；`image.data == nil` 抛 `.missingImage`。

手测：
1. 启动 M：输入条左侧出现图片 / 麦克风两枚图标；没配 key 时麦克风禁用且有提示。
2. 点麦克风（首次弹系统授权）→ 红灯 + 电平条随说话跳动 + 「正在听… 0:0x / 1:00」；再点停止 → 「正在识别…」→ 文字插入光标处，草稿不自动发送；`cache/speech/` 无残留录音。
3. 断网 / 占位 key 识别失败 → 失败文案 + 「重试 / 放弃」；恢复后点重试不用重说直接成功；放弃后录音文件删除。
4. 系统设置里拒掉麦克风权限再点 → 权限文案不崩；重启授权后恢复。
5. 说满 60 s 自动停 → 识别文本末尾带「（到 60 秒自动停了，后面的没录上）」。
6. `⌘V` 粘贴报错截图 / Finder 拖图 / 图片按钮选图 → 输入条上方出现缩略图 + ×；写一句「这报错什么意思」发送 → 用户气泡显示图 + 文字 + `hh:mm`；账本 `user_message.payload.blob` 有 sha256 / bytes / mime；`~/.mangoz/blobs/<sha>` 存在且 sha 一致。
7. 真 key 追问「那怎么修」：请求带图（看 `snapshots/` 文件只有 blob 引用，不带 base64），回复读得懂截图内容；下一轮历史仍带图。
8. 只贴图不打字发送 → 账本 `text: ""` + blob；模型回复正常（prompt【用户说】为「（只发了一张图）」）。
9. 手动删 `blobs/<sha>` → M 该气泡显示「缺 blob」不崩；再发一条消息成功，历史该条以「（图已不在：…）」降级。
10. 卸载重装 / 拿 P2 旧账本与旧 `db/mangoz.sqlite` 启动：schema v1→v2 迁移成功、旧消息照常显示与发送；删 `db/mangoz.sqlite` 重启自动重建一致，带图消息 blob 引用还在；旧快照可读。
11. 无 key 贴图点发送 → 不写 blob、不落账，草稿和图都还在，状态行「还没配 key（打开设置…）」。
12. 回归：S 小窗 / 设置窗 / 重建投影 / 夜间整理 / 气泡尾注（仅 `hh:mm`）不变；门禁 warnings=0。

已验（2026-12-18 P2a.1 真 key 探针）：MiniMax `/v1/chat/completions` 接受 OpenAI 兼容 `messages[].content` parts（`type=text` 在前、`type=image_url` 的 `image_url.url = "data:image/png;base64,…"`）→ HTTP 200 读图正确，`usage` 含 image token 计费；`/v1/speech_to_text` 用同一把 key、`model=asr-1.0` + `file`（`speech.m4a` / `audio/m4a`）→ HTTP 200 顶层 `text` / `duration`。未验：图片 mime 白名单与单图体积上限（按 MangoX 口径 PNG/GIF/WebP ≤1536 透传、其余 JPEG q0.8 ≤1536、10 MB 上限，未逐项打边界）；`language` header 传参未测（固定自动、不传）。

## 11. 已知风险 / 遗留

- **多模态形状已实测（2026-12-18）**：`data:` URL 的 `image_url` parts 可用（见 §10 已验）；图片 mime 白名单 / 单图大小上限未逐项打边界，若线上被拒只需改 `ImageNormalizer` 一处。
- **ASR 对专名不靠谱**：MangoX 实测 12 句错 3 句（`TiDB → tiktok`）→ 只填草稿、不自动发送；用户可改（设计已定，不放宽）。
- **录音权限 / 设备只能实机**：AVAudioRecorder / TCC 弹框 / 麦克风电平自动化测试覆盖不到，靠手测第 2–5 项；`swift test` 只测纯函数与策略。
- **媒体解码在后台**：图片嗅探 / 压缩 / sha256 对 10 MB 图有耗时，App 层放后台任务，不阻塞主线程；单测用小图。
- **blob 孤儿**：发送途中崩溃或账本写失败会留无引用 blob；内容寻址天然去重、体积可控，P2a 不做 GC，导出 / 清理留给 P5。
- **快照不含 base64**：回放 / 重发依赖 `blobs/` 还在；删 blob 后快照可读但不能重建原图请求（降级为文本 + 缺图标记）。
- **schema v2 改动**：P2.3 的 Golden 表 dump 会多一列 `blob`（旧行 NULL），对应期望同步；旧库迁移只加列不改旧值，失败按现有启动口径（`ProjectionSync` 重建）。
- **P2b 同改 `encodeBody`**：P2a 的多模态请求体与 P2b 的 `thinking / sampling` 都改 `MiniMaxClient.encodeBody`；两者别并行落地——先完成 P2a 再按 P2b 设计扩同一编码函数（或反之），避免两套 body 形状冲突。
- **图片 token / 成本**：图片 token 不计入 `blocks` 估算（仍只按文本），费用以响应 usage 为准，`UsageMeter` 在 P4。
- **只支持单图**：一条消息一张图；多图 / 多附件后续要改 payload（`blobs` 数组）与 UI，属只增改动，P2a 不做。
