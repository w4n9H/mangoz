import Foundation

/// 路径访问模式：读只允许授权根内；写根内自动、根外需确认（硬边界永远拒）。
public enum PathAccessMode: String, Codable, Sendable {
    case read
    case write
}

/// 硬边界拒绝原因（`PathVerdict.denied`）。
public enum PathGateDenial: Equatable, Sendable {
    /// 系统禁根（`/`、`/System`、`~/Library` 等，含其下大多数系统目录）
    case forbiddenRoot(String)
    /// 家目录本身
    case homeDirectory(String)
    /// `~/Library/**`
    case library(String)
    /// 敏感文件黑名单（`.ssh` / `.env*` / `id_rsa*` / `credentials*` / 密钥后缀 / `.netrc` / `.git/config`）
    case sensitiveFile(String)
    /// 不在任何授权根内（读）
    case outsideRoot(String)
    /// 词法上在根内，但解析符号链接后逃出根（防 link -> /etc）
    case symlinkEscape(String)
    case notFound(String)

    public var message: String {
        switch self {
        case .forbiddenRoot(let path):
            return "`\(path)` 在系统禁止写入的位置，不能访问"
        case .homeDirectory(let path):
            return "`\(path)` 是家目录本身，不能整个授权"
        case .library(let path):
            return "`\(path)` 在 ~/Library 里，不能访问"
        case .sensitiveFile(let path):
            return "`\(path)` 是敏感文件（凭据 / 密钥），不读也不写"
        case .outsideRoot(let path):
            return "`\(path)` 不在工作区里（只能读授权目录及其子目录）"
        case .symlinkEscape(let path):
            return "`\(path)` 通过符号链接指向了工作区外，拒绝访问"
        case .notFound(let path):
            return "找不到 `\(path)`"
        }
    }
}

/// 两级判定结果：根内 / 根外但可确认 / 硬拒（`P3 §5.3`）。
public enum PathVerdict: Equatable, Sendable {
    /// 真实路径在授权根内（后续操作就用这个真实路径，不接受二次解析漂移）
    case inRoot(URL)
    /// 真实路径在根外但没碰硬边界（只有写类会走到这里 → 出确认卡）
    case needsApproval(URL)
    /// 硬边界拒绝（清盘：不执行、无副作用）
    case denied(PathGateDenial)

    public var url: URL? {
        switch self {
        case .inRoot(let url), .needsApproval(let url): return url
        case .denied: return nil
        }
    }
}

public struct PathGateError: Error, Equatable, Sendable {
    public let denial: PathGateDenial
    public init(_ denial: PathGateDenial) { self.denial = denial }
    public var message: String { denial.message }
}

/// 只读路径判定（P9.1）：只读自动执行只允许授权根内；根外但非硬边界需确认；硬边界直接拒。
public enum ReadOnlyPathVerdict: Equatable, Sendable {
    /// 解析符号链接后的真实路径在任一授权根内（只读自动可跑）
    case inRoot(URL)
    /// 在根外但没碰硬边界（降级为 write 确认卡）
    case needsApproval(URL)
    /// 硬边界拒绝（清盘：不执行、无副作用）
    case denied(PathGateDenial)
}

/// 访问边界闸（P3 §5.3）：**授权根 / 真路径 / 敏感文件 / 硬边界**。
///
/// 两级：读 / 列 / 搜只在根内（根外 denied）；写类根内自动、出根但过硬边界 → `needsApproval`。
/// 硬边界（永远 denied，确认卡也不给）：禁根、家目录本身、`~/Library/**`、敏感文件、
/// 解析符号链接后的真实路径不在任何授权根内（根内 symlink 逃逸）。
public struct PathGate: Sendable {
    /// 一律禁止作为授权根的路径（也拒绝其下的系统目录）。
    public static let forbiddenRoots: Set<String> = [
        "/", "/System", "/Library", "/Applications", "/usr", "/bin", "/sbin", "/private", "/var",
    ]

    /// 禁根下必须硬拒的前缀（保留 `/private/var/folders` 与 `/private/tmp` 等系统临时目录可用）。
    private static let forbiddenPrefixes: [String] = [
        "/System", "/Library", "/Applications", "/usr", "/bin", "/sbin",
        "/private/etc", "/private/var/root", "/private/var/db",
        "/var/etc", "/var/root", "/var/db",
    ]

