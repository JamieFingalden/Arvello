import Foundation
import XCTest
@testable import Arvello

final class ForgeProjectContextTests: XCTestCase {
    @MainActor
    private func withCommands(_ work: @MainActor (URL, GitClient, URL, URL) async throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let ssh = folder.appendingPathComponent("ssh")
        let cli = folder.appendingPathComponent("cli")
        let log = folder.appendingPathComponent("log")
        let origin = folder.appendingPathComponent("origin")
        try """
        #!/bin/sh
        cat "\(origin.path)"
        """.write(to: ssh, atomically: true, encoding: .utf8)
        try """
        #!/bin/sh
        if [ "$1" = config ]; then exit 1; fi
        printf '%s|%s|%s|%s|%s\\n' "$PWD" "$GH_HOST" "$GH_REPO" "$GITLAB_HOST" "$*" >> "\(log.path)"
        case "$*" in
          *"api user"*) printf 'tester' ;;
          *"workflow list"*) printf '[{"id":17,"name":"构建","path":".github/workflows/build.yml"}]' ;;
          *"workflow run"*) grep -q '"env":"isolated"' || exit 1 ;;
          *) printf '[]' ;;
        esac
        """.write(to: cli, atomically: true, encoding: .utf8)
        for file in [ssh, cli] {
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        }
        let git = GitClient(transport: SSHTransport(sshExecutable: ssh, server: RemoteServer(host: "builder.invalid")))
        try await work(cli, git, log, origin)
    }

    @MainActor
    func testRemoteOnlyProjectSharesPlatformStateAndRoutesByMachine() async throws {
        try await withCommands { cli, git, log, origin in
            let suite = "arvello-remote-route-\(UUID())"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let app = AppModel(github: GitHubClient(executable: cli, environment: [:]),
                               navigation: AppNavigationState(defaults: defaults))
            let raw = "git@github.com:org/Arvello.git"
            try raw.write(to: origin, atomically: true, encoding: .utf8)
            let root = URL(fileURLWithPath: "/unmounted/\(UUID())")
            @MainActor func copy(_ host: String, _ remote: String) -> RepositoryModel {
                let repo = RepositoryModel(root: root, git: git, app: app, server: .init(host: host))
                repo.origin = GitRemote.parse(remote)
                repo.hasRemote = true
                repo.hasOrigin = true
                repo.resolveForgeMetadata()
                return repo
            }
            let first = copy("first", raw)
            let second = copy("second", "ssh://git@github.com:2222/org/Arvello.git")
            let other = copy("third", "git@github.com:org/other.git")
            app.remoteRepositories = [first, second, other]
            XCTAssertNil(first.pullRequestUnavailableReason)
            XCTAssertEqual(first.slug, "org/Arvello")
            XCTAssertEqual(first.platformCopies.count, 2)
            XCTAssertEqual(first.reviewRoot, second.reviewRoot)
            XCTAssertNotEqual(first.reviewRoot, other.reviewRoot)
            XCTAssertNotEqual(first.reviewRoot, root)
            XCTAssertEqual(app.platformProjects.count, 2)
            await first.refreshPullRequests()
            XCTAssertTrue(second.hasLoadedOpenPullRequests)
            XCTAssertFalse(other.hasLoadedOpenPullRequests)
            let request = PullRequest(number: 37, title: "远程项目", state: "OPEN", isDraft: false, headRefName: "feature",
                baseRefName: "main", url: "https://github.com/org/Arvello/pull/37", author: nil,
                updatedAt: Date(), additions: 0, deletions: 0, changedFiles: 0,
                isCrossRepository: false, labels: [])
            first.updateOpenPullRequests([request], fromOrigin: first.origin)
            XCTAssertEqual(second.pullRequests.first?.number, 37)
            let late = RepositoryModel(root: root, git: git, app: app, server: .init(host: "late"))
            app.remoteRepositories.append(late)
            late.origin = GitRemote.parse(raw)
            late.resolveForgeMetadata()
            XCTAssertEqual(late.pullRequests.first?.number, 37)
            var approved = request
            approved.viewerHasApproved = true
            second.mergeDetailIntoList(approved, fromOrigin: second.origin)
            XCTAssertEqual(late.listPullRequests.first?.viewerHasApproved, true)
            XCTAssertEqual(first.pullRequests.first?.viewerHasApproved, true)
            XCTAssertTrue(other.pullRequests.isEmpty)
            let command = try XCTUnwrap(app.paletteEntries.first {
                if case .request(let id, _, 37) = $0.id { return id == second.id }
                return false
            })
            await app.runPaletteCommand(command.id)
            XCTAssertEqual(app.navigation.route?.repository, second.id)
            XCTAssertEqual(app.navigation.route?.pullRequest?.number, 37)
            XCTAssertFalse(try String(contentsOf: log, encoding: .utf8).contains(root.path))
        }
    }

