import XCTest
@testable import MangoZCore

/// P3.1 工具目录 33 项 + 启用清单 + `assert()`（P3 设计 §4；P6.3 点亮 `skill.load` + 修订 7）。
final class ToolRegistryTests: XCTestCase {
    private let expectedRequestNames: [String] = [
        "glob", "grep", "read",
        "write", "edit", "trash",
        "shell.run", "job.start", "job.status", "job.cancel",
        "web.search", "web.fetch",
        "ask",
        "ledger.read", "narrative.recall", "narrative.project", "pointer",
        "wake.schedule",
        "skill.load",
        "generate_image",
    ]

    private let expectedFixedEighteen: [String] = [
        "glob", "grep", "read",
        "write", "edit", "trash",
        "shell.run", "job.start", "job.status", "job.cancel",
        "ask",
        "ledger.read", "narrative.recall", "narrative.project", "pointer",
        "wake.schedule",
        "skill.load",
        "generate_image",
    ]

    private let expectedOnDemandNames: [String] = [
        "connector.list", "connector.call", "connector.subscribe",
        "screen.capture", "screen.act",
        "style.note", "procedural.learn", "question.ask",
        "prospective.add", "relationship.propose", "user_model.propose", "growth.freeze",
    ]

    private let expectedRevisionNames: [String] = [
        "style.note", "procedural.learn", "question.ask",
        "prospective.add", "relationship.propose", "user_model.propose", "growth.freeze",
    ]

    func testCatalogCounts() {
        let all = ToolRegistry.catalog
        XCTAssertEqual(all.count, 33)
        XCTAssertEqual(all.filter(\.resident).count, 21, "常驻 20 + 生图 1")
        XCTAssertEqual(all.filter { !$0.resident }.count, 12, "按需 12")
        XCTAssertEqual(Set(all.map(\.spec.name)).count, 33, "名字必须唯一")

        let byAvailability = Dictionary(grouping: all, by: \.availability)
        XCTAssertEqual(byAvailability[.enabled]?.count, 27, "常驻可调 20 + 修订 7")
        XCTAssertEqual(byAvailability[.mechanism]?.count, 1)
        XCTAssertEqual(byAvailability.map { $0.key.isPlanned ? $0.value.count : 0 }.reduce(0, +), 5)
        let planned = all.filter { $0.availability.isPlanned }.map(\.spec.name)
        XCTAssertEqual(Set(planned), ["connector.list", "connector.call", "connector.subscribe", "screen.capture", "screen.act"])
    }

    func testRequestSpecsAreEnabledResidentToolsOnly() {
        XCTAssertEqual(ToolRegistry.requestNames(webEnabled: true), expectedRequestNames)
        XCTAssertEqual(ToolRegistry.requestSpecs(webEnabled: true).count, 20)
        XCTAssertTrue(ToolRegistry.requestSpecs(webEnabled: true).allSatisfy { $0.schema.lint().isEmpty })
        XCTAssertEqual(ToolRegistry.onDemandNames, expectedOnDemandNames)
        XCTAssertEqual(ToolRegistry.enabledOnDemandNames, expectedRevisionNames)
        XCTAssertEqual(ToolRegistry.revisionToolNames, expectedRevisionNames)

        let userTurn = ToolRegistry.userTurnSpecs(webEnabled: true)
        XCTAssertEqual(userTurn.map(\.name), expectedRequestNames + expectedRevisionNames)
        XCTAssertEqual(userTurn.count, 27)
        XCTAssertTrue(userTurn.allSatisfy { $0.schema.lint().isEmpty })
        let userTurnOff = ToolRegistry.userTurnSpecs(webEnabled: false)
        XCTAssertEqual(userTurnOff.map(\.name), expectedFixedEighteen + expectedRevisionNames)
        XCTAssertEqual(userTurnOff.count, 25)
    }

