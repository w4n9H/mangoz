import Foundation
import Darwin
import MangoZCore
import MangoZKit

/// `mangozctl`：命令行工具（P5 §7.4 / §7.5 / §9.4）。
///
/// 路径规则：`--home <dir>` > 环境 `MANGOZ_HOME` > `~/.mangoz`。
/// 子命令：`scrub`（硬删）、`export` / `import`（`.mangozpack`）、`rebuild`（手动重建投影）、
/// `eval`（P7.6 离线契约集；`--live` 换真模型；P10.4 `--behavior` 跑 live 行为评测）、`work`（P8 工作台任务）。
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
    "用法: mangozctl <scrub|export|import|rebuild|eval|work> [--home <dir>] …"
}

private struct ParsedArgs {
    var home: String?
    var values: [String: String] = [:]
    var flags: Set<String> = []
    var positionals: [String] = []
}

/// 解析子命令参数：`--key value` 仅限 `--home` / `--out` / `--in` / `--cases` / `--group` / `--id` /
/// `--title` / `--prompt` / `--model` / `--instruction`，其余 `--flag` 进 flags。
private func parseArgs(_ args: ArraySlice<String>) -> ParsedArgs? {
    var parsed = ParsedArgs()
    var index = args.startIndex
    while index < args.endIndex {
        let arg = args[index]
        switch arg {
        case "--home", "--out", "--in", "--cases", "--group", "--id",
             "--title", "--prompt", "--model", "--instruction":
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
        case "--live":
            parsed.flags.insert("live")
        case "--fake":
            parsed.flags.insert("fake")
        case "--json":
            parsed.flags.insert("json")
        case "--behavior":
            parsed.flags.insert("behavior")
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

/// 从当前目录逐级向上找仓库里的 evals 文件（`evals/contract-v1.jsonl` 等）。
private func findDefaultEvalFile(_ relative: String) -> URL? {
    var dir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
    for _ in 0..<8 {
        let candidate = dir.appending(path: relative)
        if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
        let parent = dir.deletingLastPathComponent()
        if parent.path == dir.path { break }
        dir = parent
    }
    return nil
}

/// 从 case 文件 / cwd 逐级向上找 `mangoz/persona`。
private func findPersonaDirectory(near casesURL: URL) -> URL? {
    var starts: [URL] = [casesURL.deletingLastPathComponent()]
    starts.append(URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true))
    for start in starts {
        var dir = start
        for _ in 0..<8 {
            let candidate = dir.appending(path: "mangoz/persona", directoryHint: .isDirectory)
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDir), isDir.boolValue {
                return candidate
            }
            let parent = dir.deletingLastPathComponent()
            if parent.path == dir.path { break }
            dir = parent
        }
    }
    return nil
}

/// `mangozctl eval [--cases <file>] [--group <g>] [--id E01] [--live] [--behavior] [--json]`
/// 默认离线跑契约集 `evals/contract-v1.jsonl`（无 key、不联网）；`--live` 换真模型；
/// `--behavior` 跑 live 行为评测 `evals/live-behavior-v1.jsonl`（隐含 live，不进 CI）；退出码 0 只在全部通过。
private func runEval(
    home: String?, cases: String?, group: String?, id: String?,
    live: Bool, behavior: Bool, json: Bool
) async -> Int32 {
    _ = home
    let liveMode = live || behavior
    let defaultFile = behavior ? "evals/live-behavior-v1.jsonl" : "evals/contract-v1.jsonl"
    let casesURL: URL
    if let cases, !cases.isEmpty {
        casesURL = URL(fileURLWithPath: cases).standardizedFileURL
    } else if let found = findDefaultEvalFile(defaultFile) {
        casesURL = found
    } else {
        print("找不到默认评测集 \(defaultFile)（用 --cases <file> 指定）")
        return 1
    }
    let all: [EvalCase]
    do {
        all = try EvalRunner.loadCases(from: casesURL)
    } catch {
        print("读评测集失败：\(describe(error))")
        return 1
    }
    var selected = all
    if let group, !group.isEmpty {
        selected = selected.filter { $0.group == group }
    }
    if let id, !id.isEmpty {
        selected = selected.filter { $0.id == id }
    }
    guard !selected.isEmpty else {
        print("没有匹配的 case（共 \(all.count) 条）")
        return 1
    }
    let personaDirectory = findPersonaDirectory(near: casesURL)
    if !json {
        let label = behavior ? "行为评测（live · 人工触发，不进 CI）" : "契约集"
        print("\(label)：\(selected.count) 条 · \(casesURL.path) · 模式：\(liveMode ? "live" : "offline")")
        if behavior {
            print("花费提示：live 行为评测每条会调真模型（约 ¥0.1/条，整组约 ¥0.4–0.8，按对话模型单价粗估，以账单为准）")
        }
    }
    let runner = EvalRunner(personaDirectory: personaDirectory)
    let report = await runner.run(cases: selected, mode: liveMode ? .live : .offline)
    print(json ? report.jsonText : report.render())
    return report.exitCode
}

// MARK: - work（P8 工作台 CLI）

private func jsonText(_ value: JSONValue) -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    guard let data = try? encoder.encode(value),
          let text = String(data: data, encoding: .utf8) else { return "{}" }
    return text
}

