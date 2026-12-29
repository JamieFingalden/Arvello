import SwiftUI

// MARK: - 治理筛选逻辑（纯函数，供视图与单元测试共用）

enum WorktreeLifecycleFilter: String, CaseIterable, Identifiable, Sendable {
    case all
    case reclaimable
    case safeToReclaim
    case merged
    case prClosed
    case stale
    case orphaned
    case locked
    case archived
    case prepareFailed

    var id: String { rawValue }

    var label: String {
        switch self {
        case .all: String(localized: "全部")
        case .reclaimable: String(localized: "可回收")
        case .safeToReclaim: String(localized: "可安全回收")
        case .merged: String(localized: "已合并")
        case .prClosed: String(localized: "PR 已关闭")
        case .stale: String(localized: "长期未活跃")
        case .orphaned: String(localized: "失效孤儿")
        case .locked: String(localized: "已锁定")
        case .archived: String(localized: "已归档")
        case .prepareFailed: String(localized: "准备失败")
        }
    }

    static func matches(
        _ snapshot: WorktreeLifecycleSnapshot,
        filter: WorktreeLifecycleFilter,
        searchText: String
    ) -> Bool {
        let passesFilter: Bool = switch filter {
        case .all: true
        case .reclaimable: snapshot.reclaimability.isReclaimable
        case .safeToReclaim: snapshot.isSafeToReclaim
        case .merged: snapshot.phase == .merged
        case .prClosed: snapshot.phase == .prClosed
        case .stale: snapshot.phase == .stale
        case .orphaned: snapshot.phase == .orphaned
        case .locked: snapshot.phase == .locked || snapshot.worktree.isLocked
        case .archived: snapshot.isArchived
        case .prepareFailed: snapshot.phase == .prepareFailed
        }
        guard passesFilter else { return false }

        let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return true }

        let fields: [String] = [
            snapshot.worktree.name,
            snapshot.worktree.branch ?? "",
            snapshot.worktree.path.path,
            snapshot.metadata.note ?? "",
            snapshot.worktree.lockReason ?? "",
            snapshot.phase.label,
            snapshot.linkedPullRequest.map { "#\($0.number) \($0.title)" } ?? ""
        ]
        return fields.contains { $0.lowercased().contains(trimmed) }
    }

    /// 过滤并按治理优先级排序：失效孤儿 / 准备失败 / 已合并 / PR 关闭 / 过期 / 活跃 / 就绪 / 锁定 / 归档；同优先级下按最近活跃时间倒序。
    static func filterAndSort(
        _ snapshots: [WorktreeLifecycleSnapshot],
        filter: WorktreeLifecycleFilter,
        searchText: String
    ) -> [WorktreeLifecycleSnapshot] {
        snapshots
            .filter { matches($0, filter: filter, searchText: searchText) }
            .sorted { lhs, rhs in
                if lhs.worktree.isPrimary != rhs.worktree.isPrimary {
                    return lhs.worktree.isPrimary
                }
                let lp = sortPriority(lhs.phase)
                let rp = sortPriority(rhs.phase)
                if lp != rp { return lp < rp }
                if lhs.isSafeToReclaim != rhs.isSafeToReclaim {
                    return lhs.isSafeToReclaim
                }
                let lDate = lhs.lastActivityAt ?? .distantPast
                let rDate = rhs.lastActivityAt ?? .distantPast
                if lDate != rDate { return lDate > rDate }
                return lhs.worktree.name.localizedStandardCompare(rhs.worktree.name) == .orderedAscending
            }
    }

    private static func sortPriority(_ phase: WorktreeLifecyclePhase) -> Int {
        switch phase {
        case .orphaned: 0
        case .prepareFailed: 1
        case .preparing: 2
        case .merged: 3
        case .prClosed: 4
        case .stale: 5
        case .active: 6
        case .ready: 7
        case .locked: 8
        case .archived: 9
        }
    }
}

// MARK: - 项目主页「工作树」治理中心

struct WorktreeLifecycleView: View {
    @Environment(AppModel.self) private var appModel
    @Environment(\.repositoryPageActive) private var active
    let repository: RepositoryModel
    var projectTab: Binding<ProjectHomeTab>? = nil
    var sheet: Binding<RootView.ActiveSheet?>? = nil

