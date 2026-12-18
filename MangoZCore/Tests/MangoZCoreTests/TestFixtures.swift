import Foundation
@testable import MangoZCore

/// 测试公用：仓库真实 persona 文件（`mangoz/persona/`）与常用事件构造。
enum TestFixtures {
    static var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // MangoZCoreTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // MangoZCore
            .deletingLastPathComponent() // repo root
    }

    static func loadPersona() throws -> PersonaSpec {
        try PersonaSpec.load(
            directory: repoRoot.appending(path: "mangoz/persona", directoryHint: .isDirectory)
        )
    }

    static func hit(
        kind: RecallKind = .message, refID: String = "12", seq: Int64 = 12,
        ts: String = "2026-12-18T15:31:00.000+08:00", quote: String = "我爱拿铁",
        origin: RecallOrigin = .userSaid, weight: Double = 1.0, evidence: Bool = true
    ) -> RecallHit {
        RecallHit(
            kind: kind, refID: refID, seq: seq, ts: ts, quote: quote,
            origin: origin, weight: weight, evidence: evidence
        )
    }
}
