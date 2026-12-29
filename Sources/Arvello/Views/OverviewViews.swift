import SwiftUI

struct WorkspaceView: View {
    @Environment(AppModel.self) private var app
    @State private var filter = WorkspaceFilter()
    private var store: WorkspaceAggregationService { app.workspace }
    private var projects: [WorkspaceItem] {
        var seen = Set<String>()
        return store.items.filter { seen.insert($0.projectKey).inserted }.sorted { $0.repositoryName < $1.repositoryName }
    }
    private var refreshKey: String {
        "\(app.navigation.page == .workspace):\(app.overviewReady):\(app.navigation.autoRefresh):" +
            app.allRepositories.map { "\($0.id.identityKey):\($0.origin?.hostWithPort ?? ""):\($0.origin?.path ?? ""):\($0.forge?.kind.rawValue ?? "")" }.joined(separator: "|")
    }

    private var emptyDescription: String {
        if app.allRepositories.isEmpty { return String(localized: "打开本机或服务器仓库后，Arvello 会复用已配置的托管平台。") }
        if filter.inbox && store.openPullRequestCount > 0 {
            return String(localized: "全部项目共有 \(store.openPullRequestCount) 个开放 PR / MR；当前筛选下没有明确需要你处理的事项。可切换到 All Activity 查看开放请求。")
        }
        return String(localized: "调整筛选或刷新数据。个人归属无法确认的动态只会出现在 All Activity。")
    }

    var body: some View {
        let visible = filter.visible(in: store.items)
        VStack(alignment: .leading, spacing: 0) {
            OverviewHeader(title: "Workspace", subtitle: String(localized: "\(store.openPullRequestCount) 个开放 PR / MR · \(store.inboxCount) 个需我处理的事项"),
                           refreshing: store.isRefreshing, lastRefresh: store.lastRefresh, cached: store.isCached) {
                Task { await store.refresh(in: app) }
            }
            HStack(spacing: ArvelloStyle.Space.section) {
                ForEach(WorkspaceFocus.allCases, id: \.self) { focus in
                    Button { filter.show(focus) } label: {
                        OverviewMetric(title: focus.label, value: store.counts[focus, default: 0])
                            .foregroundStyle(filter.focus == focus ? Color.accentColor : .primary)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .modifier(ArvelloRowHover())
                    .help("查看所有项目的「\(focus.label)」，清除其他筛选")
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, ArvelloStyle.Space.section).padding(.bottom, ArvelloStyle.Space.lg)
            Divider()
            HStack {
                Picker("工作台视图", selection: $filter.inbox) {
                    Text("Inbox").tag(true)
                    Text("All Activity").tag(false)
                }.labelsHidden().pickerStyle(.segmented).frame(width: 230)
                Spacer()
                if filter.hasFilters {
                    if let focus = filter.focus { Text(focus.label).foregroundStyle(.tint) }
                    Button("清除筛选") { filter = WorkspaceFilter(inbox: filter.inbox) }
                        .buttonStyle(.link)
                }
                Toggle("与我相关", isOn: $filter.relatedOnly).toggleStyle(.checkbox)
            }.padding(.horizontal, ArvelloStyle.Space.section).padding(.vertical, ArvelloStyle.Space.md)
            HStack {
                Picker("项目", selection: $filter.project) {
                    Text("全部项目").tag("")
                    ForEach(projects) { Text("\($0.repositoryName) · \($0.projectKey)").tag($0.projectKey) }
                }.frame(maxWidth: 260)
                Picker("类型", selection: $filter.type) {
                    Text("全部类型").tag("")
                    Text("PR / MR").tag(WorkspaceItem.Kind.pullRequest.rawValue)
                    Text("CI").tag(WorkspaceItem.Kind.ci.rawValue)
                    Text("Conflict").tag(WorkspaceItem.Kind.conflict.rawValue)
                }.frame(width: 145)
                Picker("状态", selection: $filter.state) {
                    Text("全部状态").tag("")
                    ForEach([String(localized: "开放 / 草稿"), String(localized: "开放"), String(localized: "草稿"), String(localized: "已合并"), String(localized: "已关闭"), String(localized: "等待中"), String(localized: "运行中"), String(localized: "已通过"), String(localized: "已失败"), String(localized: "已取消"), String(localized: "待评审"), String(localized: "要求修改"), String(localized: "Git 冲突")], id: \.self) { Text($0).tag($0) }
                }.frame(width: 145)
                Spacer(minLength: 0)
            }.labelsHidden().padding(.horizontal, ArvelloStyle.Space.section).padding(.bottom, ArvelloStyle.Space.md)
            Text(filter.inbox ? String(localized: "只显示明确指定给我的评审、我的 PR 冲突 / 检查失败 / 要求修改。团队评审及流水线个人归属无法确认时不推断。") : String(localized: "当前状态快照：开放请求及最近最多 50 条历史请求、50 条流水线；时间来自平台更新或创建时间，并非完整事件历史。"))
                .font(ArvelloStyle.caption).foregroundStyle(.secondary)
                .padding(.horizontal, ArvelloStyle.Space.section).padding(.bottom, ArvelloStyle.Space.md)
            OverviewIssues(issues: store.issues)
            Divider()
            if visible.isEmpty {
                if store.isRefreshing && store.items.isEmpty {
                    ArvelloLoadingState(title: String(localized: "正在同步各项目…"))
                } else {
                    ArvelloEmptyState(title: filter.inbox ? String(localized: "没有符合条件的待办") : String(localized: "没有符合条件的活动"), systemImage: filter.inbox ? "tray" : "clock",
                                    description: emptyDescription) {
                        if filter.inbox && store.openPullRequestCount > 0 {
                            Button("查看全部开放 PR / MR") { filter.show(.open) }
                        }
                    }
                }
            } else {
                List(visible) { item in
                    Button { Task { await app.openWorkspaceItem(item) } } label: { WorkspaceRow(item: item) }
                        .buttonStyle(.plain).modifier(ArvelloRowHover())
                        .listRowSeparator(.visible)
                }.listStyle(.inset)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ArvelloStyle.content)
        .task(id: refreshKey) {
            guard app.navigation.page == .workspace, app.overviewReady else { return }
            // 新任务等取消中的旧刷新退出，避免来源变化时漏掉首次同步。
            while store.isRefreshing && !Task.isCancelled { try? await Task.sleep(for: .milliseconds(100)) }
            guard !Task.isCancelled else { return }
            await store.refresh(in: app, ifNeeded: true)
            while app.navigation.autoRefresh && !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(300)) } catch { return }
                await store.refresh(in: app)
            }
        }
    }
}

