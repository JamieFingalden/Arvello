import Foundation

/// 工作树生命周期主状态（互斥，按优先级从高到低判定）。
enum WorktreeLifecyclePhase: String, CaseIterable, Sendable, Identifiable {
    case orphaned
    case preparing
    case prepareFailed
    case archived
    case locked
    case merged
    case prClosed
    case stale
    case active
    case ready

    var id: String { rawValue }

    var label: String {
        switch self {
        case .orphaned: String(localized: "失效孤儿")
        case .preparing: String(localized: "准备环境中")
        case .prepareFailed: String(localized: "环境准备失败")
        case .archived: String(localized: "已归档")
        case .locked: String(localized: "已锁定")
        case .merged: String(localized: "已合并可回收")
        case .prClosed: String(localized: "PR 已关闭")
        case .stale: String(localized: "长期未活跃")
        case .active: String(localized: "活跃中")
        case .ready: String(localized: "就绪")
        }
    }

    var systemImage: String {
        switch self {
        case .orphaned: "exclamationmark.triangle"
        case .preparing: "arrow.triangle.2.circlepath"
        case .prepareFailed: "xmark.circle"
        case .archived: "archivebox"
        case .locked: "lock"
        case .merged: "arrow.triangle.merge"
        case .prClosed: "xmark.square"
        case .stale: "clock"
        case .active: "bolt.circle"
        case .ready: "checkmark.circle"
        }
    }

    /// 是否属于可纳入回收筛选的阶段。
    var isReclaimCandidate: Bool {
        switch self {
        case .orphaned, .merged, .prClosed, .stale: true
        case .preparing, .prepareFailed, .archived, .locked, .active, .ready: false
        }
    }
}

/// 可并存的工作树安全风险标记（不隐藏于主状态之下）。
enum WorktreeSafetyRisk: Hashable, Sendable {
    case uncommittedChanges(Int)
    case unpushedCommits(Int)
    case ongoingOperation(RepositoryOperation)
    case statusUnknown
    case locked(String?)
    case primaryWorktree
    case unmergedBranchRequiresForce

    var label: String {
        switch self {
        case .uncommittedChanges(let count): String(localized: "\(count) 项未提交改动")
        case .unpushedCommits(let count): String(localized: "\(count) 个未推送提交")
        case .ongoingOperation(let operation): String(localized: "正在\(operation.verb)")
        case .statusUnknown: String(localized: "工作区状态未知")
        case .locked(let reason):
            if let reason, !reason.isEmpty { String(localized: "已锁定：\(reason)") } else { String(localized: "已锁定") }
        case .primaryWorktree: String(localized: "主工作树不可删除")
        case .unmergedBranchRequiresForce: String(localized: "分支未完全合入，删分支需强制")
        }
    }

    /// 是否阻止“安全无感回收”（强制确认才可继续）。
    var blocksSafeReclaim: Bool {
        switch self {
        case .uncommittedChanges, .unpushedCommits, .ongoingOperation, .statusUnknown, .locked, .primaryWorktree:
            true
        case .unmergedBranchRequiresForce:
            false
        }
    }
}

/// 工作树可回收分级。
enum Reclaimability: Equatable, Sendable {
    case safeToReclaim
    case reclaimableWithWarning([WorktreeSafetyRisk])
    case keep

    var isReclaimable: Bool {
        switch self {
        case .safeToReclaim, .reclaimableWithWarning: true
        case .keep: false
        }
    }

    var label: String {
        switch self {
        case .safeToReclaim: String(localized: "可安全回收")
        case .reclaimableWithWarning: String(localized: "有风险提示")
        case .keep: String(localized: "保留")
        }
    }
}

/// 供纯函数评估器使用的环境准备状态摘要（解耦 `WorktreePreparationCoordinator`）。
enum WorktreePreparationIndicator: Equatable, Sendable {
    case none
    case awaitingTrust
    case running
    case failed(String)
    case succeeded
    case cancelled
}

/// 单个工作树的生命周期快照。
struct WorktreeLifecycleSnapshot: Identifiable, Equatable, Sendable {
    let worktree: Worktree
    let phase: WorktreeLifecyclePhase
    let risks: [WorktreeSafetyRisk]
    let reclaimability: Reclaimability
    let lastActivityAt: Date?
    let linkedPullRequest: PullRequest?
    let diskUsageBytes: Int64?
    let isSquashMergedCandidate: Bool
    let metadata: WorktreeLifecycleMetadata
    let preparationMessage: String?

