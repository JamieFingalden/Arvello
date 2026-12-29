import AppKit
import XCTest
@testable import Arvello

@MainActor
final class LocalCleanupTests: XCTestCase {
    private var folder: URL!
    private var root: URL!
    private var git: GitClient!
    private var repository: RepositoryModel!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("arvello-cleanup-\(UUID())").arvelloResolved
        root = folder.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        git = try await GitClient.resolve()
        try await run("init", "-q", "-b", "main")
        try await run("config", "user.name", "测试")
        try await run("config", "user.email", "test@example.invalid")
        try await run("commit", "--allow-empty", "-qm", "初始")
        repository = RepositoryModel(root: root, git: git, app: nil)
    }

    override func tearDown() async throws {
        repository = nil
        try FileManager.default.removeItem(at: folder)
    }

    private func run(_ arguments: String...) async throws {
        try await git.run(arguments, in: root)
    }

    private func gone(_ name: String) async throws {
        try await run("branch", name)
        try await run("config", "branch.\(name).remote", ".")
        try await run("config", "branch.\(name).merge", "refs/heads/missing")
    }

    private func linked(locked: Bool = false) async throws -> Worktree {
        let path = folder.appendingPathComponent("linked")
        try await run("worktree", "add", "-qb", "linked", path.path)
        if locked { try await run("worktree", "lock", path.path) }
        await repository.refresh(loadForgeMetadata: false)
        return try XCTUnwrap(repository.worktrees.first { !$0.isPrimary })
    }

    func testHistoryRestoresDeletedBranchOnlyInOriginalSessionAndNeverOverwrites() async throws {
        let app = AppModel()
        repository = RepositoryModel(root: root, git: git, app: app)
        app.repositories = [repository]
        try await gone("recover")
        let plans = try await repository.cleanupPlans()
        let result = await repository.cleanup(plans)
        XCTAssertTrue(result.first?.success == true)
        let entry = try XCTUnwrap(app.gitHistory.entries.first { $0.recovery?.name == "recover" })
        XCTAssertEqual(entry.outcome, .success)
        XCTAssertTrue(repository.canRecover(entry))
        let other = RepositoryModel(root: root, git: git, app: app)
        XCTAssertFalse(other.canRecover(entry))
        try await run("commit", "--allow-empty", "-qm", "另一提交")
        try await run("branch", "recover")
        let collision = await repository.recoverBranch(entry)
        XCTAssertFalse(collision.success)
        let before = try await git.branches(in: root)
        XCTAssertNotEqual(before.first { $0.name == "recover" }?.oid, entry.recovery?.oid)
        XCTAssertTrue(app.gitHistory.entries.contains { if case .failure = $0.outcome { true } else { false } })
        try await run("branch", "-d", "recover")
        let recovered = await repository.recoverBranch(entry)
        XCTAssertTrue(recovered.success)
        let restored = try await git.branches(in: root)
        XCTAssertEqual(restored.first { $0.name == "recover" }?.oid, entry.recovery?.oid)
        XCTAssertFalse(repository.canRecover(entry))
        XCTAssertEqual(app.gitHistory.entries.first?.title, "恢复本地分支")
    }

    func testHistoryBoundKeepsRunningCommandsAndReleasesExpiredRecovery() {
        let history = GitOperationHistory()
        let session = UUID()
        let first = GitOperationHistory.Entry(repository: repository.id, session: session, directory: root, title: "提交")
        history.begin(first)
        for _ in 0..<105 {
            let entry = GitOperationHistory.Entry(repository: repository.id, session: session, directory: root, title: "抓取")
            history.begin(entry)
            history.finish(entry.id, outcome: .success)
        }
        XCTAssertEqual(history.entries.count, 100)
        XCTAssertEqual(history.entries.last?.id, first.id)
        history.finish(first.id, outcome: .cancelled)
        XCTAssertEqual(history.entries.last?.outcome, .cancelled)
    }

    func testHistoryOmitsReadCommandsAndSensitiveArguments() async throws {
        let app = AppModel()
        let client = git.recording(app.gitHistory, repository: repository.id, session: UUID())
        _ = try await client.worktrees(in: root)
        _ = try await client.branches(in: root)
        _ = await client.tags(in: root)
        XCTAssertTrue(app.gitHistory.entries.isEmpty)
        try await client.run(["commit", "--allow-empty", "-m", "敏感正文"], in: root)
        let entry = try XCTUnwrap(app.gitHistory.entries.first)
        XCTAssertEqual(entry.title, "提交")
        XCTAssertFalse(String(describing: entry).contains("敏感正文"))
        XCTAssertNil(entry.recovery)
        XCTAssertEqual(app.gitHistory.entries.count, 1)
    }

    func testDiscardDoesNotDefaultToDestructiveButton() {
        let alert = NSAlert()
        alert.configureDiscardConfirmation()
        XCTAssertEqual(alert.buttons.first?.keyEquivalent, "\r")
        XCTAssertEqual(alert.buttons.last?.keyEquivalent, "")
        XCTAssertTrue(alert.buttons.last?.hasDestructiveAction == true)
    }

    func testCleanupRequiresMergedTipAndKnownTarget() async throws {
        try await gone("safe")
        try await run("switch", "-qc", "feature")
        try await run("commit", "--allow-empty", "-qm", "独有")
        try await gone("unique")
        try await run("switch", "-q", "main")
        let plans = try await repository.cleanupPlans()
        XCTAssertEqual(plans.first { $0.name == "unique" }?.state, .unmerged)
        XCTAssertEqual(plans.first { $0.name == "safe" }?.state, .merged)
        let result = await repository.cleanup(plans)
        XCTAssertEqual(result.filter(\.success).map(\.name), ["safe"])
        let remaining = try await git.branches(in: root)
        XCTAssertTrue(remaining.contains { $0.name == "unique" })
        XCTAssertFalse(remaining.contains { $0.name == "safe" })
        try await run("branch", "-m", "trunk")
        let unknown = try await repository.cleanupPlans()
        XCTAssertEqual(unknown.first?.state, .unknown)
    }

    func testRejectsMovedTipRestoredUpstreamAndNewCheckout() async throws {
        for name in ["moved", "upstream", "busy"] { try await gone(name) }
        try await run("commit", "--allow-empty", "-qm", "新目标")
        let plans = try await repository.cleanupPlans()
        XCTAssertEqual(plans.count, 3)
        try await run("branch", "-f", "moved", "main")
        try await run("config", "branch.upstream.merge", "refs/heads/main")
        try await run("worktree", "add", "-q", folder.appendingPathComponent("other").path, "busy")
        let results = await repository.cleanup(plans)
        XCTAssertEqual(results.filter(\.success).count, 0)
        let names = try await git.branches(in: root).map(\.name)
        XCTAssertEqual(Set(names), ["main", "moved", "busy", "upstream"])
    }

    func testRemovalFailurePreservesModelAndDraft() async throws {
        let tree = try await linked(locked: true)
        let model = try XCTUnwrap(repository.worktreeModel(for: tree.path))
        model.commitMessage = "不可丢失"
        let result = await repository.removeWorktree(tree, force: false, plan: nil)
        XCTAssertFalse(result.success)
        XCTAssertTrue(repository.worktreeModel(for: tree.path) === model)
        XCTAssertEqual(repository.worktreeModel(for: tree.path)?.commitMessage, "不可丢失")
    }

    func testAttachedDeletionRevalidatesBothReferences() async throws {
        let tree = try await linked()
        let preview = try await repository.cleanupPlans(removing: tree)
        let plan = try XCTUnwrap(preview.first)
        XCTAssertEqual(plan.state, .merged)
        try await run("commit", "--allow-empty", "-qm", "移动目标")
        let stale = await repository.removeWorktree(tree, force: false, plan: plan)
        XCTAssertFalse(stale.success)
        XCTAssertTrue(FileManager.default.fileExists(atPath: tree.path.path))
        let updated = try await repository.cleanupPlans(removing: tree)
        let result = await repository.removeWorktree(tree, force: false, plan: try XCTUnwrap(updated.first))
        XCTAssertTrue(result.success, result.message)
        let branches = try await git.branches(in: root)
        XCTAssertFalse(branches.contains { $0.name == "linked" })
        XCTAssertNil(repository.worktreeModel(for: tree.path))
    }

    func testChangedCheckoutCannotBeRemovedEvenWithForce() async throws {
        let tree = try await linked()
        try await git.run(["switch", "-qc", "replacement"], in: tree.path)
        let result = await repository.removeWorktree(tree, force: true, plan: nil)
        XCTAssertFalse(result.success)
        XCTAssertTrue(FileManager.default.fileExists(atPath: tree.path.path))
    }

    func testDirtyRemovalKeepsDraftAndPrimaryIsProtected() async throws {
        let tree = try await linked()
        let model = try XCTUnwrap(repository.worktreeModel(for: tree.path))
        model.commitMessage = "待提交"
        let file = tree.path.appendingPathComponent("未提交.txt")
        try "内容".write(to: file, atomically: true, encoding: .utf8)
        let outcome = await repository.removeWorktree(tree, force: false, plan: nil)
        XCTAssertFalse(outcome.success)
        XCTAssertTrue(repository.worktreeModel(for: tree.path) === model)
        XCTAssertEqual(model.commitMessage, "待提交")
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        let primary = try XCTUnwrap(repository.worktrees.first)
        let protected = await repository.removeWorktree(primary, force: true, plan: nil)
        XCTAssertFalse(protected.success)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.path))
    }

    func testSquashedBranchAndDefaultAreProtected() async throws {
        try await run("switch", "-qc", "feature")
        try "内容".write(to: root.appendingPathComponent("file"), atomically: true, encoding: .utf8)
        try await git.stageAll(in: root)
        try await git.commit(message: "独立提交", in: root)
        try await gone("squashed")
        try await run("switch", "-q", "main")
        try await run("merge", "--squash", "feature")
        try await git.commit(message: "压缩合并", in: root)
        try await run("config", "branch.main.remote", ".")
        try await run("config", "branch.main.merge", "refs/heads/missing")
        try await run("switch", "-qc", "other")
        let plans = try await repository.cleanupPlans()
        XCTAssertEqual(plans.first { $0.name == "squashed" }?.state, .unmerged)
        XCTAssertEqual(plans.first { $0.name == "main" }?.state, .protected)
    }

    func testGitRefusalAfterRemovalKeepsBranchAndReportsPartialSuccess() async throws {
        try await run("branch", "behind")
        try await run("commit", "--allow-empty", "-qm", "领先上游")
        let tree = try await linked()
        try await run("branch", "--set-upstream-to=behind", "linked")
        let plans = try await repository.cleanupPlans(removing: tree)
        let plan = try XCTUnwrap(plans.first)
        XCTAssertEqual(plan.state, .merged)
        let result = await repository.removeWorktree(tree, force: false, plan: plan)
        XCTAssertFalse(result.success)
        XCTAssertTrue(result.message.contains("工作树已移除"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: tree.path.path))
        let remaining = try await git.branches(in: root)
        XCTAssertEqual(remaining.first { $0.name == "linked" }?.oid, tree.head)
    }
}
