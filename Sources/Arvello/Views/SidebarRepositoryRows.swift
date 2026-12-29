import SwiftUI

// MARK: - PR 入口行

/// 仓库行：项目名即主页入口。点进去是项目主页（PR、CI/CD 等分栏），
/// 菜单里放仓库级操作（原仓库标题行的功能全部搬过来了）。
struct RepositoryHomeRow: View {
    @Environment(AppModel.self) private var model
    let repository: RepositoryModel
    let copies: [RepositoryModel]
    let isSelected: Bool
    @Binding var sheet: RootView.ActiveSheet?
    @Environment(\.controlActiveState) private var controlActiveState
    @Environment(\.colorSchemeContrast) private var colorContrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovering = false
    @FocusState private var menuFocused: Bool

    // 同一项目的副本共享远端，使用已加载的副本，不能把各副本数量相加。
    private var reviewRepository: RepositoryModel {
        if repository.hasLoadedOpenPullRequests { return repository }
        return copies.first { $0.hasLoadedOpenPullRequests } ?? repository
    }

    var body: some View {
        HStack(spacing: 8) {
            ArvelloSymbolView(
                .repository,
                size: .medium,
                role: isSelected && controlActiveState != .inactive ? .accent : .secondary
            )
            .frame(width: 16)

            Text(repository.name)
                .font(ArvelloStyle.body.weight(.medium))
                .lineLimit(1)
                .truncationMode(.tail)
                .help(repository.name + "\n" + repository.root.path)
                .foregroundStyle(.primary)

            if repository.isRefreshing {
                ProgressView().controlSize(.mini)
            }

            Spacer(minLength: 4)

            if let count = reviewRepository.openPullRequestCountLabel {
                Badge(text: "\(reviewRepository.forge?.kind.shortTerm ?? "PR") \(count)", tint: .green)
                    .fixedSize()
                    .help("开放中的\(reviewRepository.reviewTerm)：\(count) 个（包含草稿）")
                    .accessibilityLabel("开放中的\(reviewRepository.reviewTerm) \(count) 个，包含草稿")
            }

            Menu {
                if copies.count > 1 {
                    ForEach(copies) { copy in
                        Menu("\(copy.server?.displayName ?? String(localized: "本机")) · \(copy.root.path)") {
                            Button("打开项目主页") {
                                model.selection = .repositoryHome(repository: copy.id)
                            }
                            repositoryMenu(copy)
                        }
                    }
                } else {
                    repositoryMenu(repository)
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(ArvelloStyle.toolIcon)
                    .frame(width: ArvelloStyle.toolHitArea, height: ArvelloStyle.toolHitArea)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("仓库操作")
            .accessibilityLabel("仓库操作")
            .focused($menuFocused)
            .opacity(isHovering || isSelected || menuFocused || colorContrast == .increased ? 1 : 0)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: isHovering)
        }
        // 仓库行略高于检出行，建立父子层级。
        .frame(height: SidebarMetrics.repositoryHeight, alignment: .center)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
    }

    @ViewBuilder
    private func repositoryMenu(_ repository: RepositoryModel) -> some View {
        Button("新建工作树…") { sheet = .newWorktree(repository) }
        Button("工作树治理…") {
            ProjectHomeTabRouter.requestWorktreesTab(for: repository.id)
            model.selection = .repositoryHome(repository: repository.id)
        }
        Button("工作树环境配置…") { sheet = .worktreeEnvConfig(repository) }
        Button("抓取远端") {
            Task { await repository.fetch() }
        }
        .disabled(!repository.hasRemote)

        Divider()

        Button("修复工作树引用") {
            Task { await repository.lifecycle.repair(in: repository) }
        }
        .help("git worktree repair：修复目录移动后的工作树管理文件引用")

        Button("清理失效工作树") {
            Task { await repository.pruneWorktrees() }
        }
        .help("git worktree prune：清掉目录已被手工删除、但 git 还记着的工作树")

        let reclaimTargets = repository.worktrees.filter { !$0.isPrimary && !$0.isBare && !$0.isLocked }
        Button("批量回收工作树…") {
            sheet = .batchReclaimWorktrees(repository, reclaimTargets)
        }
        .disabled(reclaimTargets.isEmpty)

        Button("清理已合并分支…") { sheet = .cleanupBranches(repository) }
            .disabled(repository.staleBranches.isEmpty)

        Button("管理远端分支…") { sheet = .remoteBranches(repository) }
            .disabled(repository.remoteBranches.isEmpty)

        Divider()

        if repository.isRemote, let server = repository.server {
            Button("复制远程路径") {
                SystemActions.copyToPasteboard("\(server.destination):\(repository.root.path)")
            }
        } else {
            Button("在 Finder 显示") { SystemActions.revealInFinder(repository.root) }
            Button("复制路径") { SystemActions.copyToPasteboard(repository.root.path) }
        }

        Divider()

        Button("从 Arvello 移除", role: .destructive) {
            if repository.isRemote {
                model.closeRemoteProject(repository)
            } else {
                model.closeRepository(repository)
            }
        }
    }
}

// MARK: - 服务器管理行

/// 列表底部的服务器行：状态点 + 名字 + 菜单。项目在上面按 origin 合并了，
/// 这里只负责增删改；点这一行直接进入「添加项目」。
struct RemoteServerRow: View {
    @Environment(AppModel.self) private var model
    let server: RemoteServer
    @Binding var sheet: RootView.ActiveSheet?
    @Environment(\.colorSchemeContrast) private var colorContrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovering = false
    @FocusState private var menuFocused: Bool

