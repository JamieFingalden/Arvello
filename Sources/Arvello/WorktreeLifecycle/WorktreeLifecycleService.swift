import Foundation
import Observation

/// 工作树生命周期治理服务：负责健康巡检、回收预演与统一安全执行、归档加解锁与修复。
@MainActor
@Observable
final class WorktreeLifecycleService {
    private(set) var snapshots: [URL: WorktreeLifecycleSnapshot] = [:]
    private(set) var summary = WorktreeHealthSummary()
    private(set) var isInspecting = false
    private(set) var lastInspectedAt: Date?

    @ObservationIgnored let metadataStore: WorktreeLifecycleMetadataStore
    @ObservationIgnored private let overrideStore: WorktreeEnvLocalOverrideStore
    @ObservationIgnored private var cachedMergedOIDs: Set<String> = []
    @ObservationIgnored private var cachedDefaultBranchOID: String?
    @ObservationIgnored private var hasMergedSnapshot = false
    @ObservationIgnored private var cachedDiskUsage: [URL: Int64] = [:]
    @ObservationIgnored private var cachedRepoStaleDays: Int?
    @ObservationIgnored private var cachedProtectedBranches: Set<String> = WorktreeLifecycleEvaluator.defaultProtectedBranches
    @ObservationIgnored private var cachedTeardownCommands: [WorktreeCommandSpec] = []
    @ObservationIgnored private var inspectionID = UUID()

    init(
        metadataStore: WorktreeLifecycleMetadataStore = .init(),
        overrideStore: WorktreeEnvLocalOverrideStore = .init()
    ) {
        self.metadataStore = metadataStore
        self.overrideStore = overrideStore
    }

    func snapshot(for path: URL) -> WorktreeLifecycleSnapshot? {
        if let direct = snapshots[path] { return direct }
        if let exactPath = snapshots.first(where: { $0.key.path == path.path })?.value {
            return exactPath
        }
        return snapshots.first(where: { $0.key.isSameLocation(as: path) })?.value
    }

    private static func matchesPath(_ lhs: URL, _ rhs: URL, isRemote: Bool) -> Bool {
        isRemote ? lhs.path == rhs.path : lhs.isSameLocation(as: rhs)
    }

    /// 按当前已缓存数据做纯内存快照刷新（零 Git / SSH 调用，供常规刷新尾声使用）。
    func refreshInMemory(repository: RepositoryModel, now: Date = Date()) {
        let staleDays = cachedRepoStaleDays ?? repository.defaultWorktreeStaleDays
        cachedDiskUsage = cachedDiskUsage.filter { key, _ in
            repository.worktrees.contains { Self.matchesPath($0.path, key, isRemote: repository.isRemote) }
        }

        var next: [URL: WorktreeLifecycleSnapshot] = [:]
        var ordered: [WorktreeLifecycleSnapshot] = []
        for tree in repository.worktrees where !tree.isBare {
            let model = repository.worktreeModel(for: tree.path)
            let branch = tree.branch.flatMap { name in repository.branches.first { $0.name == name } }
            let hasValidStatus = model?.hasValidStatus ?? false
            let status = hasValidStatus ? model?.status : nil
            let pr = repository.sidebarPullRequest(forBranch: tree.branch)
            let metadata = metadataStore.metadata(for: tree.path, in: repository.id)
            let prep = WorktreePreparationIndicator(phase: repository.preparation.run(for: tree.path)?.phase)
            let input = WorktreeLifecycleInput(
                worktree: tree,
                branch: branch,
                status: status,
                hasValidStatus: hasValidStatus,
                defaultBranch: repository.defaultBranch,
                defaultBranchOID: cachedDefaultBranchOID,
                mergedOIDs: cachedMergedOIDs,
                hasMergedSnapshot: hasMergedSnapshot,
                linkedPullRequest: pr,
                metadata: metadata,
                preparation: prep,
                diskUsageBytes: cachedDiskUsage[tree.path]
                    ?? cachedDiskUsage.first(where: { Self.matchesPath($0.key, tree.path, isRemote: repository.isRemote) })?.value,
                staleDays: staleDays,
                protectedBranches: cachedProtectedBranches,
                now: now
            )
            let evaluated = WorktreeLifecycleEvaluator.evaluate(input)
            next[tree.path] = evaluated
            ordered.append(evaluated)
        }
        snapshots = next
        summary = WorktreeLifecycleEvaluator.summarize(ordered)
    }

