import XCTest
@testable import Arvello

@MainActor
final class RemoteWorktreeTests: XCTestCase {
    func testPollingTaskIgnoresOverlappingRunsAndCanRestart() async {
        let polling = PollingTask()
        var runs = 0
        await polling.runIfIdle {
            runs += 1
            await polling.runIfIdle { runs += 10 }
        }
        XCTAssertEqual(runs, 1)
        polling.start(interval: .seconds(60), immediately: true) { runs += 10 }
        polling.stop()
        polling.start(interval: .seconds(60), immediately: true) { runs += 1 }
        polling.start(interval: .seconds(60), immediately: true) { runs += 10 }
        for _ in 0..<100 where runs < 2 { await Task.yield() }
        polling.stop()
        XCTAssertEqual(runs, 2)
    }

    func testRepositoryRefreshLimitAndCancellation() async throws {
        let git = try await GitClient.resolve()
        let items = (0..<10).map { RepositoryModel(root: URL(fileURLWithPath: "/tmp/队列\($0)"), git: git, app: nil) }
        var count = 0
        var peak = 0
        var calls = 0
        await RepositoryRefreshScheduler.refreshRepositories(items) { _ in
            count += 1
            calls += 1
            peak = max(count, peak)
            try? await Task.sleep(for: .milliseconds(15))
            count -= 1
        }
        XCTAssertEqual(calls, 10)
        XCTAssertEqual(peak, 3)
        let task = Task {
            await RepositoryRefreshScheduler.refreshRepositories(items) { _ in calls += 1 }
        }
        task.cancel()
        await task.value
        XCTAssertEqual(calls, 10)
    }