    @State private var filter: WorktreeLifecycleFilter = .all
    @State private var searchText = ""
    @State private var selectedPaths: Set<URL> = []
    @State private var isLoadingDiskUsage = false
    @State private var editingNoteWorktree: Worktree?
    @State private var editingNoteDraft = ""
    @State private var localSheet: LocalSheet?

    private enum LocalSheet: Identifiable {
        case envConfig
        case batchReclaim([Worktree])
        case lock(Worktree)
        case logs(URL)
        case moveRemote(WorktreeModel)
        case remove(Worktree)
        case newWorktree

        var id: String {
            switch self {
            case .envConfig: "env-config"
            case .batchReclaim(let trees): "batch-\(trees.map(\.path.path).joined(separator: ","))"
            case .lock(let tree): "lock-\(tree.path.path)"
            case .logs(let path): "logs-\(path.path)"
            case .moveRemote(let model): "move-\(model.identityKey)"
            case .remove(let tree): "remove-\(tree.path.path)"
            case .newWorktree: "new-worktree"
            }
        }
    }

    private var allSnapshots: [WorktreeLifecycleSnapshot] {
        Array(repository.lifecycle.snapshots.values)
    }

    private var filteredSnapshots: [WorktreeLifecycleSnapshot] {
        WorktreeLifecycleFilter.filterAndSort(allSnapshots, filter: filter, searchText: searchText)
    }

    private var summary: WorktreeHealthSummary {
        repository.lifecycle.summary
    }

    private var selectedWorktrees: [Worktree] {
        filteredSnapshots
            .filter { selectedPaths.contains($0.worktree.path) && !$0.worktree.isPrimary && !$0.worktree.isLocked }
            .map(\.worktree)
    }

