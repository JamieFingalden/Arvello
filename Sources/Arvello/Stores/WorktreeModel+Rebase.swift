import Foundation

extension WorktreeModel {
    // MARK: - 变基

    /// 变基的默认目标：优先当前分支的上游，其次 `origin/<默认分支>`。
    /// 「把我的分支同步到主干最新」是绝大多数变基的实际意图。
    var suggestedRebaseTarget: String? {
        if let upstream = status.upstream { return upstream }
        guard let repository else { return nil }
        if let defaultBranch = repository.defaultBranch {
            let remote = repository.remotes.first { $0.name == "origin" } ?? repository.remotes.first
            if let remote { return "\(remote.name)/\(defaultBranch)" }
            return defaultBranch
        }
        return nil
    }

    /// 变基会重放多少个提交、落后目标多少个提交。nil 表示目标引用不存在或算不出来。
    func rebasePreview(onto target: String) async -> GitClient.RebasePreview? {
        await git.rebasePreview(onto: target, in: path)
    }

    /// 开始变基。冲突导致中断**不算失败** —— 那是变基的正常分支，
    /// 界面会切到「变基进行中」的状态让用户解决。
    func rebase(onto target: String, autostash: Bool) async {
        activity = String(localized: "正在变基到 \(target)…")
        defer { activity = nil }
        do {
            try await git.rebase(onto: target, autostash: autostash, in: path)
        } catch {
            await refresh()
            // 停在冲突上时 git 也是非零退出。这时候不该报「失败」——
            // 用户接下来要做的是解决冲突，而不是以为操作没生效。
            if status.operation == .rebase {
                app?.report(
                    title: String(localized: "变基遇到冲突"),
                    detail: String(localized: "在「冲突」区把每个文件解决并标记为已解决，再点上方的「继续」；不想继续就点「中止」，仓库会回到变基前的样子。"),
                    repository: repository, context: failureContext
                )
            } else {
                app?.report(title: String(localized: "变基失败"), error: error, repository: repository, context: failureContext)
            }
            return
        }
        await refresh()
        await repository?.refresh()
    }

    /// 多步操作（合并 / 变基 / 拣选 / 回退）中途的继续、跳过、中止。
    func operationStep(_ step: GitClient.OperationStep) async {
        guard let operation = steppableOperation else { return }
        let label: String
        switch step {
        case .cont: label = String(localized: "继续\(operation.verb)")
        case .skip: label = String(localized: "跳过这个提交")
        case .abort: label = String(localized: "中止\(operation.verb)")
        }
        activity = String(localized: "正在\(label)…")
        defer { activity = nil }
        do {
            try await git.operationStep(step, of: operation, in: path)
        } catch {
            await refresh()
            // `--continue` 在还有未解决冲突时会拒绝，这是提醒不是故障。
            if status.operation == operation, step == .cont, status.hasConflicts {
                app?.report(
                    title: String(localized: "还有冲突没解决"),
                    detail: String(localized: "把「冲突」区里的每个文件解决并标记为已解决之后，再点「继续」。"),
                    repository: repository, context: failureContext
                )
            } else {
                app?.report(title: String(localized: "\(label)失败"), error: error, repository: repository, context: failureContext)
            }
            return
        }
        await refresh()
        await repository?.refresh()
    }

    func rebaseStep(_ step: GitClient.RebaseStep) async {
        await operationStep(step)
    }

    /// 正处在变基中途。
    var isRebasing: Bool { status.operation == .rebase }

    /// 正处在某个能从 Arvello 里「继续 / 中止」的多步操作中途。界面据此显示顶部那条横幅。
    var steppableOperation: RepositoryOperation? {
        guard let operation = status.operation, operation.isSteppable else { return nil }
        return operation
    }
}
