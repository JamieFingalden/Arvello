import XCTest
@testable import Arvello

/// 供准备协调器测试使用的可编程命令执行替身。
private actor MockWorktreeCommandExecutor: WorktreeCommandExecutor {
    struct Behavior: Sendable {
        var chunks: [String] = []
        var exitCode: Int32 = 0
        var delay: Duration? = nil
        var errorMessage: String? = nil
    }

    var behaviorsByCommand: [String: Behavior] = [:]
    private(set) var executedCommands: [String] = []
    private(set) var executedPhases: [WorktreeCommandContext.Phase] = []
    private(set) var copiedRules: [WorktreeFileCopyRule] = []
    private(set) var currentConcurrency = 0
    private(set) var peakConcurrency = 0

    func setBehavior(_ behavior: Behavior, for command: String) {
        behaviorsByCommand[command] = behavior
    }

    func copyFile(_ rule: WorktreeFileCopyRule, context: WorktreeCommandContext) async throws {
        copiedRules.append(rule)
    }

    func createSymlink(_ rule: WorktreeSymlinkRule, context: WorktreeCommandContext) async throws {
    }

    func runCommand(
        _ spec: WorktreeCommandSpec,
        context: WorktreeCommandContext,
        onOutput: @Sendable (WorktreeLogChunk) async -> Void
    ) async throws -> Int32 {
        executedCommands.append(spec.command)
        executedPhases.append(context.phase)
        currentConcurrency += 1
        peakConcurrency = max(peakConcurrency, currentConcurrency)
        defer { currentConcurrency -= 1 }

        let behavior = behaviorsByCommand[spec.command] ?? Behavior()
        for chunk in behavior.chunks {
            try Task.checkCancellation()
            await onOutput(WorktreeLogChunk(text: chunk, isError: false))
        }
        if let delay = behavior.delay {
            try await Task.sleep(for: delay)
        }
        try Task.checkCancellation()
        if let errorMessage = behavior.errorMessage {
            throw RemoteAccessError(errorMessage)
        }
        return behavior.exitCode
    }
}

@MainActor
final class WorktreePreparationTests: XCTestCase {
    private func makeDefaults() throws -> (UserDefaults, String) {
        let suite = "arvello-prep-test-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        return (defaults, suite)
    }

    private func makeWorktree(name: String, branch: String = "feature/test") -> Worktree {
        Worktree(
            path: URL(fileURLWithPath: "/tmp/arvello-wt/\(name)"),
            head: "0123456789abcdef0123456789abcdef01234567",
            branch: branch,
            isBare: false,
            isDetached: false,
            lockReason: nil,
            prunableReason: nil
        )
    }

    private func waitUntil(
        timeout: Duration = .seconds(3),
        condition: @MainActor () -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    // MARK: - 未信任暂停与审批继续

    func testUntrustedCommandsPauseAndResumeAfterApproval() async throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let repoID = RepoID(location: .local, root: URL(fileURLWithPath: "/tmp/repo-prep-trust"))
        let trustStore = WorktreeTrustStore(defaults: defaults)
        let executor = MockWorktreeCommandExecutor()
        await executor.setBehavior(.init(chunks: ["step1-ok\n"], exitCode: 0), for: "echo setup")

        let coordinator = WorktreePreparationCoordinator(
            repoID: repoID,
            repoRoot: repoID.root,
            executor: executor,
            trustStore: trustStore
        )
        let wt = makeWorktree(name: "wt-trust")
        let plan = WorktreePreparationPlan(
            steps: [
                WorktreePreparationStep(kind: .copyFile(WorktreeFileCopyRule(source: ".env")), source: .autoDetected),
                WorktreePreparationStep(kind: .command(WorktreeCommandSpec(name: "初始化", command: "echo setup")), source: .projectConfig)
            ],
            requiresTrust: true
        )

        coordinator.start(worktree: wt, plan: plan)
        XCTAssertEqual(coordinator.run(for: wt.path)?.phase, .awaitingTrust)
        let beforeCommands = await executor.executedCommands
        XCTAssertTrue(beforeCommands.isEmpty)

        coordinator.approveTrustAndRun(for: wt.path)
        let finished = await waitUntil { coordinator.run(for: wt.path)?.phase == .succeeded }
        XCTAssertTrue(finished)
        let afterCommands = await executor.executedCommands
        XCTAssertEqual(afterCommands, ["echo setup"])
        XCTAssertTrue(trustStore.isTrusted(repoID: repoID, commands: plan.commands))
        XCTAssertTrue(coordinator.run(for: wt.path)?.steps[1].logText.contains("step1-ok") == true)
    }

