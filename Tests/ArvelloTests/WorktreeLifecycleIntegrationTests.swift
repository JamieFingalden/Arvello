import XCTest
@testable import Arvello

@MainActor
final class WorktreeLifecycleIntegrationTests: XCTestCase {
    private var folder: URL!
    private var root: URL!
    private var git: GitClient!
    private var app: AppModel!
    private var repository: RepositoryModel!
    private var trackedPaths: [URL] = []

    override func setUp() async throws {
        let rawFolder = FileManager.default.temporaryDirectory
            .appendingPathComponent("arvello-lifecycle-it-\(UUID())")
        let rawRoot = rawFolder.appendingPathComponent("repo")
        // 先创建目录再做符号链接解析，确保 macOS 上 /var 与 /private/var 与 Git 输出一致
        try FileManager.default.createDirectory(at: rawRoot, withIntermediateDirectories: true)
        root = rawRoot.arvelloResolved
        folder = root.deletingLastPathComponent()
        git = try await GitClient.resolve()
        try await run("init", "-q", "-b", "main")
        try await run("config", "user.name", "测试")
        try await run("config", "user.email", "test@example.invalid")
        try await run("commit", "--allow-empty", "-qm", "初始提交")
        app = AppModel()
        repository = RepositoryModel(root: root, git: git, app: app)
        app.repositories = [repository]
        await repository.refresh(loadForgeMetadata: false)
        trackedPaths = []
    }

    override func tearDown() async throws {
        repository.preparation.trustStore.revoke(repoID: repository.id)
        for path in trackedPaths {
            repository.lifecycle.metadataStore.removeMetadata(for: path, in: repository.id)
        }
        repository.stopBackgroundTasks()
        repository = nil
        app = nil
        try? FileManager.default.removeItem(at: folder)
    }

    private func run(_ arguments: String...) async throws {
        try await git.run(arguments, in: root)
    }

    private func addLinkedWorktree(name: String, branch: String, extraCommit: Bool = false) async throws -> Worktree {
        let path = folder.appendingPathComponent(name)
        trackedPaths.append(path)
        try await run("worktree", "add", "-qb", branch, path.path)
        if extraCommit {
            let file = path.appendingPathComponent("\(name).txt")
            try "内容-\(name)".write(to: file, atomically: true, encoding: .utf8)
            try await git.stageAll(in: path)
            try await git.commit(message: "提交 \(name)", in: path)
        }
        await repository.refresh(loadForgeMetadata: false)
        return try XCTUnwrap(repository.worktrees.first { $0.path.isSameLocation(as: path) })
    }

    private func writeWorktreeConfig(_ config: WorktreeEnvConfig) throws {
        let dir = root.appendingPathComponent(".arvello")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let data = try config.encodedJSON()
        try data.write(to: root.appendingPathComponent(WorktreeEnvConfig.relativeConfigPath), options: .atomic)
    }

    func testRepairWorktreesAfterExternalMove() async throws {
        let tree = try await addLinkedWorktree(name: "movable", branch: "feat/movable")
        let moved = folder.appendingPathComponent("moved-external")
        trackedPaths.append(moved)
        try FileManager.default.moveItem(at: tree.path, to: moved)

        await repository.lifecycle.repair(in: repository, paths: [moved])
        XCTAssertTrue(repository.worktrees.contains { $0.path.isSameLocation(as: moved) })
        let repairEntry = app.gitHistory.entries.first { $0.title == "修复工作树" }
        XCTAssertNotNil(repairEntry)
        XCTAssertEqual(repairEntry?.outcome, .success)
    }

