import XCTest
@testable import Arvello

@MainActor
final class ContextRestoreTests: XCTestCase {
    private let suite = "arvello-context-\(UUID())"
    private var defaults: UserDefaults!
    private var root: URL!
    private var git: GitClient!

    override func setUp() async throws {
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        root = FileManager.default.temporaryDirectory.appendingPathComponent(suite).arvelloResolved
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        git = try await GitClient.resolve()
        try await git.run(["init", "-qb", "main"], in: root)
        try await git.run(["config", "user.email", "test@example.invalid"], in: root)
        try await git.run(["config", "user.name", "测试"], in: root)
        try await git.run(["commit", "--allow-empty", "-qm", "初始"], in: root)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
        try FileManager.default.removeItem(at: root)
    }

    private func reopen() async throws -> (AppModel, WorktreeModel) {
        let app = AppModel(navigation: AppNavigationState(defaults: defaults))
        let repo = RepositoryModel(root: root, git: git, app: app)
        app.repositories = [repo]
        await repo.refresh(loadForgeMetadata: false)
        let path = try XCTUnwrap(repo.worktrees.first?.path)
        let model = try XCTUnwrap(repo.worktreeModel(for: path))
        await model.refreshChanges()
        return (app, model)
    }

    func testRestoresTreeContextButNeverReusesRemovedFileOrClearedDraft() async throws {
        for name in ["a", "b"] {
            try "文本".write(to: root.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        try await git.stageAll(in: root)
        let (app, model) = try await reopen()
        model.tab = .history
        model.logQuery.text = "初始"
        model.logQuery.authors = ["test@example.invalid"]
        model.selectedPath = "b"
        model.commitMessage = "保留中文草稿"
        app.repositories = []
        let (other, restored) = try await reopen()
        XCTAssertEqual(restored.tab, .history)
        XCTAssertEqual(restored.logQuery, model.logQuery)
        XCTAssertEqual(restored.selectedPath, "b")
        XCTAssertEqual(restored.diffSide, .staged)
        XCTAssertEqual(restored.commitMessage, "保留中文草稿")
        await restored.commit()
        XCTAssertEqual(restored.commitMessage, "")
        other.repositories = []
        let (_, third) = try await reopen()
        XCTAssertEqual(third.commitMessage, "")
        XCTAssertNil(third.pendingDraft)
        XCTAssertNil(third.selectedPath)
    }

    func testBranchIsolationAndChangedHeadRequiresOptIn() async throws {
        let (app, model) = try await reopen()
        model.commitMessage = "主分支"
        try await git.run(["switch", "-qc", "other"], in: root)
        await app.repositories[0].refresh(loadForgeMetadata: false)
        XCTAssertEqual(model.commitMessage, "")
        model.commitMessage = "另一分支"
        try await git.run(["switch", "-q", "main"], in: root)
        await app.repositories[0].refresh(loadForgeMetadata: false)
        XCTAssertEqual(model.commitMessage, "主分支")
        app.repositories = []
        try await git.run(["commit", "--allow-empty", "-qm", "外部提交"], in: root)
        let (_, next) = try await reopen()
        XCTAssertEqual(next.commitMessage, "")
        XCTAssertEqual(next.pendingDraft, "主分支")
        next.resolvePendingDraft(restore: true)
        XCTAssertEqual(next.commitMessage, "主分支")
        XCTAssertNil(next.pendingDraft)
    }

    func testSamePathOnDifferentServersDoesNotShareDraft() throws {
        let app = AppModel(navigation: AppNavigationState(defaults: defaults))
        let tree = Worktree(path: root, head: "a", branch: "main", isBare: false, isDetached: false,
                            lockReason: nil, prunableReason: nil)
        func make(_ server: RemoteServer) -> WorktreeModel {
            let repo = RepositoryModel(root: root, git: git, app: app, server: server)
            return WorktreeModel(worktree: tree, repository: repo, git: git, app: app)
        }
        let server = RemoteServer(host: "first.invalid")
        make(server).commitMessage = "一号草稿"
        XCTAssertEqual(make(RemoteServer(host: "second.invalid")).commitMessage, "")
        XCTAssertEqual(make(server).commitMessage, "一号草稿")
    }

    func testReviewProgressAndDraftIsolation() throws {
        let nav = AppNavigationState(defaults: defaults)
        let first = nav.context(["评审", "a", "1"]) as LocalContext<ReviewSession.Progress>
        let session = ReviewSession()
        session.attach(first)
        session.value.tab = .code
        session.value.file = "main.swift"
        session.value.comment = "总体意见"
        session.value.replies["thread"] = "待回复"
        let file = try XCTUnwrap(DiffParser.parse("diff --git a/x b/x\n--- a/x\n+++ b/x\n@@ -1 +1 @@\n-a\n+b\n").first)
        let line = try XCTUnwrap(file.hunks.first?.lines.last)
        let location = try XCTUnwrap(ReviewLocation(file: file, line: line, isOldSide: false))
        session.open(location: location, head: "old", body: "")
        session.body = "行内意见"
        let next = ReviewSession()
        next.attach(first)
        XCTAssertEqual(next.value, session.value)
        XCTAssertFalse(next.value.drafts[0].canPost(head: "new"))
        next.open(location: location, head: "new", body: "")
        XCTAssertEqual(next.body, "")
        next.open(location: location, head: "old", body: "")
        XCTAssertEqual(next.body, "行内意见")
        next.body = ""
        XCTAssertTrue(first.read()?.drafts.isEmpty == true)
        next.attach(nav.context(["评审", "b", "1"]))
        XCTAssertEqual(next.value, .init())
    }
}
