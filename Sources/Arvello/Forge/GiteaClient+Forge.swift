import Foundation

extension GiteaClient: ProjectScopedForge {
    var kind: ForgeKind { .gitea }

    func user() async throws -> GiteaUser {
        try await Self.decode(request(["user"], global: true))
    }

    func isAuthenticated() async -> Bool { (try? await user()) != nil }
    func configuredHosts() async -> Set<String> { [GiteaServers.host(config.baseURL)] }
    func currentUser(in directory: URL) async throws -> String? { try await user().login }

    func repositorySlug(in directory: URL) async -> String? {
        if let project { return project.origin.slug }
        guard let git = try? await GitClient.resolve(), let raw = await git.remoteURL(in: directory),
              let origin = GitRemote.parse(raw), config.matches(remote: origin) else { return nil }
        return origin.slug
    }

    func createRepository(_ input: NewRemoteRepository, in directory: URL) async throws {
        guard project == nil, input.host == config.baseURL.absoluteString, input.kind == kind else {
            throw ForgeProjectContext.Failure.invalidProject
        }
        let parts = input.path.split(separator: "/", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count), let name = parts.last,
              parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.hasPrefix("-") &&
                  $0.allSatisfy { $0.isLetter || $0.isNumber || "._-".contains($0) } }) else {
            throw RemoteRepositoryCreationError.invalidPath
        }
        let git = try await GitClient.resolve()
        guard await git.remoteURL(in: directory) == nil else { throw RemoteRepositoryCreationError.originAlreadyExists }
        let login = try await user().login
        let owner = parts.count == 2 ? String(parts[0]) : login
        let path = owner.lowercased() == login.lowercased() ? ["user", "repos"] : ["orgs", owner, "repos"]
        let data = try JSONSerialization.data(withJSONObject: [
            "name": String(name), "description": input.description, "private": input.visibility == .privateRepository
        ])
        _ = try await request(path, body: data, global: true)
        // 以用户指定的地址构造 origin，不采用响应里可能指向其他服务器的克隆地址。
        let url = config.baseURL.appendingPathComponent(owner).appendingPathComponent("\(name).git")
        _ = try await git.run(["remote", "add", "origin", url.absoluteString], in: directory)
    }

    func pullRequests(in directory: URL, limit: Int, state: PullRequestListState) async throws -> [PullRequest] {
        guard limit > 0 else { return [] }
        var results: [PullRequest] = []
        let size = min(50, max(10, limit))
        // 服务端把已合并归在关闭列表内。按未过滤的页长判断是否还有下一页。
        var previous: Int?
        for page in 1...100 {
            let items = try await pullPage(state: state, page: page, limit: size)
            guard let first = items.first, first.number != previous else { break }
            previous = first.number
            for item in items {
                if state == .merged && item.merged != true || state == .closed && item.merged == true { continue }
                results.append(item.asPullRequest())
                if results.count == limit { return results }
            }
            if items.count < size { break }
        }
        return results
    }

    func pullRequest(number: Int, in directory: URL) async throws -> PullRequest {
        let pull = try await getPullRequest(number: number)
        var checks: [StatusCheck]?
        if let sha = pull.head?.sha, !sha.isEmpty {
            do {
                checks = try await commitStatus(ref: sha).asStatusChecks()
            } catch GiteaClientError.httpError(let code, _) where [403, 404].contains(code) {
                // 仓库可以单独限制提交状态的读取权限。
            }
        }
        return pull.asPullRequest(statusChecks: checks)
    }

    func pullRequest(forBranch branch: String, in directory: URL) async throws -> PullRequest? {
        // 部分服务器不支持 head 参数，优先查开放请求，历史只查最近一页。
        for state in [PullRequestListState.open, .all] {
            let list = try await pullRequests(in: directory, limit: state == .open ? 1000 : 50, state: state)
            if let match = GitHubClient.mostRelevant(of: list.filter { !$0.isCrossRepository && $0.headRefName == branch }) {
                return match
            }
        }
        return nil
    }

    func pullRequestDiff(number: Int, in directory: URL) async throws -> [FileDiff] {
        let data = try await request(["pulls", "\(number).diff"])
        return DiffParser.parse(String(decoding: data, as: UTF8.self))
    }

    func reviewHead(number: Int, in directory: URL) async throws -> String {
        guard let sha = try await getPullRequest(number: number).head?.sha, !sha.isEmpty else {
            throw ReviewDiscussionError.unavailable
        }
        return sha
    }

    private struct Review: Decodable {
        let id: Int
        let body: String?
        let user: GiteaUser?
        let submitted_at: Date?
        let comments_count: Int?
        let stale: Bool?
    }

    private struct InlineComment: Decodable {
        let id: Int
        let body: String
        let user: GiteaUser?
        let created_at: Date?
        let path: String?
        let position: Int?
        let diff_hunk: String?
    }

    private func pages<T: Decodable>(_ path: [String]) async throws -> [T] {
        var result: [T] = []
        for page in 1...100 {
            let entries: [T] = try await Self.decode(request(path, query: [
                .init(name: "page", value: String(page)), .init(name: "limit", value: "30")
            ]))
            result += entries
            if entries.count < 30 { break }
        }
        return result
    }

    func reviewThreads(number: Int, in directory: URL) async throws -> [ReviewThread] {
        let comments: [GiteaIssueComment] = try await pages(["issues", String(number), "comments"])
        var threads = comments.map {
            ReviewThread(id: "issue-\($0.id)", notes: [$0.asReviewNote()], isResolved: false, isResolvable: false)
        }
        let path = ["pulls", String(number), "reviews"]
        let reviews: [Review] = try await pages(path)
        for review in reviews {
            if let body = review.body, !body.isEmpty {
                let note = GiteaIssueComment(id: review.id, body: body, user: review.user,
                                            createdAt: review.submitted_at, updatedAt: nil, htmlURL: nil)
                threads.append(.init(id: "review-\(review.id)", notes: [note.asReviewNote()],
                                     isResolved: false, isResolvable: false, isOutdated: review.stale == true))
            }
            if review.comments_count == 0 { continue }
            let lines: [InlineComment] = try await pages(path + [String(review.id), "comments"])
            for line in lines {
                let note = GiteaIssueComment(id: line.id, body: line.body, user: line.user,
                                            createdAt: line.created_at, updatedAt: nil, htmlURL: nil)
                threads.append(.init(id: "inline-\(line.id)", notes: [note.asReviewNote()],
                                     filePath: line.path, line: line.position.map(abs), isResolved: false,
                                     isResolvable: false, isOutdated: review.stale == true,
                                     isOldSide: (line.position ?? 0) < 0, diffHunk: line.diff_hunk))
            }
        }
        return threads.sorted { ($0.firstNote?.createdAt ?? .distantPast) < ($1.firstNote?.createdAt ?? .distantPast) }
    }

    private func review(_ number: Int, event: String, body: String, head: String,
                        location: ReviewLocation? = nil) async throws {
        var payload: [String: Any] = ["event": event, "commit_id": head]
        if let location {
            payload["comments"] = [["path": location.path, "body": body,
                                    location.isOldSide ? "old_position" : "new_position": location.line]]
        } else {
            payload["body"] = body
        }
        _ = try await request(["pulls", String(number), "reviews"], body: JSONSerialization.data(withJSONObject: payload))
    }

    func createDiscussion(number: Int, body: String, location: ReviewLocation?, expectedHead: String,
                          in directory: URL) async throws {
        guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ReviewDiscussionError.emptyBody }
        guard try await reviewHead(number: number, in: directory) == expectedHead else { throw ReviewDiscussionError.changedHead }
        if let location {
            try await review(number, event: "COMMENT", body: body, head: expectedHead, location: location)
        } else {
            try await comment(number: number, body: body, in: directory)
        }
    }

    func reply(number: Int, thread: ReviewThread, body: String, in directory: URL) async throws {
        guard let note = thread.firstNote else { throw ReviewDiscussionError.unavailable }
        let quote = note.body.replacingOccurrences(of: "\n", with: "\n> ")
        try await comment(number: number, body: "> \(quote)\n\n\(body)", in: directory)
    }

    func comment(number: Int, body: String, in directory: URL) async throws {
        _ = try await createComment(number: number, body: body)
    }

    func approve(number: Int, in directory: URL) async throws {
        try await review(number, event: "APPROVED", body: "", head: reviewHead(number: number, in: directory))
    }

    func requestChanges(number: Int, body: String, in directory: URL) async throws {
        try await review(number, event: "REQUEST_CHANGES", body: body, head: reviewHead(number: number, in: directory))
    }

    func createPullRequest(_ input: NewPullRequest, in directory: URL) async throws -> String {
        guard !input.isDraft else { throw GiteaClientError.unsupported }
        let data = try JSONEncoder().encode(["head": input.head, "base": input.base, "title": input.title, "body": input.body])
        let pull = try await Self.decodePullRequest(request(["pulls"], body: data))
        return pull.htmlURL ?? config.baseURL.appendingPathComponent("\(config.owner)/\(config.repo)/pulls/\(pull.number)").absoluteString
    }

    func merge(number: Int, strategy: MergeStrategy, deleteBranch: Bool, in directory: URL) async throws {
        try await mergePullRequest(number: number, strategy: strategy, deleteBranch: deleteBranch)
    }

    func close(number: Int, in directory: URL) async throws {
        _ = try await request(["pulls", String(number)], body: JSONEncoder().encode(["state": "closed"]), method: "PATCH")
    }

    func setResolved(number: Int, thread: ReviewThread, resolved: Bool, in directory: URL) async throws {
        throw GiteaClientError.unsupported
    }
}
