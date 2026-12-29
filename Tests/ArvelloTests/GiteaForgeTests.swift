import Foundation
import XCTest
@testable import Arvello

final class GiteaForgeTests: XCTestCase {
    private let directory = URL(fileURLWithPath: "/")
    private static let pull = #"{"number":7,"title":"修复","state":"open","head":{"ref":"topic","sha":"abc","repo_id":1},"base":{"ref":"main","repo_id":1},"requested_reviewers":[{"login":"sam"}]}"#

    private func client(_ handle: @escaping @Sendable (URLRequest) throws -> String) -> GiteaClient {
        let config = GiteaServerConfig(baseURL: URL(string: "https://git.example.org")!,
                                       owner: "o", repo: "r", token: "test-only")
        return GiteaClient(config: config) { request in
            let url = try XCTUnwrap(request.url)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "token test-only")
            XCTAssertEqual(url.host, "git.example.org")
            return (Data(try handle(request).utf8), try XCTUnwrap(HTTPURLResponse(
                url: url, statusCode: 200, httpVersion: nil, headerFields: nil)))
        }
    }

    func testRegistryChecksSchemePortPrefixAndAmbiguousSSH() throws {
        for invalid in ["http://git.example.org", "https://a:b@git.example.org",
                        "https://git.example.org?token=bad", "https://git.example.org/../x"] {
            XCTAssertNil(GiteaServers.parse(invalid))
        }
        let server = try XCTUnwrap(GiteaServers.parse("https://GIT.example.org:8443/git/"))
        XCTAssertEqual(server.absoluteString, "https://git.example.org:8443/git")
        let registry = ForgeRegistry(github: nil, gitlab: nil, githubHosts: [], gitlabHosts: ["git.example.org"],
                                     gitea: .init(urls: [server]))
        XCTAssertEqual(registry.client(for: GitRemote.parse("https://git.example.org:8443/git/o/r.git"))?.kind, .gitea)
        XCTAssertNil(registry.client(for: GitRemote.parse("https://git.example.org/git/o/r.git")))
        XCTAssertNil(registry.client(for: GitRemote.parse("https://git.example.org:8443/wrong/o/r.git")))
        XCTAssertEqual(registry.client(for: GitRemote.parse("git@codeberg.org:o/r.git"))?.kind, .gitea)
        let remote = try XCTUnwrap(GitRemote.parse("git@git.example.org:o/r.git"))
        XCTAssertEqual(registry.gitea.client(for: remote)?.config.repo, "r")
        let ambiguous = GiteaServers(urls: [server, URL(string: "https://git.example.org")!])
        XCTAssertNil(ambiguous.client(for: remote))
    }

    func testUserPullLinkStatusAndDiff() async throws {
        let client = client { request in
            XCTAssertEqual(request.httpMethod, "GET")
            switch request.url?.path {
            case "/api/v1/user": return #"{"login":"jamie"}"#
            case "/api/v1/repos/o/r/pulls": return "[\(Self.pull)]"
            case "/api/v1/repos/o/r/pulls/7": return Self.pull
            case "/api/v1/repos/o/r/commits/abc/status":
                return #"{"state":"success","sha":"abc","statuses":[{"status":"success","context":"ci"}]}"#
            case "/api/v1/repos/o/r/pulls/7.diff":
                return "diff --git a/a b/a\n--- a/a\n+++ b/a\n@@ -1 +1 @@\n-old\n+new\n"
            default: throw GiteaClientError.invalidURL
            }
        }
        let login = try await client.currentUser(in: directory)
        XCTAssertEqual(login, "jamie")
        let linked = await client.linkedPullRequest(branch: "topic", defaultBranch: "main", in: directory)
        XCTAssertEqual(linked?.forge, .gitea)
        XCTAssertEqual(linked?.reviewRequests?.first?.login, "sam")
        let detail = try await client.pullRequest(number: 7, in: directory)
        XCTAssertEqual(detail.statusCheckRollup?.first?.state, "SUCCESS")
        let diff = try await client.pullRequestDiff(number: 7, in: directory)
        XCTAssertEqual(diff.first?.displayPath, "a")
    }

    func testReviewThreadsAndInlineWrite() async throws {
        let client = client { request in
            switch (request.httpMethod, request.url?.path) {
            case ("GET", "/api/v1/repos/o/r/issues/7/comments"):
                return #"[{"id":10,"body":"评论"}]"#
            case ("GET", "/api/v1/repos/o/r/pulls/7/reviews"):
                return #"[{"id":10,"body":"评审","comments_count":1}]"#
            case ("GET", "/api/v1/repos/o/r/pulls/7/reviews/10/comments"):
                return #"[{"id":10,"body":"行内评论","path":"a","position":1}]"#
            case ("GET", "/api/v1/repos/o/r/pulls/7"): return Self.pull
            case ("POST", "/api/v1/repos/o/r/pulls/7/reviews"):
                let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
                XCTAssertEqual(payload["event"] as? String, "COMMENT")
                XCTAssertEqual(payload["commit_id"] as? String, "abc")
                let comment = try XCTUnwrap((payload["comments"] as? [[String: Any]])?.first)
                XCTAssertEqual(comment["new_position"] as? Int, 1)
                XCTAssertEqual(comment["path"] as? String, "a")
                return "{}"
            default: throw GiteaClientError.invalidURL
            }
        }
        let threads = try await client.reviewThreads(number: 7, in: directory)
        XCTAssertEqual(Set(threads.map(\.id)).count, 3)
        XCTAssertFalse(threads.contains(where: \.isResolvable))
        XCTAssertEqual(threads.first(where: \.isInline)?.line, 1)
        let file = try XCTUnwrap(DiffParser.parse("diff --git a/a b/a\n--- a/a\n+++ b/a\n@@ -1 +1 @@\n-old\n+new\n").first)
        let line = try XCTUnwrap(file.hunks.first?.lines.last)
        let location = try XCTUnwrap(ReviewLocation(file: file, line: line, isOldSide: false))
        try await client.createDiscussion(number: 7, body: "建议", location: location, expectedHead: "abc", in: directory)
        do {
            try await client.createDiscussion(number: 7, body: "建议", location: location, expectedHead: "old", in: directory)
            XCTFail("代码更新后不应继续写入")
        } catch ReviewDiscussionError.changedHead {}
    }

    func testChangedOriginStopsWriteBeforeHTTP() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let git = try await GitClient.resolve()
        _ = try await git.run(["init", "-q"], in: root)
        _ = try await git.run(["remote", "add", "origin", "git@git.example.org:o/another.git"], in: root)
        let context = try XCTUnwrap(ForgeProjectContext(kind: .gitea, origin: GitRemote.parse("git@git.example.org:o/r.git"),
                                                        root: root, git: git))
        let forge = client { _ in XCTFail("不应向原项目发出请求"); return "" }.bound(to: context)
        do {
            try await forge.close(number: 7, in: root)
            XCTFail("应拒绝旧仓库写入")
        } catch ForgeProjectContext.Failure.originChanged {}
    }

    func testActionsAndReadOnlyControls() async throws {
        let client = client { request in
            switch request.url?.path {
            case "/api/v1/repos/o/r/actions/runs":
                return #"{"workflow_runs":[{"id":8,"status":"completed","conclusion":"success","head_branch":"main","head_sha":"abc"},{"id":7,"status":"failure","prettyref":"topic","commit_sha":"xyz"}]}"#
            case "/api/v1/repos/o/r/actions/runs/8/jobs":
                return #"{"jobs":[{"id":42,"name":"测试","status":"completed","conclusion":"success"}]}"#
            case "/api/v1/repos/o/r/actions/jobs/42/logs": return "任务完成"
            default: throw GiteaClientError.invalidURL
            }
        }
        let runs = try await client.pipelines(in: directory, limit: 50)
        XCTAssertEqual(runs.map(\.status), [.success, .failed])
        let jobs = try await client.jobs(pipelineID: 8, in: directory)
        XCTAssertEqual(jobs.first?.id, 42)
        let log = try await client.jobLog(jobID: 42, in: directory)
        XCTAssertEqual(log, "任务完成")
        XCTAssertFalse(client.kind.supportsCIControl)
        do {
            try await client.retryPipeline(id: 8, in: directory)
            XCTFail("不应允许重试")
        } catch GiteaClientError.unsupported {}
    }
}
