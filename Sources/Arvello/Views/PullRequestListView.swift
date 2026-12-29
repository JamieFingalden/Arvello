import AppKit
import SwiftUI

struct PullRequestListView: View {
    @Environment(AppModel.self) private var appModel
    @Environment(\.controlActiveState) private var controlActiveState
    @Environment(\.repositoryPageActive) private var pageActive
    @Bindable var repository: RepositoryModel
    /// 进入时默认选中的编号。深链接（从别处跳到某个具体请求）和离屏渲染都要用它 ——
    /// 选中状态是视图内部的 @State，外面没有别的办法预置。
    var initialSelection: Int?
    var initialMode: WorkspaceMode? = nil
    var previewHoverNumber: Int? = nil
    var projectTab: Binding<ProjectHomeTab>? = nil
    enum WorkspaceMode {
        case list
        case review
    }

    @State private var mode: WorkspaceMode = .list
    @State private var selection: Int?
    @State private var searchText = ""
    @State private var attemptedRestore = false
    @State private var routedRequest: PullRequest?
    @State private var mergeTarget: PullRequest?
    @State private var isDetecting = false
    @FocusState private var searchFocused: Bool

    var body: some View {
        // 平台都认不出来时，整块换成「怎么接进来」的指引 ——
        // 这时候列表和详情都没有内容可显示，留着两栏只是浪费地方。
        if let setup = repository.forgeSetup {
            VStack(spacing: 0) {
                projectNavigation
                ForgeSetupView(repository: repository, setup: setup)
            }
        } else {
            workspaceBody
        }
    }

    @ViewBuilder
    private var projectNavigation: some View {
        if let projectTab {
            HStack {
                ProjectHomeNavigation(repository: repository, selection: projectTab)
                Spacer()
            }
            .padding(.horizontal, ArvelloStyle.Space.lg)
            .frame(height: ArvelloStyle.toolbarHeight)
            .background(.bar)
            Divider()
        }
    }

