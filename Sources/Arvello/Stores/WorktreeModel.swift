import Foundation
import Observation

/// 一个工作树的详细状态：变更、历史、diff，以及关联的 PR。
@MainActor
@Observable
final class WorktreeModel: Identifiable {
    /// 工作树的路径。`worktree` 本身是可变的（刷新时会替换），所以身份标识
    /// 另存一份不可变的 —— `Identifiable` 的 `id` 要能从非隔离上下文读，
    /// 而且一个模型对象的身份本来就不该在生命周期内变化。
    nonisolated let identity: URL
    nonisolated let location: RepoLocation
    var worktree: Worktree {
        didSet {
            if oldValue.branch != worktree.branch || oldValue.isDetached != worktree.isDetached {
                invalidateReviewContext()
                cancelBackgroundReads()
                hasValidStatus = false
            }
            bindContext()
        }
    }
    private(set) weak var repository: RepositoryModel?
    let git: GitClient
    private(set) weak var app: AppModel?

    /// 快照和读取结果分开，失败时保留上一次内容供查阅。
    private(set) var statusReadError: String?
    private(set) var hasValidStatus = false
    var status = WorktreeStatus.empty {
        didSet {
            if oldValue.operation != status.operation || oldValue.branch != status.branch {
                conflictContext = nil
            }
            statusReadError = nil
            hasValidStatus = true
        }
    }
    var commits: [CommitSummary] = []
    /// 历史筛选条件。改动后由视图调 `reloadHistory()`。
    enum Tab: String, CaseIterable, Identifiable, Codable {
        case changes, history
        var id: String { rawValue }
    }

    @ObservationIgnored var context: LocalContext<WorktreeContext>?
    @ObservationIgnored private var restoringContext = false
    private(set) var pendingDraft: String?
    @ObservationIgnored private var draftHead: String?
    var tab: Tab = .changes { didSet { saveContext() } }
    var selectedChanges: Set<ChangeRowRef> = []
    var editingChange: FileChange?
    var logQuery = LogQuery() { didSet { saveContext() } }
    /// 提交图的布局。跟 `commits` 一起算好，视图直接取用。
    private(set) var graph = CommitGraphLayout.Graph.empty

    /// 图的选中路径和右侧 diff 选中提交相互独立，清除聚焦不会关闭正在看的 diff。
    var graphFocus: String?
    /// 记住单分支选择，关闭「所有分支」后恢复。
    var historyBranch: String? { didSet { saveContext() } }
    private var historyRevision: String? { logQuery.allBranches ? nil : historyBranch }
    var displayGraph: CommitGraphLayout.Graph {
        graph.projected(maxDynamicLanes: 4, focusOID: graphFocus)
    }
    var historyBranches: [Branch] { repository?.branches ?? [] }
    var historyRemoteBranches: [RemoteBranch] { repository?.remoteBranches ?? [] }
    var historyBranchLabel: String {
        if logQuery.allBranches { return String(localized: "所有分支") }
        return historyBranch ?? worktree.branch ?? String(localized: "当前工作树")
    }
    /// 这个工作树在不在远程服务器上。文件读写要走 git 的传输通道而不是磁盘。
    var isRemote: Bool { repository?.isRemote == true }
    /// 这个仓库出现过的提交身份，填筛选下拉框用。
    var knownAuthors: [CommitAuthor] = []
    var isLoadingHistory = false
    private(set) var historyError: String?
    @ObservationIgnored private var historyRequestID = UUID()
    @ObservationIgnored private var statusRequestID = UUID()
    @ObservationIgnored private var changesRequestID = UUID()
    @ObservationIgnored private var linkedRequestID = UUID()
    @ObservationIgnored private var authorsRequestID = UUID()
    var linkedPullRequest: PullRequest?
    struct ReviewSource {
        var branch: String
        var origin: GitRemote
        var issue: String?
    }
    var reviewSource: ReviewSource?
    @ObservationIgnored var reviewSourceRequestID = UUID()

    var isLoading = false
    var activity: String?

    /// 拉取 / 推送按钮自己的短暂反馈。`activity` 只表示「还在执行」，操作结束后
    /// 立刻消失，用户无法区分成功和卡住；这里把结果再保留一小会儿给按钮展示。
    struct SyncFeedback: Equatable {
        enum Action: Equatable { case pull, push }
        enum Phase: Equatable { case running, succeeded, failed }

        var action: Action
        var phase: Phase
    }

    private(set) var syncFeedback: SyncFeedback?
    @ObservationIgnored private var syncFeedbackResetTask: Task<Void, Never>?

    struct SafeForcePushProposal {
        var remote: NamedRemote?
        var branch: String?
        var destinationBranch: String?
    }

    private(set) var safeForcePushProposal: SafeForcePushProposal?

    /// 当前选中的文件。切换时会去取它的 diff。
    var selectedPath: String? {
        didSet {
            guard selectedPath != oldValue else { return }
            saveContext()
            // 行 id 是解析顺序号，换文件后旧的选中集合指向的就是别的行了。
            selectedLines.removeAll()
            selectionAnchorLineID = nil
            diff = nil
            diffTask?.cancel()
            diffTask = Task { await loadDiff() }
        }
    }

    /// 看的是工作区改动还是暂存区改动。同一个文件两侧是两个不同的版本，
    /// 切侧 = 换内容，行选择同样作废。
    var diffSide: DiffSide = .worktree {
        didSet {
            guard diffSide != oldValue else { return }
            saveContext()
            selectedLines.removeAll()
            selectionAnchorLineID = nil
            diffTask?.cancel()
            diffTask = Task { await loadDiff() }
        }
    }

    enum DiffSide: String, CaseIterable, Identifiable, Sendable, Codable {
        case worktree, staged

        var id: String { rawValue }
        var label: String {
            switch self {
            case .worktree: String(localized: "工作区")
            case .staged: String(localized: "暂存区")
            }
        }
    }

