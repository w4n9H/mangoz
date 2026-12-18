import Foundation

/// 落盘数据目录：全部在 `~/.mangoz` 下（P0 D1 · 技术方案① §02）。
/// 路径全走这里，代码里不出现散落的字符串（将来要换容器只改一处）。
public enum AppPaths {
    /// `~/.mangoz`（纯拼接家目录，不解析符号链接）。
    public static var defaultRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appending(path: ".mangoz", directoryHint: .isDirectory)
    }

    public static func ledgerDirectory(root: URL) -> URL {
        root.appending(path: "ledger", directoryHint: .isDirectory)
    }

    public static func snapshotsDirectory(root: URL) -> URL {
        root.appending(path: "snapshots", directoryHint: .isDirectory)
    }

    public static func databaseDirectory(root: URL) -> URL {
        root.appending(path: "db", directoryHint: .isDirectory)
    }

    public static func databaseURL(root: URL) -> URL {
        databaseDirectory(root: root).appending(path: "mangoz.sqlite")
    }

    public static func logsDirectory(root: URL) -> URL {
        root.appending(path: "logs", directoryHint: .isDirectory)
    }

    public static func cacheDirectory(root: URL) -> URL {
        root.appending(path: "cache", directoryHint: .isDirectory)
    }

    public static func lockFile(root: URL) -> URL {
        root.appending(path: ".lock")
    }

    /// 启动时建齐 P1 用到的空目录（幂等）。`blobs/` 归 P2a、`backup/` 归 P5。
    public static func prepare(root: URL) throws {
        for dir in [
            ledgerDirectory(root: root),
            snapshotsDirectory(root: root),
            databaseDirectory(root: root),
            logsDirectory(root: root),
            cacheDirectory(root: root),
        ] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }
}