private struct WorkspaceRow: View {
    let item: WorkspaceItem

    private var statusTint: Color {
        if let pr = item.pullRequest {
            switch pr.status {
            case .open: return .green
            case .draft: return .secondary
            case .merged: return .purple
            case .closed: return .red
            }
        }
        if let pipeline = item.pipeline { return pipeline.status.tint }
        if item.kind == .conflict { return .red }
        return .secondary
    }

    private var statusSystemImage: String? {
        if let pr = item.pullRequest { return pr.status.systemImage }
        if let pipeline = item.pipeline { return pipeline.status.systemImage }
        if item.kind == .conflict { return "exclamationmark.triangle.fill" }
        return nil
    }

    private var leadingIcon: some View {
        Group {
            if item.kind == .conflict {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
            } else if let pipeline = item.pipeline {
                if pipeline.status == .running {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: pipeline.status.systemImage)
                        .foregroundStyle(pipeline.status.tint)
                }
            } else if let pr = item.pullRequest {
                Image(systemName: pr.status.systemImage)
                    .foregroundStyle(statusTint)
            } else {
                Image(systemName: "tray")
                    .foregroundStyle(.secondary)
            }
        }
        .font(.system(size: 13, weight: .medium))
        .frame(width: 18, height: 18)
        .padding(.top, 2)
    }

    private func reviewTint(_ state: PullRequest.ReviewState) -> Color {
        switch state {
        case .approved: return .green
        case .changesRequested: return .orange
        case .pending: return .orange
        case .none: return .secondary
        }
    }

    @ViewBuilder
    private var badgesView: some View {
        if let pr = item.pullRequest {
            let hasBadges = (pr.mergeable == "CONFLICTING" && pr.isActive)
                || (pr.checks.label != nil)
                || (pr.review.label != nil)
                || item.inboxReasons.contains(WorkspaceFocus.review.rawValue)

            if hasBadges {
                HStack(spacing: 5) {
                    if pr.mergeable == "CONFLICTING" && pr.isActive {
                        Badge(text: String(localized: "存在冲突"), systemImage: "exclamationmark.triangle.fill", tint: .red)
                    }
                    if let checks = pr.checks.label, let icon = pr.checks.systemImage {
                        Badge(text: checks, systemImage: icon, tint: pr.checks.tint)
                    }
                    if let review = pr.review.label, let icon = pr.review.systemImage {
                        Badge(text: review, systemImage: icon, tint: reviewTint(pr.review))
                    }
                    if item.inboxReasons.contains(WorkspaceFocus.review.rawValue) {
                        Badge(text: String(localized: "请求我评审"), systemImage: "person.crop.circle.badge.exclamationmark", tint: .orange)
                    }
                }
                .padding(.top, 1)
            }
        }
    }

    private var trailingInfo: some View {
        VStack(alignment: .trailing, spacing: ArvelloStyle.Space.xs) {
            Badge(text: item.statusLabel, systemImage: statusSystemImage, tint: statusTint)

            if let date = item.timestamp {
                Text("\(item.pipeline != nil && item.pipeline?.updatedAt == nil ? String(localized: "创建于") : String(localized: "更新于")) \(CIFormat.relative(date))")
                    .font(ArvelloStyle.caption)
                    .foregroundStyle(.tertiary)
                    .monospacedDigit()
                    .lineLimit(1)
                    .help("\(item.pipeline != nil && item.pipeline?.updatedAt == nil ? String(localized: "创建时间") : String(localized: "更新时间"))：\(date.formatted())")
            }
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: ArvelloStyle.Space.md) {
            leadingIcon

            VStack(alignment: .leading, spacing: ArvelloStyle.Space.xs) {
                HStack(alignment: .firstTextBaseline, spacing: ArvelloStyle.Space.xs) {
                    Text(item.repositoryName).font(ArvelloStyle.sectionTitle)
                    Text("·").font(ArvelloStyle.caption).foregroundStyle(.tertiary)
                    Text("\(item.provider.displayName) · \(item.objectLabel)").font(ArvelloStyle.caption).foregroundStyle(.secondary)
                }

                Text(item.title).font(ArvelloStyle.body.weight(.medium)).lineLimit(2)

                HStack(spacing: ArvelloStyle.Space.xs) {
                    Text(item.branch).lineLimit(1).truncationMode(.middle)
                    if let author = item.pullRequest?.author {
                        Text("·")
                        Text(author.login).lineLimit(1)
                    }
                }
                .font(ArvelloStyle.caption).foregroundStyle(.secondary)

                if item.isCached == true, let date = item.cacheTimestamp {
                    Text("缓存 · 同步于 \(CIFormat.relative(date))").font(ArvelloStyle.caption).foregroundStyle(.orange)
                }

                badgesView
            }

            Spacer(minLength: ArvelloStyle.Space.md)

            trailingInfo
        }
        .padding(.vertical, ArvelloStyle.Space.sm)
        .padding(.horizontal, ArvelloStyle.Space.md)
        .contentShape(Rectangle())
    }
}

