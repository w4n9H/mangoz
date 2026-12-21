import Foundation
import MangoZKit

/// P5.8 手测数据注入（仅 DEBUG 启动开关 `MANGOZ_SEED_NARRATIVE=1` 调用；不改正常能力）。
/// 把示例 用户模型 / 朋友 / 承诺 / 程序 / 情景 以真实账本事件写进当前数据根（默认 `~/.mangoz`），
/// 由投影现读；幂等：示例程序（`marker`）已存在即整批跳过。
public enum NarrativeDemoSeed {
    /// 幂等标记：示例程序名（也会出现在「程序」页首张卡）。
    public static let marker = "查日志三步"

    @discardableResult
    public static func seed(
        writer: LedgerWriter,
        projector: Projector,
        now: Date = Date(),
        timeZone: TimeZone = .current
    ) async throws -> Bool {
        if try projector.procedures().contains(where: { $0.name == marker }) {
            return false
        }
        var anchor = try projector.lastSeq() ?? 0
        let startSeq = anchor + 1

        // 1) 用户模型（about=self 的 active fact；覆盖 长期有效 / 持续观察 / 已降权 三类标签）
        let selfFacts: [(topic: String, statement: String, origin: String)] = [
            ("作息", "每天六点半起床，先看十分钟日历再开始干活", "user_said"),
            ("口味", "爱喝拿铁，不太吃甜", "tool_output"),
            ("脾气", "性子偏急，讨厌被催；给明确截止时间更舒服", "user_said"),
            ("节奏", "晚上效率更高，重要的事放到饭后", "inference"),
            ("偏好", "更喜欢晚上工作，安静时效率更高", "user_said"),
        ]
        var lastSelfFactSeq: Int64 = 0
        for fact in selfFacts {
            let event = try await writer.appendCorrection(
                about: "self", topic: fact.topic, statement: fact.statement,
                sourceSeq: anchor + 1, origin: fact.origin
            )
            try projector.apply(event)
            anchor = event.seq
            lastSelfFactSeq = event.seq
        }
        // 最后一条（偏好）降权一次，让「已降权」标签在 user_said 来源上也可见
        let demote = try await writer.appendForget(
            op: "demote", ids: ["f_\(lastSelfFactSeq)"], source: .user
        )
        try projector.apply(demote)
        anchor = demote.seq

        // 2) 朋友（relationship.propose → people；关于他的事走 correction(about: personID)）
        let peopleSeed: [(name: String, rel: String, privacy: String)] = [
            ("阿哲", "朋友", "normal"),
            ("小满", "同事", "private"),
        ]
        var personIDs: [String] = []
        for person in peopleSeed {
            let event = try await writer.appendGrowth(
                op: "apply", tool: "relationship.propose",
                args: .object([
                    "name": .string(person.name),
                    "rel": .string(person.rel),
                    "privacy": .string(person.privacy),
                ]),
                evidence: [anchor], source: .user
            )
            try projector.apply(event)
            anchor = event.seq
            personIDs.append("p_\(event.seq)")
        }
        let personFacts: [(about: String, topic: String, statement: String)] = [
            (personIDs[0], "求职", "在准备面试"),
            (personIDs[0], "作息", "晚上九点后才有空，白天别去打搅"),
            (personIDs[0], "约定", "答应这周帮他改简历"),
            (personIDs[1], "工作", "和你同组，负责数据看板"),
            (personIDs[1], "沟通", "说话直接，有问题可以直说"),
        ]
        for fact in personFacts {
            let event = try await writer.appendCorrection(
                about: fact.about, topic: fact.topic, statement: fact.statement,
                sourceSeq: anchor + 1, origin: "user_said"
            )
            try projector.apply(event)
            anchor = event.seq
        }

        // 3) 承诺（prospective.add apply → open / 逾期；再补 done / dropped 各一条）
        let reportDue = dueString(now: now, timeZone: timeZone, days: 3, hour: 18, minute: 0)
        let report = try await addProspect(
            writer: writer, projector: projector, kind: "promise",
            title: "周五 18:00 前把项目复审报告交给老陈",
            dueAt: reportDue, evidenceSeq: anchor
        )
        anchor = report.1.seq

        let callDue = dueString(now: now, timeZone: timeZone, days: -1, hour: 9, minute: 0)
        let call = try await addProspect(
            writer: writer, projector: projector, kind: "todo",
            title: "给妈妈回个电话",
            dueAt: callDue, evidenceSeq: anchor
        )
        anchor = call.1.seq

        let backupDue = dueString(now: now, timeZone: timeZone, days: -2, hour: 20, minute: 0)
        let backup = try await addProspect(
            writer: writer, projector: projector, kind: "todo",
            title: "把年度照片备份到移动硬盘",
            dueAt: backupDue, evidenceSeq: anchor
        )
        anchor = backup.1.seq
        let backupDone = try await writer.appendProspect(op: "done", id: backup.0, source: .user)
        try projector.apply(backupDone)
        anchor = backupDone.seq

        let gymDue = dueString(now: now, timeZone: timeZone, days: 5, hour: 10, minute: 0)
        let gym = try await addProspect(
            writer: writer, projector: projector, kind: "todo",
            title: "周末去健身房办卡",
            dueAt: gymDue, evidenceSeq: anchor
        )
        anchor = gym.1.seq
        let gymDropped = try await writer.appendProspect(
            op: "dropped", id: gym.0, note: "最近太忙，先缓缓", source: .user
        )
        try projector.apply(gymDropped)
        anchor = gymDropped.seq

        // 4) 程序（先写另一条，再写 marker → marker 的 updated_seq 最新，排在首张）
        let weekly = try await writer.appendGrowth(
            op: "apply", tool: "procedural.learn",
            args: .object([
                "name": .string("周记整理四问"),
                "when_to_use": .string("每周日晚上整理这一周"),
                "steps": .array([
                    "这周哪件事最花时间",
                    "哪件事推进了长期目标",
                    "哪句话/承诺还没兑现",
                    "下周只留三件最重要的事",
                ].map { .string($0) }),
            ]),
            evidence: [anchor], source: .nightly
        )
        try projector.apply(weekly)
        anchor = weekly.seq

        let logs = try await writer.appendGrowth(
            op: "apply", tool: "procedural.learn",
            args: .object([
                "name": .string(marker),
                "when_to_use": .string("排查线上报错 / 流水线红了"),
                "steps": .array([
                    "先看最后 50 行",
                    "grep ERROR 找首次异常",
                    "复现一次再给结论",
                ].map { .string($0) }),
            ]),
            evidence: [anchor], source: .nightly
        )
        try projector.apply(logs)
        anchor = logs.seq

        // 5) 情景（先写昨天，再写今天 → created_seq 今天更大，排第一）
        let today = Timestamp.dayString(from: now, timeZone: timeZone)
        let yesterday = Timestamp.dayString(
            from: now.addingTimeInterval(-86_400), timeZone: timeZone
        )
        let olderEpisode = try await writer.appendEpisode(
            id: "ep_demo_\(yesterday)", day: yesterday,
            title: "周日爬山与火锅",
            body: "你和阿哲约了去爬山，聊到他最近在准备面试；晚上一起吃火锅，你说这周要帮他把简历改完。",
            fromSeq: startSeq, toSeq: anchor
        )
        try projector.apply(olderEpisode)
        let todayEpisode = try await writer.appendEpisode(
            id: "ep_demo_\(today)", day: today,
            title: "周一赶工与承诺",
            body: "你早上先看日历排了三件事，下午把复审报告改完；答应周五 18:00 前交给老陈，并把提醒挂上。",
            fromSeq: startSeq, toSeq: anchor
        )
        try projector.apply(todayEpisode)
        return true
    }

    // MARK: - 辅助

    private static func addProspect(
        writer: LedgerWriter,
        projector: Projector,
        kind: String,
        title: String,
        dueAt: String,
        evidenceSeq: Int64
    ) async throws -> (id: String, event: LedgerEvent) {
        let event = try await writer.appendGrowth(
            op: "apply", tool: "prospective.add",
            args: .object([
                "kind": .string(kind),
                "title": .string(title),
                "due_at": .string(dueAt),
            ]),
            evidence: [evidenceSeq], source: .user
        )
        try projector.apply(event)
        return ("p_\(event.seq)", event)
    }

    private static func dueString(
        now: Date, timeZone: TimeZone, days: Int, hour: Int, minute: Int
    ) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let base = calendar.date(byAdding: .day, value: days, to: now) ?? now
        var components = calendar.dateComponents([.year, .month, .day], from: base)
        components.hour = hour
        components.minute = minute
        components.second = 0
        let date = calendar.date(from: components) ?? base
        return Timestamp.string(from: date, timeZone: timeZone)
    }
}
