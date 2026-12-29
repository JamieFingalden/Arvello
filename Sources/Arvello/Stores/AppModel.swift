import Foundation
import Observation

struct AIReviewGenerationRequest: Sendable {
    var pullRequest: PullRequest
    var files: [FileDiff]
    var customInstructions: String
    var selectedAreas: Set<PullRequestAIReview.Assessment.Area>
    var model: AIGenerationModel
    var reasoningEffort: AIReviewReasoningEffort
    var service: AIGenerationService
    var repositoryRoot: URL
    var threads: [ReviewThread] = []
    var logContext: AIUsageLog.Context = .init()
}

typealias AIReviewGenerator = @Sendable (AIReviewGenerationRequest) async throws -> PullRequestAIReview
typealias AIReviewUpdateNotifier = @Sendable (URL, PullRequest, String) async -> Void

/// 一次操作失败的记录，用于系统通知和用户主动打开的错误详情。
struct ArvelloFailure: Identifiable, Sendable {
    let id = UUID()
    var title: String
    var context: String? = nil
    var repositoryID: RepoID? = nil
    var detail: String
    /// 面向开发者的原始输出默认收起来，避免一整屏 stderr 冒充用户提示。
    var technicalDetail: String?
    var date: Date

    init(title: String, error: Error) {
        self.title = title
        if let failure = error as? CommandFailure {
            let executable = URL(fileURLWithPath: failure.executable).lastPathComponent
            let reason = Self.commandReason(failure.output)
            self.detail = String(localized: "\(executable) 执行失败（退出码 \(failure.exitCode)）：\(reason)")
            if let guidance = Self.friendlyCommandMessage(failure.output) {
                self.detail += "\n\(guidance)"
            }
            self.technicalDetail = [failure.commandLine, String(localized: "退出码：\(failure.exitCode)"), failure.output]
                .filter { !$0.isEmpty }
                .joined(separator: "\n\n")
        } else if let timeout = error as? CommandTimeout {
            let executable = URL(fileURLWithPath: timeout.executable).lastPathComponent
            self.detail = String(localized: "\(executable) 执行超过 \(Int(timeout.seconds)) 秒，已停止。请检查命令所访问的服务或网络后重试。")
            self.technicalDetail = error.localizedDescription
        } else {
            self.detail = error.localizedDescription
            self.technicalDetail = nil
        }
        self.date = Date()
    }

    init(title: String, detail: String) {
        self.title = title
        self.detail = detail
        self.technicalDetail = nil
        self.date = Date()
    }