    private(set) var diff: [FileDiff]?
    private var diffTask: Task<Void, Never>?

    /// 用户在 diff 里勾中的行（按 `DiffLine.id`）。用于「只提交其中一行」。
    ///
    /// 行 id 是每次解析 diff 时重新编号的，所以 diff 一重载就必须清空 ——
    /// 留着旧 id 会让勾选落到完全不相干的行上，那是会丢代码的。
    var selectedLines: Set<Int> = []
    /// Shift 范围选择的锚点：最近一次单独点击的行 id。
    var selectionAnchorLineID: Int?

    /// 提交信息输入框的内容。存在模型里而不是视图里，这样切走再切回来草稿不丢 ——
    /// 写了半屏的提交信息因为点了下别的工作树就没了，是最让人火大的那种 bug。
    @ObservationIgnored private var draftRevision = 0
    var commitMessage = "" {
        didSet {
            if commitMessage != oldValue {
                draftRevision &+= 1
                if !restoringContext {
                    pendingDraft = nil
                    draftHead = commitMessage.isEmpty ? nil : worktree.head
                    saveContext()
                }
            }
        }
    }
    @ObservationIgnored private var amendMessageTask: Task<Void, Never>?
    var amendLastCommit = false {
        didSet {
            guard oldValue != amendLastCommit else { return }
            amendMessageTask?.cancel()
            guard amendLastCommit, hasEmptyDraft else { return }
            // 在任务排队前固定草稿版本，用户输入后再清空也算编辑过。
            amendMessageTask = Task { [draftRevision, path] in
                guard !Task.isCancelled, self.draftRevision == draftRevision, self.path == path else { return }
                await populateAmendMessageIfNeeded()
            }
        }
    }

