import XCTest
@testable import Arvello

@MainActor
final class CommandPaletteTests: XCTestCase {
    func testSearchAcrossCopiesAndRejectExpiredDestination() async throws {
        let defaults = "arvello.commands.\(UUID())"
        let suite = try XCTUnwrap(UserDefaults(suiteName: defaults))
        defer { suite.removePersistentDomain(forName: defaults) }
        let app = AppModel(navigation: AppNavigationState(defaults: suite))
        let git = GitClient(executable: URL(fileURLWithPath: "/usr/bin/git"), environment: [:])
        let repositories = ["first", "second"].map { name -> RepositoryModel in
            let repo = RepositoryModel(root: URL(fileURLWithPath: "/tmp/\(name)/Arvello"), git: git, app: app)
            repo.worktrees = [Worktree(path: repo.root, head: nil, branch: "feature/search", isBare: false,
                isDetached: false, lockReason: nil, prunableReason: nil)]
            return repo
        }
        app.repositories = repositories
        let commands = app.paletteEntries
        XCTAssertEqual(Set(commands.map(\.id)).count, commands.count)
        let item = try XCTUnwrap(commands.matches("SECOND search").first)
        await app.runPaletteCommand(item.id)
        XCTAssertEqual(app.selection, .worktree(repository: repositories[1].id, worktree: repositories[1].root))
        repositories[1].worktrees = []
        app.selection = nil
        await app.runPaletteCommand(item.id)
        XCTAssertNil(app.selection)
        XCTAssertTrue(commands.matches("没有这种命令").isEmpty)
        XCTAssertEqual(commands.matches("工作台").first?.id, .workspace)
    }

    func testCommandOpensLoadedRequestAndRejectsChangedOrigin() async throws {
        let defaults = "arvello.commands.\(UUID())"
        let suite = try XCTUnwrap(UserDefaults(suiteName: defaults))
        defer { suite.removePersistentDomain(forName: defaults) }
        let app = AppModel(navigation: AppNavigationState(defaults: suite))
        let repo = RepositoryModel(root: URL(fileURLWithPath: "/tmp/Arvello"),
            git: GitClient(executable: URL(fileURLWithPath: "/usr/bin/git"), environment: [:]), app: app)
        repo.origin = GitRemote.parse("https://github.com/example/Arvello.git")
        let pr = PullRequest(number: 14, title: "完善命令搜索", state: "OPEN", isDraft: false,
            headRefName: "feature", baseRefName: "main", url: "https://github.com/example/Arvello/pull/14",
            author: nil, updatedAt: Date(), additions: 0, deletions: 0, changedFiles: 0, isCrossRepository: false, labels: [])
        repo.pullRequests = [pr]
        app.repositories = [repo]
        let command = try XCTUnwrap(app.paletteEntries.matches("#14 搜索").first)
        await app.runPaletteCommand(command.id)
        XCTAssertEqual(app.navigation.route?.pullRequest?.number, 14)
        app.navigation.route = nil
        repo.origin = GitRemote.parse("https://github.com/other/Arvello.git")
        await app.runPaletteCommand(command.id)
        XCTAssertNil(app.navigation.route)
    }
}
