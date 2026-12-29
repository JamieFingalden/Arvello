import XCTest
@testable import Arvello

@MainActor
final class GitWorkflowActionsTests: XCTestCase {
    private var root: URL!
    private var git: GitClient!
    private var trashItems: [URL] = []
    private let manager = FileManager.default

    override func setUp() async throws {
        root = manager.temporaryDirectory.appendingPathComponent("arvello-workflow-\(UUID())").arvelloResolved
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        git = try await GitClient.resolve()
        try await run("init", "-q", "-b", "main")
        try await run("config", "user.name", "测试")
        try await run("config", "user.email", "test@example.invalid")
        try await run("config", "commit.gpgSign", "false")
        try write("基础\n")
        try await commit("初始")
    }

    override func tearDown() async throws {
        defer { try? manager.removeItem(at: root) }
        for url in trashItems where manager.fileExists(atPath: url.path) {
            try manager.removeItem(at: url)
        }
    }

    @discardableResult
    private func run(_ arguments: String...) async throws -> String {
        try await git.run(arguments, in: root).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func write(_ text: String, to name: String = "base.txt") throws {
        try text.write(to: root.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }

    private func read(_ name: String = "base.txt") throws -> String {
        try String(contentsOf: root.appendingPathComponent(name), encoding: .utf8)
    }

    private func commit(_ subject: String) async throws {
        try await git.stageAll(in: root)
        try await git.commit(message: subject, in: root)
    }

    private func diverge(conflicting: Bool) async throws {
        try await run("branch", "feature")
        try await git.switchBranch("feature", in: root)
        try write("功能\n", to: conflicting ? "base.txt" : "feature.txt")
        try await commit("新增功能")
        try await git.switchBranch("main", in: root)
        try write("主干\n")
        try await commit("主干改动")
    }

    func testStashLifecycle() async throws {
        let cleanPush = try await git.stashPush(in: root)
        XCTAssertFalse(cleanPush)

        try write("已修改\n")
        try write("未跟踪内容\n", to: "新增.txt")
        let pushed = try await git.stashPush(message: "  说明: 中文 | 特殊字符  ", includeUntracked: true, in: root)
        XCTAssertTrue(pushed)
        let clean = try await git.status(in: root)
        XCTAssertTrue(clean.isClean)
        XCTAssertEqual(try read(), "基础\n")
        XCTAssertFalse(manager.fileExists(atPath: root.appendingPathComponent("新增.txt").path))

        let entries = try await git.stashList(in: root)
        XCTAssertEqual(entries.count, 1)
        let entry = try XCTUnwrap(entries.first)
        XCTAssertEqual(entry.index, 0)
        XCTAssertEqual(entry.ref, "stash@{0}")
        XCTAssertEqual(entry.branch, "main")
        XCTAssertEqual(entry.message, "说明: 中文 | 特殊字符")
        XCTAssertNotNil(entry.date)

        let files = try await git.stashShow(ref: " \(entry.ref) ", in: root)
        XCTAssertEqual(Set(files.map(\.displayPath)), ["base.txt", "新增.txt"])
        let added = try XCTUnwrap(files.first { $0.displayPath == "新增.txt" })
        XCTAssertTrue(added.hunks.flatMap(\.lines).contains { $0.kind == .addition && $0.text == "未跟踪内容" })

        try await git.stashApply(ref: entry.ref, in: root)
        XCTAssertEqual(try read(), "已修改\n")
        XCTAssertEqual(try read("新增.txt"), "未跟踪内容\n")
        let retained = try await git.stashList(in: root)
        XCTAssertEqual(retained, entries)

        // 重新贮藏恢复出的内容，删除副本后弹出原条目。
        try await git.stashPush(message: "副本", in: root)
        let both = try await git.stashList(in: root)
        XCTAssertEqual(both.map(\.index), [0, 1])
        XCTAssertEqual(both.map(\.message), ["副本", entry.message])
        try await git.stashDrop(ref: "stash@{0}", in: root)
        let afterDrop = try await git.stashList(in: root)
        XCTAssertEqual(afterDrop, entries)
        let unchanged = try await git.status(in: root)
        XCTAssertTrue(unchanged.isClean)

        try await git.stashPop(ref: entry.ref, in: root)
        XCTAssertEqual(try read(), "已修改\n")
        XCTAssertEqual(try read("新增.txt"), "未跟踪内容\n")
        let empty = try await git.stashList(in: root)
        XCTAssertTrue(empty.isEmpty)
    }

    func testStashWithoutMessageExcludesUntrackedAndPreservesDetachedSource() async throws {
        try write("未跟踪\n", to: "other.txt")
        let skipped = try await git.stashPush(includeUntracked: false, in: root)
        XCTAssertFalse(skipped)
        try write("工作中\n")
        try await git.stashPush(message: "  ", includeUntracked: false, in: root)
        XCTAssertEqual(try read("other.txt"), "未跟踪\n")
        let entries = try await git.stashList(in: root)
        XCTAssertEqual(entries.first?.branch, "main")
        XCTAssertTrue(entries.first?.message.contains("初始") == true)

        try await run("switch", "--detach", "HEAD")
        try write("游离改动\n")
        try await git.stashPush(message: "无分支", in: root)
        let detached = try await git.stashList(in: root)
        XCTAssertEqual(detached.first?.message, "无分支")
        XCTAssertNil(detached.first?.branch)
    }

    func testConflictedPopKeepsStashAndReportsConflict() async throws {
        try write("贮藏改动\n")
        try await git.stashPush(in: root)
        try write("新提交\n")
        try await commit("同一行改动")
        let trees = try await git.worktrees(in: root)
        let model = WorktreeModel(worktree: try XCTUnwrap(trees.first), repository: nil, git: git, app: nil)
        let outcome = await model.popStash(ref: "stash@{0}")
        XCTAssertTrue(outcome.enteredConflict)
        XCTAssertFalse(outcome.isSuccess)
        XCTAssertTrue(model.status.hasConflicts)
        XCTAssertNil(model.activity)
        let entries = try await model.loadStashes()
        XCTAssertEqual(entries.count, 1)
    }

    func testCherryPickAndRevert() async throws {
        try await diverge(conflicting: false)
        try await git.cherryPick(revision: " feature ", in: root)
        let picked = try await git.status(in: root)
        XCTAssertTrue(picked.isClean)
        XCTAssertEqual(try read("feature.txt"), "功能\n")
        XCTAssertEqual(try read(), "主干\n")

        try await git.revert(revision: "HEAD", in: root)
        let reverted = try await git.status(in: root)
        let parent = try await run("rev-parse", "HEAD^")
        XCTAssertEqual(parent, picked.oid)
        XCTAssertNotEqual(reverted.oid, picked.oid)
        XCTAssertTrue(reverted.isClean)
        XCTAssertFalse(manager.fileExists(atPath: root.appendingPathComponent("feature.txt").path))
        XCTAssertEqual(try read(), "主干\n")
    }

    func testMergeCombinesBranches() async throws {
        try await diverge(conflicting: false)
        try await git.mergeBranch("feature", in: root)
        let merged = try await git.status(in: root)
        XCTAssertTrue(merged.isClean)
        XCTAssertNil(merged.operation)
        XCTAssertEqual(try read(), "主干\n")
        XCTAssertEqual(try read("feature.txt"), "功能\n")
        let parent = try await run("rev-parse", "HEAD^2")
        let feature = try await run("rev-parse", "feature")
        XCTAssertEqual(parent, feature)
    }

    func testCherryPickAndMergeConflictCanAbort() async throws {
        try await diverge(conflicting: true)
        let before = try await git.status(in: root)
        for operation in [RepositoryOperation.cherryPick, .merge] {
            do {
                if operation == .cherryPick {
                    try await git.cherryPick(revision: "feature", in: root)
                } else {
                    try await git.mergeBranch("feature", in: root)
                }
                XCTFail("\(operation.verb)应因冲突失败")
            } catch is CommandFailure {
                let paused = try await git.status(in: root)
                XCTAssertEqual(paused.operation, operation)
                XCTAssertTrue(paused.hasConflicts)
            }
            try await git.operationStep(.abort, of: operation, in: root)
            let restored = try await git.status(in: root)
            XCTAssertEqual(restored, before)
            XCTAssertEqual(try read(), "主干\n")
        }
    }

    func testResetModesMoveHeadAndDistinguishIndexFromWorktree() async throws {
        let base = try await run("rev-parse", "HEAD")
        try write("新提交\n")
        try await commit("修改")
        let tip = try await run("rev-parse", "HEAD")
        try write("继续编辑\n")

        try await git.reset(to: base, mode: .soft, in: root)
        let soft = try await git.status(in: root)
        XCTAssertEqual(soft.oid, base)
        XCTAssertEqual(soft.stagedCount, 1)
        let staged = try await run("show", ":base.txt")
        XCTAssertEqual(staged, "新提交")
        XCTAssertEqual(try read(), "继续编辑\n")

        try await git.reset(to: tip, mode: .soft, in: root)
        try await git.reset(to: base, mode: .mixed, in: root)
        let mixed = try await git.status(in: root)
        XCTAssertEqual(mixed.oid, base)
        XCTAssertEqual(mixed.stagedCount, 0)
        XCTAssertEqual(mixed.unstagedCount, 1)
        XCTAssertEqual(try read(), "继续编辑\n")

        try await git.reset(to: tip, mode: .hard, in: root)
        let hard = try await git.status(in: root)
        XCTAssertEqual(hard.oid, tip)
        XCTAssertTrue(hard.isClean)
        XCTAssertEqual(try read(), "新提交\n")
    }

    func testSwitchRenameAndForceDeleteUnmergedBranch() async throws {
        try await run("branch", "before")
        try await git.switchBranch(" before ", in: root)
        let switched = try await git.status(in: root)
        XCTAssertEqual(switched.branch, "before")
        try write("未合并\n")
        try await commit("分支改动")
        let oid = try await run("rev-parse", "before")
        try await git.renameBranch(from: "before", to: " after ", in: root)
        let branches = try await git.branches(in: root)
        XCTAssertEqual(branches.first { $0.name == "after" }?.oid, oid)
        XCTAssertFalse(branches.contains { $0.name == "before" })
        try await git.switchBranch("main", in: root)
        let normal = try await git.runRaw(["branch", "-d", "--", "after"], in: root)
        XCTAssertFalse(normal.isSuccess)
        try await git.deleteBranchForce("after", in: root)
        let exists = await git.localBranchExists("after", in: root)
        XCTAssertFalse(exists)
    }

    func testDiscardRestoresTrackedFileAndTrashesUntrackedFileAndDirectory() async throws {
        let probe = "arvello-probe-\(UUID()).txt"
        try write("探测\n", to: probe)
        let destinations = try GitClient.trashLocalPaths([probe], in: root)
        trashItems += destinations
        let destination = try XCTUnwrap(destinations.first)
        let trash = try manager.url(for: .trashDirectory, in: .userDomainMask, appropriateFor: root, create: false)
        XCTAssertEqual(destination.deletingLastPathComponent().arvelloResolved.path, trash.arvelloResolved.path)
        XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), "探测\n")

        let file = "arvello-file-\(UUID()).txt"
        let folder = "arvello-folder-\(UUID())"
        let fileURL = root.appendingPathComponent(file)
        let folderURL = root.appendingPathComponent(folder)
        let trashedFile = trash.appendingPathComponent(file)
        let trashedFolder = trash.appendingPathComponent(folder)
        try write("工作区修改\n")
        try write("未跟踪\n", to: file)
        try manager.createDirectory(at: folderURL, withIntermediateDirectories: false)
        try write("目录内容\n", to: "\(folder)/nested.txt")
        trashItems += [trashedFile, trashedFolder]
        try await git.discard(paths: ["base.txt"], untracked: [file, folder + "/"], in: root)
        XCTAssertEqual(try read(), "基础\n")
        XCTAssertFalse(manager.fileExists(atPath: fileURL.path))
        XCTAssertFalse(manager.fileExists(atPath: folderURL.path))
        XCTAssertEqual(try String(contentsOf: trashedFile, encoding: .utf8), "未跟踪\n")
        XCTAssertEqual(try String(contentsOf: trashedFolder.appendingPathComponent("nested.txt"), encoding: .utf8), "目录内容\n")
        XCTAssertTrue(try GitClient.trashLocalPaths([file, folder + "/"], in: root).isEmpty)
    }