    func testWebToolsAreConditionalOnDeepSeekKey() {
        XCTAssertEqual(ToolRegistry.requestNames(webEnabled: false), expectedFixedEighteen)
        XCTAssertEqual(ToolRegistry.requestSpecs(webEnabled: false).count, 18)
        XCTAssertFalse(ToolRegistry.requestNames(webEnabled: false).contains("web.search"))
        XCTAssertFalse(ToolRegistry.requestNames(webEnabled: false).contains("web.fetch"))
        // 目录里 web 2 项仍登记为 enabled（按条件启用，不是 planned）
        let byName = Dictionary(uniqueKeysWithValues: ToolRegistry.catalog.map { ($0.spec.name, $0) })
        XCTAssertEqual(byName["web.search"]?.availability, .enabled)
        XCTAssertEqual(byName["web.fetch"]?.availability, .enabled)
        XCTAssertEqual(byName["web.search"]?.spec.timeoutSeconds, 30)
        XCTAssertEqual(byName["web.fetch"]?.spec.timeoutSeconds, 30)
        XCTAssertEqual(byName["web.search"]?.spec.effect, .read)
        XCTAssertEqual(byName["web.fetch"]?.spec.gate, .auto)
        // 工具约定 / digest 跟着变
        let off = ToolRegistry.conventions(webEnabled: false)
        let on = ToolRegistry.conventions(webEnabled: true)
        XCTAssertFalse(off.contains("web.search"))
        XCTAssertFalse(off.contains("web.fetch"))
        XCTAssertTrue(on.contains("web.search"))
        XCTAssertTrue(on.contains("web.fetch"))
        let digestOff = ToolRegistry.digest(webEnabled: false)
        let digestOn = ToolRegistry.digest(webEnabled: true)
        XCTAssertEqual(digestOff.count, 64)
        XCTAssertEqual(digestOn.count, 64)
        XCTAssertNotEqual(digestOff, digestOn)
        // 摘要指向 DeepSeek，不是 MiniMax web_search
        XCTAssertTrue(byName["web.search"]?.spec.summary.contains("DeepSeek") ?? false)
        XCTAssertTrue(byName["web.fetch"]?.spec.summary.contains("DeepSeek") ?? false)
    }

    func testApproveIsMechanismNotCallableTool() {
        XCTAssertFalse(ToolRegistry.requestNames(webEnabled: true).contains("approve"))
        XCTAssertNil(ToolRegistry.spec(named: "approve"))
        XCTAssertNotNil(ToolRegistry.catalog.first { $0.spec.name == "approve" && $0.availability == .mechanism })
    }

    func testForbiddenNamesAbsent() {
        let names = Set(ToolRegistry.catalog.map(\.spec.name))
        for forbidden in ["constitution.update", "seed.update", "ledger.edit"] {
            XCTAssertFalse(names.contains(forbidden), "禁名 \(forbidden) 不能出现在目录里")
        }
        XCTAssertFalse(names.contains("external.persona"))
        XCTAssertEqual(ToolRegistry.forbiddenToolNames, ["constitution.update", "seed.update", "ledger.edit"])
    }

    func testAvailabilityStages() {
        let byName = Dictionary(uniqueKeysWithValues: ToolRegistry.catalog.map { ($0.spec.name, $0) })
        XCTAssertEqual(byName["wake.schedule"]?.availability, .enabled, "P4.4 点亮")
        XCTAssertEqual(byName["skill.load"]?.availability, .enabled, "P6.3 点亮")
        XCTAssertEqual(byName["skill.load"]?.resident, true)
        for name in expectedRevisionNames {
            XCTAssertEqual(byName[name]?.availability, .enabled, name)
            XCTAssertEqual(byName[name]?.resident, false, name)
        }
        XCTAssertEqual(byName["connector.list"]?.availability, .planned("P7"))
        XCTAssertEqual(byName["screen.capture"]?.availability, .planned("不上线"))
        XCTAssertEqual(byName["style.note"]?.availability, .enabled)
        XCTAssertEqual(byName["generate_image"]?.availability, .enabled)
        XCTAssertEqual(byName["generate_image"]?.resident, true)
        XCTAssertEqual(byName["web.search"]?.availability, .enabled, "P3.1 探针通过：MiniMax server tool web_search 可用")
    }

    func testSpecNamedLocksEnabledAndForbidden() {
        for name in expectedRevisionNames + ["skill.load"] {
            XCTAssertNotNil(ToolRegistry.spec(named: name), name)
        }
        for name in ["constitution.update", "seed.update", "ledger.edit", "external.persona"] {
            XCTAssertNil(ToolRegistry.spec(named: name), name)
        }
        XCTAssertNil(ToolRegistry.spec(named: "approve"))
        XCTAssertNil(ToolRegistry.spec(named: "connector.list"))
        XCTAssertNil(ToolRegistry.spec(named: "screen.capture"))
    }

