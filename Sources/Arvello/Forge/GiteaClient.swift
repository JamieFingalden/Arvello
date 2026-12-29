import Foundation

struct GiteaServerConfig: Codable, Sendable, Equatable, Hashable {
    let baseURL: URL
    let owner: String
    let repo: String
    var token: String? = nil

    // 令牌只随请求在内存中使用，编解码均排除该字段。
    private enum CodingKeys: String, CodingKey { case baseURL, owner, repo }

    var apiBaseURL: URL {
        if baseURL.pathComponents.suffix(2).elementsEqual(["api", "v1"]) { return baseURL }
        return baseURL.appendingPathComponent("api/v1")
    }

    func matches(remote: GitRemote) -> Bool {
        GiteaHostMatcher.matchesServer(remote, baseURL: baseURL)
            && remote.slug.caseInsensitiveCompare("\(owner)/\(repo)") == .orderedSame
    }
}

enum GiteaClientError: LocalizedError, Sendable, Equatable {
    case unsupported
    case invalidURL
    case httpError(statusCode: Int, message: String)
    case decodingError(String)

    var errorDescription: String? {
        switch self {
        case .unsupported: String(localized: "此操作请在 Gitea 网页中完成。")
        case .invalidURL: String(localized: "Gitea 请求地址无效。")
        case let .httpError(code, message): String(localized: "Gitea 请求失败（\(code)）：\(message)")
        case .decodingError(let message): String(localized: "无法解析 Gitea 响应：\(message)")
        }
    }
}

enum GiteaMergeMethod: String, Codable, Sendable {
    case merge, rebase, squash

    init(strategy: MergeStrategy) {
        switch strategy {
        case .merge: self = .merge
        case .rebase: self = .rebase
        case .squash: self = .squash
        }
    }
}

struct GiteaUser: Codable, Sendable, Equatable {
    let id: Int?
    let login: String
    let fullName: String?
    let email: String?

    enum CodingKeys: String, CodingKey {
        case id, login, email
        case fullName = "full_name"
    }
}

struct GiteaLabel: Codable, Sendable, Equatable {
    let id: Int?
    let name: String
    let color: String?
    let description: String?
}

struct GiteaBranchRef: Codable, Sendable, Equatable {
    let label: String?
    let ref: String
    let sha: String?
    let repoID: Int?

    enum CodingKeys: String, CodingKey {
        case label, ref, sha
        case repoID = "repo_id"
    }
}

struct GiteaPullRequest: Codable, Sendable, Equatable {
    let id: Int?
    let number: Int
    let title: String
    let body: String?
    let state: String
    let draft: Bool?
    let merged: Bool?
    let mergeable: Bool?
    let htmlURL: String?
    let createdAt: Date?
    let updatedAt: Date?
    let additions: Int?
    let deletions: Int?
    let changedFiles: Int?
    let user: GiteaUser?
    let labels: [GiteaLabel]?
    let reviewers: [GiteaUser]?
    let head: GiteaBranchRef?
    let base: GiteaBranchRef?

    enum CodingKeys: String, CodingKey {
        case id, number, title, body, state, draft, merged, mergeable, additions, deletions, user, labels, head, base
        case htmlURL = "html_url"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case reviewers = "requested_reviewers"
        case changedFiles = "changed_files"
    }

    func asPullRequest(statusChecks: [StatusCheck]? = nil) -> PullRequest {
        let crossRepository = if let headID = head?.repoID, let baseID = base?.repoID {
            headID != baseID
        } else {
            false
        }
        let owner = head?.label.flatMap { label -> PullRequest.Owner? in
            guard let colon = label.firstIndex(of: ":"), colon != label.startIndex else { return nil }
            return .init(login: String(label[..<colon]))
        }
        return PullRequest(
            number: number, title: title, state: merged == true ? "MERGED" : state.uppercased(),
            isDraft: draft ?? false, headRefName: head?.ref ?? "", baseRefName: base?.ref ?? "",
            url: htmlURL ?? "", author: user.map { .init(login: $0.login, name: $0.fullName, isBot: nil) },
            updatedAt: updatedAt ?? createdAt ?? .distantPast, additions: additions ?? 0, deletions: deletions ?? 0,
            changedFiles: changedFiles ?? 0, reviewDecision: nil,
            mergeable: mergeable.map { $0 ? "MERGEABLE" : "CONFLICTING" },
            isCrossRepository: crossRepository,
            labels: (labels ?? []).map { .init(name: $0.name, color: ($0.color ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "#"))) },
            statusCheckRollup: statusChecks, body: body, headRepositoryOwner: owner,
            createdAt: createdAt, forge: .gitea, reviewRequests: reviewers?.map { .init(login: $0.login) }, headRefOid: head?.sha
        )
    }
}

