import Foundation

enum GitWorkflowOutcome: Sendable, Equatable {
    case succeeded
    case conflicted
    case failed

    var isSuccess: Bool { self == .succeeded }
    var enteredConflict: Bool { self == .conflicted }
}

extension WorktreeModel {
    // MARK: - 贮藏

    func loadStashes() async throws -> [StashEntry] {
        guard activity == nil else { throw WorkflowError.busy }
        return try await git.stashList(in: path)
    }

    func stashShow(ref: String) async throws -> [FileDiff] {
        guard activity == nil else { throw WorkflowError.busy }
        return try await git.stashShow(ref: ref, in: path)
    }

    @discardableResult
    func pushStash(message: String? = nil, includeUntracked: Bool = true) async -> Bool {
        await performAction(String(localized: "新建贮藏")) {
            guard try await git.stashPush(message: message, includeUntracked: includeUntracked, in: path) else {
                throw WorkflowError.nothingToStash
            }
            await refresh()
            await repository?.refresh(loadForgeMetadata: false)
        }
    }

    @discardableResult
    func applyStash(ref: String) async -> GitWorkflowOutcome {
        await performWorkflow(String(localized: "应用贮藏")) {
            try await git.stashApply(ref: ref, in: path)
        }
    }

    @discardableResult
    func popStash(ref: String) async -> GitWorkflowOutcome {
        await performWorkflow(String(localized: "弹出贮藏"), conflictDetail: String(localized: "该贮藏条目仍保留，未被删除。请在变更视图的「冲突」区解决冲突。")) {
            try await git.stashPop(ref: ref, in: path)
        }
    }

    @discardableResult
    func dropStash(ref: String) async -> Bool {
        await performAction(String(localized: "删除贮藏")) {
            try await git.stashDrop(ref: ref, in: path)
            await refresh()
        }
    }

    // MARK: - 提交与合并

    @discardableResult
    func mergeBranch(_ branch: String) async -> GitWorkflowOutcome {
        await performWorkflow(RepositoryOperation.merge.verb, operation: .merge) {
            try await git.mergeBranch(branch, in: path)
        }
    }

    @discardableResult
    func cherryPick(revision: String) async -> GitWorkflowOutcome {
        await performWorkflow(RepositoryOperation.cherryPick.verb, operation: .cherryPick) {
            try await git.cherryPick(revision: revision, in: path)
        }
    }

    @discardableResult
    func revertCommit(revision: String) async -> GitWorkflowOutcome {
        await performWorkflow(RepositoryOperation.revert.verb, operation: .revert) {
            try await git.revert(revision: revision, in: path)
        }
    }

    @discardableResult
    func reset(to revision: String, mode: GitClient.ResetMode) async -> Bool {
        await performAction(String(localized: "重置")) {
            try await git.reset(to: revision, mode: mode, in: path)
            await refresh()
            await repository?.refresh(loadForgeMetadata: false)
        }
    }

    @discardableResult
    func undoLastCommit() async -> Bool {
        guard activity == nil else { return false }
        activity = String(localized: "正在检查上一个提交…")
        let hasParent = await git.refExists("HEAD~1", in: path)
        activity = nil
        guard hasParent else {
            app?.report(title: String(localized: "无法撤回提交"), detail: String(localized: "当前分支没有可撤回的上一个提交（可能是初始提交）"),
                        repository: repository, context: failureContext)
            return false
        }
        return await reset(to: "HEAD~1", mode: .soft)
    }

    // MARK: - 分支与工作树

    @discardableResult
    func switchBranch(_ name: String) async -> Bool {
        await performAction(String(localized: "切换分支")) {
            try await git.switchBranch(name, in: path)
            await repository?.refresh(loadForgeMetadata: false)
            await refresh()
        }
    }

    @discardableResult
    func renameCurrentBranch(to newName: String) async -> Bool {
        guard activity == nil else { return false }
        guard let branch = worktree.branch else {
            app?.report(title: String(localized: "无法重命名分支"), detail: String(localized: "当前处于游离 HEAD 状态，请先切换到本地分支。"),
                        repository: repository, context: failureContext)
            return false
        }
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            app?.report(title: String(localized: "无法重命名分支"), detail: String(localized: "请输入新的分支名。"), repository: repository, context: failureContext)
            return false
        }
        if trimmed == branch { return true }
        return await performAction(String(localized: "重命名分支")) {
            try await git.renameBranch(from: branch, to: trimmed, in: path)
            await repository?.refresh(loadForgeMetadata: false)
            await refresh()
        }
    }

    @discardableResult
    func moveCurrentWorktree(to destination: URL) async -> Bool {
        guard activity == nil else { return false }
        guard !worktree.isPrimary else {
            app?.report(title: String(localized: "无法移动工作树"), detail: String(localized: "主工作树不能移动。"), repository: repository, context: failureContext)
            return false
        }
        return await performAction(String(localized: "移动工作树")) {
            try await git.moveWorktree(from: path, to: destination, in: repository?.root ?? path)
            await repository?.refresh(loadForgeMetadata: false)
        }
    }

    // MARK: - 操作状态与反馈

    private enum WorkflowError: LocalizedError {
        case busy
        case nothingToStash

        var errorDescription: String? {
            switch self {
            case .busy: String(localized: "工作树正在执行其他操作，请稍后重试。")
            case .nothingToStash: String(localized: "工作区没有可贮藏的改动。")
            }
        }
    }

    private func performAction(_ label: String, action: () async throws -> Void) async -> Bool {
        guard activity == nil else { return false }
        activity = String(localized: "正在\(label)…")
        defer { activity = nil }
        do {
            try await action()
            return true
        } catch WorkflowError.nothingToStash {
            app?.report(title: String(localized: "没有可贮藏的改动"), detail: String(localized: "请检查工作区改动及是否包含未跟踪文件。"),
                        repository: repository, context: failureContext)
        } catch {
            app?.report(title: String(localized: "\(label)失败"), error: error, repository: repository, context: failureContext)
        }
        return false
    }

    /// 贮藏冲突只写入索引，没有合并、拣选或回退的操作标记。
    private func performWorkflow(
        _ label: String, operation: RepositoryOperation? = nil,
        conflictDetail: String = String(localized: "请在变更视图的「冲突」区解决冲突。"),
        action: () async throws -> Void
    ) async -> GitWorkflowOutcome {
        guard activity == nil else { return .failed }
        activity = String(localized: "正在\(label)…")
        defer { activity = nil }
        do {
            try await action()
        } catch {
            await refresh()
            let conflicted = operation.map { status.operation == $0 } ?? status.hasConflicts
            guard conflicted else {
                app?.report(title: String(localized: "\(label)失败"), error: error, repository: repository, context: failureContext)
                return .failed
            }
            let detail = operation == nil ? conflictDetail : String(localized: "请在变更视图的「冲突」区解决冲突后点击「继续」，或点击「中止」取消操作。")
            app?.report(title: String(localized: "\(label)遇到冲突"), detail: detail, repository: repository, context: failureContext)
            if operation != nil { await repository?.refresh(loadForgeMetadata: false) }
            return .conflicted
        }
        await refresh()
        await repository?.refresh(loadForgeMetadata: false)
        return .succeeded
    }
}
