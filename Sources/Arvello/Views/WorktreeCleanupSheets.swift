import SwiftUI

/// 强制删除没有普通删除的合并保护，每次执行前都重新检查分支快照。
@MainActor
private func forceDelete(
    _ plan: BranchCleanupPlan, in repository: RepositoryModel, removedTree: Worktree? = nil
) async -> CleanupResult {
    let changed = CleanupResult(name: plan.name, success: false,
                                message: String(localized: "分支「\(plan.name)」的提交、保护或占用状态已变化或无法确认，未删除，请重新核实。"))
    do {
        guard plan.state == .unmerged, plan.repository == repository.id else { return changed }
        var current = try await repository.cleanupPlans(removing: nil).first { $0.name == plan.name }
        // 批量清理只列出上游已消失的分支。普通本地分支需要按原工作树的分支名查询，
        // 并额外排除原路径被重新检出的情况。
        if current == nil, let removedTree, !plan.upstreamIsGone {
            current = try await repository.cleanupPlans(removing: removedTree).first { $0.name == plan.name }
            let trees = try await repository.git.worktrees(in: repository.root)
            guard !trees.contains(where: { $0.branch == plan.name }) else { return changed }
        }
        guard let current, current.state == .unmerged, current.oid == plan.oid else { return changed }
        try Task.checkCancellation()
        try await repository.git.deleteBranchForce(plan.name, in: repository.root)
        return CleanupResult(name: plan.name, success: true, message: String(localized: "已强制删除本地分支"))
    } catch {
        return CleanupResult(name: plan.name, success: false, message: String(localized: "「\(plan.name)」\(error.localizedDescription)"))
    }
}

// MARK: - 删除工作树

struct RemoveWorktreeSheet: View {
    @Environment(\.dismiss) private var dismiss
    let repository: RepositoryModel
    let worktree: Worktree

    @State private var deleteBranch = false
    @State private var forceDeleteBranch = false
    @State private var force = false
    @State private var isWorking = false
    @State private var isDirty: Bool?
    @State private var plan: BranchCleanupPlan?
    @State private var reclaimPlan: WorktreeReclaimPlan?
    @State private var runTeardown = true
    @State private var trustTeardown = false
    @State private var skipTeardownOnFailure = false
    @State private var problem: String?
    @State private var result: CleanupResult?
    @State private var confirmForce = false

    private var teardownCommands: [WorktreeCommandSpec] {
        reclaimPlan?.teardownCommands ?? []
    }

    private var teardownTrusted: Bool {
        reclaimPlan?.teardownTrusted ?? true
    }

