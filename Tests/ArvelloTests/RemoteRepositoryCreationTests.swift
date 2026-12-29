import XCTest
@testable import Arvello

final class RemoteRepositoryCreationTests: XCTestCase {
    func testGitHubCreatesFromCurrentRepositoryWithoutImplicitPush() {
        let request = NewRemoteRepository(
            kind: .github,
            path: "team/arvello",
            description: "工作树客户端",
            host: "github.example.com",
            visibility: .privateRepository
        )

        XCTAssertEqual(
            GitHubClient.createRepositoryArguments(request),
            [
                "repo", "create", "team/arvello", "--private",
                "--source", ".", "--remote", "origin",
                "--description", "工作树客户端"
            ]
        )
    }

    func testGitLabCreatesAndConnectsOriginWithoutEmptyDescription() {
        let request = NewRemoteRepository(
            kind: .gitlab,
            path: "team/arvello",
            description: "  ",
            host: "gitlab.example.com",
            visibility: .publicRepository
        )

        XCTAssertEqual(
            GitLabClient.createRepositoryArguments(request),
            ["repo", "create", "team/arvello", "--public", "--remoteName", "origin"]
        )
    }
}