    // MARK: - 失败不破坏工作树 & 支持从失败步骤重试

    func testFailureAndRetryFailedOnly() async throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let repoID = RepoID(location: .local, root: URL(fileURLWithPath: "/tmp/repo-prep-retry"))
        let trustStore = WorktreeTrustStore(defaults: defaults)
        let executor = MockWorktreeCommandExecutor()
        await executor.setBehavior(.init(chunks: ["cmd1-done\n"], exitCode: 0), for: "step-1")
        await executor.setBehavior(.init(chunks: ["boom\n"], exitCode: 2), for: "step-2")

        let coordinator = WorktreePreparationCoordinator(
            repoID: repoID,
            repoRoot: repoID.root,
            executor: executor,
            trustStore: trustStore
        )
        let wt = makeWorktree(name: "wt-retry")
        let plan = WorktreePreparationPlan(steps: [
            WorktreePreparationStep(kind: .command(WorktreeCommandSpec(name: "第一步", command: "step-1")), source: .projectConfig),
            WorktreePreparationStep(kind: .command(WorktreeCommandSpec(name: "第二步", command: "step-2")), source: .projectConfig)
        ])

        coordinator.start(worktree: wt, plan: plan, autoTrust: true)
        let failed = await waitUntil {
            coordinator.run(for: wt.path)?.phase.isFailed == true
        }
        XCTAssertTrue(failed)
        XCTAssertEqual(coordinator.run(for: wt.path)?.steps[0].status, .succeeded)
        if case .failed = coordinator.run(for: wt.path)?.steps[1].status {} else {
            XCTFail("第二步应当处于 failed 状态")
        }

