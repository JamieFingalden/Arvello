import Foundation
import Observation

/// 单步准备任务的执行状态。
enum WorktreeStepStatus: Equatable, Sendable {
    case pending
    case running
    case succeeded
    case failed(String)
    case skipped(String)
    case cancelled

    var isFinished: Bool {
        switch self {
        case .pending, .running: false
        case .succeeded, .failed, .skipped, .cancelled: true
        }
    }
}

/// 准备任务中单个步骤的实时状态与日志。
struct PreparationStepState: Identifiable, Equatable, Sendable {
    let step: WorktreePreparationStep
    var status: WorktreeStepStatus = .pending
    var logText: String = ""
    var isLogTruncated: Bool = false
    var startedAt: Date?
    var finishedAt: Date?

    var id: String { step.id }
}

/// 工作树准备任务的总体阶段。
enum WorktreePreparationPhase: Equatable, Sendable {
    case idle
    case awaitingTrust
    case running(stepIndex: Int, total: Int)
    case succeeded
    case failed(stepIndex: Int, message: String)
    case cancelled

    var isRunning: Bool {
        if case .running = self { return true }
        return false
    }

    var isRunningOrAwaitingTrust: Bool {
        switch self {
        case .running, .awaitingTrust: true
        default: false
        }
    }

    var isFailed: Bool {
        if case .failed = self { return true }
        return false
    }
}

/// 某个工作树最近一次环境准备运行的快照。
struct WorktreePreparationRun: Identifiable, Equatable, Sendable {
    let worktreePath: URL
    let branch: String?
    var plan: WorktreePreparationPlan
    var phase: WorktreePreparationPhase
    var steps: [PreparationStepState]
    var updatedAt: Date

    var id: URL { worktreePath }
}

/// 清理前单条 teardown 命令的结果。
struct TeardownStepResult: Identifiable, Equatable, Sendable {
    let command: WorktreeCommandSpec
    let success: Bool
    let exitCode: Int32?
    let message: String?
    let output: String

    var id: String { command.id }
}

/// 清理前 teardown 阶段整体执行结果。
struct TeardownExecutionResult: Equatable, Sendable {
    let skippedUntrusted: Bool
    let results: [TeardownStepResult]

    var succeeded: Bool {
        guard !skippedUntrusted else { return false }
        return results.allSatisfy { $0.success || $0.command.continueOnError }
    }

    var failureSummary: String? {
        if skippedUntrusted {
            return String(localized: "清理前命令尚未受信任，已跳过执行")
        }
        let failures = results.filter { !$0.success && !$0.command.continueOnError }
        guard let first = failures.first else { return nil }
        return String(localized: "清理前命令「\(first.command.name)」失败：\(first.message ?? String(localized: "未知错误"))")
    }
}

/// 仓库级工作树环境准备协调器：管理并发上限、命令信任暂停、流式日志限流/截断、取消与重试。
@MainActor
@Observable
final class WorktreePreparationCoordinator {
    nonisolated static let maxLogLinesPerStep = 2000
    nonisolated static let maxLogBytesPerStep = 256 * 1024
    nonisolated static let logFlushInterval: Duration = .milliseconds(50)
    nonisolated static let maxConcurrentRuns = 2

    let repoID: RepoID
    let repoRoot: URL
    let trustStore: WorktreeTrustStore
    private let executor: any WorktreeCommandExecutor

    private(set) var runs: [URL: WorktreePreparationRun] = [:]

    @ObservationIgnored private var activeTasks: [URL: Task<Void, Never>] = [:]
    @ObservationIgnored private var activeTokens: [URL: UUID] = [:]
    @ObservationIgnored private var pendingQueue: [PendingJob] = []
    @ObservationIgnored private var pendingLogBuffers: [URL: [Int: String]] = [:]
    @ObservationIgnored private var logFlushTasks: [URL: Task<Void, Never>] = [:]

    private struct PendingJob {
        let path: URL
        let token: UUID
        let startFromStepIndex: Int
    }

    init(
        repoID: RepoID,
        repoRoot: URL,
        executor: any WorktreeCommandExecutor,
        trustStore: WorktreeTrustStore = .init()
    ) {
        self.repoID = repoID
        self.repoRoot = repoRoot
        self.executor = executor
        self.trustStore = trustStore
    }

    convenience init(
        repoID: RepoID,
        repoRoot: URL,
        git: GitClient,
        trustStore: WorktreeTrustStore = .init()
    ) {
        self.init(
            repoID: repoID,
            repoRoot: repoRoot,
            executor: LiveWorktreeCommandExecutor(git: git),
            trustStore: trustStore
        )
    }