    var id: URL { worktree.path }
    var isArchived: Bool { metadata.isArchived }
    var isSafeToReclaim: Bool { reclaimability == .safeToReclaim }
}

/// 整仓工作树健康统计摘要。
struct WorktreeHealthSummary: Equatable, Sendable {
    var totalCount: Int = 0
    var activeCount: Int = 0
    var readyCount: Int = 0
    var safeToReclaimCount: Int = 0
    var reclaimWithWarningCount: Int = 0
    var mergedCount: Int = 0
    var prClosedCount: Int = 0
    var staleCount: Int = 0
    var orphanedCount: Int = 0
    var lockedCount: Int = 0
    var archivedCount: Int = 0
    var prepareFailedCount: Int = 0
    var totalDiskUsageBytes: Int64? = nil

    var reclaimableCount: Int { safeToReclaimCount + reclaimWithWarningCount }
}

/// 生命周期纯函数评估输入。
struct WorktreeLifecycleInput: Sendable {
    var worktree: Worktree
    var branch: Branch?
    var status: WorktreeStatus?
    var hasValidStatus: Bool
    var defaultBranch: String?
    var defaultBranchOID: String?
    var mergedOIDs: Set<String>
    var hasMergedSnapshot: Bool
    var linkedPullRequest: PullRequest?
    var metadata: WorktreeLifecycleMetadata
    var preparation: WorktreePreparationIndicator = .none
    var diskUsageBytes: Int64? = nil
    var staleDays: Int = WorktreeLifecycleMetadataStore.fallbackStaleDays
    var protectedBranches: Set<String> = ["main", "master", "develop"]
    var now: Date = Date()
}

/// 纯函数工作树生命周期评估器。
enum WorktreeLifecycleEvaluator {
    static let defaultProtectedBranches: Set<String> = ["main", "master", "develop"]