    private var hasEmptyDraft: Bool {
        commitMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func populateAmendMessageIfNeeded() async {
        guard amendLastCommit, hasEmptyDraft else { return }
        let revision = draftRevision
        let capturedPath = path
        guard var message = try? await git.run(["log", "-1", "--format=%B", "HEAD"], in: capturedPath),
              !Task.isCancelled, amendLastCommit, draftRevision == revision,
              hasEmptyDraft, path == capturedPath else { return }
        while message.last?.isNewline == true { message.removeLast() }
        commitMessage = message
    }

    private(set) var isGeneratingCommitMessage = false
    private(set) var hasGeneratedCommitMessage = false
    /// AI 生成时的凭据脱敏与 diff 预算取舍说明。
    private(set) var generatedDiffNotice: String?
    private(set) var canRetryCommitMessageGeneration = false
    @ObservationIgnored private var commitMessageTask: Task<Void, Never>?

    /// 选中的提交（历史 tab 里点开看 diff 用）。
    var selectedCommit: String? {
        didSet {
            guard selectedCommit != oldValue else { return }
            commitDiffTask?.cancel()
            commitDiff = nil
            guard let selectedCommit else { return }
            commitDiffTask = Task { await loadCommitDiff(selectedCommit) }
        }
    }
    private(set) var commitDiff: [FileDiff]?
    @ObservationIgnored private var commitDiffTask: Task<Void, Never>?

    // MARK: 冲突状态

    /// 选中的冲突文件在工作区里是什么样。
    enum ConflictContent {
        /// 文本文件，标记已解析出来，可以逐块选。
        case editor(ConflictEditor)
        /// 二进制，没有「块」可言，只能整个文件选一边。
        case binary
        /// 不是合法 UTF-8。改写会把内容写坏，所以只允许整文件选边或去外部编辑器。
        case undecodable
        /// 工作区里没有这个文件（一侧删除的形态）。
        case missing
    }

    /// 一个冲突文件的逐块解决进度。
    struct ConflictEditor {
        var change: FileChange
        var document: ConflictDocument
        var resolutions: [Int: ConflictResolution] = [:]
        /// 上次读盘或写盘时的全文。写盘前先跟磁盘比对：不一样说明用户在外部编辑器里
        /// 改过，这时候按我们手里的版本覆盖回去会把那些改动吃掉。
        var lastKnownText: String

        var unresolvedBlocks: [ConflictBlock] {
            document.blocks.filter { resolutions[$0.id] == nil }
        }
        var remainingCount: Int { unresolvedBlocks.count }
        var isFullyResolved: Bool { remainingCount == 0 }
    }

    private(set) var conflictContent: ConflictContent?
    /// 冲突两侧各是谁。有冲突或有进行中的操作时才去查。
    private(set) var conflictContext: ConflictContext?
    var effectiveConflictContext: ConflictContext {
        conflictContext ?? .fallback(for: status.operation)
    }

    enum ConflictViewMode: String, CaseIterable, Identifiable {
        case resolve = "解决冲突"
        case diff = "合并 diff"

        var label: String {
            switch self {
            case .resolve: String(localized: "解决冲突")
            case .diff: String(localized: "合并 diff")
            }
        }
        var id: String { rawValue }
    }

    /// 冲突文件的右侧面板看哪个：逐块解决，还是 git 的 combined diff。
    var conflictViewMode: ConflictViewMode = .resolve

    nonisolated var id: URL { identity }
    nonisolated var identityKey: String { RepoID(location: location, root: identity).identityKey }
    var path: URL { worktree.path }
    var failureContext: String { String(localized: "工作树 · \(worktree.checkoutLabel) · \(path.path)") }
    var isAICommitEnabled: Bool { app?.canUseAIGeneration == true }

    init(worktree: Worktree, repository: RepositoryModel?, git: GitClient, app: AppModel?) {
        self.identity = worktree.path
        self.location = repository?.location ?? .local
        self.worktree = worktree
        self.repository = repository
        self.git = git
        self.app = app
        bindContext()
    }

    private func bindContext() {
        guard let repository, let app else { return }
        let next = app.navigation.worktreeContext(worktree, in: repository)
        guard !next.matches(context) else { return }
        restoringContext = true
        defer { restoringContext = false }
        context = next
        let saved = next.read() ?? WorktreeContext()
        tab = saved.tab
        logQuery = saved.query
        // 恢复时只允许当前引用列表中的分支，临时跳转的提交不充当分支。
        historyBranch = saved.historyBranch.flatMap { name in
            repository.branches.contains { $0.name == name } || repository.remoteBranches.contains { $0.name == name } ? name : nil
        }
        selectedChanges = []
        selectedPath = saved.path
        diffSide = saved.side
        amendLastCommit = false
        draftHead = saved.draftHead
        pendingDraft = !saved.message.isEmpty && saved.draftHead != worktree.head ? saved.message : nil
        commitMessage = pendingDraft == nil ? saved.message : ""
    }

    private func saveContext() {
        guard !restoringContext, let context else { return }
        let snapshot = WorktreeContext(tab: tab, query: logQuery, historyBranch: historyBranch,
                                       path: selectedPath, side: diffSide, message: pendingDraft ?? commitMessage,
                                       draftHead: draftHead)
        context.save(snapshot == WorktreeContext() ? nil : snapshot)
    }

    func resolvePendingDraft(restore: Bool) {
        guard let draft = pendingDraft else { return }
        pendingDraft = nil
        if restore { commitMessage = draft }
        else { draftHead = nil; saveContext() }
    }

    func invalidateReviewContext() {
        linkedRequestID = UUID()
        reviewSourceRequestID = UUID()
        linkedPullRequest = nil
        reviewSource = nil
        safeForcePushProposal = nil
    }

    /// 仓库关闭、工作树移除或切换分支时，过期结果不能再写回当前页面。
    func cancelBackgroundReads() {
        historyRequestID = UUID()
        authorsRequestID = UUID()
        statusRequestID = UUID()
        changesRequestID = UUID()
        isLoading = false
        isLoadingHistory = false
        diffTask?.cancel()
        commitDiffTask?.cancel()
        commitMessageTask?.cancel()
        amendMessageTask?.cancel()
        syncFeedbackResetTask?.cancel()
        syncFeedback = nil
    }

    // MARK: - 刷新

    /// 只刷状态。侧边栏要给**每个**工作树显示改动数和领先/落后角标，
    /// 而完整的 `refresh()` 还要拉历史、查 PR —— 一个仓库挂十几个工作树的话
    /// 那就是几十次 git 调用外加十几次网络请求。
    @discardableResult
    func refreshStatus() async -> Bool {
        guard !Task.isCancelled else { return false }
        let requestID = UUID()
        statusRequestID = requestID
        do {
            let loaded = try await git.status(in: path)
            guard !Task.isCancelled, statusRequestID == requestID else { return false }
            status = loaded
            return true
        } catch is CancellationError {
            return false
        } catch {
            guard !Task.isCancelled, statusRequestID == requestID else { return false }
            hasValidStatus = false
            statusReadError = error.localizedDescription
            return false
        }
    }

    func refresh(loadForgeMetadata: Bool = true) async {
        guard !Task.isCancelled else { return }
        let requestID = UUID()
        authorsRequestID = requestID
        // 本地变更、历史和远端关联互不依赖，分别完成后立即发布。
        async let history: Void = reloadHistory()
        async let linked: Void = loadForgeMetadata ? refreshLinkedPullRequest() : ()
        async let review: Void = loadForgeMetadata ? refreshReviewSource() : ()
        async let authors = git.authors(in: path)
        await refreshChanges()
        let loadedAuthors = await authors
        if !Task.isCancelled, authorsRequestID == requestID { knownAuthors = loadedAuthors }
        _ = await (history, linked, review)
    }

    /// 暂存、丢弃和解决冲突只改变工作区与索引，不需要重新拉取历史或 PR。
    func refreshChanges() async {
        guard !Task.isCancelled else { return }
        let requestID = UUID()
        changesRequestID = requestID
        isLoading = true
        defer { if changesRequestID == requestID { isLoading = false } }

        guard await refreshStatus(), !Task.isCancelled, changesRequestID == requestID else { return }
        await refreshConflictContext()
        guard !Task.isCancelled, changesRequestID == requestID else { return }

        // 选中的文件可能已经不在变更列表里了（被暂存/丢弃/提交掉）。
        // 不清掉的话 diff 面板会一直显示一份过时内容。
        if let selectedPath,
           let change = status.changes.first(where: { $0.path == selectedPath }) {
            let validSide = Self.validDiffSide(for: change, preferred: diffSide)
            if validSide != diffSide {
                // 暂存/取消暂存后，当前文件可能从一侧完整移动到另一侧。
                // 自动跟过去，不能把用户留在已经没有内容的空面板。
                diffSide = validSide
            } else {
                // 文件还在，但内容可能变了，重新取一次 diff。
                diffTask?.cancel()
                diffTask = Task { await loadDiff() }
            }
        } else if let first = status.conflictedChanges.first ?? status.changes.first {
            // 有冲突时先落到第一个冲突文件上：它是此刻唯一要处理的东西。
            diffSide = Self.validDiffSide(for: first, preferred: .worktree)
            self.selectedPath = first.path
        } else {
            self.selectedPath = nil
        }
    }

    /// 按当前筛选条件重新拉历史。
    func reloadHistory() async {
        guard !Task.isCancelled else { return }
        let requestID = UUID()
        historyRequestID = requestID
        let requestedQuery = logQuery
        let requestedBranch = historyRevision
        func isCurrentRequest() -> Bool {
            !Task.isCancelled && historyRequestID == requestID
                && logQuery == requestedQuery && historyRevision == requestedBranch
        }
        isLoadingHistory = true
        defer { if historyRequestID == requestID { isLoadingHistory = false } }
        do {
            let loaded = try await git.log(
                in: path,
                revision: requestedBranch,
                query: requestedQuery,
                remotes: repository?.remotes.map(\.name) ?? []
            )
            guard isCurrentRequest() else { return }
            historyError = nil
            commits = loaded
            // 与已加载的结果一起更新，避免清除筛选时给旧结果画上错误连线。
            graph = requestedQuery.filtersCommits ? .empty : CommitGraphLayout.build(
                loaded,
                context: .init(
                    defaultBranch: repository?.defaultBranch,
                    currentBranch: requestedBranch ?? worktree.branch
                )
            )
        } catch {
            guard !(error is CancellationError), isCurrentRequest() else { return }
            historyError = ArvelloFailure(title: String(localized: "加载提交历史失败"), error: error).detail
            return
        }
        // 筛完之后原来选中的提交可能已经不在列表里了。
        if let selectedCommit, !commits.contains(where: { $0.oid == selectedCommit }) {
            self.selectedCommit = nil
        }
        if let graphFocus, !commits.contains(where: { $0.oid == graphFocus }) {
            self.graphFocus = nil
        }
    }

    func focusGraph(on oid: String) {
        guard commits.contains(where: { $0.oid == oid }) else { return }
        graphFocus = oid
    }

    func clearGraphFocus() {
        graphFocus = nil
    }

    func selectHistoryBranch(_ branch: String?) async {
        guard logQuery.allBranches || historyBranch != branch else { return }
        historyBranch = branch
        // `--all` 与指定 revision 同时使用会把筛选退化回全仓库历史。
        logQuery.allBranches = false
        graphFocus = nil
        await reloadHistory()
    }

    /// 勾选 / 取消勾选一个提交人。
    func toggleAuthor(_ author: CommitAuthor) async {
        let token = author.filterToken
        if let index = logQuery.authors.firstIndex(of: token) {
            logQuery.authors.remove(at: index)
        } else {
            logQuery.authors.append(token)
        }
        await reloadHistory()
    }

    func isAuthorSelected(_ author: CommitAuthor) -> Bool {
        logQuery.authors.contains(author.filterToken)
    }

    func clearAuthors() async {
        logQuery.authors.removeAll()
        await reloadHistory()
    }

    /// 筛选栏上「提交人」按钮的文字。
    var authorFilterLabel: String {
        switch logQuery.authors.count {
        case 0: String(localized: "提交人")
        case 1:
            // 显示姓名而不是存进去的邮箱 —— 邮箱又长又不好认。
            knownAuthors.first { $0.filterToken == logQuery.authors[0] }?.name
                ?? logQuery.authors[0]
        default: String(localized: "提交人（\(logQuery.authors.count)）")
        }
    }

    func clearLogQuery() async {
        logQuery = LogQuery()
        await reloadHistory()
    }

    func refreshLinkedPullRequest() async {
        let requestID = UUID()
        linkedRequestID = requestID
        guard let forge = repository?.forge, let branch = worktree.branch, repository?.slug != nil else {
            linkedPullRequest = nil
            return
        }

        // 先用仓库已经拉到的列表填上（瞬时、无网络），界面不会先空一下再跳出来。
        // 那份列表只有开放的 PR，所以紧接着再按完整规则查一次确认。
        linkedPullRequest = repository?.pullRequest(forBranch: branch)

        let expectedOrigin = repository?.origin
        let loaded = await forge.linkedPullRequest(
            branch: branch,
            defaultBranch: repository?.defaultBranch,
            in: path
        )
        guard !Task.isCancelled, linkedRequestID == requestID, repository?.origin == expectedOrigin,
              worktree.branch == branch else { return }
        linkedPullRequest = loaded
    }

    private func loadDiff() async {
        guard let selectedPath else {
            setDiff(nil)
            conflictContent = nil
            return
        }
        guard let change = status.changes.first(where: { $0.path == selectedPath }) else {
            setDiff(nil)
            conflictContent = nil
            return
        }

        if change.hasUndecodableName {
            // 路径与磁盘真实字节不一致，diff 必然查不到。不发无意义的 git
            // 请求、不走错误上报——DiffView 会按这个标记给出明确的说明。
            setDiff(nil)
            conflictContent = nil
            return
        }

        if change.isConflicted {
            await loadConflictContent(for: change)
            guard !Task.isCancelled else { return }
        } else {
            conflictContent = nil
        }

        // 未跟踪文件 git 不认，得自己造 diff。
        if change.unstaged == .untracked {
            let synthetic = await git.untrackedFileDiff(in: path, path: selectedPath)
            guard !Task.isCancelled else { return }
            setDiff(synthetic.map { [$0] } ?? [])
            return
        }

        do {
            // 重命名要把来源路径也传给 git，否则 `git diff -- <新路径>` 拿不到内容。
            var paths = [selectedPath]
            if let originalPath = change.originalPath { paths.append(originalPath) }
            let result = try await git.diff(in: path, paths: paths, staged: diffSide == .staged)
            guard !Task.isCancelled else { return }
            setDiff(result)
        } catch {
            guard !Task.isCancelled else { return }
            setDiff([])
            app?.report(title: String(localized: "读取 diff 失败"), error: error, repository: repository, context: "\(failureContext) · \(selectedPath)")
        }
    }

    /// 更新 diff，并只在**内容真的变了**时才清空分行选中。
    ///
    /// 旧行为是每次重载都无条件清空 —— 而刷新在窗口焦点变化等时机会自动跑，
    /// 用户辛苦选好的十几行随手就没了。行 id 是解析顺序号：git 状态没变时
    /// 重新解析出来的 id 完全一致（FileDiff 相等），可以放心保留；
    /// 内容一变 id 就会漂移，旧行号指向的就是别的行了，必须清空。
    private func setDiff(_ newDiff: [FileDiff]?) {
        if (newDiff ?? []) != (diff ?? []) {
            selectedLines.removeAll()
            selectionAnchorLineID = nil
        }
        diff = newDiff
    }

    private func loadCommitDiff(_ oid: String) async {
        do {
            let result = try await git.commitDiff(in: path, oid: oid)
            guard !Task.isCancelled, selectedCommit == oid else { return }
            commitDiff = result
        } catch {
            guard !Task.isCancelled, selectedCommit == oid else { return }
            commitDiff = []
        }
    }

    /// 选中的文件在当前 diffSide 下是否可能没有内容 —— 用来在界面上给出解释，
    /// 而不是显示一片空白让人以为坏了。
    var selectedChange: FileChange? {
        guard let selectedPath else { return nil }
        return status.changes.first { $0.path == selectedPath }
    }

    // MARK: - 冲突

    private func refreshConflictContext() async {
        guard status.hasConflicts || status.operation != nil else {
            conflictContext = nil
            return
        }
        let requestID = changesRequestID
        let operation = status.operation
        let branch = status.branch
        let context = await git.conflictContext(
            operation: status.operation,
            branch: status.branch,
            in: path
        )
        // 被取消的刷新里 git 调用全部失败，算出来的是「MERGE_HEAD」这种兜底标签；
        // 别让它盖掉之前查到的真实分支名。
        guard !Task.isCancelled, changesRequestID == requestID,
              status.operation == operation, status.branch == branch else { return }
        conflictContext = context
    }

    /// 整个文件采用一侧。
    func resolveConflict(_ change: FileChange, taking side: GitClient.ConflictSide) async {
        guard let kind = change.conflict else { return }
        let action = effectiveConflictContext.actionLabel(for: side)
        guard !decodableGuardFails(change, action: action) else { return }
        await mutate(String(localized: "\(action)：\(change.displayName)")) {
            try await self.git.resolveConflict(path: change.path, taking: side, kind: kind, in: self.path)
        }
    }

    /// 所有冲突文件都采用同一侧。调用方必须先确认过 —— 这是一口气把所有文件定下来。
    func resolveAllConflicts(taking side: GitClient.ConflictSide) async {
        // 文件名无法解码的条目按失配路径操作必然失败，跳过并保留未解决状态。
        let conflicted = status.conflictedChanges.filter { !$0.hasUndecodableName }
        guard !conflicted.isEmpty else { return }
        await mutate(String(localized: "全部\(effectiveConflictContext.actionLabel(for: side))")) {
            for change in conflicted {
                guard let kind = change.conflict else { continue }
                try await self.git.resolveConflict(path: change.path, taking: side, kind: kind, in: self.path)
            }
        }
    }

    /// 把工作区里现在的内容当作解决结果（`git add` / `git rm`）。
    @discardableResult
    func markConflictResolved(_ change: FileChange, confirmingMarkers: (Int) -> Bool) async -> Bool {
        guard !decodableGuardFails(change, action: String(localized: "标记已解决")) else { return false }
        // 所有界面入口都在暂存前读盘，不能依赖可能已过期的冲突视图。
        let remaining = await unresolvedMarkerCount(in: change)
        guard remaining == 0 || confirmingMarkers(remaining) else { return false }
        var succeeded = false
        await mutate(String(localized: "标记 \(change.displayName) 为已解决")) {
            try await self.git.markConflictResolved(path: change.path, in: self.path)
            succeeded = true
        }
        return succeeded
    }

    /// 文件里现在还剩几个冲突块。标记为已解决之前用它拦一下 ——
    /// 带着 `<<<<<<<` 提交出去是冲突解决里最常见的事故。
    func unresolvedMarkerCount(in change: FileChange) async -> Int {
        guard case .text(let text, _) = await readConflictSource(at: path.appendingPathComponent(change.path)) else {
            return 0
        }
        return ConflictParser.parse(text).blocks.count
    }

    /// 把文件恢复成 git 刚合并完、带冲突标记的样子。会丢掉用户在这个文件里做的所有改动。
    func restoreConflictMarkers(_ change: FileChange) async {
        guard !decodableGuardFails(change, action: String(localized: "恢复冲突标记")) else { return }
        await mutate(String(localized: "恢复 \(change.displayName) 的冲突标记")) {
            try await self.git.restoreConflictMarkers(path: change.path, in: self.path)
        }
    }

    /// 给一个冲突块定结果（nil = 撤销之前的选择），然后把整份文件重写到磁盘。
    func resolveBlock(_ block: ConflictBlock, with resolution: ConflictResolution?) async {
        guard case .editor(let editor) = conflictContent else { return }
        var resolutions = editor.resolutions
        if let resolution {
            resolutions[block.id] = resolution
        } else {
            resolutions.removeValue(forKey: block.id)
        }
        await writeConflictEditor(editor, resolutions: resolutions)
    }

    /// 剩下的块全部按同一个选择解决。已经选过的块不动。
    func resolveRemainingBlocks(with resolution: ConflictResolution) async {
        guard case .editor(let editor) = conflictContent else { return }
        var resolutions = editor.resolutions
        for block in editor.unresolvedBlocks { resolutions[block.id] = resolution }
        await writeConflictEditor(editor, resolutions: resolutions)
    }

    /// 重新从磁盘读一遍。用户在外部编辑器里改完回来时点它。
    func reloadConflictContent() async {
        guard let change = selectedChange, change.isConflicted else { return }
        await loadConflictContent(for: change)
    }

    private func writeConflictEditor(_ editor: ConflictEditor, resolutions: [Int: ConflictResolution]) async {
        let url = path.appendingPathComponent(editor.change.path)

        // 写之前确认磁盘上还是我们上次见到的内容。
        if case .text(let onDisk, _) = await readConflictSource(at: url), onDisk != editor.lastKnownText {
            app?.report(
                title: String(localized: "文件已在外部被修改"),
                detail: String(localized: "「\(editor.change.displayName)」跟 Arvello 上次读到的不一样，已重新读取。这次的选择没有写入，请重新选。"),
                repository: repository, context: failureContext
            )
            Task { await reloadConflictContent() }
            return
        }

        var editor = editor
        editor.resolutions = resolutions
        let text = editor.document.rendered(with: resolutions)
        var data = Data(text.utf8)
        if editor.document.hasByteOrderMark {
            data.insert(contentsOf: [0xEF, 0xBB, 0xBF], at: 0)
        }
        do {
            // 不用 atomic：原地写才能保住文件的权限位和 inode
            // （可执行脚本、正被别的程序打开着的文件）。
            try await git.writeData(data, toPath: url.path, atomic: false)
            editor.lastKnownText = text
            conflictContent = .editor(editor)
        } catch {
            app?.report(title: String(localized: "写入 \(editor.change.displayName) 失败"), error: error, repository: repository, context: failureContext)
        }
    }

    private func loadConflictContent(for change: FileChange) async {
        let source = await readConflictSource(at: path.appendingPathComponent(change.path))
        guard !Task.isCancelled, selectedPath == change.path else { return }

        switch source {
        case .missing:
            conflictContent = .missing
        case .binary:
            conflictContent = .binary
        case .undecodable:
            conflictContent = .undecodable
        case .text(let text, let hasByteOrderMark):
            // 磁盘内容还是我们上次写的那份：保留已做的选择，以及撤销它们的能力。
            // 每次刷新都重新解析的话，选过的块会变成普通文本，「撤销」就没了。
            if case .editor(var existing) = conflictContent,
               existing.change.path == change.path,
               existing.lastKnownText == text {
                existing.change = change
                conflictContent = .editor(existing)
                return
            }
            var document = ConflictParser.parse(text)
            document.hasByteOrderMark = hasByteOrderMark
            conflictContent = .editor(ConflictEditor(change: change, document: document, lastKnownText: text))
        }
    }

    enum ConflictSource {
        case text(String, hasByteOrderMark: Bool)
        case binary
        case undecodable
        case missing
    }

    /// 读一个冲突文件。解码必须是**严格**的 UTF-8：宽松解码会把非法字节换成 U+FFFD，
    /// 写回去文件就坏了 —— 所以解不出来的一律归为「不可改写」。
    nonisolated static func readConflictSource(at url: URL) -> ConflictSource {
        guard (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil else { return .missing }
        guard let data = try? Data(contentsOf: url) else { return .missing }
        return classifyConflictSource(data)
    }

    /// 字节怎么归类为冲突内容。本机和远程读到 `Data` 之后走同一套判定。
    nonisolated static func classifyConflictSource(_ data: Data) -> ConflictSource {
        var bytes = data

        // 判定二进制：前 8000 字节里出现 NUL。这也是 git 自己的启发式。
        if bytes.prefix(8000).contains(0) { return .binary }

        var hasByteOrderMark = false
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) {
            hasByteOrderMark = true
            bytes.removeFirst(3)
        }
        guard let text = String(data: bytes, encoding: .utf8) else { return .undecodable }
        return .text(text, hasByteOrderMark: hasByteOrderMark)
    }

    /// 实例版：远程工作树经 ssh 读，本机在后台线程读磁盘（大文件不卡主线程）。
    private func readConflictSource(at url: URL) async -> ConflictSource {
        if isRemote {
            guard let data = await git.readData(atPath: url.path) else { return .missing }
            return Self.classifyConflictSource(data)
        }
        return await Task.detached(priority: .userInitiated) {
            Self.readConflictSource(at: url)
        }.value
    }

    // MARK: - 编辑器文件 IO

    /// 轻量编辑器（diff 面板）读写工作区文件走这里：本机就是磁盘，
    /// 远程工作树经 ssh 读写服务器上的文件。
    func readEditorFile(at url: URL) async -> Data? {
        if let channel = git.transport as? SSHTransport {
            return try? await channel.contents(url.path, root: path.path)
        }
        return await git.readData(atPath: url.path)
    }

    func writeEditorFile(_ text: String, to url: URL, original: Data? = nil) async throws {
        if let channel = git.transport as? SSHTransport {
            guard let original else { throw RemoteAccessError(String(localized: "缺少远程文件的初始版本，请重新打开")) }
            try await channel.save(Data(text.utf8), at: url.path, root: path.path, policy: .unchanged(original))
        } else {
            try await git.writeData(Data(text.utf8), toPath: url.path, atomic: true)
        }
        await refreshChanges()
    }

    func editorFileModificationDate(at url: URL) async -> Date? {
        await git.modificationDate(atPath: url.path)
    }

    // MARK: - 提交与同步

    var canCommit: Bool {
        guard hasValidStatus, activity == nil, !isGeneratingCommitMessage else { return false }
        guard !commitMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        guard !status.hasConflicts else { return false }
        // amend 不需要有暂存内容（可以只改提交信息）。
        return amendLastCommit || status.stagedCount > 0
    }

    func commit() async {
        guard canCommit else { return }
        let revision = draftRevision
        let message = commitMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        activity = String(localized: "正在提交…")
        defer { activity = nil }
        do {
            try await git.commit(message: message, amend: amendLastCommit, in: path)
            // 钩子和远程提交可能耗时很久，仅清理真正提交的那一版。
            if draftRevision == revision { commitMessage = "" }
            amendLastCommit = false
            hasGeneratedCommitMessage = false
            generatedDiffNotice = nil
        } catch {
            app?.report(title: String(localized: "提交失败"), error: error, repository: repository, context: failureContext)
        }
        await refresh()
    }

    // MARK: - AI 提交信息

    func startCommitMessageGeneration() {
        guard hasValidStatus, isAICommitEnabled, activity == nil, status.stagedCount > 0, !isGeneratingCommitMessage else { return }
        let revision = draftRevision
        guard let service = app?.aiService else { return }
        isGeneratingCommitMessage = true
        canRetryCommitMessageGeneration = false
        generatedDiffNotice = nil

        commitMessageTask = Task { [weak self] in
            guard let self else { return }
            do {
                let generated = try await CodexCommitGenerator.generate(
                    in: self.path,
                    git: self.git,
                    model: self.app?.aiCommitModel ?? .luna,
                    service: service
                )
                try Task.checkCancellation()
                if self.draftRevision == revision {
                    self.commitMessage = generated.text
                    self.generatedDiffNotice = generated.note
                    self.hasGeneratedCommitMessage = true
                }
            } catch is CancellationError {
                // 用户主动取消不属于失败，静默回到空闲状态。
            } catch {
                self.canRetryCommitMessageGeneration = AIGenerationFailure.isTimeout(error)
                self.app?.report(title: String(localized: "AI 提交信息生成失败"), error: error, repository: self.repository, context: self.failureContext)
            }
            self.isGeneratingCommitMessage = false
            self.commitMessageTask = nil
        }
    }

    func cancelCommitMessageGeneration() {
        commitMessageTask?.cancel()
    }

    func generatePullRequestDescription(base: String) async throws
        -> CodexPullRequestGenerator.GeneratedDescription {
        guard let service = app?.aiService else { throw AIAPIError.invalidConfiguration }
        return try await CodexPullRequestGenerator.generate(
            in: path,
            base: base,
            git: git,
            model: app?.aiCommitModel ?? .luna,
            service: service
        )
    }

    var canChangeUpstream: Bool {
        worktree.branch != nil && (worktree.head != nil || status.oid != nil)
    }

    var upstreamSelectionName: String? {
        guard let upstream = status.upstream else { return nil }
        // Git 状态里的本地上游使用分支名，发生重名时远端上游会带引用前缀。
        if repository?.branches.contains(where: { $0.name == upstream }) == true {
            return "refs/heads/\(upstream)"
        }
        return upstream
    }

    @discardableResult
    func setUpstream(_ upstream: String) async -> Bool {
        guard let branch = worktree.branch, canChangeUpstream, !upstream.isEmpty, activity == nil else { return false }
        if status.upstream == upstream { return true }
        activity = String(localized: "正在将上游设为 \(upstream)…")
        defer { activity = nil }
        do {
            try await git.setUpstream(upstream, for: branch, in: path)
            await refreshStatus()
            await repository?.refresh(loadForgeMetadata: false)
            return true
        } catch {
            app?.report(title: String(localized: "设置上游失败"), error: error, repository: repository, context: failureContext)
            return false
        }
    }

    @discardableResult
    func unsetUpstream() async -> Bool {
        guard let branch = worktree.branch, canChangeUpstream, status.upstream != nil, activity == nil else { return false }
        activity = String(localized: "正在取消上游跟踪…")
        defer { activity = nil }
        do {
            try await git.unsetUpstream(for: branch, in: path)
            await refreshStatus()
            await repository?.refresh(loadForgeMetadata: false)
            return true
        } catch {
            app?.report(title: String(localized: "取消上游失败"), error: error, repository: repository, context: failureContext)
            return false
        }
    }

    /// 拉取。不指定远端时按分支自己的上游拉；分支还没上游时退回默认远端，
    /// 免得第一次 push 之前拉取按钮永远是灰的。
    /// 指定 `branch` 时是真正的「拉取自」：把那个远端分支的提交拉进当前分支，
    /// 比如 feature 分支从 origin/main 同步主干 —— 这本来就是变基拉取的主场景。
    func pull(from remote: NamedRemote? = nil, branch: String? = nil) async {
        let target = remote ?? (status.upstream == nil ? defaultRemote : nil)
        // 只有远端没有分支时才默认拉同名分支；显式指定了分支就用它。
        let targetBranch = branch ?? (target != nil ? worktree.branch : nil)
        let activityLabel: String
        if let target {
            let ref = targetBranch.map { "\(target.name)/\($0)" } ?? target.name
            activityLabel = String(localized: "正在从 \(ref) 拉取…")
        } else {
            activityLabel = String(localized: "正在拉取…")
        }
        await performSync(
            .pull,
            activity: activityLabel,
            onFailure: { error in
                // 变基拉取遇到冲突时 git 非零退出但仓库停在变基中间。
                // 这不是「拉取失败」—— 用户接下来要解决冲突，跟显式变基是同一条路。
                await self.refresh()
                if self.status.operation == .rebase {
                    self.app?.report(
                        title: String(localized: "拉取遇到冲突"),
                        detail: String(localized: "本地提交正在重放到拉取的远端分支之上，有文件冲突。变基时上方（HEAD）是远端变基目标，下方是你本地正在重放的提交；在「冲突」区逐个解决并标记为已解决，再点上方的「继续」；不想继续就点「中止」。"),
                        repository: self.repository, context: self.failureContext
                    )
                } else {
                    self.app?.report(title: String(localized: "拉取失败"), error: error, repository: self.repository, context: self.failureContext)
                }
            }
        ) {
            try await self.git.pull(
                in: self.path,
                remote: target?.name,
                branch: targetBranch
            )
        }
    }

    /// 当前分支的上游在哪个远端。没设上游时为 nil。
    var upstreamRemoteName: String? {
        guard let upstream = status.upstream else { return nil }
        return RemoteListParser.remoteName(
            inUpstream: upstream,
            knownRemotes: repository?.remotes.map(\.name) ?? []
        )
    }

    /// 一键推送/拉取时默认去哪个远端：优先分支自己的上游，其次 origin，再退回第一个。
    /// 推送和拉取共用同一套优先级。
    var defaultRemote: NamedRemote? {
        let remotes = repository?.remotes ?? []
        if let name = upstreamRemoteName, let match = remotes.first(where: { $0.name == name }) {
            return match
        }
        return remotes.first { $0.name == "origin" } ?? remotes.first
    }

    /// 推送到指定远端。`remote` 为 nil 表示「按分支自己的上游推」，
    /// 也就是终端里裸 `git push` 的行为。
    func push(to remote: NamedRemote? = nil, branch destinationBranch: String? = nil) async {
        // 没有上游时，单加 --set-upstream 不够，还必须指定要发布到的远端。
        let remote = remote ?? (status.upstream == nil ? defaultRemote : nil)
        let destination = remote.map { remote in
            destinationBranch.map { "\(remote.name)/\($0)" } ?? remote.name
        }
        let label = destination.map { String(localized: "正在推送到 \($0)…") } ?? String(localized: "正在推送…")
        // 推送真正落地后立刻读取结果，不能等界面刷新期间的其他 Git 操作改变引用。
        var pushedCommit: (branch: String, sha: String)?
        let branch = worktree.branch
        let expectedOrigin = repository?.origin
        await performSync(
            .push,
            activity: label,
            refreshPullRequests: true,
            onFailure: { error in
                if await self.canOfferSafeForcePush(after: error, to: remote, destinationBranch: destinationBranch) {
                    self.safeForcePushProposal = .init(
                        remote: remote,
                        branch: branch,
                        destinationBranch: destinationBranch
                    )
                } else {
                    self.app?.report(title: String(localized: "推送失败"), error: error, repository: self.repository, context: self.failureContext)
                }
            }
        ) {
            // 没有上游就顺手建立跟踪关系。不然第一次 push 会被 git 拒掉，
            // 并要求用户去终端里敲 --set-upstream。
            //
            // 但**已经有上游**时不动它：用户显式推到另一个远端（比如备份仓库）
            // 不代表他想把分支改跟踪到那边去，悄悄改掉会让之后的 pull 拉错地方。
            let needsUpstream = self.status.upstream == nil
            let output = try await self.git.push(
                in: self.path,
                remote: remote?.name,
                branch: branch,
                destinationBranch: destinationBranch,
                setUpstream: needsUpstream
            )
            if let branch, let expectedOrigin,
               let pushed = await self.git.pushedTrackingCommit(from: output, for: branch, remote: remote?.name, in: self.path),
               let target = GitRemote.parse(pushed.target),
               target.host.lowercased() == expectedOrigin.host.lowercased(),
               target.port == expectedOrigin.port, target.path == expectedOrigin.path {
                pushedCommit = (pushed.branch, pushed.sha)
            }
        }

        // 推完自动盯这条分支的流水线：绿了/红了弹通知，不用守着网页。
        if let pushedCommit, repository?.origin == expectedOrigin {
            repository?.watchPipeline(afterPush: pushedCommit.branch, sha: pushedCommit.sha)
        }
    }

    func dismissSafeForcePushProposal() {
        safeForcePushProposal = nil
    }

    func confirmSafeForcePush() async {
        guard let proposal = safeForcePushProposal else { return }
        safeForcePushProposal = nil
        let label = proposal.remote.map { String(localized: "正在安全强制推送到 \($0.name)…") }
            ?? String(localized: "正在安全强制推送…")

        await performSync(.push, activity: label, refreshPullRequests: true) {
            try await self.git.push(
                in: self.path,
                remote: proposal.remote?.name,
                branch: proposal.branch,
                destinationBranch: proposal.destinationBranch,
                setUpstream: false,
                forceWithLease: true
            )
        }
    }

    private func canOfferSafeForcePush(
        after error: Error, to remote: NamedRemote?, destinationBranch: String?
    ) async -> Bool {
        guard let upstream = status.upstream, let upstreamRemoteName, let branch = worktree.branch,
              let failure = error as? CommandFailure else { return false }
        if let remote, remote.name != upstreamRemoteName { return false }
        let upstreamBranch = upstream.dropFirst(upstreamRemoteName.count + 1)
        if let destinationBranch, destinationBranch != upstreamBranch { return false }
        let refspec = "refs/heads/\(branch):refs/heads/\(upstreamBranch)"
        let rejected = failure.output.split(whereSeparator: \.isNewline).contains { line in
            line == "!\t\(refspec)\t[rejected] (non-fast-forward)"
                || line == "!\t\(refspec)\t[rejected] (fetch first)"
        }
        guard rejected else { return false }
        return await git.upstreamMatchesPreviousHead(in: path)
    }

    private func performSync(
        _ action: SyncFeedback.Action,
        activity label: String,
        refreshPullRequests: Bool = false,
        onFailure: ((Error) async -> Void)? = nil,
        _ work: @escaping () async throws -> Void
    ) async {
        syncFeedbackResetTask?.cancel()
        syncFeedback = .init(action: action, phase: .running)
        activity = label

        do {
            try await work()
            activity = nil
            showSyncResult(action, phase: .succeeded)
        } catch {
            activity = nil
            showSyncResult(action, phase: .failed)
            if let onFailure {
                await onFailure(error)
            } else {
                let title = action == .pull ? String(localized: "拉取失败") : String(localized: "推送失败")
                app?.report(title: title, error: error, repository: repository, context: failureContext)
            }
        }

        await refresh()
        if refreshPullRequests {
            await repository?.refreshPullRequests()
        }
    }

    private func showSyncResult(_ action: SyncFeedback.Action, phase: SyncFeedback.Phase) {
        let result = SyncFeedback(action: action, phase: phase)
        syncFeedback = result
        syncFeedbackResetTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, self?.syncFeedback == result else { return }
            self?.syncFeedback = nil
        }
    }

    func mutate(_ label: String, refreshHistory: Bool = false, _ work: @escaping () async throws -> Void) async {
        activity = String(localized: "正在\(label)…")
        defer { activity = nil }
        do {
            try await work()
        } catch {
            app?.report(title: String(localized: "\(label)失败"), error: error, repository: repository, context: failureContext)
        }
        if refreshHistory { await refresh() }
        else { await refreshChanges() }
    }
}
