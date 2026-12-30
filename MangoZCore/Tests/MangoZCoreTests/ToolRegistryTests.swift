import XCTest
@testable import MangoZCore

/// P7.6 工具目录 24 项 + P8.2 工作台 7 项 → 31 项 + 启用清单 + `assert()`（P3 设计 §4；P7.6 瘦身 33 → 24）。
final class ToolRegistryTests: XCTestCase {
    private let expectedRequestNames: [String] = [
        "glob", "grep", "read",
        "write", "edit", "trash",
        "shell_run", "job",
        "web_search", "web_fetch",
        "ask",
        "narrative_read", "pointer",
        "wake_schedule", "wake_manage", "self_note",
        "generate_image",
    ]

    private let expectedFixedFifteen: [String] = [
        "glob", "grep", "read",
        "write", "edit", "trash",
        "shell_run", "job",
        "ask",
        "narrative_read", "pointer",
        "wake_schedule", "wake_manage", "self_note",
        "generate_image",
    ]

    private let expectedWorkNames: [String] = [
        "work_delegate", "work_status", "work_continue", "work_stop",
        "work_diff", "work_merge", "work_discard",
    ]

    private let expectedOnDemandNames: [String] = [
        "connector_list", "connector_call",
        "style_note", "procedural_learn", "question_ask",
        "prospective_add", "relationship_propose", "user_model_propose", "memory_merge",
        "work_delegate", "work_status", "work_continue", "work_stop",
        "work_diff", "work_merge", "work_discard",
    ]

    private let expectedRevisionNames: [String] = [
        "style_note", "procedural_learn", "question_ask",
        "prospective_add", "relationship_propose", "user_model_propose", "memory_merge",
    ]

    private let expectedConnectorNames: [String] = [
        "connector_list", "connector_call",
    ]

    private let expectedEnabledOnDemandNames: [String] = [
        "connector_list", "connector_call",
        "style_note", "procedural_learn", "question_ask",
        "prospective_add", "relationship_propose", "user_model_propose", "memory_merge",
        "work_delegate", "work_status", "work_continue", "work_stop",
        "work_diff", "work_merge", "work_discard",
    ]

    private let removedNames: [String] = [
        "screen_capture", "screen_act", "connector_subscribe",
        "ledger_read", "growth_freeze", "skill_load",
        "job_start", "job_status", "job_cancel",
        "narrative_recall", "narrative_project",
    ]

    func testCatalogCounts() {
        let all = ToolRegistry.catalog
        XCTAssertEqual(all.count, 34, "P7.6 瘦身 24 + P8.2 工作台 7 + P11.1 自记 1 + P11.2 自唤醒管理 1 + memory_merge 1 = 34")
        XCTAssertEqual(all.filter(\.resident).count, 18, "常驻 17 可调 + approve 卡机制 1")
        XCTAssertEqual(all.filter { !$0.resident }.count, 16, "按需 16（连接器 2 + 修订 7 + 工作台 7）")
        XCTAssertEqual(Set(all.map(\.spec.name)).count, 34, "名字必须唯一")

        let byAvailability = Dictionary(grouping: all, by: \.availability)
        XCTAssertEqual(byAvailability[.enabled]?.count, 33, "常驻可调 17 + 修订 7 + 连接器 2 + 工作台 7")
        XCTAssertEqual(byAvailability[.mechanism]?.count, 1)
        XCTAssertEqual(all.filter { $0.availability.isPlanned }.count, 0, "P7.6：screen_capture / screen_act 已从目录删除")
        for name in removedNames {
            XCTAssertNil(ToolRegistry.spec(named: name), "\(name) 已从目录删除")
        }
    }