    /// 显式执行整仓工作树健康巡检（仅 1 次 `for-each-ref --merged` 查询；磁盘大小按需加载）。
    func inspect(repository: RepositoryModel, includeDiskUsage: Bool = false) async {
        let requestID = UUID()
        inspectionID = requestID
        isInspecting = true
        defer { if inspectionID == requestID { isInspecting = false } }

        let effectiveConfig = await WorktreeEnvLocalOverrideStore.loadEffective(
            for: repository.id,
            repoRoot: repository.root,
            git: repository.git,
            store: overrideStore
        )
        guard !Task.isCancelled, inspectionID == requestID else { return }

        cachedRepoStaleDays = effectiveConfig.lifecycle.staleDays
        cachedProtectedBranches = Set(effectiveConfig.lifecycle.effectiveProtectedBranches)
        cachedTeardownCommands = effectiveConfig.teardownCommands

        let defaultOID = Self.resolveDefaultBranchOID(in: repository)
        cachedDefaultBranchOID = defaultOID
        if let defaultOID {
            if let merged = try? await repository.git.mergedLocalBranchOIDs(into: defaultOID, in: repository.root) {
                guard !Task.isCancelled, inspectionID == requestID else { return }
                cachedMergedOIDs = merged
                hasMergedSnapshot = true
            } else {
                // 无法读取合并集合时置回未知，避免陈旧快照误导清理决策
                cachedMergedOIDs = []
                hasMergedSnapshot = false
            }
        } else {
            cachedMergedOIDs = []
            hasMergedSnapshot = false
        }

        if includeDiskUsage {
            let candidates = repository.worktrees.filter { !$0.isBare && !$0.isPrunable }
            var usage = cachedDiskUsage
            await withTaskGroup(of: (URL, Int64?).self) { group in
                for tree in candidates {
                    let path = tree.path
                    let git = repository.git
                    group.addTask {
                        (path, await git.worktreeDiskUsageBytes(at: path))
                    }
                }
                for await (path, bytes) in group {
                    if let bytes { usage[path] = bytes }
                }
            }
            guard !Task.isCancelled, inspectionID == requestID else { return }
            cachedDiskUsage = usage
        }

        refreshInMemory(repository: repository)
        lastInspectedAt = Date()
    }

    /// 为指定工作树列表生成统一的回收预演计划（复用巡检缓存的 teardown 命令，避免重复 SSH 读取）。
    func reclaimPlans(for worktrees: [Worktree], in repository: RepositoryModel) async throws -> [WorktreeReclaimPlan] {
        await inspect(repository: repository, includeDiskUsage: false)
        let teardownCommands = cachedTeardownCommands
        let teardownTrusted = repository.preparation.trustStore.isTrusted(
            repoID: repository.id,
            commands: teardownCommands,
            phase: .teardown
        )

        var plans: [WorktreeReclaimPlan] = []
        for tree in worktrees where !tree.isBare {
            let snap = snapshot(for: tree.path) ?? WorktreeLifecycleEvaluator.evaluate(
                WorktreeLifecycleInput(
                    worktree: tree,
                    branch: tree.branch.flatMap { name in repository.branches.first { $0.name == name } },
                    status: repository.worktreeModel(for: tree.path)?.status,
                    hasValidStatus: repository.worktreeModel(for: tree.path)?.hasValidStatus ?? false,
                    defaultBranch: repository.defaultBranch,
                    defaultBranchOID: cachedDefaultBranchOID,
                    mergedOIDs: cachedMergedOIDs,
                    hasMergedSnapshot: hasMergedSnapshot,
                    linkedPullRequest: repository.sidebarPullRequest(forBranch: tree.branch),
                    metadata: metadataStore.metadata(for: tree.path, in: repository.id),
                    preparation: WorktreePreparationIndicator(phase: repository.preparation.run(for: tree.path)?.phase),
                    diskUsageBytes: cachedDiskUsage[tree.path]
                    ?? cachedDiskUsage.first(where: { Self.matchesPath($0.key, tree.path, isRemote: repository.isRemote) })?.value,
                    staleDays: cachedRepoStaleDays ?? repository.defaultWorktreeStaleDays,
                    protectedBranches: cachedProtectedBranches
                )
            )
            let branchPlan: BranchCleanupPlan?
            if !tree.isPrunable, tree.branch != nil {
                branchPlan = try await repository.cleanupPlans(removing: tree).first
            } else {
                branchPlan = nil
            }
            plans.append(
                WorktreeReclaimPlan(
                    worktree: tree,
                    snapshot: snap,
                    branchPlan: branchPlan,
                    teardownCommands: teardownCommands,
                    teardownTrusted: teardownTrusted
                )
            )
        }
        return plans
    }

