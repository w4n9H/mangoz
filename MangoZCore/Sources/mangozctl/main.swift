import Foundation
import Darwin
import MangoZCore
import MangoZKit

/// `mangozctl`：命令行工具（P5 §7.4 / §7.5 / §9.4）。
///
/// 路径规则：`--home <dir>` > 环境 `MANGOZ_HOME` > `~/.mangoz`。
/// 子命令：`scrub`（硬删）；`export` / `import` / `rebuild` 见 P5.5。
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
    "用法: mangozctl <scrub|export|import> [--home <dir>] …"
}

/// `mangozctl scrub [--home <dir>] [--yes] <seq>...`
private func runScrub(home: String?, yes: Bool, seqs: [Int64]) async -> Int32 {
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

@main
struct MangozCtl {
    static func main() async {
        let arguments = Array(CommandLine.arguments.dropFirst())
        guard let command = arguments.first else {
            print(usageLine())
            exit(1)
        }
        var home: String?
        var yes = false
        var seqs: [Int64] = []
        var index = 1
        while index < arguments.count {
            let arg = arguments[index]
            switch arg {
            case "--home":
                index += 1
                guard index < arguments.count else {
                    print("--home 缺目录参数")
                    exit(1)
                }
                home = arguments[index]
            case "--yes":
                yes = true
            default:
                guard let seq = Int64(arg), seq > 0 else {
                    print("不是合法的 seq：\(arg)")
                    exit(1)
                }
                seqs.append(seq)
            }
            index += 1
        }
        switch command {
        case "scrub":
            let code = await runScrub(home: home, yes: yes, seqs: seqs)
            exit(code)
        default:
            print(usageLine())
            exit(1)
        }
    }
}
