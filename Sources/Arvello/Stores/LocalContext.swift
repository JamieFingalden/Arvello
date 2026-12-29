import CryptoKit
import Foundation

/// 仅存用户输入和定位字段。键按分段编码后取摘要，避免路径分隔符碰撞。
struct LocalContext<Value: Codable> {
    private let defaults: UserDefaults
    private let key: String

    init(defaults: UserDefaults, parts: [String]) {
        self.defaults = defaults
        let identity = parts.map { "\($0.utf8.count):\($0)" }.joined()
        key = "arvello.context.v1." + Data(SHA256.hash(data: Data(identity.utf8))).base64EncodedString()
    }

    func read() -> Value? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(Value.self, from: data)
    }

    func save(_ value: Value?) {
        guard let value else { defaults.removeObject(forKey: key); return }
        if let data = try? JSONEncoder().encode(value) { defaults.set(data, forKey: key) }
    }

    func matches(_ other: Self?) -> Bool { key == other?.key }
}

struct WorktreeContext: Codable, Equatable {
    var tab: WorktreeModel.Tab = .changes
    var query = LogQuery()
    var historyBranch: String?
    var path: String?
    var side: WorktreeModel.DiffSide = .worktree
    var message = ""
    var draftHead: String?
}

extension AppNavigationState {
    func lastReview(in repo: RepositoryModel) -> LocalContext<String> {
        context([String(localized: "最后评审"), repo.id.identityKey, repo.origin?.hostWithPort ?? "", repo.origin?.path ?? ""])
    }

    func reviewContext(_ request: PullRequest, in repo: RepositoryModel) -> LocalContext<ReviewSession.Progress> {
        context([String(localized: "评审"), repo.id.identityKey, request.forge.rawValue, request.url, String(request.number)])
    }

    func worktreeContext(_ tree: Worktree, in repo: RepositoryModel) -> LocalContext<WorktreeContext> {
        let server = repo.server
        return context([String(localized: "工作树"), repo.id.identityKey, server?.destination ?? "", server?.port.map(String.init) ?? "",
                        repo.origin?.hostWithPort ?? "", repo.origin?.path ?? "", tree.path.path,
                        tree.branch.map { String(localized: "分支:\($0)") } ?? String(localized: "游离:\(tree.head ?? "")")])
    }
}