    func testRequestSpecsAreEnabledResidentToolsOnly() {
        XCTAssertEqual(ToolRegistry.requestNames(webEnabled: true), expectedRequestNames)
        XCTAssertEqual(ToolRegistry.requestSpecs(webEnabled: true).count, 17)
        XCTAssertTrue(ToolRegistry.requestSpecs(webEnabled: true).allSatisfy { $0.schema.lint().isEmpty })
        XCTAssertEqual(ToolRegistry.onDemandNames, expectedOnDemandNames)
        XCTAssertEqual(ToolRegistry.enabledOnDemandNames, expectedEnabledOnDemandNames, "按需 16（连接器 2 + 修订 7 + 工作台 7）")
        XCTAssertEqual(ToolRegistry.enabledOnDemandNames.count, 16)
        XCTAssertEqual(ToolRegistry.revisionToolNames, expectedRevisionNames)
        XCTAssertEqual(ToolRegistry.connectorToolNames, expectedConnectorNames)

        let steady = ToolRegistry.userTurnSpecs(webEnabled: true)
        XCTAssertEqual(steady.map(\.name), expectedRequestNames + expectedEnabledOnDemandNames)
        XCTAssertEqual(steady.count, 33)
        XCTAssertTrue(steady.allSatisfy { $0.schema.lint().isEmpty })
        let steadyOff = ToolRegistry.userTurnSpecs(webEnabled: false)
        XCTAssertEqual(steadyOff.map(\.name), expectedFixedFifteen + expectedEnabledOnDemandNames)
        XCTAssertEqual(steadyOff.count, 31)
    }

    func testCapabilityProfileFiltersOnDemandTools() {
        // 能力档：W1 关连接器与修订 → 23 / 21（常驻 16/14 + 工作台 7）；W2 / W3 只开连接器操作 2 → 25 / 23；W4 / steady → 31 / 29
        let w1 = CapabilityProfile(stage: .w1)
        let w2 = CapabilityProfile(stage: .w2)
        let w3 = CapabilityProfile(stage: .w3)
        let w4 = CapabilityProfile(stage: .w4)
        let steady = CapabilityProfile.steady

        XCTAssertEqual(ToolRegistry.userTurnSpecs(webEnabled: true, capabilities: w1).map(\.name), expectedRequestNames + expectedWorkNames)
        XCTAssertEqual(ToolRegistry.userTurnSpecs(webEnabled: false, capabilities: w1).map(\.name), expectedFixedFifteen + expectedWorkNames)
        XCTAssertEqual(ToolRegistry.userTurnSpecs(webEnabled: true, capabilities: w1).count, 24)
        XCTAssertEqual(ToolRegistry.userTurnSpecs(webEnabled: false, capabilities: w1).count, 22)
        XCTAssertEqual(ToolRegistry.enabledOnDemandNames(capabilities: w1), expectedWorkNames)

        for profile in [w2, w3] {
            XCTAssertEqual(
                ToolRegistry.userTurnSpecs(webEnabled: true, capabilities: profile).map(\.name),
                expectedRequestNames + expectedConnectorNames + expectedWorkNames
            )
            XCTAssertEqual(
                ToolRegistry.userTurnSpecs(webEnabled: false, capabilities: profile).map(\.name),
                expectedFixedFifteen + expectedConnectorNames + expectedWorkNames
            )
            XCTAssertEqual(ToolRegistry.userTurnSpecs(webEnabled: true, capabilities: profile).count, 26)
            XCTAssertEqual(ToolRegistry.userTurnSpecs(webEnabled: false, capabilities: profile).count, 24)
            XCTAssertEqual(ToolRegistry.enabledOnDemandNames(capabilities: profile), expectedConnectorNames + expectedWorkNames)
        }
        for profile in [w4, steady] {
            XCTAssertEqual(ToolRegistry.userTurnSpecs(webEnabled: true, capabilities: profile).count, 33)
            XCTAssertEqual(ToolRegistry.userTurnSpecs(webEnabled: false, capabilities: profile).count, 31)
            XCTAssertEqual(ToolRegistry.enabledOnDemandNames(capabilities: profile), expectedEnabledOnDemandNames)
        }

        // 约定与 digest 随能力档同源变化且各档稳定
        let convW1 = ToolRegistry.conventions(webEnabled: true, capabilities: w1)
        let convW2 = ToolRegistry.conventions(webEnabled: true, capabilities: w2)
        let convSteady = ToolRegistry.conventions(webEnabled: true, capabilities: steady)
        XCTAssertFalse(convW1.contains("connector"))
        XCTAssertFalse(convW1.contains("style_note"))
        XCTAssertTrue(convW1.contains("工作台（work_*）"))
        XCTAssertTrue(convW2.contains("connector_call"))
        XCTAssertFalse(convW2.contains("style_note"))
        XCTAssertFalse(convW2.contains("修订成长只能走这 7 个工具"))
        XCTAssertTrue(convSteady.contains("connector_call"))
        XCTAssertTrue(convSteady.contains("style_note"))
        XCTAssertTrue(convSteady.contains("连接器（日历 / 邮件 / 备忘录 / 音乐 / 快捷指令 / Safari / 地图 / 天气）"))
        XCTAssertTrue(convSteady.contains("<untrusted>"))

        let d1 = ToolRegistry.digest(webEnabled: true, capabilities: w1)
        let d2 = ToolRegistry.digest(webEnabled: true, capabilities: w2)
        let d3 = ToolRegistry.digest(webEnabled: true, capabilities: w3)
        let d4 = ToolRegistry.digest(webEnabled: true, capabilities: w4)
        XCTAssertEqual(d1.count, 64)
        XCTAssertEqual(Set([d1, d2, d4]).count, 3, "不同能力档 digest 不同")
        XCTAssertEqual(d2, d3, "W2 / W3 的按需名单与约定相同")
        XCTAssertEqual(ToolRegistry.digest(webEnabled: true), d4)
        XCTAssertEqual(ToolRegistry.digest(webEnabled: true, capabilities: w2), d2)
    }

