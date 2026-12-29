import Foundation

extension WorktreeModel {
    // MARK: - 暂存

    /// 文件名没通过 UTF-8 解码的条目，Arvello 拿到的路径与磁盘真实字节不一致，
    /// 任何按路径的 git 操作都会失配。界面已禁用入口，这里再兜一层，
    /// 防止其他调用路径漏掉。
    func decodableGuardFails(_ change: FileChange, action: String) -> Bool {
        guard change.hasUndecodableName else { return false }
        app?.report(
            title: String(localized: "无法\(action)「\(change.displayName)」"),
            detail: String(localized: "这个文件名包含无法按 UTF-8 解码的字节，Arvello 拿到的路径与磁盘上的真实名字不一致，按路径操作都会失败。请在终端中处理该文件。"),
            repository: repository, context: failureContext
        )
        return true
    }

    func stage(_ change: FileChange) async {
        await stage([change])
    }

    func stage(_ changes: [FileChange]) async {
        let changes = changes.filter { $0.unstaged != nil && !$0.isConflicted }
        guard canOperate(on: changes, action: String(localized: "暂存")) else { return }
        await mutate(Self.fileOperationLabel(String(localized: "暂存"), changes: changes)) {
            try await self.git.stage(paths: changes.map(\.path), in: self.path)
        }
    }

    func stageAll() async {
        // 按列表中的有效路径操作，避免把冲突或无法解码的文件一起暂存。
        await stage(status.changes.filter { !$0.hasUndecodableName })
    }

    func unstage(_ change: FileChange) async {
        await unstage([change])
    }

    func unstage(_ changes: [FileChange]) async {
        let changes = changes.filter { $0.isStaged && !$0.isConflicted }
        guard canOperate(on: changes, action: String(localized: "取消暂存")) else { return }
        await mutate(Self.fileOperationLabel(String(localized: "取消暂存"), changes: changes)) {
            try await self.git.unstage(paths: changes.flatMap(Self.unstagePaths), in: self.path)
        }
    }

    func unstageAll() async {
        await unstage(status.changes.filter { !$0.hasUndecodableName })
    }

    private static func unstagePaths(for change: FileChange) -> [String] {
        // 重命名要恢复旧路径删除；复制只取消新增，不能连来源文件的改动一起撤掉。
        guard change.staged == .renamed, let originalPath = change.originalPath else { return [change.path] }
        return [originalPath, change.path]
    }

    func discard(_ change: FileChange) async {
        await discard([change])
    }

    func discard(_ changes: [FileChange]) async {
        let changes = changes.filter { $0.unstaged != nil && !$0.isConflicted }
        guard canOperate(on: changes, action: String(localized: "丢弃")) else { return }
        let trackedPaths = changes.filter { $0.unstaged != .untracked }.flatMap { change in
            // 只恢复工作区侧重命名的来源；已暂存的重命名来源已不在索引中。
            if change.unstaged == .renamed, let originalPath = change.originalPath {
                return [originalPath, change.path]
            }
            return [change.path]
        }
        let untrackedPaths = changes.filter { $0.unstaged == .untracked }.map(\.path)
        await mutate(Self.fileOperationLabel(String(localized: "丢弃"), changes: changes)) {
            try await self.git.discard(paths: trackedPaths, untracked: untrackedPaths, in: self.path)
        }
    }

    private func canOperate(on changes: [FileChange], action: String) -> Bool {
        guard activity == nil, !changes.isEmpty else { return false }
        if let invalid = changes.first(where: \.hasUndecodableName) {
            return !decodableGuardFails(invalid, action: action)
        }
        return true
    }

    private static func fileOperationLabel(_ action: String, changes: [FileChange]) -> String {
        changes.count == 1
            ? "\(action) \(changes[0].displayName)"
            : String(localized: "\(action)所选的 \(changes.count) 个文件")
    }

    // MARK: - 分行暂存

    func toggleLine(_ line: DiffLine, extendingSelection: Bool = false) {
        guard line.kind == .addition || line.kind == .deletion else { return }
        // Shift 点击：从锚点选到这一行（中间的增删行全部选中，上下文行跳过）。
        // 连续十几行改动一行行点是最累的交互，这里是体验的大头。
        if extendingSelection, let anchor = selectionAnchorLineID, anchor != line.id {
            selectedLines.formUnion(Self.changedLineIDs(in: diff, between: anchor, and: line.id))
            return
        }
        selectionAnchorLineID = line.id
        if selectedLines.contains(line.id) {
            selectedLines.remove(line.id)
        } else {
            selectedLines.insert(line.id)
        }
    }

