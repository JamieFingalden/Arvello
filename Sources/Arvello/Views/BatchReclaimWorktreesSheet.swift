import SwiftUI

// MARK: - 批量安全回收工作树

struct BatchReclaimWorktreesSheet: View {
    @Environment(\.dismiss) private var dismiss
    let repository: RepositoryModel
    let worktrees: [Worktree]

    @State private var isLoading = true
    @State private var isWorking = false
    @State private var loadError: String?
    @State private var plans: [WorktreeReclaimPlan] = []

    @State private var selectedIDs: Set<URL> = []
    @State private var deleteBranchIDs: Set<URL> = []
    @State private var forceDeleteBranchIDs: Set<URL> = []
    @State private var forceRemoveIDs: Set<URL> = []

    @State private var runTeardown = true
    @State private var trustTeardown = false
    @State private var skipTeardownOnFailure = false

    @State private var confirming = false
    @State private var results: [CleanupResult] = []

    private var teardownCommands: [WorktreeCommandSpec] {
        plans.first(where: { !$0.teardownCommands.isEmpty })?.teardownCommands ?? []
    }

    private var teardownTrusted: Bool {
        plans.first(where: { !$0.teardownCommands.isEmpty })?.teardownTrusted ?? true
    }

    private var needsTeardownTrust: Bool {
        runTeardown && !teardownCommands.isEmpty && !teardownTrusted && !trustTeardown
    }

    private var selectedPlans: [WorktreeReclaimPlan] {
        plans.filter { selectedIDs.contains($0.id) }
    }

    private var needsForceConfirmation: Bool {
        selectedPlans.contains {
            forceRemoveIDs.contains($0.id) || forceDeleteBranchIDs.contains($0.id)
        }
    }

