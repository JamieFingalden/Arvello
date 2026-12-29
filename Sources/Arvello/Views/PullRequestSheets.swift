import SwiftUI

/// 提 PR。会先把分支推上去，再调 `gh pr create`。
struct CreatePullRequestSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppModel.self) private var app
    let model: WorktreeModel

    @State private var title = ""
    @State private var body_ = ""
    @State private var base = ""
    @State private var isDraft = false
    @State private var isWorking = false
    @State private var createdURL: String?
    @State private var isGeneratingDescription = false
    @State private var generatedDiffNotice: String?
    @State private var canRetryDescriptionGeneration = false
    @State private var descriptionTask: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()

            if let createdURL {
                successView(createdURL)
            } else {
                form
                Divider()
                footer
            }
        }
        .frame(width: 560, height: 520)
        .onAppear(perform: prefill)
        .onDisappear { descriptionTask?.cancel() }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("创建 Pull Request")
                .font(.system(size: 15, weight: .semibold))
            HStack(spacing: 5) {
                Text(model.worktree.branch ?? "")
                    .font(.system(size: 11, design: .monospaced))
                Image(systemName: "arrow.right").font(.system(size: 9))
                Text(base.isEmpty ? "?" : base)
                    .font(.system(size: 11, design: .monospaced))
            }
            .foregroundStyle(.secondary)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var form: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                LabeledContent("目标分支") {
                    TextField("main", text: $base)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11.5, design: .monospaced))
                }

                LabeledContent("标题") {
                    TextField("", text: $title)
                        .textFieldStyle(.roundedBorder)
                }

                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text("描述")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                        Spacer()
                        descriptionGenerationControl
                    }
                    TextEditor(text: $body_)
                        .font(.system(size: 11.5, design: .monospaced))
                        .scrollContentBackground(.hidden)
                        .frame(height: 180)
                        .padding(6)
                        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 7))
                        .overlay {
                            RoundedRectangle(cornerRadius: 7).stroke(.separator, lineWidth: 0.5)
                        }

                    if !model.isAICommitEnabled {
                        HStack(spacing: 5) {
                            Text("AI 生成功能已关闭。")
                                .foregroundStyle(.secondary)
                            SettingsLink { Text("打开设置…") }
                                .buttonStyle(.link)
                        }
                        .font(.system(size: 10.5))
                    } else if let note = generatedDiffNotice {
                        Label(note, systemImage: "exclamationmark.triangle")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.orange)
                    } else if canRetryDescriptionGeneration {
                        Button("重试生成描述") { confirmAndGenerateDescription() }
                            .buttonStyle(.link)
                            .font(.system(size: 10.5))
                    }
                }

                if model.repository?.forgeKind != .gitea {
                    Toggle("创建为草稿", isOn: $isDraft)
                        .toggleStyle(.checkbox)
                        .font(.system(size: 11.5))
                        .help("草稿 PR 不会触发评审请求，也不能被合并")
                }

                if model.status.upstream == nil {
                    Label("这个分支还没推到远端。创建时会自动 push 并建立跟踪关系。",
                          systemImage: "info.circle")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else if model.status.ahead > 0 {
                    Label("本地领先远端 \(model.status.ahead) 个提交，请先推送后再创建评审。",
                          systemImage: "info.circle")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }

                if !model.status.isClean {
                    Label("工作区还有 \(model.status.changes.count) 个未提交的改动，它们不会进入这个 PR。",
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(18)
        }
    }

    private var footer: some View {
        HStack {
            if isWorking {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(model.activity ?? String(localized: "处理中…"))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            Button("取消") { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button("创建") {
                Task { await create() }
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(!canCreate || isWorking)
        }
        .padding(14)
    }

    @ViewBuilder
    private var descriptionGenerationControl: some View {
        if isGeneratingDescription {
            HStack(spacing: 5) {
                ProgressView().controlSize(.mini)
                Button("取消") { descriptionTask?.cancel() }
                    .buttonStyle(.borderless)
            }
            .font(.system(size: 10.5))
        } else {
            Button { confirmAndGenerateDescription() } label: {
                Label("AI 生成", systemImage: "sparkles")
            }
            .buttonStyle(.borderless)
            .font(.system(size: 10.5))
            .disabled(!model.isAICommitEnabled || base.trimmingCharacters(in: .whitespaces).isEmpty || isWorking)
            .help(descriptionGenerationHelp)
        }
    }

    private var descriptionGenerationHelp: String {
        if !model.isAICommitEnabled { return String(localized: "AI 生成功能已关闭，请在 Arvello 设置中开启。") }
        if base.trimmingCharacters(in: .whitespaces).isEmpty { return String(localized: "先填写目标分支。") }
        return String(localized: "根据这个 PR 的已提交改动生成描述")
    }

    private func successView(_ url: String) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 44))
                .foregroundStyle(.green)
            Text("PR 已创建")
                .font(.system(size: 15, weight: .semibold))
            Text(url)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .multilineTextAlignment(.center)

            HStack(spacing: 10) {
                Button("复制链接") { SystemActions.copyToPasteboard(url) }
                Button("在浏览器打开") { SystemActions.openInBrowser(url) }
                    .buttonStyle(.borderedProminent)
                Button("完成") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(30)
    }

    private var canCreate: Bool {
        !title.trimmingCharacters(in: .whitespaces).isEmpty
            && !base.trimmingCharacters(in: .whitespaces).isEmpty
            && base.trimmingCharacters(in: .whitespaces) != model.worktree.branch
    }

    private func prefill() {
        title = model.suggestedPullRequestTitle
        body_ = model.suggestedPullRequestBody
        base = model.repository?.defaultBranch ?? "main"
    }

    @MainActor
    private func confirmAndGenerateDescription() {
        guard !isGeneratingDescription else { return }
        if !body_.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let alert = NSAlert()
            alert.messageText = String(localized: "替换已有的 PR 描述？")
            alert.informativeText = String(localized: "AI 生成的描述会替换输入框里的现有内容。")
            alert.alertStyle = .warning
            alert.addButton(withTitle: String(localized: "替换并生成"))
            alert.addButton(withTitle: String(localized: "取消"))
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }

        let target = base.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return }
        let originalBody = body_
        isGeneratingDescription = true
        generatedDiffNotice = nil
        canRetryDescriptionGeneration = false
        descriptionTask = Task {
            do {
                let generated = try await model.generatePullRequestDescription(base: target)
                try Task.checkCancellation()
                guard body_ == originalBody,
                      base.trimmingCharacters(in: .whitespacesAndNewlines) == target else {
                    generatedDiffNotice = String(localized: "生成期间描述或目标分支已修改，已保留你的输入。")
                    isGeneratingDescription = false
                    descriptionTask = nil
                    return
                }
                body_ = generated.body
                generatedDiffNotice = generated.note
            } catch is CancellationError {
                // 用户取消时保留原有描述，不显示错误。
            } catch {
                canRetryDescriptionGeneration = AIGenerationFailure.isTimeout(error)
                app.report(title: String(localized: "AI PR 描述生成失败"), error: error, repository: model.repository,
                           context: String(localized: "\(model.failureContext) · 目标分支 \(target)"))
            }
            isGeneratingDescription = false
            descriptionTask = nil
        }
    }

    private func create() async {
        isWorking = true
        defer { isWorking = false }
        let url = await model.createPullRequest(
            title: title.trimmingCharacters(in: .whitespaces),
            body: body_,
            base: base.trimmingCharacters(in: .whitespaces),
            isDraft: isDraft
        )
        if let url {
            createdURL = url
        } else {
            // 失败原因已经通过 AppModel 的错误横幅显示了，这里只需要把弹窗关掉，
            // 让用户能看见那条横幅。
            dismiss()
        }
    }
}