    /// 当前正在执行（已占并发槽位）的任务数量。
    var activeRunCount: Int {
        activeTasks.count
    }

    func run(for path: URL) -> WorktreePreparationRun? {
        runs[path]
    }

    /// 启动一次工作树环境准备。若存在未信任命令且未授权 `autoTrust`，进入 `.awaitingTrust` 等待确认。
    func start(
        worktree: Worktree,
        plan: WorktreePreparationPlan,
        autoTrust: Bool = false
    ) {
        let path = worktree.path
        stopExistingJob(for: path)

        let enabledSteps = plan.enabledSteps
        guard !enabledSteps.isEmpty else {
            runs[path] = WorktreePreparationRun(
                worktreePath: path,
                branch: worktree.branch,
                plan: plan,
                phase: .succeeded,
                steps: [],
                updatedAt: Date()
            )
            return
        }

        var normalizedPlan = plan
        let commands = normalizedPlan.commands
        if !commands.isEmpty {
            if autoTrust {
                trustStore.trust(repoID: repoID, commands: commands)
            }
            normalizedPlan = normalizedPlan.recomputingTrust(repoID: repoID, trustStore: trustStore)
        } else {
            normalizedPlan.requiresTrust = false
            normalizedPlan.trustFingerprint = nil
        }

        let stepStates = enabledSteps.map { PreparationStepState(step: $0) }
        if normalizedPlan.requiresTrust {
            runs[path] = WorktreePreparationRun(
                worktreePath: path,
                branch: worktree.branch,
                plan: normalizedPlan,
                phase: .awaitingTrust,
                steps: stepStates,
                updatedAt: Date()
            )
            return
        }

        runs[path] = WorktreePreparationRun(
            worktreePath: path,
            branch: worktree.branch,
            plan: normalizedPlan,
            phase: .running(stepIndex: 0, total: stepStates.count),
            steps: stepStates,
            updatedAt: Date()
        )
        enqueue(path: path, startFromStepIndex: 0)
    }

    /// 用户确认信任命令后，写入指纹并继续执行挂起的准备任务。
    func approveTrustAndRun(for path: URL) {
        guard var run = runs[path], run.phase == .awaitingTrust else { return }
        let commands = run.plan.commands
        if !commands.isEmpty {
            trustStore.trust(repoID: repoID, commands: commands)
        }
        run.plan = run.plan.recomputingTrust(repoID: repoID, trustStore: trustStore)
        let total = run.steps.count
        guard total > 0 else {
            run.phase = .succeeded
            run.updatedAt = Date()
            runs[path] = run
            return
        }
        run.phase = .running(stepIndex: 0, total: total)
        run.updatedAt = Date()
        runs[path] = run
        enqueue(path: path, startFromStepIndex: 0)
    }

    /// 取消指定工作树的准备任务（排队中或执行中）。绝不删除工作树本身。
    func cancel(for path: URL) {
        let hadActive = activeTasks[path] != nil
        let hadQueued = pendingQueue.contains { $0.path == path }
        let isAwaiting = runs[path]?.phase == .awaitingTrust

        stopExistingJob(for: path)
        flushPendingLogs(for: path)

        if hadActive || hadQueued || isAwaiting {
            if var run = runs[path] {
                for index in run.steps.indices {
                    if run.steps[index].status == .running || run.steps[index].status == .pending {
                        run.steps[index].status = .cancelled
                        if run.steps[index].finishedAt == nil {
                            run.steps[index].finishedAt = Date()
                        }
                    }
                }
                run.phase = .cancelled
                run.updatedAt = Date()
                runs[path] = run
            }
        }
        drainQueue()
    }

    /// 重试准备任务。`failedOnly == true` 时保留已完成步骤，从首个未成功步骤继续。
    func retry(for path: URL, failedOnly: Bool) {
        guard var run = runs[path] else { return }
        stopExistingJob(for: path)

        let commands = run.plan.commands
        if !commands.isEmpty {
            run.plan = run.plan.recomputingTrust(repoID: repoID, trustStore: trustStore)
            if run.plan.requiresTrust {
                run.phase = .awaitingTrust
                run.updatedAt = Date()
                runs[path] = run
                return
            }
        }

        let startIndex: Int
        if failedOnly {
            startIndex = run.steps.firstIndex {
                switch $0.status {
                case .failed, .cancelled, .pending, .running: true
                case .succeeded, .skipped: false
                }
            } ?? run.steps.count
        } else {
            startIndex = 0
        }

        guard startIndex < run.steps.count else {
            run.phase = .succeeded
            run.updatedAt = Date()
            runs[path] = run
            return
        }

        for index in startIndex..<run.steps.count {
            run.steps[index].status = .pending
            run.steps[index].logText = ""
            run.steps[index].isLogTruncated = false
            run.steps[index].startedAt = nil
            run.steps[index].finishedAt = nil
        }
        run.phase = .running(stepIndex: startIndex, total: run.steps.count)
        run.updatedAt = Date()
        runs[path] = run
        enqueue(path: path, startFromStepIndex: startIndex)
    }

