import SwiftUI

/// 主页的分栏。
enum ProjectHomeTab: Hashable {
    case pullRequests
    case ci
    case worktrees
}

extension Notification.Name {
    /// 侧边栏等入口请求切换到当前项目主页的「工作树」治理中心。
    static let arvelloShowWorktreesTab = Notification.Name("arvello.showWorktreesTab")
}

/// 跨挂载时机传递「打开项目主页工作树分栏」请求，避免首次挂载前发通知丢失。
@MainActor
enum ProjectHomeTabRouter {
    private static var pendingWorktreesRepos: Set<RepoID> = []

    static func requestWorktreesTab(for repoID: RepoID) {
        pendingWorktreesRepos.insert(repoID)
        NotificationCenter.default.post(name: .arvelloShowWorktreesTab, object: repoID)
    }

    @discardableResult
    static func consumeWorktreesRequest(for repoID: RepoID) -> Bool {
        pendingWorktreesRepos.remove(repoID) != nil
    }
}

/// 项目主页：仓库级功能的唯一入口。
///
/// 侧边栏每个仓库只有一行（名字即入口），PR、CI/CD、工作树治理等仓库级功能
/// 都是主页里的分栏 tab —— 以后加仓库级能力只加 tab，
/// 侧边栏不会再一行行长下去。
struct ProjectHomeView: View {
    let repository: RepositoryModel
    var sheet: Binding<RootView.ActiveSheet?>? = nil
    @Environment(AppModel.self) private var appModel

    @Environment(\.repositoryPageActive) private var active
    @State private var tab: ProjectHomeTab
    @State private var visitedCI = false
    @State private var visitedWorktrees: Bool

