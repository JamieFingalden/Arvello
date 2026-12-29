import XCTest
@testable import Arvello

final class Batch1FoundationTests: XCTestCase {
    func testMigratesLegacyDefaultsOnceWithoutReplacingNewValues() throws {
        let sourceName = "arvello.test.legacy.\(UUID())"
        let targetName = "arvello.test.target.\(UUID())"
        let source = try XCTUnwrap(UserDefaults(suiteName: sourceName))
        let target = try XCTUnwrap(UserDefaults(suiteName: targetName))
        defer {
            source.removePersistentDomain(forName: sourceName)
            target.removePersistentDomain(forName: targetName)
        }
        let systemKeys = ["NS", "Apple", "com.apple.", "AK", "WebKit"].map { $0 + UUID().uuidString }
        for key in systemKeys { source.set(true, forKey: key) }
        source.set(["repo"], forKey: "grove.repositories")
        source.set(true, forKey: "grove.keep")
        target.set(false, forKey: "arvello.keep")

        XCTAssertEqual(BundleMigration.migrateLegacyDefaultsIfNeeded(suites: [sourceName], target: target), 1)
        XCTAssertEqual(target.stringArray(forKey: "arvello.repositories"), ["repo"])
        XCTAssertFalse(target.bool(forKey: "arvello.keep"))
        for key in systemKeys { XCTAssertNil(target.object(forKey: key)) }
        XCTAssertTrue(target.bool(forKey: BundleMigration.migrationFlagKey))
        source.set(42, forKey: "grove.late")
        XCTAssertEqual(BundleMigration.migrateLegacyDefaultsIfNeeded(suites: [sourceName], target: target), 0)
        XCTAssertNil(target.object(forKey: "arvello.late"))
    }

    func testMigrationRespectsPriorGroveMigrationAndKeepsDrafts() throws {
        let names = (0..<3).map { "arvello.tests.\($0).\(UUID())" }
        let target = try XCTUnwrap(UserDefaults(suiteName: names[2]))
        defer { names.forEach { target.removePersistentDomain(forName: $0) } }
        let draft = Data("未发布的评审".utf8)
        target.setPersistentDomain(["grove.context.v1.abc": draft,
                                    "grove.migration.legacyBundleDefaults.v1": true], forName: names[0])
        target.setPersistentDomain(["grove.repositories": ["已移除"]], forName: names[1])
        XCTAssertEqual(BundleMigration.migrateLegacyDefaultsIfNeeded(suites: Array(names.prefix(2)), target: target), 1)
        XCTAssertEqual(target.data(forKey: "arvello.context.v1.abc"), draft)
        XCTAssertNil(target.object(forKey: "arvello.repositories"))
        XCTAssertEqual(target.persistentDomain(forName: names[0])?["grove.context.v1.abc"] as? Data, draft)
    }

    func testGroveFilesMigrateWithoutReplacingCurrentCacheOrCopyingSockets() throws {
        let manager = FileManager.default
        let name = "arvello.tests.\(UUID())"
        let target = try XCTUnwrap(UserDefaults(suiteName: name))
        let library = manager.temporaryDirectory.appendingPathComponent(name)
        defer {
            target.removePersistentDomain(forName: name)
            try? manager.removeItem(at: library)
        }
        for path in ["Grove/AIReviews", "Grove/Overview", "Arvello/Overview", "Grove/ssh"] {
            let dir = library.appendingPathComponent("Caches/\(path)")
            try manager.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data(path.utf8).write(to: dir.appendingPathComponent("entry"))
        }
        target.setPersistentDomain(["sidebar.projectExpanded.demo": false], forName: name + ".legacy")
        defer { target.removePersistentDomain(forName: name + ".legacy") }
        BundleMigration.migrateLegacyDefaultsIfNeeded(suites: [name + ".legacy"], target: target, library: library)
        XCTAssertEqual(target.object(forKey: "sidebar.projectExpanded.demo") as? Bool, false)
        let cache = library.appendingPathComponent("Caches/Arvello")
        XCTAssertEqual(try Data(contentsOf: cache.appendingPathComponent("AIReviews/entry")), Data("Grove/AIReviews".utf8))
        XCTAssertEqual(try Data(contentsOf: cache.appendingPathComponent("Overview/entry")), Data("Arvello/Overview".utf8))
        XCTAssertFalse(manager.fileExists(atPath: cache.appendingPathComponent("ssh").path))
        XCTAssertTrue(manager.fileExists(atPath: library.appendingPathComponent("Caches/Grove/AIReviews/entry").path))
    }

