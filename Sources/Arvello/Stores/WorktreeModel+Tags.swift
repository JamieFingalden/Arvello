import Foundation

extension WorktreeModel {
    // MARK: - 标签

    /// 当前分支的最新提交（HEAD）。工具栏的「标签」按钮用它 —— 不能用
    /// 历史列表的第一条：列表可能正被筛选条件或别的分支过滤着。
    func headCommit() async -> CommitSummary? {
        (try? await git.log(in: path, limit: 1))?.first
    }

    /// 下一个版本号候选：现有标签里最高的版本号末段 +1（v0.1.1 → v0.1.2）。
    /// 仓库里还没有版本号样子的标签时返回 nil，弹窗保持空输入。
    func suggestedTagName() async -> String? {
        await VersionTag.suggestedNext(after: git.tags(in: path))
    }

    func generateTagMessage(name: String, on commit: CommitSummary) async throws
        -> (message: String, note: String?) {
        guard isAICommitEnabled, let service = app?.aiService else { throw AIAPIError.invalidConfiguration }
        if location.isRemote, case .codex = service {
            throw CodexGenerationError.commandFailed(String(localized: "远程工作树的 AI 标签说明请使用兼容 API；Codex CLI 需要本地仓库目录。"))
        }
        return try await TagMessageGenerator.generate(
            in: path, name: name, commit: commit, git: git, service: service
        )
    }

    /// 标签名是否已被占用。建标签弹窗的即时校验用。
    func tagExists(_ name: String) async -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return await git.tagExists(trimmed, in: path)
    }

    /// 在指定提交上打标签。返回是否建成 —— 弹窗靠它决定要不要保持打开
    /// （重名、非法名字这类用户当场能改的问题不该把弹窗关掉）。
    func createTag(_ name: String, message: String, on commit: CommitSummary) async -> Bool {
        activity = String(localized: "正在创建标签 \(name)…")
        defer { activity = nil }
        do {
            try await git.createTag(name, message: message, at: commit.oid, in: path)
        } catch {
            app?.report(title: String(localized: "创建标签失败"), error: error, repository: repository, context: String(localized: "\(failureContext) · 标签 \(name) · 提交 \(commit.oid)"))
            return false
        }
        // 标签会出现在历史列表的引用角标上，刷一遍才看得见。
        await refresh()
        return true
    }

    /// 推送本地标签到指定远端。新建标签的弹窗和提交右键菜单共用这一条路。
    /// 不走 `mutate`：它拼错误标题的方式会让「origin」和「失败」贴在一起。
    func pushTag(_ name: String, to remote: NamedRemote) async {
        activity = String(localized: "正在推送标签 \(name) 到 \(remote.name)…")
        defer { activity = nil }
        do {
            try await git.pushTag(name, to: remote.name, in: path)
        } catch {
            app?.report(title: String(localized: "推送标签 \(name) 到 \(remote.name) 失败"), error: error, repository: repository, context: failureContext)
        }
        await refresh()
    }

    /// 删除本地标签。远端的同名标签不动。
    func deleteTag(_ name: String) async {
        await mutate(String(localized: "删除标签 \(name)"), refreshHistory: true) {
            try await self.git.deleteTag(name, in: self.path)
        }
    }
}