    /// 忽略并清除指定工作树的运行记录（运行中的任务会先被取消）。
    func dismiss(for path: URL) {
        stopExistingJob(for: path)
        pendingLogBuffers.removeValue(forKey: path)
        runs.removeValue(forKey: path)
        drainQueue()
    }

    /// 取消当前仓库全部进行中及排队的准备任务。
    func cancelAll() {
        let queuedPaths = pendingQueue.map(\.path)
        pendingQueue.removeAll()
        let activePaths = Array(activeTasks.keys)
        for path in activePaths {
            activeTasks[path]?.cancel()
            activeTasks.removeValue(forKey: path)
            activeTokens.removeValue(forKey: path)
            logFlushTasks[path]?.cancel()
            logFlushTasks.removeValue(forKey: path)
            flushPendingLogs(for: path)
        }
        for path in Set(activePaths + queuedPaths) {
            guard var run = runs[path] else { continue }
            for index in run.steps.indices where run.steps[index].status == .running || run.steps[index].status == .pending {
                run.steps[index].status = .cancelled
                if run.steps[index].finishedAt == nil {
                    run.steps[index].finishedAt = Date()
                }
            }
            run.phase = .cancelled
            run.updatedAt = Date()
            runs[path] = run
        }
    }

    /// 在删除/回收工作树前执行清理命令；未信任命令绝不执行。
    func runTeardown(
        worktree: Worktree,
        commands: [WorktreeCommandSpec],
        trusted: Bool
    ) async -> TeardownExecutionResult {
        guard !commands.isEmpty else {
            return TeardownExecutionResult(skippedUntrusted: false, results: [])
        }
        let isAuthorized = trusted || trustStore.isTrusted(repoID: repoID, commands: commands, phase: .teardown)
        guard isAuthorized else {
            return TeardownExecutionResult(skippedUntrusted: true, results: [])
        }

        let context = WorktreeCommandContext(
            worktreePath: worktree.path,
            repositoryRoot: repoRoot,
            branch: worktree.branch,
            phase: .teardown
        )
        var results: [TeardownStepResult] = []
        for command in commands {
            let collector = TeardownOutputCollector()
            do {
                let exitCode = try await executor.runCommand(command, context: context) { chunk in
                    await collector.append(chunk.text)
                }
                let output = await collector.value()
                let success = exitCode == 0
                let message = success ? nil : String(localized: "退出码 \(exitCode)")
                results.append(
                    TeardownStepResult(
                        command: command,
                        success: success,
                        exitCode: exitCode,
                        message: message,
                        output: output
                    )
                )
                if !success && !command.continueOnError {
                    break
                }
            } catch {
                let output = await collector.value()
                results.append(
                    TeardownStepResult(
                        command: command,
                        success: false,
                        exitCode: nil,
                        message: error.localizedDescription,
                        output: output
                    )
                )
                if !command.continueOnError {
                    break
                }
            }
        }
        return TeardownExecutionResult(skippedUntrusted: false, results: results)
    }

    /// 纯函数：追加日志并按「2000 行 / 256 KiB」上限保留尾部。
    nonisolated static func appendAndTruncateLog(
        existing: String,
        chunk: String,
        wasTruncated: Bool,
        maxLines: Int = maxLogLinesPerStep,
        maxBytes: Int = maxLogBytesPerStep
    ) -> (text: String, truncated: Bool) {
        var combined = existing + chunk
        var truncated = wasTruncated

        // 先按行数裁剪，避免大行数导致后续按字节扫描开销过大。
        let lineCount = combined.utf8.reduce(into: 0) { count, byte in
            if byte == 0x0A { count += 1 }
        }
        if lineCount > maxLines {
            var remainingNewlines = lineCount - maxLines
            var cutIndex = combined.startIndex
            while remainingNewlines > 0 && cutIndex < combined.endIndex {
                if combined[cutIndex] == "\n" {
                    remainingNewlines -= 1
                }
                cutIndex = combined.index(after: cutIndex)
            }
            combined = String(combined[cutIndex...])
            truncated = true
        }

        // 再按 UTF-8 字节数裁剪尾部，并确保切点落在合法字符边界（最多前移 3 字节）。
        if combined.utf8.count > maxBytes {
            let overflow = combined.utf8.count - maxBytes
            var candidate = combined.utf8.index(combined.utf8.startIndex, offsetBy: overflow)
            var aligned = candidate.samePosition(in: combined)
            var steps = 0
            while aligned == nil && candidate < combined.utf8.endIndex && steps < 4 {
                candidate = combined.utf8.index(after: candidate)
                aligned = candidate.samePosition(in: combined)
                steps += 1
            }
            combined = String(combined[(aligned ?? combined.endIndex)...])
            truncated = true
        }

        return (combined, truncated)
    }