    func testRevisionSchemasExposeConfOriginAndFreezeRequired() throws {
        let style = try XCTUnwrap(ToolRegistry.spec(named: "style.note"))
        let styleProps = style.schema.raw["properties"]?.objectValue
        XCTAssertNotNil(styleProps?["conf"], "style.note 可选 conf")
        XCTAssertEqual(
            style.schema.raw["required"]?.arrayValue?.compactMap(\.stringValue),
            ["trait", "note", "evidence"]
        )
        let userModel = try XCTUnwrap(ToolRegistry.spec(named: "user_model.propose"))
        XCTAssertNotNil(userModel.schema.raw["properties"]?.objectValue?["origin"], "user_model.propose 可选 origin")
        XCTAssertEqual(
            userModel.schema.raw["required"]?.arrayValue?.compactMap(\.stringValue),
            ["topic", "statement", "evidence"]
        )
        let freeze = try XCTUnwrap(ToolRegistry.spec(named: "growth.freeze"))
        XCTAssertEqual(
            freeze.schema.raw["required"]?.arrayValue?.compactMap(\.stringValue),
            ["frozen"]
        )
    }

    func testEffectsAndGates() {
        let byName = Dictionary(uniqueKeysWithValues: ToolRegistry.catalog.map { ($0.spec.name, $0.spec) })
        XCTAssertEqual(byName["read"]?.effect, .read)
        XCTAssertEqual(byName["read"]?.gate, .auto)
        XCTAssertEqual(byName["write"]?.effect, .write)
        XCTAssertEqual(byName["write"]?.gate, .inWorkspace)
        XCTAssertEqual(byName["trash"]?.effect, .write)
        XCTAssertEqual(byName["trash"]?.gate, .confirm)
        XCTAssertEqual(byName["shell.run"]?.dynamicEffect, true)
        XCTAssertEqual(byName["shell.run"]?.effect, .read, "动态 effect 的静态占位是最保守以外的 read 基线（实际由 effectOf(args) 定）")
        XCTAssertEqual(byName["generate_image"]?.effect, .external)
        XCTAssertEqual(byName["generate_image"]?.gate, .confirm)
        XCTAssertEqual(byName["generate_image"]?.timeoutSeconds, 620, "H3 最长等 600 s + 20 s")
        XCTAssertEqual(byName["ask"]?.effect, .read)
        XCTAssertEqual(byName["ask"]?.timeoutSeconds, 5)
        XCTAssertEqual(byName["job.start"]?.gate, .confirm)
        XCTAssertEqual(byName["job.start"]?.timeoutSeconds, 10)
        XCTAssertEqual(byName["job.cancel"]?.gate, .auto)
    }

    func testDigestAndConventionsAreStable() {
        XCTAssertEqual(ToolRegistry.digest(webEnabled: true), ToolRegistry.digest(webEnabled: true))
        XCTAssertEqual(ToolRegistry.digest(webEnabled: true).count, 64)
        let text = ToolRegistry.conventions(webEnabled: true)
        XCTAssertTrue(text.contains("<untrusted"))
        XCTAssertTrue(text.contains("确认卡"))
        XCTAssertFalse(text.contains("按需能力还没接入"))
        XCTAssertTrue(text.contains(
            "按需能力（要用时再取）：style.note、procedural.learn、question.ask、prospective.add、relationship.propose、user_model.propose、growth.freeze；修订只在你说话的回合可调，醒来回合只读。"
        ), text)
        XCTAssertTrue(text.contains(
            "修订成长只能走这 7 个工具；宪法、出厂人格、账本旧行没有工具能改；冻结时全部修订停止。"
        ))
        XCTAssertTrue(text.contains("skill.load"))
        XCTAssertFalse(text.contains("approve"))
        XCTAssertNotEqual(ToolRegistry.digest(webEnabled: true), ToolRegistry.digest(webEnabled: false))
    }