    private var probe: RemoteProbe { model.connections.health[server.id]?.probe ?? .unknown }

    var body: some View {
        HStack(spacing: 6) {
            Button {
                model.navigation.showServer(server)
            } label: {
                HStack(spacing: 6) {
                    ArvelloSymbolView(.remoteServer, size: .medium, role: .secondary)
                        .frame(width: 16)

                    Text(server.displayName)
                        .font(ArvelloStyle.body)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .foregroundStyle(.primary)

                    statusDot

                    Spacer(minLength: 2)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("打开「\(server.displayName)」主页\n\(server.destination)")

            Menu {
                Button("添加项目…") { sheet = .addRemoteProject(server) }
                Divider()
                if let state = model.connections.health[server.id], state.failures > 0 {
                    Text("下次重试 \(state.retryAt.formatted(date: .omitted, time: .standard))")
                    ForEach(model.registeredPaths(on: server), id: \.self) { path in
                        if let last = model.connections.snapshots[server.id.uuidString + ":" + path] {
                            Text("\(path) · \(last.branches.joined(separator: String(localized: "、"))) · \(last.changed) 个有改动")
                        } else {
                            Text(path)
                        }
                    }
                }
                Button("重新连接") { Task { await model.reconnect(server) } }
                Button("编辑服务器…") { sheet = .editRemoteServer(server) }
                Button(role: .destructive) {
                    model.removeRemoteServer(server)
                } label: {
                    Text("移除服务器")
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(ArvelloStyle.toolIcon)
                    .frame(width: ArvelloStyle.toolHitArea, height: ArvelloStyle.toolHitArea)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("远程服务器操作")
            .accessibilityLabel("远程服务器操作")
            .focused($menuFocused)
            .opacity(isHovering || menuFocused || colorContrast == .increased ? 1 : 0)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: isHovering)
        }
        .frame(height: SidebarMetrics.rowHeight, alignment: .center)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(model.navigation.page == .server && model.navigation.serverID == server.id ? Color.accentColor.opacity(0.13) : .clear, in: RoundedRectangle(cornerRadius: 5))
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
    }

    @ViewBuilder
    private var statusDot: some View {
        if probe == .checking {
            ProgressView().controlSize(.mini).help("正在检测连接…")
        } else {
            let summary = probeSummary
            HStack(spacing: ArvelloStyle.Space.xs) {
                Circle().fill(summary.color).frame(width: 6, height: 6)
                Text(probeLabel).font(ArvelloStyle.caption).foregroundStyle(.secondary)
            }
            .help(summary.text)
            .accessibilityLabel(summary.text)
        }
    }

    private var probeLabel: String {
        switch probe {
        case .unknown: String(localized: "未检测")
        case .checking: String(localized: "检测中")
        case .ready: String(localized: "可用")
        case .failed: String(localized: "连接失败")
        }
    }

    private var probeSummary: (text: String, color: Color) {
        switch probe {
        case .unknown: (String(localized: "尚未检测连接"), .gray.opacity(0.45))
        case .checking: (String(localized: "正在检测连接…"), .gray.opacity(0.45))
        case .ready(let version): (String(localized: "检测成功：\(version)"), .green)
        case .failed(let reason): (String(localized: "连接失败：\(reason)"), .red)
        }
    }
}