struct GiteaIssueComment: Codable, Sendable, Equatable {
    let id: Int
    let body: String
    let user: GiteaUser?
    let createdAt: Date?
    let updatedAt: Date?
    let htmlURL: String?

    enum CodingKeys: String, CodingKey {
        case id, body, user
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case htmlURL = "html_url"
    }

    func asReviewNote() -> ReviewNote {
        let login = user?.login ?? ""
        let name = user?.fullName ?? ""
        return ReviewNote(id: String(id), authorName: name.isEmpty ? login : name, authorLogin: login,
                          body: body, createdAt: createdAt, isSystem: false)
    }
}

struct GiteaCommitStatus: Codable, Sendable, Equatable {
    let id: Int?
    let status: String
    let context: String?
    let description: String?
    let targetURL: String?
    let createdAt: Date?
    let updatedAt: Date?

    enum CodingKeys: String, CodingKey {
        case id, status, context, description
        case targetURL = "target_url"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }

    func asStatusCheck() -> StatusCheck {
        let state = switch status.lowercased() {
        case "success": "SUCCESS"
        case "failure", "error", "warning": "FAILURE"
        default: "PENDING"
        }
        return StatusCheck(__typename: "StatusContext", context: context, state: state, targetUrl: targetURL)
    }
}

struct GiteaCombinedStatus: Codable, Sendable, Equatable {
    let state: String
    let sha: String
    let statuses: [GiteaCommitStatus]

    func asStatusChecks() -> [StatusCheck] { statuses.map { $0.asStatusCheck() } }
}

enum GiteaHostMatcher {
    static func matchesHost(_ remote: GitRemote, configuredHosts: Set<String>) -> Bool {
        configuredHosts.contains { candidate in
            if candidate.contains("://"), let url = URL(string: candidate) {
                return matchesServer(remote, baseURL: url)
            }
            return remote.matchesHost(candidate)
        }
    }

    static func matchesServer(_ remote: GitRemote, baseURL: URL) -> Bool {
        guard let host = baseURL.host, remote.matchesHost(host) else { return false }
        let prefix = baseURL.path.split(separator: "/").joined(separator: "/")
        guard remote.path == (prefix.isEmpty ? remote.slug : prefix + "/" + remote.slug)
                || ((remote.scheme == nil || remote.scheme == "ssh") && remote.path == remote.slug) else { return false }
        // SSH 端口和 API 端口互相独立。
        guard let scheme = remote.scheme?.lowercased(), ["http", "https"].contains(scheme) else { return true }
        let remotePort = remote.port ?? (scheme == "https" ? 443 : 80)
        return remotePort == (baseURL.port ?? (baseURL.scheme?.lowercased() == "https" ? 443 : 80))
    }

    static func inferLikelyGiteaHost(_ remote: GitRemote) -> Bool {
        let host = remote.host.lowercased()
        return host == "codeberg.org" || host.split(separator: ".").contains { $0 == "gitea" || $0 == "forgejo" }
    }
}

private final class GiteaRedirectPolicy: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct GiteaClient: Sendable {
    var project: ForgeProjectContext?
    var useKeychain = false
    typealias HTTPTransport = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    let config: GiteaServerConfig
    private let transport: HTTPTransport

    init(config: GiteaServerConfig, session: URLSession = .shared, useKeychain: Bool = false) {
        self.init(config: config) { request in
            let (data, response) = try await session.data(for: request, delegate: GiteaRedirectPolicy())
            guard let http = response as? HTTPURLResponse else { throw GiteaClientError.invalidURL }
            return (data, http)
        }
        self.useKeychain = useKeychain
    }

    init(config: GiteaServerConfig, transport: @escaping HTTPTransport) {
        self.config = config
        self.transport = transport
    }

