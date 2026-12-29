import Foundation

extension WorktreeModel {
    // MARK: - PR

    /// 评审只能使用 origin 上已发布的当前分支；入口刷新和真正创建前共用这项检查。
    func refreshReviewSource() async {
        let requestID = UUID()
        reviewSourceRequestID = requestID
        reviewSource = nil
        guard let repository, repository.pullRequestUnavailableReason == nil,
              let origin = repository.origin, let branch = worktree.branch,
              !worktree.isDetached, branch != repository.defaultBranch else { return }

        let issue: String?
        do {
            let remoteOID = try await git.remoteBranchOID(branch, in: path)
            if let remoteOID {
                let localOID = try await git.run(["rev-parse", "--verify", "HEAD"], in: path)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                issue = localOID == remoteOID ? nil : String(localized: "本地分支与 origin/\(branch) 的提交不一致，请先同步后再提交评审。")
            } else {
                issue = String(localized: "origin 上不存在分支 \(branch)，它可能尚未推送或已被删除。请先明确推送分支，再提交评审。")
            }
        } catch is CancellationError {
            return
        } catch {
            issue = String(localized: "无法确认 origin/\(branch) 的状态，请检查连接后刷新重试。\n\(error.localizedDescription)")
        }
        guard !Task.isCancelled, reviewSourceRequestID == requestID,
              repository.origin == origin, worktree.branch == branch else { return }
        reviewSource = ReviewSource(branch: branch, origin: origin, issue: issue)
    }

    /// 头部那个评审按钮此刻该是什么。
    ///
    /// 刻意不返回一个光秃秃的 Bool：条件不满足时**按钮不能直接消失**。
    /// 一个说没就没的按钮会让人以为功能坏了或者自己点错了地方，
    /// 而真正的原因（在默认分支上 / 远端没登录 / 已经有 PR 了）界面上一个字都没提。
    /// 所以这里连原因一起给出来，视图把按钮留在原位、禁用掉、把原因放进提示。
    var pullRequestAction: PullRequestAction {
        if let linkedPullRequest { return .view(linkedPullRequest) }
        if let request = repository?.sidebarPullRequest(forBranch: worktree.branch), request.isActive { return .view(request) }

        guard let repository else { return .unavailable(String(localized: "仓库信息还没加载完。")) }
        let term = repository.reviewTerm

        if let reason = repository.pullRequestUnavailableReason {
            return .unavailable(reason)
        }
        guard let branch = worktree.branch, !worktree.isDetached else {
            return .unavailable(String(localized: "当前是游离 HEAD，没有分支可以提\(term)。先切到一个分支。"))
        }
        if branch == repository.defaultBranch {
            return .unavailable(
                String(localized: "当前在默认分支 \(branch) 上。\(term)要从另一个分支提出 —— ")
                + String(localized: "用工具栏的「新建工作树」开一个功能分支。")
            )
        }
        guard let source = reviewSource, source.branch == branch, source.origin == repository.origin else {
            return .unavailable(String(localized: "尚未确认 origin/\(branch) 的状态，正在检查或需要刷新重试。"))
        }
        if let issue = source.issue { return .unavailable(issue) }
        return .create(term: term)
    }

    enum PullRequestAction {
        case view(PullRequest)
        case create(term: String)
        case unavailable(String)
    }

    /// 创建前重新确认远端分支，不隐式推送，避免复活用户已经删除的分支。
    func createPullRequest(title: String, body: String, base: String, isDraft: Bool) async -> String? {
        guard activity == nil, let repository, let forge = repository.forge,
              let branch = worktree.branch else { return nil }
        let expectedOrigin = repository.origin

        activity = String(localized: "正在检查远端分支…")
        defer { activity = nil }

        await refreshReviewSource()
        guard !Task.isCancelled, repository.origin == expectedOrigin, worktree.branch == branch else { return nil }
        guard case .create = pullRequestAction else {
            if case .unavailable(let reason) = pullRequestAction {
                app?.report(title: String(localized: "无法提交评审"), detail: reason, repository: repository, context: failureContext)
            }
            return nil
        }

        activity = String(localized: "正在创建 PR…")
        do {
            let url = try await forge.createPullRequest(
                NewPullRequest(
                    title: title, body: body, base: base, head: branch, isDraft: isDraft
                ),
                in: path
            )
            await refresh()
            await repository.refreshPullRequests()
            return url
        } catch {
            app?.report(title: String(localized: "创建 PR 失败"), error: error, repository: repository, context: failureContext)
            return nil
        }
    }

    /// 提 PR 时的默认标题：优先用最新提交的标题，那几乎总是用户想要的。
    var suggestedPullRequestTitle: String {
        if let subject = commitsAheadOfBase.first?.subject, !subject.isEmpty { return subject }
        return worktree.branch ?? ""
    }

    /// 提 PR 时的默认正文：多个提交时把标题列成清单，单个提交就留空
    /// （标题已经说完了，正文再重复一遍是噪音）。
    var suggestedPullRequestBody: String {
        let ahead = commitsAheadOfBase
        guard ahead.count > 1 else { return "" }
        return ahead.map { "- \($0.subject)" }.joined(separator: "\n")
    }

    /// 相对上游领先的那些提交。没有上游时退回最近的提交列表。
    private var commitsAheadOfBase: [CommitSummary] {
        guard status.ahead > 0 else { return Array(commits.prefix(1)) }
        return Array(commits.prefix(status.ahead))
    }
}
