import SwiftUI

private extension WorktreeModel.Tab {
    var label: String {
        switch self {
        case .changes: String(localized: "变更")
        case .history: String(localized: "历史")
        }
    }
    var systemImage: String {
        switch self {
        case .changes: "pencil.and.list.clipboard"
        case .history: "clock.arrow.circlepath"
        }
    }
}

struct WorktreeDetailView: View {
    @Environment(AppModel.self) private var app
    @Bindable var model: WorktreeModel
    @Binding var sheet: RootView.ActiveSheet?
    @State private var visitedHistory = false


    var body: some View {
        VStack(spacing: 0) {
            WorktreeHeader(model: model, tab: $model.tab, sheet: $sheet)

            Divider()

            ZStack {
                ChangesView(model: model).retainedPage(model.tab == .changes)
                if visitedHistory || model.tab == .history {
                    HistoryView(model: model, sheet: $sheet).retainedPage(model.tab == .history)
                }
            }
            .onChange(of: model.tab) { _, tab in if tab == .history { visitedHistory = true } }

        }
        // 撑满详情区。VStack 默认只占内容需要的高度，然后被父容器垂直居中，
        // 结果就是上下各留一大片空白。
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ArvelloStyle.content)
        .task(id: app.navigation.route?.id) {
            guard let route = app.navigation.route, route.repository == model.repository?.id,
                  route.worktree == model.path, let hash = route.commit else { return }
            visitedHistory = true
            model.tab = .history
            model.logQuery = LogQuery()
            model.historyBranch = hash
            await model.reloadHistory()
            if model.commits.contains(where: { $0.oid == hash }) { model.selectedCommit = hash }
        }
        .alert("需要安全强制推送", isPresented: showsSafeForcePushConfirmation) {
            Button("取消", role: .cancel) {
                model.dismissSafeForcePushProposal()
            }
            Button("安全强制推送", role: .destructive) {
                Task { await model.confirmSafeForcePush() }
            }
        } message: {
            Text("远端仍是修补前的提交，本地最后一次提交已经被改写。安全强制推送会用本地版本替换远端版本；如果远端后来又有新提交，Git 会自动拒绝，避免覆盖别人。仅在这个分支由你使用时继续。")
        }
    }

    private var showsSafeForcePushConfirmation: Binding<Bool> {
        Binding(
            get: { model.safeForcePushProposal != nil },
            set: { isPresented in
                if !isPresented { model.dismissSafeForcePushProposal() }
            }
        )
    }
}

// MARK: - 头部