    static func decode<T: Decodable>(_ data: Data) throws -> T {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let text = try container.decode(String.self)
            let format = ISO8601DateFormatter()
            if let date = format.date(from: text) { return date }
            format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            guard let date = format.date(from: text) else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "日期格式无效")
            }
            return date
        }
        do {
            return try decoder.decode(T.self, from: data)
        } catch {
            throw GiteaClientError.decodingError(error.localizedDescription)
        }
    }

    static func decodePullRequests(_ data: Data) throws -> [GiteaPullRequest] { try decode(data) }
    static func decodePullRequest(_ data: Data) throws -> GiteaPullRequest { try decode(data) }
    static func decodeComments(_ data: Data) throws -> [GiteaIssueComment] { try decode(data) }
    static func decodeCombinedStatus(_ data: Data) throws -> GiteaCombinedStatus { try decode(data) }
    static func decodeCommitStatuses(_ data: Data) throws -> [GiteaCommitStatus] { try decode(data) }

    func request(_ path: [String], query: [URLQueryItem] = [], body: Data? = nil,
                 method: String = "POST", global: Bool = false) async throws -> Data {
        guard var parts = URLComponents(url: config.apiBaseURL, resolvingAgainstBaseURL: false),
              ["https", "http"].contains(parts.scheme?.lowercased() ?? ""),
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil else { throw GiteaClientError.invalidURL }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        let prefix = global ? [] : ["repos", config.owner, config.repo]
        let segments = try (prefix + path).map { segment in
            guard !segment.isEmpty, segment != ".", segment != "..",
                  let encoded = segment.addingPercentEncoding(withAllowedCharacters: allowed) else {
                throw GiteaClientError.invalidURL
            }
            return encoded
        }
        if !parts.percentEncodedPath.hasSuffix("/") { parts.percentEncodedPath += "/" }
        parts.percentEncodedPath += segments.joined(separator: "/")
        parts.queryItems = query.isEmpty ? nil : query
        guard let url = parts.url else { throw GiteaClientError.invalidURL }
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let project, !config.matches(remote: project.origin) { throw ForgeProjectContext.Failure.invalidProject }
        let credential = useKeychain ? GiteaServers.keychain(config.baseURL).read() : config.token
        if useKeychain && credential == nil { throw RemoteRepositoryCreationError.forgeUnavailable(.gitea) }
        if let token = credential?.trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty {
            request.setValue("token \(token)", forHTTPHeaderField: "Authorization")
        }
        if let body {
            try await project?.verifyOrigin()
            request.httpMethod = method
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await transport(request)
        guard (200...299).contains(response.statusCode) else {
            // 不把服务端回显的请求头或正文带入日志。
            throw GiteaClientError.httpError(statusCode: response.statusCode,
                                             message: HTTPURLResponse.localizedString(forStatusCode: response.statusCode))
        }
        return data
    }

    func pullPage(state: PullRequestListState, page: Int, limit: Int) async throws -> [GiteaPullRequest] {
        let data = try await request(["pulls"], query: [
            .init(name: "state", value: state == .merged ? "closed" : state.rawValue),
            .init(name: "page", value: String(page)),
            .init(name: "limit", value: String(limit))
        ])
        return try Self.decodePullRequests(data)
    }

    func listPullRequests(state: PullRequestListState = .open, page: Int = 1, limit: Int = 30) async throws -> [GiteaPullRequest] {
        let pulls = try await pullPage(state: state, page: page, limit: limit)
        switch state {
        case .merged: return pulls.filter { $0.merged == true }
        case .closed: return pulls.filter { $0.merged != true }
        default: return pulls
        }
    }

    func getPullRequest(number: Int) async throws -> GiteaPullRequest {
        try await Self.decodePullRequest(request(["pulls", String(number)]))
    }

    func listComments(number: Int) async throws -> [GiteaIssueComment] {
        try await Self.decodeComments(request(["issues", String(number), "comments"]))
    }

    func createComment(number: Int, body: String) async throws -> GiteaIssueComment {
        let payload = try JSONEncoder().encode(["body": body])
        return try await Self.decode(request(["issues", String(number), "comments"], body: payload))
    }

    func mergePullRequest(
        number: Int, strategy: MergeStrategy = .merge, title: String? = nil,
        message: String? = nil, deleteBranch: Bool = false
    ) async throws {
        struct Merge: Encodable {
            let method: GiteaMergeMethod
            let title: String?
            let message: String?
            let deleteBranch: Bool

            enum CodingKeys: String, CodingKey {
                case method = "Do"
                case title = "MergeTitleField"
                case message = "MergeMessageField"
                case deleteBranch = "delete_branch_after_merge"
            }
        }
        let payload = Merge(method: .init(strategy: strategy), title: title, message: message, deleteBranch: deleteBranch)
        _ = try await request(["pulls", String(number), "merge"], body: JSONEncoder().encode(payload))
    }

    func commitStatus(ref: String) async throws -> GiteaCombinedStatus {
        try await Self.decodeCombinedStatus(request(["commits", ref, "status"]))
    }

    func commitStatuses(sha: String) async throws -> [GiteaCommitStatus] {
        try await Self.decodeCommitStatuses(request(["statuses", sha]))
    }
}