    func testArchiveAutoLocksAndUnarchiveUnlocksOnlyArvelloLock() async throws {
        let tree = try await addLinkedWorktree(name: "archivable", branch: "feat/archive")
        await repository.lifecycle.archive(tree, lock: true, in: repository)
        let locked = try XCTUnwrap(repository.worktrees.first { $0.path.isSameLocation(as: tree.path) })
        XCTAssertTrue(locked.isLocked)
        XCTAssertEqual(repository.lifecycle.snapshot(for: tree.path)?.phase, .archived)
        XCTAssertTrue(repository.lifecycle.metadataStore.metadata(for: tree.path, in: repository.id).archivedLockedByArvello)

        await repository.lifecycle.unarchive(locked, in: repository)
        let unlocked = try XCTUnwrap(repository.worktrees.first { $0.path.isSameLocation(as: tree.path) })
        XCTAssertFalse(unlocked.isLocked)
        XCTAssertFalse(repository.lifecycle.metadataStore.metadata(for: tree.path, in: repository.id).isArchived)

        // 若用户在归档前已手动锁定，取消归档不应解除用户自己的锁
        let manual = try await addLinkedWorktree(name: "manual-lock", branch: "feat/manual-lock")
        await repository.setLock(true, on: manual, reason: "用户手动锁定")
        let manualLocked = try XCTUnwrap(repository.worktrees.first { $0.path.isSameLocation(as: manual.path) })
        await repository.lifecycle.archive(manualLocked, lock: true, in: repository)
        XCTAssertFalse(repository.lifecycle.metadataStore.metadata(for: manual.path, in: repository.id).archivedLockedByArvello)
        await repository.lifecycle.unarchive(manualLocked, in: repository)
        let stillLocked = try XCTUnwrap(repository.worktrees.first { $0.path.isSameLocation(as: manual.path) })
        XCTAssertTrue(stillLocked.isLocked)
        XCTAssertEqual(stillLocked.lockReason, "用户手动锁定")
    }

    func testBatchReclaimKeepsFailedDraftAndSupportsSameSessionBranchRecovery() async throws {
        // 创建一个已合并到 main 的工作树
        let merged = try await addLinkedWorktree(name: "merged-wt", branch: "feat/merged", extraCommit: true)
        try await run("merge", "--no-ff", "-qm", "合并 feat/merged", "feat/merged")
        // 创建一个已锁定工作树（回收必须失败并保留提交草稿）
        let locked = try await addLinkedWorktree(name: "locked-wt", branch: "feat/locked")
        await repository.setLock(true, on: locked, reason: "保护中")
        await repository.refresh(loadForgeMetadata: false)
        let refreshedLocked = try XCTUnwrap(repository.worktrees.first { $0.path.isSameLocation(as: locked.path) })
        let lockedModel = try XCTUnwrap(repository.worktreeModel(for: locked.path))
        lockedModel.commitMessage = "不能丢失的草稿"

        let plans = try await repository.lifecycle.reclaimPlans(for: [merged, refreshedLocked], in: repository)
        let mergedPlan = try XCTUnwrap(plans.first { $0.worktree.path.isSameLocation(as: merged.path) })
        let lockedPlan = try XCTUnwrap(plans.first { $0.worktree.path.isSameLocation(as: locked.path) })
        XCTAssertEqual(mergedPlan.branchPlan?.state, .merged)

        let results = await repository.lifecycle.executeReclaim([
            WorktreeReclaimRequest(plan: mergedPlan, deleteBranch: true),
            WorktreeReclaimRequest(plan: lockedPlan, deleteBranch: false)
        ], in: repository)

        XCTAssertEqual(results.count, 2)
        XCTAssertTrue(results[0].success, results[0].message)
        XCTAssertFalse(results[1].success)

        // 失败的工作树保留模型和提交草稿
        XCTAssertTrue(repository.worktreeModel(for: locked.path) === lockedModel)
        XCTAssertEqual(lockedModel.commitMessage, "不能丢失的草稿")

        // 成功删除的已合并分支支持同会话恢复
        let entry = try XCTUnwrap(app.gitHistory.entries.first { $0.recovery?.name == "feat/merged" })
        XCTAssertTrue(repository.canRecover(entry))
        let recoveryResult = await repository.recoverBranch(entry)
        XCTAssertTrue(recoveryResult.success, recoveryResult.message)
        let branches = try await git.branches(in: root)
        XCTAssertTrue(branches.contains { $0.name == "feat/merged" })
    }