    func testTrashRejectsRootAbsoluteAndEscapingPathsBeforeMovingAnything() throws {
        let child = root.appendingPathComponent("child")
        try manager.createDirectory(at: child, withIntermediateDirectories: false)
        try manager.createSymbolicLink(at: child.appendingPathComponent("link"), withDestinationURL: root)
        try write("保留\n", to: "child/keep.txt")
        for invalid in ["", ".", "./", root.appendingPathComponent("base.txt").path, "../base.txt",
                        "link/base.txt", "child/../../base.txt", ".git"] {
            XCTAssertThrowsError(try GitClient.trashLocalPaths(["keep.txt", invalid], in: child))
            XCTAssertEqual(try read("child/keep.txt"), "保留\n")
            XCTAssertEqual(try read(), "基础\n")
        }
    }

    func testRemoteDiscardUsesLiteralCleanAndLeavesLocalFilesAlone() async throws {
        let transport = DiscardTransport()
        let remote = GitClient(transport: transport)
        try write("本地同名文件\n", to: "*.txt")
        try await remote.discard(paths: ["base.txt"], untracked: ["*.txt", "dir/"], in: root)
        let commands = await transport.commands
        XCTAssertEqual(commands, [
            GitClient.globalArguments + ["--literal-pathspecs", "restore", "--worktree", "--", "base.txt"],
            GitClient.globalArguments + ["--literal-pathspecs", "clean", "-fd", "--", "*.txt", "dir/"]
        ])
        XCTAssertEqual(try read("*.txt"), "本地同名文件\n")
    }

