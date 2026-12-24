import Foundation

/// 地图连接器适配器（Apple Maps URL scheme + `/usr/bin/open`，无需系统权限 / 凭证）：
/// 写 `maps.search`（在地图 App 搜地点）、`maps.directions`（规划路线，起点可空 = 当前位置），
/// 每次审批后只打开地图 App，不读用户位置、不读地图历史。
public final class MapsAdapter: ConnectorAdapter, @unchecked Sendable {
    public let connectorID = "maps"
    private let runner: any CommandRunning
    private let mapsAvailable: @Sendable () -> Bool

    public init(
        runner: any CommandRunning = ProcessCommandRunner(),
        mapsAvailable: @escaping @Sendable () -> Bool = { MapsAdapter.defaultMapsAvailable() }
    ) {
        self.runner = runner
        self.mapsAvailable = mapsAvailable
    }

    public func connectProbe() async throws {
        guard mapsAvailable() else {
            throw ConnectorAdapterError.failed("找不到地图 App")
        }
    }

    public func perform(
        tool: String, args: JSONValue, idempotencyKey: String?
    ) async throws -> ConnectorAdapterOutput {
        switch tool {
        case "maps.search":
            return try await search(args)
        case "maps.directions":
            return try await directions(args)
        default:
            throw ConnectorAdapterError.unsupported("地图没有这个动作：\(tool)")
        }
    }

    // MARK: - 动作

    private func search(_ args: JSONValue) async throws -> ConnectorAdapterOutput {
        guard let query = Self.trimmed(args, "query") else {
            throw ConnectorAdapterError.argsInvalid("地图搜索需要 query（搜什么）")
        }
        guard query.count <= 200 else {
            throw ConnectorAdapterError.argsInvalid("地图搜索词太长了（最多 200 字）")
        }
        guard let url = Self.searchURL(query: query) else {
            throw ConnectorAdapterError.argsInvalid("地图搜索词不对")
        }
        try await open(url)
        return ConnectorAdapterOutput(
            content: ConnectorJSON.text(.object([
                "action": .string("search"),
                "query": .string(query),
                "verified": .string("opened"),
            ])),
            summary: "在地图里搜：\(query)",
            verified: "opened",
            needsReadback: false
        )
    }

    private func directions(_ args: JSONValue) async throws -> ConnectorAdapterOutput {
        guard let to = Self.trimmed(args, "to") else {
            throw ConnectorAdapterError.argsInvalid("规划路线需要 to（终点）")
        }
        let from = Self.trimmed(args, "from") ?? ""
        let mode = Self.trimmed(args, "mode") ?? "driving"
        guard let flag = Self.directionFlag(mode) else {
            throw ConnectorAdapterError.argsInvalid("路线方式只支持 driving / walking / transit")
        }
        guard to.count <= 200, from.count <= 200 else {
            throw ConnectorAdapterError.argsInvalid("地点名太长了（最多 200 字）")
        }
        let canonicalMode = Self.canonicalMode(mode)
        guard let url = Self.directionsURL(to: to, from: from.isEmpty ? nil : from, flag: flag) else {
            throw ConnectorAdapterError.argsInvalid("路线参数不对")
        }
        try await open(url)
        let origin = from.isEmpty ? "当前位置" : from
        return ConnectorAdapterOutput(
            content: ConnectorJSON.text(.object([
                "action": .string("directions"),
                "from": .string(from),
                "to": .string(to),
                "mode": .string(canonicalMode),
                "verified": .string("opened"),
            ])),
            summary: "在地图规划路线：\(origin) → \(to)",
            verified: "opened",
            needsReadback: false
        )
    }

    private func open(_ url: URL) async throws {
        let result: (exitCode: Int32, stdout: Data, stderr: String)
        do {
            result = try await runner.run("/usr/bin/open", arguments: [url.absoluteString], stdin: nil)
        } catch {
            throw ConnectorAdapterError.failed("打不开地图：\(error.localizedDescription)")
        }
        guard result.exitCode == 0 else {
            let firstLine = result.stderr.split(separator: "\n").first
                .map(String.init)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let detail = firstLine.isEmpty ? "exit \(result.exitCode)" : String(firstLine.prefix(160))
            throw ConnectorAdapterError.failed("打不开地图：\(detail)")
        }
    }

    // MARK: - URL / 参数

    static func searchURL(query: String) -> URL? {
        var components = URLComponents(string: "maps://")
        components?.queryItems = [URLQueryItem(name: "q", value: query)]
        return components?.url
    }

    static func directionsURL(to: String, from: String?, flag: String) -> URL? {
        var items = [URLQueryItem(name: "daddr", value: to)]
        if let from, !from.isEmpty {
            items.append(URLQueryItem(name: "saddr", value: from))
        }
        items.append(URLQueryItem(name: "dirflg", value: flag))
        var components = URLComponents(string: "maps://")
        components?.queryItems = items
        return components?.url
    }

    static func directionFlag(_ mode: String) -> String? {
        switch mode.lowercased() {
        case "driving", "drive", "car", "驾车", "开车": return "d"
        case "walking", "walk", "步行": return "w"
        case "transit", "公交", "公共交通": return "r"
        default: return nil
        }
    }

    static func canonicalMode(_ mode: String) -> String {
        switch directionFlag(mode) {
        case "w": return "walking"
        case "r": return "transit"
        default: return "driving"
        }
    }

    public static func defaultMapsAvailable() -> Bool {
        FileManager.default.fileExists(atPath: "/System/Applications/Maps.app")
            || FileManager.default.fileExists(atPath: "/Applications/Maps.app")
    }

    private static func trimmed(_ value: JSONValue, _ key: String) -> String? {
        guard let raw = value.optionalString(key) else { return nil }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }
}