private struct WorktreeHeader: View {
    @Environment(AppModel.self) private var appModel
    @Bindable var model: WorktreeModel
    @State private var transferring = false
    @State private var browsing = false
    @State private var showingRename = false
    @State private var newBranchName = ""
    @State private var confirmingUndo = false
    @State private var submodules: [SubmoduleStatus] = []
    @State private var largeUntrackedWarning: LargeUntrackedWarning?
    @Binding var tab: WorktreeModel.Tab
    @Binding var sheet: RootView.ActiveSheet?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: ArvelloStyle.Space.lg) {
                    context.frame(minWidth: 180, maxWidth: .infinity, alignment: .leading)
                    actions.fixedSize()
                }
                VStack(alignment: .leading, spacing: ArvelloStyle.Space.md) {
                    context
                    ScrollView(.horizontal) { actions.fixedSize() }.scrollIndicators(.hidden)
                }
            }

            if let operation = model.steppableOperation { operationBanner(operation) }

            if let repository = model.repository {
                WorktreePreparationBanner(repository: repository, worktreePath: model.path) {
                    sheet = .preparationLogs(repository, model.path)
                }
            }

            if let pullRequest = model.linkedPullRequest {
                PullRequestSummaryCard(repository: model.repository, pullRequest: pullRequest)
            }

            if let activity = model.activity {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text(activity).font(.caption).foregroundStyle(.secondary)
                }
            }

            Picker("视图", selection: $tab) {
                ForEach(WorktreeModel.Tab.allCases) { tab in
                    Label(tab.label, systemImage: tab.systemImage).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.small)
            .fixedSize()
            .padding(.top, 2)
        }
        .padding(.horizontal, ArvelloStyle.Space.lg)
        .padding(.top, ArvelloStyle.Space.md)
        .padding(.bottom, 10)
        .background(.bar)
        .sheet(isPresented: $browsing) {
            if let channel = model.git.transport as? SSHTransport { RemoteFileBrowser(model: model, channel: channel) }
        }
        .sheet(isPresented: $transferring) { WorktreeTransferSheet(model: model) }
        .alert("重命名当前分支", isPresented: $showingRename) {
            TextField("新分支名", text: $newBranchName)
            Button("取消", role: .cancel) {}
            Button("重命名") {
                Task { await model.renameCurrentBranch(to: newBranchName) }
            }
            .disabled(newBranchName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .alert("撤回上次提交？", isPresented: $confirmingUndo) {
            Button("取消", role: .cancel) {}
            Button("撤回提交", role: .destructive) {
                Task { await model.undoLastCommit() }
            }
        } message: {
            Text("将回到上次提交的父提交，改动保留在暂存区。已推送到远端的提交不会被撤回。")
        }
        .task(id: "\(model.path.path)|\(model.status.oid ?? "")|\(model.status.unstagedCount)") {
            let git = model.git
            let path = model.path
            async let modules = try? git.submodules(in: path)
            async let warning = try? git.largeUntrackedWarning(in: path, threshold: 500)
            let results = await (modules, warning)
            guard !Task.isCancelled else { return }
            submodules = results.0 ?? []
            largeUntrackedWarning = results.1
        }
    }

    private var context: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(model.worktree.name)
                    .font(ArvelloStyle.title)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(model.worktree.name + "\n" + model.path.path)

                if model.worktree.isPrimary {
                    Badge(text: String(localized: "主工作树"), tint: .secondary).fixedSize()
                }
                if model.worktree.isLocked {
                    Badge(text: String(localized: "已锁定"), systemImage: "lock.fill", tint: .secondary)
                        .fixedSize()
                        .help(model.worktree.lockReason.flatMap { $0.isEmpty ? nil : String(localized: "锁定原因：\($0)") } ?? String(localized: "已锁定，清理时会被跳过"))
                }
                if let repository = model.repository,
                   let snapshot = repository.lifecycle.snapshot(for: model.path),
                   !model.worktree.isPrimary,
                   (snapshot.phase == .merged || snapshot.phase == .prClosed || snapshot.phase == .orphaned) {
                    Button {
                        sheet = .batchReclaimWorktrees(repository, [model.worktree])
                    } label: {
                        Badge(
                            text: snapshot.phase.label,
                            systemImage: snapshot.phase.systemImage,
                            tint: snapshot.phase == .orphaned ? .red : (snapshot.phase == .merged ? .purple : .orange)
                        )
                    }
                    .buttonStyle(.plain)
                    .help("点击打开回收预演")
                }
                // 远程服务器上的工作树：标明在哪台机器上，
                // 免得和本地的同名项目混在一起认不出来。
                if let server = model.repository?.server {
                    Badge(text: server.displayName, systemImage: "server.rack", tint: .secondary)
                        .lineLimit(1)
                        .help("\(server.destination):\(model.path.path)")
                }
                if model.isRemote {
                    Button { browsing = true } label: { Image(systemName: "folder") }
                        .buttonStyle(.borderless).help("浏览与编辑远程文件").accessibilityLabel(String(localized: "浏览与编辑远程文件"))
                }
                if !model.linkedTargets.isEmpty {
                    Button { transferring = true } label: { Image(systemName: "arrow.left.arrow.right") }
                        .buttonStyle(.borderless).help("跨机器比较与同步").accessibilityLabel(String(localized: "跨机器比较与同步"))
                }
                if let operation = model.status.operation {
                    Badge(text: operation.label, systemImage: operation.systemImage, tint: .orange)
                        .fixedSize()
                }
            }

            branchLine
            if !submodules.isEmpty || largeUntrackedWarning != nil {
                HStack(spacing: 6) {
                    if !submodules.isEmpty {
                        Badge(text: String(localized: "\(submodules.count) 个子模块"), systemImage: "shippingbox", tint: .secondary)
                            .help(submoduleHelp)
                    }
                    if let warning = largeUntrackedWarning {
                        Badge(text: String(localized: "\(warning.count) 个未跟踪文件"), systemImage: "exclamationmark.triangle", tint: .orange)
                            .help(warning.summary)
                    }
                }
            }
        }
    }

    private var submoduleHelp: String {
        submodules.prefix(8).map { module in
            let state = switch module.state {
            case .clean: String(localized: "已同步")
            case .uninitialized: String(localized: "未初始化")
            case .modified: String(localized: "提交不一致")
            case .mergeConflict: String(localized: "合并冲突")
            case .unknown: String(localized: "状态未知")
            }
            return String(localized: "\(module.path)（\(state)）")
        }.joined(separator: "\n")
    }

    private var branchLine: some View {
        HStack(spacing: 6) {
            // 长分支名中间截断 —— 保头保尾（`JamieFing…/dev-tag`），
            // 完整名字看悬停或右边的复制按钮。它是这一行的主体，让位顺序排最后。
            Label(model.worktree.checkoutLabel, symbol: .branch, size: .xs, role: .secondary)
                .font(.system(size: 11, weight: .regular))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .layoutPriority(1)
                .help(model.worktree.checkoutLabel)

            upstreamControl

            if model.status.ahead > 0 {
                Badge(text: "\(model.status.ahead)", systemImage: "arrow.up", tint: .secondary)
                    .fixedSize()
            }
            if model.status.behind > 0 {
                Badge(text: "\(model.status.behind)", systemImage: "arrow.down", tint: .purple)
                    .fixedSize()
            }

            Button {
                SystemActions.copyToPasteboard(model.path.path)
            } label: {
                Image(systemName: "doc.on.doc")
                    .font(.system(size: 9))
                    .frame(width: 14, height: 14)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.tertiary)
            .help("复制路径")
        }
    }

    @ViewBuilder
    private var upstreamControl: some View {
        if model.canChangeUpstream, let currentBranch = model.worktree.branch {
            let remotes = model.repository?.remotes ?? []
            let sameNameBranches = remotes.compactMap { remote in
                remoteBranches(of: remote).first { $0.name == "\(remote.name)/\(currentBranch)" }
            }
            let currentUpstream = model.upstreamSelectionName

            Menu {
                if !sameNameBranches.isEmpty {
                    Section("同名远端分支") {
                        ForEach(sameNameBranches) { upstreamButton($0, current: currentUpstream) }
                    }
                }
                ForEach(remotes) { remote in
                    let branches = remoteBranches(of: remote)
                    if !branches.isEmpty {
                        Menu("\(remote.name) — \(remote.summary)") {
                            ForEach(branches.prefix(60)) { upstreamButton($0, current: currentUpstream) }
                        }
                    }
                }
                Divider()
                Button("选择上游分支…") { sheet = .upstream(model) }
                if model.status.upstream != nil {
                    Button("取消上游跟踪") { Task { await model.unsetUpstream() } }
                }
            } label: {
                HStack(spacing: 4) {
                    Text(model.status.upstream.map { "→ \($0)" } ?? String(localized: "未设上游"))
                        .font(.system(size: 11))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 7, weight: .semibold))
                        .accessibilityHidden(true)
                }
                .foregroundStyle(.tertiary)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .disabled(model.activity != nil)
            .help(model.status.upstream.map { "当前上游：\($0)。点击可切换或取消跟踪。" }
                  ?? "未设上游。点击可选择上游分支。")
        } else if model.worktree.branch != nil {
            Text("未设上游")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
        }
    }

    private func upstreamButton(_ branch: RemoteBranch, current: String?) -> some View {
        let target = UpstreamBranch(remote: branch)
        let isCurrent = target.matches(current)
        return Button(isCurrent ? String(localized: "\(target.name)（当前上游）") : target.name) {
            Task { await model.setUpstream(target.ref) }
        }
        .disabled(isCurrent)
    }

    /// 合并 / 变基 / 拣选 / 回退中途停下来时的出路条。
    private func operationBanner(_ operation: RepositoryOperation) -> some View {
        HStack(spacing: 10) {
            Image(systemName: operation.systemImage)
                .foregroundStyle(.orange)

            VStack(alignment: .leading, spacing: 2) {
                Text(operation.label)
                    .font(.system(size: 12, weight: .semibold))
                Text(model.status.hasConflicts
                     ? "有 \(model.status.conflictCount) 个文件冲突。在下方「冲突」区逐个解决（或整体采用一侧）并标记为已解决，再点「继续」。"
                     : "冲突已解决。点「继续」完成\(operation.verb)。")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 8)

            Button("中止") { Task { await model.operationStep(.abort) } }
                .help("回到\(operation.verb)前的样子，什么都不改")
            if operation.supportsSkip {
                Button("跳过") { Task { await model.operationStep(.skip) } }
                    .help("丢掉当前这个提交，继续处理后面的")
            }
            Button("继续") { Task { await model.operationStep(.cont) } }
                .buttonStyle(.borderedProminent)
                .disabled(model.status.hasConflicts)
                .help(operation == .merge ? String(localized: "用 git 准备好的合并信息创建合并提交") : String(localized: "接着处理剩下的提交"))
        }
        .disabled(model.activity != nil)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
        .overlay {
            RoundedRectangle(cornerRadius: 8).stroke(.orange.opacity(0.3), lineWidth: 0.5)
        }
    }

    /// 拉取按钮。点主体按默认（上游）拉；点箭头展开「拉取自」：
    /// 远端 ▸ 它的分支，任意组合都能拉 —— feature 分支从 origin/main
    /// 同步主干正是主场景。
    @ViewBuilder
    private var pullControl: some View {
        let remotes = model.repository?.remotes ?? []
        let isBusy = model.worktree.branch == nil || model.activity != nil
        let canPull = model.status.upstream != nil || model.defaultRemote != nil
        // 总共有多少个可选的目标分支。只有 0 或 1 个时菜单没东西可选，
        // 展开箭头纯属噪音。
        let branchChoices = remotes.reduce(0) { $0 + remoteBranches(of: $1).count }

        if !remotes.isEmpty && branchChoices > 1 {
            Menu {
                ForEach(remotes) { remote in
                    let branches = remoteBranches(of: remote)
                    if !branches.isEmpty {
                        Menu {
                            ForEach(branches.prefix(60)) { branch in
                                Button {
                                    Task { await model.pull(from: remote, branch: branch.localName) }
                                } label: {
                                    if branch.localName == model.worktree.branch,
                                        remote.name == model.upstreamRemoteName {
                                        Text("\(branch.localName)（当前分支）")
                                    } else {
                                        Text(branch.localName)
                                    }
                                }
                            }
                        } label: {
                            Text(remote.name == model.upstreamRemoteName
                                 ? "\(remote.name)（当前上游） — \(remote.summary)"
                                 : "\(remote.name) — \(remote.summary)")
                        }
                    }
                }
            } label: {
                syncLabel(for: .pull, title: String(localized: "拉取"), symbol: .pull)
            } primaryAction: {
                Task { await model.pull() }
            }
            .menuStyle(.button)
            .tint(syncTint(for: .pull))
            .fixedSize()
            .disabled(isBusy || !canPull)
            .help("git pull --rebase --autostash：按上游拉取（点箭头可选任意远端的任意分支，变基拉取不产生合并提交）")
        } else {
            Button {
                Task { await model.pull() }
            } label: {
                syncLabel(for: .pull, title: String(localized: "拉取"), symbol: .pull)
            }
            .buttonStyle(.bordered)
            .tint(syncTint(for: .pull))
            .disabled(isBusy || !canPull)
            .help("git pull --rebase --autostash：本地提交重放到远端最新之上，不产生合并提交；工作区改动自动暂存恢复")
        }
    }

    /// 某个远端下的远端分支（`origin/main` 里去掉 `origin/` 的部分是 localName）。
    private func remoteBranches(of remote: NamedRemote) -> [RemoteBranch] {
        guard let all = model.repository?.remoteBranches else { return [] }
        let prefix = "\(remote.name)/"
        return all.filter { $0.name.hasPrefix(prefix) }
    }

    /// 点主体执行默认推送，点箭头选择远端及目标分支。
    @ViewBuilder
    private var pushControl: some View {
        let remotes = model.repository?.remotes ?? []

        if let sourceBranch = model.worktree.branch, !remotes.isEmpty {
            Menu {
                ForEach(remotes) { remote in
                    let branches = remoteBranches(of: remote).map {
                        String($0.name.dropFirst(remote.name.count + 1))
                    }.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
                    Menu {
                        if !branches.contains(sourceBranch) {
                            Button("推送到 \(sourceBranch)（同名分支）") {
                                Task { await model.push(to: remote, branch: sourceBranch) }
                            }
                        }
                        ForEach(branches, id: \.self) { branch in
                            let isUpstream = "\(remote.name)/\(branch)" == model.status.upstream
                            Button(isUpstream ? String(localized: "\(branch)（当前上游）") : branch) {
                                Task { await model.push(to: remote, branch: branch) }
                            }
                        }
                    } label: {
                        Text("\(remote.name) — \(remote.summary)")
                    }
                }
            } label: {
                syncLabel(for: .push, title: String(localized: "推送"), symbol: .push)
            } primaryAction: {
                Task { await model.push(to: remotes.count > 1 ? model.defaultRemote : nil) }
            }
            .menuStyle(.button)
            .tint(syncTint(for: .push))
            .fixedSize()
            .disabled(model.activity != nil)
            .help("点按钮执行默认推送，点箭头选择远端和目标分支")
        } else {
            Button {
                Task { await model.push() }
            } label: {
                syncLabel(for: .push, title: String(localized: "推送"), symbol: .push)
            }
            .buttonStyle(.bordered)
            .tint(syncTint(for: .push))
            .disabled(model.worktree.branch == nil || model.activity != nil)
            .help(model.status.upstream == nil ? "推送并建立上游跟踪" : "git push")
        }
    }

    /// 变基按钮。跟拉取、推送并排 —— 这三个都是「跟远端对齐」的动作，
    /// 变基按钮。跟拉取、推送并排 —— 这三个都是「跟远端对齐」的动作，
    /// 属于同一组，藏进菜单里等于让人猜它在哪。
    private var rebaseControl: some View {
        Button {
            sheet = .rebase(model)
        } label: {
            Label(String(localized: "变基"), symbol: .rebase, size: .small)
        }
        .buttonStyle(.bordered)
        .disabled(model.worktree.branch == nil || model.status.operation != nil || model.activity != nil)
        .help(rebaseHelp)
    }

    private var rebaseHelp: String {
        if model.worktree.branch == nil { return String(localized: "游离 HEAD 上没有分支可以变基") }
        if let operation = model.status.operation { return String(localized: "正在\(operation.verb)中，先处理上面那条横幅") }
        if let target = model.suggestedRebaseTarget {
            return String(localized: "把当前分支重放到 \(target) 上（可以改目标）")
        }
        return String(localized: "选一个分支，把当前分支重放到它上面")
    }

    /// 标签按钮。发布的收尾动作往往是「拉一把、打个版本标签、推上去」，
    /// 跟拉取/变基/推送是同一串动作，排在一起而不是埋进历史列表的右键菜单。
    private var tagControl: some View {
        Button {
            Task {
                // 取 HEAD 而不是历史列表的第一条 —— 列表可能被筛选过，
                // 「最新提交」标到半截历史上就麻烦了。
                if let head = await model.headCommit() {
                    sheet = .newTag(model, head)
                }
            }
        } label: {
            Label(String(localized: "标签"), symbol: .tag, size: .small)
        }
        .buttonStyle(.bordered)
        .disabled(model.status.operation != nil || model.activity != nil)
        .help("在当前分支最新提交（HEAD）上创建标签，名字自动预填下一个版本号")
    }

    /// 评审按钮。不可用时**保持在原位、禁用、把原因放进 tooltip**，
    /// 而不是整个消失 —— 消失了用户只会以为功能坏了。
    @ViewBuilder
    private var reviewControl: some View {
        switch model.pullRequestAction {
        case .view(let pullRequest):
            Button {
                navigateToPullRequest(pullRequest)
            } label: {
                Label(String(localized: "评审 \(pullRequest.displayNumber)"), symbol: .pullRequest(status: pullRequest.status), size: .small)
            }
            .buttonStyle(.bordered)
            .help("\(pullRequest.title)（点击在 Arvello 站内评审）")

        case .create:
            Button {
                sheet = .createPullRequest(model)
            } label: {
                Label(String(localized: "提交评审"), symbol: .pullRequest(status: .open), size: .small)
            }
            .buttonStyle(.bordered)
            .disabled(model.activity != nil)

        case .unavailable(let reason):
            Button {
            } label: {
                Label(String(localized: "提交评审"), symbol: .pullRequest(status: .open), size: .small)
            }
            .buttonStyle(.bordered)
            .disabled(true)
            .help(reason)
        }
    }

    private func navigateToPullRequest(_ pullRequest: PullRequest) {
        if let repository = model.repository {
            appModel.navigation.route = .init(repository: repository.id, pullRequest: pullRequest)
            appModel.navigation.page = .repositories
            appModel.selection = .repositoryHome(repository: repository.id)
        } else {
            SystemActions.openInBrowser(pullRequest.url)
        }
    }

    @ViewBuilder
    private var branchActions: some View {
        let busy = model.status.operation != nil || model.activity != nil
        let branches = (model.repository?.branches ?? []).filter { $0.name != model.worktree.branch }
        Menu("切换分支") {
            ForEach(branches) { branch in
                Button(branch.isCheckedOut ? String(localized: "\(branch.name)（已在其他工作树检出）") : branch.name) {
                    Task { await model.switchBranch(branch.name) }
                }
                .disabled(branch.isCheckedOut)
            }
        }
        .disabled(busy || branches.isEmpty)
        Button("合并分支…") { sheet = .mergeBranch(model) }
            .disabled(model.worktree.branch == nil || busy)
        Button("重命名当前分支…") {
            newBranchName = model.worktree.branch ?? ""
            showingRename = true
        }
        .disabled(model.worktree.branch == nil || busy)
        if model.canChangeUpstream {
            Button("设置上游分支…") { sheet = .upstream(model) }
                .disabled(model.activity != nil)
        }
    }

    private var actions: some View {
        HStack(spacing: 8) {
            // Group 1: 远端同步
            HStack(spacing: 4) {
                pullControl
                pushControl
            }

            Rectangle()
                .fill(Color(nsColor: .separatorColor).opacity(0.4))
                .frame(width: 1, height: 16)

            // Group 2: 分支操作
            HStack(spacing: 4) {
                rebaseControl
                tagControl
            }

            Rectangle()
                .fill(Color(nsColor: .separatorColor).opacity(0.4))
                .frame(width: 1, height: 16)

            // Group 3: 评审与主操作
            reviewControl

            // Group 4: 更多操作
            Menu {
                if !model.linkedTargets.isEmpty { Button("跨机器比较与同步…") { transferring = true } }
                // 远程工作树没有本机动作，复制给 user@host:path 形态。
                if model.isRemote {
                    if let server = model.repository?.server {
                        Button("浏览与编辑文件…") { browsing = true }
                        Button("在远程编辑器打开") {
                            if !SystemActions.openRemoteInEditor(server: server, remotePath: model.path.path) {
                                model.app?.report(
                                    title: String(localized: "无法打开远程编辑器"),
                                    detail: String(localized: "未找到可用的远程编辑器。请安装 Cursor 或 VS Code，并检查远程 SSH 配置。"),
                                    repository: model.repository, context: model.failureContext
                                )
                            }
                        }
                        Button("复制远程路径") {
                            SystemActions.copyToPasteboard("\(server.destination):\(model.path.path)")
                        }
                    }
                    if !model.worktree.isPrimary {
                        Button("移动工作树位置…") {
                            sheet = .moveRemoteWorktree(model)
                        }
                        .disabled(model.activity != nil)
                    }
                } else {
                    Button("在终端打开") { SystemActions.openInTerminal(model.path) }
                    Button("在编辑器打开") { SystemActions.openInEditor(model.path) }
                    Button("在 Finder 显示") { SystemActions.revealInFinder(model.path) }
                    if !model.worktree.isPrimary {
                        Button("移动工作树位置…") {
                            guard let destination = FolderPicker.chooseWorktreeLocation(suggesting: model.path),
                                  destination.standardizedFileURL.path != model.path.standardizedFileURL.path else { return }
                            Task { await model.moveCurrentWorktree(to: destination) }
                        }
                        .disabled(model.activity != nil)
                    }
                }
                Divider()
                branchActions
                Divider()
                Button("贮藏管理…") { sheet = .stash(model) }
                    .disabled(model.activity != nil)
                Button("撤回上次提交（保留改动至暂存区）…") { confirmingUndo = true }
                    .disabled(model.status.operation != nil || model.activity != nil)
                Divider()
                if let repository = model.repository {
                    Button("环境准备配置…") { sheet = .worktreeEnvConfig(repository) }
                    Button("重新运行环境准备") {
                        Task { await rerunWorktreePreparation(for: model.worktree, in: repository) }
                    }
                    if repository.preparation.run(for: model.path) != nil {
                        Button("查看环境准备日志…") { sheet = .preparationLogs(repository, model.path) }
                    }
                    if !model.worktree.isPrimary {
                        if model.worktree.isLocked {
                            Button("解锁工作树") {
                                Task { await repository.setLock(false, on: model.worktree) }
                            }
                        } else {
                            Button("锁定工作树…") { sheet = .lockWorktree(repository, model.worktree) }
                        }
                        let isArchived = repository.lifecycle.snapshot(for: model.path)?.isArchived == true
                        if isArchived {
                            Button("取消归档") {
                                Task { await repository.lifecycle.unarchive(model.worktree, in: repository) }
                            }
                        } else {
                            Button("归档工作树") {
                                Task { await repository.lifecycle.archive(model.worktree, lock: true, in: repository) }
                            }
                        }
                        Button("删除工作树…", role: .destructive) {
                            sheet = .removeWorktree(repository, model.worktree)
                        }
                    }
                    Divider()
                }
                Button("刷新") { Task { await model.refresh() } }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 12, weight: .regular))
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("工作树操作")
        }
        .controlSize(.small)
    }

    @ViewBuilder
    private func syncLabel(
        for action: WorktreeModel.SyncFeedback.Action,
        title: String,
        symbol: ArvelloSymbol
    ) -> some View {
        if let feedback = model.syncFeedback, feedback.action == action {
            switch feedback.phase {
            case .running:
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("\(title)中")
                }
            case .succeeded:
                Label(String(localized: "\(title)完成"), symbol: .checkmark, size: .small)
            case .failed:
                Label(String(localized: "\(title)失败"), symbol: .conflict, size: .small)
            }
        } else {
            Label(title, symbol: symbol, size: .small)
        }
    }

    private func syncTint(for action: WorktreeModel.SyncFeedback.Action) -> Color? {
        guard let feedback = model.syncFeedback, feedback.action == action else { return nil }
        switch feedback.phase {
        case .running: return nil
        case .succeeded: return .green
        case .failed: return .red
        }
    }
}

