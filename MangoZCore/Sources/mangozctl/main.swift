import Foundation
import Darwin
import MangoZCore
import MangoZKit

/// `mangozctl`：命令行工具（P5 §7.4 / §7.5 / §9.4）。
///
/// 路径规则：`--home <dir>` > 环境 `MANGOZ_HOME` > `~/.mangoz`。
/// 子命令：`scrub`（硬删）、`export` / `import`（`.mangozpack`）、`rebuild`（手动重建投影）。
private func resolveRoot(_ explicit: String?) -> URL {
    if let explicit, !explicit.isEmpty {
        return URL(fileURLWithPath: explicit).standardizedFileURL
    }
    if let env = ProcessInfo.processInfo.environment["MANGOZ_HOME"], !env.isEmpty {
        return URL(fileURLWithPath: env).standardizedFileURL
    }
    return AppPaths.defaultRoot
}

private func describe(_ error: Error) -> String {
    String(describing: error)
}

private func usageLine() -> String {
    "用法: mangozctl <scrub|export|import|rebuild> [--home <dir>] …"
}

private struct ParsedArgs {
    var home: String?
    var values: [String: String] = [:]
    var flags: Set<String> = []
    var positionals: [String] = []
}

/// 解析子命令参数：`--key value` 仅限 `--home` / `--out` / `--in`，其余 `--flag` 进 flags。
private func parseArgs(_ args: ArraySlice<String>) -> ParsedArgs? {
    var parsed = ParsedArgs()
    var index = args.startIndex
    while index < args.endIndex {
        let arg = args[index]
        switch arg {
        case "--home", "--out", "--in":
            let next = args.index(after: index)
            guard next < args.endIndex else {
                print("\(arg) 缺参数")
                return nil
            }
            let value = args[next]
            if arg == "--home" {
                parsed.home = value
            } else {
                parsed.values[arg] = value
            }
            index = next
        case "--yes":
            parsed.flags.insert("yes")
        case "--force":
            parsed.flags.insert("force")
        case "--without-people":
            parsed.flags.insert("without-people")
        case "--without-prospects":
            parsed.flags.insert("without-prospects")
        case "--with-blobs":
            parsed.flags.insert("with-blobs")
        default:
            if arg.hasPrefix("--") {
                print("未知参数：\(arg)")
                return nil
            }
            parsed.positionals.append(arg)
        }
        index = args.index(after: index)
    }
    return parsed
}

/// `mangozctl scrub [--home <dir>] [--yes] <seq>...`
private func runScrub(home: String?, yes: Bool, rawSeqs: [String]) async -> Int32 {
    var seqs: [Int64] = []
    for raw in rawSeqs {
        guard let seq = Int64(raw), seq > 0 else {
            print("不是合法的 seq：\(raw)")
            return 1
        }
        seqs.append(seq)
    }
    guard !seqs.isEmpty else {
        print("用法: mangozctl scrub [--home <dir>] [--yes] <seq>...")
        return 1
    }
    let root = resolveRoot(home)
    do {
        try AppPaths.prepare(root: root)
        let lock: InstanceLock
        do {
            lock = try InstanceLock(url: AppPaths.lockFile(root: root))
        } catch InstanceLockError.alreadyLocked {
            print("先退出 MangoZ 再 scrub（\(root.path) 正被占用）")
            return 2
        }
        defer { lock.release() }

        let plan = try Scrubber.plan(root: root, seqs: seqs)
        if plan.targets.isEmpty {
            if plan.already.isEmpty {
                print("没有要抹的行")
            } else {
                print("already: \(plan.already.map(String.init).joined(separator: ", ")) · 无事可做")
            }
            return 0
        }
        for line in plan.previewLines {
            print(line)
        }
        if !plan.already.isEmpty {
            print("已是壳（跳过）: \(plan.already.map(String.init).joined(separator: ", "))")
        }
        if !plan.derivedDeleteIDs.isEmpty {
            print("派生 forget(delete): \(plan.derivedDeleteIDs.joined(separator: ", "))")
        }
        if !yes {
            print("将抹除 \(plan.targets.count) 行（seq \(plan.targets.map(String.init).joined(separator: ", "))）· 输入 y 确认：", terminator: "")
            guard let answer = readLine(),
                  answer.trimmingCharacters(in: .whitespaces).lowercased() == "y" else {
                print("已取消")
                return 1
            }
        }
        let report = try await Scrubber.execute(root: root, plan: plan, clock: SystemClock())
        for line in report.logs {
            print("log: \(line)")
        }
        print(report.summaryLine)
        return 0
    } catch {
        print("scrub 失败：\(describe(error))")
        return 1
    }
}

