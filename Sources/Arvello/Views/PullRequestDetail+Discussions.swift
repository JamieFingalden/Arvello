import AppKit
import SwiftUI

extension PullRequestDetailView {
    // MARK: - 评审

    func openDiscussion(location: ReviewLocation? = nil, body: String = "") {
        session.open(location: location, head: diffHead, body: body)
        draftError = nil
        showsDiscussionComposer = true
    }

    var discussionComposer: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("添加讨论").font(.title3).fontWeight(.semibold)
            if let location = session.editing.location {
                Label("\(location.path):\(location.line) · \(location.isOldSide ? String(localized: "旧代码") : String(localized: "新代码"))", systemImage: "chevron.left.forwardslash.chevron.right")
                    .font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                Text("基于提交 \(session.editing.head.prefix(8))").font(.caption).foregroundStyle(.secondary)
            } else {
                Text("针对整个请求提出意见，支持 Markdown。")
                    .font(ArvelloStyle.body).foregroundStyle(.secondary)
            }
            if !session.editing.canPost(head: diffHead) {
                Label("草稿基于其他版本，请复制内容并在最新代码中重新选择行。", systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.orange)
            }
            TextEditor(text: $session.body)
                .font(.system(size: 13)).frame(minHeight: 160).padding(8)
                .overlay { RoundedRectangle(cornerRadius: 8).stroke(.separator, lineWidth: 0.5) }
                .disabled(isPostingDiscussion)
            if let draftError {
                Label(draftError, systemImage: "exclamationmark.triangle").font(ArvelloStyle.body).foregroundStyle(.red)
            }
            HStack {
                Button("取消") { showsDiscussionComposer = false }.keyboardShortcut(.cancelAction)
                Spacer()
                if isPostingDiscussion { ProgressView().controlSize(.small) }
                Button("发布讨论") { Task { await postDiscussion() } }
                    .buttonStyle(.borderedProminent).keyboardShortcut(.return, modifiers: .command)
                    .disabled(!session.editing.canPost(head: diffHead) || session.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .disabled(isPostingDiscussion)
        }
        .padding(ArvelloStyle.Space.section).frame(width: 580)
        .interactiveDismissDisabled(isPostingDiscussion)
    }

    private func postDiscussion() async {
        guard let forge = repository.forge, !isPostingDiscussion, session.editing.canPost(head: diffHead) else { return }
        isPostingDiscussion = true
        defer { isPostingDiscussion = false }
        do {
            try await forge.createDiscussion(number: current.number, body: session.body, location: session.editing.location,
                                             expectedHead: session.editing.head, in: repository.root)
            session.body = ""
            showsDiscussionComposer = false
            session.value.filter = .all
            session.value.tab = .review
            await reloadThreads()
        } catch { draftError = error.localizedDescription }
    }

    private func reply(to thread: ReviewThread, body: String) async -> Bool {
        guard let forge = repository.forge else { return false }
        do {
            try await forge.reply(number: current.number, thread: thread, body: body, in: repository.root)
            await reloadThreads()
            return true
        } catch {
            appModel.report(title: String(localized: "回复讨论失败"), error: error, repository: repository,
                            context: String(localized: "PR #\(current.number) · 讨论 \(thread.id) · \(current.url)"))
            return false
        }
    }

    private func resolve(_ thread: ReviewThread) async {
        guard let forge = repository.forge else { return }
        do {
            try await forge.setResolved(number: current.number, thread: thread, resolved: !thread.isResolved, in: repository.root)
            if let index = threads.firstIndex(where: { $0.id == thread.id }) {
                threads[index].isResolved.toggle()
            }
            await reloadThreads()
        } catch {
            appModel.report(title: String(localized: "更新讨论状态失败"), error: error, repository: repository,
                            context: String(localized: "PR #\(current.number) · 讨论 \(thread.id) · \(current.url)"))
        }
    }

    func locate(path: String, line: Int?, isOldSide: Bool = false) {
        guard let file = diffFiles.first(where: { $0.newPath == path || $0.oldPath == path || $0.displayPath == path }) else { return }
        session.value.file = file.id
        focusedDiffLineID = file.hunks.flatMap(\.lines).first { (isOldSide ? $0.oldNumber : $0.newNumber) == line }?.id
        session.value.tab = .code
    }

    func assessmentLocation(_ assessment: PullRequestAIReview.Assessment) -> ReviewLocation? {
        guard let path = assessment.file, let number = assessment.line,
              let file = diffFiles.first(where: { $0.newPath == path || $0.oldPath == path || $0.displayPath == path }),
              let line = file.hunks.flatMap(\.lines).first(where: { $0.newNumber == number }) else { return nil }
        return ReviewLocation(file: file, line: line, isOldSide: false)
    }

