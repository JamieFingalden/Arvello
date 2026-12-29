import Foundation

/// 只保存 HTTPS 服务地址。凭据按完整地址隔离，不随设置导出。
struct GiteaServers: Sendable {
    private static let key = "arvello.gitea.servers"
    private static let codeberg = URL(string: "https://codeberg.org")!
    let urls: [URL]

    init(urls: [URL]? = nil) {
        self.urls = urls ?? (UserDefaults.standard.stringArray(forKey: Self.key) ?? []).compactMap(Self.parse)
    }

    static func parse(_ address: String) -> URL? {
        guard var parts = URLComponents(string: address.trimmingCharacters(in: .whitespacesAndNewlines)),
              parts.scheme?.lowercased() == "https", let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              !parts.percentEncodedPath.contains("%"), !parts.path.contains("\\") else { return nil }
        let path = parts.path.split(separator: "/")
        guard !path.contains("."), !path.contains("..") else { return nil }
        parts.host = host.lowercased()
        parts.scheme = "https"
        if parts.port == 443 { parts.port = nil }
        parts.path = path.isEmpty ? "" : "/" + path.joined(separator: "/")
        return parts.url
    }

    static func host(_ url: URL) -> String {
        (url.host ?? "") + (url.port.map { ":\($0)" } ?? "")
    }

    static func keychain(_ url: URL) -> KeychainPassword {
        KeychainPassword(service: "io.github.jamiefingalden.Arvello.gitea", account: url.absoluteString)
    }

    func update(_ url: URL, token: String?) throws {
        var next = urls.filter { $0 != url }
        if let token {
            try Self.keychain(url).save(token)
            next.append(url)
        } else {
            try Self.keychain(url).remove()
        }
        UserDefaults.standard.set(next.map(\.absoluteString), forKey: Self.key)
    }

    func client(for remote: GitRemote) -> GiteaClient? {
        let candidates = urls.filter { GiteaHostMatcher.matchesServer(remote, baseURL: $0) }
        let url: URL
        if candidates.count == 1 {
            url = candidates[0]
        } else if candidates.isEmpty, GiteaHostMatcher.matchesServer(remote, baseURL: Self.codeberg) {
            url = Self.codeberg
        } else {
            // 同一主机的多个实例无法仅靠 SSH 地址区分，不能猜测令牌。
            return nil
        }
        let slug = remote.slug.split(separator: "/")
        guard slug.count == 2 else { return nil }
        return GiteaClient(config: .init(baseURL: url, owner: String(slug[0]), repo: String(slug[1])),
                           useKeychain: urls.contains(url))
    }
}

/// 界面与自查共用 origin 的识别规则。
struct ForgeRegistry {
    let github: GitHubClient?
    let gitlab: GitLabClient?
    let githubHosts: Set<String>
    let gitlabHosts: Set<String>
    let gitea: GiteaServers

    func client(for remote: GitRemote?) -> (any ProjectScopedForge)? {
        guard let remote else { return nil }
        if let client = gitea.client(for: remote) { return client }
        if remote.matchesHost("github.com") { return github }
        if remote.matchesHost("gitlab.com") { return gitlab }
        if githubHosts.contains(where: remote.matchesHost) { return github }
        if gitlabHosts.contains(where: remote.matchesHost) { return gitlab }
        return nil
    }
}