    func testTeardownProtectionOnUntrustedAndFailingCommand() async throws {
        let tree = try await addLinkedWorktree(name: "teardown-wt", branch: "feat/teardown")
        let model = try XCTUnwrap(repository.worktreeModel(for: tree.path))
        model.commitMessage = "teardown 失败时保留"

        try writeWorktreeConfig(WorktreeEnvConfig(
            teardownCommands: [WorktreeCommandSpec(name: "模拟失败", command: "exit 1", timeoutSeconds: 30)]
        ))

        let plans = try await repository.lifecycle.reclaimPlans(for: [tree], in: repository)
        let plan = try XCTUnwrap(plans.first)
        XCTAssertFalse(plan.teardownTrusted)
        XCTAssertEqual(plan.teardownCommands.count, 1)

        // 1. 未信任 teardown 命令时中止删除且不删目录
        let untrustedResult = await repository.lifecycle.executeReclaim([
            WorktreeReclaimRequest(plan: plan, runTeardown: true, skipTeardownOnFailure: false, trustTeardownCommands: false)
        ], in: repository)
        XCTAssertFalse(untrustedResult[0].success)
        XCTAssertTrue(FileManager.default.fileExists(atPath: tree.path.path))
        XCTAssertEqual(model.commitMessage, "teardown 失败时保留")

        // 2. 信任但命令失败时默认中止删除且保留草稿
        let failedResult = await repository.lifecycle.executeReclaim([
            WorktreeReclaimRequest(plan: plan, runTeardown: true, skipTeardownOnFailure: false, trustTeardownCommands: true)
        ], in: repository)
        XCTAssertFalse(failedResult[0].success)
        XCTAssertTrue(FileManager.default.fileExists(atPath: tree.path.path))
        XCTAssertTrue(repository.worktreeModel(for: tree.path) === model)
        XCTAssertEqual(model.commitMessage, "teardown 失败时保留")

        // 3. 显式跳过失败钩子时允许继续移除
        let skippedResult = await repository.lifecycle.executeReclaim([
            WorktreeReclaimRequest(plan: plan, runTeardown: true, skipTeardownOnFailure: true, trustTeardownCommands: true)
        ], in: repository)
        XCTAssertTrue(skippedResult[0].success, skippedResult[0].message)
        XCTAssertFalse(FileManager.default.fileExists(atPath: tree.path.path))
    }

    func testBatchReclaimMultipleOrphanedWorktrees() async throws {
        let orphanA = try await addLinkedWorktree(name: "orphan-a", branch: "feat/orphan-a")
        let orphanB = try await addLinkedWorktree(name: "orphan-b", branch: "feat/orphan-b")
        repository.lifecycle.metadataStore.setNote("备注A", for: orphanA.path, in: repository.id)
        repository.lifecycle.metadataStore.setNote("备注B", for: orphanB.path, in: repository.id)

        try FileManager.default.removeItem(at: orphanA.path)
        try FileManager.default.removeItem(at: orphanB.path)
        await repository.refresh(loadForgeMetadata: false)

        let prunedA = try XCTUnwrap(repository.worktrees.first { $0.path.isSameLocation(as: orphanA.path) })
        let prunedB = try XCTUnwrap(repository.worktrees.first { $0.path.isSameLocation(as: orphanB.path) })
        XCTAssertTrue(prunedA.isPrunable)
        XCTAssertTrue(prunedB.isPrunable)

        let plans = try await repository.lifecycle.reclaimPlans(for: [prunedA, prunedB], in: repository)
        XCTAssertEqual(plans.count, 2)
        XCTAssertEqual(plans[0].snapshot.phase, .orphaned)
        XCTAssertEqual(plans[1].snapshot.phase, .orphaned)

        let results = await repository.lifecycle.executeReclaim([
            WorktreeReclaimRequest(plan: plans[0]),
            WorktreeReclaimRequest(plan: plans[1])
        ], in: repository)
        XCTAssertEqual(results.count, 2)
        XCTAssertTrue(results[0].success, results[0].message)
        XCTAssertTrue(results[1].success, results[1].message)
        XCTAssertFalse(repository.worktrees.contains {
            $0.path.isSameLocation(as: orphanA.path) || $0.path.isSameLocation(as: orphanB.path)
        })
        XCTAssertNil(repository.lifecycle.metadataStore.metadata(for: orphanA.path, in: repository.id).note)
        XCTAssertNil(repository.lifecycle.metadataStore.metadata(for: orphanB.path, in: repository.id).note)
    }
}
