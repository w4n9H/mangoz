import Foundation

/// 生图档位（`P3 §8`）：设置窗两选一，存 `system(config, key:"image")` → `meta.image`。
public enum ImageQuality: String, Codable, Equatable, Hashable, Sendable, CaseIterable {
    /// 最快：`image-01`，¥0.025 / 张，服务端上限 120 s
    case fast
    /// 最好：`MiniMax-H3-Image`，¥0.143 / 张，服务端上限 600 s
    case best

    public var modelName: String {
        switch self {
        case .fast: return "image-01"
        case .best: return "MiniMax-H3-Image"
        }
    }

    public var label: String {
        switch self {
        case .fast: return "最快 · image-01"
        case .best: return "最好 · H3"
        }
    }

    public var priceCNY: Double {
        switch self {
        case .fast: return 0.025
        case .best: return 0.143
        }
    }

    public var priceText: String {
        switch self {
        case .fast: return "¥0.025/张"
        case .best: return "¥0.143/张"
        }
    }

    /// 服务端最长等待（秒）
    public var serverTimeout: TimeInterval {
        switch self {
        case .fast: return 120
        case .best: return 600
        }
    }

    public var pickerTitle: String {
        switch self {
        case .fast: return "最快 image-01 · ¥0.025/张"
        case .best: return "最好 H3 · ¥0.143/张"
        }
    }
}

/// `meta.image` 读模型（非法 / 缺省回落 `fast`）。
public struct ImageQualityConfig: Equatable, Sendable {
    public var quality: ImageQuality

    public init(quality: ImageQuality = .fast) {
        self.quality = quality
    }

    public init?(json: JSONValue) {
        guard let raw = json["quality"]?.stringValue, let quality = ImageQuality(rawValue: raw) else {
            return nil
        }
        self.quality = quality
    }

    public var json: JSONValue {
        .object(["quality": .string(quality.rawValue)])
    }

    public var canonicalText: String {
        (try? LedgerCodec.encodePayloadText(json)) ?? #"{"quality":"fast"}"#
    }

    public static func load(projector: Projector) -> ImageQualityConfig {
        guard let text = try? projector.metaValue("image"),
              let data = text.data(using: .utf8),
              let json = try? JSONDecoder().decode(JSONValue.self, from: data),
              let config = ImageQualityConfig(json: json)
        else { return ImageQualityConfig() }
        return config
    }
}

/// 工作区 = 授权根（`P3 §5.3`）：`system(config, key:"workspace", value:{"roots":[…]})` → `meta.workspace`。
///
/// 缺省 = `~/Desktop`、`~/Documents`、`~/Downloads` 中存在者（排序稳定）。
/// 允许 0 个根（读全 denied、写全要确认，不崩）；非法配置（非数组 / 非绝对路径）忽略并回落默认。
public struct WorkspaceConfig: Equatable, Sendable {
    public var roots: [URL]

    public init(roots: [URL]) {
        self.roots = roots.map { $0.standardizedFileURL }
    }

    public init?(json: JSONValue) {
        guard let value = json["roots"], case .array(let items) = value else { return nil }
        var urls: [URL] = []
        for item in items {
            guard let path = item.stringValue, !path.isEmpty, path.hasPrefix("/") else { return nil }
            urls.append(URL(fileURLWithPath: path).standardizedFileURL)
        }
        self.roots = urls
    }

    public var json: JSONValue {
        .object(["roots": .array(roots.map { .string($0.path) })])
    }

    public var canonicalText: String {
        (try? LedgerCodec.encodePayloadText(json)) ?? #"{"roots":[]}"#
    }

    public static func defaults(
        home: URL = URL(fileURLWithPath: NSHomeDirectory()),
        fileManager: FileManager = .default
    ) -> WorkspaceConfig {
        let candidates = ["Desktop", "Documents", "Downloads"].map {
            home.appendingPathComponent($0).standardizedFileURL
        }
        let existing = candidates.filter { fileManager.fileExists(atPath: $0.path) }.sorted { $0.path < $1.path }
        return WorkspaceConfig(roots: existing)
    }

    public static func load(
        projector: Projector,
        home: URL = URL(fileURLWithPath: NSHomeDirectory())
    ) -> WorkspaceConfig {
        if let text = try? projector.metaValue("workspace"),
           let data = text.data(using: .utf8),
           let json = try? JSONDecoder().decode(JSONValue.self, from: data),
           let config = WorkspaceConfig(json: json) {
            return config
        }
        return defaults(home: home)
    }
}