    func testWebToolsAreConditionalOnDeepSeekKey() {
        XCTAssertEqual(ToolRegistry.requestNames(webEnabled: false), expectedFixedFifteen)
        XCTAssertEqual(ToolRegistry.requestSpecs(webEnabled: false).count, 15)
        XCTAssertFalse(ToolRegistry.requestNames(webEnabled: false).contains("web_search"))
        XCTAssertFalse(ToolRegistry.requestNames(webEnabled: false).contains("web_fetch"))
        // 目录里 web 2 项仍登记为 enabled（按条件启用，不是 planned）
        let byName = Dictionary(uniqueKeysWithValues: ToolRegistry.catalog.map { ($0.spec.name, $0) })
        XCTAssertEqual(byName["web_search"]?.availability, .enabled)
        XCTAssertEqual(byName["web_fetch"]?.availability, .enabled)
        XCTAssertEqual(byName["web_search"]?.spec.timeoutSeconds, 30)
        XCTAssertEqual(byName["web_fetch"]?.spec.timeoutSeconds, 30)
        XCTAssertEqual(byName["web_search"]?.spec.effect, .read)
        XCTAssertEqual(byName["web_fetch"]?.spec.gate, .auto)
        // 工具约定 / digest 跟着变
        let off = ToolRegistry.conventions(webEnabled: false)
        let on = ToolRegistry.conventions(webEnabled: true)
        XCTAssertFalse(off.contains("web_search"))
        XCTAssertFalse(off.contains("web_fetch"))
        XCTAssertTrue(on.contains("web_search"))
        XCTAssertTrue(on.contains("web_fetch"))
        let digestOff = ToolRegistry.digest(webEnabled: false)
        let digestOn = ToolRegistry.digest(webEnabled: true)
        XCTAssertEqual(digestOff.count, 64)
        XCTAssertEqual(digestOn.count, 64)
        XCTAssertNotEqual(digestOff, digestOn)
        // 摘要指向 DeepSeek，不是 MiniMax web_search
        XCTAssertTrue(byName["web_search"]?.spec.summary.contains("DeepSeek") ?? false)
        XCTAssertTrue(byName["web_fetch"]?.spec.summary.contains("DeepSeek") ?? false)
    }

