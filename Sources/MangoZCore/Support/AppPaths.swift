import Foundation

/// 落盘数据目录：全部在 `~/.mangoz` 下（P0 D1 · 技术方案① §02）。P1.2 起扩成各子路径的枚举。
public enum AppPaths {
    /// `~/.mangoz`（纯拼接家目录，不解析符号链接）。
    public static var defaultRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appending(path: ".mangoz", directoryHint: .isDirectory)
    }
}
