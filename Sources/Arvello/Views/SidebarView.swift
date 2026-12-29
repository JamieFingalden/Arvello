import SwiftUI

struct SidebarView: View {
    @Environment(AppModel.self) private var model
    @Binding var sheet: RootView.ActiveSheet?

    var body: some View {
        @Bindable var model = model

        List {
            sidebarSectionHeader(String(localized: "概览"))
            overviewRow("Daily", symbol: "book.closed", page: .daily)
            overviewRow("Workspace", symbol: "tray", page: .workspace)

            sidebarSectionHeader(String(localized: "代码仓库"))
            // 以项目为单位：同一项目的本地副本和远程副本合并成一个条目，
            // 工作树行上用位置标记区分（本机 / 服务器名）。
            ForEach(model.projects) { project in
                ProjectSection(project: project, sheet: $sheet)
            }

            // 底部的服务器管理区：项目在上面按 origin 合并了，
            // 服务器的增删改和连接状态留在这里。
            // 保持扁平列表，避免 NSOutlineView 的 Section 折叠断言。
            sidebarSectionHeader(String(localized: "远程主机"), topPadding: ArvelloStyle.Space.md)
            if model.remoteServers.isEmpty {
                Button {
                    sheet = .addRemoteServer
                } label: {
                    Label("连接远程服务器…", systemImage: "server.rack")
                        .font(ArvelloStyle.body)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        // 与工作树行同一缩进（18），不要自成一派。
                        .padding(.leading, 18)
                        .frame(minHeight: SidebarMetrics.rowHeight, alignment: .center)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                // 侧栏 List 的行不套 listRowBackground 时，点按会闪系统默认的
                // 整行高亮 —— 这行不是可选中项，给个透明背景压掉。
                .listRowBackground(Color.clear)
            } else {
                ForEach(model.remoteServers) { server in
                    RemoteServerRow(server: server, sheet: $sheet)
                        .listRowBackground(Color.clear)
                }
            }
        }
        .listStyle(.sidebar)
        .font(ArvelloStyle.body)
        .environment(\.defaultMinListRowHeight, 22)
        .listRowInsets(EdgeInsets(top: 0, leading: 6, bottom: 0, trailing: 6))
    }

    private func sidebarSectionHeader(_ title: String, topPadding: CGFloat = 0) -> some View {
        Text(title)
            .font(ArvelloStyle.sidebarSectionHeader)
            .foregroundStyle(.tertiary)
            .tracking(0.3)
            .frame(height: 20, alignment: .bottomLeading)
            .padding(.top, topPadding)
            .padding(.leading, 8)
            .listRowBackground(Color.clear)
    }

    private func overviewRow(_ title: String, symbol: String, page: AppNavigationState.Page) -> some View {
        Button { model.navigation.show(page) } label: {
            Label(title, systemImage: symbol)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, 8).frame(height: SidebarMetrics.rowHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowBackground(sidebarSelectionBackground(model.navigation.page == page))
    }
}

/// Finder 侧栏式选中态的通用实现（供仓库区块里的各行共用）。
func sidebarSelectionBackground(_ isSelected: Bool, rowHeight: CGFloat? = nil) -> some View {
    SidebarSelectionBackground(isSelected: isSelected, rowHeight: rowHeight)
}

private struct SidebarSelectionBackground: View {
    let isSelected: Bool
    var rowHeight: CGFloat?
    @Environment(\.controlActiveState) private var controlActiveState
    @Environment(\.colorSchemeContrast) private var colorContrast

    var body: some View {
        RoundedRectangle(cornerRadius: ArvelloStyle.smallRadius, style: .continuous)
            .fill(
                isSelected
                    ? (colorContrast == .increased
                        ? Color.accentColor.opacity(0.25)
                        : (controlActiveState == .inactive ? ArvelloStyle.inactiveSelection : ArvelloStyle.selection))
                    : Color.clear
            )
            .frame(height: rowHeight.map { $0 - 4 })
            .padding(.horizontal, 4)
            .padding(.vertical, 2)
            // 原生侧栏把仓库间距计入背景高度；居中对齐才能与行内容保持一致。
            .frame(maxHeight: .infinity)
    }
}

/// 侧边栏行的统一高度：仓库行、工作树行、折叠三角都用它，节奏才一致。
enum SidebarMetrics {
    static let rowHeight: CGFloat = 30
    static let repositoryHeight: CGFloat = 32
}

// MARK: - 项目区块

/// 侧边栏里一个项目的整块：主页入口置顶，本地和各服务器的**全部**工作树
/// 缩进在它下面、可收起展开 —— 同名分支靠位置标记区分在哪台机器上。
/// 层级语义：项目 → 项目主页（仓库级）→ 工作树（检出级）。
private struct ProjectSection: View {
    @Environment(AppModel.self) private var model
    let project: AppModel.ProjectGroup
    @Binding var sheet: RootView.ActiveSheet?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage private var worktreesExpanded: Bool
    @AppStorage private var archivedExpanded: Bool

    init(project: AppModel.ProjectGroup, sheet: Binding<RootView.ActiveSheet?>) {
        self.project = project
        _sheet = sheet
        _worktreesExpanded = AppStorage(wrappedValue: true, "sidebar.projectExpanded.\(project.key)")
        _archivedExpanded = AppStorage(wrappedValue: false, "sidebar.archivedExpanded.\(project.key)")
    }

    // 不包 Section：侧边栏 List 底层是 NSOutlineView，Section 是它的父节点，
    // 动画移除子行时两者行数对不上会直接闪退（_validateParentRowEntry）。
    // 现在没有 Section 头了，拆平成纯行列表，从结构上消除这个父节点。
    @ViewBuilder
    var body: some View {
        @Bindable var model = model

        // homeRepository 按构造不可能为 nil（组里至少有一个仓库），防御一下。
        if let home = project.repositories.first(where: {
            model.selection == .repositoryHome(repository: $0.id)
        }) ?? project.homeRepository {
            // 仓库行 = 主页入口 + 工作树的折叠开关（三角长在仓库行上，
            // Finder/Xcode 的形态）。主页入口优先使用本机副本，同一项目共用平台数据。
            let homeSelection = AppModel.Selection.repositoryHome(repository: home.id)
            let homeIsSelected = model.navigation.page == .repositories && model.selection == homeSelection
            let worktreeCount = project.mergedWorktrees.count

            HStack(spacing: 6) {
                Button {
                    // 动画安全的前提是拆平结构（无 Section 父节点）——已用无头脚本验证：
                    // 折叠/展开/快速连点都不再触发 NSOutlineView 断言。
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
                        worktreesExpanded.toggle()
                    }
                } label: {
                    Image(systemName: worktreesExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 12, height: SidebarMetrics.repositoryHeight)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(worktreesExpanded ? String(localized: "收起工作树") : String(localized: "展开工作树（\(worktreeCount) 个）"))

                Button {
                    model.selection = homeSelection
                } label: {
                    RepositoryHomeRow(
                        repository: home,
                        copies: project.repositories,
                        isSelected: homeIsSelected,
                        sheet: $sheet
                    )
                }
                .buttonStyle(.plain)
            }
            .listRowInsets(EdgeInsets(top: 0, leading: 8, bottom: 0, trailing: 8))
            .listRowBackground(sidebarSelectionBackground(homeIsSelected, rowHeight: SidebarMetrics.repositoryHeight))
            .contextMenu {
                newWorktreeMenu
                if project.locals.count > 1 {
                    Menu("在 Finder 显示") {
                        ForEach(project.locals) { local in
                            Button(local.root.path) { SystemActions.revealInFinder(local.root) }
                        }
                    }
                } else if let local = project.local {
                    Button("在 Finder 显示") { SystemActions.revealInFinder(local.root) }
                }
            }

            if worktreesExpanded {
                // 拆分为活跃与已归档两组，已归档默认折叠在底部，保持扁平列表无 Section 父节点。
                let activeEntries = project.mergedWorktrees.filter { entry in
                    entry.repository.lifecycle.snapshot(for: entry.worktree.path)?.isArchived != true
                }
                let archivedEntries = project.mergedWorktrees.filter { entry in
                    entry.repository.lifecycle.snapshot(for: entry.worktree.path)?.isArchived == true
                }

                // 组内按机器与路径去重后的工作树（同一仓库的多个打开条目只出一遍）；
                // 本地条目的在前 —— 本地是响应最快的主场。
                ForEach(activeEntries, id: \.id) { entry in
                    let repository = entry.repository
                    let worktree = entry.worktree
                    let marker = locationMarker(for: repository)
                    let selection = AppModel.Selection.worktree(
                        repository: repository.id,
                        worktree: worktree.path
                    )
                    let isSelected = model.navigation.page == .repositories && model.selection == selection

                    Button {
                        model.selection = selection
                    } label: {
                        WorktreeRow(
                            repository: repository,
                            worktree: worktree,
                            isSelected: isSelected,
                            marker: marker
                        )
                    }
                    .buttonStyle(.plain)
                    .listRowInsets(EdgeInsets(top: 0, leading: 8, bottom: 0, trailing: 8))
                    // 缩进到仓库行图标正下方：三角(12) + 间距(6)。
                    .padding(.leading, 18)
                    .listRowBackground(sidebarSelectionBackground(isSelected))
                    .contextMenu {
                        worktreeMenu(repository: repository, worktree: worktree)
                    }
                }

                if !archivedEntries.isEmpty {
                    Button {
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                            archivedExpanded.toggle()
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: archivedExpanded ? "chevron.down" : "chevron.right")
                                .font(.system(size: 8.5, weight: .semibold))
                                .foregroundStyle(.tertiary)
                                .frame(width: 10)
                            Image(systemName: "archivebox")
                                .font(.system(size: 10))
                                .foregroundStyle(.tertiary)
                            Text("已归档（\(archivedEntries.count)）")
                                .font(ArvelloStyle.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                        }
                        .frame(height: 24, alignment: .center)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .listRowInsets(EdgeInsets(top: 0, leading: 8, bottom: 0, trailing: 8))
                    .padding(.leading, 20)
                    .listRowBackground(Color.clear)

                    if archivedExpanded {
                        ForEach(archivedEntries, id: \.id) { entry in
                            let repository = entry.repository
                            let worktree = entry.worktree
                            let marker = locationMarker(for: repository)
                            let selection = AppModel.Selection.worktree(
                                repository: repository.id,
                                worktree: worktree.path
                            )
                            let isSelected = model.navigation.page == .repositories && model.selection == selection

                            Button {
                                model.selection = selection
                            } label: {
                                WorktreeRow(
                                    repository: repository,
                                    worktree: worktree,
                                    isSelected: isSelected,
                                    marker: marker
                                )
                                .opacity(0.75)
                            }
                            .buttonStyle(.plain)
                            .listRowInsets(EdgeInsets(top: 0, leading: 8, bottom: 0, trailing: 8))
                            .padding(.leading, 26)
                            .listRowBackground(sidebarSelectionBackground(isSelected))
                            .contextMenu {
                                worktreeMenu(repository: repository, worktree: worktree)
                            }
                        }
                    }
                }
            }
        }
    }

    /// 位置标记：远程副本标服务器名；本地副本只在「混合项目」里标「本机」——
    /// 纯本地项目里那是默认态，标了反而吵。
    private func locationMarker(for repository: RepositoryModel) -> LocationMarker? {
        if repository.isRemote, let server = repository.server {
            return .server(server)
        }
        return project.isMixed ? .local : nil
    }

    /// 跨多台机器的项目，新建工作树要选在哪边建。
    @ViewBuilder
    private var newWorktreeMenu: some View {
        if project.repositories.count > 1 {
            Menu("新建工作树…") {
                ForEach(project.repositories) { repository in
                    Button(locationName(of: repository)) {
                        sheet = .newWorktree(repository)
                    }
                }
            }
        } else if let only = project.homeRepository {
            Button("新建工作树…") { sheet = .newWorktree(only) }
        }
    }

    private func locationName(of repository: RepositoryModel) -> String {
        let location = repository.server?.displayName ?? String(localized: "本机")
        return "\(location) · \(repository.root.path)"
    }

    @ViewBuilder
    private func worktreeMenu(repository: RepositoryModel, worktree: Worktree) -> some View {
        // 远程服务器上的工作树没有本机动作可给（Finder / 终端 / 编辑器都打不开），
        // 复制路径给 `user@host:path` 形态，可以直接贴进 ssh scp 之类。
        if repository.isRemote, let server = repository.server {
            Button("复制远程路径") {
                SystemActions.copyToPasteboard("\(server.destination):\(worktree.path.path)")
            }
            if !worktree.isPrimary, let worktreeModel = repository.worktreeModel(for: worktree.path) {
                Button("移动工作树位置…") {
                    sheet = .moveRemoteWorktree(worktreeModel)
                }
            }
        } else {
            Button("在终端打开") { SystemActions.openInTerminal(worktree.path) }
            Button("在编辑器打开") { SystemActions.openInEditor(worktree.path) }
            Button("在 Finder 显示") { SystemActions.revealInFinder(worktree.path) }
            Button("复制路径") { SystemActions.copyToPasteboard(worktree.path.path) }
        }

        Button("重新运行环境准备") {
            Task { await rerunWorktreePreparation(for: worktree, in: repository) }
        }
        if repository.preparation.run(for: worktree.path) != nil {
            Button("查看准备日志…") {
                sheet = .preparationLogs(repository, worktree.path)
            }
        }

        Divider()

        if worktree.isLocked {
            Button("解锁") {
                Task { await repository.setLock(false, on: worktree) }
            }
        } else if !worktree.isPrimary {
            Button("锁定…") {
                sheet = .lockWorktree(repository, worktree)
            }
        }

        if !worktree.isPrimary {
            let isArchived = repository.lifecycle.snapshot(for: worktree.path)?.isArchived == true
            if isArchived {
                Button("取消归档") {
                    Task { await repository.lifecycle.unarchive(worktree, in: repository) }
                }
            } else {
                Button("归档") {
                    Task { await repository.lifecycle.archive(worktree, lock: true, in: repository) }
                }
            }
        }

        // 主工作树就是仓库本体，删了等于删仓库。git 自己也拒绝，这里直接不给这个入口。
        if !worktree.isPrimary {
            Divider()
            Button("删除工作树…", role: .destructive) {
                sheet = .removeWorktree(repository, worktree)
            }
        }
    }
}