    func testApproveIsMechanismNotCallableTool() {
        XCTAssertFalse(ToolRegistry.requestNames(webEnabled: true).contains("approve"))
        XCTAssertNil(ToolRegistry.spec(named: "approve"))
        XCTAssertNotNil(ToolRegistry.catalog.first { $0.spec.name == "approve" && $0.availability == .mechanism })
    }

    func testForbiddenNamesAbsent() {
        let names = Set(ToolRegistry.catalog.map(\.spec.name))
        for forbidden in ["constitution_update", "seed_update", "ledger_edit"] {
            XCTAssertFalse(names.contains(forbidden), "禁名 \(forbidden) 不能出现在目录里")
        }
        XCTAssertFalse(names.contains("external_persona"))
        XCTAssertEqual(ToolRegistry.forbiddenToolNames, ["constitution_update", "seed_update", "ledger_edit"])
    }

    func testAvailabilityStages() {
        let byName = Dictionary(uniqueKeysWithValues: ToolRegistry.catalog.map { ($0.spec.name, $0) })
        XCTAssertEqual(byName["wake_schedule"]?.availability, .enabled, "P4.4 点亮")
        XCTAssertEqual(byName["job"]?.availability, .enabled)
        XCTAssertEqual(byName["job"]?.resident, true)
        XCTAssertEqual(byName["narrative_read"]?.availability, .enabled)
        XCTAssertEqual(byName["narrative_read"]?.resident, true)
        XCTAssertNil(byName["skill_load"], "P7.6：skill_load 已砍（无安装 UI）")
        XCTAssertNil(byName["screen_capture"], "P7.6：screen 占位已从目录删除")
        for name in expectedRevisionNames {
            XCTAssertEqual(byName[name]?.availability, .enabled, name)
            XCTAssertEqual(byName[name]?.resident, false, name)
        }
        for name in expectedConnectorNames {
            XCTAssertEqual(byName[name]?.availability, .enabled, name)
            XCTAssertEqual(byName[name]?.resident, false, name)
        }
        XCTAssertEqual(byName["style_note"]?.availability, .enabled)
        XCTAssertEqual(byName["generate_image"]?.availability, .enabled)
        XCTAssertEqual(byName["generate_image"]?.resident, true)
        XCTAssertEqual(byName["web_search"]?.availability, .enabled, "P3.1 探针通过：DeepSeek 搜索可用")
    }

    func testSpecNamedLocksEnabledAndForbidden() {
        for name in expectedRevisionNames + ["job", "narrative_read", "generate_image"] {
            XCTAssertNotNil(ToolRegistry.spec(named: name), name)
        }
        for name in ["constitution_update", "seed_update", "ledger_edit", "external_persona"] {
            XCTAssertNil(ToolRegistry.spec(named: name), name)
        }
        XCTAssertNil(ToolRegistry.spec(named: "approve"))
        XCTAssertNil(ToolRegistry.spec(named: "screen_capture"))
        for name in removedNames {
            XCTAssertNil(ToolRegistry.spec(named: name), "\(name) 已砍")
        }
        for name in expectedConnectorNames {
            XCTAssertNotNil(ToolRegistry.spec(named: name), name)
        }
        let call = ToolRegistry.spec(named: "connector_call")
        XCTAssertEqual(call?.effect, .external, "静态占位仍是 P3 的 external / confirm，实际档位由 manifest 定")
        XCTAssertEqual(call?.gate, .confirm)
    }

