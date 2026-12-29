import AppKit
import SwiftUI

// MARK: - PR 详情

struct PullRequestDetailView: View {
    @Environment(AppModel.self) var appModel
    @Environment(\.repositoryPageActive) private var pageActive
    let repository: RepositoryModel
    let pullRequest: PullRequest
    let existingWorktree: Worktree?
    let onMerge: () -> Void
    var onBackToList: (() -> Void)? = nil
    var canGoPrevious: Bool? = nil
    var canGoNext: Bool? = nil
    var onPreviousPR: (() -> Void)? = nil
    var onNextPR: (() -> Void)? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State var detailed: PullRequest?
    @State private var detailLoadError: String?
    @State private var isLoadingDetail = false
    @State private var hasLoadedDetail = false
    @State var threads: [ReviewThread] = []
    @State var diffFiles: [FileDiff] = []
    @State var session = ReviewSession()
    @State var isFileListCollapsed: Bool = false
    @State var isLoadingThreads = false
    @State var isLoadingDiff = false
    @State var didFailDiff = false
    @State var diffLoadError: String?
    @State var isWorking = false
    @State private var showsCloseConfirmation = false
    @State var viewerHasApprovedOverride: Bool?
    @State var aiReview: PullRequestAIReview?
    @State var aiReviewIsStale = false
    @State var aiReviewInstructions = ""
    @State var aiReviewAreas = Set(PullRequestAIReview.Assessment.Area.allCases)
    @State var showsAIReviewOptions = false
    @State var diffHead = ""
    @State var focusedDiffLineID: Int?
    @State private var scrollTarget: String?
    @State var threadsError: String?
    @State var showsDiscussionComposer = false
    @State var draftError: String?
    @State var isPostingDiscussion = false


    var visibleThreads: [ReviewThread] {
        threads.filter {
            !$0.isSystemOnly && (session.value.filter == .all
                || (session.value.filter == .resolved ? $0.isResolved : $0.isResolvable && !$0.isResolved))
        }
    }

    /// 详情页要显示正文，而列表查询刻意没带 `body`（太大）。所以进来之后单独补一次。
    var current: PullRequest { detailed ?? pullRequest }