/// 新任务 id：`wt_` + 4 位十六进制（与 `meta.work.tasks` 里已有任务 / worktree 不撞）。
private func makeWorkTaskID(state: WorkState, manager: WorktreeManager) -> String {
    for _ in 0..<64 {
        let id = "wt_" + String(format: "%04x", UInt16.random(in: UInt16.min...UInt16.max))
        if state.tasks[id] == nil,
           !FileManager.default.fileExists(atPath: manager.worktreePath(taskID: id).path) {
            return id
        }
    }
    return "wt_" + String(format: "%04x", UInt16.random(in: UInt16.min...UInt16.max))
}

private func makeWorkBackend(fake: Bool) -> any WorkerBackend {
    if fake { return FakeWorkerBackend() }
    return NativeWorkerBackend(
        client: MiniMaxClient(apiKeyProvider: { MiniMaxKeychain.readAPIKey() }),
        webKeyProvider: { DeepSeekKeychain.readAPIKey() }
    )
}

/// 执行中的 workspace（只用于写子命令：已抢到实例锁且投影已追平）。
private struct WorkWorkspace {
    let root: URL
    let clock: SystemClock
    let writer: LedgerWriter
    let projector: Projector
    let store: WorkStore
    let state: WorkState

    func append(_ event: WorkTaskEvent) async throws -> WorkTask? {
        let ledgerEvent = try await store.appendTask(event)
        try projector.apply(ledgerEvent)
        return try projector.workTask(id: event.taskID)
    }
}

private func openWorkProjector(root: URL) async throws -> Projector {
    let databaseURL = AppPaths.databaseURL(root: root)
    if !FileManager.default.fileExists(atPath: databaseURL.path) {
        let log = EventLog(directory: AppPaths.ledgerDirectory(root: root))
        _ = try await ProjectionSync.catchUp(
            databaseURL: databaseURL,
            reader: LedgerReader(log: log),
            writer: nil,
            clock: SystemClock()
        )
    }
    return try Projector(databaseURL: databaseURL)
}

private func openWorkWorkspace(root: URL) async throws -> WorkWorkspace {
    let clock = SystemClock()
    let log = EventLog(directory: AppPaths.ledgerDirectory(root: root))
    let writer = LedgerWriter(log: log, clock: clock)
    _ = try await ProjectionSync.catchUp(
        databaseURL: AppPaths.databaseURL(root: root),
        reader: LedgerReader(log: log),
        writer: nil,
        clock: clock
    )
    let projector = try Projector(databaseURL: AppPaths.databaseURL(root: root))
    let state = try projector.workState()
    return WorkWorkspace(
        root: root, clock: clock, writer: writer, projector: projector,
        store: WorkStore(writer: writer), state: state
    )
}

private func workTaskLine(_ task: WorkTask) -> String {
    var parts = [task.taskID, task.status.displayName]
    if !task.model.isEmpty { parts.append(task.model) }
    if !task.title.isEmpty { parts.append(task.title) }
    return parts.joined(separator: " · ")
}