    func testWireShapeForRequestTools() throws {
        let read = try XCTUnwrap(ToolRegistry.spec(named: "read"))
        let wire = read.wire.objectValue
        XCTAssertEqual(wire?["type"]?.stringValue, "function")
        let fn = wire?["function"]?.objectValue
        XCTAssertEqual(fn?["name"]?.stringValue, "read")
        XCTAssertFalse((fn?["description"]?.stringValue ?? "").isEmpty)
        XCTAssertEqual(fn?["parameters"]?.objectValue?["type"]?.stringValue, "object")
    }

    func testAssertPassesAndLintIsEmpty() {
        XCTAssertEqual(ToolRegistry.lint(), [])
        XCTAssertNoThrow(try ToolRegistry.assert())
    }

    func testLintCatchesBrokenCatalogs() throws {
        let original = ToolRegistry.catalog
        // 重名
        XCTAssertTrue(ToolRegistry.lint(original + [original[0]]).contains { $0.contains("重名") })
        // 缺 summary
        let noSummary = ToolCatalogItem(
            spec: ToolSpec(name: "x.y", summary: "", schema: .emptyObject, effect: .read, gate: .auto, timeoutSeconds: 30),
            group: "测试", resident: true, availability: .enabled
        )
        XCTAssertTrue(ToolRegistry.lint(original + [noSummary]).contains { $0.contains("summary") })
        // read 却配 confirm
        let badGate = ToolCatalogItem(
            spec: ToolSpec(name: "x.z", summary: "测试", schema: .emptyObject, effect: .read, gate: .confirm, timeoutSeconds: 30),
            group: "测试", resident: true, availability: .enabled
        )
        XCTAssertTrue(ToolRegistry.lint(original + [badGate]).contains { $0.contains("gate") })
        // external 却配 auto
        let badExternal = ToolCatalogItem(
            spec: ToolSpec(name: "x.w", summary: "测试", schema: .emptyObject, effect: .external, gate: .auto, timeoutSeconds: 30),
            group: "测试", resident: true, availability: .enabled
        )
        XCTAssertTrue(ToolRegistry.lint(original + [badExternal]).contains { $0.contains("external") })
        // 禁名混进来
        let forbidden = ToolCatalogItem(
            spec: ToolSpec(name: "ledger.edit", summary: "测试", schema: .emptyObject, effect: .write, gate: .confirm, timeoutSeconds: 30),
            group: "测试", resident: false, availability: .planned("P6")
        )
        XCTAssertTrue(ToolRegistry.lint(original + [forbidden]).contains { $0.contains("禁名") })
        // 坏 schema
        let badSchema = ToolCatalogItem(
            spec: ToolSpec(name: "x.bad", summary: "测试", schema: JSONSchema(.string("x")), effect: .read, gate: .auto, timeoutSeconds: 30),
            group: "测试", resident: true, availability: .enabled
        )
        XCTAssertTrue(ToolRegistry.lint(original + [badSchema]).contains { $0.contains("schema") })
        // 非修订按需能力 enabled：仍报「按需」
        let enabledOnDemand = ToolCatalogItem(
            spec: ToolSpec(name: "x.od", summary: "测试", schema: .emptyObject, effect: .read, gate: .auto, timeoutSeconds: 30),
            group: "测试", resident: false, availability: .enabled
        )
        XCTAssertTrue(ToolRegistry.lint(original + [enabledOnDemand]).contains { $0.contains("按需") })
        // 第 8 个修订入口：自我修订组出现名单外的名字 → 报「第 8 个修订入口」
        let eighthRevision = ToolCatalogItem(
            spec: ToolSpec(name: "x.eighth", summary: "测试", schema: .emptyObject, effect: .write, gate: .auto, timeoutSeconds: 10),
            group: "自我修订", resident: false, availability: .enabled
        )
        XCTAssertTrue(
            ToolRegistry.lint(original + [eighthRevision]).contains { $0.contains("第 8 个修订入口") },
            "\(ToolRegistry.lint(original + [eighthRevision]))"
        )
        // 超时非正
        let badTimeout = ToolCatalogItem(
            spec: ToolSpec(name: "x.timeout", summary: "测试", schema: .emptyObject, effect: .read, gate: .auto, timeoutSeconds: 0),
            group: "测试", resident: true, availability: .enabled
        )
        XCTAssertTrue(ToolRegistry.lint(original + [badTimeout]).contains { $0.contains("超时") })
    }
}