    @MainActor
    func testGitHubEnterpriseWithoutLocalCheckoutAndOriginChange() async throws {
        try await withCommands { cli, git, log, origin in
            let root = URL(fileURLWithPath: "/srv/missing/\(UUID())")
            let raw = "https://hub.example:8443/org/Arvello.git"
            let target = try XCTUnwrap(ForgeProjectContext(kind: .github, origin: GitRemote.parse(raw), root: root, git: git))
            let forge = GitHubClient(executable: cli, environment: [:]).bound(to: target)
            _ = try await forge.pullRequests(in: root, limit: 10)
            _ = try await forge.pipelines(in: root, limit: 10)
            let user = try await forge.currentUser(in: root)
            XCTAssertEqual(user, "tester")
            try raw.write(to: origin, atomically: true, encoding: .utf8)
            try await forge.comment(number: 7, body: "正文", in: root)
            let items = try await forge.workflows(in: root)
            let workflow = try XCTUnwrap(items.first)
            try await forge.runPipeline(ref: "release/test", workflow: workflow.id, inputs: ["env":"isolated"], in: root)
            try await forge.retryJob(jobID: 22, in: root)
            let output = try String(contentsOf: log, encoding: .utf8)
            XCTAssertTrue(output.contains("/|hub.example:8443|hub.example:8443/org/Arvello|"))
            XCTAssertTrue(output.contains("pr comment 7"))
            XCTAssertTrue(output.contains("repos/org/Arvello/actions/jobs/22/rerun --method POST"))
            XCTAssertTrue(output.contains("workflow run 17 --ref release/test --json"))
            XCTAssertFalse(output.contains("isolated"))
            XCTAssertFalse(output.contains(root.path))
            try "https://hub.example:8443/team/other.git".write(to: origin, atomically: true, encoding: .utf8)
            do {
                try await forge.cancelPipeline(id: 42, in: root)
                XCTFail("来源变化后不能操作原流水线")
            } catch ForgeProjectContext.Failure.originChanged {}
            XCTAssertEqual(try String(contentsOf: log, encoding: .utf8), output)
        }
    }

    @MainActor
    func testGitLabNestedGroupAndUnavailableOrigin() async throws {
        try await withCommands { cli, git, log, origin in
            let root = URL(fileURLWithPath: "/srv/missing/\(UUID())")
            let raw = "http://lab.example:8929/org/sub/Arvello.git"
            let target = try XCTUnwrap(ForgeProjectContext(kind: .gitlab, origin: GitRemote.parse(raw), root: root, git: git))
            let forge = GitLabClient(executable: cli, environment: [:]).bound(to: target)
            _ = try await forge.pipelines(in: root, limit: 10)
            do {
                try await forge.retryPipeline(id: 3, in: root)
                XCTFail("离线时禁止写入")
            } catch ForgeProjectContext.Failure.originChanged {}
            try raw.write(to: origin, atomically: true, encoding: .utf8)
            try await forge.cancelPipeline(id: 3, in: root)
            try await forge.merge(number: 19, strategy: .merge, deleteBranch: false, in: root)
            let output = try String(contentsOf: log, encoding: .utf8)
            XCTAssertTrue(output.contains("|lab.example:8929|api projects/org%2Fsub%2FArvello/pipelines"))
            XCTAssertTrue(output.contains("pipelines/3/cancel"))
            XCTAssertTrue(output.contains("--repo org/sub/Arvello"))
            XCTAssertFalse(output.contains("/retry"))
            XCTAssertFalse(output.contains(root.path))
        }
    }
}
