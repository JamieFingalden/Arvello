import XCTest
@testable import Arvello

final class UpstreamSelectionTests: XCTestCase {
    @MainActor
    func testSetsSwitchesAndUnsetsUpstream() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("arvello-upstream-\(UUID().uuidString)")
        let root = directory.appendingPathComponent("repo")
        let origin = directory.appendingPathComponent("origin.git")
        let backup = directory.appendingPathComponent("backup.git")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let git = try await GitClient.resolve()
        try await git.run(["init", "-q", "-b", "main"], in: root)
        try await git.run(["config", "user.name", "测试"], in: root)
        try await git.run(["config", "user.email", "t@example.invalid"], in: root)

        let tree = try await git.run(["write-tree"], in: root).trimmingCharacters(in: .whitespacesAndNewlines)
        let base = try await Self.makeCommit("共同起点", tree: tree, git: git, in: root)
        let local = try await Self.makeCommit("仅本地", tree: tree, parent: base, git: git, in: root)
        let remote = try await Self.makeCommit("仅备份远端", tree: tree, parent: base, git: git, in: root)
        let release = try await Self.makeCommit("备份远端后续提交", tree: tree, parent: remote, git: git, in: root)
        try await git.run(["update-ref", "refs/heads/main", local], in: root)
        try await git.run(["update-ref", "refs/heads/stack/base", base], in: root)
        try await Self.seedRemote(origin, name: "origin", branch: "main", oid: local, git: git, root: root)
        try await Self.seedRemote(backup, name: "backup", branch: "release/demo", oid: release, git: git, root: root)
        try await git.fetch(in: root)

        let history = GitOperationHistory()
        let client = git.recording(history, repository: RepoID(location: .local, root: root), session: UUID())
        let repository = RepositoryModel(root: root, git: client, app: nil)
        await repository.refresh(loadForgeMetadata: false)
        let worktree = try XCTUnwrap(repository.worktrees.first)
        let model = try XCTUnwrap(repository.worktreeModel(for: worktree.path))
        XCTAssertTrue(model.canChangeUpstream)
        XCTAssertNil(model.status.upstream)

        let didSet = await model.setUpstream("origin/main")
        XCTAssertTrue(didSet)
        try await assertUpstream("origin/main", ahead: 0, behind: 0, model: model, repository: repository)

        let didSwitch = await model.setUpstream("backup/release/demo")
        XCTAssertTrue(didSwitch)
        try await assertUpstream("backup/release/demo", ahead: 1, behind: 2, model: model, repository: repository)

        let localBranch = try XCTUnwrap(repository.branches.first { $0.name == "stack/base" })
        let localTarget = UpstreamBranch(local: localBranch)
        let didSetLocal = await model.setUpstream(localTarget.ref)
        XCTAssertTrue(didSetLocal)
        XCTAssertTrue(localTarget.matches(model.upstreamSelectionName))
        try await assertUpstream("stack/base", ahead: 1, behind: 0, model: model, repository: repository)

        let didUnset = await model.unsetUpstream()
        XCTAssertTrue(didUnset)
        XCTAssertNil(model.status.upstream)
        XCTAssertEqual(model.status.ahead, 0)
        XCTAssertEqual(model.status.behind, 0)
        let branch = try XCTUnwrap(repository.branches.first { $0.name == "main" })
        XCTAssertNil(branch.upstream)
        XCTAssertEqual(branch.ahead, 0)
        XCTAssertEqual(branch.behind, 0)
        let hasUpstream = await git.succeeds(["rev-parse", "--verify", "@{upstream}"], in: root)
        let hasRemote = await git.succeeds(["config", "--get", "branch.main.remote"], in: root)
        let hasMergeRef = await git.succeeds(["config", "--get", "branch.main.merge"], in: root)
        XCTAssertFalse(hasUpstream)
        XCTAssertFalse(hasRemote)
        XCTAssertFalse(hasMergeRef)
        XCTAssertEqual(history.entries.map(\.title), ["取消上游分支", "设置上游分支", "设置上游分支", "设置上游分支"])
        XCTAssertTrue(history.entries.allSatisfy { $0.outcome == .success })
    }

    func testHistoryTitles() {
        XCTAssertEqual(GitOperationHistory.title(for: ["branch", "--set-upstream-to=origin/main", "--", "main"]),
                       "设置上游分支")
        XCTAssertEqual(GitOperationHistory.title(for: ["branch", "--set-upstream-to", "origin/main", "--", "main"]),
                       "设置上游分支")
        XCTAssertEqual(GitOperationHistory.title(for: ["branch", "--unset-upstream", "--", "main"]),
                       "取消上游分支")
    }

    private static func makeCommit(
        _ subject: String, tree: String, parent: String? = nil, git: GitClient, in directory: URL
    ) async throws -> String {
        var arguments = ["commit-tree", tree, "-m", subject]
        if let parent { arguments += ["-p", parent] }
        return try await git.run(arguments, in: directory).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func seedRemote(
        _ directory: URL, name: String, branch: String, oid: String, git: GitClient, root: URL
    ) async throws {
        try await git.run(["init", "--bare", "-q", directory.path], in: root)
        try await git.run(["--git-dir=\(directory.path)", "fetch", "--no-tags", root.path,
                           "\(oid):refs/heads/\(branch)"], in: root)
        try await git.run(["remote", "add", name, directory.path], in: root)
    }

    @MainActor
    private func assertUpstream(
        _ expected: String, ahead: Int, behind: Int, model: WorktreeModel, repository: RepositoryModel,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        XCTAssertEqual(model.status.upstream, expected, file: file, line: line)
        XCTAssertEqual(model.status.ahead, ahead, file: file, line: line)
        XCTAssertEqual(model.status.behind, behind, file: file, line: line)
        let upstream = try await model.git.run(["rev-parse", "--abbrev-ref", "@{upstream}"], in: model.path)
        XCTAssertEqual(upstream.trimmingCharacters(in: .whitespacesAndNewlines), expected, file: file, line: line)
        let branch = try XCTUnwrap(repository.branches.first { $0.name == model.worktree.branch }, file: file, line: line)
        XCTAssertEqual(branch.upstream, expected, file: file, line: line)
        XCTAssertEqual(branch.ahead, ahead, file: file, line: line)
        XCTAssertEqual(branch.behind, behind, file: file, line: line)
    }
}