        // 修复第二步后仅重试失败步骤，第一步不应重复执行。
        await executor.setBehavior(.init(chunks: ["cmd2-fixed\n"], exitCode: 0), for: "step-2")
        coordinator.retry(for: wt.path, failedOnly: true)
        let succeeded = await waitUntil { coordinator.run(for: wt.path)?.phase == .succeeded }
        XCTAssertTrue(succeeded)
        let history = await executor.executedCommands
        XCTAssertEqual(history, ["step-1", "step-2", "step-2"])
        XCTAssertTrue(coordinator.run(for: wt.path)?.steps[1].logText.contains("cmd2-fixed") == true)
    }

    // MARK: - 取消中止

    func testCancelStopsRunningTask() async throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let repoID = RepoID(location: .local, root: URL(fileURLWithPath: "/tmp/repo-prep-cancel"))
        let executor = MockWorktreeCommandExecutor()
        await executor.setBehavior(.init(chunks: ["running...\n"], exitCode: 0, delay: .seconds(5)), for: "long-cmd")

        let coordinator = WorktreePreparationCoordinator(
            repoID: repoID,
            repoRoot: repoID.root,
            executor: executor,
            trustStore: WorktreeTrustStore(defaults: defaults)
        )
        let wt = makeWorktree(name: "wt-cancel")
        let plan = WorktreePreparationPlan(steps: [
            WorktreePreparationStep(kind: .command(WorktreeCommandSpec(name: "长任务", command: "long-cmd")), source: .projectConfig)
        ])

        coordinator.start(worktree: wt, plan: plan, autoTrust: true)
        let started = await waitUntil {
            coordinator.activeRunCount == 1
        }
        XCTAssertTrue(started)

        coordinator.cancel(for: wt.path)
        let cancelled = await waitUntil {
            coordinator.run(for: wt.path)?.phase == .cancelled
        }
        XCTAssertTrue(cancelled)
        XCTAssertEqual(coordinator.run(for: wt.path)?.steps.first?.status, .cancelled)
    }

    // MARK: - 并发上限（每仓最多 2 个）

    func testConcurrencyLimitAtMostTwo() async throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let repoID = RepoID(location: .local, root: URL(fileURLWithPath: "/tmp/repo-prep-limit"))
        let executor = MockWorktreeCommandExecutor()
        await executor.setBehavior(.init(chunks: ["ok\n"], exitCode: 0, delay: .milliseconds(80)), for: "work")

        let coordinator = WorktreePreparationCoordinator(
            repoID: repoID,
            repoRoot: repoID.root,
            executor: executor,
            trustStore: WorktreeTrustStore(defaults: defaults)
        )
        let worktrees = (1...4).map { makeWorktree(name: "wt-\($0)") }
        let plan = WorktreePreparationPlan(steps: [
            WorktreePreparationStep(kind: .command(WorktreeCommandSpec(name: "任务", command: "work")), source: .projectConfig)
        ])

        for wt in worktrees {
            coordinator.start(worktree: wt, plan: plan, autoTrust: true)
        }
        XCTAssertLessThanOrEqual(coordinator.activeRunCount, WorktreePreparationCoordinator.maxConcurrentRuns)

        let allDone = await waitUntil(timeout: .seconds(5)) {
            worktrees.allSatisfy { coordinator.run(for: $0.path)?.phase == .succeeded }
        }
        XCTAssertTrue(allDone)
        let peak = await executor.peakConcurrency
        XCTAssertLessThanOrEqual(peak, 2)
    }

    // MARK: - 日志截断（2000 行 / 256 KiB 保留尾部）

    func testLogTruncationKeepsTailByLinesAndBytes() {
        let lines = (1...2100).map { "line-\($0)" }.joined(separator: "\n") + "\n"
        let byLines = WorktreePreparationCoordinator.appendAndTruncateLog(
            existing: "",
            chunk: lines,
            wasTruncated: false
        )
        XCTAssertTrue(byLines.truncated)
        XCTAssertTrue(byLines.text.hasSuffix("line-2100\n"))
        XCTAssertFalse(byLines.text.contains("line-1\n"))
        let remainingLines = byLines.text.utf8.filter { $0 == 0x0A }.count
        XCTAssertLessThanOrEqual(remainingLines, WorktreePreparationCoordinator.maxLogLinesPerStep)

        // 中文多字节字符按字节裁剪时不产生非法 UTF-8。
        let largeChinese = String(repeating: "日志尾部数据", count: 20_000)
        let byBytes = WorktreePreparationCoordinator.appendAndTruncateLog(
            existing: "",
            chunk: largeChinese,
            wasTruncated: false
        )
        XCTAssertTrue(byBytes.truncated)
        XCTAssertLessThanOrEqual(byBytes.text.utf8.count, WorktreePreparationCoordinator.maxLogBytesPerStep)
        XCTAssertTrue(byBytes.text.hasSuffix("日志尾部数据"))
    }

    // MARK: - Teardown 执行与未信任拦截

    func testTeardownSkipsUntrustedAndRespectsContinueOnError() async throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let repoID = RepoID(location: .local, root: URL(fileURLWithPath: "/tmp/repo-prep-teardown"))
        let executor = MockWorktreeCommandExecutor()
        await executor.setBehavior(.init(chunks: ["warn\n"], exitCode: 1), for: "optional-down")
        await executor.setBehavior(.init(chunks: ["stopped\n"], exitCode: 0), for: "required-down")
        await executor.setBehavior(.init(chunks: ["fatal\n"], exitCode: 3), for: "blocking-down")
        await executor.setBehavior(.init(chunks: ["never\n"], exitCode: 0), for: "after-blocking")

        let coordinator = WorktreePreparationCoordinator(
            repoID: repoID,
            repoRoot: repoID.root,
            executor: executor,
            trustStore: WorktreeTrustStore(defaults: defaults)
        )
        let wt = makeWorktree(name: "wt-teardown")

        // 未信任时绝不执行。
        let untrusted = await coordinator.runTeardown(
            worktree: wt,
            commands: [WorktreeCommandSpec(name: "停止", command: "required-down")],
            trusted: false
        )
        XCTAssertTrue(untrusted.skippedUntrusted)
        XCTAssertFalse(untrusted.succeeded)
        let noneRan = await executor.executedCommands
        XCTAssertTrue(noneRan.isEmpty)

        // continueOnError=true 失败不阻塞；continueOnError=false 失败立即停止。
        let result = await coordinator.runTeardown(
            worktree: wt,
            commands: [
                WorktreeCommandSpec(name: "可选清理", command: "optional-down", continueOnError: true),
                WorktreeCommandSpec(name: "必须清理", command: "required-down", continueOnError: false),
                WorktreeCommandSpec(name: "阻塞失败", command: "blocking-down", continueOnError: false),
                WorktreeCommandSpec(name: "不会执行", command: "after-blocking", continueOnError: false)
            ],
            trusted: true
        )
        XCTAssertFalse(result.skippedUntrusted)
        XCTAssertFalse(result.succeeded)
        XCTAssertEqual(result.results.map(\.command.command), ["optional-down", "required-down", "blocking-down"])
        XCTAssertNotNil(result.failureSummary)
        let phases = await executor.executedPhases
        XCTAssertEqual(phases, [.teardown, .teardown, .teardown])
    }
}