    /// 两个行 id 之间（同一文件内）的所有增删行。id 是解析顺序号，
    /// 天然按文档顺序递增；限定同文件避免跨文件误伤。
    static func changedLineIDs(in diff: [FileDiff]?, between a: Int, and b: Int) -> [Int] {
        let lo = min(a, b), hi = max(a, b)
        guard let diff else { return [] }
        for file in diff {
            let lines = file.hunks.flatMap(\.lines)
            guard let first = lines.first, let last = lines.last,
                  lo >= first.id, hi <= last.id else { continue }
            return lines
                .filter { ($0.kind == .addition || $0.kind == .deletion) && $0.id >= lo && $0.id <= hi }
                .map(\.id)
        }
        return []
    }

    /// 整块勾上 / 取消。逐行点在大 hunk 上太累，而「这一块整个要」是最常见的意图。
    func toggleHunk(_ hunk: DiffHunk) {
        let changed = hunk.lines.filter { $0.kind == .addition || $0.kind == .deletion }.map(\.id)
        guard !changed.isEmpty else { return }
        selectionAnchorLineID = changed.first
        if changed.allSatisfy(selectedLines.contains) {
            selectedLines.subtract(changed)
        } else {
            selectedLines.formUnion(changed)
        }
    }

    /// 一键选中当前文件的全部改动行。有的文件几十个分散的小改动，
    /// 「除了某几行全要」的快捷路径是先全选再取消那几行。
    func selectAllChangesInCurrentFile() {
        guard let diff else { return }
        let ids = diff.flatMap { file in
            file.hunks.flatMap(\.lines)
                .filter { $0.kind == .addition || $0.kind == .deletion }
                .map(\.id)
        }
        guard !ids.isEmpty else { return }
        selectedLines.formUnion(ids)
        selectionAnchorLineID = ids.first
    }

    // MARK: - 键盘浏览

    /// 键盘浏览用的文件顺序：冲突 → 暂存 → 未暂存，与变更列表的分区一致，
    /// [ / ] 按这个顺序在文件间跳。
    struct ChangeRowRef: Hashable {
        var path: String
        var side: DiffSide
    }

    static func orderedChangeRows(_ status: WorktreeStatus) -> [ChangeRowRef] {
        var rows: [ChangeRowRef] = []
        for change in status.changes where change.isConflicted {
            rows.append(ChangeRowRef(path: change.path, side: .worktree))
        }
        for change in status.changes where !change.isConflicted && change.staged != nil {
            rows.append(ChangeRowRef(path: change.path, side: .staged))
        }
        for change in status.changes where !change.isConflicted && change.unstaged != nil {
            rows.append(ChangeRowRef(path: change.path, side: .worktree))
        }
        return rows
    }

    /// [ / ]：跳到相邻的文件。当前选中行不在列表里（比如刚被暂存掉）时，
    /// 就近落在同名文件上，浏览的连贯感不断。
    func selectNeighboringChange(offset: Int) {
        let rows = Self.orderedChangeRows(status)
        guard !rows.isEmpty else { return }
        let index: Int
        if let current = rows.firstIndex(where: { $0.path == selectedPath && $0.side == diffSide })
            ?? rows.firstIndex(where: { $0.path == selectedPath }) {
            index = min(max(current + offset, 0), rows.count - 1)
        } else {
            index = offset > 0 ? 0 : rows.count - 1
        }
        diffSide = rows[index].side
        selectedPath = rows[index].path
    }

    /// Space：勾/取消「光标」所在整块。光标 = 上次点选的行；
    /// 没点过就落在当前文件的第一个有改动的 hunk 上。
    func toggleCurrentHunk() {
        guard let diff, selectedChange?.isConflicted != true else { return }
        var target: DiffHunk?
        if let anchor = selectionAnchorLineID {
            target = Self.hunk(containingLineID: anchor, in: diff)
        }
        if target == nil {
            target = diff.first { $0.id == selectedPath }?
                .hunks.first { hunk in hunk.lines.contains { $0.kind == .addition || $0.kind == .deletion } }
        }
        guard let hunk = target else { return }
        toggleHunk(hunk)
    }

    /// 找到包含指定行的 hunk（键盘光标定位用）。
    static func hunk(containingLineID id: Int, in diff: [FileDiff]) -> DiffHunk? {
        for file in diff {
            for hunk in file.hunks where hunk.lines.contains(where: { $0.id == id }) {
                return hunk
            }
        }
        return nil
    }