    private var defaultReclaimTargets: [Worktree] {
        if !selectedWorktrees.isEmpty {
            return selectedWorktrees
        }
        return allSnapshots
            .filter { $0.reclaimability.isReclaimable && !$0.worktree.isPrimary && !$0.worktree.isLocked }
            .map(\.worktree)
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            summaryStrip
            Divider()
            filterBar
            Divider()
            content
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ArvelloStyle.content)
        .task(id: active) {
            guard active else { return }
            if repository.lifecycle.lastInspectedAt == nil {
                await repository.lifecycle.inspect(repository: repository, includeDiskUsage: false)
            }
        }
        .onChange(of: repository.worktrees) { _, trees in
            let live = Set(trees.map(\.path))
            selectedPaths = selectedPaths.intersection(live)
        }
        .sheet(item: $localSheet) { activeSheet in
            switch activeSheet {
            case .envConfig:
                WorktreeEnvConfigSheet(repository: repository) {
                    Task { await repository.lifecycle.inspect(repository: repository, includeDiskUsage: false) }
                }
            case .batchReclaim(let trees):
                BatchReclaimWorktreesSheet(repository: repository, worktrees: trees)
            case .lock(let tree):
                LockWorktreeSheet(repository: repository, worktree: tree)
            case .logs(let path):
                WorktreePreparationLogSheet(repository: repository, worktreePath: path)
            case .moveRemote(let model):
                MoveRemoteWorktreeSheet(model: model)
            case .remove(let tree):
                RemoveWorktreeSheet(repository: repository, worktree: tree)
            case .newWorktree:
                NewWorktreeSheet(repository: repository)
            }
        }
        .alert("编辑工作树备注", isPresented: Binding(
            get: { editingNoteWorktree != nil },
            set: { if !$0 { editingNoteWorktree = nil } }
        )) {
            TextField("例如：用于排查线上内存泄漏", text: $editingNoteDraft)
            Button("取消", role: .cancel) { editingNoteWorktree = nil }
            Button("保存") {
                if let tree = editingNoteWorktree {
                    repository.lifecycle.setNote(editingNoteDraft, for: tree, in: repository)
                }
                editingNoteWorktree = nil
            }
        }
    }

    // MARK: - 工具条

    private var toolbar: some View {
        HStack(spacing: ArvelloStyle.Space.sm) {
            if let projectTab {
                ProjectHomeNavigation(repository: repository, selection: projectTab)
            } else {
                Text("工作树").font(ArvelloStyle.sectionTitle)
            }

            if summary.totalCount > 0 {
                Badge(text: "\(summary.totalCount)", tint: .secondary)
            }

            Spacer(minLength: ArvelloStyle.Space.sm)

            Button {
                Task {
                    isLoadingDiskUsage = true
                    await repository.lifecycle.inspect(repository: repository, includeDiskUsage: true)
                    isLoadingDiskUsage = false
                }
            } label: {
                if isLoadingDiskUsage {
                    HStack(spacing: 4) {
                        ProgressView().controlSize(.mini)
                        Text("统计中")
                    }
                } else {
                    Label("磁盘占用", systemImage: "internaldrive")
                }
            }
            .disabled(repository.lifecycle.isInspecting || isLoadingDiskUsage)
            .help("按需计算各工作树目录占用空间（不参与后台轮询）")

            Button {
                Task {
                    await repository.lifecycle.inspect(repository: repository, includeDiskUsage: false)
                }
            } label: {
                if repository.lifecycle.isInspecting && !isLoadingDiskUsage {
                    HStack(spacing: 4) {
                        ProgressView().controlSize(.mini)
                        Text("巡检中")
                    }
                } else {
                    Label("健康巡检", systemImage: "stethoscope")
                }
            }
            .disabled(repository.lifecycle.isInspecting)
            .help("执行整仓合并状态与健康巡检")

            if summary.orphanedCount > 0 {
                Button {
                    Task { await repository.lifecycle.repair(in: repository) }
                } label: {
                    Label("修复引用", systemImage: "wrench.and.screwdriver")
                }
                .help("执行 git worktree repair 修复失效引用")
            }

            Button {
                openEnvConfig()
            } label: {
                Label("环境配置", systemImage: "gearshape")
            }
            .help("配置 .arvello/worktree.json 或本机覆盖")

            Button {
                openBatchReclaim(defaultReclaimTargets)
            } label: {
                Label(
                    selectedWorktrees.isEmpty ? String(localized: "一键回收…") : String(localized: "回收所选（\(selectedWorktrees.count)）…"),
                    systemImage: "trash"
                )
            }
            .disabled(defaultReclaimTargets.isEmpty)
            .help("打开批量回收预演面板（默认仅预选可安全回收项）")

            Button {
                openNewWorktree()
            } label: {
                Label("新建", systemImage: "plus")
            }
            .buttonStyle(.borderedProminent)
        }
        .controlSize(.small)
        .padding(.horizontal, ArvelloStyle.Space.lg)
        .frame(height: ArvelloStyle.toolbarHeight)
        .background(.bar)
    }

    // MARK: - 健康统计条

    private var summaryStrip: some View {
        ScrollView(.horizontal) {
            HStack(spacing: ArvelloStyle.Space.sm) {
                summaryChip(title: String(localized: "总计"), value: "\(summary.totalCount)", tint: .secondary, target: .all)
                summaryChip(title: String(localized: "活跃/就绪"), value: "\(summary.activeCount + summary.readyCount)", tint: .green, target: .all)
                summaryChip(title: String(localized: "可安全回收"), value: "\(summary.safeToReclaimCount)", tint: .purple, target: .safeToReclaim)
                if summary.reclaimWithWarningCount > 0 {
                    summaryChip(title: String(localized: "有风险提示"), value: "\(summary.reclaimWithWarningCount)", tint: .orange, target: .reclaimable)
                }
                if summary.orphanedCount > 0 {
                    summaryChip(title: String(localized: "失效孤儿"), value: "\(summary.orphanedCount)", tint: .red, target: .orphaned)
                }
                if summary.prepareFailedCount > 0 {
                    summaryChip(title: String(localized: "准备失败"), value: "\(summary.prepareFailedCount)", tint: .red, target: .prepareFailed)
                }
                if summary.lockedCount > 0 {
                    summaryChip(title: String(localized: "已锁定"), value: "\(summary.lockedCount)", tint: .secondary, target: .locked)
                }
                if summary.archivedCount > 0 {
                    summaryChip(title: String(localized: "已归档"), value: "\(summary.archivedCount)", tint: .secondary, target: .archived)
                }
                if let totalBytes = summary.totalDiskUsageBytes {
                    HStack(spacing: 4) {
                        Image(systemName: "internaldrive")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                        Text(ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file))
                            .font(ArvelloStyle.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(ArvelloStyle.secondarySurface, in: Capsule())
                }
                if let lastInspectedAt = repository.lifecycle.lastInspectedAt {
                    Text("上次巡检 \(RelativeDate.format(lastInspectedAt))")
                        .font(ArvelloStyle.caption)
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, ArvelloStyle.Space.lg)
            .padding(.vertical, ArvelloStyle.Space.sm)
        }
        .scrollIndicators(.hidden)
        .background(ArvelloStyle.secondarySurface)
    }

    private func summaryChip(title: String, value: String, tint: Color, target: WorktreeLifecycleFilter) -> some View {
        Button {
            filter = target
        } label: {
            HStack(spacing: 5) {
                Circle()
                    .fill(tint.opacity(0.85))
                    .frame(width: 6, height: 6)
                Text(title)
                    .font(ArvelloStyle.caption)
                    .foregroundStyle(.secondary)
                Text(value)
                    .font(ArvelloStyle.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.primary)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(
                filter == target && target != .all ? tint.opacity(0.14) : Color(nsColor: .controlBackgroundColor).opacity(0.7),
                in: Capsule()
            )
            .overlay {
                Capsule().stroke(ArvelloStyle.subtleBorder, lineWidth: 0.5)
            }
        }
        .buttonStyle(.plain)
    }

    // MARK: - 筛选与搜索

    private var filterBar: some View {
        HStack(spacing: ArvelloStyle.Space.sm) {
            ScrollView(.horizontal) {
                HStack(spacing: 5) {
                    ForEach(WorktreeLifecycleFilter.allCases) { item in
                        Button {
                            filter = item
                        } label: {
                            Text(item.label)
                                .font(ArvelloStyle.caption.weight(filter == item ? .semibold : .regular))
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                .background(
                                    filter == item ? Color.accentColor.opacity(0.15) : Color.clear,
                                    in: Capsule()
                                )
                                .foregroundStyle(filter == item ? Color.accentColor : Color.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .scrollIndicators(.hidden)

            HStack(spacing: 5) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                TextField("搜索分支、目录、备注或 PR…", text: $searchText)
                    .textFieldStyle(.plain)
                    .font(ArvelloStyle.metadata)
                if !searchText.isEmpty {
                    Button { searchText = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.borderless)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .frame(width: 220)
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.8), in: RoundedRectangle(cornerRadius: ArvelloStyle.smallRadius))
            .overlay {
                RoundedRectangle(cornerRadius: ArvelloStyle.smallRadius)
                    .stroke(ArvelloStyle.subtleBorder, lineWidth: 0.5)
            }
        }
        .padding(.horizontal, ArvelloStyle.Space.lg)
        .padding(.vertical, ArvelloStyle.Space.sm)
    }

    // MARK: - 列表内容

    @ViewBuilder
    private var content: some View {
        if repository.lifecycle.isInspecting && allSnapshots.isEmpty {
            ArvelloLoadingState(title: String(localized: "正在巡检工作树健康状态…"))
        } else if allSnapshots.isEmpty {
            ArvelloEmptyState(
                title: String(localized: "没有工作树"),
                systemImage: "tree",
                description: String(localized: "创建一个新工作树开始并行开发。")
            ) {
                Button("新建工作树…") { openNewWorktree() }
                    .buttonStyle(.borderedProminent)
            }
        } else if filteredSnapshots.isEmpty {
            ArvelloEmptyState(
                title: String(localized: "没有匹配的工作树"),
                systemImage: "line.3.horizontal.decrease.circle",
                description: String(localized: "尝试切换筛选条件或清除搜索关键字。")
            ) {
                Button("显示全部") {
                    filter = .all
                    searchText = ""
                }
            }
        } else {
            List {
                ForEach(filteredSnapshots) { snapshot in
                    snapshotRow(snapshot)
                        .listRowInsets(EdgeInsets(top: 4, leading: ArvelloStyle.Space.md, bottom: 4, trailing: ArvelloStyle.Space.md))
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                }
            }
            .listStyle(.inset)
        }
    }

    private func snapshotRow(_ snapshot: WorktreeLifecycleSnapshot) -> some View {
        let tree = snapshot.worktree
        let canSelect = !tree.isPrimary && !tree.isLocked
        let isChecked = selectedPaths.contains(tree.path)
        let phaseTint = tint(for: snapshot.phase)

        return HStack(alignment: .top, spacing: ArvelloStyle.Space.md) {
            Toggle(isOn: Binding(
                get: { isChecked },
                set: { checked in
                    if checked {
                        selectedPaths.insert(tree.path)
                    } else {
                        selectedPaths.remove(tree.path)
                    }
                }
            )) {
                EmptyView()
            }
            .toggleStyle(.checkbox)
            .labelsHidden()
            .disabled(!canSelect)
            .padding(.top, 3)
            .help(canSelect ? String(localized: "选择此工作树用于批量回收") : (tree.isPrimary ? String(localized: "主工作树不可回收") : String(localized: "已锁定工作树需先解锁")))

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    ArvelloSymbolView(
                        .worktree(isPrimary: tree.isPrimary, isBare: tree.isBare),
                        size: .medium,
                        role: .secondary
                    )
                    Button {
                        appModel.selection = .worktree(repository: repository.id, worktree: tree.path)
                    } label: {
                        Text(repository.worktreeDisplayLabel(for: tree))
                            .font(ArvelloStyle.body.weight(.medium))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .buttonStyle(.plain)
                    .help("打开工作树\n\(tree.path.path)")

                    if tree.isPrimary {
                        Badge(text: String(localized: "主工作树"), tint: .secondary)
                    }
                    if let server = repository.server {
                        Badge(text: server.displayName, systemImage: "server.rack", tint: .secondary)
                    }

                    Badge(text: snapshot.phase.label, systemImage: snapshot.phase.systemImage, tint: phaseTint)

                    if snapshot.isSquashMergedCandidate {
                        Badge(text: String(localized: "疑似压缩合并"), tint: .purple)
                            .help("关联 PR 已合并但 Git 历史未直接可达，删分支时需确认是否使用 -D")
                    }

                    Spacer(minLength: 4)

                    if let pr = snapshot.linkedPullRequest {
                        Button {
                            if repository.forge != nil {
                                appModel.navigation.route = .init(repository: repository.id, pullRequest: pr)
                                projectTab?.wrappedValue = .pullRequests
                            } else {
                                SystemActions.openInBrowser(pr.url)
                            }
                        } label: {
                            Badge(text: "#\(pr.number) · \(pr.status.label)", tint: prTint(pr.status))
                        }
                        .buttonStyle(.plain)
                        .help(pr.title)
                    }

                    if let lastActivityAt = snapshot.lastActivityAt {
                        Text(RelativeDate.format(lastActivityAt))
                            .font(ArvelloStyle.caption)
                            .foregroundStyle(.tertiary)
                    }

                    if let bytes = snapshot.diskUsageBytes {
                        Text(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
                            .font(ArvelloStyle.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }

                    rowMenu(snapshot)
                }

                HStack(spacing: 6) {
                    Text(tree.path.path)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)

                    if let note = snapshot.metadata.note, !note.isEmpty {
                        Text("· 备注：\(note)")
                            .font(ArvelloStyle.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                if !snapshot.risks.isEmpty || snapshot.preparationMessage != nil {
                    HStack(spacing: 5) {
                        if let prepMessage = snapshot.preparationMessage {
                            Button {
                                openLogs(tree.path)
                            } label: {
                                Badge(
                                    text: prepMessage,
                                    systemImage: snapshot.phase == .prepareFailed ? "exclamationmark.circle" : "terminal",
                                    tint: snapshot.phase == .prepareFailed ? .red : .accentColor
                                )
                            }
                            .buttonStyle(.plain)
                            .help("查看环境准备日志")
                        }

                        ForEach(snapshot.risks.filter { $0 != .primaryWorktree }, id: \.self) { risk in
                            Badge(text: risk.label, tint: riskTint(risk))
                        }
                    }
                }
            }
        }
        .padding(.horizontal, ArvelloStyle.Space.md)
        .padding(.vertical, 10)
        .background(ArvelloStyle.panelBackground, in: RoundedRectangle(cornerRadius: ArvelloStyle.radius))
        .overlay {
            RoundedRectangle(cornerRadius: ArvelloStyle.radius)
                .stroke(isChecked ? Color.accentColor.opacity(0.45) : ArvelloStyle.subtleBorder, lineWidth: isChecked ? 1 : 0.6)
        }
    }

    private func rowMenu(_ snapshot: WorktreeLifecycleSnapshot) -> some View {
        let tree = snapshot.worktree
        return Menu {
            Button("打开工作树") {
                appModel.selection = .worktree(repository: repository.id, worktree: tree.path)
            }
            if repository.isRemote, let server = repository.server {
                Button("复制远程路径") {
                    SystemActions.copyToPasteboard("\(server.destination):\(tree.path.path)")
                }
            } else {
                Button("在终端打开") { SystemActions.openInTerminal(tree.path) }
                Button("在编辑器打开") { SystemActions.openInEditor(tree.path) }
                Button("在 Finder 显示") { SystemActions.revealInFinder(tree.path) }
            }

            if repository.preparation.run(for: tree.path) != nil {
                Button("查看准备日志…") { openLogs(tree.path) }
            }

            Divider()

            Button("编辑备注…") {
                editingNoteWorktree = tree
                editingNoteDraft = snapshot.metadata.note ?? ""
            }

            if !tree.isPrimary {
                if repository.isRemote, let model = repository.worktreeModel(for: tree.path) {
                    Button("移动工作树位置…") { openMoveRemote(model) }
                } else if !repository.isRemote, let model = repository.worktreeModel(for: tree.path) {
                    Button("移动工作树位置…") {
                        guard let destination = FolderPicker.chooseWorktreeLocation(suggesting: tree.path),
                              destination.standardizedFileURL.path != tree.path.standardizedFileURL.path else { return }
                        Task { await model.moveCurrentWorktree(to: destination) }
                    }
                }

                if tree.isLocked {
                    Button("解锁") {
                        Task {
                            await repository.setLock(false, on: tree)
                            await repository.lifecycle.inspect(repository: repository, includeDiskUsage: false)
                        }
                    }
                } else {
                    Button("锁定…") { openLock(tree) }
                }

                if snapshot.isArchived {
                    Button("取消归档") {
                        Task { await repository.lifecycle.unarchive(tree, in: repository) }
                    }
                } else {
                    Button("归档并锁定") {
                        Task { await repository.lifecycle.archive(tree, lock: true, in: repository) }
                    }
                    Button("仅归档") {
                        Task { await repository.lifecycle.archive(tree, lock: false, in: repository) }
                    }
                }

                Divider()
                Button("回收 / 删除…", role: .destructive) {
                    openRemove(tree)
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(ArvelloStyle.toolIcon)
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("工作树操作")
    }

    // MARK: - Sheet 路由辅助

    private func openEnvConfig() {
        if let sheet { sheet.wrappedValue = .worktreeEnvConfig(repository) }
        else { localSheet = .envConfig }
    }

    private func openBatchReclaim(_ trees: [Worktree]) {
        guard !trees.isEmpty else { return }
        if let sheet { sheet.wrappedValue = .batchReclaimWorktrees(repository, trees) }
        else { localSheet = .batchReclaim(trees) }
    }

    private func openLock(_ tree: Worktree) {
        if let sheet { sheet.wrappedValue = .lockWorktree(repository, tree) }
        else { localSheet = .lock(tree) }
    }

    private func openLogs(_ path: URL) {
        if let sheet { sheet.wrappedValue = .preparationLogs(repository, path) }
        else { localSheet = .logs(path) }
    }

    private func openMoveRemote(_ model: WorktreeModel) {
        if let sheet { sheet.wrappedValue = .moveRemoteWorktree(model) }
        else { localSheet = .moveRemote(model) }
    }

    private func openRemove(_ tree: Worktree) {
        if let sheet { sheet.wrappedValue = .removeWorktree(repository, tree) }
        else { localSheet = .remove(tree) }
    }

    private func openNewWorktree() {
        if let sheet { sheet.wrappedValue = .newWorktree(repository) }
        else { localSheet = .newWorktree }
    }

    // MARK: - 颜色映射

    private func tint(for phase: WorktreeLifecyclePhase) -> Color {
        switch phase {
        case .orphaned, .prepareFailed: .red
        case .preparing: .accentColor
        case .archived, .locked: .secondary
        case .merged: .purple
        case .prClosed, .stale: .orange
        case .active, .ready: .green
        }
    }

    private func prTint(_ status: PullRequest.Status) -> Color {
        switch status {
        case .open: .green
        case .draft: .gray
        case .merged: .purple
        case .closed: .orange
        }
    }

    private func riskTint(_ risk: WorktreeSafetyRisk) -> Color {
        switch risk {
        case .uncommittedChanges, .ongoingOperation, .statusUnknown, .primaryWorktree: .red
        case .unpushedCommits, .unmergedBranchRequiresForce: .orange
        case .locked: .secondary
        }
    }
}