struct DailyView: View {
    private enum Report { case daily, weekly }
    @State private var copiedReport: Report?
    @Environment(AppModel.self) private var app
    private var store: DailyViewModel { app.daily }
    private var today: Date { Calendar.current.startOfDay(for: Date()) }
    private var refreshKey: String {
        "\(app.navigation.page == .daily):\(app.overviewReady):\(app.navigation.autoRefresh):" + app.allRepositories.map { $0.id.identityKey }.joined(separator: "|") + app.navigation.authorEmails.joined(separator: "|")
    }
    private var projectSummary: String {
        store.projectSummary(on: store.selectedDate)
    }
    var body: some View {
        @Bindable var store = store
        VStack(alignment: .leading, spacing: 0) {
            OverviewHeader(title: "Daily", subtitle: today.formatted(date: .complete, time: .omitted),
                           refreshing: store.isRefreshing, lastRefresh: store.lastRefresh, cached: store.isCached) {
                Task { await store.refresh(in: app) }
            }
            HStack(spacing: ArvelloStyle.Space.section) {
                OverviewMetric(title: String(localized: "今日个人提交"), value: store.activity(on: today).count)
                OverviewMetric(title: String(localized: "今日活跃仓库"), value: store.activeRepositories(on: today))
                OverviewMetric(title: String(localized: "存在领先提交的仓库"), value: store.aheadRepositoryCount)
                Spacer()
            }.padding(.horizontal, ArvelloStyle.Space.section).padding(.bottom, ArvelloStyle.Space.lg)
            Text("按已确认的作者邮箱统计本机与服务器仓库，日期使用提交时间和本地时区。同步状态基于各副本已有的引用。")
                .font(ArvelloStyle.caption).foregroundStyle(.secondary)
                .padding(.horizontal, ArvelloStyle.Space.section).padding(.bottom, ArvelloStyle.Space.lg)
            Divider()
            HStack(spacing: ArvelloStyle.Space.sm) {
                ForEach(store.days, id: \.self) { day in
                    Button { store.selectedDate = day } label: {
                        VStack(spacing: 5) {
                            Text(day.formatted(.dateTime.weekday(.abbreviated).day())).font(ArvelloStyle.caption)
                            Text("\(store.activity(on: day).count)").font(ArvelloStyle.sectionTitle)
                            Text("\(store.activeRepositories(on: day)) 个仓库").font(ArvelloStyle.micro).foregroundStyle(.secondary)
                            RoundedRectangle(cornerRadius: 2)
                                .fill(Calendar.current.isDate(day, inSameDayAs: store.selectedDate) ? Color.accentColor : Color.secondary.opacity(0.3))
                                .frame(height: 3)
                        }.frame(maxWidth: .infinity).padding(8)
                            .background(Calendar.current.isDate(day, inSameDayAs: store.selectedDate) ? ArvelloStyle.selection : Color.clear,
                                        in: RoundedRectangle(cornerRadius: ArvelloStyle.smallRadius))
                            .contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityLabel("\(day.formatted(date: .complete, time: .omitted))，\(store.activity(on: day).count) 个提交")
                }
            }.padding(.horizontal, ArvelloStyle.Space.lg).padding(.vertical, ArvelloStyle.Space.md)
            OverviewIssues(issues: store.issues)
            HStack {
                Text(store.selectedDate.formatted(date: .long, time: .omitted)).font(ArvelloStyle.sectionTitle)
                Spacer()
                copyButtons
                SettingsLink { Label("个人身份", systemImage: "person.crop.circle") }.font(ArvelloStyle.caption)
            }.padding(.horizontal, ArvelloStyle.Space.section).padding(.vertical, ArvelloStyle.Space.sm)
            if !projectSummary.isEmpty {
                Text("活跃项目：\(projectSummary)").font(ArvelloStyle.caption).foregroundStyle(.secondary)
                    .lineLimit(1).help(projectSummary)
                    .padding(.horizontal, ArvelloStyle.Space.section).padding(.bottom, ArvelloStyle.Space.sm)
            }
            if app.navigation.authorEmails.isEmpty {
                ArvelloEmptyState(title: String(localized: "先确认你的 Git 身份"), systemImage: "person.crop.circle",
                                description: String(localized: "在设置中添加或确认用于个人记录的 Author Email。未确认前不会把其他开发者的提交计入 Daily。")) {
                    SettingsLink { Text("打开设置") }
                }
            } else if store.isRefreshing && store.commits.isEmpty {
                ArvelloLoadingState(title: String(localized: "正在读取开发记录…"))
            } else if store.activity(on: store.selectedDate).isEmpty {
                ArvelloEmptyState(title: String(localized: "这一天还没有个人提交"), systemImage: "book.closed", description: String(localized: "选择其他日期，或刷新本地 Git 记录。"))
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(store.activity(on: store.selectedDate)) { commit in
                            Button { Task { await app.openDailyCommit(commit) } } label: {
                                HStack(alignment: .top, spacing: ArvelloStyle.Space.lg) {
                                    Text(commit.date.formatted(date: .omitted, time: .shortened))
                                        .font(ArvelloStyle.caption).foregroundStyle(.secondary).frame(width: 55, alignment: .leading)
                                    VStack(alignment: .leading, spacing: ArvelloStyle.Space.xs) {
                                        Text(commit.subject).font(ArvelloStyle.body).lineLimit(2)
                                        HStack {
                                            Text(commit.repositoryName).font(ArvelloStyle.sectionTitle)
                                            Text(String(commit.hash.prefix(8))).monospaced()
                                            if let branch = commit.branch { Text("分支顶端：\(branch)").lineLimit(1).truncationMode(.middle) }
                                            Spacer()
                                            Text(commit.knownOnRemote ? String(localized: "本地远端引用已包含") : String(localized: "推送状态未确认"))
                                        }.font(ArvelloStyle.caption).foregroundStyle(.secondary)
                                    }
                                }.padding(.vertical, ArvelloStyle.Space.sm).contentShape(Rectangle())
                            }.buttonStyle(.plain).modifier(ArvelloRowHover())
                                .help("在项目历史中查看提交")
                            Divider()
                        }
                    }.padding(.horizontal, ArvelloStyle.Space.lg)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .id(store.selectedDate)
            }
            Divider()
            DisclosureGroup("分支与未推送状态 · \(store.aheadRepositoryCount) 个仓库存在领先提交") {
                ScrollView {
                    VStack(alignment: .leading, spacing: ArvelloStyle.Space.sm) {
                        ForEach(store.branches) { branch in
                            HStack {
                                Text(branch.repositoryName).font(ArvelloStyle.sectionTitle)
                                Text(branch.name).lineLimit(1).truncationMode(.middle)
                                Spacer()
                                Text(branch.label).foregroundStyle((branch.ahead ?? 0) > 0 ? Color.orange : Color.secondary)
                            }.font(ArvelloStyle.caption)
                        }
                        if store.branches.isEmpty { Text("没有本地分支信息。读取失败或无上游时，推送状态无法确认。").font(ArvelloStyle.caption).foregroundStyle(.secondary) }
                    }
                }.frame(maxHeight: 145)
            }.font(ArvelloStyle.metadata).padding(ArvelloStyle.Space.lg)
        }.frame(maxWidth: .infinity, maxHeight: .infinity).background(ArvelloStyle.content)
        .task(id: refreshKey) {
            guard app.navigation.page == .daily, app.overviewReady else { return }
            while store.isRefreshing && !Task.isCancelled { try? await Task.sleep(for: .milliseconds(100)) }
            guard !Task.isCancelled else { return }
            await store.refresh(in: app, ifNeeded: true)
            while app.navigation.autoRefresh && !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(300)) } catch { return }
                await store.refresh(in: app)
            }
        }
    }

    private var copyButtons: some View {
        HStack(spacing: ArvelloStyle.Space.sm) {
            Button {
                SystemActions.copyToPasteboard(DailyExportFormatter.formatDay(
                    date: store.selectedDate, commits: store.activity(on: store.selectedDate), branches: store.branches
                ))
                copiedReport = .daily
            } label: {
                Label(copiedReport == .daily ? String(localized: "已复制日报") : String(localized: "复制日报 Markdown"),
                      systemImage: copiedReport == .daily ? "checkmark" : "doc.on.doc")
            }
            Button {
                SystemActions.copyToPasteboard(DailyExportFormatter.formatWeekly(
                    endingOn: today, commits: store.commits, branches: store.branches
                ))
                copiedReport = .weekly
            } label: {
                Label(copiedReport == .weekly ? String(localized: "已复制周报") : String(localized: "复制周报 Markdown"),
                      systemImage: copiedReport == .weekly ? "checkmark" : "doc.on.doc")
            }
        }
        .controlSize(.small)
        .onChange(of: store.selectedDate) { _, _ in copiedReport = nil }
        .task(id: copiedReport) {
            guard copiedReport != nil else { return }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            copiedReport = nil
        }
    }
}