private func runWorkBackend(
    backend: any WorkerBackend, spec: WorkerRunSpec, json: Bool
) async -> WorkerOutcome {
    await backend.run(spec) { event in
        guard !json else { return }
        switch event {
        case .step(let number):
            print("step \(number)")
        case .tool(let name):
            print("  · 工具 \(name)")
        case .finished:
            break
        }
    }
}

private func workFinalEvent(
    taskID: String, outcome: WorkerOutcome, durationSeconds: Int, filesChanged: Int
) -> WorkTaskEvent {
    switch outcome {
    case .finished(let note):
        let trimmed = note?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return WorkTaskEvent(
            taskID: taskID, action: "finished", status: .needsReview,
            durationSeconds: durationSeconds, filesChanged: filesChanged,
            lastResult: trimmed.isEmpty ? "正常结束" : trimmed
        )
    case .failed(let code, let reason):
        return WorkTaskEvent(
            taskID: taskID, action: "failed", status: .failed,
            durationSeconds: durationSeconds, filesChanged: filesChanged,
            errorCode: code, lastResult: reason
        )
    case .cancelled:
        return WorkTaskEvent(
            taskID: taskID, action: "interrupted", status: .interrupted,
            durationSeconds: durationSeconds, filesChanged: filesChanged,
            lastResult: "上次被中断"
        )
    }
}

/// 收尾：正常结束时把 worktree 里未提交的改动提交到任务分支（worker 漏了 commit 时兜底），再算 diff 文件数。
private func finalizeWorkOutcome(
    manager: WorktreeManager, taskID: String, worktree: URL, baseline: String, outcome: WorkerOutcome
) -> (outcome: WorkerOutcome, filesChanged: Int) {
    var finalOutcome = outcome
    if case .finished = outcome {
        do {
            try manager.commitPendingChanges(taskID: taskID)
        } catch {
            finalOutcome = .failed(code: "worktree_failed", reason: "提交 worker 改动失败：\(describe(error))")
        }
    }
    let filesChanged = (try? manager.diffSummary(worktree: worktree, baseline: baseline))?.filesChanged ?? 0
    return (finalOutcome, filesChanged)
}

private func printWorkOutcome(
    taskID: String, outcome: WorkerOutcome, task: WorkTask?, durationSeconds: Int, json: Bool
) -> Int32 {
    if json {
        print(jsonText(task?.json ?? .object(["task_id": .string(taskID)])))
    } else {
        let line = task.map { "\($0.taskID) · \($0.status.displayName) · \($0.filesChanged) 个文件 · \(durationSeconds) 秒" }
            ?? "\(taskID) · \(durationSeconds) 秒"
        print("完成：\(line)")
        if case .failed(let code, let reason) = outcome {
            print("失败：\(code) · \(reason)")
        }
        print("查看 diff：mangozctl work diff \(taskID)")
    }
    switch outcome {
    case .finished: return 0
    case .cancelled: return 130
    case .failed: return 1
    }
}

private func workModels(root: URL, projector: Projector, json: Bool) throws -> Int32 {
    _ = root
    let sandbox = SandboxProbe.check()
    let routes = ModelRoutes.load(projector: projector)
    let selection = WorkerModelCatalog.defaultSelection(from: routes)
    let keyConfigured = MiniMaxKeychain.readAPIKey() != nil
    let config = try projector.workState().config
    let models = WorkerModelCatalog.all.map { $0.with(keyConfigured: keyConfigured) }
    let defaultOption = WorkerModelCatalog.option(forID: selection.modelID)
    if json {
        print(jsonText(.object([
            "sandbox": .object([
                "available": .bool(sandbox.available),
                "summary": .string(sandbox.summary),
                "reason": sandbox.reason.map { .string($0) } ?? .null,
            ]),
            "key_configured": .bool(keyConfigured),
            "default": .object([
                "id": .string(selection.modelID),
                "name": .string(defaultOption?.displayName ?? selection.modelID),
                "thinking": .string(selection.thinking.rawValue),
            ]),
            "config": config.json,
            "models": .array(models.map(\.json)),
        ])))
        return 0
    }
    print("沙箱：\(sandbox.summary)")
    print("模型 key：\(keyConfigured ? "已配置" : "未配置（\(MiniMaxKeychain.service)）")")
    print("默认模型：\(defaultOption?.displayName ?? selection.modelID)（\(selection.modelID) · 思考 \(selection.thinking.rawValue)）")
    print("配置：并发 \(config.concurrency) · 超时 \(config.timeoutMin) 分钟 · 最大步数 \(config.maxSteps)")
    for option in models {
        let mark = option.keyConfigured ? "已配置" : "未配置"
        let suffix = option.id == selection.modelID ? " · 默认" : ""
        print("  \(option.id)  \(option.displayName)  思考 \(option.thinking.rawValue)  [\(mark)]\(suffix)")
    }
    return 0
}