    /// 解析符号链接后的授权根（去重排序由调用方决定；构造时过滤掉禁根 / 家目录 / Library）
    public var roots: [URL]
    /// 词法根（未解析符号链接，用于判断「看起来在根内却解析到根外」= symlink 逃逸）
    private let lexicalRoots: [URL]
    /// 解析符号链接后的家目录
    public var home: URL
    public var maxFileBytes: Int

    public init(
        roots: [URL],
        home: URL = URL(fileURLWithPath: NSHomeDirectory()),
        maxFileBytes: Int = 1_048_576
    ) {
        let lexicalHome = home.standardizedFileURL
        let resolvedHome = lexicalHome.resolvingSymlinksInPath()
        self.home = resolvedHome
        var pairs: [(lexical: URL, resolved: URL)] = []
        for root in roots {
            let lexical = root.standardizedFileURL
            let resolved = lexical.resolvingSymlinksInPath()
            guard PathGate.isAllowedRoot(resolved, home: resolvedHome) else { continue }
            if pairs.contains(where: { $0.resolved.path == resolved.path }) { continue }
            pairs.append((lexical, resolved))
        }
        self.roots = pairs.map(\.resolved)
        self.lexicalRoots = pairs.map(\.lexical)
        self.maxFileBytes = maxFileBytes
    }

    // MARK: - 路径

    /// `~` 展开到注入的家目录；相对路径相对第一个授权根（0 根时相对家目录）；不做存在性判断。
    public func expand(_ raw: String) -> URL {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "~" {
            return home
        }
        if trimmed.hasPrefix("~/") {
            return home.appendingPathComponent(String(trimmed.dropFirst(2))).standardizedFileURL
        }
        if trimmed.hasPrefix("/") {
            return URL(fileURLWithPath: trimmed).standardizedFileURL
        }
        let base = lexicalRoots.first ?? home
        return base.appendingPathComponent(trimmed).standardizedFileURL
    }

    /// 两级判定；返回的 URL 是解析符号链接后的真实路径。
    public func check(_ raw: String, mode: PathAccessMode) -> PathVerdict {
        let lexical = expand(raw)
        let real = PathGate.realPath(for: lexical)

        // 硬边界 1：禁根 / 家目录本身 / ~/Library
        if PathGate.isForbiddenPath(real.path) || PathGate.isForbiddenPath(lexical.path) {
            return .denied(.forbiddenRoot(real.path))
        }
        if real.path == home.path {
            return .denied(.homeDirectory(real.path))
        }
        let library = home.appendingPathComponent("Library")
        if real.path == library.path || PathGate.isInside(real, root: library) {
            return .denied(.library(real.path))
        }
        // 硬边界 2：敏感文件（看真实路径与词法路径名字）
        if PathGate.isSensitive(real) || PathGate.isSensitive(lexical) {
            return .denied(.sensitiveFile(real.path))
        }

        let realInside = roots.contains { PathGate.isInside(real, root: $0) }
        let lexicalInside = lexicalRoots.contains { PathGate.isInside(lexical, root: $0) }

        switch mode {
        case .read:
            let fm = FileManager.default
            guard fm.fileExists(atPath: lexical.path) else {
                return .denied(.notFound(real.path))
            }
            if realInside { return .inRoot(real) }
            return .denied(lexicalInside ? .symlinkEscape(real.path) : .outsideRoot(real.path))
        case .write:
            if realInside { return .inRoot(real) }
            if lexicalInside { return .denied(.symlinkEscape(real.path)) }
            return .needsApproval(real)
        }
    }