    private var needsTeardownTrust: Bool {
        runTeardown && !teardownCommands.isEmpty && !teardownTrusted && !trustTeardown
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("删除工作树「\(worktree.name)」？", systemImage: "trash")
                .font(.headline)
            Text(worktree.path.path)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(2).truncationMode(.middle)
            Text("将从磁盘移除目录。默认保留本地分支，可在以后重新检出。")
            if let branch = worktree.branch {
                Toggle("同时删除本地分支「\(branch)」", isOn: $deleteBranch)
                    .disabled(plan?.state != .merged)
                if let plan {
                    Text("\(plan.state.label) · \(plan.target?.label ?? String(localized: "未找到默认分支"))")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if plan?.state == .unmerged {
                    Toggle("强制删除未合并分支「\(branch)」（-D）", isOn: $forceDeleteBranch)
                        .foregroundStyle(.red)
                    Text("适用于已在远端压缩合并（squash-merge）的分支；强制删除后未合并提交将失去分支引用。")
                        .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
            }
            if worktree.isLocked {
                Label("请先解锁工作树。", systemImage: "lock.fill").foregroundStyle(.orange)
            } else if isDirty == true {
                Toggle("强制删除，并丢弃未提交的改动", isOn: $force).foregroundStyle(.red)
            } else if isDirty == nil && problem == nil {
                ProgressView("正在检查工作树…").controlSize(.small)
            }
            if !teardownCommands.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    Toggle("删除前执行清理命令（teardown，\(teardownCommands.count) 条）", isOn: $runTeardown)
                        .font(.callout)
                    ForEach(teardownCommands) { cmd in
                        Text("· \(cmd.name)：\(cmd.command)")
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .padding(.leading, 18)
                    }
                    if runTeardown && !teardownTrusted {
                        Toggle("信任上述清理前命令并允许执行", isOn: $trustTeardown)
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .padding(.leading, 18)
                        if needsTeardownTrust {
                            Text("请勾选信任清理前命令，或取消勾选「删除前执行清理命令」。")
                                .font(.caption)
                                .foregroundStyle(.orange)
                                .padding(.leading, 18)
                        }
                    }
                    if runTeardown {
                        Toggle("清理前命令失败时仍继续删除工作树", isOn: $skipTeardownOnFailure)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.leading, 18)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(ArvelloStyle.secondarySurface, in: RoundedRectangle(cornerRadius: ArvelloStyle.radius))
            }
            if let message = result?.message ?? problem {
                ScrollView {
                    Text(message).textSelection(.enabled).foregroundStyle(.orange)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            Spacer(minLength: 0)
            HStack {
                if isWorking { ProgressView().controlSize(.small) }
                Spacer()
                Button(result == nil ? String(localized: "取消") : String(localized: "关闭")) { dismiss() }.keyboardShortcut(.cancelAction)
                if result == nil {
                    Button("删除工作树", role: .destructive) {
                        if force || forceDeleteBranch { confirmForce = true } else { remove() }
                    }
                    .disabled(worktree.isLocked || isDirty == nil || (isDirty == true && !force) || needsTeardownTrust)
                }
            }
        }
        .disabled(isWorking)
        .interactiveDismissDisabled(isWorking)
        .padding(20)
        .frame(width: 500, height: preferredHeight)
        .alert("确认强制操作并删除工作树？", isPresented: $confirmForce) {
            Button("取消", role: .cancel) {}
            Button("确认删除", role: .destructive) { remove() }
        } message: {
            Text(confirmationMessage)
        }
        .task {
            guard let model = repository.worktreeModel(for: worktree.path) else {
                problem = String(localized: "找不到工作树，请刷新仓库后重试。")
                return
            }
            guard await model.refreshStatus() else {
                problem = model.statusReadError ?? String(localized: "工作树状态正在变化，请关闭后重新检查。")
                return
            }
            isDirty = !model.status.isClean
            do {
                let loaded = try await repository.lifecycle.reclaimPlans(for: [worktree], in: repository).first
                reclaimPlan = loaded
                plan = loaded?.branchPlan
                if let loaded {
                    runTeardown = !loaded.teardownCommands.isEmpty && loaded.teardownTrusted
                }
            } catch {
                if worktree.branch != nil {
                    do { plan = try await repository.cleanupPlans(removing: worktree).first }
                    catch { problem = String(localized: "无法验证合并状态，将保留分支。\(error.localizedDescription)") }
                }
            }
        }
    }

    private var preferredHeight: CGFloat {
        var height: CGFloat = 350
        if plan?.state == .unmerged { height += 90 }
        if !teardownCommands.isEmpty { height += 110 }
        return height
    }

    private var confirmationMessage: String {
        var lines = [String(localized: "将删除工作树「\(worktree.name)」。")]
        if force { lines.append(String(localized: "将丢弃所有未提交改动，无法通过 Git 恢复。")) }
        if forceDeleteBranch, let branch = worktree.branch {
            lines.append(String(localized: "将执行 branch -D 强制删除分支「\(branch)」，未合并提交将失去分支引用。请确认远端已压缩合并。"))
        } else if deleteBranch, let branch = worktree.branch {
            lines.append(String(localized: "将同时删除已合并分支「\(branch)」。"))
        }
        return lines.joined(separator: "\n")
    }

    private func remove() {
        isWorking = true
        let forced = forceDeleteBranch && plan?.state == .unmerged ? plan : nil
        let selected = forced == nil && deleteBranch && plan?.state == .merged ? plan : nil
        Task {
            defer { isWorking = false }
            if let reclaimPlan, runTeardown, !reclaimPlan.teardownCommands.isEmpty {
                let request = WorktreeReclaimRequest(
                    plan: reclaimPlan,
                    forceRemoveWorktree: force,
                    deleteBranch: selected != nil || forced != nil,
                    forceDeleteUnmergedBranch: forced != nil,
                    runTeardown: true,
                    skipTeardownOnFailure: skipTeardownOnFailure,
                    trustTeardownCommands: trustTeardown && !reclaimPlan.teardownTrusted
                )
                if let outcome = await repository.lifecycle.executeReclaim([request], in: repository).first {
                    if outcome.success {
                        dismiss()
                    } else {
                        result = outcome
                    }
                    return
                }
            }
            let outcome = await repository.removeWorktree(worktree, force: force, plan: selected)
            guard outcome.success else { result = outcome; return }
            if let forced {
                let deletion = await forceDelete(forced, in: repository, removedTree: worktree)
                await repository.refresh(loadForgeMetadata: false)
                guard deletion.success else {
                    result = CleanupResult(name: worktree.name, success: false,
                                           message: String(localized: "工作树已移除。强制删除分支失败：\(deletion.message)"))
                    return
                }
            }
            dismiss()
        }
    }
}

// MARK: - 清理分支

struct CleanupBranchesSheet: View {
    @Environment(\.dismiss) private var dismiss
    let repository: RepositoryModel

    @State private var plans: [BranchCleanupPlan] = []
    @State private var selected: Set<String> = []
    @State private var allowForceUnmerged = false
    @State private var forceSelected: Set<String> = []
    @State private var isWorking = false
    @State private var loading = true
    @State private var problem: String?
    @State private var results: [CleanupResult] = []
    @State private var confirming = false

    private var eligible: [BranchCleanupPlan] { plans.filter { $0.state == .merged } }
    private var mergedSelection: [BranchCleanupPlan] { eligible.filter { selected.contains($0.name) } }
    private var forcedSelection: [BranchCleanupPlan] {
        plans.filter { allowForceUnmerged && $0.state == .unmerged && forceSelected.contains($0.name) }
    }
    private var count: Int { mergedSelection.count + forcedSelection.count }

    private var confirmationMessage: String {
        let normal = mergedSelection.map(\.name).joined(separator: String(localized: "、"))
        guard !forcedSelection.isEmpty else { return normal }
        let forced = forcedSelection.map(\.name).joined(separator: String(localized: "、"))
        return String(localized: """
        普通删除（-d）：\(normal.isEmpty ? String(localized: "无") : normal)
        强制删除（-D）：\(forced)

        强制删除会使未合并提交失去分支引用。请逐一确认是否已在远端压缩合并。
        """)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 5) {
                Text("清理本地分支").font(.headline)
                Text("仅列出上游已消失的本地分支。默认只能删除已合并分支，压缩合并需要手动核实。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if let target = plans.first?.target {
                    Text("比较目标  \(target.label)").font(.caption.monospaced())
                }
                if results.isEmpty {
                    Toggle("显示并允许强制删除未合并/压缩合并分支（-D）", isOn: $allowForceUnmerged)
                        .foregroundStyle(.orange)
                        .onChange(of: allowForceUnmerged) {
                            if !allowForceUnmerged { forceSelected.removeAll() }
                        }
                }
            }.padding(18)
            Divider()
            Group {
                if loading {
                    ProgressView("正在检查分支…")
                } else if let problem {
                    ContentUnavailableView("无法检查分支", systemImage: "exclamationmark.triangle", description: Text(problem))
                } else if !results.isEmpty {
                    List(results) { result in
                        VStack(alignment: .leading) {
                            Label(result.name, systemImage: result.success ? "checkmark.circle" : "exclamationmark.triangle")
                            Text(result.message).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                    }
                } else if plans.isEmpty {
                    ContentUnavailableView("没有待检查的分支", systemImage: "checkmark.seal")
                } else {
                    List(plans) { plan in
                        let forced = allowForceUnmerged && plan.state == .unmerged
                        let names = forced ? $forceSelected : $selected
                        HStack {
                            Toggle(plan.name, isOn: Binding(
                                get: { names.wrappedValue.contains(plan.name) },
                                set: { if $0 { names.wrappedValue.insert(plan.name) } else { names.wrappedValue.remove(plan.name) } }
                            )).disabled(plan.state != .merged && !forced).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Text(plan.oid.prefix(8)).font(.caption.monospaced()).foregroundStyle(.secondary)
                            Text(plan.state.label).font(.caption)
                                .foregroundStyle(plan.state == .merged ? Color.secondary : Color.orange)
                            if forced { Badge(text: "-D", tint: .orange) }
                        }.padding(.vertical, 4)
                    }
                }
            }
            .listStyle(.inset)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            HStack {
                if !eligible.isEmpty && results.isEmpty {
                    Button(selected.count == eligible.count ? String(localized: "取消全选") : String(localized: "全选已合并")) {
                        selected = selected.count == eligible.count ? [] : Set(eligible.map(\.name))
                    }.buttonStyle(.borderless)
                }
                if isWorking { ProgressView().controlSize(.small) }
                Spacer()
                Button(results.isEmpty ? String(localized: "取消") : String(localized: "完成")) { dismiss() }.keyboardShortcut(.cancelAction)
                if results.isEmpty {
                    Button("删除 \(count) 个分支", role: .destructive) { confirming = true }
                        .disabled(count == 0)
                }
            }.padding(14)
        }
        .frame(width: 550, height: 420)
        .disabled(isWorking)
        .interactiveDismissDisabled(isWorking)
        .alert(forcedSelection.isEmpty ? String(localized: "确认删除 \(count) 个本地分支？") : String(localized: "警告：将强制删除未合并分支"), isPresented: $confirming) {
            Button("取消", role: .cancel) {}
            Button(forcedSelection.isEmpty ? String(localized: "删除") : String(localized: "确认强制删除"), role: .destructive) {
                isWorking = true
                let merged = mergedSelection
                let forced = forcedSelection
                Task {
                    var completed: [CleanupResult] = []
                    if !merged.isEmpty { completed = await repository.cleanup(merged) }
                    for plan in forced {
                        completed.append(await forceDelete(plan, in: repository))
                    }
                    if !forced.isEmpty { await repository.refresh(loadForgeMetadata: false) }
                    results = completed
                    isWorking = false
                }
            }
        } message: {
            Text(confirmationMessage)
        }
        .task {
            defer { loading = false }
            do { plans = try await repository.cleanupPlans() }
            catch { problem = error.localizedDescription }
        }
    }
}