    // MARK: - 内部调度

    private func enqueue(path: URL, startFromStepIndex: Int) {
        let token = UUID()
        activeTokens[path] = token
        pendingQueue.append(PendingJob(path: path, token: token, startFromStepIndex: startFromStepIndex))
        drainQueue()
    }

    private func drainQueue() {
        while activeTasks.count < Self.maxConcurrentRuns && !pendingQueue.isEmpty {
            let job = pendingQueue.removeFirst()
            guard activeTokens[job.path] == job.token, runs[job.path] != nil else {
                continue
            }
            let task = Task { @MainActor [weak self] in
                guard let self else { return }
                await self.executeJob(job)
            }
            activeTasks[job.path] = task
        }
    }

    private func stopExistingJob(for path: URL) {
        pendingQueue.removeAll { $0.path == path }
        activeTokens.removeValue(forKey: path)
        if let task = activeTasks.removeValue(forKey: path) {
            task.cancel()
        }
        if let flushTask = logFlushTasks.removeValue(forKey: path) {
            flushTask.cancel()
        }
    }

    private func executeJob(_ job: PendingJob) async {
        let path = job.path
        let token = job.token
        defer {
            if activeTokens[path] == token {
                flushPendingLogs(for: path)
                activeTasks.removeValue(forKey: path)
                activeTokens.removeValue(forKey: path)
            }
            drainQueue()
        }

        guard let initialRun = runs[path] else { return }
        let context = WorktreeCommandContext(
            worktreePath: path,
            repositoryRoot: repoRoot,
            branch: initialRun.branch,
            phase: .setup
        )
        let total = initialRun.steps.count

        for index in job.startFromStepIndex..<total {
            guard activeTokens[path] == token, !Task.isCancelled else {
                markCancelled(path: path, token: token, fromIndex: index)
                return
            }
            guard let currentStep = runs[path]?.steps[index] else { return }

            updateRun(path: path, token: token) { run in
                run.phase = .running(stepIndex: index, total: total)
                run.steps[index].status = .running
                run.steps[index].startedAt = Date()
            }

            do {
                switch currentStep.step.kind {
                case .copyFile(let rule):
                    try await executor.copyFile(rule, context: context)
                    appendLog(path: path, token: token, stepIndex: index, text: String(localized: "已处理复制规则：\(rule.source) → \(rule.target)\n"))
                    flushPendingLogs(for: path)
                    updateRun(path: path, token: token) { run in
                        run.steps[index].status = .succeeded
                        run.steps[index].finishedAt = Date()
                    }

                case .symlink(let rule):
                    try await executor.createSymlink(rule, context: context)
                    appendLog(path: path, token: token, stepIndex: index, text: String(localized: "已处理软链接规则：\(rule.source) → \(rule.target)\n"))
                    flushPendingLogs(for: path)
                    updateRun(path: path, token: token) { run in
                        run.steps[index].status = .succeeded
                        run.steps[index].finishedAt = Date()
                    }

                case .command(let spec):
                    let exitCode = try await executor.runCommand(spec, context: context) { [weak self] chunk in
                        await self?.receiveLogChunk(chunk, path: path, token: token, stepIndex: index)
                    }
                    flushPendingLogs(for: path)
                    guard activeTokens[path] == token, !Task.isCancelled else {
                        markCancelled(path: path, token: token, fromIndex: index)
                        return
                    }
                    if exitCode == 0 {
                        updateRun(path: path, token: token) { run in
                            run.steps[index].status = .succeeded
                            run.steps[index].finishedAt = Date()
                        }
                    } else {
                        let message = String(localized: "命令退出码 \(exitCode)")
                        if spec.continueOnError {
                            updateRun(path: path, token: token) { run in
                                run.steps[index].status = .skipped(String(localized: "\(message)（已忽略）"))
                                run.steps[index].finishedAt = Date()
                            }
                        } else {
                            updateRun(path: path, token: token) { run in
                                run.steps[index].status = .failed(message)
                                run.steps[index].finishedAt = Date()
                                run.phase = .failed(stepIndex: index, message: String(localized: "\(spec.name)失败（\(message)）"))
                            }
                            return
                        }
                    }
                }
            } catch is CancellationError {
                flushPendingLogs(for: path)
                markCancelled(path: path, token: token, fromIndex: index)
                return
            } catch {
                flushPendingLogs(for: path)
                guard activeTokens[path] == token, !Task.isCancelled else {
                    markCancelled(path: path, token: token, fromIndex: index)
                    return
                }
                let message = error.localizedDescription
                appendLog(path: path, token: token, stepIndex: index, text: String(localized: "[错误] \(message)\n"))
                flushPendingLogs(for: path)
                if case .command(let spec) = currentStep.step.kind, spec.continueOnError {
                    updateRun(path: path, token: token) { run in
                        run.steps[index].status = .skipped(String(localized: "\(message)（已忽略）"))
                        run.steps[index].finishedAt = Date()
                    }
                } else {
                    updateRun(path: path, token: token) { run in
                        run.steps[index].status = .failed(message)
                        run.steps[index].finishedAt = Date()
                        run.phase = .failed(stepIndex: index, message: String(localized: "\(currentStep.step.title)失败：\(message)"))
                    }
                    return
                }
            }
        }

        flushPendingLogs(for: path)
        updateRun(path: path, token: token) { run in
            run.phase = .succeeded
        }
    }