    func testInvalidReferencesAreRejectedBeforeExecution() async throws {
        let transport = DiscardTransport()
        let client = GitClient(transport: transport)
        for value in ["", " \n ", "--abort"] {
            XCTAssertThrowsError(try client.validatedRef(value))
        }
        do {
            try await client.stashDrop(ref: "  ", in: root)
            XCTFail("空贮藏引用不应删除最新条目")
        } catch is CommandFailure {}
        do {
            try await client.mergeBranch("--abort", in: root)
            XCTFail("不能把命令选项当作合并目标")
        } catch is CommandFailure {}
        let commands = await transport.commands
        XCTAssertTrue(commands.isEmpty)
    }
}

private actor DiscardTransport: CommandTransport {
    nonisolated let label = "测试远程通道"
    private(set) var commands: [[String]] = []

    func runGit(_ arguments: [String], worktreePath: String, timeout: Double,
                standardInput: Data?) async throws -> CommandResult {
        commands.append(arguments)
        return CommandResult(exitCode: 0, standardOutput: Data(), standardError: Data())
    }

    func fileExists(atPath path: String) async -> Bool { false }
    func directoryExists(atPath path: String) async -> Bool { false }
    func readData(atPath path: String) async -> Data? { nil }
    func writeData(_ data: Data, toPath path: String, atomic: Bool) async throws {}
    func modificationDate(atPath path: String) async -> Date? { nil }
    func createDirectory(atPath path: String) async throws {}
}