private func workStatus(taskID: String, projector: Projector, json: Bool) throws -> Int32 {
    guard let task = try projector.workTask(id: taskID) else {
        print("找不到任务：\(taskID)")
        return 1
    }
    if json {
        print(jsonText(task.json))
        return 0
    }
    print("任务：\(task.taskID) · \(task.status.displayName)（\(task.status.rawValue)）")
    if !task.title.isEmpty { print("标题：\(task.title)") }
    print("模型：\(task.model) · 角色：\(task.role)")
    if !task.repo.isEmpty { print("仓库：\(task.repo) · 分支：\(task.branch)") }
    if !task.worktree.isEmpty { print("worktree：\(task.worktree)") }
    if !task.baseline.isEmpty { print("基线：\(task.baseline)") }
    print("改动：\(task.filesChanged) 个文件 · 用时：\(task.durationSeconds) 秒")
    if let code = task.errorCode, !code.isEmpty { print("错误码：\(code)") }
    if let result = task.lastResult, !result.isEmpty { print("结果：\(result)") }
    if let commit = task.mergeCommit, !commit.isEmpty { print("merge commit：\(commit)") }
    print("任务单：")
    print(task.prompt)
    if !task.instructions.isEmpty {
        print("返工 / 续跑要求：")
        for (index, item) in task.instructions.enumerated() {
            print("  \(index + 1). \(item)")
        }
    }
    if !task.createdAt.isEmpty {
        print("创建：\(task.createdAt) · 更新：\(task.updatedAt)")
    }
    return 0
}

private func workDiff(taskID: String, root: URL, projector: Projector, json: Bool) throws -> Int32 {
    guard let task = try projector.workTask(id: taskID) else {
        print("找不到任务：\(taskID)")
        return 1
    }
    guard !task.worktree.isEmpty, FileManager.default.fileExists(atPath: task.worktree) else {
        print("任务 \(taskID) 的 worktree 不存在：\(task.worktree.isEmpty ? "（未记录）" : task.worktree)")
        return 1
    }
    let manager = WorktreeManager(
        repo: URL(fileURLWithPath: task.repo, isDirectory: true),
        worktreesRoot: AppPaths.worktreesRoot(root: root)
    )
    let summary = try manager.diffSummary(
        worktree: URL(fileURLWithPath: task.worktree, isDirectory: true),
        baseline: task.baseline
    )
    if json {
        print(jsonText(.object([
            "task_id": .string(taskID),
            "stat": .string(summary.statLine),
            "files_changed": .int(Int64(summary.filesChanged)),
            "additions": .int(Int64(summary.additions)),
            "deletions": .int(Int64(summary.deletions)),
            "files": .array(summary.files.map { file in
                .object([
                    "path": .string(file.path),
                    "additions": .int(Int64(file.additions)),
                    "deletions": .int(Int64(file.deletions)),
                    "binary": .bool(file.binary),
                ])
            }),
            "diff": .string(summary.render()),
        ])))
        return 0
    }
    print(summary.render())
    return 0
}

