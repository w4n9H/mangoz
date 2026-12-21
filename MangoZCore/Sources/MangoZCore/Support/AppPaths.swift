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

    /// 侧账 `ledger/ticks.jsonl`（P4 §8.3；只有 `WakeScheduler` / `TickLedger` 写，UI 只读）。
    public static func ticksFile(root: URL) -> URL {
        ledgerDirectory(root: root).appending(path: "ticks.jsonl")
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

    /// `blobs/`：图片等大对象，文件名 = sha256（P2a §4）。
    public static func blobsDirectory(root: URL) -> URL {
        root.appending(path: "blobs", directoryHint: .isDirectory)
    }

    /// `skills/`：本机技能目录（P6.3：`skills/<name>/SKILL.md`，UTF-8 单文件；只读，不做安装 UI）。
    public static func skillsDirectory(root: URL) -> URL {
        root.appending(path: "skills", directoryHint: .isDirectory)
    }

    /// `cache/speech/`：语音临时录音（识别成功即删 / 启动清理；永不进账本）。
    public static func speechCacheDirectory(root: URL) -> URL {
        cacheDirectory(root: root).appending(path: "speech", directoryHint: .isDirectory)
    }

    public static func lockFile(root: URL) -> URL {
        root.appending(path: ".lock")
    }

    /// 启动时建齐数据目录（幂等）。`backup/` 归 P5。
    public static func prepare(root: URL) throws {
        for dir in [
            ledgerDirectory(root: root),
            snapshotsDirectory(root: root),
            databaseDirectory(root: root),
            logsDirectory(root: root),
            cacheDirectory(root: root),
            blobsDirectory(root: root),
        ] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }
}