    var body: some View {
        VStack(spacing: 0) {
            prHeader
            Divider()
            tabPicker
            Divider()
            Group {
                switch session.value.tab {
                case .overview:
                    overviewTab
                case .code:
                    codeSection
                case .checks:
                    checksTab
                case .review:
                    reviewTab
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .task(id: pageActive ? appModel.aiReviewResultsRevision : nil) {
            guard pageActive else { return }
            if !hasLoadedDetail {
                appModel.navigation.lastReview(in: repository).save(pullRequest.url)
                session.attach(appModel.navigation.reviewContext(pullRequest, in: repository))
                if session.value.tab == .checks && current.statusCheckRollup?.isEmpty != false { session.value.tab = .overview }
                aiReviewInstructions = appModel.aiReviewInstructions(for: repository.reviewRoot)
                aiReviewAreas = appModel.aiReviewAreas(for: repository.reviewRoot)
                restoreCachedAIReview()
                await loadDetail()
                guard !Task.isCancelled else { return }
                hasLoadedDetail = true
            } else {
                // 隐藏时取消刷新；回到详情后再同步最新 diff 与审查结果。
                await reloadDiff()
                guard !Task.isCancelled else { return }
                await reloadThreads()
            }
        }
        .alert("关闭 \(current.displayNumber)？", isPresented: $showsCloseConfirmation) {
            Button("取消", role: .cancel) {}
            Button("关闭", role: .destructive) {
                Task { await closePullRequest() }
            }
        } message: {
            Text("关闭后不会合并这批改动；如需继续处理，可以在托管平台重新打开该请求。")
        }
        .sheet(isPresented: $showsDiscussionComposer) { discussionComposer }
    }

    // MARK: - 顶部标题与操作栏

    private var prHeader: some View {
        VStack(alignment: .leading, spacing: ArvelloStyle.Space.sm) {
            // 第一层：返回、序号、标题、主要操作
            HStack(spacing: ArvelloStyle.Space.sm) {
                if let onBackToList {
                    Button {
                        onBackToList()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 11, weight: .semibold))
                            Text("全部\(repository.reviewTerm)")
                                .font(ArvelloStyle.metadata)
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("返回请求列表 (保留选择与筛选)")
                }

                if let onPreviousPR, let onNextPR {
                    HStack(spacing: 1) {
                        Button { onPreviousPR() } label: {
                            Image(systemName: "chevron.up").font(.system(size: 10))
                        }
                        .disabled(!(canGoPrevious ?? false))
                        .help("上一个请求")

                        Button { onNextPR() } label: {
                            Image(systemName: "chevron.down").font(.system(size: 10))
                        }
                        .disabled(!(canGoNext ?? false))
                        .help("下一个请求")
                    }
                    .buttonStyle(.borderless)
                    .frame(height: ArvelloStyle.toolHitArea)
                }

                Divider().frame(height: 16)

                MiniBadge(text: current.status.label, systemImage: current.status.systemImage, tint: statusTint)

                Text(current.displayNumber)
                    .font(.system(size: 13, weight: .bold, design: .monospaced))
                    .foregroundStyle(.secondary)

                Text(current.title)
                    .font(ArvelloStyle.title)
                    .lineLimit(2)
                    .truncationMode(.tail)
                    .textSelection(.enabled)
                    .help(current.title)

                Spacer(minLength: ArvelloStyle.Space.sm)

                headerActions
            }

            // 第二层：元信息（作者、时间、分支流转）、业务状态徽标
            HStack(spacing: ArvelloStyle.Space.md) {
                HStack(spacing: ArvelloStyle.Space.xs) {
                    Image(systemName: "person.circle").foregroundStyle(.secondary)
                    if let author = current.author {
                        Text(author.displayName).fontWeight(.medium)
                    }
                    Text("·")
                    Text("更新于 \(RelativeDate.format(current.updatedAt))")
                }
                .font(ArvelloStyle.caption)
                .foregroundStyle(.secondary)

                HStack(spacing: 4) {
                    Text(current.headRefName)
                        .font(.system(size: 11, design: .monospaced))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(ArvelloStyle.secondarySurface, in: RoundedRectangle(cornerRadius: 4))
                    Image(systemName: "arrow.right")
                        .font(.system(size: 9))
                        .foregroundStyle(.tertiary)
                    Text(current.baseRefName)
                        .font(.system(size: 11, design: .monospaced))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(ArvelloStyle.secondarySurface, in: RoundedRectangle(cornerRadius: 4))
                }

                Spacer(minLength: ArvelloStyle.Space.sm)

                HStack(spacing: 6) {
                    gitMergeableBadge

                    if let checks = current.checks.label, let icon = current.checks.systemImage {
                        MiniBadge(text: checks, systemImage: icon, tint: checksTint)
                    }

                    switch current.review {
                    case .approved:
                        MiniBadge(text: String(localized: "已批准"), systemImage: "checkmark.seal.fill", tint: .green)
                    case .changesRequested:
                        MiniBadge(text: String(localized: "要求修改"), systemImage: "exclamationmark.bubble.fill", tint: .orange)
                    case .pending:
                        MiniBadge(text: String(localized: "待评审"), systemImage: "clock.fill", tint: .orange)
                    case .none:
                        if current.viewerHasApproved {
                            MiniBadge(text: String(localized: "已批准"), systemImage: "checkmark.seal.fill", tint: .green)
                        }
                    }

                    if let aiReview {
                        MiniBadge(
                            text: verdictLabel(aiReview.verdict),
                            systemImage: verdictIcon(aiReview.verdict),
                            tint: verdictTint(aiReview.verdict)
                        )
                    }

                    if current.isCrossRepository, let owner = current.headRepositoryOwner {
                        MiniBadge(text: String(localized: "来自 \(owner.login) 的 fork"), systemImage: "tuningfork", tint: .indigo)
                    }
                }
            }
        }
        .padding(.horizontal, ArvelloStyle.Space.xl)
        .padding(.vertical, ArvelloStyle.Space.md)
        .background(.bar)
    }

    private var headerActions: some View {
        HStack(spacing: 8) {
            PullRequestCheckoutControl(repository: repository, request: current, existing: existingWorktree)
                .buttonStyle(.bordered)

            if current.status == .open || current.status == .draft {
                Button {
                    onMerge()
                } label: {
                    Label("合并…", systemImage: "arrow.triangle.merge")
                }
                .buttonStyle(.borderedProminent)
                .disabled(current.status == .draft || current.mergeable?.uppercased() == "CONFLICTING" || isWorking)
                .help(current.status == .draft ? String(localized: "草稿状态不可合并") : current.mergeable?.uppercased() == "CONFLICTING" ? String(localized: "代码存在冲突，无法直接合并") : String(localized: "合并该请求"))
            }

            if isReviewingAI {
                Button {
                    cancelAIReview()
                } label: {
                    Label("取消 Review", systemImage: "xmark.circle")
                }
                .buttonStyle(.bordered)
            } else {
                Button {
                    startAIReview()
                } label: {
                    Label(aiReview == nil ? "AI Review" : "重新 Review", systemImage: "sparkles")
                }
                .buttonStyle(.bordered)
                .disabled(!canStartAIReview)
                .help(aiReviewHelp)
            }

            Menu {
                Button {
                    showsAIReviewOptions = true
                } label: {
                    Label("AI Review 选项…", systemImage: "slider.horizontal.3")
                }
                .disabled(!appModel.canUseAIGeneration)

                Divider()

                Button {
                    SystemActions.openInBrowser(current.url)
                } label: {
                    Label("在浏览器打开", systemImage: "arrow.up.forward.square")
                }

                Button {
                    SystemActions.copyToPasteboard(current.url)
                } label: {
                    Label("复制链接", systemImage: "doc.on.doc")
                }

                Button {
                    SystemActions.copyToPasteboard(current.headRefName)
                } label: {
                    Label("复制分支名", systemImage: "arrow.triangle.branch")
                }

                if current.status == .open || current.status == .draft {
                    Divider()
                    Button(role: .destructive) {
                        showsCloseConfirmation = true
                    } label: {
                        Label("关闭请求", systemImage: "xmark.circle")
                    }
                    .disabled(isWorking)
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(ArvelloStyle.toolIcon)
                    .frame(width: ArvelloStyle.toolHitArea, height: ArvelloStyle.toolHitArea)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("更多操作")
            .popover(isPresented: $showsAIReviewOptions) {
                aiReviewOptions
            }

            if let activity = repository.activity {
                HStack(spacing: 5) {
                    ProgressView().controlSize(.mini)
                    Text(activity).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    @ViewBuilder
    private var gitMergeableBadge: some View {
        if let mergeable = current.mergeable {
            switch mergeable.uppercased() {
            case "CONFLICTING":
                MiniBadge(text: String(localized: "存在代码冲突"), systemImage: "exclamationmark.triangle.fill", tint: .red)
                    .help("源分支与目标分支存在冲突，无法自动合并")
            case "MERGEABLE":
                MiniBadge(text: String(localized: "无冲突可合并"), systemImage: "checkmark.circle.fill", tint: .green)
                    .help("源分支可直接合并到目标分支")
            default:
                MiniBadge(text: String(localized: "合并状态计算中"), systemImage: "clock", tint: .secondary)
                    .help("托管平台正在计算分支可合并性…")
            }
        }
    }

    // MARK: - 次级分区分割

    private var tabPicker: some View {
        HStack {
            Picker("分区", selection: $session.value.tab) {
                Text("概览").tag(ReviewSession.Tab.overview)
                Text("代码变更\(diffFiles.isEmpty ? "" : " · \(diffFiles.count)")").tag(ReviewSession.Tab.code)
                if let checks = current.statusCheckRollup, !checks.isEmpty {
                    Text("检查 · \(checks.count)").tag(ReviewSession.Tab.checks)
                }
                let threadsCount = threads.filter { !$0.isSystemOnly }.count
                Text("评审与讨论\(threadsCount > 0 ? " · \(threadsCount)" : "")").tag(ReviewSession.Tab.review)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.regular)
            .fixedSize()

            Spacer()

            if !session.value.drafts.isEmpty {
                Menu("草稿 \(session.value.drafts.count)") {
                    ForEach(session.value.drafts) { draft in
                        Button(draft.location.map { "\($0.path):\($0.line) · \(draft.head.prefix(8))" } ?? String(localized: "整体讨论")) {
                            session.open(location: draft.location, head: draft.head, body: "")
                            draftError = nil
                            showsDiscussionComposer = true
                        }
                    }
                }.fixedSize()
            }
            if session.value.tab == .code, let file = selectedDiffFile {
                Text(file.displayPath)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .padding(.horizontal, ArvelloStyle.Space.xl)
        .padding(.vertical, 8)
        .background(.bar)
    }

    // MARK: - 概览 Tab

    @ViewBuilder
    private var overviewTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: ArvelloStyle.Space.section) {
                if isLoadingDetail {
                    HStack(spacing: ArvelloStyle.Space.sm) {
                        ProgressView().controlSize(.mini)
                        Text("正在加载详情…").font(ArvelloStyle.metadata).foregroundStyle(.secondary)
                    }
                }
                if let detailLoadError {
                    VStack(alignment: .leading, spacing: ArvelloStyle.Space.sm) {
                        Label("详情加载失败", systemImage: "exclamationmark.triangle")
                            .font(ArvelloStyle.sectionTitle)
                        Text(detailLoadError).font(ArvelloStyle.metadata).foregroundStyle(.secondary)
                        Button("重试") { Task { await loadDetail() } }
                            .disabled(isLoadingDetail)
                    }
                }

                bodySection
                statsRow
                if !current.labels.isEmpty {
                    labelRow
                }
            }
            .padding(ArvelloStyle.Space.section)
            .frame(maxWidth: 820, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(ArvelloStyle.content)
    }

    // MARK: - 检查 Tab

    @ViewBuilder
    private var checksTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: ArvelloStyle.Space.section) {
                if let checks = current.statusCheckRollup, !checks.isEmpty {
                    checksSection(checks)
                } else {
                    ArvelloEmptyState(
                        title: String(localized: "无检查记录"),
                        systemImage: "checkmark.shield",
                        description: String(localized: "当前请求未上报 CI / Checks 检查状态，或远端尚未运行检查工作流。")
                    )
                }
            }
            .padding(ArvelloStyle.Space.section)
            .frame(maxWidth: 820, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(ArvelloStyle.content)
    }

    // MARK: - 评审与讨论 Tab

    @ViewBuilder
    private var reviewTab: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: ArvelloStyle.Space.section) {
                    if isReviewingAI || aiReview != nil || appModel.hasPendingAIReview(for: repository.reviewRoot, pullRequestNumber: current.number) {
                        aiReviewSection
                        Divider()
                    }

                    reviewSection
                }
                .padding(ArvelloStyle.Space.section)
                .frame(maxWidth: 820, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(ArvelloStyle.content)
            .onChange(of: scrollTarget) { _, target in
                if let target {
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
                        proxy.scrollTo(target, anchor: .top)
                    }
                    scrollTarget = nil
                }
            }
        }
    }

    /// 详情页补齐列表没有的正文、代码 diff 和评论线程。三项并发加载，
    /// 不让体积最大的 diff 把标题和讨论也一起卡住。
    private func loadDetail() async {
        async let detail: Void = reloadDetail()
        async let discussions: Void = reloadThreads()
        async let diff: Void = reloadDiff()
        _ = await (detail, discussions, diff)
    }

    private func reloadDetail() async {
        guard let forge = repository.forge else { return }
        let expectedOrigin = repository.origin
        isLoadingDetail = true
        detailLoadError = nil
        defer { isLoadingDetail = false }

        // 完整详情不只补正文，还包含当前用户的审批状态。即使列表接口已经
        // 带了正文也必须加载，否则批准过的 MR 仍会错误显示「批准」。
        do {
            let value = try await forge.pullRequest(number: pullRequest.number, in: repository.root)
            guard !Task.isCancelled, repository.origin == expectedOrigin else { return }
            detailed = value
            // 详情里的审批/冲突状态并回列表行 —— 列表接口拿不到这些。
            repository.mergeDetailIntoList(value, fromOrigin: expectedOrigin)
        } catch {
            guard !Task.isCancelled, repository.origin == expectedOrigin else { return }
            detailLoadError = error.localizedDescription
        }
    }

    func reloadThreads() async {
        guard let forge = repository.forge else { return }
        isLoadingThreads = true
        let expectedOrigin = repository.origin
        defer { isLoadingThreads = false }
        // 「已发布」角标只认当前用户自己评论里的 marker，顺带取一次登录账号。
        await repository.refreshCurrentUserLogin()
        do {
            let loaded = try await forge.reviewThreads(number: pullRequest.number, in: repository.root)
            guard !Task.isCancelled, repository.origin == expectedOrigin else { return }
            threads = loaded
            threadsError = nil
        } catch {
            guard !Task.isCancelled, repository.origin == expectedOrigin else { return }
            threadsError = String(localized: "讨论加载失败，请重试。")
        }
    }

    private func loadReviewDiff(using forge: any ForgeClient) async throws -> (files: [FileDiff], head: String) {
        let head = try await forge.reviewHead(number: pullRequest.number, in: repository.root)
        let files = try await forge.pullRequestDiff(number: pullRequest.number, in: repository.root)
        guard try await forge.reviewHead(number: pullRequest.number, in: repository.root) == head else {
            throw ReviewDiscussionError.changedHead
        }
        return (files, head)
    }

    func reloadDiff() async {
        guard let forge = repository.forge else { return }
        let expectedOrigin = repository.origin
        isLoadingDiff = true
        defer { isLoadingDiff = false }
        do {
            let loaded = try await loadReviewDiff(using: forge)
            guard !Task.isCancelled, repository.origin == expectedOrigin else { return }
            diffFiles = loaded.files
            diffHead = loaded.head
            didFailDiff = false
            diffLoadError = nil
            selectFirstDiffFileIfNeeded()
            restoreCachedAIReview(for: diffFiles)
        } catch {
            guard !Task.isCancelled, repository.origin == expectedOrigin else { return }
            diffFiles = []
            didFailDiff = true
            diffLoadError = error.localizedDescription
        }
    }

    var canStartAIReview: Bool {
        appModel.canUseAIGeneration && !isLoadingDiff && !diffFiles.isEmpty
    }

    private func closePullRequest() async {
        guard let forge = repository.forge else { return }
        isWorking = true
        defer { isWorking = false }

        do {
            try await forge.close(number: current.number, in: repository.root)
        } catch {
            appModel.report(title: String(localized: "关闭请求失败"), error: error, repository: repository,
                            context: "PR #\(current.number) · \(current.url)")
            return
        }

        repository.removePullRequest(number: current.number)
        appModel.removeCachedAIReview(
            for: repository.reviewRoot,
            pullRequestNumber: current.number,
            requestURL: current.url
        )
        await repository.fetch()
    }

    private var labelRow: some View {
        HStack(spacing: 5) {
            ForEach(current.labels) { label in
                Text(label.name)
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(Color(hex: label.color)?.contrastingText ?? .primary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color(hex: label.color) ?? .gray, in: Capsule())
            }
        }
    }

    private var statsRow: some View {
        HStack(spacing: 14) {
            statItem(String(localized: "文件"), "\(current.changedFiles)", "doc.text")
            if current.additions > 0 || current.deletions > 0 {
                statItem(String(localized: "新增"), "+\(current.additions)", "plus", tint: .green)
                statItem(String(localized: "删除"), "−\(current.deletions)", "minus", tint: .red)
            }
            if let mergeable = current.mergeable {
                statItem(
                    String(localized: "Git 合并状态"),
                    mergeableLabel(mergeable),
                    "arrow.triangle.merge",
                    tint: mergeable.uppercased() == "CONFLICTING" ? .red : (mergeable.uppercased() == "MERGEABLE" ? .green : .secondary)
                )
            }
        }
    }

    private func statItem(_ title: String, _ value: String, _ icon: String, tint: Color = .secondary) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title)
                .font(ArvelloStyle.caption)
                .foregroundStyle(.tertiary)
            Label(value, systemImage: icon)
                .font(.system(size: 11.5, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(tint)
        }
    }

    private func mergeableLabel(_ value: String) -> String {
        switch value.uppercased() {
        case "MERGEABLE": String(localized: "无冲突")
        case "CONFLICTING": String(localized: "有冲突")
        // GitHub 是异步计算这个的，刚推完代码来看就是 UNKNOWN。
        // 显示「计算中」而不是「未知」，免得用户以为出错了。
        default: String(localized: "计算中")
        }
    }

    @ViewBuilder
    private func checksSection(_ checks: [StatusCheck]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("检查")
                .font(ArvelloStyle.sectionTitle)

            VStack(spacing: 0) {
                ForEach(Array(checks.prefix(40))) { check in
                    HStack(spacing: 8) {
                        Image(systemName: icon(for: check.outcome))
                            .font(.system(size: 11))
                            .foregroundStyle(tint(for: check.outcome))
                            .frame(width: 14)

                        Text(check.displayName)
                            .font(ArvelloStyle.body)
                            .lineLimit(1)
                            .truncationMode(.middle)

                        Spacer(minLength: 8)

                        if let link = check.link {
                            Button {
                                SystemActions.openInBrowser(link.absoluteString)
                            } label: {
                                Image(systemName: "arrow.up.forward.square")
                                    .font(ArvelloStyle.caption)
                            }
                            .buttonStyle(.borderless)
                            .foregroundStyle(.tertiary)
                            .help("在浏览器查看检查结果")
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)

                    if check.id != checks.prefix(40).last?.id {
                        Divider().padding(.leading, 32)
                    }
                }
            }
            .background(ArvelloStyle.secondarySurface, in: RoundedRectangle(cornerRadius: ArvelloStyle.radius))

            if checks.count > 40 {
                Text("还有 \(checks.count - 40) 项未显示，在浏览器里查看完整列表。")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
            }
        }
    }

    @ViewBuilder
    private var bodySection: some View {
        if let body = current.body, !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text("描述").font(ArvelloStyle.sectionTitle)

                ReviewMarkdownView(text: body)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .font(ArvelloStyle.body)
            }
        }
    }

    private func icon(for outcome: StatusCheck.Outcome) -> String {
        switch outcome {
        case .success: "checkmark.circle.fill"
        case .failure: "xmark.circle.fill"
        case .pending: "clock.fill"
        case .skipped: "minus.circle"
        }
    }

    func tint(for outcome: StatusCheck.Outcome) -> Color {
        switch outcome {
        case .success: .green
        case .failure: .red
        case .pending: .orange
        case .skipped: .secondary
        }
    }

    private var statusTint: Color {
        switch current.status {
        case .open: .green
        case .draft: .gray
        case .merged: .purple
        case .closed: .red
        }
    }

    private var checksTint: Color {
        switch current.checks {
        case .passing: .green
        case .failing: .red
        case .running: .orange
        case .none: .secondary
        }
    }
}