/// `mangozctl export [--home <dir>] --out <file.mangozpack> [--without-people] [--without-prospects] [--with-blobs]`
private func runExport(
    home: String?, out: String?, withoutPeople: Bool, withoutProspects: Bool, withBlobs: Bool
) -> Int32 {
    guard let out, !out.isEmpty else {
        print("用法: mangozctl export [--home <dir>] --out <file.mangozpack> [--without-people] [--without-prospects] [--with-blobs]")
        return 1
    }
    let root = resolveRoot(home)
    do {
        let options = ArchiveOptions(people: !withoutPeople, prospects: !withoutProspects, blobs: withBlobs)
        let report = try ArchiveBundle.export(root: root, options: options, clock: SystemClock())
        let outURL = URL(fileURLWithPath: out).standardizedFileURL
        try FileManager.default.createDirectory(
            at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try report.data.write(to: outURL, options: .atomic)
        print("volumes: \(report.volumeCount) · events: \(report.eventCount) · stripped: \(report.stripped) · blobs: \(report.blobCount) · missing blobs: \(report.missingBlobs.count) · out: \(outURL.path)")
        for sha in report.missingBlobs {
            print("missing blob: \(sha)")
        }
        return 0
    } catch {
        print("export 失败：\(describe(error))")
        return 1
    }
}

/// `mangozctl import [--home <dir>] --in <file.mangozpack> [--force]`
private func runImport(home: String?, input: String?, force: Bool) async -> Int32 {
    guard let input, !input.isEmpty else {
        print("用法: mangozctl import [--home <dir>] --in <file.mangozpack> [--force]")
        return 1
    }
    let root = resolveRoot(home)
    let data: Data
    do {
        data = try Data(contentsOf: URL(fileURLWithPath: input))
    } catch {
        print("import 失败：读不到 \(input)（\(error.localizedDescription)）")
        return 1
    }
    do {
        let report = try await ArchiveBundle.importArchive(
            from: data, root: root, force: force, clock: SystemClock()
        )
        print(report.summaryLine)
        return 0
    } catch InstanceLockError.alreadyLocked {
        print("先退出 MangoZ 再 import（\(root.path) 正被占用）")
        return 2
    } catch ArchiveError.targetNotEmpty {
        print("目标不是空目录（--force 才会覆盖）")
        return 2
    } catch {
        print("import 失败：\(describe(error))")
        return 1
    }
}

/// `mangozctl rebuild [--home <dir>]`：手动全量重建投影（追加一条 `system(op:"rebuild", detail:"manual")`）。
private func runRebuild(home: String?) async -> Int32 {
    let root = resolveRoot(home)
    do {
        try AppPaths.prepare(root: root)
        let lock: InstanceLock
        do {
            lock = try InstanceLock(url: AppPaths.lockFile(root: root))
        } catch InstanceLockError.alreadyLocked {
            print("先退出 MangoZ 再 rebuild（\(root.path) 正被占用）")
            return 2
        }
        defer { lock.release() }
        let log = EventLog(directory: AppPaths.ledgerDirectory(root: root))
        let clock = SystemClock()
        let event = try await ProjectionSync.rebuildManual(
            databaseURL: AppPaths.databaseURL(root: root),
            reader: LedgerReader(log: log),
            writer: LedgerWriter(log: log, clock: clock),
            clock: clock
        )
        print("rebuilt: ok · seq \(event.seq)")
        return 0
    } catch {
        print("rebuild 失败：\(describe(error))")
        return 1
    }
}

@main
struct MangozCtl {
    static func main() async {
        let arguments = Array(CommandLine.arguments.dropFirst())
        guard let command = arguments.first else {
            print(usageLine())
            exit(1)
        }
        guard let parsed = parseArgs(arguments.dropFirst()) else {
            exit(1)
        }
        let code: Int32
        switch command {
        case "scrub":
            code = await runScrub(
                home: parsed.home, yes: parsed.flags.contains("yes"), rawSeqs: parsed.positionals
            )
        case "export":
            code = runExport(
                home: parsed.home,
                out: parsed.values["--out"],
                withoutPeople: parsed.flags.contains("without-people"),
                withoutProspects: parsed.flags.contains("without-prospects"),
                withBlobs: parsed.flags.contains("with-blobs")
            )
        case "import":
            code = await runImport(
                home: parsed.home, input: parsed.values["--in"], force: parsed.flags.contains("force")
            )
        case "rebuild":
            code = await runRebuild(home: parsed.home)
        default:
            print(usageLine())
            code = 1
        }
        exit(code)
    }
}
