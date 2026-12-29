import SwiftUI

/// 列表和详情共享目标选择。只有同一平台项目的已打开副本可以作为目的地。
struct PullRequestCheckoutControl: View {
    @Environment(AppModel.self) private var app
    let repository: RepositoryModel
    let request: PullRequest
    let existing: Worktree?

    var body: some View {
        let copies = repository.platformCopies
        if copies.count > 1 {
            Menu {
                ForEach(copies) { target in
                    let branch = PullRequestNaming.branchName(for: request)
                    let tree = target.worktreeHoldingBranch(branch)
                    let path = tree?.path ?? target.suggestedWorktreePath(for: branch)
                    Button {
                        select(target, tree: tree)
                    } label: {
                        Label("\(tree == nil ? String(localized: "检出") : String(localized: "打开")) · \(target.locationLabel) · \(path.path)",
                              systemImage: target.isRemote ? "server.rack" : "desktopcomputer")
                    }
                    .disabled(target.activity != nil || tree?.isPrunable == true)
                }
            } label: {
                Label("工作树位置", systemImage: "arrow.triangle.branch")
            }
            .fixedSize()
        } else if let existing {
            Button { select(repository, tree: existing) } label: {
                Label("跳到工作树", systemImage: "leaf.fill")
            }
        } else {
            Button { select(repository, tree: nil) } label: {
                Label("检出工作树", systemImage: "plus.rectangle.on.rectangle")
            }
            .help("在\(repository.locationLabel)创建工作树")
            .disabled(repository.activity != nil)
        }
    }

    private func select(_ target: RepositoryModel, tree: Worktree?) {
        let project = repository.platformKey
        Task {
            guard repository.platformKey == project, target.platformKey == project,
                  app.repository(matching: target.id) === target else { return }
            let checkout: Worktree?
            if let tree { checkout = tree }
            else { checkout = await target.createWorktree(forPullRequest: request) }
            guard let checkout, app.repository(matching: target.id) === target,
                  target.worktrees.contains(where: { $0.path == checkout.path }) else { return }
            app.selection = .worktree(repository: target.id, worktree: checkout.path)
        }
    }
}