    static func evaluate(_ input: WorktreeLifecycleInput) -> WorktreeLifecycleSnapshot {
        let tree = input.worktree
        let effectiveProtected = input.defaultBranch.map { input.protectedBranches.union([$0]) } ?? input.protectedBranches
        let isProtectedBranch = tree.branch.map { effectiveProtected.contains($0) } ?? false

        // 计算最近活跃时间：max(lastOpenedAt, branch.lastCommitDate, createdAt)
        let activityCandidates = [input.metadata.lastOpenedAt, input.branch?.lastCommitDate, input.metadata.createdAt].compactMap { $0 }
        let lastActivityAt = activityCandidates.max()

        // 统计改动、领先提交与进行中操作
        let hasValidStatus = input.hasValidStatus && input.status != nil
        let status = hasValidStatus ? input.status : nil
        let uncommittedCount = status?.changes.count ?? 0
        let aheadCount = status?.ahead ?? input.branch?.ahead ?? 0
        let behindCount = status?.behind ?? input.branch?.behind ?? 0
        let ongoingOperation = status?.operation

        // 判定分支合并与 PR 结束态
        let branchHead = tree.head ?? input.branch?.oid
        let isReachableFromDefault: Bool = {
            guard input.hasMergedSnapshot, let branchHead, !branchHead.isEmpty else { return false }
            return input.mergedOIDs.contains(branchHead)
        }()

        // 排除刚从默认分支新建尚未产生提交的分支，避免误报为“已合并”
        let isFreshFromDefault: Bool = {
            guard let branchHead, let defaultOID = input.defaultBranchOID, !defaultOID.isEmpty else { return false }
            let upstreamIsGone = input.branch?.upstreamIsGone ?? false
            return branchHead == defaultOID && !upstreamIsGone && input.linkedPullRequest?.status != .merged
        }()

        let prMergedWithoutNewCommits: Bool = {
            guard let pr = input.linkedPullRequest, pr.status == .merged else { return false }
            return !WorktreeBadgeLogic.hasNewCommitsSinceMerge(
                pr: pr,
                currentHead: branchHead,
                aheadCount: aheadCount,
                behindCount: behindCount
            )
        }()

        let prClosedWithoutNewCommits: Bool = {
            guard let pr = input.linkedPullRequest, pr.status == .closed else { return false }
            return !WorktreeBadgeLogic.hasNewCommitsSinceMerge(
                pr: pr,
                currentHead: branchHead,
                aheadCount: aheadCount,
                behindCount: behindCount
            )
        }()

        let isSquashMergedCandidate = !tree.isPrimary
            && !isProtectedBranch
            && tree.branch != nil
            && prMergedWithoutNewCommits
            && !isReachableFromDefault
        let isMergedCandidate = !tree.isPrimary
            && !isProtectedBranch
            && tree.branch != nil
            && ((isReachableFromDefault && !isFreshFromDefault) || prMergedWithoutNewCommits)

        let isStaleCandidate: Bool = {
            guard !tree.isPrimary, let lastActivityAt else { return false }
            let threshold = TimeInterval(max(1, input.staleDays)) * 86_400
            return input.now.timeIntervalSince(lastActivityAt) >= threshold
        }()

        let hasActivePR = input.linkedPullRequest?.isActive == true
        let isActiveWork = uncommittedCount > 0 || ongoingOperation != nil || aheadCount > 0 || hasActivePR

        // 按严格优先级判定主状态
        let phase: WorktreeLifecyclePhase
        var preparationMessage: String?
        if tree.isPrunable {
            phase = .orphaned
        } else if input.preparation == .running || input.preparation == .awaitingTrust {
            phase = .preparing
            preparationMessage = input.preparation == .awaitingTrust ? String(localized: "等待信任命令") : String(localized: "正在准备环境…")
        } else if case .failed(let message) = input.preparation {
            phase = .prepareFailed
            preparationMessage = message
        } else if input.metadata.isArchived {
            phase = .archived
        } else if tree.isLocked {
            phase = .locked
        } else if isMergedCandidate {
            phase = .merged
        } else if !tree.isPrimary && !isProtectedBranch && prClosedWithoutNewCommits {
            phase = .prClosed
        } else if isStaleCandidate {
            phase = .stale
        } else if isActiveWork {
            phase = .active
        } else {
            phase = .ready
        }

        // 收集可并存的安全风险标记（状态未知绝不当干净）
        var risks: [WorktreeSafetyRisk] = []
        if tree.isPrimary {
            risks.append(.primaryWorktree)
        }
        if tree.isLocked {
            risks.append(.locked(tree.lockReason))
        }
        if !hasValidStatus {
            risks.append(.statusUnknown)
        } else {
            if uncommittedCount > 0 {
                risks.append(.uncommittedChanges(uncommittedCount))
            }
            if let ongoingOperation {
                risks.append(.ongoingOperation(ongoingOperation))
            }
        }
        if aheadCount > 0 {
            risks.append(.unpushedCommits(aheadCount))
        }
        if !tree.isPrimary,
           tree.branch != nil,
           !isProtectedBranch,
           (isSquashMergedCandidate || ((phase == .prClosed || phase == .stale) && !isReachableFromDefault)) {
            risks.append(.unmergedBranchRequiresForce)
        }

        // 计算可回收分级
        let reclaimability: Reclaimability
        if phase.isReclaimCandidate {
            let blockingRisks = risks.filter(\.blocksSafeReclaim)
            if blockingRisks.isEmpty {
                reclaimability = .safeToReclaim
            } else {
                reclaimability = .reclaimableWithWarning(blockingRisks)
            }
        } else {
            reclaimability = .keep
        }

        return WorktreeLifecycleSnapshot(
            worktree: tree,
            phase: phase,
            risks: risks,
            reclaimability: reclaimability,
            lastActivityAt: lastActivityAt,
            linkedPullRequest: input.linkedPullRequest,
            diskUsageBytes: input.diskUsageBytes,
            isSquashMergedCandidate: isSquashMergedCandidate,
            metadata: input.metadata,
            preparationMessage: preparationMessage
        )
    }

    static func summarize(_ snapshots: [WorktreeLifecycleSnapshot]) -> WorktreeHealthSummary {
        var summary = WorktreeHealthSummary(totalCount: snapshots.count)
        var diskTotal: Int64 = 0
        var hasAnyDisk = false
        for snapshot in snapshots {
            switch snapshot.phase {
            case .active: summary.activeCount += 1
            case .ready: summary.readyCount += 1
            case .merged: summary.mergedCount += 1
            case .prClosed: summary.prClosedCount += 1
            case .stale: summary.staleCount += 1
            case .orphaned: summary.orphanedCount += 1
            case .locked: summary.lockedCount += 1
            case .archived: summary.archivedCount += 1
            case .prepareFailed: summary.prepareFailedCount += 1
            case .preparing: summary.activeCount += 1
            }
            switch snapshot.reclaimability {
            case .safeToReclaim: summary.safeToReclaimCount += 1
            case .reclaimableWithWarning: summary.reclaimWithWarningCount += 1
            case .keep: break
            }
            if let bytes = snapshot.diskUsageBytes {
                diskTotal += bytes
                hasAnyDisk = true
            }
        }
        summary.totalDiskUsageBytes = hasAnyDisk ? diskTotal : nil
        return summary
    }
}