    /// 只读路径判定（P9.1）：相对路径按 `cwd` 拼（缺省按 `expand`）；不要求路径存在。
    /// 硬边界（禁根 / 家目录本身 / `~/Library` / 敏感文件 / 符号链接逃出根）→ `denied`；
    /// 根外但非硬边界 → `needsApproval`（上层降级为确认卡）；根内 → `inRoot`。
    public func checkReadOnly(_ raw: String, cwd: URL? = nil) -> ReadOnlyPathVerdict {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lexical: URL
        if trimmed.hasPrefix("/") {
            lexical = URL(fileURLWithPath: trimmed).standardizedFileURL
        } else if trimmed == "~" || trimmed.hasPrefix("~/") {
            lexical = expand(trimmed)
        } else if let cwd {
            lexical = cwd.standardizedFileURL.appendingPathComponent(trimmed).standardizedFileURL
        } else {
            lexical = expand(trimmed)
        }
        let real = PathGate.realPath(for: lexical)

        if PathGate.isForbiddenPath(real.path) || PathGate.isForbiddenPath(lexical.path) {
            return .denied(.forbiddenRoot(real.path))
        }
        if real.path == home.path || lexical.path == home.path {
            return .denied(.homeDirectory(real.path))
        }
        let library = home.appendingPathComponent("Library")
        if PathGate.isInside(real, root: library) || PathGate.isInside(lexical, root: library) {
            return .denied(.library(real.path))
        }
        if PathGate.isSensitive(real) || PathGate.isSensitive(lexical) {
            return .denied(.sensitiveFile(real.path))
        }

        let realInside = roots.contains { PathGate.isInside(real, root: $0) }
        let lexicalInside = lexicalRoots.contains { PathGate.isInside(lexical, root: $0) }
        if realInside { return .inRoot(real) }
        if lexicalInside { return .denied(.symlinkEscape(real.path)) }
        return .needsApproval(real)
    }

    /// 便捷：只接受根内（其它都抛错）。
    public func resolve(_ raw: String, mode: PathAccessMode) throws -> URL {
        switch check(raw, mode: mode) {
        case .inRoot(let url): return url
        case .needsApproval(let url): throw PathGateError(.outsideRoot(url.path))
        case .denied(let denial): throw PathGateError(denial)
        }
    }

    // MARK: - 判定工具

    public static func isAllowedRoot(_ url: URL, home: URL) -> Bool {
        let path = url.standardizedFileURL.path
        if isForbiddenPath(path) { return false }
        if path == home.standardizedFileURL.path { return false }
        let library = home.standardizedFileURL.appendingPathComponent("Library").path
        if path == library || path.hasPrefix(library + "/") { return false }
        return true
    }

    /// 禁根本身或禁根下的系统目录（`/System/X`、`/usr/local` 等；`/var/folders`、`/private/tmp` 放行）。
    public static func isForbiddenPath(_ path: String) -> Bool {
        if forbiddenRoots.contains(path) { return true }
        for prefix in forbiddenPrefixes where path.hasPrefix(prefix + "/") {
            return true
        }
        return false
    }

    public static func isInside(_ url: URL, root: URL) -> Bool {
        let child = url.standardizedFileURL.path
        let base = root.standardizedFileURL.path
        return child == base || child.hasPrefix(base + "/")
    }

    /// 敏感文件黑名单（`P3 §5.3`）。
    public static func isSensitive(_ url: URL) -> Bool {
        let name = url.lastPathComponent.lowercased()
        let path = url.path
        if name == ".netrc" { return true }
        if name.hasPrefix(".env") { return true }
        if name.hasPrefix("id_rsa") { return true }
        if name.hasPrefix("credentials") { return true }
        if ["pem", "key", "p12", "kdbx"].contains(url.pathExtension.lowercased()) { return true }
        if url.pathComponents.contains(".ssh") { return true }
        if path.hasSuffix("/.git/config") || path == ".git/config" { return true }
        return false
    }

    /// 解析路径上的符号链接（含尚未创建文件时的已存在父目录片段）：防 `link/newfile` 逃逸。
    static func realPath(for lexical: URL) -> URL {
        let fm = FileManager.default
        var cursor = lexical
        var tail: [String] = []
        while !fm.fileExists(atPath: cursor.path) {
            let parent = cursor.deletingLastPathComponent()
            if parent.path == cursor.path || parent.path.isEmpty { break }
            tail.insert(cursor.lastPathComponent, at: 0)
            cursor = parent
        }
        var resolved = cursor.resolvingSymlinksInPath()
        for component in tail {
            resolved = resolved.appendingPathComponent(component)
        }
        return resolved.standardizedFileURL
    }
}