    @ViewBuilder
    var reviewSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("活动与讨论").font(ArvelloStyle.sectionTitle)
                if isLoadingThreads { ProgressView().controlSize(.mini) }
                Spacer()
                Picker("筛选讨论", selection: $session.value.filter) {
                    ForEach(ReviewSession.Filter.allCases, id: \.self) { filter in Text(filter.label).tag(filter) }
                }
                .labelsHidden().fixedSize().controlSize(.small)
                Button { Task { await reloadThreads() } } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.borderless).disabled(isLoadingThreads)
                Button("添加讨论") { openDiscussion() }.controlSize(.small)
            }

            if let aiReview {
                ForEach(Array(aiReview.discussionFindings.enumerated()), id: \.offset) { _, assessment in
                    aiReviewAssessment(assessment).id("ai-\(AIReviewAutomation.issueKey(assessment))")
                }
            }
            if let threadsError {
                HStack {
                    Label(threadsError, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    Button("重试") { Task { await reloadThreads() } }.disabled(isLoadingThreads)
                }
                .font(ArvelloStyle.body)
            }

            // 系统自动生成的记录（"assigned to @x"、"changed title"）数量很大
            // 且没有讨论价值，默认藏起来 —— 不然真正的评审意见会被淹掉。
            if visibleThreads.isEmpty && !isLoadingThreads && threadsError == nil {
                Text(session.value.filter == .all ? String(localized: "还没有讨论。") : String(localized: "没有符合筛选条件的讨论。"))
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
            } else {
                ForEach(visibleThreads) { thread in
                    ReviewThreadView(thread: thread, files: diffFiles,
                                     replyLabel: current.forge == .gitea || (current.forge == .github && !thread.isInline) ? String(localized: "引用回复") : String(localized: "回复"),
                                     replyText: Binding(get: { session.value.replies[thread.id] ?? "" },
                                                        set: { session.value.replies[thread.id] = $0.isEmpty ? nil : $0 }),
                                     onReply: { body in await reply(to: thread, body: body) },
                                     onResolve: { await resolve(thread) },
                                     onLocate: thread.filePath.map { path in { locate(path: path, line: thread.line, isOldSide: thread.isOldSide) } })
                        .id(thread.id)
                }
            }

            commentComposer
        }
    }

    private var commentComposer: some View {
        VStack(alignment: .leading, spacing: 6) {
            TextEditor(text: $session.value.comment)
                .disabled(isWorking)
                .font(ArvelloStyle.body)
                .scrollContentBackground(.hidden)
                .frame(height: 64)
                .padding(6)
                .background(ArvelloStyle.content, in: RoundedRectangle(cornerRadius: 7))
                .overlay(alignment: .topLeading) {
                    if session.value.comment.isEmpty {
                        Text("写点什么…")
                            .font(ArvelloStyle.body)
                            .foregroundStyle(.tertiary)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 12)
                            .allowsHitTesting(false)
                    }
                }
                .overlay { RoundedRectangle(cornerRadius: 7).stroke(.separator, lineWidth: 0.5) }

            HStack(spacing: 8) {
                Button("发表评论") { Task { await act(.comment) } }
                    .disabled(session.value.comment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isWorking)

                Button("要求修改") { Task { await act(.requestChanges) } }
                    .disabled(session.value.comment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isWorking)
                    .help(current.forge == .gitlab
                          ? "GitLab 没有独立的「要求修改」动作，会发一条带标记的评论"
                          : "提交一条 request changes 评审")

                Spacer()

                if viewerHasApprovedOverride ?? current.viewerHasApproved {
                    if current.forge == .gitlab {
                        Button {
                            Task { await act(.unapprove) }
                        } label: {
                            Label("撤销批准", systemImage: "checkmark.seal.fill")
                        }
                        .tint(.green)
                        .disabled(isWorking)
                    } else {
                        Label("已批准", systemImage: "checkmark.seal.fill")
                            .foregroundStyle(.green)
                    }
                } else {
                    Button {
                        Task { await act(.approve) }
                    } label: {
                        Label("批准", systemImage: "checkmark.seal")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.green)
                    .disabled(isWorking)
                }

                if isWorking { ProgressView().controlSize(.small) }
            }
        }
    }

    private enum ReviewAction { case comment, requestChanges, approve, unapprove }

    private func act(_ action: ReviewAction) async {
        guard let forge = repository.forge else { return }
        let expectedOrigin = repository.origin
        isWorking = true

        var label: String
        switch action {
        case .comment: label = String(localized: "发布评论")
        case .requestChanges: label = String(localized: "请求修改")
        case .approve: label = String(localized: "批准请求")
        case .unapprove: label = String(localized: "撤销批准")
        }

        let text = session.value.comment.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            switch action {
            case .comment:
                try await forge.comment(number: current.number, body: text, in: repository.root)
            case .requestChanges:
                try await forge.requestChanges(number: current.number, body: text, in: repository.root)
            case .approve:
                try await forge.approve(number: current.number, in: repository.root)
                viewerHasApprovedOverride = true
                // 批准时顺手把写了的评论也发出去，不然那段字会被静默丢掉。
                if !text.isEmpty {
                    label = String(localized: "发布评论（批准已成功）")
                    try await forge.comment(number: current.number, body: text, in: repository.root)
                }
            case .unapprove:
                try await forge.unapprove(number: current.number, in: repository.root)
                viewerHasApprovedOverride = false
            }
            switch action {
            case .unapprove:
                break
            case .comment, .requestChanges, .approve:
                session.value.comment = ""
            }
        } catch {
            isWorking = false
            appModel.report(title: String(localized: "\(label)失败"), error: error, repository: repository,
                            context: "PR #\(current.number) · \(current.url)")
            return
        }
        // 批准不会改变正文或讨论，本地 `didApprove` 已经足够立即收起按钮。
        // 只有真正新增了评论时才重载详情区。
        switch action {
        case .approve where !text.isEmpty:
            await reloadThreads()
        case .approve, .unapprove:
            break
        case .comment, .requestChanges:
            await reloadThreads()
        }
        isWorking = false

        // 审批状态只有详情接口知道；批准/撤销后把最新详情并回列表，
        // 不然行上永远亮着「未评审」。
        if action == .approve || action == .unapprove,
           let fresh = try? await forge.pullRequest(number: current.number, in: repository.root) {
            guard !Task.isCancelled, repository.origin == expectedOrigin else { return }
            detailed = fresh
            repository.mergeDetailIntoList(fresh, fromOrigin: expectedOrigin)
        }

        // 列表刷新不该占着操作按钮的 loading。批准状态已经在本地立即更新，
        // 评论区也已单独重载；列表里的汇总角标慢半拍在后台补齐即可。
        Task { await repository.refreshPullRequests() }
    }
}