private struct OverviewHeader: View {
    var title: String
    var subtitle: String
    var refreshing: Bool
    var lastRefresh: Date?
    var cached: Bool
    var refresh: () -> Void
    var body: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: ArvelloStyle.Space.xs) {
                Text(title).font(ArvelloStyle.title)
                Text(subtitle).font(ArvelloStyle.metadata).foregroundStyle(.secondary)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: ArvelloStyle.Space.xs) {
                if let lastRefresh { Text("\(cached ? String(localized: "最近尝试") : String(localized: "最近同步")) \(CIFormat.relative(lastRefresh))") }
                if cached { Text("部分数据为缓存，可能已过期").foregroundStyle(.orange) }
            }.font(ArvelloStyle.caption).foregroundStyle(.secondary)
            if refreshing { ProgressView().controlSize(.small) }
            Button(action: refresh) { Label("刷新", systemImage: "arrow.clockwise") }.disabled(refreshing)
        }.padding(ArvelloStyle.Space.section)
    }
}

private struct OverviewMetric: View {
    var title: String
    var value: Int
    var body: some View {
        VStack(alignment: .leading, spacing: ArvelloStyle.Space.xs) {
            Text("\(value)").font(ArvelloStyle.title).monospacedDigit()
            Text(title).font(ArvelloStyle.caption).foregroundStyle(.secondary)
        }
    }
}

private struct OverviewIssues: View {
    let issues: [OverviewIssue]
    var body: some View {
        if !issues.isEmpty {
            DisclosureGroup("\(issues.count) 项同步提示 · 其他项目仍可使用") {
                ScrollView {
                    VStack(alignment: .leading, spacing: ArvelloStyle.Space.sm) {
                        ForEach(issues) { Text("\($0.source)：\($0.message)").textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                    }
                }.frame(maxHeight: 110)
            }.font(ArvelloStyle.caption).foregroundStyle(.orange)
                .padding(.horizontal, ArvelloStyle.Space.section).padding(.bottom, ArvelloStyle.Space.md)
        }
    }
}

private extension PullRequest.CheckRollup {
    var tint: Color {
        switch self {
        case .failing: .red
        case .passing: .green
        case .running, .none: .secondary
        }
    }
}
