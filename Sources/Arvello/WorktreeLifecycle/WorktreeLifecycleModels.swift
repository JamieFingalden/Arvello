import Foundation

/// 单工作树回收预演计划（供 `RemoveWorktreeSheet` 与 `BatchReclaimWorktreesSheet` 共用）。
struct WorktreeReclaimPlan: Identifiable, Equatable, Sendable {
    let worktree: Worktree
    let snapshot: WorktreeLifecycleSnapshot
    let branchPlan: BranchCleanupPlan?
    let teardownCommands: [WorktreeCommandSpec]
    let teardownTrusted: Bool

    var id: URL { worktree.path }
}

/// 单项工作树回收执行请求。
struct WorktreeReclaimRequest: Equatable, Sendable {
    let plan: WorktreeReclaimPlan
    var forceRemoveWorktree: Bool = false
    var deleteBranch: Bool = false
    var forceDeleteUnmergedBranch: Bool = false
    var runTeardown: Bool = true
    var skipTeardownOnFailure: Bool = false
    var trustTeardownCommands: Bool = false
}

extension WorktreePreparationIndicator {
    /// 从环境准备协调器的阶段映射为生命周期评估器所需的轻量摘要。
    init(phase: WorktreePreparationPhase?) {
        guard let phase else {
            self = .none
            return
        }
        switch phase {
        case .idle:
            self = .none
        case .awaitingTrust:
            self = .awaitingTrust
        case .running:
            self = .running
        case .failed(_, let message):
            self = .failed(message)
        case .succeeded:
            self = .succeeded
        case .cancelled:
            self = .cancelled
        }
    }
}