    /// 按统一安全管线执行单项或批量工作树回收。失败时严格保留 `WorktreeModel` 与提交草稿。
    func executeReclaim(_ items: [WorktreeReclaimRequest], in repository: RepositoryModel) async -> [CleanupResult] {
        guard !items.isEmpty else { return [] }
        repository.activity = String(localized: "正在回收工作树…")
        defer { repository.activity = nil }

        var results: [CleanupResult] = []
        var didPrune = false

        for item in items {
            let tree = item.plan.worktree
            do {
                try Task.checkCancellation()
                let liveWorktrees = try await repository.git.worktrees(in: repository.root)
                guard let liveTree = liveWorktrees.first(where: { Self.matchesPath($0.path, tree.path, isRemote: repository.isRemote) }) else {
                    // 批量中前一项已执行 git worktree prune 时，后续未锁定的失效孤儿记录已被一并清理
                    if didPrune && item.plan.snapshot.phase == .orphaned && !tree.isPrimary && !tree.isLocked {
                        metadataStore.removeMetadata(for: tree.path, in: repository.id)
                        results.append(.init(name: tree.name, success: true, message: String(localized: "已随失效工作树清理记录一并移除")))
                    } else {
                        results.append(.init(name: tree.name, success: false, message: String(localized: "工作树状态已变化，未找到目标目录。")))
                    }
                    continue
                }
                guard !liveTree.isPrimary else {
                    results.append(.init(name: tree.name, success: false, message: String(localized: "主工作树不允许删除。")))
                    continue
                }
                guard !liveTree.isLocked else {
                    results.append(.init(name: tree.name, success: false, message: String(localized: "工作树已锁定，请先解锁后再回收。")))
                    continue
                }
                guard liveTree.head == tree.head,
                      liveTree.branch == tree.branch,
                      liveTree.isBare == tree.isBare,
                      liveTree.isDetached == tree.isDetached,
                      liveTree.lockReason == tree.lockReason,
                      liveTree.prunableReason == tree.prunableReason,
                      liveTree.isPrimary == tree.isPrimary else {
                    results.append(.init(name: tree.name, success: false, message: String(localized: "工作树分支或状态已变化，请重新检查。")))
                    continue
                }

                // 失效孤儿工作树直接通过 git worktree prune 清理记录
                if item.plan.snapshot.phase == .orphaned && liveTree.isPrunable {
                    if !didPrune {
                        try await repository.git.pruneWorktrees(in: repository.root)
                        didPrune = true
                    }
                    metadataStore.removeMetadata(for: tree.path, in: repository.id)
                    results.append(.init(name: tree.name, success: true, message: String(localized: "已清理失效工作树记录")))
                    continue
                }

                // 删除前如启用了 teardown hook，先执行清理脚本（始终实时校验 trustStore，防止撤销后使用陈旧预演结果）
                if item.runTeardown && !item.plan.teardownCommands.isEmpty {
                    if item.trustTeardownCommands {
                        repository.preparation.trustStore.trust(
                            repoID: repository.id,
                            commands: item.plan.teardownCommands,
                            phase: .teardown
                        )
                    }
                    let teardown = await repository.preparation.runTeardown(
                        worktree: liveTree,
                        commands: item.plan.teardownCommands,
                        trusted: false
                    )
                    if !teardown.succeeded && !item.skipTeardownOnFailure {
                        let reason = teardown.failureSummary ?? String(localized: "清理前命令执行失败")
                        results.append(.init(name: tree.name, success: false, message: String(localized: "已中止移除 · \(reason)")))
                        continue
                    }
                }

                // 移除前二次校验分支快照，防止并发移动
                let branchPlanToDelete: BranchCleanupPlan?
                let forceBranchDelete: Bool
                if item.deleteBranch, let branchPlan = item.plan.branchPlan {
                    if branchPlan.state == .merged {
                        guard let removing = branchPlan.removing,
                              Self.matchesPath(removing, liveTree.path, isRemote: repository.isRemote),
                              try await repository.cleanupPlans(removing: liveTree).contains(branchPlan) else {
                            results.append(.init(name: tree.name, success: false, message: String(localized: "分支或合并目标已变化，已取消回收。")))
                            continue
                        }
                        branchPlanToDelete = branchPlan
                        forceBranchDelete = false
                    } else if item.forceDeleteUnmergedBranch && branchPlan.state != .protected && branchPlan.state != .occupied {
                        let latestBranches = try await repository.git.branches(in: repository.root)
                        guard latestBranches.contains(where: { $0.name == branchPlan.name && $0.oid == branchPlan.oid }) else {
                            results.append(.init(name: tree.name, success: false, message: String(localized: "分支指向已变化，已取消回收。")))
                            continue
                        }
                        branchPlanToDelete = branchPlan
                        forceBranchDelete = true
                    } else {
                        results.append(.init(name: tree.name, success: false, message: String(localized: "分支 \(branchPlan.name) 尚未确认合入，未执行删除。")))
                        continue
                    }
                } else {
                    branchPlanToDelete = nil
                    forceBranchDelete = false
                }

                try Task.checkCancellation()
                try await repository.git.removeWorktree(at: liveTree.path, force: item.forceRemoveWorktree, in: repository.root)
                metadataStore.removeMetadata(for: liveTree.path, in: repository.id)

                if let branchPlanToDelete {
                    do {
                        if forceBranchDelete {
                            try await repository.git.deleteBranchForce(branchPlanToDelete.name, in: repository.root)
                            results.append(.init(name: tree.name, success: true, message: String(localized: "工作树已移除，并已强制删除分支 \(branchPlanToDelete.name)")))
                        } else {
                            // 复核一次快照再执行 git branch -d，并自动记录同会话恢复信息
                            guard try await repository.cleanupPlans(removing: liveTree).contains(branchPlanToDelete) else {
                                results.append(.init(name: tree.name, success: false, message: String(localized: "工作树已移除。分支状态已变化，未删除 \(branchPlanToDelete.name)")))
                                continue
                            }
                            try await repository.git.deleteMergedBranch(branchPlanToDelete, in: repository.root)
                            results.append(.init(name: tree.name, success: true, message: String(localized: "工作树已移除，已删除已合并分支 \(branchPlanToDelete.name)")))
                        }
                    } catch {
                        results.append(.init(name: tree.name, success: false, message: String(localized: "工作树已移除。未删除分支 \(branchPlanToDelete.name) · \(error.localizedDescription)")))
                    }
                } else {
                    results.append(.init(name: tree.name, success: true, message: String(localized: "工作树已移除")))
                }
            } catch {
                results.append(.init(name: tree.name, success: false, message: String(localized: "工作树移除失败 · \(error.localizedDescription)")))
            }
        }

        // 批量完成后统一刷新一次仓库状态，失败工作树的模型与草稿会被保留
        await repository.refresh(loadForgeMetadata: false)
        refreshInMemory(repository: repository)
        return results
    }