// MARK: - PR 摘要卡片

struct PullRequestSummaryCard: View {
    @Environment(AppModel.self) private var appModel
    var repository: RepositoryModel?
    let pullRequest: PullRequest

    var body: some View {
        HStack(spacing: 10) {
            Button {
                openInAppReview()
            } label: {
                HStack(spacing: 10) {
                    ArvelloSymbolView(.pullRequest(status: pullRequest.status), size: .medium, role: .custom(statusTint))
                        .frame(width: 18)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text("#\(pullRequest.number)")
                                .font(.system(size: 11, weight: .bold, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(statusTint)
                            Text(pullRequest.title)
                                .font(.system(size: 12.5, weight: .medium))
                                .lineLimit(1)
                                .foregroundStyle(.primary)
                        }

                        HStack(spacing: 8) {
                            Text("\(pullRequest.headRefName) → \(pullRequest.baseRefName)")
                                .lineLimit(1)
                                .truncationMode(.middle)

                            if let review = pullRequest.review.label,
                               let icon = pullRequest.review.systemImage {
                                Label(review, systemImage: icon)
                                    .foregroundStyle(reviewTint)
                            }
                            if let checks = pullRequest.checks.label,
                               let icon = pullRequest.checks.systemImage {
                                Label(checks, systemImage: icon)
                                    .foregroundStyle(checksTint)
                            }
                        }
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                    }

                    Spacer(minLength: 8)

                    HStack(spacing: 4) {
                        Text("站内评审")
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                    }
                    .font(ArvelloStyle.caption)
                    .foregroundStyle(statusTint)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Rectangle()
                .fill(statusTint.opacity(0.2))
                .frame(width: 1, height: 16)

            Button {
                SystemActions.openInBrowser(pullRequest.url)
            } label: {
                Image(systemName: "arrow.up.forward.square")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.borderless)
            .help("在浏览器中打开")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .stroke(statusTint.opacity(0.25), lineWidth: 0.8)
        }
    }

    private func openInAppReview() {
        if let repository {
            appModel.navigation.route = .init(repository: repository.id, pullRequest: pullRequest)
            appModel.navigation.page = .repositories
            appModel.selection = .repositoryHome(repository: repository.id)
        } else {
            SystemActions.openInBrowser(pullRequest.url)
        }
    }

    private var statusTint: Color {
        switch pullRequest.status {
        case .open: .green
        case .draft: .gray
        case .merged: .purple
        case .closed: .red
        }
    }

    private var reviewTint: Color {
        switch pullRequest.review {
        case .approved: .green
        case .changesRequested: .orange
        case .pending, .none: .secondary
        }
    }

    private var checksTint: Color {
        switch pullRequest.checks {
        case .passing: .green
        case .failing: .red
        case .running: .orange
        case .none: .secondary
        }
    }
}