/// `mangozctl work run <repo> --title "…" [--model deepseek-flash] [--prompt "…"] [--fake] [--json]`
private func workRun(
    workspace: WorkWorkspace, args: ParsedArgs, fake: Bool, json: Bool
) async throws -> Int32 {
    guard args.positionals.count >= 2, !args.positionals[1].isEmpty else {
        print("用法: mangozctl work run <repo> --title \"…\" [--model deepseek-flash] [--prompt \"…\"] [--fake]")
        return 1
    }
    let repoURL = URL(fileURLWithPath: args.positionals[1]).standardizedFileURL
    let manager = WorktreeManager(repo: repoURL, worktreesRoot: AppPaths.worktreesRoot(root: workspace.root))
    guard manager.isGitRepository() else {
        print("\(repoURL.path) 不是 git 仓库")
        return 1
    }
    let title = (args.values["--title"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    var prompt = args.values["--prompt"] ?? ""
    if prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { prompt = title }
    guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        print("需要 --title 或 --prompt（任务单不能为空）")
        return 1
    }
    let routes = ModelRoutes.load(projector: workspace.projector)
    let selection = WorkerModelCatalog.defaultSelection(from: routes)
    let modelID = args.values["--model"] ?? selection.modelID
    guard let option = WorkerModelCatalog.option(forID: modelID) else {
        print("未知模型：\(modelID)（可选：\(WorkerModelCatalog.all.map(\.id).joined(separator: " / "))）")
        return 1
    }
    let thinking = modelID == selection.modelID ? selection.thinking : option.thinking

    let baseline: String
    let worktree: URL
    let gitCommonDir: URL
    let taskID: String
    do {
        baseline = try manager.baselineSHA()
        gitCommonDir = try manager.gitCommonDir()
        taskID = makeWorkTaskID(state: workspace.state, manager: manager)
        worktree = try manager.add(taskID: taskID, baseline: baseline)
    } catch {
        print("创建 worktree 失败：\(describe(error))")
        return 1
    }
    let branch = manager.branchName(taskID: taskID)
    let home = FileManager.default.homeDirectoryForCurrentUser
    let taskTmp = WorktreeManager.taskTmpPath(
        workbenchTmpRoot: AppPaths.workbenchTmpDirectory(root: workspace.root), taskID: taskID
    )
    let profileURL = AppPaths.workbenchSandboxDirectory(root: workspace.root).appending(path: "\(taskID).sb")
    let config = workspace.state.config
    let spec = WorkerRunSpec(
        taskID: taskID,
        worktree: worktree,
        taskTmp: taskTmp,
        prompt: WorkPrompt.taskPrompt(title: title, prompt: prompt),
        model: modelID,
        thinking: thinking,
        maxSteps: config.maxSteps,
        timeout: config.timeoutSeconds,
        tokenLimit: WorkConfig.tokenLimit,
        sandboxProfileURL: profileURL,
        mainGitDir: gitCommonDir,
        home: home,
        role: WorkPrompt.generalRole
    )

    _ = try await workspace.append(WorkTaskEvent(
        taskID: taskID,
        action: "created",
        status: .queued,
        title: title,
        prompt: prompt,
        role: WorkPrompt.generalRole,
        model: modelID,
        repo: repoURL.path,
        branch: branch,
        worktree: worktree.path,
        baseline: baseline
    ))
    if !json {
        print("任务 \(taskID)：\(title.isEmpty ? prompt : title)")
        print("worktree：\(worktree.path) · 分支：\(branch) · 模型：\(option.displayName)")
    }
    _ = try await workspace.append(WorkTaskEvent(taskID: taskID, action: "started", status: .running))
    let startedAt = workspace.clock.now()
    let rawOutcome = await runWorkBackend(backend: makeWorkBackend(fake: fake), spec: spec, json: json)
    let durationSeconds = max(0, Int(workspace.clock.now().timeIntervalSince(startedAt)))
    let finalized = finalizeWorkOutcome(
        manager: manager, taskID: taskID, worktree: worktree, baseline: baseline, outcome: rawOutcome
    )
    let finalTask = try await workspace.append(
        workFinalEvent(
            taskID: taskID, outcome: finalized.outcome,
            durationSeconds: durationSeconds, filesChanged: finalized.filesChanged
        )
    )
    return printWorkOutcome(
        taskID: taskID, outcome: finalized.outcome, task: finalTask,
        durationSeconds: durationSeconds, json: json
    )
}

/// `mangozctl work resume <task_id> [--instruction "…"] [--model …] [--fake] [--json]`
private func workResume(
    workspace: WorkWorkspace, args: ParsedArgs, fake: Bool, json: Bool
) async throws -> Int32 {
    guard args.positionals.count >= 2, !args.positionals[1].isEmpty else {
        print("用法: mangozctl work resume <task_id> [--instruction \"…\"] [--model …] [--fake]")
        return 1
    }
    let taskID = args.positionals[1]
    guard let task = try workspace.projector.workTask(id: taskID) else {
        print("找不到任务：\(taskID)")
        return 1
    }
    switch task.status {
    case .merged, .discarded, .archived:
        print("任务已是终态（\(task.status.displayName)），不能继续")
        return 1
    case .running, .queued:
        print("任务状态是「\(task.status.displayName)」，请先停止再继续")
        return 1
    case .needsReview, .paused, .failed, .interrupted:
        break
    }
    let worktree = URL(fileURLWithPath: task.worktree, isDirectory: true)
    guard !task.worktree.isEmpty, FileManager.default.fileExists(atPath: worktree.path) else {
        print("任务 \(taskID) 的 worktree 不存在，无法继续：\(task.worktree)")
        return 1
    }
    let manager = WorktreeManager(
        repo: URL(fileURLWithPath: task.repo, isDirectory: true),
        worktreesRoot: AppPaths.worktreesRoot(root: workspace.root)
    )
    let gitCommonDir: URL
    do {
        gitCommonDir = try manager.gitCommonDir()
    } catch {
        print("读取 git 公共目录失败：\(describe(error))")
        return 1
    }
    let routes = ModelRoutes.load(projector: workspace.projector)
    let selection = WorkerModelCatalog.defaultSelection(from: routes)
    let modelID = args.values["--model"] ?? (task.model.isEmpty ? selection.modelID : task.model)
    guard let option = WorkerModelCatalog.option(forID: modelID) else {
        print("未知模型：\(modelID)（可选：\(WorkerModelCatalog.all.map(\.id).joined(separator: " / "))）")
        return 1
    }
    let thinking = modelID == selection.modelID ? selection.thinking : option.thinking
    let summary = try? manager.diffSummary(worktree: worktree, baseline: task.baseline)
    let diffStat = summary.map { HandoffPrompt.diffStatText($0) } ?? HandoffPrompt.emptyChangesText
    let instruction = (args.values["--instruction"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    let handoff = HandoffPrompt.build(
        prompt: task.prompt,
        diffStat: diffStat,
        lastResult: task.lastResult ?? "",
        instruction: instruction.isEmpty ? nil : instruction
    )
    let isReview = task.status == .needsReview
    let action = isReview ? "instructed" : "resumed"
    let home = FileManager.default.homeDirectoryForCurrentUser
    let taskTmp = WorktreeManager.taskTmpPath(
        workbenchTmpRoot: AppPaths.workbenchTmpDirectory(root: workspace.root), taskID: taskID
    )
    let profileURL = AppPaths.workbenchSandboxDirectory(root: workspace.root).appending(path: "\(taskID).sb")
    let config = workspace.state.config
    let spec = WorkerRunSpec(
        taskID: taskID,
        worktree: worktree,
        taskTmp: taskTmp,
        prompt: handoff,
        model: modelID,
        thinking: thinking,
        maxSteps: config.maxSteps,
        timeout: config.timeoutSeconds,
        tokenLimit: WorkConfig.tokenLimit,
        sandboxProfileURL: profileURL,
        mainGitDir: gitCommonDir,
        home: home,
        role: task.role.isEmpty ? WorkPrompt.generalRole : task.role
    )

    _ = try await workspace.append(WorkTaskEvent(
        taskID: taskID,
        action: action,
        status: .running,
        instruction: instruction.isEmpty ? nil : instruction,
        model: modelID
    ))
    if !json {
        print("继续任务 \(taskID)：\(isReview ? "返工" : "续跑") · 模型：\(option.displayName) · 新会话")
        print("当前改动：\(diffStat)")
    }
    let startedAt = workspace.clock.now()
    let rawOutcome = await runWorkBackend(backend: makeWorkBackend(fake: fake), spec: spec, json: json)
    let durationSeconds = max(0, Int(workspace.clock.now().timeIntervalSince(startedAt)))
    let finalized = finalizeWorkOutcome(
        manager: manager, taskID: taskID, worktree: worktree, baseline: task.baseline, outcome: rawOutcome
    )
    let finalTask = try await workspace.append(
        workFinalEvent(
            taskID: taskID, outcome: finalized.outcome,
            durationSeconds: durationSeconds, filesChanged: finalized.filesChanged
        )
    )
    return printWorkOutcome(
        taskID: taskID, outcome: finalized.outcome, task: finalTask,
        durationSeconds: durationSeconds, json: json
    )
}

/// `mangozctl work stop <task_id>`：CLI 进程内没有可停的后台 worker，把 queued / running 标成 paused。
private func workStop(workspace: WorkWorkspace, args: ParsedArgs, json: Bool) async throws -> Int32 {
    guard args.positionals.count >= 2, !args.positionals[1].isEmpty else {
        print("用法: mangozctl work stop <task_id>")
        return 1
    }
    let taskID = args.positionals[1]
    guard let task = try workspace.projector.workTask(id: taskID) else {
        print("找不到任务：\(taskID)")
        return 1
    }
    switch task.status {
    case .queued, .running:
        let updated = try await workspace.append(WorkTaskEvent(
            taskID: taskID, action: "stopped", status: .paused, lastResult: "被停止"
        ))
        if json {
            print(jsonText(updated?.json ?? task.json))
        } else {
            print("已停止：\(taskID) → 已暂停（paused）")
        }
        return 0
    case .paused:
        if json { print(jsonText(task.json)) } else { print("任务已是已暂停：\(taskID)") }
        return 0
    default:
        print("任务状态是「\(task.status.displayName)」，不需要停止")
        return 1
    }
}

/// `mangozctl work merge <task_id>`：把 `mangoz/<task_id>` 以 `--no-ff` 合入当前分支（永不 push）。
private func workMerge(workspace: WorkWorkspace, args: ParsedArgs, json: Bool) async throws -> Int32 {
    guard args.positionals.count >= 2, !args.positionals[1].isEmpty else {
        print("用法: mangozctl work merge <task_id>")
        return 1
    }
    let taskID = args.positionals[1]
    guard let task = try workspace.projector.workTask(id: taskID) else {
        print("找不到任务：\(taskID)")
        return 1
    }
    guard task.status == .needsReview else {
        print("只有待你确认（needs_review）的任务才能合并（当前：\(task.status.displayName)）")
        return 1
    }
    let manager = WorktreeManager(
        repo: URL(fileURLWithPath: task.repo, isDirectory: true),
        worktreesRoot: AppPaths.worktreesRoot(root: workspace.root)
    )
    let targetBranch = (try? manager.currentBranch()) ?? ""
    do {
        let commit = try manager.merge(taskID: taskID)
        let updated = try await workspace.append(WorkTaskEvent(
            taskID: taskID, action: "merged", status: .merged, lastResult: "已合并", mergeCommit: commit
        ))
        if json {
            print(jsonText(updated?.json ?? task.json))
        } else {
            print("已合并：mangoz/\(taskID) → \(targetBranch.isEmpty ? "当前分支" : targetBranch)（--no-ff，未 push）· merge commit \(commit)")
        }
        return 0
    } catch WorktreeError.mergeConflict(let files) {
        let detail = files.isEmpty ? "合并有冲突" : "合并冲突：\(files.joined(separator: ", "))"
        let updated = try await workspace.append(WorkTaskEvent(
            taskID: taskID, action: "needs_review", status: .needsReview,
            errorCode: "merge_conflict", lastResult: detail
        ))
        if json {
            print(jsonText(updated?.json ?? task.json))
        } else {
            print("不能合并：\(detail)")
            print("主分支未改动，任务保持待你确认")
        }
        return 1
    }
}

/// `mangozctl work discard <task_id> --yes`：清 worktree + 删分支（不可恢复，须 `--yes`）。
private func workDiscard(workspace: WorkWorkspace, args: ParsedArgs, json: Bool) async throws -> Int32 {
    guard args.positionals.count >= 2, !args.positionals[1].isEmpty else {
        print("用法: mangozctl work discard <task_id> --yes")
        return 1
    }
    let taskID = args.positionals[1]
    guard let task = try workspace.projector.workTask(id: taskID) else {
        print("找不到任务：\(taskID)")
        return 1
    }
    switch task.status {
    case .merged, .discarded, .archived:
        print("任务已是终态（\(task.status.displayName)），不能丢弃")
        return 1
    case .running:
        print("任务正在运行，先 stop 再丢弃")
        return 1
    default:
        break
    }
    guard args.flags.contains("yes") else {
        print("丢弃会删除 worktree 与分支 mangoz/\(taskID)（改动不可恢复）· 加 --yes 确认")
        return 1
    }
    let manager = WorktreeManager(
        repo: URL(fileURLWithPath: task.repo, isDirectory: true),
        worktreesRoot: AppPaths.worktreesRoot(root: workspace.root)
    )
    try manager.discard(taskID: taskID)
    let updated = try await workspace.append(WorkTaskEvent(
        taskID: taskID, action: "discarded", status: .discarded, lastResult: "已丢弃"
    ))
    if json {
        print(jsonText(updated?.json ?? task.json))
    } else {
        print("已丢弃：\(taskID)（worktree 与分支 mangoz/\(taskID) 已删除）")
    }
    return 0
}

/// `mangozctl work <models|list|run|status|diff|stop|resume|merge|discard> [--home <dir>] …`
private func runWork(home: String?, args: ParsedArgs) async -> Int32 {
    guard let sub = args.positionals.first else {
        print("用法: mangozctl work <models|list|run|status|diff|stop|resume|merge|discard> [--home <dir>] …")
        return 1
    }
    let json = args.flags.contains("json")
    let fake = args.flags.contains("fake")
    let root = resolveRoot(home)
    do {
        try AppPaths.prepare(root: root)
        switch sub {
        case "models":
            let projector = try await openWorkProjector(root: root)
            defer { projector.close() }
            return try workModels(root: root, projector: projector, json: json)
        case "list":
            let projector = try await openWorkProjector(root: root)
            defer { projector.close() }
            let tasks = try projector.workState().sortedTasks
            if json {
                print(jsonText(.object(["tasks": .array(tasks.map(\.json))])))
            } else if tasks.isEmpty {
                print("没有工作台任务")
            } else {
                for task in tasks { print(workTaskLine(task)) }
            }
            return 0
        case "status":
            guard let taskID = args.positionals.dropFirst().first else {
                print("用法: mangozctl work status <task_id>")
                return 1
            }
            let projector = try await openWorkProjector(root: root)
            defer { projector.close() }
            return try workStatus(taskID: taskID, projector: projector, json: json)
        case "diff":
            guard let taskID = args.positionals.dropFirst().first else {
                print("用法: mangozctl work diff <task_id>")
                return 1
            }
            let projector = try await openWorkProjector(root: root)
            defer { projector.close() }
            return try workDiff(taskID: taskID, root: root, projector: projector, json: json)
        case "run", "resume", "stop", "merge", "discard":
            let lock: InstanceLock
            do {
                lock = try InstanceLock(url: AppPaths.lockFile(root: root))
            } catch InstanceLockError.alreadyLocked {
                print("先退出 MangoZ 再 work（\(root.path) 正被占用）")
                return 2
            }
            defer { lock.release() }
            let workspace = try await openWorkWorkspace(root: root)
            defer { workspace.projector.close() }
            switch sub {
            case "run":
                return try await workRun(workspace: workspace, args: args, fake: fake, json: json)
            case "resume":
                return try await workResume(workspace: workspace, args: args, fake: fake, json: json)
            case "stop":
                return try await workStop(workspace: workspace, args: args, json: json)
            case "merge":
                return try await workMerge(workspace: workspace, args: args, json: json)
            default:
                return try await workDiscard(workspace: workspace, args: args, json: json)
            }
        default:
            print("未知 work 子命令：\(sub)")
            print("用法: mangozctl work <models|list|run|status|diff|stop|resume|merge|discard> [--home <dir>] …")
            return 1
        }
    } catch {
        print("work 失败：\(describe(error))")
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
        case "eval":
            code = await runEval(
                home: parsed.home,
                cases: parsed.values["--cases"],
                group: parsed.values["--group"],
                id: parsed.values["--id"],
                live: parsed.flags.contains("live"),
                behavior: parsed.flags.contains("behavior"),
                json: parsed.flags.contains("json")
            )
        case "work":
            code = await runWork(home: parsed.home, args: parsed)
        default:
            print(usageLine())
            code = 1
        }
        exit(code)
    }
}
