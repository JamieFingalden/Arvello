import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ChangesView: View {
    @Bindable var model: WorktreeModel
    @State private var showingStashSheet = false
    @State private var blameTarget: BlameTarget?
    @State private var showingQuickStashAlert = false
    @State private var quickStashMessage = ""

    private struct BlameTarget: Identifiable {
        let path: String
        var id: String { path }
    }

    var body: some View {
        // HSplitView 只按内容的固有高度撑开，不会自己吃掉父容器给的全部空间。
        // 不显式声明撑满的话，整个详情区会缩成中间一条、上下留出大片空白，
        // 而文件列表被挤到几乎没有高度、内容直接被裁掉。
        GeometryReader { geometry in
            // 文件列表是两行式紧凑行，不需要 30% 那么宽 —— 默认宽度
            // 按比例但封顶，把空间留给代码。分隔条仍可手动拖动。
            let defaultListWidth = min(max(260, geometry.size.width * 0.22), 360)
            HSplitView {
                VStack(spacing: 0) {
                    if let error = model.statusReadError {
                        HStack {
                            Label("读取失败，状态可能已过期", systemImage: "exclamationmark.triangle")
                                .font(.caption).foregroundStyle(.orange).help(error)
                            Spacer()
                            Button("重试") { Task { await model.refreshChanges() } }
                                .disabled(model.isLoading)
                        }.padding(8)
                    }
                    listHeader
                    fileList.disabled(!model.hasValidStatus)
                    Rectangle()
                        .fill(Color(nsColor: .separatorColor).opacity(0.45))
                        .frame(height: 1)
                    CommitBox(model: model)
                        .background(ArvelloStyle.secondarySurface)
                }
                .frame(
                    minWidth: defaultListWidth,
                    idealWidth: defaultListWidth,
                    maxWidth: max(defaultListWidth, geometry.size.width * 0.45),
                    maxHeight: .infinity
                )

                DiffPane(model: model)
                    .disabled(!model.hasValidStatus)
                    .frame(
                        minWidth: 380,
                        idealWidth: max(380, geometry.size.width * 0.7),
                        maxHeight: .infinity
                    )
                    .layoutPriority(1)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: focusedChange, initial: true) { _, selection in
            guard let selection else {
                model.selectedChanges.removeAll()
                return
            }
            if !model.selectedChanges.contains(selection) {
                model.selectedChanges = [selection]
            }
        }
        .onChange(of: model.status.changes) { _, _ in
            model.selectedChanges.formIntersection(Set(WorktreeModel.orderedChangeRows(model.status)))
        }
        .sheet(isPresented: $showingStashSheet) { StashSheet(model: model) }
        .sheet(item: $blameTarget) { target in
            BlameSheet(model: model, path: target.path, revision: nil) { oid in
                model.tab = .history
                model.selectedCommit = oid
            }
        }
        .alert("贮藏当前改动", isPresented: $showingQuickStashAlert) {
            TextField("贮藏说明（可选）", text: $quickStashMessage)
            Button("取消", role: .cancel) { quickStashMessage = "" }
            Button("贮藏") {
                Task {
                    await model.pushStash(message: quickStashMessage, includeUntracked: true)
                    quickStashMessage = ""
                }
            }
        } message: {
            Text("将贮藏已暂存和未暂存的改动，包括未跟踪文件。")
        }
    }

    // MARK: - 文件列表

    private var fileList: some View {
        VStack(spacing: 0) {
            if model.selectedChanges.count > 1 {
                selectionToolbar
            }
            Rectangle()
                .fill(Color(nsColor: .separatorColor).opacity(0.45))
                .frame(height: 1)

            if model.status.changes.isEmpty && model.statusReadError != nil {
                ArvelloEmptyState(title: String(localized: "工作区状态未知"), systemImage: "questionmark.folder",
                                description: String(localized: "请检查仓库路径和连接后重试。"))
            } else if model.status.changes.isEmpty && (model.isLoading || !model.hasValidStatus) {
                ArvelloLoadingState(title: String(localized: "正在读取工作树…"))
            } else if model.status.changes.isEmpty {
                ArvelloEmptyState(title: String(localized: "工作区干净"), systemImage: "checkmark.seal",
                                description: String(localized: "没有未提交的改动。"))
            } else {
                List(selection: selectedChange) {
                    if !conflictedChanges.isEmpty {
                        Section {
                            ForEach(conflictedChanges.map { ChangeRowKey(change: $0, side: .worktree) }) { key in
                                ConflictRow(change: key.change, model: model)
                                    .tag(ChangeSelection(path: key.change.path, side: .worktree))
                            }
                        } header: {
                            conflictHeader
                        }
                    }

                    if !stagedChanges.isEmpty {
                        Section {
                            ForEach(stagedChanges.map { ChangeRowKey(change: $0, side: .staged) }) { key in
                                ChangeRow(change: key.change, isStaged: true, model: model)
                                    .tag(ChangeSelection(path: key.change.path, side: .staged))
                            }
                        } header: {
                            SectionHeader(
                                title: String(localized: "已暂存"),
                                count: stagedChanges.count,
                                actionLabel: String(localized: "全部取消"),
                                isDisabled: model.activity != nil,
                                action: { Task { await model.unstageAll() } }
                            )
                        }
                    }

                    if !unstagedChanges.isEmpty {
                        Section {
                            ForEach(unstagedChanges.map { ChangeRowKey(change: $0, side: .worktree) }) { key in
                                ChangeRow(change: key.change, isStaged: false, model: model)
                                    .tag(ChangeSelection(path: key.change.path, side: .worktree))
                            }
                        } header: {
                            SectionHeader(
                                title: String(localized: "未暂存"),
                                count: unstagedChanges.count,
                                actionLabel: String(localized: "全部暂存"),
                                isDisabled: model.activity != nil,
                                action: { Task { await model.stageAll() } }
                            )
                        }
                    }
                }
                .listStyle(.inset)
                .contextMenu(forSelectionType: ChangeSelection.self) { selection in
                    fileContextMenu(for: selection)
                }
                // 列表聚焦时 Space 也能勾整块（与 diff 面板同款快捷键），手不用离开键盘。
                .onKeyPress(.space) {
                    guard model.selectedChanges.count <= 1 else { return .ignored }
                    model.toggleCurrentHunk()
                    return .handled
                }
                // 列表要吃掉「表头」和「提交框」之外的全部高度。
                // 少了这句，List 只按内容的固有高度显示，改动一多就被裁成一条。
                .frame(maxHeight: .infinity)
            }
        }
        .frame(maxHeight: .infinity)
    }

    private var listHeader: some View {
        HStack(spacing: 8) {
            Text("改动")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)

            let totalChanges = model.status.changes.count
            if totalChanges > 0 {
                Text("\(totalChanges)")
                    .font(ArvelloStyle.micro)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(Color.primary.opacity(0.06), in: Capsule())
            }

            if model.status.hasConflicts {
                HStack(spacing: 3) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 9))
                    Text("\(model.status.conflictCount) 个冲突")
                        .font(ArvelloStyle.micro)
                }
                .foregroundStyle(.red)
                .padding(.horizontal, 6)
                .padding(.vertical, 1.5)
                .background(Color.red.opacity(0.12), in: Capsule())
            }

            if model.status.changes.contains(where: \.hasUndecodableName) {
                let count = model.status.changes.filter(\.hasUndecodableName).count
                HStack(spacing: 3) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 9))
                    Text("\(count) 个文件名无法解码")
                        .font(ArvelloStyle.micro)
                }
                .foregroundStyle(.orange)
                .padding(.horizontal, 6)
                .padding(.vertical, 1.5)
                .background(Color.orange.opacity(0.12), in: Capsule())
                .help("这些文件名包含无法按 UTF-8 解码的字节（多见于远程 Linux 仓库的历史文件名）。相关行上的操作已禁用，请在终端中处理。")
            }

            Spacer()

            if totalChanges > 0 {
                Menu("选择") {
                    Button("全选") {
                        selectChanges(Set(WorktreeModel.orderedChangeRows(model.status)))
                    }
                    Button("清除选择") { selectChanges([]) }
                        .disabled(model.selectedChanges.isEmpty)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .font(.system(size: 10))
                .disabled(!model.hasValidStatus)
                .help("按住 ⌘ 点击多选，按住 Shift 点击连续选择；⌘A 全选。")
            }

            if model.isLoading {
                ProgressView().controlSize(.mini)
            }

            moreActions
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
    }

    private var moreActions: some View {
        Menu {
            Button("贮藏当前改动…") { showingQuickStashAlert = true }
                .disabled(model.activity != nil || !model.hasValidStatus || model.status.isClean)
            Button("管理贮藏…") { showingStashSheet = true }
                .disabled(model.activity != nil)
            Divider()
            Menu("导出 Patch") {
                Button("导出未暂存改动…") { Task { await exportPatch(staged: false) } }
                Button("导出已暂存改动…") { Task { await exportPatch(staged: true) } }
            }
            Button("导入应用 Patch…") { Task { await importPatch() } }
                .disabled(model.activity != nil)
        } label: {
            Label("更多操作", systemImage: "ellipsis")
                .labelStyle(.iconOnly)
                .frame(width: 20, height: 16)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("贮藏与补丁操作")
    }

    private func exportPatch(staged: Bool) async {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = staged ? "staged.patch" : "worktree.patch"
        panel.allowedContentTypes = [UTType(filenameExtension: "patch") ?? .plainText]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let patch = try await model.exportWorktreePatch(staged: staged)
            try Data(patch.utf8).write(to: url, options: .atomic)
        } catch {
            model.app?.report(title: String(localized: "导出补丁失败"), error: error,
                              repository: model.repository, context: model.failureContext)
        }
    }

    private func importPatch() async {
        let panel = NSOpenPanel()
        panel.prompt = String(localized: "应用补丁")
        panel.allowedContentTypes = [.text] + ["patch", "diff"].compactMap { UTType(filenameExtension: $0) }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try await model.applyExternalPatch(from: url)
        } catch {
            model.app?.report(title: String(localized: "应用补丁失败"), error: error,
                              repository: model.repository, context: model.failureContext)
        }
    }

    /// 冲突文件单独一区，放在最上面：它们挡着提交和「继续」，是此刻唯一要做的事。
    private var conflictedChanges: [FileChange] {
        model.status.conflictedChanges
    }

    /// 冲突区的表头。「全部采用一侧」是一口气把所有文件定下来的操作，先确认。
    private var conflictHeader: some View {
        let context = model.effectiveConflictContext
        return HStack(spacing: 6) {
            Text("冲突")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.red)
            Text("\(conflictedChanges.count)")
                .font(ArvelloStyle.micro)
                .monospacedDigit()
                .foregroundStyle(.red.opacity(0.7))
            Spacer()
            Menu("全部采用…") {
                Button(context.oursTitle) { Task { await confirmResolveAll(taking: .ours) } }
                Button(context.theirsTitle) { Task { await confirmResolveAll(taking: .theirs) } }
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .font(.system(size: 10))
            .disabled(model.activity != nil)
        }
    }

    @MainActor
    private func confirmResolveAll(taking side: GitClient.ConflictSide) async {
        let context = model.effectiveConflictContext
        let action = context.actionLabel(for: side)
        let source = context.label(for: side)
        let alert = NSAlert()
        alert.messageText = String(localized: "所有 \(conflictedChanges.count) 个冲突文件都\(action)？")
        alert.informativeText = String(localized: "每个文件都会整个换成 \(source) 的版本（那一侧删掉的文件会被删除），然后标记为已解决。已经手工改过的内容会被覆盖。")
        alert.alertStyle = .warning
        alert.addButton(withTitle: action)
        alert.addButton(withTitle: String(localized: "取消"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        await model.resolveAllConflicts(taking: side)
    }

    /// 「已暂存」区里显示所有有暂存内容的文件；部分暂存的文件会同时出现在两个区里，
    /// 那是刻意的 —— 它确实两边都有内容，藏起任何一边都会让人误判。
    /// 冲突文件例外：它们已经有专属区域，再出现在这里会和冲突区同 id 双高亮。
    private var stagedChanges: [FileChange] {
        model.status.changes.filter { $0.isStaged && !$0.isConflicted }
    }

    private var unstagedChanges: [FileChange] {
        model.status.changes.filter { $0.unstaged != nil && !$0.isConflicted }
    }

    /// 列表行的身份。不能直接用 FileChange（id = 路径）：部分暂存的文件
    /// 会同时出现在「已暂存」「未暂存」两区，两行同 id 会让底层的 NSTableView
    /// 行标识冲突 —— 点一行、两行一起亮，看起来就像两个区是同一个东西。
    /// 把所在侧拼进 id，两行就是两个独立条目（也确实是两个版本）。
    private struct ChangeRowKey: Identifiable {
        let change: FileChange
        let side: WorktreeModel.DiffSide

        var id: String { "\(side.rawValue)|\(change.path)" }
    }

    /// 列表选择和键盘浏览共用行身份，同一路径的两侧可以分别选中。
    private typealias ChangeSelection = WorktreeModel.ChangeRowRef

    private var focusedChange: ChangeSelection? {
        model.selectedPath.map { ChangeSelection(path: $0, side: model.diffSide) }
    }

    private var selectedChange: Binding<Set<ChangeSelection>> {
        Binding(
            get: { model.selectedChanges },
            set: { selectChanges($0) }
        )
    }

    private func selectChanges(_ selection: Set<ChangeSelection>) {
        let added = selection.subtracting(model.selectedChanges)
        model.selectedChanges = selection
        let current = focusedChange.flatMap { selection.contains($0) ? $0 : nil }
        // ⌘ 点击新增的一行作为预览；范围选择保留当前预览，集合无序时按列表顺序兜底。
        let focused = (added.count == 1 ? added.first : current)
            ?? WorktreeModel.orderedChangeRows(model.status).first { selection.contains($0) }
        guard let focused else {
            model.selectedPath = nil
            return
        }
        // 先切侧、再切路径，最终只保留正确的路径与侧对应的 diff。
        model.diffSide = focused.side
        model.selectedPath = focused.path
    }

    private func changes(in selection: Set<ChangeSelection>, side: WorktreeModel.DiffSide) -> [FileChange] {
        model.status.changes.filter { change in
            !change.isConflicted
                && (side == .staged ? change.staged != nil : change.unstaged != nil)
                && selection.contains(ChangeSelection(path: change.path, side: side))
        }
    }

    private func canOperate(on changes: [FileChange]) -> Bool {
        model.activity == nil && !changes.isEmpty && !changes.contains(where: \.hasUndecodableName)
    }

    private var selectionToolbar: some View {
        let unstaged = changes(in: model.selectedChanges, side: .worktree)
        let staged = changes(in: model.selectedChanges, side: .staged)
        return HStack(spacing: 8) {
            Text("已选 \(model.selectedChanges.count) 项")
                .monospacedDigit()
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
            Button("暂存") { Task { await model.stage(unstaged) } }
                .disabled(!canOperate(on: unstaged))
                .help("暂存所选的 \(unstaged.count) 个未暂存文件")
            Button("取消暂存") { Task { await model.unstage(staged) } }
                .disabled(!canOperate(on: staged))
                .help("取消所选的 \(staged.count) 个已暂存文件")
            Menu {
                Button("丢弃所选改动…", role: .destructive) {
                    Task { await confirmDiscard(unstaged) }
                }
                .disabled(!canOperate(on: unstaged))
                Divider()
                Button("清除选择") { selectChanges([]) }
            } label: {
                Label("更多批量操作", systemImage: "ellipsis")
                    .labelStyle(.iconOnly)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
        .buttonStyle(.borderless)
        .font(.system(size: 10))
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Color.accentColor.opacity(0.06))
    }

    @ViewBuilder
    private func fileContextMenu(for selection: Set<ChangeSelection>) -> some View {
        if selection.count > 1 {
            let unstaged = changes(in: selection, side: .worktree)
            let staged = changes(in: selection, side: .staged)
            Button("暂存所选（\(unstaged.count) 个文件）") { Task { await model.stage(unstaged) } }
                .disabled(!canOperate(on: unstaged))
            Button("取消暂存所选（\(staged.count) 个文件）") { Task { await model.unstage(staged) } }
                .disabled(!canOperate(on: staged))
            Divider()
            Button("丢弃所选改动…（\(unstaged.count) 个文件）", role: .destructive) {
                Task { await confirmDiscard(unstaged) }
            }
            .disabled(!canOperate(on: unstaged))
        } else if let row = selection.first,
                  let change = model.status.changes.first(where: { $0.path == row.path }) {
            if change.isConflicted {
                let context = model.effectiveConflictContext
                Button(context.actionLabel(for: .ours)) { Task { await model.resolveConflict(change, taking: .ours) } }
                    .disabled(!canOperate(on: [change]))
                Button(context.actionLabel(for: .theirs)) { Task { await model.resolveConflict(change, taking: .theirs) } }
                    .disabled(!canOperate(on: [change]))
                Button("标记为已解决") { Task { await model.confirmMarkConflictResolved(change) } }
                    .disabled(!canOperate(on: [change]))
                Divider()
            } else {
                Button(row.side == .staged ? String(localized: "取消暂存") : String(localized: "暂存")) {
                    Task {
                        if row.side == .staged { await model.unstage(change) }
                        else { await model.stage(change) }
                    }
                }
                .disabled(!canOperate(on: [change]))
            }
            Button("打开文件") { SystemActions.openFile(in: model.path, path: change.path) }
            Button("在 Finder 显示") {
                SystemActions.revealInFinder(model.path.appendingPathComponent(change.path))
            }
            Button("复制路径") { SystemActions.copyToPasteboard(change.path) }
            Divider()
            Button("查看文件历史") {
                model.logQuery.path = change.path
                model.tab = .history
                Task { await model.reloadHistory() }
            }
            .disabled(change.hasUndecodableName)
            let canCompare = change.unstaged != .untracked && !change.hasUndecodableName
            Button("逐行 Blame…") { blameTarget = BlameTarget(path: change.path) }
                .disabled(!canCompare)
            Button("使用外部 Diff 工具打开") {
                Task {
                    do {
                        try await SystemActions.openExternalDiff(
                            in: model.path, path: change.path, staged: row.side == .staged
                        )
                    } catch {
                        model.app?.report(title: String(localized: "打开外部 Diff 工具失败"), error: error,
                                          repository: model.repository, context: model.failureContext)
                    }
                }
            }
            .disabled(model.isRemote || !canCompare)
            if !change.isConflicted && row.side == .worktree {
                Divider()
                Button("丢弃改动…", role: .destructive) {
                    Task { await confirmDiscard([change]) }
                }
                .disabled(!canOperate(on: [change]))
            } else if change.conflict?.hasTextualMarkers == true {
                Divider()
                Button("恢复冲突标记…") { Task { await confirmRestore(change) } }
                    .disabled(!canOperate(on: [change]))
            }
        }
    }

    /// 单文件和批量丢弃共用确认，明确工作区改动与未跟踪文件的处理方式。
    @MainActor
    private func confirmDiscard(_ changes: [FileChange]) async {
        guard canOperate(on: changes) else { return }
        let alert = NSAlert()
        alert.messageText = changes.count == 1
            ? String(localized: "丢弃「\(changes[0].displayName)」的改动？")
            : String(localized: "丢弃所选的 \(changes.count) 个文件的改动？")
        let paths = changes.prefix(8).map(\.path).joined(separator: "\n")
        let remaining = changes.count > 8 ? String(localized: "\n另有 \(changes.count - 8) 个文件") : ""
        alert.informativeText = String(localized: "这个操作无法撤销。已跟踪文件会恢复为暂存区中的版本，未跟踪文件会被删除。\n\n\(paths)\(remaining)")
        alert.configureDiscardConfirmation()
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        await model.discard(changes)
    }

    @MainActor
    private func confirmRestore(_ change: FileChange) async {
        let alert = NSAlert()
        alert.messageText = String(localized: "恢复「\(change.displayName)」的冲突标记？")
        alert.informativeText = String(localized: "文件会回到 git 刚合并完的样子，在这个文件里做的所有选择和手工修改都会丢失。")
        alert.alertStyle = .warning
        alert.addButton(withTitle: String(localized: "恢复"))
        alert.addButton(withTitle: String(localized: "取消"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        await model.restoreConflictMarkers(change)
    }
}

// MARK: - 分区标题

private struct SectionHeader: View {
    let title: String
    let count: Int
    let actionLabel: String
    let isDisabled: Bool
    let action: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
            Text("\(count)")
                .font(ArvelloStyle.micro)
                .monospacedDigit()
                .foregroundStyle(.tertiary)
            Spacer()
            Button(actionLabel, action: action)
                .disabled(isDisabled)
                .buttonStyle(.borderless)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - 单个文件行

private struct ChangeRow: View {
    let change: FileChange
    let isStaged: Bool
    let model: WorktreeModel
    @State private var isHovering = false

    private var kind: ChangeKind {
        (isStaged ? change.staged : change.unstaged) ?? change.primaryKind
    }

    var body: some View {
        HStack(spacing: 7) {
            Text(kind.badge)
                .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                .foregroundStyle(tint)
                .frame(width: 16, height: 16)
                .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 3.5))

            VStack(alignment: .leading, spacing: 1) {
                Text(change.displayName)
                    .font(.system(size: 12))
                    .lineLimit(1)
                    .truncationMode(.middle)

                if change.directory != "." {
                    Text(change.directory)
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.head)
                }
            }

            Spacer(minLength: 4)

            if change.isPartiallyStaged {
                Image(systemName: "circle.lefthalf.filled")
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
                    .help("部分暂存：这个文件在暂存区和工作区都有改动")
            }

            if change.hasUndecodableName {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(.orange)
                    .help("文件名包含无法按 UTF-8 解码的字节，Arvello 拿到的路径与磁盘上的真实名字不一致，暂存、丢弃和 diff 都会失败。请在终端中处理该文件。")
            }

            Button {
                Task {
                    if isStaged { await model.unstage(change) } else { await model.stage(change) }
                }
            } label: {
                Image(systemName: isStaged ? "minus" : "plus")
                    .font(.system(size: 9.5, weight: .semibold))
                    .frame(width: 18, height: 18)
                    .background(isHovering ? Color.primary.opacity(0.08) : Color.clear, in: RoundedRectangle(cornerRadius: 4))
            }
            .buttonStyle(.plain)
            .opacity(isHovering ? 1.0 : 0.4)
            .disabled(change.hasUndecodableName || model.activity != nil)
            .help(stageButtonHelp)
        }
        .padding(.vertical, 2.5)
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
    }

    private var stageButtonHelp: String {
        if change.hasUndecodableName {
            return String(localized: "文件名含无法解码的字节，无法按路径操作")
        }
        return isStaged ? String(localized: "取消暂存") : String(localized: "暂存")
    }

    private var tint: Color {
        switch kind {
        case .added, .untracked: .green
        case .deleted: .red
        case .modified, .typeChanged: .orange
        case .renamed, .copied: .purple
        case .unmerged: .red
        }
    }
}

// MARK: - 冲突文件行

private struct ConflictRow: View {
    let change: FileChange
    let model: WorktreeModel
    @State private var isHovering = false

    var body: some View {
        HStack(spacing: 7) {
            Text(ChangeKind.unmerged.badge)
                .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                .foregroundStyle(.red)
                .frame(width: 16, height: 16)
                .background(Color.red.opacity(0.12), in: RoundedRectangle(cornerRadius: 3.5))

            VStack(alignment: .leading, spacing: 1) {
                Text(change.displayName)
                    .font(.system(size: 12))
                    .lineLimit(1)
                    .truncationMode(.middle)

                HStack(spacing: 4) {
                    Text(change.conflict.map { model.effectiveConflictContext.kindLabel(for: $0) } ?? String(localized: "冲突"))
                        .font(ArvelloStyle.micro)
                        .foregroundStyle(.red)
                    if change.directory != "." {
                        Text("·")
                            .foregroundStyle(.tertiary)
                        Text(change.directory)
                            .lineLimit(1)
                            .truncationMode(.head)
                    }
                }
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
            }

            Spacer(minLength: 4)

            Button {
                Task { await model.confirmMarkConflictResolved(change) }
            } label: {
                Image(systemName: "checkmark")
                    .font(.system(size: 9.5, weight: .semibold))
                    .frame(width: 18, height: 18)
                    .background(isHovering ? Color.primary.opacity(0.08) : Color.clear, in: RoundedRectangle(cornerRadius: 4))
            }
            .buttonStyle(.plain)
            .opacity(isHovering ? 1.0 : 0.5)
            .disabled(change.hasUndecodableName || model.activity != nil)
            .help(change.hasUndecodableName
                  ? "文件名含无法解码的字节，无法按路径操作；请在终端中处理"
                  : "标记为已解决：把工作区里现在的内容当作结果")
        }
        .padding(.vertical, 2.5)
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
    }
}

// MARK: - 提交框

private struct CommitBox: View {
    @Bindable var model: WorktreeModel
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let pending = model.pendingDraft {
                VStack(alignment: .leading, spacing: 4) {
                    Text("提交版本已变，发现上次的草稿").font(.caption)
                    Text(pending).lineLimit(2).foregroundStyle(.secondary).font(.caption).help(pending)
                    HStack {
                        Button("恢复草稿") { model.resolvePendingDraft(restore: true) }
                        Button("舍弃", role: .destructive) { model.resolvePendingDraft(restore: false) }
                    }.controlSize(.small)
                }
            }
            TextEditor(text: $model.commitMessage)
                .disabled(model.isGeneratingCommitMessage || model.pendingDraft != nil)
                .font(.system(size: 12, design: .default))
                .scrollContentBackground(.hidden)
                .frame(height: 72)
                .padding(8)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: ArvelloStyle.smallRadius))
                .overlay(alignment: .topLeading) {
                    if model.commitMessage.isEmpty,
                       !isFocused,
                       !model.isGeneratingCommitMessage {
                        Text("提交信息…")
                            .font(.system(size: 12))
                            .foregroundStyle(.tertiary)
                            .padding(.horizontal, 11)
                            .padding(.top, 7)
                            .allowsHitTesting(false)
                    }
                }
                .overlay(alignment: .topTrailing) {
                    aiCommitControl
                        .padding(6)
                }
                .overlay {
                    RoundedRectangle(cornerRadius: ArvelloStyle.smallRadius)
                        .stroke(isFocused ? Color.accentColor.opacity(0.65) : ArvelloStyle.subtleBorder, lineWidth: isFocused ? 1 : 0.5)
                }
                .focused($isFocused)

            if !model.isAICommitEnabled {
                HStack(spacing: 5) {
                    Text("AI 生成功能已关闭。")
                        .foregroundStyle(.secondary)
                    SettingsLink { Text("打开设置…") }
                        .buttonStyle(.link)
                }
                .font(ArvelloStyle.caption)
            }

            if let note = model.generatedDiffNotice {
                Label(note, systemImage: "exclamationmark.triangle")
                    .font(ArvelloStyle.caption)
                    .foregroundStyle(.orange)
            }

            if model.canRetryCommitMessageGeneration {
                Button("重试") { confirmAndGenerate() }
                    .buttonStyle(.link)
                    .font(ArvelloStyle.caption)
            }

            HStack(spacing: 8) {
                Toggle("修补上一个提交", isOn: $model.amendLastCommit)
                    .toggleStyle(.checkbox)
                    .font(ArvelloStyle.caption)
                    .help("git commit --amend：把这次改动并进上一个提交，而不是新建一个")
                    .disabled(model.commits.isEmpty || model.activity != nil)

                Spacer()

                Button {
                    Task { await model.commit() }
                } label: {
                    if model.status.stagedCount > 0 {
                        Text("提交 \(model.status.stagedCount) 项")
                    } else {
                        Text("提交")
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(!model.canCommit)
                .keyboardShortcut(.return, modifiers: .command)
                .help("⌘↩")
            }

            if model.status.hasConflicts {
                HStack(spacing: 4) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 10))
                    Text("请先解决所有冲突再提交")
                        .font(ArvelloStyle.caption)
                }
                .foregroundStyle(.orange)
            } else if model.status.stagedCount == 0 && !model.amendLastCommit {
                Text("暂存改动后按 ⌘↩ 提交")
                    .font(ArvelloStyle.caption)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(ArvelloStyle.Space.md)
    }

    @ViewBuilder
    private var aiCommitControl: some View {
        if model.isGeneratingCommitMessage {
            HStack(spacing: 5) {
                ProgressView().controlSize(.mini)
                Button("取消") { model.cancelCommitMessageGeneration() }
                    .buttonStyle(.borderless)
                    .font(.system(size: 10.5))
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(.regularMaterial, in: Capsule())
            .help("取消生成")
        } else {
            Button { confirmAndGenerate() } label: {
                Image(systemName: model.hasGeneratedCommitMessage ? "arrow.clockwise" : "sparkles")
                    .font(.system(size: 11))
                    .padding(4)
            }
            .buttonStyle(.borderless)
            .background(.regularMaterial, in: Circle())
            .disabled(model.pendingDraft != nil || !model.isAICommitEnabled || model.status.stagedCount == 0 || !model.hasValidStatus || model.activity != nil)
            .help(aiCommitHelp)
        }
    }

    private var aiCommitHelp: String {
        if !model.isAICommitEnabled {
            return String(localized: "AI 生成功能已关闭，请在 Arvello 设置中开启。")
        }
        if model.status.stagedCount == 0 { return String(localized: "先暂存一些改动。") }
        return model.hasGeneratedCommitMessage ? String(localized: "重新生成提交信息") : String(localized: "用 AI 生成提交信息")
    }

    @MainActor
    private func confirmAndGenerate() {
        if !model.commitMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // 这里选择覆盖前确认：提交框表达的是一份最终草稿，追加多个候选会模糊提交边界。
            let alert = NSAlert()
            alert.messageText = String(localized: "替换已有的提交信息？")
            alert.informativeText = String(localized: "AI 生成的草稿会替换输入框里的现有内容。")
            alert.alertStyle = .warning
            alert.addButton(withTitle: String(localized: "替换并生成"))
            alert.addButton(withTitle: String(localized: "取消"))
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        isFocused = false
        model.startCommitMessageGeneration()
    }

}

extension NSAlert {
    /// 回车保留当前内容，只有明确选择「丢弃」才执行写操作。
    func configureDiscardConfirmation() {
        alertStyle = .warning
        let cancel = addButton(withTitle: String(localized: "取消"))
        cancel.keyEquivalent = "\r"
        let discard = addButton(withTitle: String(localized: "丢弃"))
        discard.hasDestructiveAction = true
        discard.keyEquivalent = ""
    }
}