// MARK: - 合并 PR

struct MergePullRequestSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppModel.self) private var appModel
    let repository: RepositoryModel
    let pullRequest: PullRequest

    @State private var strategy: MergeStrategy = .squash
    @State private var deleteBranch = true
    @State private var isWorking = false
    @State private var failure: String?
    /// 服务端因为冲突拒绝合并（或预检就知道有冲突），可以改在本地解决。
    @State private var conflictBlocked = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 3) {
                Text("合并 \(pullRequest.displayNumber)")
                    .font(.system(size: 15, weight: .semibold))
                Text(pullRequest.title)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            if pullRequest.checks.isFailing {
                Label("有检查未通过。合并前最好先确认一下。", systemImage: "xmark.circle.fill")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.red)
            }
            if pullRequest.review == .changesRequested {
                Label("有评审者要求修改。", systemImage: "exclamationmark.bubble.fill")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.orange)
            }
            if pullRequest.mergeable?.uppercased() == "CONFLICTING" {
                Label("跟目标分支有冲突，服务端无法自动合并。可以直接在本地解决并合并。", systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.red)
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("合并方式")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)

                ForEach(MergeStrategy.allCases) { option in
                    Button {
                        strategy = option
                    } label: {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: strategy == option ? "largecircle.fill.circle" : "circle")
                                .foregroundStyle(strategy == option ? Color.accentColor : .secondary)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(option.label).font(.system(size: 11.5, weight: .medium))
                                Text(option.detail).font(.system(size: 10)).foregroundStyle(.secondary)
                            }
                            Spacer()
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }

            Toggle("合并后删除远端分支", isOn: $deleteBranch)
                .toggleStyle(.checkbox)
                .font(.system(size: 11.5))

            if let failure {
                Text(failure)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if conflictBlocked || pullRequest.mergeable?.uppercased() == "CONFLICTING" {
                VStack(alignment: .leading, spacing: 7) {
                    Text("Arvello 会把请求的改动合入本地检出的「\(pullRequest.baseRefName)」分支：有冲突的文件会出现在变更视图的「冲突」区，解决后点「继续」完成合并；不想继续了随时「中止」，仓库回到合并前的样子。")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button {
                        Task { await mergeLocally() }
                    } label: {
                        Label("在本地解决并合并…", systemImage: "arrow.triangle.merge")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(isWorking)
                }
            }

            Spacer()

            HStack {
                if isWorking { ProgressView().controlSize(.small) }
                Spacer()
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("合并") {
                    Task { await merge() }
                }
                .buttonStyle(.borderedProminent)
                .disabled(isWorking)
            }
        }
        .padding(20)
        .frame(width: 480, height: 420)
    }

    private func merge() async {
        isWorking = true
        defer { isWorking = false }
        failure = nil

        guard let forge = repository.forge else {
            failure = String(localized: "无法识别这个仓库的托管平台。")
            return
        }
        do {
            try await forge.merge(
                number: pullRequest.number,
                strategy: strategy,
                deleteBranch: deleteBranch,
                in: repository.root
            )
        } catch {
            // 合并失败的原因（缺权限、检查未过、分支保护规则）都在托管平台 CLI 的报错里，
            // 直接显示在弹窗里而不是关掉窗口 —— 用户正要决定下一步怎么办。
            // 冲突是唯一能就地接手处理的：改走本地合并流程，别让用户
            // 对着一句英文原始报错束手无策。
            let message = error.localizedDescription
            if message.lowercased().contains("conflict") || message.contains("冲突") {
                conflictBlocked = true
                failure = String(localized: "服务端无法自动合并：这个请求和目标分支有冲突，需要在本地解决后再合并。原始报错：\(message)")
            } else {
                conflictBlocked = false
                failure = message
            }
            return
        }
        await finishMerge()
    }

    /// 服务端或本地合并成功后的收尾：关弹窗、刷新列表和缓存。
    private func finishMerge() async {
        repository.removePullRequest(number: pullRequest.number)
        appModel.removeCachedAIReview(
            for: repository.reviewRoot,
            pullRequestNumber: pullRequest.number,
            requestURL: pullRequest.url
        )
        dismiss()
        // 服务端已经合并成功就立刻关弹窗。后面的 fetch、分支和所有工作树
        // 状态刷新可能需要几秒，它们是同步本地视图，不应让用户一直守着 loading。
        await repository.fetch()
    }

    /// 改在本地合并：把 PR 的源提交合入目标分支的工作树。
    /// 冲突时不在这里解决 —— 把用户直接送到变更视图的冲突现场。
    private func mergeLocally() async {
        isWorking = true
        defer { isWorking = false }
        failure = nil

        do {
            switch try await repository.mergePullRequestLocally(pullRequest) {
            case .conflicted(let worktree):
                appModel.selection = .worktree(repository: repository.id, worktree: worktree)
                dismiss()
            case .mergedAndPushed:
                await finishMerge()
            }
        } catch {
            conflictBlocked = false
            failure = error.localizedDescription
        }
    }
}
