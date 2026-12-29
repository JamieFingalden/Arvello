import XCTest
@testable import Arvello

@MainActor
final class HistoryBlameReflogTests: XCTestCase {
    private var root: URL!
    private var git: GitClient!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("arvello-history-\(UUID())").arvelloResolved
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        git = try await GitClient.resolve()
        try await git.run(["init", "-q", "-b", "main"], in: root)
        try await git.run(["config", "user.name", "张三"], in: root)
        try await git.run(["config", "user.email", "zhang@example.invalid"], in: root)
        try await git.run(["config", "commit.gpgSign", "false"], in: root)
    }

    override func tearDown() async throws {
        try FileManager.default.removeItem(at: root)
    }

    private func commit(_ message: String, _ content: String, file: String = "code.swift") async throws {
        try content.write(to: root.appendingPathComponent(file), atomically: true, encoding: .utf8)
        try await git.run(["add", "-A"], in: root)
        try await git.run(["commit", "-qm", message], in: root)
    }

    private func model() async throws -> WorktreeModel {
        let trees = try await git.worktrees(in: root)
        return WorktreeModel(worktree: try XCTUnwrap(trees.first), repository: nil, git: git, app: nil)
    }

    func testQueryDefaultsPagingAndLegacyContext() throws {
        var query = LogQuery()
        XCTAssertEqual(query.codeSearch, "")
        XCTAssertEqual(query.limit, 200)
        XCTAssertEqual(query.pageSize, 200)
        XCTAssertFalse(query.isActive)
        XCTAssertNil(query.summary)
        query.codeSearch = "foo(bar)"
        XCTAssertTrue(query.isActive)
        XCTAssertEqual(query.summary, "代码「foo(bar)」")
        query.advancePage()
        XCTAssertEqual(query.limit, 400)
        query.pageSize = 12
        query.advancePage()
        query.advancePage(by: 3)
        query.advancePage(by: 0)
        XCTAssertEqual(query.limit, 416)
        let data = try JSONEncoder().encode(query)
        XCTAssertEqual(try JSONDecoder().decode(LogQuery.self, from: data), query)

        let oldQuery = LogQuery(text: "修复", authors: ["张三"], path: "a.swift", allBranches: true, limit: 45)
        let context = WorktreeContext(query: oldQuery)
        let encoded = try JSONEncoder().encode(context)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        var saved = try XCTUnwrap(object["query"] as? [String: Any])
        saved.removeValue(forKey: "codeSearch")
        saved.removeValue(forKey: "pageSize")
        object["query"] = saved
        let legacy = try JSONSerialization.data(withJSONObject: object)
        XCTAssertEqual(try JSONDecoder().decode(WorktreeContext.self, from: legacy), context)
        XCTAssertEqual(try JSONDecoder().decode(LogQuery.self, from: Data("{}".utf8)), LogQuery())
    }

    func testLogDistinguishesEmptyRepositoryFromInvalidRevision() async throws {
        let empty = try await git.log(in: root)
        XCTAssertTrue(empty.isEmpty)

        try await commit("初版", "一\n")
        do {
            _ = try await git.log(in: root, revision: "no-such-branch")
        } catch {
            return
        }
        XCTFail("查询不存在的分支应抛出错误")
    }

    func testPagesCoverHistoryInOrderAndModelExtendsLimit() async throws {
        for number in 1...5 {
            try await commit("提交\(number)", "\(number)\n")
        }
        let first = try await git.log(in: root, limit: 2, skip: 0)
        let second = try await git.log(in: root, limit: 2, skip: 2)
        let last = try await git.log(in: root, limit: 2, skip: 4)
        XCTAssertEqual([first.count, second.count, last.count], [2, 2, 1])
        let all = first + second + last
        XCTAssertEqual(all.map(\.subject), ["提交5", "提交4", "提交3", "提交2", "提交1"])
        XCTAssertEqual(Set(all.map(\.oid)).count, 5)

        let tree = try await model()
        tree.logQuery = LogQuery(limit: 2, pageSize: 2)
        await tree.reloadHistory()
        XCTAssertTrue(tree.canLoadMoreHistory)
        let grew = await tree.loadMoreHistory()
        XCTAssertTrue(grew)
        XCTAssertEqual(tree.commits.map(\.oid), (first + second).map(\.oid))
        await tree.loadMoreHistory(pageSize: 3)
        XCTAssertEqual(tree.commits.map(\.oid), all.map(\.oid))
        XCTAssertFalse(tree.canLoadMoreHistory)
    }

    func testFollowRenameAndGlob() async throws {
        try await commit("原始文件", "内容\n", file: "old.txt")
        try await git.run(["mv", "old.txt", "new.swift"], in: root)
        try await git.run(["commit", "-qm", "改名"], in: root)
        try await commit("另一个文件", "其他\n")
        try await commit("编辑", "内容\n新增\n", file: "new.swift")
        let single = try await git.log(in: root, query: LogQuery(path: "new.swift"))
        XCTAssertEqual(single.map(\.subject), ["编辑", "改名", "原始文件"])
        let glob = try await git.log(in: root, query: LogQuery(path: "*.swift"))
        XCTAssertEqual(glob.map(\.subject), ["编辑", "另一个文件", "改名"])
    }

    func testCodeSearchMatchesLiteralCountChanges() async throws {
        try await commit("仅在标题出现 foo(bar)", "foobar\n")
        try await commit("添加调用", "foobar\nfoo(bar)\n")
        try await commit("保留调用", "foo(bar)\n")
        try await commit("移除调用", "结束\n")
        let found = try await git.log(in: root, query: LogQuery(codeSearch: "foo(bar)"))
        XCTAssertEqual(found.map(\.subject), ["移除调用", "添加调用"])
    }

    func testBlameWithBlankLineAndRevision() async throws {
        try await commit("初版", "开头\n\n结尾\n")
        try await commit("修改末行", "开头\n\n\t新结尾\n")
        let commits = try await git.log(in: root)
        let first = try XCTUnwrap(commits.last)
        let latest = try XCTUnwrap(commits.first)
        let tree = try await model()
        let lines = try await tree.loadBlame(for: "code.swift")
        XCTAssertEqual(lines.map(\.lineNumber), [1, 2, 3])
        XCTAssertEqual(lines.map(\.content), ["开头", "", "\t新结尾"])
        XCTAssertEqual(lines.map(\.oid), [first.oid, first.oid, latest.oid])
        XCTAssertEqual(lines.last?.summary, "修改末行")
        XCTAssertEqual(lines.last?.authorName, "张三")
        XCTAssertEqual(lines.last?.authorEmail, "zhang@example.invalid")
        XCTAssertEqual(lines.last?.authorTime, latest.date)
        let previous = try await git.blame(path: "code.swift", revision: "HEAD~1", in: root)
        XCTAssertEqual(previous.map(\.content), ["开头", "", "结尾"])
        XCTAssertTrue(previous.allSatisfy { $0.oid == first.oid })
    }

    func testUncommittedBlamePreservesCodeWhitespace() throws {
        let zero = String(repeating: "0", count: 40)
        let output = "\(zero) 3 7 1\r\nauthor 张三\r\nauthor-mail <a@example.invalid>\r\n"
            + "author-time 1700000000\r\nsummary 未提交\r\n\t\t代码  \r\n"
            + "\(zero) 4 8\n\t\n"
        let lines = GitClient.parseBlamePorcelain(output)
        XCTAssertEqual(lines.map(\.id), [7, 8])
        let line = try XCTUnwrap(lines.first)
        XCTAssertTrue(line.isUncommitted)
        XCTAssertEqual(line.shortOID, "0000000")
        XCTAssertEqual(line.authorName, "张三")
        XCTAssertEqual(line.authorEmail, "a@example.invalid")
        XCTAssertEqual(line.authorTime, Date(timeIntervalSince1970: 1700000000))
        XCTAssertEqual(line.summary, "未提交")
        XCTAssertEqual(line.content, "\t代码  \r")
        XCTAssertEqual(lines.last?.content, "")
        XCTAssertEqual(lines.last?.summary, "")
    }

    func testReflogLimitAndBranchRecovery() async throws {
        let empty = try await git.reflog(in: root)
        XCTAssertTrue(empty.isEmpty)
        try await commit("初版", "一\n")
        try await commit("第二版", "二\n")
        let tree = try await model()
        let entries = try await tree.loadReflog()
        XCTAssertEqual(entries.map(\.selector), ["HEAD@{0}", "HEAD@{1}"])
        let latest = try XCTUnwrap(entries.first)
        let history = try await git.log(in: root)
        let head = try XCTUnwrap(history.first)
        XCTAssertEqual(latest.oid, head.oid)
        XCTAssertFalse(latest.shortOID.isEmpty)
        XCTAssertTrue(head.oid.hasPrefix(latest.shortOID))
        XCTAssertEqual(latest.action, "commit: 第二版")
        XCTAssertEqual(latest.subject, "第二版")
        XCTAssertEqual(latest.authorName, "张三")
        XCTAssertEqual(latest.date, head.date)
        let limited = try await git.reflog(in: root, limit: 1)
        XCTAssertEqual(limited, [latest])

        let old = try XCTUnwrap(entries.last)
        let recovered = await tree.recoverFromReflog(old, newBranchName: " recover/test ")
        XCTAssertTrue(recovered.success, recovered.message)
        let duplicate = await tree.recoverFromReflog(latest, newBranchName: "recover/test")
        XCTAssertFalse(duplicate.success)
        let invalid = await tree.recoverFromReflog(old, newBranchName: " -f")
        XCTAssertFalse(invalid.success)
        let refs = try await git.run(["rev-parse", "recover/test", "HEAD"], in: root)
        XCTAssertEqual(refs.split(separator: "\n").map(String.init), [old.oid, latest.oid])
    }

    func testPatchExportAndRoundTrip() async throws {
        try await commit("初版", "原文\n")
        try await commit("更新内容", "新版\n")
        let tree = try await model()
        let file = root.appendingPathComponent("code.swift")
        let patchURL = root.appendingPathComponent("change.patch")
        let commitPatch = try await tree.exportPatch(forCommit: " HEAD ")
        XCTAssertTrue(commitPatch.contains("diff --git a/code.swift b/code.swift"))
        XCTAssertTrue(commitPatch.contains("+新版"))
        try await git.applyPatch(commitPatch, in: root, cached: false, reverse: true)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "原文\n")
        try await git.applyPatch(commitPatch, in: root, cached: false, reverse: false)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "新版\n")

        try "已暂存\n".write(to: file, atomically: true, encoding: .utf8)
        try await git.stage(paths: ["code.swift"], in: root)
        try "未暂存\n".write(to: file, atomically: true, encoding: .utf8)
        let staged = try await tree.exportWorktreePatch(staged: true)
        let unstaged = try await git.exportWorktreePatch(staged: false, in: root)
        XCTAssertTrue(staged.contains("-新版\n+已暂存\n"))
        XCTAssertTrue(unstaged.contains("-已暂存\n+未暂存\n"))
        try await git.applyPatch(unstaged, in: root, cached: false, reverse: true)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "已暂存\n")
        try unstaged.write(to: patchURL, atomically: true, encoding: .utf8)
        try await tree.applyExternalPatch(from: patchURL)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "未暂存\n")
        XCTAssertTrue(tree.hasValidStatus)
        try staged.write(to: patchURL, atomically: true, encoding: .utf8)
        try await tree.applyExternalPatch(from: patchURL, cached: true, reverse: true)
        XCTAssertEqual(tree.status.stagedCount, 0)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "未暂存\n")
    }

    func testRejectsInvalidPatchAndRevision() async throws {
        try await commit("初版", "原文\n")
        let tree = try await model()
        let url = root.appendingPathComponent("bad.patch")
        for (data, reason) in [(Data([0xff]), "UTF-8"), (Data(" \n".utf8), "为空")] {
            try data.write(to: url)
            do {
                try await tree.applyExternalPatch(from: url)
                XCTFail("不应接受无效补丁")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains(reason))
            }
        }
        for oid in [" ", " --all"] {
            do {
                _ = try await tree.exportPatch(forCommit: oid)
                XCTFail("不应接受无效提交参数")
            } catch let error as CocoaError {
                XCTAssertEqual(error.code, .fileReadCorruptFile)
            }
        }
    }
}
