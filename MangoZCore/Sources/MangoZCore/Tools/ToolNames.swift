import Foundation

/// 工具命名的历史兼容（2026-12-24 统一改下划线，点 → `_`）。
///
/// 2026-12-24 之前落账的 `tool_call` / `tool_result` / `approval` / `growth` 事件里
/// 工具名带点号（如 `style.note`）；现在所有工具名一律带下划线（`style_note`）。
/// 读历史账本 / 旧投影库时统一经 `canonical(_:)` 折算成现行名字，写账与新事件一律用现行名字。
/// 旧名只在这个文件里出现（`docs/raw` 原始归档与已发布版本的 `CHANGELOG.md` 除外）。
public enum ToolNames {
    /// 旧（带点）→ 现行（下划线）对照；已砍 / 禁名也列上，供历史账本 / 工作账单显示。
    public static let legacyToCurrent: [String: String] = [
        "shell.run": "shell_run",
        "web.search": "web_search",
        "web.fetch": "web_fetch",
        "narrative.read": "narrative_read",
        "narrative.recall": "narrative_recall",
        "narrative.project": "narrative_project",
        "wake.schedule": "wake_schedule",
        "connector.list": "connector_list",
        "connector.call": "connector_call",
        "connector.subscribe": "connector_subscribe",
        "style.note": "style_note",
        "procedural.learn": "procedural_learn",
        "question.ask": "question_ask",
        "prospective.add": "prospective_add",
        "relationship.propose": "relationship_propose",
        "user_model.propose": "user_model_propose",
        "memory.merge": "memory_merge",
        "constitution.update": "constitution_update",
        "seed.update": "seed_update",
        "ledger.edit": "ledger_edit",
        "ledger.read": "ledger_read",
        "growth.freeze": "growth_freeze",
        "screen.capture": "screen_capture",
        "screen.act": "screen_act",
        "job.start": "job_start",
        "job.status": "job_status",
        "job.cancel": "job_cancel",
        "skill.load": "skill_load",
        "external.persona": "external_persona",
        "work.delegate": "work_delegate",
        "work.continue": "work_continue",
        "work.merge": "work_merge",
        "work.discard": "work_discard",
        "work.status": "work_status",
        "work.diff": "work_diff",
        "work.stop": "work_stop",
        "work.models": "work_models",
        "work.resume": "work_resume",
        "work.message": "work_message",
    ]

    /// 现行名字原样返回；旧带点名折算成下划线名；未知名字原样返回。
    public static func canonical(_ name: String) -> String {
        legacyToCurrent[name] ?? name
    }
}
