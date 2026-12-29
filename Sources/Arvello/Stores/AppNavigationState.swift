import Foundation
import Observation
import SwiftUI

/// 全局导航只切换可见内容，仓库选择和已挂载页面由原模型继续持有。
@MainActor
@Observable
final class AppNavigationState {
    enum Page: String, CaseIterable { case daily, workspace, repositories, server }
    enum Startup: String, CaseIterable, Identifiable {
        case lastPage, daily, workspace, repository
        var id: String { rawValue }
        var label: String {
            switch self {
            case .lastPage: String(localized: "上次访问页面")
            case .daily: "Daily"
            case .workspace: "Workspace"
            case .repository: String(localized: "上次选中的 Repository")
            }
        }
    }

    private let defaults: UserDefaults
    func context<T: Codable>(_ parts: [String]) -> LocalContext<T> {
        LocalContext(defaults: defaults, parts: parts)
    }

    private(set) var serverID: UUID?
    func showServer(_ server: RemoteServer) {
        serverID = server.id
        defaults.set(server.id.uuidString, forKey: "arvello.navigation.server")
        show(.server)
    }

    var page: Page = .repositories {
        didSet { defaults.set(page.rawValue, forKey: "arvello.navigation.lastPage") }
    }
    /// 只限制工作树视图，草稿与筛选仍由工作树模型保存。项目主页持有独立的评审输入。
    static let worktreePageLimit = 6
    private(set) var visited: [AppModel.Selection] = []
    var route: Route?
    var startup: Startup {
        didSet { defaults.set(startup.rawValue, forKey: "arvello.navigation.startup") }
    }
    var authorEmails: [String] {
        didSet { defaults.set(authorEmails, forKey: "arvello.daily.authorEmails") }
    }
    var autoRefresh: Bool {
        didSet { defaults.set(autoRefresh, forKey: "arvello.overview.autoRefresh") }
    }
    var appearance: String {
        didSet { defaults.set(appearance, forKey: "arvello.appearance") }
    }
    var colorScheme: ColorScheme? { appearance == "light" ? .light : appearance == "dark" ? .dark : nil }
    private let restoredPage: Page
    private let restoredRepository: String?
    private let restoredWorktree: String?
    private(set) var hasUserNavigated = false
    private var restoring = false

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        startup = Startup(rawValue: defaults.string(forKey: "arvello.navigation.startup") ?? "") ?? .lastPage
        authorEmails = defaults.stringArray(forKey: "arvello.daily.authorEmails") ?? []
        autoRefresh = defaults.object(forKey: "arvello.overview.autoRefresh") as? Bool ?? true
        appearance = defaults.string(forKey: "arvello.appearance") ?? "system"
        serverID = defaults.string(forKey: "arvello.navigation.server").flatMap(UUID.init(uuidString:))
        restoredPage = Page(rawValue: defaults.string(forKey: "arvello.navigation.lastPage") ?? "") ?? .repositories
        restoredRepository = defaults.string(forKey: "arvello.navigation.repository")
        restoredWorktree = defaults.string(forKey: "arvello.navigation.worktree")
        page = startup == .daily ? .daily : startup == .workspace ? .workspace : startup == .lastPage ? restoredPage : .repositories
    }

    func show(_ page: Page) {
        hasUserNavigated = true
        self.page = page
    }

    func selected(_ selection: AppModel.Selection?, protecting: (AppModel.Selection) -> Bool = { _ in false }) {
        guard let selection else { return }
        if visited.last != selection {
            var recent = visited.filter { $0 != selection }
            recent.append(selection)
            let trees = recent.filter { if case .worktree = $0 { return true }; return false }
            if trees.count > Self.worktreePageLimit {
                let evicted = Set(trees.dropLast().filter { !protecting($0) }.prefix(trees.count - Self.worktreePageLimit))
                recent.removeAll { evicted.contains($0) }
            }
            visited = recent
        }
        if !restoring { show(.repositories) }
        switch selection {
        case .repositoryHome(let id):
            defaults.set(id.identityKey, forKey: "arvello.navigation.repository")
            defaults.removeObject(forKey: "arvello.navigation.worktree")
        case .worktree(let id, let path):
            defaults.set(id.identityKey, forKey: "arvello.navigation.repository")
            defaults.set(path.path, forKey: "arvello.navigation.worktree")
        }
    }

    /// nil 表示整个仓库已关闭，空集合表示仓库仍在但没有可用检出。
    func prune(repository id: RepoID, livePaths: Set<URL>?) {
        func expired(_ path: URL?) -> Bool {
            guard let livePaths else { return true }
            return path.map { !livePaths.contains($0) } ?? false
        }
        let kept = visited.filter { page in
            switch page {
            case .worktree(let repo, let path): repo != id || !expired(path)
            case .repositoryHome(let repo): repo != id || livePaths != nil
            }
        }
        if kept != visited { visited = kept }
        if route?.repository == id, expired(route?.worktree) { route = nil }
    }

    func restore(in app: AppModel) {
        guard !hasUserNavigated else { return }
        restoring = true
        if let repository = app.allRepositories.first(where: { $0.id.identityKey == restoredRepository }) {
            if let path = restoredWorktree, repository.worktrees.contains(where: { $0.path.path == path }) {
                app.selection = .worktree(repository: repository.id, worktree: URL(fileURLWithPath: path))
            } else {
                app.selection = .repositoryHome(repository: repository.id)
            }
        }
        restoring = false
    }

    /// 启动中的默认选中不能覆盖用户的启动页面偏好。
    func withRestoration(_ action: () -> Void) {
        restoring = true
        action()
        restoring = false
    }
}

private struct RepositoryPageActiveKey: EnvironmentKey { static let defaultValue = true }
extension EnvironmentValues {
    var repositoryPageActive: Bool {
        get { self[RepositoryPageActiveKey.self] }
        set { self[RepositoryPageActiveKey.self] = newValue }
    }
}