    private var canExecute: Bool {
        guard !selectedPlans.isEmpty, !isWorking, !isLoading, !needsTeardownTrust else { return false }
        for plan in selectedPlans {
            if plan.worktree.isPrimary || plan.worktree.isLocked { return false }
            let blocksForce = plan.snapshot.risks.contains { risk in
                switch risk {
                case .uncommittedChanges, .statusUnknown: true
                default: false
                }
            }
            if blocksForce && !forceRemoveIDs.contains(plan.id) {
                return false
            }
        }
        return true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()

            Group {
                if isLoading {
                    ArvelloLoadingState(title: String(localized: "正在预演工作树回收计划…"))
                } else if let loadError {
                    ArvelloEmptyState(
                        title: String(localized: "无法生成回收计划"),
                        systemImage: "exclamationmark.triangle",
                        description: loadError,
                        isError: true
                    ) {
                        Button("重试") {
                            Task { await loadPlans() }
                        }
                    }
                } else if !results.isEmpty {
                    resultsView
                } else if plans.isEmpty {
                    ArvelloEmptyState(
                        title: String(localized: "没有待回收的工作树"),
                        systemImage: "checkmark.seal",
                        description: String(localized: "当前所选范围没有可回收的非主工作树。")
                    )
                } else {
                    plansList
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()
            footer
        }
        .frame(width: 640, height: 540)
        .disabled(isWorking)
        .interactiveDismissDisabled(isWorking)
        .task { await loadPlans() }
        .alert(needsForceConfirmation ? String(localized: "确认执行含强制选项的回收？") : String(localized: "确认回收 \(selectedPlans.count) 个工作树？"), isPresented: $confirming) {
            Button("取消", role: .cancel) {}
            Button(needsForceConfirmation ? String(localized: "确认强制回收") : String(localized: "确认回收"), role: .destructive) {
                Task { await execute() }
            }
        } message: {
            Text(confirmationMessage)
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("批量回收工作树")
                .font(ArvelloStyle.title)
            Text("默认仅预选「可安全回收」项。有未提交改动、未推送提交或状态未知的工作树需手动勾选确认。回收失败会保留工作树模型与提交草稿。")
                .font(ArvelloStyle.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var plansList: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: ArvelloStyle.Space.sm) {
                ForEach(plans) { plan in
                    planRow(plan)
                }

                if !teardownCommands.isEmpty {
                    teardownSection
                        .padding(.top, ArvelloStyle.Space.sm)
                }
            }
            .padding(16)
        }
    }

    private func planRow(_ plan: WorktreeReclaimPlan) -> some View {
        let id = plan.id
        let isSelected = selectedIDs.contains(id)
        let isBlockedByLockOrPrimary = plan.worktree.isPrimary || plan.worktree.isLocked
        let hasDirtyOrUnknown = plan.snapshot.risks.contains { risk in
            switch risk {
            case .uncommittedChanges, .statusUnknown: true
            default: false
            }
        }

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: ArvelloStyle.Space.sm) {
                Toggle(isOn: binding(for: id, in: $selectedIDs)) {
                    Text(repository.worktreeDisplayLabel(for: plan.worktree))
                        .font(ArvelloStyle.body.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .toggleStyle(.checkbox)
                .disabled(isBlockedByLockOrPrimary)

                Badge(text: plan.snapshot.phase.label, tint: plan.snapshot.isSafeToReclaim ? .purple : .orange)
                Badge(text: plan.snapshot.reclaimability.label, tint: plan.snapshot.isSafeToReclaim ? .green : .orange)
                Spacer()
                if let bytes = plan.snapshot.diskUsageBytes {
                    Text(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
                        .font(ArvelloStyle.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            Text(plan.worktree.path.path)
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.leading, 22)

            if !plan.snapshot.risks.isEmpty {
                HStack(spacing: 5) {
                    ForEach(plan.snapshot.risks, id: \.self) { risk in
                        Badge(text: risk.label, tint: risk.blocksSafeReclaim ? .red : .orange)
                    }
                }
                .padding(.leading, 22)
            }

            if isSelected && !isBlockedByLockOrPrimary {
                VStack(alignment: .leading, spacing: 4) {
                    if let branchPlan = plan.branchPlan {
                        if branchPlan.state == .merged {
                            Toggle("同时删除已合并分支「\(branchPlan.name)」（-d，同会话可恢复）", isOn: binding(for: id, in: $deleteBranchIDs))
                                .toggleStyle(.checkbox)
                                .font(ArvelloStyle.caption)
                        } else if branchPlan.state == .unmerged {
                            Toggle("强制删除未合并分支「\(branchPlan.name)」（-D）", isOn: binding(for: id, in: $forceDeleteBranchIDs))
                                .toggleStyle(.checkbox)
                                .font(ArvelloStyle.caption)
                                .foregroundStyle(.red)
                        } else {
                            Text("保留本地分支「\(branchPlan.name)」（\(branchPlan.state.label)）")
                                .font(ArvelloStyle.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    if hasDirtyOrUnknown {
                        Toggle("强制移除工作树（--force，丢弃未提交改动或忽略未知状态）", isOn: binding(for: id, in: $forceRemoveIDs))
                            .toggleStyle(.checkbox)
                            .font(ArvelloStyle.caption)
                            .foregroundStyle(.red)
                    }
                }
                .padding(.leading, 22)
                .padding(.top, 2)
            }
        }
        .padding(ArvelloStyle.Space.md)
        .background(ArvelloStyle.panelBackground, in: RoundedRectangle(cornerRadius: ArvelloStyle.radius))
        .overlay {
            RoundedRectangle(cornerRadius: ArvelloStyle.radius)
                .stroke(isSelected ? Color.accentColor.opacity(0.45) : ArvelloStyle.subtleBorder, lineWidth: isSelected ? 1 : 0.6)
        }
    }

    private var teardownSection: some View {
        VStack(alignment: .leading, spacing: ArvelloStyle.Space.xs) {
            Toggle("删除前执行清理命令（teardown，\(teardownCommands.count) 条）", isOn: $runTeardown)
                .font(ArvelloStyle.metadata.weight(.medium))

            ForEach(teardownCommands) { cmd in
                HStack(spacing: 6) {
                    Text(cmd.name)
                        .font(ArvelloStyle.caption.weight(.medium))
                    Text(cmd.command)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .padding(.leading, 20)
            }

            if runTeardown && !teardownTrusted {
                Label("这些清理前命令尚未受信任，未经确认不会执行。", systemImage: "shield.lefthalf.filled")
                    .font(ArvelloStyle.caption)
                    .foregroundStyle(.orange)
                    .padding(.leading, 20)
                Toggle("信任上述清理前命令并允许本次执行", isOn: $trustTeardown)
                    .font(ArvelloStyle.caption)
                    .foregroundStyle(.orange)
                    .padding(.leading, 20)
                if needsTeardownTrust {
                    Text("请勾选上方信任选项，或取消勾选「删除前执行清理命令」后再继续。")
                        .font(ArvelloStyle.caption)
                        .foregroundStyle(.orange)
                        .padding(.leading, 20)
                }
            }

            if runTeardown {
                Toggle("清理前命令失败时仍继续移除工作树", isOn: $skipTeardownOnFailure)
                    .font(ArvelloStyle.caption)
                    .foregroundStyle(.secondary)
                    .padding(.leading, 20)
            }
        }
        .padding(ArvelloStyle.Space.md)
        .background(ArvelloStyle.secondarySurface, in: RoundedRectangle(cornerRadius: ArvelloStyle.radius))
        .overlay {
            RoundedRectangle(cornerRadius: ArvelloStyle.radius)
                .stroke(ArvelloStyle.subtleBorder, lineWidth: 0.6)
        }
    }

    private var resultsView: some View {
        VStack(alignment: .leading, spacing: ArvelloStyle.Space.sm) {
            Text("回收结果")
                .font(ArvelloStyle.sectionTitle)
                .padding(.horizontal, 18)
                .padding(.top, 14)
            Text("已删除的「已合并」本地分支可在当前会话的「操作历史」中一键恢复。失败项均已保留。")
                .font(ArvelloStyle.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 18)

            List(results) { item in
                HStack(alignment: .top, spacing: ArvelloStyle.Space.sm) {
                    Image(systemName: item.success ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(item.success ? Color.green : Color.orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.name)
                            .font(ArvelloStyle.body.weight(.medium))
                        Text(item.message)
                            .font(ArvelloStyle.caption)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
                .padding(.vertical, 3)
            }
            .listStyle(.inset)
        }
    }

    private var footer: some View {
        HStack(spacing: ArvelloStyle.Space.sm) {
            if results.isEmpty && !plans.isEmpty {
                let safeIDs = Set(plans.filter { $0.snapshot.isSafeToReclaim && !$0.worktree.isPrimary && !$0.worktree.isLocked }.map(\.id))
                Button("仅选安全项") { selectedIDs = safeIDs }
                    .buttonStyle(.borderless)
                    .disabled(safeIDs.isEmpty)
            }
            if isWorking {
                ProgressView().controlSize(.small)
            }
            Spacer()
            Button(results.isEmpty ? String(localized: "取消") : String(localized: "完成")) { dismiss() }
                .keyboardShortcut(.cancelAction)
            if results.isEmpty {
                Button("回收 \(selectedPlans.count) 个工作树", role: .destructive) {
                    confirming = true
                }
                .disabled(!canExecute)
            }
        }
        .padding(14)
    }

    private var confirmationMessage: String {
        var lines = [String(localized: "将移除 \(selectedPlans.count) 个工作树：\(selectedPlans.map(\.worktree.name).joined(separator: String(localized: "、")))。")]
        if selectedPlans.contains(where: { forceRemoveIDs.contains($0.id) }) {
            lines.append(String(localized: "包含强制移除项（--force），未提交改动将无法通过 Git 恢复。"))
        }
        let forcedBranches = selectedPlans.compactMap { plan -> String? in
            guard forceDeleteBranchIDs.contains(plan.id), let name = plan.branchPlan?.name else { return nil }
            return name
        }
        if !forcedBranches.isEmpty {
            lines.append(String(localized: "将强制删除未合并分支（-D）：\(forcedBranches.joined(separator: String(localized: "、")))。"))
        }
        return lines.joined(separator: "\n")
    }

    private func binding(for id: URL, in set: Binding<Set<URL>>) -> Binding<Bool> {
        Binding(
            get: { set.wrappedValue.contains(id) },
            set: { included in
                if included { set.wrappedValue.insert(id) }
                else { set.wrappedValue.remove(id) }
            }
        )
    }

    private func loadPlans() async {
        loadError = nil
        isLoading = true
        defer { isLoading = false }
        do {
            let loaded = try await repository.lifecycle.reclaimPlans(for: worktrees, in: repository)
            guard !Task.isCancelled else { return }
            plans = loaded
            // 默认仅预选「可安全回收」且未锁定、非主工作树的项目。
            selectedIDs = Set(
                loaded
                    .filter { $0.snapshot.isSafeToReclaim && !$0.worktree.isPrimary && !$0.worktree.isLocked }
                    .map(\.id)
            )
            // 已合并分支默认跟随勾选普通删除（-d），可由用户取消。
            deleteBranchIDs = Set(
                loaded
                    .filter { $0.branchPlan?.state == .merged }
                    .map(\.id)
            )
            let hasTeardown = loaded.contains { !$0.teardownCommands.isEmpty }
            let trusted = loaded.first(where: { !$0.teardownCommands.isEmpty })?.teardownTrusted ?? true
            runTeardown = hasTeardown && trusted
        } catch {
            loadError = error.localizedDescription
        }
    }

    private func execute() async {
        isWorking = true
        defer { isWorking = false }

        let requests = selectedPlans.map { plan -> WorktreeReclaimRequest in
            let isForcedBranch = forceDeleteBranchIDs.contains(plan.id) && plan.branchPlan?.state == .unmerged
            let isMergedBranch = !isForcedBranch && deleteBranchIDs.contains(plan.id) && plan.branchPlan?.state == .merged
            return WorktreeReclaimRequest(
                plan: plan,
                forceRemoveWorktree: forceRemoveIDs.contains(plan.id),
                deleteBranch: isMergedBranch || isForcedBranch,
                forceDeleteUnmergedBranch: isForcedBranch,
                runTeardown: runTeardown && !plan.teardownCommands.isEmpty,
                skipTeardownOnFailure: skipTeardownOnFailure,
                trustTeardownCommands: runTeardown && trustTeardown && !plan.teardownTrusted
            )
        }
        results = await repository.lifecycle.executeReclaim(requests, in: repository)
    }
}

// MARK: - 带原因锁定工作树

struct LockWorktreeSheet: View {
    @Environment(\.dismiss) private var dismiss
    let repository: RepositoryModel
    let worktree: Worktree

    @State private var reason = ""
    @State private var isWorking = false

    private let quickReasons = [String(localized: "长期保留"), String(localized: "正在排查问题"), String(localized: "外部磁盘目录"), String(localized: "等待上线验证")]

    var body: some View {
        VStack(alignment: .leading, spacing: ArvelloStyle.Space.md) {
            VStack(alignment: .leading, spacing: 3) {
                Text("锁定工作树「\(worktree.name)」")
                    .font(ArvelloStyle.title)
                Text("锁定后 `git worktree prune` 与批量回收都会跳过此工作树。")
                    .font(ArvelloStyle.caption)
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("锁定原因（可选）")
                    .font(ArvelloStyle.metadata.weight(.medium))
                TextField("例如：正在复现线上问题", text: $reason)
                    .textFieldStyle(.roundedBorder)

                HStack(spacing: 6) {
                    ForEach(quickReasons, id: \.self) { item in
                        Button(item) { reason = item }
                            .controlSize(.small)
                    }
                }
            }

            Spacer(minLength: 0)

            HStack {
                if isWorking { ProgressView().controlSize(.small) }
                Spacer()
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("锁定") {
                    Task {
                        isWorking = true
                        let trimmed = reason.trimmingCharacters(in: .whitespacesAndNewlines)
                        await repository.setLock(true, on: worktree, reason: trimmed.isEmpty ? nil : trimmed)
                        isWorking = false
                        dismiss()
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(isWorking)
            }
        }
        .padding(20)
        .frame(width: 440, height: 220)
    }
}

// MARK: - 远程工作树移动路径弹窗

struct MoveRemoteWorktreeSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppModel.self) private var appModel
    let model: WorktreeModel

    @State private var destinationPath = ""
    @State private var isWorking = false

    private var trimmedPath: String {
        destinationPath.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var canMove: Bool {
        !trimmedPath.isEmpty && trimmedPath != model.path.path && !isWorking
    }

    var body: some View {
        VStack(alignment: .leading, spacing: ArvelloStyle.Space.md) {
            VStack(alignment: .leading, spacing: 3) {
                Text("移动远程工作树「\(model.worktree.name)」")
                    .font(ArvelloStyle.title)
                if let server = model.repository?.server {
                    Text("服务器：\(server.displayName)（\(server.destination)）")
                        .font(ArvelloStyle.caption)
                        .foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("当前路径")
                    .font(ArvelloStyle.caption)
                    .foregroundStyle(.secondary)
                Text(model.path.path)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .textSelection(.enabled)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("目标绝对路径")
                    .font(ArvelloStyle.metadata.weight(.medium))
                TextField("/path/to/new-worktree", text: $destinationPath)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11.5, design: .monospaced))
            }

            Spacer(minLength: 0)

            HStack {
                if isWorking { ProgressView().controlSize(.small) }
                Spacer()
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("移动") {
                    Task { await move() }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!canMove)
            }
        }
        .padding(20)
        .frame(width: 480, height: 240)
        .onAppear { destinationPath = model.path.path }
    }

    private func move() async {
        isWorking = true
        defer { isWorking = false }
        let target = URL(fileURLWithPath: trimmedPath)
        guard await model.moveCurrentWorktree(to: target) else { return }
        if let repoID = model.repository?.id {
            appModel.selection = .worktree(repository: repoID, worktree: target)
        }
        dismiss()
    }
}
