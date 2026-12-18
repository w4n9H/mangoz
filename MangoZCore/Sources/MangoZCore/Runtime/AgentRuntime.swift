import Foundation

/// 最小回合（P1 §8）：一次只跑一个回合（新输入排队，等当前回合结束）。
///
/// ```
/// user 输入 → append(user_message) → 投影
///   → ContextAssembler.build() → append(context_snapshot) + snapshots/<hash>.json.gz
///   → ModelClient.complete(messages) → 成功: append(assistant_message) / 失败: 不写半条，错误抛给 UI
/// ```
public actor AgentRuntime {
    public struct TurnResult: Equatable, Sendable {
        public let turn: String
        public let userSeq: Int64
        public let snapshotSeq: Int64
        public let assistantSeq: Int64
        public let reply: String
        public let usage: TokenUsage
        public let ctxHash: String
    }

    private let writer: LedgerWriter
    private let projector: Projector
    private let model: any ModelClient
    private let clock: Clock
    private let snapshots: SnapshotStore
    private let assembler: ContextAssembler
    private let narrative: Narrative
    private let recall: (any RecallIndex)?
    private let blobs: BlobStore

    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init(
        root: URL,
        writer: LedgerWriter,
        projector: Projector,
        model: any ModelClient,
        clock: Clock = SystemClock(),
        persona: PersonaSpec,
        recall: (any RecallIndex)? = nil,
        assembler: ContextAssembler? = nil,
        snapshotStore: SnapshotStore? = nil
    ) {
        self.writer = writer
        self.projector = projector
        self.model = model
        self.clock = clock
        self.assembler = assembler ?? ContextAssembler(persona: persona)
        self.narrative = Narrative(projector: projector)
        self.recall = recall
        self.snapshots = snapshotStore ?? SnapshotStore(directory: AppPaths.snapshotsDirectory(root: root))
        self.blobs = BlobStore(root: root)
    }

    // MARK: - 回合

    /// `onUserAppended` 在 `user_message` 落账并折进投影之后、发请求之前回调（UI 用它先显示用户那句）。
    /// `image` 非空时先把原图写进 `blobs/<sha256>`，再带 `blob` 引用落账（P2a §5）。
    public func send(
        _ text: String,
        channel: String = "s",
        image: PendingImage? = nil,
        onUserAppended: (@MainActor @Sendable () async -> Void)? = nil
    ) async throws -> TurnResult {
        await acquire()
        do {
            let result = try await runTurn(
                text: text, channel: channel, image: image, onUserAppended: onUserAppended
            )
            release()
            return result
        } catch {
            release()
            throw error
        }
    }

    private func runTurn(
        text: String,
        channel: String,
        image: PendingImage?,
        onUserAppended: (@MainActor @Sendable () async -> Void)?
    ) async throws -> TurnResult {
        let turn = await writer.newTurnID()
        // P2b：按投影里最新的 models 配置走（缺省回落 defaults）；参数与请求体同源，不合法在落账前就失败
        let route = ModelRoutes.load(projector: projector).chat
        let sampling = MiniMaxClient.defaultSampling
        let wireParams = try ThinkingEncoding.wireParams(
            requestID: route.model, thinking: route.thinking, sampling: sampling
        )

        // 0. 有图：写 blobs/<sha256> 并派生发送字节（失败不落账）
        var blobRef: BlobRef?
        var outgoing: (data: Data, mime: String)?
        if let image {
            let ref = try blobs.put(data: image.data, mime: image.mime)
            guard let original = blobs.read(ref),
                  let derived = ImageNormalizer.outgoingPayload(data: original, mime: ref.mime)
            else {
                throw BlobStoreError.writeFailed("图片编码失败")
            }
            blobRef = ref
            outgoing = derived
        }

        // 1. 输入落账 + 投影
        let userEvent = try await writer.appendUserMessage(
            text: text, channel: channel, turn: turn, blob: blobRef
        )
        try projector.apply(userEvent)
        if let onUserAppended {
            await onUserAppended()
        }

        // 2. 画像现读投影、召回带 seq（剔除本轮自己刚落的那条，不把本次输入当「你说过」召回）
        let profile = try narrative.profile()
        let recalled: [RecallHit]
        if let recall {
            let hits = try await recall.plan(RecallQuery(query: text))
            recalled = hits.filter { !($0.kind == .message && $0.seq == userEvent.seq) }
        } else {
            recalled = []
        }
        let prior = try projector.messages().filter { $0.seq != userEvent.seq }
        let context = assembler.build(
            input: text, channel: channel, history: prior,
            profile: profile, recalled: recalled, image: blobRef, now: clock.now()
        )

        // 3. 发请求前写 context_snapshot，全文进 snapshots/<hash16>.json.gz（只存 blob 引用，不存 base64）
        let snapshotEvent = try await writer.appendContextSnapshot(
            hash: context.hash,
            systemVersion: context.systemVersion,
            blocks: context.blocks,
            turn: turn
        )
        try projector.apply(snapshotEvent)
        let document = SnapshotDocument(
            hash: context.hash,
            systemVersion: context.systemVersion,
            model: route.model,
            messages: context.messages,
            blocks: context.blocks,
            thinking: route.thinking.rawValue,
            requestParams: wireParams
        )
        _ = try snapshots.write(document)

        // 4. 模型调用（失败不写半条）：请求消息把 blob 引用换成内存派生字节
        let requestMessages = Self.materializeRequestMessages(
            context.messages, outgoing: outgoing, blobs: blobs
        )
        let request = ModelRequest(
            model: route.model, messages: requestMessages, stream: false,
            thinking: route.thinking, sampling: sampling
        )
        let response = try await model.complete(request)
        let reply = response.text
        guard !reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ModelClientError.emptyReply
        }

        // 5. 成功才落 assistant_message（grounding 只记本轮真实给出的召回 seq）
        let assistantEvent = try await writer.appendAssistantMessage(
            text: reply,
            ctxHash: context.hash,
            usage: response.usage,
            turn: turn,
            grounding: Self.groundingJSON(recalled: recalled)
        )
        try projector.apply(assistantEvent)
        _ = try? snapshots.prune(now: clock.now())

        return TurnResult(
            turn: turn,
            userSeq: userEvent.seq,
            snapshotSeq: snapshotEvent.seq,
            assistantSeq: assistantEvent.seq,
            reply: reply,
            usage: response.usage,
            ctxHash: context.hash
        )
    }

    // MARK: - 图片字节装配（P2a §5）

    /// 把消息里的 blob 引用换成内存派生字节；当前轮用预派生结果，历史缺 blob 降级为文本 +「图已不在」。
    static func materializeRequestMessages(
        _ messages: [ChatMessage],
        outgoing: (data: Data, mime: String)?,
        blobs: BlobStore
    ) -> [ChatMessage] {
        var result: [ChatMessage] = []
        result.reserveCapacity(messages.count)
        for (index, message) in messages.enumerated() {
            guard let image = message.image else {
                result.append(message)
                continue
            }
            if index == messages.count - 1, let outgoing {
                result.append(message.withImageData(outgoing.data, mime: outgoing.mime))
                continue
            }
            let ref = BlobRef(sha256: image.ref.sha256, bytes: image.ref.bytes, mime: image.ref.mime)
            if let original = blobs.read(ref),
               let derived = ImageNormalizer.outgoingPayload(data: original, mime: ref.mime) {
                result.append(message.withImageData(derived.data, mime: derived.mime))
            } else {
                let marker = "\n（图已不在：\(image.ref.sha256.prefix(8))）"
                result.append(ChatMessage(role: message.role, content: message.content + marker))
            }
        }
        return result
    }

    // MARK: - grounding（P2 §8.4）

    /// `{recall_seqs, evidence_seqs}`：本轮真实给出的召回 seq 与其中 evidence=true 的 seq。
    public static func groundingJSON(recalled: [RecallHit]) -> JSONValue {
        var recallSeqs: [Int64] = []
        var evidenceSeqs: [Int64] = []
        for hit in recalled {
            if !recallSeqs.contains(hit.seq) { recallSeqs.append(hit.seq) }
            if hit.evidence, !evidenceSeqs.contains(hit.seq) { evidenceSeqs.append(hit.seq) }
        }
        return .object([
            "recall_seqs": .array(recallSeqs.map { .int($0) }),
            "evidence_seqs": .array(evidenceSeqs.map { .int($0) }),
        ])
    }

    // MARK: - 串行闸（actor 可重入，model.complete 的 await 期间不许别的回合插进来）

    private func acquire() async {
        if !busy {
            busy = true
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    private func release() {
        if waiters.isEmpty {
            busy = false
        } else {
            // 所有权直接转给下一个等着的回合，busy 保持 true
            waiters.removeFirst().resume()
        }
    }
}