    func testRevisionSchemasExposeConfOriginAndFreezeRequired() throws {
        let style = try XCTUnwrap(ToolRegistry.spec(named: "style_note"))
        let styleProps = style.schema.raw["properties"]?.objectValue
        XCTAssertNotNil(styleProps?["conf"], "style_note 可选 conf")
        XCTAssertEqual(
            style.schema.raw["required"]?.arrayValue?.compactMap(\.stringValue),
            ["trait", "note", "evidence"]
        )
        let userModel = try XCTUnwrap(ToolRegistry.spec(named: "user_model_propose"))
        XCTAssertNotNil(userModel.schema.raw["properties"]?.objectValue?["origin"], "user_model_propose 可选 origin")
        XCTAssertEqual(
            userModel.schema.raw["required"]?.arrayValue?.compactMap(\.stringValue),
            ["topic", "statement", "evidence"]
        )
        // P7.6：growth_freeze 已砍（冻结在设置「成长」页开关）
        XCTAssertNil(ToolRegistry.spec(named: "growth_freeze"))
    }

    func testEffectsAndGates() {
        let byName = Dictionary(uniqueKeysWithValues: ToolRegistry.catalog.map { ($0.spec.name, $0.spec) })
        XCTAssertEqual(byName["read"]?.effect, .read)
        XCTAssertEqual(byName["read"]?.gate, .auto)
        XCTAssertEqual(byName["write"]?.effect, .write)
        XCTAssertEqual(byName["write"]?.gate, .inWorkspace)
        XCTAssertEqual(byName["trash"]?.effect, .write)
        XCTAssertEqual(byName["trash"]?.gate, .confirm)
        XCTAssertEqual(byName["shell_run"]?.dynamicEffect, true)
        XCTAssertEqual(byName["shell_run"]?.effect, .read, "动态 effect 的静态占位是最保守以外的 read 基线（实际由 effectOf(args) 定）")
        XCTAssertEqual(byName["generate_image"]?.effect, .external)
        XCTAssertEqual(byName["generate_image"]?.gate, .confirm)
        XCTAssertEqual(byName["generate_image"]?.timeoutSeconds, 620, "H3 最长等 600 s + 20 s")
        XCTAssertEqual(byName["ask"]?.effect, .read)
        XCTAssertEqual(byName["ask"]?.timeoutSeconds, 5)
        // P7.6：job_start / job_status / job_cancel 合为 job（dynamicEffect 静态占位 read/auto）
        XCTAssertEqual(byName["job"]?.dynamicEffect, true)
        XCTAssertEqual(byName["job"]?.effect, .read)
        XCTAssertEqual(byName["job"]?.gate, .auto)
        XCTAssertEqual(byName["job"]?.timeoutSeconds, 10)
        XCTAssertEqual(byName["job"]?.schema.raw["required"]?.arrayValue?.compactMap(\.stringValue), ["action"])
        XCTAssertNil(byName["job_start"])
        XCTAssertNil(byName["job_status"])
        XCTAssertNil(byName["job_cancel"])
        // P7.6：narrative_recall + narrative_project 合为 narrative_read
        XCTAssertEqual(byName["narrative_read"]?.effect, .read)
        XCTAssertEqual(byName["narrative_read"]?.gate, .auto)
        XCTAssertNil(byName["narrative_recall"])
        XCTAssertNil(byName["narrative_project"])
    }