    private func receiveLogChunk(_ chunk: WorktreeLogChunk, path: URL, token: UUID, stepIndex: Int) {
        appendLog(path: path, token: token, stepIndex: stepIndex, text: chunk.text)
    }

    private func appendLog(path: URL, token: UUID, stepIndex: Int, text: String) {
        guard activeTokens[path] == token, !text.isEmpty else { return }
        var stepMap = pendingLogBuffers[path] ?? [:]
        stepMap[stepIndex, default: ""] += text
        pendingLogBuffers[path] = stepMap

        guard logFlushTasks[path] == nil else { return }
        logFlushTasks[path] = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.logFlushInterval)
            guard !Task.isCancelled, let self else { return }
            self.logFlushTasks.removeValue(forKey: path)
            self.flushPendingLogs(for: path)
        }
    }

    private func flushPendingLogs(for path: URL) {
        logFlushTasks[path]?.cancel()
        logFlushTasks.removeValue(forKey: path)
        guard let buffered = pendingLogBuffers.removeValue(forKey: path), !buffered.isEmpty else {
            return
        }
        guard var run = runs[path] else { return }
        for (index, chunk) in buffered.sorted(by: { $0.key < $1.key }) {
            guard run.steps.indices.contains(index) else { continue }
            let merged = Self.appendAndTruncateLog(
                existing: run.steps[index].logText,
                chunk: chunk,
                wasTruncated: run.steps[index].isLogTruncated
            )
            run.steps[index].logText = merged.text
            run.steps[index].isLogTruncated = merged.truncated
        }
        run.updatedAt = Date()
        runs[path] = run
    }

    private func updateRun(path: URL, token: UUID, mutate: (inout WorktreePreparationRun) -> Void) {
        guard activeTokens[path] == token, var run = runs[path] else { return }
        mutate(&run)
        run.updatedAt = Date()
        runs[path] = run
    }

    private func markCancelled(path: URL, token: UUID, fromIndex: Int) {
        guard activeTokens[path] == token, var run = runs[path] else { return }
        for index in fromIndex..<run.steps.count {
            if run.steps[index].status == .running || run.steps[index].status == .pending {
                run.steps[index].status = .cancelled
                if run.steps[index].finishedAt == nil {
                    run.steps[index].finishedAt = Date()
                }
            }
        }
        run.phase = .cancelled
        run.updatedAt = Date()
        runs[path] = run
    }
}

/// 收集单条 teardown 命令的截断尾部输出。
private actor TeardownOutputCollector {
    private var text = ""
    private var truncated = false

    func append(_ chunk: String) {
        let merged = WorktreePreparationCoordinator.appendAndTruncateLog(
            existing: text,
            chunk: chunk,
            wasTruncated: truncated,
            maxLines: 400,
            maxBytes: 64 * 1024
        )
        text = merged.text
        truncated = merged.truncated
    }

    func value() -> String {
        truncated ? String(localized: "…（早期输出已截断）\n") + text : text
    }
}
