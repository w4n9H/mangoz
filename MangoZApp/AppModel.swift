import Foundation
import Combine
import MangoZCore
import MangoZKit

@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var status: AssistantStatus = .idle
    @Published private(set) var messages: [ProjectedMessage] = []
    @Published private(set) var lastReply: String?
    @Published private(set) var lastReplyTime: String?
    @Published var pinned = false
    @Published private(set) var focusTick = 0

    private var runtime: AgentRuntime?
    private var projector: Projector?
    private var booted = false

    var isWriting: Bool { status == .writing }

    var statusText: String { status.text }

    var statusIsAlert: Bool { status.isAlert }

    func requestInputFocus() {
        focusTick &+= 1
    }

    func boot() async {
        guard !booted else { return }
        booted = true
        let root: URL = ProcessInfo.processInfo.environment["MANGOZ_HOME"].map {
            URL(fileURLWithPath: $0, isDirectory: true)
        } ?? AppPaths.defaultRoot
        do {
            try AppPaths.prepare(root: root)
            let log = EventLog(directory: AppPaths.ledgerDirectory(root: root))
            let writer = LedgerWriter(log: log)
            let reader = LedgerReader(log: log)
            let dbURL = AppPaths.databaseURL(root: root)
            _ = try await ProjectionSync.catchUp(databaseURL: dbURL, reader: reader, writer: writer)
            let projector = try Projector(databaseURL: dbURL)
            let client = MiniMaxClient(apiKeyProvider: { MiniMaxKeychain.readAPIKey() })
            runtime = AgentRuntime(root: root, writer: writer, projector: projector, model: client)
            self.projector = projector
            refreshFromProjection()
            status = MiniMaxKeychain.readAPIKey() == nil ? .missingKey : .idle
        } catch {
            NSLog("MangoZ boot failed: \(error)")
            status = .offline
        }
    }

    /// 发一句：成功返回 true（调用方清草稿），失败返回 false（草稿保留）。
    @discardableResult
    func send(_ text: String, channel: String) async -> Bool {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        guard let runtime else {
            status = .offline
            return false
        }
        // 没配 key：不落账（P1 §9）
        if MiniMaxKeychain.readAPIKey() == nil {
            status = .missingKey
            return false
        }
        status = .writing
        do {
            _ = try await runtime.send(text, channel: channel)
            refreshFromProjection()
            status = .idle
            return true
        } catch let error as ModelClientError {
            refreshFromProjection()
            status = error == .missingKey ? .missingKey : .failed(error.shortReason)
            return false
        } catch {
            refreshFromProjection()
            status = .failed(Self.shortReason(error))
            return false
        }
    }

    func refreshFromProjection() {
        guard let projector else { return }
        let rows = (try? projector.messages()) ?? []
        messages = rows
        if let last = rows.last(where: { $0.role == "assistant" }) {
            lastReply = last.text
            lastReplyTime = TimeText.hhmm(fromISO: last.ts)
        } else {
            lastReply = nil
            lastReplyTime = nil
        }
    }

    private static func shortReason(_ error: Error) -> String {
        if let error = error as? ModelClientError { return error.shortReason }
        return "出错了"
    }
}
