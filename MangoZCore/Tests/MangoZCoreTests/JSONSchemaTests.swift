import XCTest
@testable import MangoZCore

/// P3.1 工具契约骨架：最小 JSON Schema 值型 + 校验器（不引第三方）。
final class JSONSchemaTests: XCTestCase {
    private func sampleSchema() -> JSONSchema {
        .object(
            properties: [
                "path": .string(minLength: 1, maxLength: 200, description: "文件路径"),
                "limit": .integer(minimum: 1, maximum: 500),
                "mode": .string(enum: ["read", "write"]),
                "force": .boolean(),
                "tags": .array(items: .string(minLength: 1)),
            ],
            required: ["path"]
        )
    }

    func testObjectBuilderEmitsOpenAICompatibleShape() {
        let schema = sampleSchema()
        let obj = schema.json.objectValue
        XCTAssertEqual(obj?["type"]?.stringValue, "object")
        XCTAssertEqual(obj?["additionalProperties"]?.boolValue, false)
        XCTAssertEqual(obj?["required"]?.arrayValue?.compactMap(\.stringValue), ["path"])
        let props = obj?["properties"]?.objectValue
        XCTAssertEqual(props?["path"]?.objectValue?["type"]?.stringValue, "string")
        XCTAssertEqual(props?["path"]?.objectValue?["minLength"]?.intValue, 1)
        XCTAssertEqual(props?["mode"]?.objectValue?["enum"]?.arrayValue?.compactMap(\.stringValue), ["read", "write"])
        XCTAssertEqual(props?["tags"]?.objectValue?["items"]?.objectValue?["type"]?.stringValue, "string")
    }

    func testValidArgsPass() {
        let args: JSONValue = .object([
            "path": .string("/tmp/a.txt"),
            "limit": .int(20),
            "mode": .string("read"),
            "force": .bool(false),
            "tags": .array([.string("a"), .string("b")]),
        ])
        XCTAssertNil(JSONSchema.validate(args, against: sampleSchema()))
    }

    func testMissingRequiredReportsField() {
        let error = JSONSchema.validate(.object(["limit": .int(1)]), against: sampleSchema())
        XCTAssertEqual(error, "缺少必填参数：path")
    }

    func testWrongTypeAndEnumAndRange() {
        XCTAssertEqual(
            JSONSchema.validate(.object(["path": .int(3)]), against: sampleSchema()),
            "参数 path 应为 string"
        )
        XCTAssertEqual(
            JSONSchema.validate(.object(["path": .string("a"), "mode": .string("delete")]), against: sampleSchema()),
            "参数 mode 取值不在允许列表：delete"
        )
        XCTAssertEqual(
            JSONSchema.validate(.object(["path": .string("a"), "limit": .int(0)]), against: sampleSchema()),
            "参数 limit 小于下限 1"
        )
        XCTAssertEqual(
            JSONSchema.validate(.object(["path": .string("a"), "limit": .int(501)]), against: sampleSchema()),
            "参数 limit 大于上限 500"
        )
        XCTAssertEqual(
            JSONSchema.validate(.object(["path": .string("a"), "force": .string("yes")]), against: sampleSchema()),
            "参数 force 应为 boolean"
        )
    }

    func testUnknownPropertyRejectedWhenAdditionalPropertiesFalse() {
        let error = JSONSchema.validate(
            .object(["path": .string("a"), "smuggled": .string("x")]), against: sampleSchema()
        )
        XCTAssertEqual(error, "多出未知参数：smuggled")
    }

    func testUnknownPropertyAllowedWhenAdditionalPropertiesNotFalse() {
        let schema = JSONSchema(.object([
            "type": .string("object"),
            "properties": .object(["path": .object(["type": .string("string")])]),
        ]))
        XCTAssertNil(JSONSchema.validate(.object(["path": .string("a"), "extra": .int(1)]), against: schema))
    }

    func testStringLengthAndArrayItems() {
        XCTAssertEqual(
            JSONSchema.validate(.object(["path": .string("")]), against: sampleSchema()),
            "参数 path 太短（至少 1 字）"
        )
        let long = String(repeating: "a", count: 201)
        XCTAssertEqual(
            JSONSchema.validate(.object(["path": .string(long)]), against: sampleSchema()),
            "参数 path 太长（最多 200 字）"
        )
        let badItems = JSONValue.object([
            "path": .string("a"),
            "tags": .array([.string("ok"), .int(2)]),
        ])
        XCTAssertEqual(
            JSONSchema.validate(badItems, against: sampleSchema()),
            "参数 tags 第 2 项：参数应为 string"
        )
        let emptyItem = JSONValue.object(["path": .string("a"), "tags": .array([.string("")])])
        XCTAssertEqual(
            JSONSchema.validate(emptyItem, against: sampleSchema()),
            "参数 tags 第 1 项：参数 太短（至少 1 字）"
        )
    }

    func testNonObjectArgsRejectedForObjectSchema() {
        XCTAssertEqual(
            JSONSchema.validate(.string("not object"), against: sampleSchema()),
            "参数应为 object"
        )
    }

    func testLintAcceptsValidToolSchema() {
        XCTAssertEqual(sampleSchema().lint(), [])
        XCTAssertEqual(JSONSchema.emptyObject.lint(), [])
    }

    func testLintReportsStructuralProblems() {
        XCTAssertFalse(JSONSchema(.string("object")).lint().isEmpty, "根不是对象要报")
        let missingType = JSONSchema(.object([
            "type": .string("object"),
            "properties": .object(["path": .object(["description": .string("没写 type")])]),
        ]))
        XCTAssertTrue(missingType.lint().contains { $0.contains("path") })
        let badRequired = JSONSchema(.object([
            "type": .string("object"),
            "properties": .object(["path": .object(["type": .string("string")])]),
            "required": .array([.string("ghost")]),
        ]))
        XCTAssertTrue(badRequired.lint().contains { $0.contains("ghost") })
    }
}