    func testReleaseVersion() {
        XCTAssertTrue(ReleaseVersion.isNewer("v0.3.0", than: "0.2.1"))
        XCTAssertTrue(ReleaseVersion.isNewer("0.10.0", than: "0.2.0"))
        XCTAssertTrue(ReleaseVersion.isNewer("V1.10.0", than: "1.2.0"))
        XCTAssertFalse(ReleaseVersion.isNewer("0.2.1", than: "v0.2.1"))
        XCTAssertFalse(ReleaseVersion.isNewer("0.2.0", than: "0.2.1"))
        for suffix in ["alpha", "beta.1", "rc.1"] {
            XCTAssertFalse(ReleaseVersion.isNewer("0.2.1-" + suffix, than: "0.2.1"))
            XCTAssertTrue(ReleaseVersion.isNewer("0.2.1", than: "0.2.1-" + suffix))
        }
        XCTAssertFalse(ReleaseVersion.isNewer("", than: "0.2.1"))
    }

    @MainActor
    func testUpdateRequestAndResponseValidation() async throws {
        let link = "https://github.com/JamieFingalden/Arvello/releases/tag/v999.0"
        func checker(_ code: Int, _ address: String, tag: String = "v999.0") -> UpdateChecker {
            UpdateChecker { request in
                let url = try XCTUnwrap(request.url)
                XCTAssertEqual(url.absoluteString, "https://api.github.com/repos/JamieFingalden/Arvello/releases/latest")
                XCTAssertEqual(request.timeoutInterval, 15)
                XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/vnd.github+json")
                XCTAssertTrue(request.value(forHTTPHeaderField: "User-Agent")?.hasPrefix("Arvello/") == true)
                let data = try JSONEncoder().encode(["tag_name": tag, "html_url": address, "body": "版本说明"])
                return (data, try XCTUnwrap(HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: nil)))
            }
        }
        let newer = checker(200, link)
        XCTAssertEqual(newer.status, .idle)
        await newer.checkForUpdates()
        XCTAssertEqual(newer.status, .available(latest: "v999.0", url: try XCTUnwrap(URL(string: link)), notes: "版本说明"))
        let same = checker(200, link, tag: newer.currentVersion)
        await same.checkForUpdates()
        XCTAssertEqual(same.status, .upToDate(current: same.currentVersion))
        for invalid in [checker(403, link), checker(200, "file:///tmp/arvello"), checker(200, link, tag: "无效")] {
            await invalid.checkForUpdates()
            guard case .failed = invalid.status else { return XCTFail("应拒绝无效的发布信息") }
        }
    }

    func testSecretsAreRemovedBeforeBudgetingAndOnlyCountedOnce() {
        let token = String(repeating: "a", count: 36)
        let ordinary = "let tokenCount = 123\nlet name = \"arvello\""
        let secrets = [
            "-----BEGIN RSA PRIVATE KEY-----\n+私钥正文\n+-----END RSA PRIVATE KEY-----",
            "sk-" + token, "sk-proj-" + token, "sk-ant-" + token, "ghp_" + token,
            "github_pat_" + token, "glpat-" + token, "AKIA" + String(repeating: "B", count: 16),
            "xoxb-" + token, "AIza" + String(token.dropLast())
        ]
        let fields = """
        Authorization: Bearer \(token)
        api_key = "\(token)"
        password: 'ghp_\(token)'
        """
        let diff = (secrets + [fields, ordinary]).joined(separator: "\n")
        let placeholder = DiffBudget.redactedPlaceholder
        let expected = (Array(repeating: placeholder, count: secrets.count) + [
            "Authorization: Bearer \(placeholder)", "api_key = \"\(placeholder)\"",
            "password: '\(placeholder)'", ordinary
        ]).joined(separator: "\n")
        let result = DiffBudget.redactSecrets(in: diff)
        XCTAssertEqual(result.text, expected)
        XCTAssertEqual(result.redactedCount, secrets.count + 3)
        XCTAssertEqual(DiffBudget.redactSecrets(in: expected).redactedCount, 0)
        let plan = DiffBudget.plan(diff: diff, byteLimit: diff.utf8.count)
        XCTAssertEqual(plan.diff, expected)
        XCTAssertFalse(plan.wasTruncated)
        XCTAssertEqual(plan.notice, "已自动脱敏 \(result.redactedCount) 处疑似凭据。")
        let omitted = DiffBudget.plan(diff: diff, byteLimit: 0)
        XCTAssertTrue(omitted.wasTruncated)
        XCTAssertTrue(omitted.notice?.contains("脱敏") == true)
        XCTAssertTrue(omitted.notice?.contains("省略") == true)
    }

    func testCleartextHTTPWarning() {
        for url in ["https://api.openai.com/v1", "http://localhost:11434/v1", "http://127.0.0.1:8080/v1",
                    "http://[::1]:8080/v1"] {
            XCTAssertFalse(AIAPIConfiguration(baseURL: url, model: "", apiKey: "").usesInsecureRemoteHTTP, url)
        }
        XCTAssertTrue(AIAPIConfiguration(baseURL: "http://example.com/v1", model: "", apiKey: "").usesInsecureRemoteHTTP)
    }

    func testLocalGitGuidance() {
        for (output, guidance) in [
            ("Unable to create '.git/index.lock': File already exists", "确认没有 Git 进程"),
            ("Please tell me who you are", "git config --global user.email"),
            ("husky - pre-commit hook failed", "本地 Hook"),
            ("gpg failed to sign the data", "pinentry/agent"),
            ("git-lfs: command not found", "git lfs pull")
        ] {
            let failure = CommandFailure(executable: "git", arguments: [], exitCode: 1, output: output)
            XCTAssertTrue(ArvelloFailure(title: "操作失败", error: failure).detail.contains(guidance), output)
        }
    }

    @MainActor
    private func withCommittedWorktree(
        message: String, verify: @MainActor (WorktreeModel) async throws -> Void
    ) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let git = try await GitClient.resolve()
        try await git.run(["init", "-q", "-b", "main"], in: root)
        try await git.run(["config", "user.name", "测试"], in: root)
        try await git.run(["config", "user.email", "test@example.invalid"], in: root)
        let tree = try await git.run(["write-tree"], in: root).trimmingCharacters(in: .newlines)
        let head = try await git.run(["commit-tree", tree, "-m", message + "\n\n"], in: root)
            .trimmingCharacters(in: .newlines)
        try await git.run(["update-ref", "HEAD", head], in: root)
        let model = WorktreeModel(
            worktree: Worktree(path: root, head: head, branch: "main", isBare: false, isDetached: false,
                               lockReason: nil, prunableReason: nil),
            repository: nil, git: git, app: nil
        )
        try await verify(model)
    }

    @MainActor
    func testAmendPreservesMultilineMessageAndUserEdits() async throws {
        let message = "  标题\n\n    缩进的正文\n第二段"
        try await withCommittedWorktree(message: message) { model in
            model.amendLastCommit = true
            await model.populateAmendMessageIfNeeded()
            XCTAssertEqual(model.commitMessage, message)
            model.amendLastCommit = false
            model.commitMessage = ""
            model.amendLastCommit = true
            model.commitMessage = "手写草稿"
            await model.populateAmendMessageIfNeeded()
            XCTAssertEqual(model.commitMessage, "手写草稿")
            model.amendLastCommit = false
            model.amendLastCommit = true
            await model.populateAmendMessageIfNeeded()
            XCTAssertEqual(model.commitMessage, "手写草稿")
        }
    }

    @MainActor
    func testHistoryRetainsCommitsOnReadErrorAndClearsErrorAfterRetry() async throws {
        try await withCommittedWorktree(message: "历史记录") { model in
            let root = model.path
            let head = try XCTUnwrap(model.worktree.head)
            await model.reloadHistory()
            XCTAssertEqual(model.commits.map(\.oid), [head])
            model.worktree.path = root.appendingPathComponent("不存在")
            await model.reloadHistory()
            XCTAssertNotNil(model.historyError)
            XCTAssertEqual(model.commits.map(\.oid), [head])
            model.worktree.path = root
            await model.reloadHistory()
            XCTAssertNil(model.historyError)
        }
    }
}