    func testRemoteReadFailurePreservesOriginAndDraft() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("arvello-origin-\(UUID())").arvelloResolved
        let root = directory.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let local = try await GitClient.resolve()
        try await local.run(["init", "-qb", "main"], in: root)
        try await local.run(["remote", "add", "origin", "https://github.com/example/Arvello.git"], in: root)
        try await local.run(["remote", "set-url", "--push", "origin", "ssh://write.invalid/other/repo"], in: root)
        let executable = directory.appendingPathComponent("fake-ssh")
        try """
        #!/bin/sh
        for argument in "$@"; do script=$argument; done
        if [ -e "$(dirname "$0")/offline" ]; then
            case "$script" in *"'remote'"*) exit 255 ;; esac
        fi
        exec /bin/sh -c "$script"
        """.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let server = RemoteServer(host: "test.invalid")
        let git = GitClient(transport: SSHTransport(sshExecutable: executable, server: server))
        let suite = "arvello-origin-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let app = AppModel(navigation: AppNavigationState(defaults: defaults))
        let repo = RepositoryModel(root: root, git: git, app: app, server: server)
        app.remoteRepositories = [repo]
        await repo.refresh(loadForgeMetadata: false)
        XCTAssertEqual(repo.origin?.hostWithPort, "github.com")
        let path = try XCTUnwrap(repo.worktrees.first?.path)
        XCTAssertTrue(path.isSameLocation(as: root))
        let tree = try XCTUnwrap(repo.worktreeModel(for: path))
        tree.commitMessage = "断连前的草稿"
        try Data().write(to: directory.appendingPathComponent("offline"))
        await repo.refresh(loadForgeMetadata: false)
        XCTAssertTrue(repo.hasOrigin)
        XCTAssertEqual(repo.origin?.hostWithPort, "github.com")
        XCTAssertEqual(tree.commitMessage, "断连前的草稿")
        XCTAssertEqual(app.failures.count, 1)
    }

    func testRemoteRefreshCountsAndOperationPriority() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("arvello '测试'-\(UUID())").arvelloResolved
        let root = directory.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let local = try await GitClient.resolve()
        try await local.run(["init", "-q", "-b", "base"], in: root)
        try await local.run(["-c", "user.name=测试", "-c", "user.email=test@example.invalid",
                             "commit", "--allow-empty", "-qm", "初始提交"], in: root)
        try await local.run(["worktree", "add", "-qb", "other", directory.appendingPathComponent("two").path], in: root)

        let calls = directory.appendingPathComponent("calls")
        let executable = directory.appendingPathComponent("fake-ssh")
        try """
        #!/bin/sh
        for argument in "$@"; do script=$argument; done
        printf '%s\\n' "$script" >> "$(dirname "$0")/calls"
        exec /bin/sh -c "$script"
        """.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let server = RemoteServer(host: "test.example.invalid")
        let git = GitClient(transport: SSHTransport(sshExecutable: executable, server: server))
        let repository = RepositoryModel(root: root, git: git, app: nil, server: server)
        for hasMain in [false, true] {
            if hasMain { try await local.run(["branch", "main"], in: root) }
            for _ in 0..<2 {
                try Data().write(to: calls)
                await repository.refresh(loadForgeMetadata: false)
                XCTAssertEqual(repository.defaultBranch, hasMain ? "main" : nil)
                XCTAssertEqual(repository.worktrees.count, 2)
                for tree in repository.worktrees {
                    XCTAssertEqual(repository.worktreeModel(for: tree.path)?.hasValidStatus, true)
                }
                let lines = try String(contentsOf: calls, encoding: .utf8).split(separator: "\n")
                print("远程刷新，存在 main 分支 \(hasMain)，模拟 SSH 调用 \(lines.count) 次")
                XCTAssertLessThanOrEqual(lines.count, 11)
                XCTAssertEqual(lines.filter { $0.contains("BISECT_LOG") }.count, 2)
                XCTAssertFalse(lines.contains { $0.contains("'show-ref'") || $0.contains("'--show-current'") })
            }
        }
        try await local.run(["update-ref", "refs/remotes/origin/trunk", "HEAD"], in: root)
        try await local.run(["symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/trunk"], in: root)
        await repository.refresh(loadForgeMetadata: false)
        XCTAssertEqual(repository.defaultBranch, "trunk")
        for name in ["MERGE_HEAD", "rebase-merge"] {
            try Data().write(to: root.appendingPathComponent(".git/\(name)"))
        }
        let state = try await git.status(in: root)
        XCTAssertEqual(state.operation, .rebase)
        try FileManager.default.removeItem(at: root.appendingPathComponent(".git/rebase-merge"))
        let merge = try await git.status(in: root)
        XCTAssertEqual(merge.operation, .merge)
    }

    func testRefreshDiscoversAnotherWorktreeOnTheSameBranch() async throws {
        let directory = URL(fileURLWithPath: "/private/tmp")
            .appendingPathComponent("arvello-remote-worktrees-\(UUID())")
        let root = directory.appendingPathComponent("repo")
        let secondPath = directory.appendingPathComponent("second")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let localGit = GitClient(executable: URL(fileURLWithPath: "/usr/bin/git"), environment: [:])
        try await localGit.run(["init", "-q", "-b", "fix/fgj"], in: root)
        try await localGit.run(["-c", "user.name=测试", "-c", "user.email=test@example.invalid",
                                "commit", "--allow-empty", "-qm", "初始提交"], in: root)

        // 用本地 shell 执行 SSH 脚本，验证远程传输流程，不连接真实服务器。
        let executable = directory.appendingPathComponent("fake-ssh")
        try Data("""
        #!/bin/sh
        for argument in "$@"; do script=$argument; done
        exec /bin/sh -c "$script"
        """.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let server = RemoteServer(host: "test.example.invalid")
        let git = GitClient(transport: SSHTransport(sshExecutable: executable, server: server))
        let repository = RepositoryModel(root: root, git: git, app: nil, server: server)
        let app = AppModel()
        app.remoteRepositories = [repository]
        defer { app.remoteRepositories = [] }
        await app.pollRemoteRepositories()
        XCTAssertEqual(app.projects.first?.mergedWorktrees.count, 1)
        XCTAssertEqual(repository.worktreeDisplayLabel(for: repository.worktrees[0]), "fix/fgj")

        // 模拟用户在服务器终端创建同分支工作树，保留原有的选中项和缓存。
        app.selection = .worktree(repository: repository.id, worktree: repository.worktrees[0].path)
        try await localGit.run(["worktree", "add", "--force", secondPath.path, "fix/fgj"], in: root)
        let deadline = Date().addingTimeInterval(15)
        while (repository.worktrees.count != 2 || repository.isRefreshing), Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }

        let group = try XCTUnwrap(app.projects.first)
        XCTAssertEqual(repository.worktrees.map(\.branch), ["fix/fgj", "fix/fgj"])
        XCTAssertEqual(Set(group.mergedWorktrees.map(\.id.rootPath)), Set([root.path, secondPath.path]))
        let firstModel = try XCTUnwrap(repository.worktreeModel(for: repository.worktrees[0].path))
        let secondModel = try XCTUnwrap(repository.worktreeModel(for: repository.worktrees[1].path))
        XCTAssertFalse(firstModel === secondModel)
        XCTAssertEqual(repository.worktreeDisplayLabel(for: firstModel.worktree), "fix/fgj · repo")
        XCTAssertEqual(repository.worktreeDisplayLabel(for: secondModel.worktree), "fix/fgj · second")
        app.selection = .worktree(repository: repository.id, worktree: secondModel.path)
        XCTAssertTrue(app.selectedWorktreeModel === secondModel)

        try await localGit.run(["worktree", "remove", secondPath.path], in: root)
        await app.pollRemoteRepositories()
        XCTAssertEqual(app.projects.first?.mergedWorktrees.count, 1)
        XCTAssertNil(repository.worktreeModel(for: secondModel.path))

        // 路径不变的分支改名也必须更新分组缓存，不能一直显示旧分支。
        try await localGit.run(["branch", "-m", "fix/renamed"], in: root)
        await app.pollRemoteRepositories()
        XCTAssertEqual(app.projects.first?.mergedWorktrees.first?.worktree.branch, "fix/renamed")
    }
}
