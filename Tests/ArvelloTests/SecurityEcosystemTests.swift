import Foundation
import XCTest
@testable import Arvello

final class SecurityEcosystemTests: XCTestCase {
    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: url) }
        return url
    }

    private func repository() async throws -> (GitClient, URL) {
        let url = try temporaryDirectory()
        var environment = ProcessInfo.processInfo.environment
        environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
        environment["GIT_CONFIG_NOSYSTEM"] = "1"
        let client = GitClient(executable: URL(fileURLWithPath: "/usr/bin/git"), environment: environment)
        _ = try await client.run(["init", "-b", "main"], in: url)
        _ = try await client.run([
            "-c", "user.name=Arvello", "-c", "user.email=arvello@example.invalid",
            "commit", "--no-gpg-sign", "--allow-empty", "-m", "初始提交"
        ], in: url)
        return (client, url)
    }

    func testLFSPointer() throws {
        let hash = String(repeating: "ab", count: 32)
        let version = LFSPointer.versionLine
        let oid = "oid sha256:\(hash)"
        let pointer = "\(version)\n\(oid)\nsize 4294967296\n"
        for text in [pointer, pointer.replacingOccurrences(of: "\n", with: "\r\n")] {
            XCTAssertTrue(GitClient.isLFSPointer(Data(text.utf8)))
            let parsed = try XCTUnwrap(GitClient.parseLFSPointer(text))
            XCTAssertEqual(parsed.version, "https://git-lfs.github.com/spec/v1")
            XCTAssertEqual(parsed.oid, "sha256:\(hash)")
            XCTAssertEqual(parsed.sha256, hash)
            XCTAssertEqual(parsed.size, 4_294_967_296)
        }

        for text in [
            "普通文本", " \(pointer)", "\(version)\nsize 1", "\(version)\n\(oid)",
            "\(version)\noid sha256:abcd\nsize 1",
            "\(version)\noid sha256:\(String(repeating: "x", count: 64))\nsize 1",
            "\(version)\n\(oid)\nsize -1", pointer + oid, pointer + "size 0", pointer + version,
            pointer + "ext-0-test " + String(repeating: "a", count: 1024)
        ] {
            XCTAssertNil(GitClient.parseLFSPointer(text))
            XCTAssertFalse(GitClient.isLFSPointer(Data(text.utf8)))
        }
        XCTAssertFalse(GitClient.isLFSPointer(Data(pointer.utf8) + Data([0xff])))
    }

    func testSubmoduleStatus() async throws {
        let hash = String(repeating: "1234abcd", count: 5)
        let output = [
            " \(hash) libs/shared folder (heads/main)",
            "+\(hash) other (v1-2-g1234abc)",
            "-\(hash) not ready", "U\(hash) conflict", "无效行"
        ].joined(separator: "\n")
        let entries = SubmoduleStatus.parse(output)
        XCTAssertEqual(entries.map(\.state), [.clean, .modified, .uninitialized, .mergeConflict])
        XCTAssertEqual(entries.map(\.path), ["libs/shared folder", "other", "not ready", "conflict"])
        XCTAssertEqual(entries.map(\.describe), ["heads/main", "v1-2-g1234abc", nil, nil])
        XCTAssertTrue(entries.allSatisfy { $0.commitOID == hash })
        let (git, directory) = try await repository()
        let modules = try await git.submodules(in: directory)
        XCTAssertEqual(modules, [])
    }

    func testCommitSignature() async throws {
        let codes: [String: CommitSignatureStatus] = [
            "G": .good, "B": .bad, "U": .untrusted, "X": .untrusted, "Y": .untrusted,
            "N": .unsigned, "R": .bad, "E": .unknown, "?": .unknown
        ]
        for (code, status) in codes {
            let signature = CommitSignature.parse("\(code)\u{1f}测试用户\u{1f}A123\n")
            XCTAssertEqual(signature.status, status)
            XCTAssertEqual(signature.rawCode, code)
            XCTAssertEqual(signature.signer, "测试用户")
            XCTAssertEqual(signature.keyID, "A123")
        }
        let (git, directory) = try await repository()
        let signature = try await git.commitSignature(oid: "HEAD", in: directory)
        XCTAssertEqual(signature.status, .unsigned)
        XCTAssertNil(signature.signer)
        XCTAssertNil(signature.keyID)
    }

    func testUntrackedWarning() async throws {
        let (git, directory) = try await repository()
        try Data("ignored/\n".utf8).write(to: directory.appendingPathComponent(".gitignore"))
        _ = try await git.run(["add", ".gitignore"], in: directory)
        for path in ["src/a", "src/sub/b", "src/file name", "docs/d", "docs/e", "root", "ignored/f"] {
            let file = directory.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: file)
        }
        let below = try await git.largeUntrackedWarning(in: directory, threshold: 7)
        XCTAssertNil(below)
        let warning = try await git.largeUntrackedWarning(in: directory, threshold: 6)
        XCTAssertEqual(warning?.count, 6)
        XCTAssertEqual(warning?.topDirectories.map(\.path), ["src", "docs", "."])
        XCTAssertEqual(warning?.topDirectories.map(\.count), [3, 2, 1])
    }

    private func isolatedDefaults() throws -> UserDefaults {
        let suite = "Arvello.SecurityTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        return defaults
    }

    func testConfigurationRoundTrip() throws {
        let source = try isolatedDefaults()
        let target = try isolatedDefaults()
        let server = RemoteServer(alias: "测试", host: "git.example.org", user: "git", port: 2222)
        RemoteServerStore(defaults: source).save([server])
        RemoteProjectStore(defaults: source).save([server.id.uuidString: ["/srv/repo"]])
        source.set(["/a", "/b", "/b"], forKey: "arvello.repositories")
        target.set(["/local", "/a"], forKey: "arvello.repositories")
        source.set(true, forKey: "arvello.aiGeneration.enabled.v3")
        source.set("api", forKey: "arvello.aiGeneration.provider.v1")
        source.set("https://alice:private@example.org/v1?token=hidden", forKey: "arvello.aiGeneration.api.baseURL.v1")
        source.set("模型甲", forKey: "arvello.aiGeneration.api.model.v1")
        source.set("enabled", forKey: "arvello.aiGeneration.api.thinking.v1")
        source.set("模型乙", forKey: "arvello.aiGeneration.model.v1")
        source.set("模型丙", forKey: "arvello.aiReview.model.v1")
        source.set("high", forKey: "arvello.aiReview.reasoningEffort.v1")
        source.set("dark", forKey: "arvello.appearance")
        source.set("daily", forKey: "arvello.navigation.startup")
        source.set(["a@example.org"], forKey: "arvello.daily.authorEmails")
        source.set(false, forKey: "arvello.overview.autoRefresh")
        source.set("split", forKey: "arvello.diff.layout.v2")
        source.set(15.5, forKey: "arvello.diff.fontSize.v2")
        source.set("Xcode", forKey: "arvello.external.editor")
        source.set("opendiff", forKey: "arvello.external.mergeTool")
        for key in ["arvello.apiKey", "arvello.token", "arvello.external.password"] {
            source.set("不能导出", forKey: key)
        }

        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let data = try ConfigTransfer.exportJSON(from: source, now: date)
        let text = String(decoding: data, as: UTF8.self).lowercased()
        for fragment in ["apikey", "token", "password", "不能导出", "alice", "private", "hidden"] {
            XCTAssertFalse(text.contains(fragment))
        }
        let snapshot = try ConfigTransfer.decode(data)
        XCTAssertEqual(snapshot.schemaVersion, 1)
        XCTAssertEqual(snapshot.exportedAt, date)
        XCTAssertEqual(snapshot.ai.apiBaseURL, "https://example.org/v1")
        XCTAssertEqual(snapshot.ai.apiModel, "模型甲")
        XCTAssertEqual(snapshot.appearance.diffFontSize, 15.5)
        let result = try ConfigTransfer.importJSON(data, into: target)
        XCTAssertEqual(result.repositoryCount, 3)
        let restored = ConfigTransfer.exportSnapshot(from: target)
        XCTAssertEqual(restored.repositoryPaths, ["/local", "/a", "/b"])
        XCTAssertEqual(restored.remoteServers.map(\.asRemoteServer), [server])
        XCTAssertEqual(restored.remoteProjects[server.id.uuidString], ["/srv/repo"])
        XCTAssertEqual(restored.ai, snapshot.ai)
        XCTAssertEqual(restored.appearance, snapshot.appearance)
        XCTAssertEqual(restored.externalToolPreferences["arvello.external.editor"], "Xcode")
        XCTAssertEqual(restored.externalToolPreferences["arvello.external.mergeTool"], "opendiff")
    }

    func testConfigurationImportValidation() throws {
        let defaults = try isolatedDefaults()
        defaults.set(["/old"], forKey: "arvello.repositories")
        var snapshot = ConfigTransfer.exportSnapshot(from: defaults)
        snapshot.repositoryPaths = ["/new", "/new"]
        snapshot.externalToolPreferences = ["grove.external.editor": "Xcode", "api_key": "隐藏", "TOKEN": "隐藏", "other": "忽略"]
        snapshot.appearance.diffFontSize = 100
        snapshot.remoteServers = [.init(RemoteServer(host: "-invalid"))]
        let result = try ConfigTransfer.importSnapshot(snapshot, into: defaults, mergeRepositories: false)
        XCTAssertEqual(defaults.string(forKey: "arvello.external.editor"), "Xcode")
        XCTAssertEqual(Set(result.skippedSensitiveKeys), ["api_key", "TOKEN"])
        XCTAssertEqual(result.remoteServerCount, 0)
        XCTAssertNil(defaults.object(forKey: "api_key"))
        XCTAssertNil(defaults.object(forKey: "other"))
        XCTAssertEqual(defaults.stringArray(forKey: "arvello.repositories"), ["/new"])
        XCTAssertEqual(defaults.double(forKey: DiffReading.fontSizeKey), DiffReading.maxFontSize)
        XCTAssertEqual(ConfigTransfer.sanitizeBaseURL("https://u:p@host:8443/api"), "https://host:8443/api")
        for key in ["api-key", "Secret", "passwd", "cookie", "Authorization", "private_key", "Keychain", "Bearer", "credential"] {
            XCTAssertTrue(ConfigTransfer.isSensitiveKey(key))
        }
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: ConfigTransfer.encode(snapshot)) as? [String: Any])
        json["password"] = "隐藏"
        let imported = try ConfigTransfer.importJSON(JSONSerialization.data(withJSONObject: json), into: defaults)
        XCTAssertEqual(imported.skippedSensitiveKeys, ["password"])
        XCTAssertNil(defaults.object(forKey: "password"))
        snapshot.schemaVersion = 2
        XCTAssertThrowsError(try ConfigTransfer.importSnapshot(snapshot, into: defaults))
        XCTAssertThrowsError(try ConfigTransfer.decode(Data(#"{"schemaVersion":2}"#.utf8))) { error in
            guard case ConfigTransferError.unsupportedSchemaVersion(2) = error else {
                return XCTFail("未返回预期的版本错误")
            }
        }
    }

    private static let pullJSON = """
    {"id":1,"number":8,"title":"修复","body":"说明","state":"open","draft":false,"merged":false,
     "mergeable":true,"html_url":"https://git.example.org/org/demo/pulls/8",
     "created_at":"2026-01-02T10:00:00Z","updated_at":"2026-01-02T10:00:01.123Z",
     "additions":3,"deletions":1,"changed_files":2,"user":{"id":1,"login":"lin","full_name":"小林"},
     "labels":[{"id":1,"name":"修复","color":"#eeeeee"}],
     "head":{"ref":"topic","label":"lin:topic","sha":"abc","repo_id":2},"base":{"ref":"main","repo_id":1}}
    """

    private static let closedJSON = """
    [{"number":9,"title":"已关闭","state":"closed","merged":false},
     {"number":10,"title":"已合并","state":"closed","merged":true}]
    """

    func testGiteaMapping() throws {
        let data = Data(Self.pullJSON.utf8)
        let pull = try GiteaClient.decodePullRequest(data)
        let mapped = pull.asPullRequest()
        XCTAssertEqual(mapped.status, .open)
        XCTAssertEqual(mapped.author?.name, "小林")
        XCTAssertEqual(mapped.headRefName, "topic")
        XCTAssertEqual(mapped.baseRefName, "main")
        XCTAssertEqual(mapped.headRefOid, "abc")
        XCTAssertEqual(mapped.headRepositoryOwner?.login, "lin")
        XCTAssertTrue(mapped.isCrossRepository)
        XCTAssertEqual(mapped.labels.first?.color, "eeeeee")
        XCTAssertEqual(mapped.changedFiles, 2)
        XCTAssertEqual(mapped.updatedAt.timeIntervalSince(try XCTUnwrap(mapped.createdAt)), 1.123, accuracy: 0.001)
        let draft = Self.pullJSON.replacingOccurrences(of: #""draft":false"#, with: #""draft":true"#)
        XCTAssertEqual(try GiteaClient.decodePullRequest(Data(draft.utf8)).asPullRequest().status, .draft)
        let closed = try GiteaClient.decodePullRequests(Data(Self.closedJSON.utf8))
        XCTAssertEqual(closed.map { $0.asPullRequest().status }, [.closed, .merged])

        let comments = Data(#"[{"id":6,"body":"通过","user":{"login":"lin"},"created_at":"2026-02-01T00:00:00Z"}]"#.utf8)
        let note = try XCTUnwrap(GiteaClient.decodeComments(comments).first?.asReviewNote())
        XCTAssertEqual(note.id, "6")
        XCTAssertEqual(note.authorName, "lin")
        XCTAssertEqual(note.body, "通过")
        XCTAssertFalse(note.isSystem)
        let statuses = """
        [{"status":"success","context":"编译","target_url":"https://example.org/build"},{"status":"pending"},
         {"status":"failure"},{"status":"error"},{"status":"warning"}]
        """
        let combined = Data("""
        {"state":"failure","sha":"abc","statuses":\(statuses)}
        """.utf8)
        let checks = try GiteaClient.decodeCombinedStatus(combined).asStatusChecks()
        XCTAssertEqual(checks.map(\.outcome), [.success, .pending, .failure, .failure, .failure])
        XCTAssertEqual(checks.first?.displayName, "编译")
        XCTAssertEqual(pull.asPullRequest(statusChecks: checks).statusCheckRollup, checks)
        XCTAssertEqual(try GiteaClient.decodeCommitStatuses(Data(statuses.utf8)).count, 5)
    }

    func testGiteaHostsAndRequests() async throws {
        let config = GiteaServerConfig(baseURL: try XCTUnwrap(URL(string: "https://gitea.example.org:3000/git/")),
                                       owner: "org", repo: "a b", token: "test-only")
        let remote = try XCTUnwrap(GitRemote.parse("https://gitea.example.org:3000/git/org/demo.git"))
        XCTAssertTrue(GiteaHostMatcher.matchesHost(remote, configuredHosts: ["GITEA.EXAMPLE.ORG:3000"]))
        XCTAssertTrue(GiteaHostMatcher.matchesServer(remote, baseURL: config.baseURL))
        XCTAssertTrue(GiteaHostMatcher.inferLikelyGiteaHost(remote))
        XCTAssertFalse(config.matches(remote: remote))
        XCTAssertFalse(GiteaHostMatcher.matchesHost(remote, configuredHosts: ["other.example.org"]))
        let encoded = try JSONEncoder().encode(config)
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("test-only"))
        XCTAssertNil(try JSONDecoder().decode(GiteaServerConfig.self, from: encoded).token)

        let client = GiteaClient(config: config) { request in
            let url = try XCTUnwrap(request.url)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "token test-only")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/json")
            let prefix = "https://gitea.example.org:3000/git/api/v1/repos/org/a%20b/"
            XCTAssertTrue(url.absoluteString.hasPrefix(prefix))
            let json: String
            switch url.lastPathComponent {
            case "pulls":
                XCTAssertEqual(request.httpMethod, "GET")
                XCTAssertEqual(url.absoluteString, prefix + "pulls?state=closed&page=2&limit=5")
                json = SecurityEcosystemTests.closedJSON
            case "comments":
                XCTAssertEqual(request.httpMethod, "POST")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
                XCTAssertEqual(url.absoluteString, prefix + "issues/10/comments")
                let payload = try JSONDecoder().decode([String: String].self, from: XCTUnwrap(request.httpBody))
                XCTAssertEqual(payload["body"], "收到")
                json = #"{"id":12,"body":"收到"}"#
            case "merge":
                XCTAssertEqual(request.httpMethod, "POST")
                let object = try JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody))
                let payload = try XCTUnwrap(object as? [String: Any])
                XCTAssertEqual(payload["Do"] as? String, "squash")
                XCTAssertEqual(payload["delete_branch_after_merge"] as? Bool, true)
                json = ""
            case "status":
                XCTAssertEqual(url.absoluteString, prefix + "commits/feature%2Fa%3Fb%23c/status")
                json = #"{"state":"success","sha":"abc","statuses":[]}"#
            default:
                throw GiteaClientError.invalidURL
            }
            return (Data(json.utf8), try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)))
        }
        let merged = try await client.listPullRequests(state: .merged, page: 2, limit: 5)
        XCTAssertEqual(merged.map(\.number), [10])
        let created = try await client.createComment(number: 10, body: "收到")
        XCTAssertEqual(created.id, 12)
        try await client.mergePullRequest(number: 10, strategy: .squash, deleteBranch: true)
        let status = try await client.commitStatus(ref: "feature/a?b#c")
        XCTAssertEqual(status.sha, "abc")
    }

    func testGitOperationHistoryTitles() {
        let cases: [([String], String?)] = [
            (["stash", "push"], "贮藏管理"),
            (["stash", "apply", "stash@{0}"], "贮藏管理"),
            (["stash", "pop", "stash@{0}"], "贮藏管理"),
            (["stash", "drop", "stash@{0}"], "贮藏管理"),
            (["stash"], "贮藏管理"),
            (["stash", "list"], nil),
            (["stash", "show", "-p", "stash@{0}"], nil),
            (["switch", "--", "main"], "切换分支"),
            (["branch", "-m", "--", "old", "new"], "重命名分支"),
            (["branch", "-M", "--", "old", "new"], "重命名分支"),
            (["branch", "-D", "--", "feat"], "强制删除本地分支"),
            (["branch", "-d", "--", "feat"], "删除本地分支"),
            (["reset", "--soft", "HEAD~1"], "重置提交"),
            (["reset", "--mixed", "HEAD~1"], "重置提交"),
            (["reset", "--hard", "HEAD~1"], "重置提交"),
            (["--literal-pathspecs", "reset", "--quiet", "--", "a.txt"], "取消暂存"),
        ]
        for (arguments, expected) in cases {
            XCTAssertEqual(GitOperationHistory.title(for: arguments), expected, arguments.joined(separator: " "))
        }
    }

    func testSSHTransportHostKeyPolicy() {
        var server = RemoteServer()
        server.host = "dev.example.com"
        let transport = SSHTransport(sshExecutable: URL(fileURLWithPath: "/usr/bin/ssh"), server: server)
        let strict = transport.withHostKeyPolicy(.strict)
        XCTAssertEqual(transport.hostKeyPolicy, .acceptNew)
        XCTAssertTrue(transport.sshArguments(script: "true").contains("StrictHostKeyChecking=accept-new"))
        XCTAssertEqual(strict.hostKeyPolicy, .strict)
        let arguments = strict.sshArguments(script: "true")
        XCTAssertTrue(arguments.contains("StrictHostKeyChecking=yes"))
        XCTAssertFalse(arguments.contains("StrictHostKeyChecking=accept-new"))
        XCTAssertTrue(arguments.contains("ControlPath=none"))
    }

    func testSSHParsingAndValidation() throws {
        typealias Verifier = SSHHostKeyVerifier
        let lines = Verifier.sanitizeHostKeyLines(from: """
          # 忽略注释
          [host]:2222 ssh-rsa AAAA
        [host]:2222 ssh-ed25519 BBBB
        无效\u{0}行

        [host]:2222 ecdsa-sha2-nistp256 CCCC
        """)
        XCTAssertEqual(lines.count, 3)
        let fingerprints = Verifier.parseFingerprints(from: """
        # 主机
        256 SHA256:abc [host]:2222 (ED25519)
        3072 SHA256:def [host]:2222 (RSA)

        256 SHA256:ghi [host]:2222 (ECDSA)
        """, hostKeyLines: lines)
        XCTAssertEqual(fingerprints.map(\.keyType), ["ED25519", "RSA", "ECDSA"])
        XCTAssertEqual(fingerprints.map(\.bits), [256, 3072, 256])
        XCTAssertEqual(fingerprints.first?.comment, "[host]:2222")
        XCTAssertEqual(fingerprints.first?.fingerprint, "SHA256:abc")
        XCTAssertEqual(fingerprints.first?.hostKeyLine, "[host]:2222 ssh-ed25519 BBBB")
        XCTAssertEqual(Verifier.hostPattern(host: "host", port: 22), "host")
        XCTAssertEqual(Verifier.hostPattern(host: "host", port: 2222), "[host]:2222")
        for address in ["::1", "[::1]"] {
            XCTAssertEqual(Verifier.hostPattern(host: address, port: 2222), "[::1]:2222")
        }
        for host in ["", "-bad", "git@host", "a b", "a\tb", "a\nb", "a\u{0}b", "a,b", "*.org"] {
            XCTAssertThrowsError(try Verifier.validate(host: host, port: 22))
        }
        for port in [-1, 0, 65536] {
            XCTAssertThrowsError(try Verifier.validate(host: "host", port: port))
        }
    }

    func testSSHTrustPermissionsAndMismatch() throws {
        let directory = try temporaryDirectory().appendingPathComponent(".ssh", isDirectory: true)
        let url = directory.appendingPathComponent("known_hosts")
        let verifier = SSHHostKeyVerifier(knownHostsURL: url)
        let line = "host ssh-ed25519 AAAA"
        let key = SSHHostKeyFingerprint(keyType: "ED25519", bits: 256, fingerprint: "SHA256:abc",
                                        comment: "host", hostKeyLine: line)
        func challenge(mismatch: Bool) -> SSHHostKeyChallenge {
            SSHHostKeyChallenge(host: "host", port: 22, hostPattern: "host", keys: [key],
                                isMismatch: mismatch, existingFingerprints: mismatch ? ["SHA256:old"] : [])
        }
        func permissions(_ url: URL) throws -> Int {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            return try XCTUnwrap(attributes[.posixPermissions] as? NSNumber).intValue
        }
        try verifier.trust(challenge(mismatch: false))
        try verifier.trust(challenge(mismatch: false))
        XCTAssertEqual(try permissions(directory), 0o700)
        XCTAssertEqual(try permissions(url), 0o600)
        XCTAssertThrowsError(try verifier.trust(challenge(mismatch: true)))
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), line + "\n")
    }
}