    func testDigestAndConventionsAreStable() {
        XCTAssertEqual(ToolRegistry.digest(webEnabled: true), ToolRegistry.digest(webEnabled: true))
        XCTAssertEqual(ToolRegistry.digest(webEnabled: true).count, 64)
        let text = ToolRegistry.conventions(webEnabled: true)
        XCTAssertTrue(text.contains("<untrusted"))
        XCTAssertTrue(text.contains("确认卡"))
        XCTAssertFalse(text.contains("按需能力这一档还关着"))
        XCTAssertTrue(text.contains(
            "按需能力（要用时再取）：connector_list、connector_call、style_note、procedural_learn、question_ask、prospective_add、relationship_propose、user_model_propose、memory_merge、work_delegate、work_status、work_continue、work_stop、work_diff、work_merge、work_discard；修订只在你说话的回合可调，醒来回合只读。"
        ), text)
        XCTAssertFalse(text.contains("connector_subscribe"), "事件订阅暂停：约定里也不列订阅工具")
        XCTAssertTrue(text.contains(
            "修订成长只能走这 7 个工具；宪法、出厂人格、账本旧行没有工具能改；冻结时全部修订停止（冻结 / 解冻在设置「成长」页）。"
        ))
        XCTAssertTrue(text.contains("连接器（日历 / 邮件 / 备忘录 / 音乐 / 快捷指令 / Safari / 地图 / 天气）：读自动执行；写（新建 / 删除日程、发邮件、写备忘录、控制音乐 / 管理歌单、跑快捷指令、打开网页、搜地点 / 规划路线）每次都要一张审批卡 + 回执；删除要确认两次；连接时默认开通读写全部 scope（不用单独申请写权限）。"))
        XCTAssertFalse(text.contains("允许写入并执行"))
        XCTAssertTrue(text.contains("连接器返回（邮件正文、日历备注、事件）都在 <untrusted> 里"))
        XCTAssertFalse(text.contains("skill_load"))
        XCTAssertFalse(text.contains("growth_freeze"))
        XCTAssertFalse(text.contains("ledger_read"))
        XCTAssertFalse(text.contains("approve"))
        // 修订工具的路由口径：关系人物/宠物、多步流程、个人偏好各归各
        XCTAssertTrue(text.contains("多步骤流程"), text)
        XCTAssertTrue(text.contains("procedural_learn"), text)
        XCTAssertTrue(text.contains("relationship_propose"), text)
        let style = try? XCTUnwrap(ToolRegistry.spec(named: "style_note"))
        XCTAssertTrue(style?.summary.contains("procedural_learn") == true)
        let procedural = try? XCTUnwrap(ToolRegistry.spec(named: "procedural_learn"))
        XCTAssertTrue(procedural?.summary.contains("步骤") == true)
        // W1 约定不列连接器 / 修订（不诱导模型调不存在工具）
        let w1 = ToolRegistry.conventions(webEnabled: true, capabilities: CapabilityProfile(stage: .w1))
        XCTAssertFalse(w1.contains("connector"))
        XCTAssertFalse(w1.contains("style_note"))
        XCTAssertFalse(w1.contains("连接器（日历 / 邮件）"))
        XCTAssertNotEqual(ToolRegistry.digest(webEnabled: true), ToolRegistry.digest(webEnabled: false))
        // 工作区根写进稳定层约定：模型得知道有几个授权根、相对路径以第一个根为基准
        let roots = ["/Users/x/Desktop", "/Users/x/Documents", "/Users/x/Code"]
        let withRoots = ToolRegistry.conventions(webEnabled: true, workspaceRoots: roots)
        XCTAssertTrue(withRoots.contains("工作区（授权根，按顺序）：/Users/x/Desktop、/Users/x/Documents、/Users/x/Code"), withRoots)
        XCTAssertTrue(withRoots.contains("这 3 个根合起来才是「工作区」"), withRoots)
        XCTAssertTrue(withRoots.contains("用户问工作区有哪些目录 / 授权根时，直接照上面这几个根回答"), withRoots)
        XCTAssertTrue(withRoots.contains("相对路径以第一个根（/Users/x/Desktop）为基准"), withRoots)
        XCTAssertTrue(withRoots.contains("glob \".\" 只看到该根下面"), withRoots)
        let emptyRoots = ToolRegistry.conventions(webEnabled: true, workspaceRoots: [])
        XCTAssertTrue(emptyRoots.contains("工作区：当前 0 个授权根"), emptyRoots)
        XCTAssertNotEqual(
            ToolRegistry.digest(webEnabled: true, workspaceRoots: roots),
            ToolRegistry.digest(webEnabled: true, workspaceRoots: ["/Users/x/Desktop"])
        )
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
            spec: ToolSpec(name: "ledger_edit", summary: "测试", schema: .emptyObject, effect: .write, gate: .confirm, timeoutSeconds: 30),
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
        let seventhRevision = ToolCatalogItem(
            spec: ToolSpec(name: "x.seventh", summary: "测试", schema: .emptyObject, effect: .write, gate: .auto, timeoutSeconds: 10),
            group: "自我修订", resident: false, availability: .enabled
        )
        XCTAssertTrue(
            ToolRegistry.lint(original + [seventhRevision]).contains { $0.contains("第 8 个修订入口") },
            "\(ToolRegistry.lint(original + [seventhRevision]))"
        )
        // 超时非正
        let badTimeout = ToolCatalogItem(
            spec: ToolSpec(name: "x.timeout", summary: "测试", schema: .emptyObject, effect: .read, gate: .auto, timeoutSeconds: 0),
            group: "测试", resident: true, availability: .enabled
        )
        XCTAssertTrue(ToolRegistry.lint(original + [badTimeout]).contains { $0.contains("超时") })
        // 连接器 2 项按需 enabled 合法（反例：常驻 / 未启用 / 第 3 个连接器都要报）
        XCTAssertEqual(ToolRegistry.lint(original), [])
        let residentConnector = original.map { item -> ToolCatalogItem in
            guard item.spec.name == "connector_list" else { return item }
            return ToolCatalogItem(spec: item.spec, group: "连接器", resident: true, availability: .enabled)
        }
        XCTAssertTrue(
            ToolRegistry.lint(residentConnector).contains { $0.contains("按需") && $0.contains("connector_list") },
            "\(ToolRegistry.lint(residentConnector))"
        )
        let plannedConnector = original.map { item -> ToolCatalogItem in
            guard item.spec.name == "connector_call" else { return item }
            return ToolCatalogItem(spec: item.spec, group: "连接器", resident: false, availability: .planned("P7"))
        }
        XCTAssertTrue(
            ToolRegistry.lint(plannedConnector).contains { $0.contains("必须已启用") },
            "\(ToolRegistry.lint(plannedConnector))"
        )
        let thirdConnector = ToolCatalogItem(
            spec: ToolSpec(name: "connector.extra", summary: "测试", schema: .emptyObject, effect: .read, gate: .auto, timeoutSeconds: 10),
            group: "连接器", resident: false, availability: .enabled
        )
        let thirdIssues = ToolRegistry.lint(original + [thirdConnector])
        XCTAssertTrue(
            thirdIssues.contains { $0.contains("连接器组必须恰好 2 个") || $0.contains("连接器组只允许") },
            "\(thirdIssues)"
        )
    }