    private static func commandReason(_ output: String) -> String {
        let lines = output.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let errors = lines.filter {
            let line = $0.lowercased()
            return line.hasPrefix("fatal:") || line.hasPrefix("error:")
                || line.contains("failed") || line.contains("http ") || line.contains("失败")
        }
        let reason = (errors.isEmpty ? lines : errors).prefix(3)
            .map { $0.replacingOccurrences(of: #"^(fatal|error):\s*"#, with: "", options: .regularExpression) }
            .joined(separator: "\n")
        guard !reason.isEmpty else { return String(localized: "命令没有返回错误说明。") }
        return reason.count > 500 ? String(reason.prefix(500)) + "…" : reason
    }

    private static func friendlyCommandMessage(_ output: String) -> String? {
        let message = output.lowercased()

        if message.contains("unmerged files")
            || message.contains("needs merge")
            || message.contains("resolve your current index first")
            || message.contains("unresolved conflict") {
            return String(localized: "还有文件处于冲突状态。先在「冲突」区把每个文件解决并标记为已解决，再继续。")
        }
        if message.contains("diverging branches") || message.contains("not possible to fast-forward") {
            return String(localized: "本地和远端都有新的提交，无法直接拉取。请先点「变基」，把本地提交接到远端最新提交之后，再重新拉取。")
        }
        if message.contains("stale info") || message.contains("force-with-lease") {
            return String(localized: "远端在你上次同步后又发生了变化，安全强制推送已阻止覆盖。请先抓取远端并检查新增提交，再决定如何处理。")
        }
        if message.contains("non-fast-forward") || message.contains("fetch first") {
            return String(localized: "远端有本地尚未包含的提交，因此拒绝了推送。请先拉取；如果提示分支已分叉，就先完成变基，再重新推送。")
        }
        if message.contains("authentication failed")
            || message.contains("could not read username")
            || message.contains("permission denied (publickey)")
            || message.contains("http basic: access denied")
            || message.contains("not logged into")
            || message.contains("authentication required") {
            return String(localized: "远端身份验证失败。请检查 Git 凭据或 SSH 密钥，确认当前账号有这个仓库的访问权限后重试。")
        }
        if message.contains("index.lock") {
            return String(localized: "可能有其他 Git 进程正在运行，或上次异常退出留下了锁文件。确认没有 Git 进程运行后，可清理 .git/index.lock。")
        }
        if message.contains("already exists") || message.contains("has already been taken") {
            return String(localized: "目标已经存在。请检查同名仓库、分支、标签或目录，换一个名称后重试。")
        }
        if message.contains("http 403") || message.contains("code 403")
            || message.contains("error 403") || message.contains("forbidden") {
            return String(localized: "服务拒绝了当前账号的访问。请检查账号对这个仓库或操作的权限，必要时联系管理员。")
        }
        if message.contains("could not resolve host")
            || message.contains("failed to connect")
            || message.contains("connection timed out")
            || message.contains("unable to access") {
            return String(localized: "无法连接远端仓库。请检查网络、VPN 和远端地址，确认服务可访问后重试。")
        }
        if message.contains("repository not found") {
            return String(localized: "找不到远端仓库，或当前账号没有访问权限。请检查远端地址和账号权限。")
        }
        if message.contains("protected branch")
            || message.contains("pre-receive hook declined") {
            return String(localized: "远端规则拒绝了这次推送。该分支可能受保护，请改用功能分支并提交合并请求。")
        }
        if message.contains("has no upstream branch") {
            return String(localized: "当前分支还没有关联远端分支。请从推送按钮的菜单选择目标远端，首次推送会自动建立关联。")
        }
        if message.contains("could not resolve to a pullrequest") {
            return String(localized: "远端找不到这个评审请求。它可能已经结束、被删除，或者当前仓库与请求不匹配；请刷新后重新选择。")
        }

        if message.contains("please tell me who you are") || message.contains("unable to auto-detect email") {
            return String(localized: "请先用 git config --global user.name 和 git config --global user.email 配置提交者姓名和邮箱。")
        }
        if message.contains("hook failed") || message.contains("pre-commit hook")
            || message.contains("commit-msg hook") || message.contains("husky") {
            return String(localized: "提交被本地 Hook 拦截。请展开技术详情，查看 lint、测试或提交信息规范报错。")
        }
        if message.contains("gpg failed to sign") || message.contains("failed to sign the data")
            || message.contains("no secret key") {
            return String(localized: "GPG/SSH 签名失败。请检查签名密钥与 pinentry/agent 是否可用。")
        }
        if message.contains("git-lfs") || message.contains("smudge filter lfs failed")
            || message.contains("lfs is not installed") {
            return String(localized: "仓库使用 Git LFS。请确认已安装 git-lfs，并依次执行 git lfs install 和 git lfs pull。")
        }
        return nil
    }
}

/// 应用顶层状态：工具链、打开的仓库、当前选中项。
@MainActor
@Observable
final class AppModel {
    let updateChecker = UpdateChecker()
    let reviewQueue = AIReviewQueue()

    private(set) var git: GitClient?
    private(set) var giteaServers = GiteaServers()
    private(set) var github: GitHubClient?
    private(set) var gitlab: GitLabClient?
    /// CLI 装了但没登录。这个区别要告诉用户 —— 一个是去装，一个是去登录。
    private(set) var githubNeedsAuth = false
    private(set) var gitlabNeedsAuth = false
    /// 各 CLI 配置过的主机。用来判断一个远端归哪个托管商管 ——
    /// 包括自建的 GitHub Enterprise 和内网 GitLab，只要用户
    /// `auth login --hostname` 过就认得出来。
    private(set) var githubHosts: Set<String> = []
    private(set) var gitlabHosts: Set<String> = []
    private(set) var toolsReady = false
    private(set) var overviewReady = false

    var repositories: [RepositoryModel] = [] {
        didSet { detachRemoved(oldValue, keeping: repositories) }
    }
    /// 远程服务器上的仓库。跟本机的分开存：持久化键不同（路径 → 服务器+路径），
    /// 侧边栏分组也不同，但选中和详情视图共用同一套 `RepositoryModel`。
    var remoteRepositories: [RepositoryModel] = [] {
        didSet {
            detachRemoved(oldValue, keeping: remoteRepositories)
            updateRemoteRepositoryMonitoring()
        }
    }
    private(set) var remoteServers: [RemoteServer] = []
    let navigation: AppNavigationState
    let daily = DailyViewModel()
    let workspace = WorkspaceAggregationService()
    let gitHistory = GitOperationHistory()
    @ObservationIgnored var pipelineNotifications: [String] = []
    var selection: Selection? {
        didSet {
            navigation.selected(selection) { page in
                guard case let .worktree(id, path) = page else { return false }
                return repository(matching: id)?.worktreeModel(for: path)?.editingChange != nil
            }
            if selection != oldValue, case let .worktree(id, path) = selection {
                lifecycleMetadataStore.recordOpened(path: path, in: id)
            }
        }
    }
    @ObservationIgnored let lifecycleMetadataStore = WorktreeLifecycleMetadataStore()
    private(set) var defaultWorktreeStaleDays: Int
    private(set) var defaultWorktreeAutoPrepare: Bool
    var failures: [ArvelloFailure] = []
    var presentedFailure: ArvelloFailure?
    var notificationFallbackFailure: ArvelloFailure?
    private(set) var isAIGenerationEnabled: Bool
    private(set) var aiProvider: AIGenerationProvider
    private(set) var aiCommitModel: AIGenerationModel
    private(set) var aiReviewModel: AIGenerationModel
    private(set) var aiReviewReasoningEffort: AIReviewReasoningEffort
    private(set) var aiAPIBaseURL: String
    private(set) var aiAPIModel: String
    private(set) var aiAPIThinking: AIAPIThinkingMode
    private(set) var hasAIAPIKey: Bool
    private(set) var codexModels = CodexModelCatalog.defaults
    private(set) var apiModels: [String] = []
    private(set) var isLoadingCodexModels = false
    private(set) var isLoadingAPIModels = false
    private(set) var aiReviewResultsRevision = 0
    func noteAIReviewChange() { aiReviewResultsRevision &+= 1 }
    private(set) var automaticAIReviewSettingsRevision = 0

    /// 侧边栏选中项。仓库和工作树用同一个枚举，`NavigationSplitView` 的选择才好绑。
    /// 仓库用 `RepoID`（位置 + 路径）做键：不同服务器上可以有同形路径。
    enum Selection: Hashable, Sendable {
        case worktree(repository: RepoID, worktree: URL)
        /// 仓库级的项目主页：PR、CI/CD 等仓库级功能都作为主页里的分栏。
        /// 以后再加仓库级能力只加 tab，侧边栏不再长行。
        case repositoryHome(repository: RepoID)
    }

    private let bookmarks = RepositoryBookmarks()
    private let remoteServerStore: RemoteServerStore
    private let remoteProjectStore: RemoteProjectStore
    /// 用户登记的项目独立于当前连接成功的模型，离线不能抹掉登记。
    let connections: RemoteConnections
    var registeredRemoteProjects: [String: [String]]
    /// 定位一次就够；找不到时远程功能整体禁用（系统 ssh 一定在，这只是防御）。
    @ObservationIgnored private var sshExecutable: URL?
    @ObservationIgnored let aiGenerationSettings: AIGenerationSettings
    @ObservationIgnored private let aiReviewCache: AIReviewCache
    @ObservationIgnored let aiReviewGenerator: AIReviewGenerator
    @ObservationIgnored let aiReviewUpdateNotifier: AIReviewUpdateNotifier
    @ObservationIgnored private let failureNotifier: @Sendable (ArvelloFailure) async -> Bool

    let automaticReviewPolling = PollingTask()
    private let remotePolling = PollingTask()

    init(
        github: GitHubClient? = nil,
        gitlab: GitLabClient? = nil,
        aiGenerationSettings: AIGenerationSettings = AIGenerationSettings(),
        navigation: AppNavigationState = AppNavigationState(),
        aiReviewCache: AIReviewCache = AIReviewCache(),
        remoteServerStore: RemoteServerStore = RemoteServerStore(),
        remoteProjectStore: RemoteProjectStore = RemoteProjectStore(),
        sshExecutable: URL? = nil,
        failureNotifier: @escaping @Sendable (ArvelloFailure) async -> Bool = { _ in false },
        aiReviewUpdateNotifier: @escaping AIReviewUpdateNotifier = { root, request, head in
            await AIReviewNotifier.notify(repositoryRoot: root, request: request, head: head)
        },
        aiReviewGenerator: @escaping AIReviewGenerator = { request in
            try await request.generateReview()
        }
    ) {
        self.github = github
        self.gitlab = gitlab
        self.navigation = navigation
        self.aiGenerationSettings = aiGenerationSettings
        self.failureNotifier = failureNotifier
        self.aiReviewUpdateNotifier = aiReviewUpdateNotifier
        self.aiReviewCache = aiReviewCache
        self.remoteServerStore = remoteServerStore
        self.remoteProjectStore = remoteProjectStore
        self.connections = RemoteConnections(defaults: remoteProjectStore.defaults)
        self.sshExecutable = sshExecutable
        self.registeredRemoteProjects = remoteProjectStore.load()
        self.aiReviewGenerator = aiReviewGenerator
        self.isAIGenerationEnabled = aiGenerationSettings.isEnabled
        self.aiProvider = aiGenerationSettings.provider
        self.aiCommitModel = aiGenerationSettings.commitModel
        self.aiReviewModel = aiGenerationSettings.reviewModel
        self.aiReviewReasoningEffort = aiGenerationSettings.reviewReasoningEffort
        self.aiAPIBaseURL = aiGenerationSettings.apiBaseURL
        self.aiAPIModel = aiGenerationSettings.apiModel
        self.aiAPIThinking = aiGenerationSettings.apiThinking
        self.hasAIAPIKey = aiGenerationSettings.hasAPIKey
        self.defaultWorktreeStaleDays = lifecycleMetadataStore.defaultStaleDays
        self.defaultWorktreeAutoPrepare = lifecycleMetadataStore.defaultAutoPrepare
    }

    func setDefaultWorktreeStaleDays(_ days: Int) {
        let clamped = max(1, days)
        lifecycleMetadataStore.defaultStaleDays = clamped
        defaultWorktreeStaleDays = clamped
    }

    func setDefaultWorktreeAutoPrepare(_ enabled: Bool) {
        lifecycleMetadataStore.defaultAutoPrepare = enabled
        defaultWorktreeAutoPrepare = enabled
    }

    func setAIGenerationEnabled(_ enabled: Bool) {
        aiGenerationSettings.setEnabled(enabled)
        isAIGenerationEnabled = enabled
        if !enabled { cancelAutomaticAIReviews() }
    }

    /// 提交信息与 PR 描述沿用提交模型；Codex 的 Review 则必须保留单独的模型和思考深度。
    var aiService: AIGenerationService? { aiGenerationSettings.service }

    var aiReviewService: AIGenerationService? {
        switch aiProvider {
        case .codex:
            return .codex(model: aiReviewModel, reasoningEffort: aiReviewReasoningEffort)
        case .api:
            return aiGenerationSettings.service
        }
    }

    var availableAIReviewReasoningEfforts: [AIReviewReasoningEffort] {
        codexModels.first { $0.model == aiReviewModel }?.reasoningEfforts
            ?? AIReviewReasoningEffort.available(for: aiReviewModel)
    }

    var canUseAIGeneration: Bool {
        isAIGenerationEnabled && aiService != nil && aiReviewService != nil
    }

    var aiGenerationUnavailableMessage: String {
        guard isAIGenerationEnabled else { return String(localized: "AI 生成功能已关闭。") }
        if aiProvider == .api {
            return String(localized: "请在设置中填写 API 地址、模型和密钥。")
        }
        return String(localized: "AI 服务尚未就绪。")
    }

    func setAIProvider(_ provider: AIGenerationProvider) {
        aiGenerationSettings.setProvider(provider)
        aiProvider = provider
    }

    func setAIAPIBaseURL(_ url: String) {
        aiGenerationSettings.setAPIBaseURL(url)
        aiAPIBaseURL = url
    }

    func setAIAPIModel(_ model: String) {
        aiGenerationSettings.setAPIModel(model)
        aiAPIModel = model
    }

    func setAIAPIThinking(_ mode: AIAPIThinkingMode) {
        aiGenerationSettings.setAPIThinking(mode)
        aiAPIThinking = mode
    }

    func fetchCodexModels() async {
        guard !isLoadingCodexModels else { return }
        isLoadingCodexModels = true
        defer { isLoadingCodexModels = false }
        do {
            codexModels = try await CodexModelCatalog.fetch()
            if !availableAIReviewReasoningEfforts.contains(aiReviewReasoningEffort),
               let first = availableAIReviewReasoningEfforts.first {
                setAIReviewReasoningEffort(first)
            }
        } catch is CancellationError {
            // 用户关闭设置时不显示失败提醒。
        } catch {
            report(title: String(localized: "获取 Codex 模型失败"), error: error, context: String(localized: "设置 · AI · Codex 模型列表"))
        }
    }

    @discardableResult
    func fetchAPIModels() async -> Bool {
        guard !isLoadingAPIModels else { return false }
        guard let key = AIAPIKeychain.read() else {
            report(title: String(localized: "获取 API 模型失败"), error: AIAPIError.invalidConfiguration, context: String(localized: "设置 · AI · API 模型列表 · \(aiAPIBaseURL)"))
            return false
        }
        isLoadingAPIModels = true
        defer { isLoadingAPIModels = false }
        do {
            apiModels = try await OpenAICompatibleRunner.listModels(configuration: .init(
                baseURL: aiAPIBaseURL,
                model: aiAPIModel,
                apiKey: key
            ))
            return true
        } catch is CancellationError {
            return false
        } catch {
            report(title: String(localized: "获取 API 模型失败"), error: error, context: String(localized: "设置 · AI · API 模型列表 · \(aiAPIBaseURL)"))
            return false
        }
    }

    func saveAIAPIKey(_ key: String) throws {
        try aiGenerationSettings.saveAPIKey(key)
        hasAIAPIKey = aiGenerationSettings.hasAPIKey
    }

    func removeAIAPIKey() throws {
        try aiGenerationSettings.removeAPIKey()
        hasAIAPIKey = aiGenerationSettings.hasAPIKey
    }

    func setAICommitModel(_ model: AIGenerationModel) {
        aiGenerationSettings.setCommitModel(model)
        aiCommitModel = model
    }

    func setAIReviewModel(_ model: AIGenerationModel) {
        aiGenerationSettings.setReviewModel(model)
        aiReviewModel = model
        if !availableAIReviewReasoningEfforts.contains(aiReviewReasoningEffort),
           let first = availableAIReviewReasoningEfforts.first {
            setAIReviewReasoningEffort(first)
        }
    }

    func setAIReviewReasoningEffort(_ effort: AIReviewReasoningEffort) {
        guard availableAIReviewReasoningEfforts.contains(effort) else { return }
        aiGenerationSettings.setReviewReasoningEffort(effort)
        aiReviewReasoningEffort = effort
    }

    func aiReviewInstructions(for repository: URL) -> String {
        aiGenerationSettings.reviewInstructions(for: repository)
    }

    func setAIReviewInstructions(_ instructions: String, for repository: URL) {
        aiGenerationSettings.setReviewInstructions(instructions, for: repository)
    }

    func resetAIReviewInstructions(for repository: URL) {
        aiGenerationSettings.resetReviewInstructions(for: repository)
    }

    func aiReviewAreas(for repository: URL) -> Set<PullRequestAIReview.Assessment.Area> {
        aiGenerationSettings.reviewAreas(for: repository)
    }

    func setAIReviewAreas(
        _ areas: Set<PullRequestAIReview.Assessment.Area>,
        for repository: URL
    ) {
        aiGenerationSettings.setReviewAreas(areas, for: repository)
    }

    func cachedAIReview(for repository: URL, pullRequestNumber: Int) -> CachedPullRequestAIReview? {
        aiReviewCache.review(for: repository, pullRequestNumber: pullRequestNumber)
    }

    func saveAIReview(
        _ review: PullRequestAIReview,
        diffFingerprint: String,
        for repository: URL,
        pullRequestNumber: Int,
        head: String? = nil,
        requestURL: String? = nil
    ) {
        aiReviewCache.save(
            review,
            diffFingerprint: diffFingerprint,
            for: repository,
            pullRequestNumber: pullRequestNumber,
            head: head,
            requestURL: requestURL
        )
        noteAIReviewChange()
    }

    func removeCachedAIReview(
        for repository: URL,
        pullRequestNumber: Int,
        requestURL: String? = nil
    ) {
        cancelAIReview(for: repository, pullRequestNumber: pullRequestNumber)
        aiReviewCache.remove(for: repository, pullRequestNumber: pullRequestNumber)
        if let requestURL {
            // 请求已合并 / 关闭：顺手清掉它的自动评审 head 状态，
            // 否则三个按 URL 累积的字典会随历史 PR 无限增长。
            aiGenerationSettings.removeAutomaticReviewState(for: requestURL)
        }
        noteAIReviewChange()
    }

    func automaticAIReviewEnabled(for repository: URL) -> Bool {
        _ = automaticAIReviewSettingsRevision
        return aiGenerationSettings.automaticReviewEnabled(for: repository)
    }

    func setAutomaticAIReviewEnabled(_ enabled: Bool, for repository: URL) {
        aiGenerationSettings.setAutomaticReviewEnabled(enabled, for: repository)
        automaticAIReviewSettingsRevision &+= 1
        if !enabled { cancelAutomaticAIReviews(for: repository) }
    }

    /// 自动审查的风险发现是否自动发布到平台讨论区。默认关闭。
    func automaticAIReviewPublishEnabled(for repository: URL) -> Bool {
        _ = automaticAIReviewSettingsRevision
        return aiGenerationSettings.automaticReviewPublishEnabled(for: repository)
    }

    func setAutomaticAIReviewPublishEnabled(_ enabled: Bool, for repository: URL) {
        aiGenerationSettings.setAutomaticReviewPublishEnabled(enabled, for: repository)
        automaticAIReviewSettingsRevision &+= 1
    }

    // MARK: - 启动

    /// bootstrap 只跑一次：多窗口（⌘N）会让第二个 RootView 的 `.task`
    /// 再触发一次，恢复流程重入会把内存里的仓库翻倍。
    @ObservationIgnored private var didBootstrap = false

    func bootstrap() async {
        guard !didBootstrap else { return }
        didBootstrap = true
        Task { await AIUsageLog.shared.startMaintenance() }
        // 评审缓存装载（旧 UserDefaults 存储在此一次性迁移到 Caches 目录）。
        // 装载完成前的读取按未命中处理；完成后 bump 修订计数，
        // 让可能已经渲染过的缓存角标刷新。
        await aiReviewCache.loadIfNeeded()
        noteAIReviewChange()

        do {
            git = try await GitClient.resolve()
        } catch {
            report(title: String(localized: "无法启动"), error: error, context: String(localized: "Arvello · 启动 · 查找 Git 工具"))
            toolsReady = true
            return
        }

        // git 就绪后界面已经能工作，托管商和旧仓库恢复都放到后台并发进行。
        // 一台离线的自建 GitLab 不应该把整个窗口锁在「正在准备」一分钟。
        toolsReady = true

        // ssh 先定位再恢复远程仓库：远程的 GitClient 构造要用它。
        // 定位本身很快（/usr/bin/ssh 在候选目录首位）。
        async let sshLocation: URL? = ToolLocator.shared.locate("ssh")
        async let repositoryRestore: Void = restoreBookmarkedRepositories()
        await detectForges()
        await repositoryRestore
        // 顺手清一次「路径已不在本机且未打开」的仓库的项目级 AI 设置——
        // 提示词/审查范围/自动审查/自动发布四个字典只有这里能收敛。
        aiGenerationSettings.pruneRepositorySettings(keeping: repositories.map(\.root))
        overviewReady = true
        sshExecutable = await sshLocation
        // 本地评审入口不等 SSH 环境恢复，也不等其他项目的网络请求。
        navigation.restore(in: self)
        async let localLoad: Void = refreshPlatformProjects(remote: false)
        connections.observe(self)
        await restoreRemoteRepositories()
        navigation.restore(in: self)
        await refreshPlatformProjects(remote: true)
        await localLoad
        startAutomaticAIReviewMonitoring()
    }

    private func detectForges() async {
        giteaServers = GiteaServers()
        async let resolvedGitHub = GitHubClient.resolve()
        async let resolvedGitLab = GitLabClient.resolve()
        let (github, gitlab) = await (resolvedGitHub, resolvedGitLab)
        self.github = github
        self.gitlab = gitlab

        async let githubProbe = probeGitHub(github)
        async let gitlabProbe = probeGitLab(gitlab)
        let (githubState, gitlabState) = await (githubProbe, gitlabProbe)
        githubNeedsAuth = githubState.needsAuth
        githubHosts = githubState.hosts
        gitlabNeedsAuth = gitlabState.needsAuth
        gitlabHosts = gitlabState.hosts
    }

    private func probeGitHub(_ client: GitHubClient?) async -> (needsAuth: Bool, hosts: Set<String>) {
        guard let client else { return (false, []) }
        async let authenticated = client.isAuthenticated()
        async let hosts = client.configuredHosts()
        return await (!(authenticated), hosts)
    }

    private func probeGitLab(_ client: GitLabClient?) async -> (needsAuth: Bool, hosts: Set<String>) {
        guard let client else { return (false, []) }
        async let authenticated = client.isAuthenticated()
        async let hosts = client.configuredHosts()
        return await (!(authenticated), hosts)
    }

    /// 某个远端该由哪个托管商客户端处理。认不出来返回 nil —— 评审功能就整块关闭，
    /// git 那半边完全不受影响。
    ///
    /// 只看 `origin`（由调用方保证），因为一个仓库完全可能同时挂着内网 GitLab 的
    /// origin 和一个 GitHub 备份 remote。按「随便找一个认识的」来挑，
    /// 会把另一个仓库的 PR 显示到这个仓库上 —— 这个坑真踩过。
    func forge(for remote: GitRemote?) -> (any ProjectScopedForge)? {
        ForgeRegistry(github: github, gitlab: gitlab, githubHosts: githubHosts,
                      gitlabHosts: gitlabHosts, gitea: giteaServers).client(for: remote)
    }

    func forge(of kind: ForgeKind, host: String) -> (any ForgeClient)? {
        switch kind {
        case .github: github
        case .gitlab: gitlab
        case .gitea:
            giteaServers.urls.first { $0.absoluteString == host }.map {
                GiteaClient(config: .init(baseURL: $0, owner: "", repo: ""), useKeychain: true)
            }
        }
    }

    func configuredHosts(for kind: ForgeKind) -> [String] {
        let hosts = switch kind {
        case .github: githubHosts
        case .gitlab: gitlabHosts
        case .gitea: Set(giteaServers.urls.map(\.absoluteString))
        }
        return hosts.sorted()
    }

    /// 认不出托管商时，给一份**能照着做完**的指引。
    ///
    /// 不只是「不支持」四个字：把要装什么、要跑哪条命令、命令里该填什么
    /// 全部拼好。新接一个自建实例时，用户不该还得自己去翻 glab 的文档。
    func forgeSetup(for remote: GitRemote?) -> ForgeSetup? {
        guard let remote else {
            return ForgeSetup(summary: String(localized: "这个仓库没有配置远端。"), steps: [])
        }

        if GiteaHostMatcher.inferLikelyGiteaHost(remote) {
            return ForgeSetup(summary: ForgeKind.gitea.setupHint, steps: [])
        }
        var steps: [ForgeSetup.Step] = []

        if gitlab == nil {
            steps.append(.init(
                text: String(localized: "安装 GitLab CLI（自建 GitLab 用）"),
                command: "brew install glab"
            ))
        }
        if github == nil {
            steps.append(.init(
                text: String(localized: "安装 GitHub CLI（GitHub / GitHub Enterprise 用）"),
                command: "brew install gh"
            ))
        }

        // 自建实例最常见的情况：装了，但没给这台主机登录过。
        // 认证主机要跟 git remote 中的 host:port 完全一致，否则 glab
        // 会把它们当成两台不同的主机，无法从当前仓库解析项目。
        var glabCommand = "glab auth login --hostname \(remote.hostWithPort)"
        // 内网实例大量是明文 http。不带这个参数 glab 会默认 https，
        // 登录会以一个跟协议毫无关系的报错失败 —— 极难自己想到。
        if remote.isInsecureHTTP {
            glabCommand += " --api-protocol http"
        }
        steps.append(.init(text: String(localized: "登录这台 GitLab"), command: glabCommand))
        steps.append(.init(
            text: String(localized: "如果它其实是 GitHub Enterprise，改用这条"),
            command: "gh auth login --hostname \(remote.host)"
        ))

        return ForgeSetup(
            summary: String(localized: "origin 指向 \(remote.hostWithPort)，Arvello 还不知道它属于哪个平台。")
                + String(localized: "按下面任一条登录之后，点「重新检测」即可，不用重启。"),
            steps: steps
        )
    }

    /// 接一个新的自建实例要做的事。
    struct ForgeSetup: Sendable, Equatable {
        var summary: String
        var steps: [Step]

        struct Step: Sendable, Equatable, Identifiable {
            var text: String
            var command: String
            var id: String { command }
        }
    }

    /// 重新探测两个 CLI 的安装和登录状态。
    ///
    /// 主机列表只在启动时读一次，所以用户在终端里 `glab auth login` 之后，
    /// 不刷新的话 Arvello 还认为这台主机不认识 —— 「登录完还得重启 app」
    /// 是个很没道理的要求。负缓存一并清掉：中途新装的 CLI
    /// （brew install gh）不重启也能被发现。
    func redetectForges() async {
        await ToolLocator.shared.forgetMissingTools()
        await detectForges()

        await refreshPlatformProjects()
    }

    /// 一个项目只由一个副本发起启动查询，结果同步给其余副本。
    private func refreshPlatformProjects(remote: Bool? = nil) async {
        for repository in allRepositories { repository.resolveForgeMetadata() }
        let pending = platformProjects.filter {
            $0.forge != nil && $0.slug != nil && (remote == nil || $0.isRemote == remote)
        }
        await RepositoryRefreshScheduler.refreshRepositories(pending) { repository in
            async let pipelines: Void = repository.refreshPipelineStatuses()
            await repository.refreshPullRequests(ifNeeded: true)
            await pipelines
        }
    }

    private func restoreBookmarkedRepositories() async {
        for path in bookmarks.load() {
            let url = URL(fileURLWithPath: path)
            // 上次打开的目录可能已经被删/改名了，静默跳过 —— 启动时弹一串
            // 「找不到仓库」的错误没有任何帮助。
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            if let repository = await openRepository(
                at: url,
                persist: false,
                select: false,
                loadForgeMetadata: false
            ), selection == nil {
                // 不等剩下的仓库全部刷新，第一座仓库可用后立刻进入它。
                selectDefaultWorktree(in: repository, restoring: true)
            }
        }
        bookmarks.save(repositories.map(\.root.path))

        if selection == nil, let first = repositories.first {
            selectDefaultWorktree(in: first, restoring: true)
        }
    }

    // MARK: - 仓库管理

    @discardableResult
    func openRepository(
        at url: URL,
        persist: Bool = true,
        select: Bool = true,
        loadForgeMetadata: Bool = true
    ) async -> RepositoryModel? {
        guard let git else { return nil }

        guard let root = await git.repositoryRoot(for: url) else {
            report(title: String(localized: "打开仓库失败"), error: ArvelloError.notARepository(url), context: String(localized: "本机 · \(url.path)"))
            return nil
        }

        // 已经开着了就直接选中它，不要重复添加。用户很可能是从子目录再拖进来一次。
        if let existing = repositories.first(where: { $0.root == root }) {
            if select { selectDefaultWorktree(in: existing) }
            return existing
        }

        let repository = RepositoryModel(root: root, git: git, app: self)
        repositories.append(repository)
        repositories.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }

        await repository.refresh(loadForgeMetadata: loadForgeMetadata)
        if persist { bookmarks.save(repositories.map(\.root.path)) }
        if select { selectDefaultWorktree(in: repository) }
        return repository
    }

    /// 以实例为准，同一路径重新打开也不能沿用旧任务。
    private func detachRemoved(_ previous: [RepositoryModel], keeping current: [RepositoryModel]) {
        projectGroupCache = nil
        let active = Set(current.map(ObjectIdentifier.init))
        for repository in previous where !active.contains(ObjectIdentifier(repository)) {
            repository.stopBackgroundTasks()
            if !current.contains(where: { $0.id == repository.id }) {
                reconcileNavigation(for: repository.id, livePaths: nil)
            }
            let path = repository.reviewRoot.standardizedFileURL.path
            guard !allRepositories.contains(where: { $0.reviewRoot.standardizedFileURL.path == path }) else { continue }
            for key in reviewQueue.jobs.keys.filter({ $0.repositoryPath == path }) {
                cancelAIReview(for: repository.reviewRoot, pullRequestNumber: key.pullRequestNumber, suppressAutomatic: false)
            }
            reviewQueue.pending = reviewQueue.pending.filter { $0.key.repositoryPath != path }
        }
    }

    func reconcileNavigation(for id: RepoID, livePaths: Set<URL>?) {
        navigation.prune(repository: id, livePaths: livePaths)
        guard let livePaths else {
            clearSelectionIfPointing(at: id)
            return
        }
        if case let .worktree(repo, path) = selection, repo == id, !livePaths.contains(path) {
            navigation.withRestoration { selection = .repositoryHome(repository: id) }
        }
    }

    func closeRepository(_ repository: RepositoryModel) {
        repositories.removeAll { $0.root == repository.root }
        bookmarks.save(repositories.map(\.root.path))
        clearSelectionIfPointing(at: repository.id)
    }

    /// 选中项如果正指着这个仓库（主页或它的某个工作树），清掉。
    private func clearSelectionIfPointing(at id: RepoID) {
        switch selection {
        case .worktree(let repository, _), .repositoryHome(let repository):
            if repository == id { selection = nil }
        case nil:
            break
        }
    }

    func selectDefaultWorktree(in repository: RepositoryModel, restoring: Bool = false) {
        guard !restoring || !navigation.hasUserNavigated else { return }
        guard let worktree = repository.worktrees.first else { return }
        if restoring {
            navigation.withRestoration { selection = .worktree(repository: repository.id, worktree: worktree.path) }
        } else {
            selection = .worktree(repository: repository.id, worktree: worktree.path)
        }
    }

    // MARK: - 远程服务器

    /// 远程仓库的 git 客户端。ssh 还没定位好（理论上不会）返回 nil。
    /// 构造时以 `root` 为探查目录，把远端缺失的 user.name/user.email 用本机的
    /// 补上 —— 服务器常常没配身份，直接提交会报 "Committer identity unknown"。
    func remoteGitClient(for server: RemoteServer, probingRepoAt root: URL) async -> GitClient? {
        guard let sshExecutable else { return nil }
        return await GitClient.remote(
            server, sshExecutable: sshExecutable, identityFallbackFrom: git, probingRepoAt: root
        )
    }

    /// 侧边栏「测试连接」用：不经过 AppModel 状态，直接起一个通道探测。
    func remoteTransport(for server: RemoteServer) -> SSHTransport? {
        guard let sshExecutable else { return nil }
        return SSHTransport(sshExecutable: sshExecutable, server: server)
    }

    func addRemoteServer(_ server: RemoteServer) {
        remoteServers.append(server)
        remoteServers.sort { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
        remoteServerStore.save(remoteServers)
        updateRemoteRepositoryMonitoring()
    }

    /// 编辑服务器后同步：持久化、按新配置重建它的仓库模型
    /// （主机 / 端口 / 用户变了，绑定的 GitClient 全部作废）。
    func updateRemoteServer(_ server: RemoteServer) async {
        guard let index = remoteServers.firstIndex(where: { $0.id == server.id }) else { return }
        connections.forget(server)
        remoteServers[index] = server
        remoteServerStore.save(remoteServers)

        for repository in remoteRepositories where repository.server?.id == server.id {
            clearSelectionIfPointing(at: repository.id)
        }
        remoteRepositories.removeAll { $0.server?.id == server.id }
        await reconnect(server)
        if case .failed(let reason) = connections.health[server.id]?.probe {
            report(title: String(localized: "连接 \(server.displayName) 失败"), detail: reason, context: server.destination)
        }
    }

    func removeRemoteServer(_ server: RemoteServer) {
        connections.forget(server)
        if navigation.page == .server && navigation.serverID == server.id { navigation.show(.repositories) }
        remoteServers.removeAll { $0.id == server.id }
        remoteServerStore.save(remoteServers)
        for repository in remoteRepositories where repository.server?.id == server.id {
            clearSelectionIfPointing(at: repository.id)
        }
        remoteRepositories.removeAll { $0.server?.id == server.id }
        registeredRemoteProjects.removeValue(forKey: server.id.uuidString)
        persistRemoteProjects()
    }

    /// 某台服务器下的仓库，按名字排序（侧边栏分组用）。
    func remoteRepositories(for server: RemoteServer) -> [RepositoryModel] {
        remoteRepositories.filter { $0.server?.id == server.id }
    }

    /// 远程路径无法使用本机文件监听，定期同步终端里的工作树增删和分支变化。
    private func updateRemoteRepositoryMonitoring() {
        guard !remoteServers.isEmpty || !remoteRepositories.isEmpty else {
            remotePolling.stop()
            return
        }
        remotePolling.start(interval: .seconds(10)) { [weak self] in
            await self?.pollRemoteRepositories()
        }
    }

    func pollRemoteRepositories() async {
        await remotePolling.runIfIdle { await refreshRemoteRepositories() }
    }

    private func refreshRemoteRepositories() async {
        let selected = selectedRepository
        await reconnectServers(force: false)
        let pending = remoteRepositories.filter { $0.server.map(remoteServers.contains) != true }.sorted { $0 === selected && $1 !== selected }
        await RepositoryRefreshScheduler.refreshRepositories(pending) { [weak self] repository in
            guard let self, !repository.isRefreshing, repository.activity == nil,
                  self.remoteRepositories.contains(where: { $0 === repository }) else { return }
            await repository.refresh(loadForgeMetadata: false)
        }
    }

    /// 添加远程项目。路径先用远端 git 归一化成仓库根目录，失败返回 nil 并报错。
    @discardableResult
    func addRemoteProject(_ path: String, on server: RemoteServer) async -> RepositoryModel? {
        guard remoteServers.contains(server), !Task.isCancelled else { return nil }
        guard let transport = remoteTransport(for: server) else {
            report(title: String(localized: "连接 \(server.displayName) 失败"), error: ArvelloError.sshNotFound,
                   context: "\(server.displayName) · \(server.destination) · \(path)")
            return nil
        }

        let entered = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let root = await transport.repositoryRoot(forPath: entered) else {
            report(title: String(localized: "添加远程仓库失败"),
                   detail: String(localized: "「\(entered)」在 \(server.destination) 上不是一个 git 仓库（或目录不存在）。"),
                   context: "\(server.displayName) · \(server.destination) · \(entered)")
            return nil
        }
        // 连接确认可用之后再补身份 —— 那本身是一次 SSH 往返，不该让连不上的
        // 服务器先多等一轮超时。
        guard let git = await remoteGitClient(for: server, probingRepoAt: root) else { return nil }
        guard remoteServers.contains(server), !Task.isCancelled else { return nil }

        register(entered, as: root.path, on: server)

        if let existing = remoteRepositories.first(where: { $0.root.path == root.path && $0.server?.id == server.id }) {
            if existing.didReportReadFailure { await existing.refresh(loadForgeMetadata: false) }
            guard !existing.didReportReadFailure, !Task.isCancelled else { return nil }
            selectDefaultWorktree(in: existing)
            return existing
        }

        let repository = RepositoryModel(root: root, git: git, app: self, server: server)
        remoteRepositories.append(repository)

        await repository.refresh(loadForgeMetadata: false)
        guard !Task.isCancelled, !repository.didReportReadFailure,
              remoteRepositories.contains(where: { $0 === repository }) else { return nil }
        selectDefaultWorktree(in: repository)
        await repository.refreshPullRequests(ifNeeded: true)
        await repository.refreshPipelineStatuses()
        return repository
    }

    func unregister(_ path: String, on server: RemoteServer) {
        if let repo = remoteRepositories(for: server).first(where: { $0.root.path == path }) {
            closeRemoteProject(repo)
        } else {
            registeredRemoteProjects[server.id.uuidString]?.removeAll { $0 == path }
            connections.snapshots[server.id.uuidString + ":" + path] = nil
            connections.save()
            persistRemoteProjects()
        }
    }

    func closeRemoteProject(_ repository: RepositoryModel) {
        connections.snapshots[repository.id.identityKey] = nil
        connections.save()
        remoteRepositories.removeAll { $0.id == repository.id }
        clearSelectionIfPointing(at: repository.id)
        if let serverID = repository.server?.id.uuidString {
            registeredRemoteProjects[serverID]?.removeAll { $0 == repository.root.path }
        }
        persistRemoteProjects()
    }

    /// 只写用户登记；连接成功与否不影响持久化记录。
    private func persistRemoteProjects() {
        registeredRemoteProjects = registeredRemoteProjects.mapValues { paths in
            var seen = Set<String>()
            return paths.filter { seen.insert($0).inserted }
        }
        remoteProjectStore.save(registeredRemoteProjects)
    }

    func register(_ entered: String, as root: String, on server: RemoteServer) {
        var paths = registeredPaths(on: server)
        paths.removeAll { $0 == entered && $0 != root }
        if !paths.contains(root) { paths.append(root) }
        registeredRemoteProjects[server.id.uuidString] = paths
        persistRemoteProjects()
    }

    func restoreRemoteRepositories() async {
        remoteServers = remoteServerStore.load()
        if navigation.page == .server && !remoteServers.contains(where: { $0.id == navigation.serverID }) {
            navigation.show(.repositories)
        }
        updateRemoteRepositoryMonitoring()
        await reconnectServers(startup: true)
        remoteRepositories.sort {
            let serverOrder = ($0.server?.displayName ?? "").localizedStandardCompare($1.server?.displayName ?? "")
            return serverOrder == .orderedSame
                ? $0.name.localizedStandardCompare($1.name) == .orderedAscending
                : serverOrder == .orderedAscending
        }
        persistRemoteProjects()

        // 本机和远程都有仓库时，默认进本机的第一个 —— 那是响应最快的一个。
        if selection == nil, repositories.isEmpty, let first = remoteRepositories.first {
            selectDefaultWorktree(in: first, restoring: true)
        }
    }

    // MARK: - 查找

    var allRepositories: [RepositoryModel] {
        repositories + remoteRepositories
    }

    // MARK: - 项目分组（侧边栏）

    /// 侧边栏以**项目**为单位：同一项目的本地副本和远程副本按归一化后的
    /// origin 合并成一组，工作树行上再用位置标记（本机 / 服务器名）区分。
    /// 认不出 origin 的仓库（没配远端）各自成组，永不合并。
    struct ProjectGroup: Identifiable {
        var key: String
        var name: String
        var locals: [RepositoryModel]
        /// 各台服务器上的副本，按服务器排序。
        var remotes: [RepositoryModel]

        var id: String { key }
        var local: RepositoryModel? { locals.first }
        var repositories: [RepositoryModel] { locals + remotes }
        /// 主页默认打开本地副本，纯远程项目打开首个服务器副本。
        var homeRepository: RepositoryModel? { local ?? remotes.first }
        /// 本地和远程副本同时存在 —— 工作树行需要位置标记来区分。
        var isMixed: Bool { local != nil && !remotes.isEmpty }

        /// 组内全部工作树，按服务器身份与路径去重。同一个仓库可能被打开成多个条目
        /// （比如把各个工作树目录分别拖进 Arvello），每个条目都会列出全部
        /// 工作树 —— 不去重的话每行要出现 N 遍。远端路径不经过本机符号链接解析。
        /// 构建分组时一并算好（侧边栏每次 body 求值都要读）。
        var mergedWorktrees: [(id: RepoID, worktree: Worktree, repository: RepositoryModel)] = []
    }

    /// 分组的指纹缓存。分组只随「仓库列表 / origin / 工作树清单」变化，
    /// 指纹没变时直接回缓存 —— 侧边栏每次 body 求值都会读 `projects`，
    /// 不缓存的话每次都要全量分组 + 排序 + 工作树去重合并。
    private struct ProjectGroupSignature: Equatable {
        var model: ObjectIdentifier
        var repository: RepoID
        var origin: GitRemote?
        var worktrees: [Worktree]
    }

    @ObservationIgnored private var projectGroupCache: (signature: [ProjectGroupSignature], groups: [ProjectGroup])?

    var projects: [ProjectGroup] {
        let signature = allRepositories.map { repository in
            ProjectGroupSignature(model: ObjectIdentifier(repository), repository: repository.id,
                                  origin: repository.origin, worktrees: repository.worktrees)
        }
        if let cache = projectGroupCache, cache.signature == signature {
            return cache.groups
        }
        let groups = buildProjectGroups()
        projectGroupCache = (signature, groups)
        return groups
    }

    private func buildProjectGroups() -> [ProjectGroup] {
        var groups: [String: ProjectGroup] = [:]
        var order: [String] = []

        for repository in allRepositories {
            let key: String
            if let origin = repository.origin {
                key = "origin:\(origin.platformHost.lowercased()):\(origin.path)"
            } else {
                key = "solo:\(repository.id.identityKey)"
            }

            if groups[key] == nil {
                order.append(key)
                groups[key] = ProjectGroup(key: key, name: repository.name, locals: [], remotes: [])
            }
            if repository.isRemote {
                groups[key]?.remotes.append(repository)
            } else {
                if groups[key]?.locals.contains(where: { $0.id == repository.id }) == false {
                    groups[key]?.locals.append(repository)
                }
            }
        }

        // 名字以本地副本为准（服务器上的目录名可能不同）。
        var result = order.map { groups[$0]! }
        for index in result.indices {
            if let local = result[index].local {
                result[index].name = local.name
            }
            var seen = Set<RepoID>()
            var merged: [(RepoID, Worktree, RepositoryModel)] = []
            for repository in result[index].repositories {
                for worktree in repository.worktrees {
                    let id = RepoID(location: repository.location, root: worktree.path)
                    guard seen.insert(id).inserted else { continue }
                    merged.append((id, worktree, repository))
                }
            }
            result[index].mergedWorktrees = merged
        }
        return result.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func repository(matching id: RepoID) -> RepositoryModel? {
        allRepositories.first { $0.id == id }
    }

    var selectedRepository: RepositoryModel? {
        guard navigation.page == .repositories else { return nil }
        return switch selection {
        case .worktree(let repositoryID, _): repository(matching: repositoryID)
        case .repositoryHome(let repositoryID): repository(matching: repositoryID)
        case nil: nil
        }
    }

    var selectedWorktreeModel: WorktreeModel? {
        guard case .worktree(let repositoryID, let path) = selection,
              let model = repository(matching: repositoryID) else { return nil }
        return model.worktreeModel(for: path)
    }

    // MARK: - 错误

    func report(_ failure: ArvelloFailure, repository: RepositoryModel? = nil, context: String? = nil) {
        var failure = failure
        if let repository {
            failure.repositoryID = repository.id
            let server = repository.server.map { String(localized: "\($0.displayName)（\($0.destination)）") } ?? String(localized: "本机")
            failure.context = "\(repository.name) · \(server) · \(repository.root.path)"
        }
        failure.context = [failure.context, context].compactMap { $0 }.joined(separator: "\n")
        if failure.context?.isEmpty != false { failure.context = String(localized: "Arvello · 应用") }
        guard !failures.contains(where: {
            $0.title == failure.title && $0.repositoryID == failure.repositoryID && $0.context == failure.context
                && $0.detail == failure.detail && $0.technicalDetail == failure.technicalDetail
                && failure.date.timeIntervalSince($0.date) < 60
        }) else { return }
        failures.append(failure)
        // 最近记录只用于短时间去重；详情随通知保存，不依赖这份缓存。
        if failures.count > 4 { failures.removeFirst(failures.count - 4) }
        Task { [weak self, failureNotifier, failure] in
            guard !(await failureNotifier(failure)), let self else { return }
            // 授权等待可能让旧请求晚于新请求返回，不能把最新的兜底错误覆盖掉。
            guard (notificationFallbackFailure?.date ?? .distantPast) <= failure.date else { return }
            notificationFallbackFailure = failure
        }
    }

    func report(title: String, error: Error, repository: RepositoryModel? = nil, context: String? = nil) {
        // 取消不是失败：SwiftUI 的 .task 在视图切走 / 选中项变化时会取消
        // 进行中的请求，ProcessRunner 忠实地抛 CancellationError。把它当失败
        // 发通知，用户看到的就是那句莫名其妙的「未能完成操作」。
        guard !(error is CancellationError) else { return }
        report(ArvelloFailure(title: title, error: error), repository: repository, context: context)
    }

    func report(title: String, detail: String, repository: RepositoryModel? = nil, context: String? = nil) {
        report(ArvelloFailure(title: title, detail: detail), repository: repository, context: context)
    }

    func dismiss(_ failure: ArvelloFailure) {
        failures.removeAll { $0.id == failure.id }
    }

    /// 某个托管商的 CLI 是否可用，以及不可用的原因。
    func availability(of kind: ForgeKind) -> ForgeAvailability {
        switch kind {
        case .gitea:
            return giteaServers.urls.isEmpty ? .notAuthenticated(kind) : .ready
        case .github:
            if github == nil { return .notInstalled(kind) }
            return githubNeedsAuth ? .notAuthenticated(kind) : .ready
        case .gitlab:
            if gitlab == nil { return .notInstalled(kind) }
            return gitlabNeedsAuth ? .notAuthenticated(kind) : .ready
        }
    }

    enum ForgeAvailability: Sendable, Equatable {
        case ready
        case notInstalled(ForgeKind)
        case notAuthenticated(ForgeKind)

        var isReady: Bool { self == .ready }

        var message: String? {
            switch self {
            case .ready:
                nil
            case .notInstalled(let kind):
                String(localized: "\(kind.termLong)功能需要命令行工具。在终端里运行 \(kind.setupHint)，完成后点击「重新检测」即可生效。")
            case .notAuthenticated(.gitea):
                ForgeKind.gitea.setupHint
            case .notAuthenticated(let kind):
                String(localized: "\(kind.displayName) CLI 还没登录。运行 \(kind.setupHint)，完成后点击「重新检测」即可生效。")
            }
        }
    }
}

/// 打开过的仓库路径，存在 UserDefaults 里。
///
/// 这里存的是裸路径而不是 security-scoped bookmark，因为 Arvello 没开沙盒 ——
/// 一个要调用系统 git、要读任意目录的开发者工具，开沙盒只会处处受限。
/// 不开沙盒就不需要 bookmark，路径本身就够了。
struct RepositoryBookmarks {
    private let key = "arvello.repositories"
    private let defaults = UserDefaults.standard

    func load() -> [String] {
        defaults.stringArray(forKey: key) ?? []
    }

    func save(_ paths: [String]) {
        defaults.set(paths, forKey: key)
    }
}
