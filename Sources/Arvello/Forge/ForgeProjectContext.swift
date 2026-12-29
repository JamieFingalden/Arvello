import Foundation

/// 平台只认主机和项目。工作目录仅交给所属机器的 Git 通道，不能传给 Mac 上的 CLI。
struct ForgeProjectContext: Sendable {
    enum Failure: LocalizedError {
        case originChanged
        case invalidProject
        case localCreationOnly

        var errorDescription: String? {
            switch self {
            case .originChanged: String(localized: "origin 已更换或暂时无法确认，已停止写入。请刷新仓库后重试。")
            case .invalidProject: String(localized: "无法识别 origin 指向的平台项目。")
            case .localCreationOnly: String(localized: "创建平台仓库需要本机目录。请先在平台创建项目并配置服务器上的 origin。")
            }
        }
    }

    let kind: ForgeKind
    let origin: GitRemote
    let root: URL
    let git: GitClient

    init?(kind: ForgeKind, origin: GitRemote?, root: URL, git: GitClient) {
        guard let origin else { return nil }
        let parts = origin.path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count >= 2, kind != .github || parts.count == 2,
              !origin.host.isEmpty, !origin.host.hasPrefix("-"),
              !origin.host.contains(where: { $0.isWhitespace || "/?#".contains($0) }),
              parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.hasPrefix("-") &&
                  !$0.contains(where: { $0.isWhitespace || "?#%\\{}".contains($0) }) }) else { return nil }
        self.kind = kind
        self.origin = origin
        self.root = root
        self.git = git
    }

    var hostname: String { origin.platformHost }

    var identity: String { WorkspaceItem.projectIdentity(provider: kind, origin: origin) }

    var cliDirectory: URL { URL(fileURLWithPath: "/", isDirectory: true) }

    func verifyOrigin() async throws {
        try Task.checkCancellation()
        guard let raw = await git.remoteURL(in: root), GitRemote.parse(raw) == origin else {
            throw Failure.originChanged
        }
        try Task.checkCancellation()
    }

    /// 只有已知的只读命令可以跳过复核。REST 判断参数，GraphQL 区分查询与变更。
    func validate(_ arguments: [String]) async throws {
        let action = arguments.dropFirst().first
        switch arguments.first {
        case "api" where action == "graphql":
            if arguments.contains(where: { $0.hasPrefix("query=query") }) { return }
        case "api":
            if !arguments.contains(where: { ["--method", "-X", "-f", "-F", "--field", "--raw-field"].contains($0) }) { return }
        case "pr", "run", "repo", "workflow":
            if let action, ["list", "view", "diff"].contains(action) { return }
        default: break
        }
        try await verifyOrigin()
    }
}

extension GitRemote {
    /// SSH 端口只用于 Git 传输，不能拿来访问 HTTPS API。
    var platformHost: String { scheme == "ssh" || scheme == "git" ? host : hostWithPort }
}

protocol ProjectScopedForge: ForgeClient {
    var project: ForgeProjectContext? { get set }
}

extension ProjectScopedForge {
    func bound(to context: ForgeProjectContext) -> Self {
        precondition(context.kind == kind)
        var copy = self
        copy.project = context
        return copy
    }
}