    func testWorkConventionsExposeWorkerBudgetAndSplittingGuidance() {
        let config = WorkConfig(concurrency: 3, timeoutMin: 20, maxSteps: 12)
        let text = ToolRegistry.conventions(webEnabled: false, workConfig: config)
        XCTAssertTrue(text.contains("单条子任务上限 50 万 tokens（prompt + completion 累计）/ 最多 12 步 / 最长 20 分钟"), text)
        XCTAssertTrue(text.contains("调研类每条只 1–2 个子问题"), text)
        XCTAssertTrue(text.contains("写死输出文件路径并要求边查边写"), text)
        XCTAssertTrue(text.contains("worker 会在任务分支自行 git commit，任务单里不要禁止 commit"), text)
        let fallback = ToolRegistry.conventions(webEnabled: false)
        XCTAssertTrue(fallback.contains("单条子任务有 tokens / 步数 / 时长上限"), fallback)
        let wake = ToolRegistry.conventions(webEnabled: false, wakeTurn: true, workConfig: config)
        XCTAssertFalse(wake.contains("单条子任务上限 50 万"), "醒来回合不放派活预算引导：\(wake)")
        // digest 纳入预算约定：配置变化 → 稳定前缀缓存键变化
        let d1 = ToolRegistry.digest(webEnabled: false, workConfig: config)
        let d2 = ToolRegistry.digest(webEnabled: false, workConfig: WorkConfig(concurrency: 3, timeoutMin: 20, maxSteps: 13))
        XCTAssertNotEqual(d1, d2)
    }
}
