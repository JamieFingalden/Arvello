import Foundation

enum PaletteCommand: Hashable {
    case daily, workspace, refresh, history
    case select(AppModel.Selection)
    case request(RepoID, String, Int)
}

struct PaletteEntry: Identifiable {
    let id: PaletteCommand
    let title: String
    let detail: String
    let symbol: String
}

extension Array where Element == PaletteEntry {
    func matches(_ query: String) -> [PaletteEntry] {
        let words = query.split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return self }
        var titles: [PaletteEntry] = []
        var others: [PaletteEntry] = []
        for entry in self {
            if words.allSatisfy({ entry.title.localizedCaseInsensitiveContains(String($0)) }) {
                titles.append(entry)
            } else if words.allSatisfy({ (entry.title + " " + entry.detail).localizedCaseInsensitiveContains(String($0)) }) {
                others.append(entry)
            }
        }
        return titles + others
    }
}

extension AppModel {
    /// 只检索已有快照。输入关键词不启动 git，也不触发平台请求。
    var paletteEntries: [PaletteEntry] {
        var entries = [
            PaletteEntry(id: .workspace, title: "Workspace", detail: String(localized: "工作台 · 待办"), symbol: "tray"),
            PaletteEntry(id: .daily, title: "Daily", detail: String(localized: "每日提交"), symbol: "book"),
            PaletteEntry(id: .history, title: String(localized: "Git 操作历史"), detail: String(localized: "查看执行结果 · 恢复本地分支"), symbol: "clock")
        ]
        if navigation.page != .repositories || selectedRepository != nil {
            entries.append(.init(id: .refresh, title: String(localized: "刷新当前页面"), detail: "⌘R", symbol: "arrow.clockwise"))
        }
        for repo in allRepositories {
            let location = repo.server?.displayName ?? String(localized: "本机")
            entries.append(.init(id: .select(.repositoryHome(repository: repo.id)), title: repo.name,
                                 detail: String(localized: "仓库 · \(location) · \(repo.root.path)"), symbol: "folder"))
            for tree in repo.worktrees where !tree.isPrunable {
                entries.append(.init(id: .select(.worktree(repository: repo.id, worktree: tree.path)),
                                     title: repo.worktreeDisplayLabel(for: tree),
                                     detail: String(localized: "工作树 · \(repo.name) · \(location) · \(tree.path.path)"), symbol: "arrow.triangle.branch"))
            }
            guard let origin = repo.origin else { continue }
            var seen = Set<Int>()
            for request in repo.pullRequests + repo.listPullRequests where seen.insert(request.number).inserted {
                let key = WorkspaceItem.projectIdentity(provider: request.forge, origin: origin)
                entries.append(.init(id: .request(repo.id, key, request.number),
                                     title: "\(request.forge.shortTerm) \(request.forge.numberPrefix)\(request.number)  \(request.title)",
                                     detail: "\(repo.name) · \(request.headRefName) · \(repo.root.path)", symbol: "arrow.triangle.pull"))
            }
        }
        return entries
    }

    func runPaletteCommand(_ command: PaletteCommand, showHistory: () -> Void = {}) async {
        switch command {
        case .history: showHistory()
        case .daily: navigation.show(.daily)
        case .workspace: navigation.show(.workspace)
        case .refresh:
            switch navigation.page {
            case .daily: await daily.refresh(in: self)
            case .workspace: await workspace.refresh(in: self)
            case .server:
                if let server = remoteServers.first(where: { $0.id == navigation.serverID }) {
                    await reconnect(server)
                }
            case .repositories: await selectedRepository?.refresh()
            }
        case .select(let destination):
            switch destination {
            case .repositoryHome(let id):
                guard repository(matching: id) != nil else { return }
            case .worktree(let id, let path):
                guard repository(matching: id)?.worktrees.contains(where: { $0.path == path && !$0.isPrunable }) == true else { return }
            }
            navigation.route = nil
            selection = destination
        case .request(let id, let key, let number):
            guard let repo = repository(matching: id),
                  let request = (repo.pullRequests + repo.listPullRequests).first(where: { $0.number == number }) else { return }
            await openWorkspaceItem(.request(request, viewer: nil, project: key, repository: id.identityKey, name: repo.name))
        }
    }
}