    init(repository: RepositoryModel, sheet: Binding<RootView.ActiveSheet?>? = nil) {
        self.repository = repository
        self.sheet = sheet
        let requestedWorktrees = ProjectHomeTabRouter.consumeWorktreesRequest(for: repository.id)
        // 纯本地无托管平台仓库或显式请求治理页时直接打开「工作树」治理中心。
        let initialTab: ProjectHomeTab = (requestedWorktrees || repository.forge == nil) ? .worktrees : .pullRequests
        _tab = State(initialValue: initialTab)
        _visitedWorktrees = State(initialValue: initialTab == .worktrees)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ZStack {
                PullRequestListView(repository: repository, projectTab: $tab)
                    .environment(\.repositoryPageActive, active && tab == .pullRequests)
                    .retainedPage(tab == .pullRequests)
                if visitedCI {
                    CIView(repository: repository, projectTab: $tab)
                        .environment(\.repositoryPageActive, active && tab == .ci)
                        .retainedPage(tab == .ci)
                }
                if visitedWorktrees {
                    WorktreeLifecycleView(repository: repository, projectTab: $tab, sheet: sheet)
                        .environment(\.repositoryPageActive, active && tab == .worktrees)
                        .retainedPage(tab == .worktrees)
                }
            }
            .onChange(of: tab) { _, tab in
                if tab == .ci { visitedCI = true }
                if tab == .worktrees { visitedWorktrees = true }
            }
            .onAppear {
                if ProjectHomeTabRouter.consumeWorktreesRequest(for: repository.id) {
                    visitedWorktrees = true
                    tab = .worktrees
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .arvelloShowWorktreesTab)) { note in
                guard let repoID = note.object as? RepoID, repoID == repository.id else { return }
                ProjectHomeTabRouter.consumeWorktreesRequest(for: repoID)
                visitedWorktrees = true
                tab = .worktrees
            }
            .onChange(of: appModel.navigation.route?.id, initial: true) { _, _ in
                guard let route = appModel.navigation.route, route.matches(repository) else { return }
                if route.pipeline != nil { visitedCI = true; tab = .ci }
                if route.pullRequest != nil { tab = .pullRequests }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: - 头部

    private var header: some View {
        VStack(spacing: 0) {
            HStack(spacing: ArvelloStyle.Space.md) {
                VStack(alignment: .leading, spacing: ArvelloStyle.Space.xs) {
                    Text(repository.name)
                        .font(ArvelloStyle.title)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(repository.name)
                    HStack(spacing: ArvelloStyle.Space.xs) {
                        if let forge = repository.forge {
                            Text(forge.kind.displayName).fixedSize()
                            Text("·")
                        }
                        Text(repository.slug ?? repository.root.path)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .font(ArvelloStyle.caption)
                    .foregroundStyle(.secondary)
                    .help(repository.root.path)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if repository.forge != nil {
                    ViewThatFits(in: .horizontal) {
                        automaticReviewToggle(compact: false)
                        automaticReviewToggle(compact: true)
                    }
                }

                if let remote = remoteURL {
                    Button { NSWorkspace.shared.open(remote) } label: {
                        Label("浏览器", systemImage: "arrow.up.forward.square")
                            .labelStyle(.iconOnly)
                            .font(ArvelloStyle.toolIcon)
                            .frame(width: ArvelloStyle.toolHitArea, height: ArvelloStyle.toolHitArea)
                    }
                    .buttonStyle(.borderless)
                    .modifier(ArvelloRowHover())
                    .tint(.secondary)
                    .help("在平台的网页上打开这个仓库")
                    .accessibilityLabel("在浏览器打开仓库")
                }
            }
            .controlSize(.small)
            .padding(.horizontal, ArvelloStyle.Space.lg)
            .frame(height: 56)

        }
        .background(.bar)
    }

    /// 自动审查此刻的状态短语（开关的 accessibility 值和帮助文案共用）。
    private var automaticReviewStatus: String {
        let enabled = appModel.automaticAIReviewEnabled(for: repository.root)
        let running = repository.pullRequests.contains {
            appModel.isAIReviewing(for: repository.root, pullRequestNumber: $0.number)
        }
        return !enabled ? String(localized: "已关闭") : !appModel.canUseAIGeneration ? String(localized: "已暂停") : running ? String(localized: "审查中") : String(localized: "已开启")
    }

    private func automaticReviewToggle(compact: Bool) -> some View {
        let enabled = appModel.automaticAIReviewEnabled(for: repository.root)
        let running = repository.pullRequests.contains {
            appModel.isAIReviewing(for: repository.root, pullRequestNumber: $0.number)
        }
        let status = automaticReviewStatus
        return Toggle(isOn: Binding(
            get: { appModel.automaticAIReviewEnabled(for: repository.root) },
            set: { appModel.setAutomaticAIReviewEnabled($0, for: repository.root) }
        )) {
            HStack(spacing: ArvelloStyle.Space.xs) {
                if running && enabled && appModel.canUseAIGeneration {
                    ProgressView().controlSize(.mini)
                        .frame(width: ArvelloStyle.Space.lg, height: ArvelloStyle.Space.lg)
                        .help(status)
                } else {
                    Image(systemName: "sparkles").font(ArvelloStyle.toolIcon).foregroundStyle(.secondary)
                        .frame(width: ArvelloStyle.Space.lg, height: ArvelloStyle.Space.lg)
                }
                if !compact {
                    Text("自动审查").font(ArvelloStyle.metadata)
                    if enabled && !appModel.canUseAIGeneration {
                        Image(systemName: "pause.circle").foregroundStyle(.secondary).help(status)
                    }
                }
            }
        }
        .toggleStyle(.switch)
        .controlSize(.small)
        .fixedSize()
        .disabled(!appModel.canUseAIGeneration)
        .accessibilityLabel("当前仓库自动审查")
        .accessibilityValue(status)
        .help(reviewToggleHelp)
    }

    /// 自动审查开关的完整说明。发布状态必须写明：它决定风险意见会不会
    /// 以用户账号出现在公开讨论区，是用户最需要知情的一项。
    private var reviewToggleHelp: String {
        guard appModel.canUseAIGeneration else {
            return String(localized: "AI 功能当前不可用，自动审查已暂停。请在设置中启用 AI 并配置服务。")
        }
        var help = String(localized: "当前仓库自动审查\(automaticReviewStatus)。Arvello 运行期间自动审查新 PR；后续推送只通知你，由你决定是否重新审查。")
        if appModel.automaticAIReviewPublishEnabled(for: repository.root) {
            help += String(localized: "风险发现会自动发布到讨论区。")
        } else {
            help += String(localized: "风险发现不自动发布（可在设置 · AI 开启），详情页可逐条发布。")
        }
        return help
    }

    /// 远端网页地址：从 origin 的 host/path 拼，不依赖平台接口。
    private var remoteURL: URL? {
        guard let origin = repository.origin else { return nil }
        let scheme = origin.scheme ?? "https"
        var components = URLComponents()
        components.scheme = scheme
        components.host = origin.host
        if let port = origin.port { components.port = port }
        components.path = "/\(origin.path)"
        return components.url
    }
}

/// 项目导航与内容操作共用一条工具栏，避免重复标题占用纵向空间。
struct ProjectHomeNavigation: View {
    let repository: RepositoryModel
    @Binding var selection: ProjectHomeTab

    var body: some View {
        Picker("项目导航", selection: $selection) {
            Text(repository.reviewTerm).tag(ProjectHomeTab.pullRequests)
            Text("CI/CD").tag(ProjectHomeTab.ci)
            Text("工作树").tag(ProjectHomeTab.worktrees)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .controlSize(.regular)
        .fixedSize()
    }
}