    /// 展开未更改区域：按当前查看的一侧读取真实文件内容。
    /// 工作区侧直接读磁盘；暂存区侧读 index 里的版本 ——
    /// 工作区可能已经改得跟暂存区不一样了，不能拿磁盘内容充数。
    func unchangedLines(path: String, startLine: Int, count: Int) async -> [String]? {
        // 防御性上限：LazyVStack 扛得住大行数，但不能让一次误点
        // 把一个 50 万行的文件全吞进内存。
        guard count > 0, count <= 100_000 else { return nil }
        do {
            let raw: String
            if diffSide == .staged {
                raw = try await stagedContent(of: path)
            } else if let data = await readEditorFile(at: worktree.path.appendingPathComponent(path)),
                      let text = String(data: data, encoding: .utf8) {
                // 远程工作树经 ssh 读，本机读盘 —— 严格 UTF-8，解不出来按没有处理。
                raw = text
            } else {
                return nil
            }
            // 逐行剥离 CRLF；文件末尾的换行会多切出一个空尾元素，不影响切片。
            let lines = raw.split(separator: "\n", omittingEmptySubsequences: false).map { sub -> String in
                let text = String(sub)
                return text.hasSuffix("\r") ? String(text.dropLast()) : text
            }
            let start = startLine - 1
            guard start >= 0, start + count <= lines.count else { return nil }
            return Array(lines[start..<(start + count)])
        } catch {
            return nil
        }
    }

    /// 暂存区里某个文件的内容。不走 `git show :<path>` 简写：文件名本身含 `:`
    /// 时（`a:b.swift`）会被当成 `:<stage>:<path>` 语法解析失败。改由 ls-files
    /// 按 `--` + 字面路径拿到 blob SHA，再用 cat-file 取内容，任意文件名都成立。
    private func stagedContent(of path: String) async throws -> String {
        let listing = try await git.run(
            ["--literal-pathspecs", "ls-files", "--stage", "--", path], in: worktree.path
        )
        // 输出形如 `100644 <sha> 0\ta b.txt`；文件不在索引里时为空。
        let fields = listing.trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: "\t").first?
            .components(separatedBy: " ") ?? []
        guard fields.count >= 2, !fields[1].isEmpty else { return "" }
        return try await git.run(["cat-file", "blob", fields[1]], in: worktree.path)
    }

    func hunkSelectionState(_ hunk: DiffHunk) -> HunkSelection {
        let changed = hunk.lines.filter { $0.kind == .addition || $0.kind == .deletion }.map(\.id)
        guard !changed.isEmpty else { return .none }
        let picked = changed.filter(selectedLines.contains).count
        if picked == 0 { return .none }
        return picked == changed.count ? .all : .partial
    }

    enum HunkSelection { case none, partial, all }

    /// 保留用户想看的侧；如果这一侧已经没有内容，就切到仍有内容的另一侧。
    nonisolated static func validDiffSide(for change: FileChange, preferred: DiffSide) -> DiffSide {
        if preferred == .staged, change.staged != nil { return .staged }
        if preferred == .worktree, change.unstaged != nil { return .worktree }
        return change.staged != nil ? .staged : .worktree
    }

    var selectedLineCount: Int { selectedLines.count }

    /// 选中的行能不能做分行操作。二进制文件和未跟踪文件没有可裁的补丁，冲突文件的 combined diff 也不行。
    var canApplySelectedLines: Bool {
        guard !selectedLines.isEmpty, activity == nil, selectedChange?.isConflicted != true else { return false }
        guard let diff, diff.contains(where: { !$0.isBinary && !$0.hunks.isEmpty }) else { return false }
        return selectedChange?.unstaged != .untracked
    }

    /// 把选中的行暂存 / 取消暂存。方向由当前看的是哪一侧决定：
    /// 看工作区就是「加进索引」，看暂存区就是「从索引撤掉」。
    func applySelectedLines() async {
        let staged = diffSide == .staged
        await applyPatch(
            direction: staged ? .reverse : .forward,
            cached: true,
            reverse: staged,
            label: staged ? String(localized: "取消暂存选中行") : String(localized: "暂存选中行")
        )
    }

    /// 丢弃工作区里选中的行。不可撤销，调用方必须先确认过。
    func discardSelectedLines() async {
        await applyPatch(direction: .reverse, cached: false, reverse: true, label: String(localized: "丢弃选中行"))
    }

    private func applyPatch(
        direction: PatchBuilder.Direction,
        cached: Bool,
        reverse: Bool,
        label: String
    ) async {
        guard let diff else { return }
        activity = String(localized: "正在\(label)…")
        defer { activity = nil }

        do {
            // 合并成单个补丁一次应用：git apply 对整个输入 all-or-nothing，
            // 多文件场景不会再留下「前几个文件已生效、后面的失败了」的半完成状态。
            if let combined = PatchBuilder.multiFilePatch(
                for: diff, selecting: selectedLines, direction: direction
            ) {
                try await git.applyPatch(combined, in: path, cached: cached, reverse: reverse)
            }
            selectedLines.removeAll()
        } catch {
            app?.report(title: String(localized: "\(label)失败"), error: error, repository: repository, context: failureContext)
        }
        await refreshChanges()
    }
}