    @ViewBuilder
    private var workspaceBody: some View {
        VStack(spacing: 0) {
            if let message = repository.pullRequestUnavailableReason {
                projectNavigation
                ArvelloEmptyState(title: String(localized: "\(repository.reviewTerm)不可用"),
                                systemImage: "exclamationmark.triangle", description: message,
                                isError: true) {
                    Button("重新检测") {
                        Task {
                            isDetecting = true
                            await appModel.redetectForges()
                            isDetecting = false
                        }
                    }
                    .disabled(isDetecting || repository.isRefreshingPullRequests)
                }
            } else if repository.listPullRequests.isEmpty && routedRequest == nil {
                listHeader
                Divider()
                listStateView
            } else {
                switch mode {
                case .list:
                    listView
                case .review:
                    if let selection, let pullRequest = repository.listPullRequests.first(where: { $0.number == selection }) ?? routedRequest.flatMap({ $0.number == selection ? $0 : nil }) {
                        PullRequestDetailView(
                            repository: repository,
                            pullRequest: pullRequest,
                            existingWorktree: worktree(for: pullRequest),
                            onMerge: { mergeTarget = pullRequest },
                            onBackToList: {
                                appModel.navigation.lastReview(in: repository).save(nil)
                                withAnimation(.easeInOut(duration: 0.15)) {
                                    mode = .list
                                    routedRequest = nil
                                }
                            },
                            canGoPrevious: canGoPreviousPR,
                            canGoNext: canGoNextPR,
                            onPreviousPR: { goToPreviousPR() },
                            onNextPR: { goToNextPR() }
                        )
                        .id(pullRequest.number)
                    } else {
                        listView
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ArvelloStyle.content)
        .task(id: pageActive) {
            guard pageActive else { return }
            if selection == nil, let initialSelection {
                selection = initialSelection
                mode = initialMode ?? .review
            }
            await repository.refreshPullRequests(ifNeeded: true)
            guard !Task.isCancelled, !attemptedRestore, repository.hasLoadedPullRequests else { return }
            attemptedRestore = true
            if selection == nil, searchText.isEmpty, initialMode == nil,
               let url = appModel.navigation.lastReview(in: repository).read(),
               let request = repository.listPullRequests.first(where: { $0.url == url }) {
                selection = request.number
                mode = .review
            }
        }
        .onChange(of: appModel.navigation.route?.id, initial: true) { _, _ in
            guard let route = appModel.navigation.route, route.matches(repository), let pr = route.pullRequest else { return }
            routedRequest = pr
            selection = pr.number
            mode = .review
        }
        .sheet(item: $mergeTarget) { pullRequest in
            MergePullRequestSheet(repository: repository, pullRequest: pullRequest)
        }
    }

    private var currentIndex: Int? {
        guard let selection else { return nil }
        return filtered.firstIndex(where: { $0.number == selection })
    }

    private var canGoPreviousPR: Bool {
        guard let idx = currentIndex else { return false }
        return idx > 0
    }

    private var canGoNextPR: Bool {
        guard let idx = currentIndex else { return false }
        return idx < filtered.count - 1
    }

    private func goToPreviousPR() {
        guard let idx = currentIndex, idx > 0 else { return }
        selection = filtered[idx - 1].number
    }

    private func goToNextPR() {
        guard let idx = currentIndex, idx < filtered.count - 1 else { return }
        selection = filtered[idx + 1].number
    }

    // MARK: - 列表

    @ViewBuilder
    private var listStateView: some View {
        if repository.isRefreshingPullRequests {
            ArvelloLoadingState(title: String(localized: "正在加载\(repository.reviewTerm)…"))
        } else if let error = repository.pullRequestLoadError {
            ArvelloEmptyState(title: String(localized: "\(repository.reviewTerm)加载失败"),
                            systemImage: "exclamationmark.triangle", description: error, isError: true) {
                Button("重试") { Task { await repository.refreshPullRequests() } }
            }
        } else if !repository.hasLoadedPullRequests {
            ArvelloLoadingState(title: String(localized: "正在加载\(repository.reviewTerm)…"))
        } else {
            ArvelloEmptyState(title: emptyTitle,
                            systemImage: repository.listState == .merged ? "arrow.triangle.merge" : "arrow.triangle.pull",
                            description: repository.listState == .all
                                ? String(localized: "当前仓库暂无\(repository.reviewTerm)。")
                                : String(localized: "当前「\(repository.listState.label)」筛选下没有\(repository.reviewTerm)，可切换到「全部」查看其他状态。")) {
                if repository.listState != .all {
                    Button("查看全部") {
                        selection = nil
                        Task { await repository.setPullRequestListState(.all) }
                    }
                }
            }
        }
    }

    private var emptyTitle: String {
        repository.listState == .all ? String(localized: "没有\(repository.reviewTerm)") : String(localized: "没有\(repository.listState.label)的\(repository.reviewTerm)")
    }

    private var listView: some View {
        VStack(spacing: 0) {
            listHeader
            Divider()
            if filtered.isEmpty {
                ArvelloEmptyState(title: String(localized: "没有匹配的请求"), systemImage: "magnifyingglass",
                                description: String(localized: "尝试其他标题、分支、作者或请求编号。")) {
                    Button("清除搜索") { searchText = "" }
                }
            } else {
                List {
                    ForEach(filtered) { pullRequest in
                        PullRequestRow(
                            pullRequest: pullRequest,
                            worktree: worktree(for: pullRequest),
                            isSelected: selection == pullRequest.number,
                            isAIReviewing: appModel.isAIReviewing(
                                for: repository.reviewRoot, pullRequestNumber: pullRequest.number
                            ),
                            aiVerdict: appModel.cachedAIReview(
                                for: repository.reviewRoot, pullRequestNumber: pullRequest.number
                            )?.review.verdict,
                            isHoveredForPreview: pullRequest.number == previewHoverNumber
                        )
                        .tag(pullRequest.number)
                        .simultaneousGesture(TapGesture().onEnded {
                            selection = pullRequest.number
                            withAnimation(.easeInOut(duration: 0.15)) {
                                mode = .review
                            }
                        })
                        .listRowInsets(EdgeInsets(top: 2, leading: ArvelloStyle.Space.sm, bottom: 2, trailing: ArvelloStyle.Space.sm))
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                        .contextMenu { menu(for: pullRequest) }
                    }
                }
                .listStyle(.inset)
                .accessibilityLabel(repository.reviewTerm)
            }
        }
    }

    private var listHeader: some View {
        HStack(spacing: ArvelloStyle.Space.sm) {
            if let projectTab {
                ProjectHomeNavigation(repository: repository, selection: projectTab)
            } else {
                Text(repository.reviewTerm).font(ArvelloStyle.sectionTitle)
            }

            if !filtered.isEmpty {
                Badge(text: "\(filtered.count)", tint: .secondary)
                    .help("当前搜索结果数量；平台列表最多加载 50 条")
            }

            Spacer(minLength: ArvelloStyle.Space.sm)

            HStack(spacing: ArvelloStyle.Space.compact) {
                Image(systemName: "magnifyingglass").font(.system(size: 12)).foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                TextField("搜索标题、分支、作者或编号…", text: $searchText)
                    .textFieldStyle(.plain)
                    .font(ArvelloStyle.metadata)
                    .focused($searchFocused)
                if !searchText.isEmpty {
                    Button {
                        searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, ArvelloStyle.Space.sm)
            .frame(minWidth: 120, maxWidth: 220)
            .frame(height: ArvelloStyle.toolHitArea)
            .background(ArvelloStyle.secondarySurface, in: RoundedRectangle(cornerRadius: ArvelloStyle.smallRadius))
            .overlay {
                RoundedRectangle(cornerRadius: ArvelloStyle.smallRadius)
                    .stroke(searchFocused && controlActiveState != .inactive ? Color(nsColor: .keyboardFocusIndicatorColor)
                            : Color(nsColor: .separatorColor).opacity(0.5),
                            lineWidth: searchFocused && controlActiveState != .inactive ? 2 : 0.5)
            }
            .help("按标题、分支、作者或编号搜索")

            Picker("状态筛选", selection: listStateBinding) {
                ForEach(PullRequestListState.allCases) { state in
                    Text(state.label).tag(state)
                }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .controlSize(.regular)
            .fixedSize()
            .help("按状态筛选：开放、已合并、已关闭或全部")

            if let error = repository.pullRequestLoadError, !repository.listPullRequests.isEmpty {
                Image(systemName: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                    .help("刷新失败，保留上次结果：\(error)")
                    .accessibilityLabel("刷新失败，显示上次结果")
            }
            if repository.isRefreshingPullRequests {
                ProgressView().controlSize(.mini)
                    .frame(width: ArvelloStyle.toolHitArea, height: ArvelloStyle.toolHitArea)
            } else {
                Button {
                    Task { await repository.refreshPullRequests() }
                } label: {
                    Label("刷新", systemImage: "arrow.clockwise").labelStyle(.iconOnly)
                        .font(ArvelloStyle.toolIcon)
                        .frame(width: ArvelloStyle.toolHitArea, height: ArvelloStyle.toolHitArea)
                }
                .buttonStyle(.borderless)
                .modifier(ArvelloRowHover())
                .tint(.secondary)
                .help("重新加载 PR 列表")
            }
        }
        .controlSize(.small)
        .padding(.horizontal, ArvelloStyle.Space.lg)
        .frame(height: ArvelloStyle.toolbarHeight)
        .background(.bar)
    }

    private var filtered: [PullRequest] {
        let query = searchText.trimmingCharacters(in: .whitespaces).lowercased()
        guard !query.isEmpty else { return repository.listPullRequests }
        return repository.listPullRequests.filter { pullRequest in
            pullRequest.title.lowercased().contains(query)
                || pullRequest.headRefName.lowercased().contains(query)
                || (pullRequest.author?.login.lowercased().contains(query) ?? false)
                || String(pullRequest.number).contains(query)
        }
    }

    private func worktree(for pullRequest: PullRequest) -> Worktree? {
        let candidates = [pullRequest.headRefName, "pr-\(pullRequest.number)"]
        return repository.worktrees.first { worktree in
            guard let branch = worktree.branch else { return false }
            return candidates.contains(branch)
        }
    }

    @ViewBuilder
    private func menu(for pullRequest: PullRequest) -> some View {
        PullRequestCheckoutControl(repository: repository, request: pullRequest, existing: worktree(for: pullRequest))
        Button("在浏览器打开") { SystemActions.openInBrowser(pullRequest.url) }
        Divider()
        Button("复制链接") { SystemActions.copyToPasteboard(pullRequest.url) }
        Button("复制分支名") { SystemActions.copyToPasteboard(pullRequest.headRefName) }
    }

    private var listStateBinding: Binding<PullRequestListState> {
        Binding(
            get: { repository.listState },
            set: { newState in
                guard newState != repository.listState else { return }
                selection = nil
                Task { await repository.setPullRequestListState(newState) }
            }
        )
    }
}

// MARK: - PR 行

private struct PullRequestRow: View {
    let pullRequest: PullRequest
    let worktree: Worktree?
    let isSelected: Bool
    let isAIReviewing: Bool
    let aiVerdict: PullRequestAIReview.Verdict?
    var isHoveredForPreview: Bool = false

    @Environment(\.controlActiveState) private var controlActiveState
    @Environment(\.colorSchemeContrast) private var colorContrast
    @State private var isHovering = false

    private var effectiveHover: Bool {
        isHovering || isHoveredForPreview
    }

    var body: some View {
        HStack(alignment: .top, spacing: ArvelloStyle.Space.sm) {
            Image(systemName: pullRequest.status.systemImage)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(statusTint)
                .frame(width: 16, height: 18)
                .help(pullRequest.status.label)

            VStack(alignment: .leading, spacing: ArvelloStyle.Space.xs) {
                HStack(alignment: .firstTextBaseline, spacing: ArvelloStyle.Space.xs) {
                    Text(pullRequest.title)
                        .font(ArvelloStyle.body.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .truncationMode(.tail)
                        .help(pullRequest.title)

                    Spacer(minLength: ArvelloStyle.Space.xs)

                    Text(RelativeDate.format(pullRequest.updatedAt))
                        .font(ArvelloStyle.caption)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .help("更新时间：\(pullRequest.updatedAt.formatted())")
                }

                HStack(spacing: ArvelloStyle.Space.sm) {
                    Text(pullRequest.displayNumber).monospacedDigit()
                    if let author = pullRequest.author {
                        Text(author.displayName).lineLimit(1)
                    }
                    Text("·")
                    Text("\(pullRequest.headRefName) → \(pullRequest.baseRefName)")
                        .font(.system(size: 11, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help("\(pullRequest.headRefName) → \(pullRequest.baseRefName)")
                }
                .font(ArvelloStyle.caption)
                .foregroundStyle(.secondary)

                HStack(spacing: 5) {
                    if pullRequest.status != .open {
                        MiniBadge(text: pullRequest.status.label, systemImage: pullRequest.status.systemImage, tint: statusTint)
                    }

                    if pullRequest.isActive {
                        if pullRequest.mergeable?.uppercased() == "CONFLICTING" {
                            MiniBadge(text: String(localized: "存在冲突"), systemImage: "exclamationmark.triangle.fill", tint: .red)
                        }

                        switch pullRequest.review {
                        case .approved:
                            MiniBadge(text: String(localized: "已批准"), systemImage: "checkmark.seal.fill", tint: .green)
                        case .changesRequested:
                            MiniBadge(text: String(localized: "要求修改"), systemImage: "exclamationmark.bubble.fill", tint: .orange)
                        case .pending:
                            MiniBadge(text: String(localized: "待评审"), systemImage: "clock.fill", tint: .orange)
                        case .none:
                            if pullRequest.viewerHasApproved {
                                MiniBadge(text: String(localized: "已批准"), systemImage: "checkmark.seal.fill", tint: .green)
                            } else if !isAIReviewing && aiVerdict == nil {
                                MiniBadge(text: String(localized: "未评审"), systemImage: "eye", tint: .secondary)
                            }
                        }

                        if isAIReviewing {
                            MiniBadge(text: String(localized: "AI 审查中"), systemImage: "sparkles", tint: .purple)
                        } else if let aiVerdict {
                            MiniBadge(
                                text: aiVerdictLabel(aiVerdict),
                                systemImage: "sparkles",
                                tint: aiVerdictTint(aiVerdict)
                            )
                        }
                    }

                    if let checks = pullRequest.checks.label, let icon = pullRequest.checks.systemImage {
                        MiniBadge(text: checks, systemImage: icon, tint: checksTint)
                    }
                    if worktree != nil {
                        MiniBadge(text: String(localized: "已检出"), systemImage: "leaf.fill", tint: .teal)
                    }
                    if pullRequest.isCrossRepository {
                        MiniBadge(text: "fork", systemImage: "tuningfork", tint: .indigo)
                    }
                }
                .padding(.top, 2)
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, ArvelloStyle.Space.md)
        .padding(.vertical, ArvelloStyle.Space.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .background(rowBackground)
        .contentShape(RoundedRectangle(cornerRadius: ArvelloStyle.radius, style: .continuous))
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.12)) {
                isHovering = hovering
            }
        }
    }

    @ViewBuilder
    private var rowBackground: some View {
        ZStack(alignment: .leading) {
            RoundedRectangle(cornerRadius: ArvelloStyle.radius, style: .continuous)
                .fill(backgroundColor)

            if isSelected {
                RoundedRectangle(cornerRadius: ArvelloStyle.radius, style: .continuous)
                    .stroke(selectionBorderColor, lineWidth: 1)

                Capsule()
                    .fill(accentIndicatorColor)
                    .frame(width: 3)
                    .padding(.vertical, 8)
                    .padding(.leading, 2)
            } else if effectiveHover {
                RoundedRectangle(cornerRadius: ArvelloStyle.radius, style: .continuous)
                    .stroke(Color.primary.opacity(0.06), lineWidth: 0.5)
            }
        }
    }

    private var backgroundColor: Color {
        if isSelected {
            if controlActiveState == .inactive {
                return ArvelloStyle.inactiveSelection
            }
            return effectiveHover
                ? Color.accentColor.opacity(colorContrast == .increased ? 0.28 : 0.16)
                : Color.accentColor.opacity(colorContrast == .increased ? 0.22 : 0.11)
        } else if effectiveHover {
            return Color.primary.opacity(0.045)
        } else {
            return .clear
        }
    }

    private var selectionBorderColor: Color {
        if controlActiveState == .inactive {
            return Color.primary.opacity(0.08)
        }
        return Color.accentColor.opacity(colorContrast == .increased ? 0.45 : 0.22)
    }

    private var accentIndicatorColor: Color {
        if controlActiveState == .inactive {
            return Color.secondary.opacity(0.4)
        }
        return Color.accentColor
    }

    private var statusTint: Color {
        switch pullRequest.status {
        case .open: .green
        case .draft: .gray
        case .merged: .purple
        case .closed: .red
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

    private func aiVerdictLabel(_ verdict: PullRequestAIReview.Verdict) -> String {
        switch verdict {
        case .ready: String(localized: "AI 审核通过")
        case .needsChanges: String(localized: "AI 建议修改")
        case .uncertain: String(localized: "AI 无法判断")
        }
    }

    private func aiVerdictTint(_ verdict: PullRequestAIReview.Verdict) -> Color {
        switch verdict {
        case .ready: .green
        case .needsChanges: .red
        case .uncertain: .orange
        }
    }
}

struct MiniBadge: View {
    let text: String
    let systemImage: String
    let tint: Color

    var body: some View {
        Badge(text: text, systemImage: systemImage, tint: tint)
    }
}