    /// 归档工作树，可选自动加锁保护（已锁定时保留原有归档加锁来源标记）。
    func archive(_ worktree: Worktree, lock: Bool, in repository: RepositoryModel) async {
        guard !worktree.isPrimary else { return }
        let existing = metadataStore.metadata(for: worktree.path, in: repository.id)
        var lockedByArvello = existing.archivedLockedByArvello
        if lock && !worktree.isLocked {
            await repository.setLock(true, on: worktree, reason: WorktreeLifecycleMetadataStore.archivedLockReason)
            lockedByArvello = repository.worktrees.first(where: { Self.matchesPath($0.path, worktree.path, isRemote: repository.isRemote) })?.isLocked == true
        } else if !worktree.isLocked {
            lockedByArvello = false
        }
        metadataStore.setArchived(true, lockedByArvello: lockedByArvello, for: worktree.path, in: repository.id)
        refreshInMemory(repository: repository)
    }

    /// 取消归档；仅当锁由 Arvello 归档时加上且锁定原因未变时，才自动解除锁定。
    func unarchive(_ worktree: Worktree, in repository: RepositoryModel) async {
        let existing = metadataStore.metadata(for: worktree.path, in: repository.id)
        metadataStore.setArchived(false, lockedByArvello: false, for: worktree.path, in: repository.id)
        if existing.archivedLockedByArvello
            && worktree.isLocked
            && worktree.lockReason == WorktreeLifecycleMetadataStore.archivedLockReason {
            await repository.setLock(false, on: worktree)
        }
        refreshInMemory(repository: repository)
    }

    /// 保存工作树备注并刷新内存快照。
    func setNote(_ note: String?, for worktree: Worktree, in repository: RepositoryModel) {
        metadataStore.setNote(note, for: worktree.path, in: repository.id)
        refreshInMemory(repository: repository)
    }

    /// 修复工作树元数据引用并重新执行健康巡检。
    func repair(in repository: RepositoryModel, paths: [URL] = []) async {
        await repository.repairWorktrees(paths: paths)
        await inspect(repository: repository, includeDiskUsage: false)
    }

    private static func resolveDefaultBranchOID(in repository: RepositoryModel) -> String? {
        guard let name = repository.defaultBranch else { return nil }
        if let local = repository.branches.first(where: { $0.name == name }) {
            return local.oid
        }
        if let remote = repository.remoteBranches.first(where: { $0.name == "origin/\(name)" }) {
            return remote.oid
        }
        return nil
    }
}
