import XCTest
@testable import Arvello

/// 状态列表中的文件名必须逐字匹配，索引操作必须保留工作区内容。
@MainActor
final class GitFileOperationTests: XCTestCase {
    private var root: URL!
    private var git: GitClient!

    override func setUp() async throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("arvello-file-operations-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        git = try await GitClient.resolve()
        try await git.run(["init", "-q", "-b", "main"], in: root)
        try await git.run(["config", "user.email", "t@example.com"], in: root)
        try await git.run(["config", "user.name", "测试"], in: root)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func write(_ content: String, to name: String) throws {
        try content.write(to: root.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }

    private func read(_ name: String) throws -> String {
        try String(contentsOf: root.appendingPathComponent(name), encoding: .utf8)
    }

    private func model() -> WorktreeModel {
        WorktreeModel(
            worktree: Worktree(path: root, head: nil, branch: "main", isBare: false,
                               isDetached: false, lockReason: nil, prunableReason: nil),
            repository: nil, git: git, app: nil
        )
    }

    func testStatusFailurePreservesSelectionAndRecovers() async throws {
        let item = model()
        let moved = root.appendingPathExtension("moved")
        defer { try? FileManager.default.removeItem(at: moved) }
        try FileManager.default.moveItem(at: root, to: moved)
        await item.refreshChanges()
        XCTAssertNotNil(item.statusReadError)
        XCTAssertFalse(item.hasValidStatus)
        try FileManager.default.moveItem(at: moved, to: root)
        try write("内容", to: "待处理")
        await item.refreshChanges()
        XCTAssertTrue(item.hasValidStatus)
        XCTAssertNil(item.statusReadError)
        XCTAssertEqual(item.selectedPath, "待处理")
        try FileManager.default.moveItem(at: root, to: moved)
        await item.refreshChanges()
        XCTAssertNotNil(item.statusReadError)
        XCTAssertFalse(item.status.isClean)
        XCTAssertEqual(item.selectedPath, "待处理")
        try FileManager.default.moveItem(at: moved, to: root)
        try FileManager.default.removeItem(at: root.appendingPathComponent("待处理"))
        await item.refreshChanges()
        XCTAssertNil(item.statusReadError)
        XCTAssertTrue(item.status.isClean)
        XCTAssertNil(item.selectedPath)
    }

    func testSlowCommitRejectsSecondSubmissionAndPreservesNewDraft() async throws {
        try write("已暂存", to: "file")
        try await git.stageAll(in: root)
        let hook = root.appendingPathComponent(".git/hooks/pre-commit")
        try FileManager.default.createDirectory(at: hook.deletingLastPathComponent(), withIntermediateDirectories: true)
        try await git.run(["config", "core.hooksPath", hook.deletingLastPathComponent().path], in: root)
        try """
        #!/bin/sh
        echo 1 >> .git/calls
        count=0
        while [ ! -f .git/go ]; do
          count=$((count+1))
          [ "$count" -lt 300 ] || exit 1
          sleep 0.01
        done
        """.write(to: hook, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: hook.path)
        let item = model()
        await item.refreshStatus()
        item.commitMessage = "第一稿"
        let first = Task { await item.commit() }
        let calls = root.appendingPathComponent(".git/calls")
        for _ in 0..<150 where !FileManager.default.fileExists(atPath: calls.path) {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: calls.path))
        item.commitMessage = "第二稿"
        XCTAssertFalse(item.canCommit)
        await item.commit()
        try Data().write(to: root.appendingPathComponent(".git/go"))
        await first.value
        XCTAssertEqual(try String(contentsOf: calls, encoding: .utf8), "1\n")
        XCTAssertEqual(item.commitMessage, "第二稿")
        let subject = try await git.run(["log", "-1", "--format=%s"], in: root)
        XCTAssertEqual(subject.trimmingCharacters(in: .newlines), "第一稿")
    }

    func testEditorSaveReloadsAlreadySelectedDiff() async throws {
        try write("初始\n", to: "a.txt")
        try await git.stageAll(in: root)
        try await git.commit(message: "初始", in: root)
        try write("保存前\n", to: "a.txt")
        let model = model()
        await model.refreshChanges()
        try await waitForDiff(model, containing: "保存前")

        try await model.writeEditorFile("保存后\n", to: root.appendingPathComponent("a.txt"))
        try await waitForDiff(model, containing: "保存后")
        XCTAssertEqual(try read("a.txt"), "保存后\n")
        let additions = model.diff?.flatMap { $0.hunks.flatMap(\.lines) }
            .filter { $0.kind == .addition }.map(\.text)
        XCTAssertEqual(additions, ["保存后"])
    }

    private func waitForDiff(_ model: WorktreeModel, containing text: String) async throws {
        for _ in 0..<200 {
            if model.diff?.flatMap({ $0.hunks.flatMap(\.lines) }).contains(where: { $0.text == text }) == true {
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("选中文件的 diff 未更新：\(text)")
    }

    func testRefreshUpdatesCachedAuthorsAndTheirCounts() async throws {
        try write("初始\n", to: "a.txt")
        try await git.stageAll(in: root)
        try await git.commit(message: "初始", in: root)
        let model = model()
        await model.refresh()
        XCTAssertEqual(model.knownAuthors.map(\.name), ["测试"])

        // 外部提交出现新作者，已有作者的计数也必须随手动刷新更新。
        try await git.run(["-c", "user.name=新作者", "-c", "user.email=new@example.invalid",
                           "commit", "--allow-empty", "-qm", "新作者提交"], in: root)
        try await git.run(["commit", "--allow-empty", "-qm", "原作者再次提交"], in: root)
        await model.refresh()
        let counts = Dictionary(uniqueKeysWithValues: model.knownAuthors.map { ($0.name, $0.count) })
        XCTAssertEqual(counts, ["测试": 2, "新作者": 1])
        let author = try XCTUnwrap(model.knownAuthors.first { $0.name == "新作者" })
        await model.toggleAuthor(author)
        XCTAssertEqual(model.commits.map(\.subject), ["新作者提交"])
    }

    func testStagingRefreshesIndexWithoutReloadingHistory() async throws {
        try write("原内容\n", to: "a.txt")
        try write("另一文件\n", to: "b.txt")
        let executable = root.appendingPathComponent(".git/git-wrapper")
        let log = root.appendingPathComponent(".git/commands")
        try """
        #!/bin/sh
        echo "$*" >> "\(log.path)"
        exec /usr/bin/git "$@"
        """.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        git = GitClient(executable: executable, environment: ProcessInfo.processInfo.environment)
        let model = model()
        await model.refreshStatus()
        try Data().write(to: log)
        await model.stage(model.status.changes)
        XCTAssertEqual(model.status.stagedCount, 2)
        XCTAssertEqual(try read("a.txt"), "原内容\n")
        let commands = try String(contentsOf: log, encoding: .utf8)
        XCTAssertTrue(commands.contains(" status "))
        XCTAssertFalse(commands.contains(" log "), "暂存不应扫描历史和提交人")
        XCTAssertEqual(commands.components(separatedBy: "\n").filter { $0.contains(" add ") }.count, 1,
                       "批量暂存应一次处理所选路径")
    }

    func testBatchStagingAndUnstagingOnlyAffectsSelectedFiles() async throws {
        let selectedNames = Set(["*.txt", "待办 文件.txt"])
        let names = selectedNames.sorted() + ["other.txt"]
        for name in names { try write("原内容\n", to: name) }
        try await git.stageAll(in: root)
        try await git.commit(message: "初始", in: root)
        for name in names { try write("新内容\n", to: name) }

        let model = model()
        await model.refreshStatus()
        await model.stage(model.status.changes.filter { selectedNames.contains($0.path) })
        XCTAssertEqual(Set(model.status.changes.filter(\.isStaged).map(\.path)), selectedNames)
        XCTAssertEqual(model.status.changes.first { $0.path == "other.txt" }?.unstaged, .modified)

        try await git.stage(paths: ["other.txt"], in: root)
        try write("继续编辑\n", to: "*.txt")
        await model.refreshStatus()
        await model.unstage(model.status.changes.filter { selectedNames.contains($0.path) })
        XCTAssertEqual(model.status.changes.filter(\.isStaged).map(\.path), ["other.txt"])
        XCTAssertEqual(try read("*.txt"), "继续编辑\n")
        XCTAssertEqual(try read("待办 文件.txt"), "新内容\n")
        XCTAssertEqual(try read("other.txt"), "新内容\n")
    }

    func testBatchUnstageRestoresRenameWithoutUnstagingOtherFiles() async throws {
        for name in ["first.txt", "selected.txt", "other.txt"] { try write("原内容\n", to: name) }
        try await git.stageAll(in: root)
        try await git.commit(message: "初始", in: root)
        try await git.run(["mv", "first.txt", "renamed.txt"], in: root)
        for name in ["selected.txt", "other.txt"] { try write("新内容\n", to: name) }
        try await git.stageAll(in: root)

        let model = model()
        await model.refreshStatus()
        let selected = model.status.changes.filter { $0.path != "other.txt" }
        XCTAssertEqual(selected.count, 2)
        XCTAssertEqual(selected.first { $0.path == "renamed.txt" }?.staged, .renamed)
        await model.unstage(selected)

        XCTAssertEqual(model.status.changes.filter(\.isStaged).map(\.path), ["other.txt"])
        XCTAssertEqual(try read("renamed.txt"), "原内容\n")
        XCTAssertEqual(try read("selected.txt"), "新内容\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("first.txt").path))
    }

    func testBatchDiscardPreservesStagingAndOnlyDeletesSelectedUntrackedFiles() async throws {
        for name in ["first.txt", "partial.txt", "other.txt"] { try write("原内容\n", to: name) }
        try await git.stageAll(in: root)
        try await git.commit(message: "初始", in: root)
        try await git.run(["mv", "first.txt", "renamed.txt"], in: root)
        try write("暂存版本\n", to: "partial.txt")
        try await git.stageAll(in: root)
        let stagedBefore = try await git.run(["diff", "--cached"], in: root)
        for name in ["renamed.txt", "partial.txt", "other.txt", "*.txt", "unselected.txt"] {
            try write("工作区版本\n", to: name)
        }

        let model = model()
        await model.refreshStatus()
        let selectedNames = Set(["renamed.txt", "partial.txt", "*.txt"])
        let selected = model.status.changes.filter { selectedNames.contains($0.path) }
        XCTAssertEqual(selected.count, 3)
        await model.discard(selected)

        XCTAssertEqual(try read("renamed.txt"), "原内容\n")
        XCTAssertEqual(try read("partial.txt"), "暂存版本\n")
        XCTAssertEqual(try read("other.txt"), "工作区版本\n")
        XCTAssertEqual(try read("unselected.txt"), "工作区版本\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("*.txt").path))
        let stagedAfter = try await git.run(["diff", "--cached"], in: root)
        XCTAssertEqual(stagedAfter, stagedBefore, "丢弃工作区改动必须保留暂存区内容")
    }

    func testBatchStagingValidatesNamesAndSkipsConflictedEntries() async throws {
        for name in ["valid.txt", "invalid.txt", "conflict.txt"] { try write("原内容\n", to: name) }
        let valid = FileChange(path: "valid.txt", staged: nil, unstaged: .untracked)
        let invalid = FileChange(path: "invalid.txt", staged: nil, unstaged: .untracked, hasUndecodableName: true)
        let conflict = FileChange(path: "conflict.txt", staged: nil, unstaged: .unmerged, conflict: .bothModified)
        let model = model()

        await model.stage([valid, invalid])
        let before = try await git.diff(in: root, staged: true)
        XCTAssertTrue(before.isEmpty, "批量操作必须先校验全部文件名，避免只完成一部分")

        await model.stage([valid, conflict])
        XCTAssertEqual(model.status.changes.filter(\.isStaged).map(\.path), ["valid.txt"])
        XCTAssertEqual(try read("conflict.txt"), "原内容\n")
    }

    func testSelectedFileOperationsTreatWildcardsAndMagicAsLiteralNames() async throws {
        let names = ["*.txt", ":(glob)*.txt", "[a].txt", "-leading.txt", "other.txt"]
        for name in names { try write("原内容\n", to: name) }
        try await git.stageAll(in: root)
        try await git.commit(message: "初始", in: root)
        for name in names { try write("新内容\n", to: name) }

        for name in names.dropLast() {
            let selected = try await git.diff(in: root, paths: [name], staged: false)
            XCTAssertEqual(selected.map(\.displayPath), [name])
            try await git.stage(paths: [name], in: root)
            let staged = try await git.diff(in: root, staged: true)
            XCTAssertEqual(staged.map(\.displayPath), [name])
            try await git.unstage(paths: [name], in: root)
            let afterUnstage = try await git.diff(in: root, staged: true)
            XCTAssertTrue(afterUnstage.isEmpty)
            try await git.discard(paths: [name], untracked: [], in: root)
            XCTAssertEqual(try read(name), "原内容\n")
            XCTAssertEqual(try read("other.txt"), "新内容\n")
        }
    }

    func testUnchangedLinesReadsStagedFileNamedWithColon() async throws {
        // 文件名含 `:` 时 `git show :<path>` 会被解析成 stage 语法而失败；
        // 展开未更改区域必须换 ls-files → cat-file 的路径安全路径。
        try write("第一行\n第二行\n", to: "a:b.swift")
        try await git.stageAll(in: root)
        try await git.commit(message: "初始", in: root)

        let model = model()
        model.diffSide = .staged
        let lines = await model.unchangedLines(path: "a:b.swift", startLine: 1, count: 2)
        XCTAssertEqual(lines, ["第一行", "第二行"])
    }

    func testCleanTreatsWildcardAndMagicAsLiteralNames() async throws {
        for name in ["*.txt", ":(glob)*.txt", "other.txt"] {
            try write("未跟踪\n", to: name)
        }
        for name in ["*.txt", ":(glob)*.txt"] {
            try await git.discard(paths: [], untracked: [name], in: root)
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(name).path))
            XCTAssertEqual(try read("other.txt"), "未跟踪\n")
        }
    }

    func testUnstageBeforeFirstCommitPreservesFurtherEditsAndOtherStagedFiles() async throws {
        try write("暂存版本\n", to: "*.txt")
        try write("其他文件\n", to: "other.txt")
        try await git.stageAll(in: root)
        try write("暂存后继续编辑\n", to: "*.txt")
        try await git.unstage(paths: ["*.txt"], in: root)

        let staged = try await git.diff(in: root, staged: true)
        XCTAssertEqual(staged.map(\.displayPath), ["other.txt"])
        XCTAssertEqual(try read("*.txt"), "暂存后继续编辑\n")
    }

    func testSingleAndBatchUnstageRestoreBothPathsOfRename() async throws {
        try write("原内容\n", to: "first.txt")
        try await git.stageAll(in: root)
        try await git.commit(message: "初始", in: root)
        try FileManager.default.moveItem(at: root.appendingPathComponent("first.txt"),
                                        to: root.appendingPathComponent("renamed.txt"))
        let model = model()
        for batch in [false, true] {
            try await git.stageAll(in: root)
            await model.refreshStatus()
            let rename = try XCTUnwrap(model.status.changes.first { $0.path == "renamed.txt" })
            XCTAssertEqual(rename.staged, .renamed)
            if batch { await model.unstageAll() } else { await model.unstage(rename) }
            let staged = try await git.diff(in: root, staged: true)
            XCTAssertTrue(staged.isEmpty, "旧路径删除也必须退出暂存区")
            XCTAssertEqual(try read("renamed.txt"), "原内容\n")
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("first.txt").path))
        }
    }
}
