import Foundation

/// 预览和执行共用不可变快照。上游消失只决定是否列出，不代表合并。
struct BranchCleanupPlan: Identifiable, Equatable, Sendable {
    enum State: Equatable {
        case merged, unmerged, unknown, protected, occupied

        var label: String {
            switch self {
            case .merged: String(localized: "已合并")
            case .unmerged: String(localized: "有目标未包含的提交")
            case .unknown: String(localized: "无法确认合并目标")
            case .protected: String(localized: "默认分支")
            case .occupied: String(localized: "其他工作树正在使用")
            }
        }
    }

    struct Target: Equatable, Sendable {
        let ref: String
        let oid: String
        var label: String {
            let name = ref.split(separator: "/", maxSplits: 2).last ?? ""
            return "\(name) · \(oid.prefix(8))"
        }
    }

    let repository: RepoID
    let name: String
    let oid: String
    let upstream: String?
    let upstreamIsGone: Bool
    let removing: URL?
    let target: Target?
    let state: State
    var id: String { name }
}

struct CleanupResult: Identifiable {
    let name: String
    let success: Bool
    let message: String
    var id: String { name }
}

extension GitClient {
    func cleanupPlans(in root: URL, repository: RepoID, removing tree: Worktree?) async throws -> [BranchCleanupPlan] {
        async let refs = branches(in: root)
        async let trees = worktrees(in: root)
        async let base = defaultBranch(in: root)
        let (local, checkouts, name) = try await (refs, trees, base)
        let candidates = local.filter { branch in
            if let tree { return branch.name == tree.branch }
            return branch.upstreamIsGone && !branch.isCheckedOut
        }
        guard !candidates.isEmpty else { return [] }

        var target: BranchCleanupPlan.Target?
        var merged = Set<String>()
        if let name {
            if let branch = local.first(where: { $0.name == name }) {
                target = .init(ref: "refs/heads/\(name)", oid: branch.oid)
            } else if let branch = try await remoteBranches(in: root).first(where: { $0.name == "origin/\(name)" }) {
                target = .init(ref: "refs/remotes/\(branch.name)", oid: branch.oid)
            }
        }
        if let target {
            // 一次计算所有可达分支，按提交而非短分支名匹配，分支中途移动时保守跳过。
            merged = try await mergedLocalBranchOIDs(into: target.oid, in: root)
        }
        return candidates.map { branch in
            let state: BranchCleanupPlan.State
            if checkouts.contains(where: { $0.branch == branch.name && $0.path != tree?.path }) {
                state = .occupied
            } else if branch.name == name {
                state = .protected
            } else if target == nil {
                state = .unknown
            } else {
                state = merged.contains(branch.oid) ? .merged : .unmerged
            }
            return BranchCleanupPlan(repository: repository, name: branch.name, oid: branch.oid,
                                     upstream: branch.upstream, upstreamIsGone: branch.upstreamIsGone,
                                     removing: tree?.path, target: target, state: state)
        }
    }

    /// 只使用 Git 的普通删除保护。如果上游或 HEAD 不认可合并状态，保留分支。
    func deleteMergedBranch(_ plan: BranchCleanupPlan, in root: URL) async throws {
        try await run(["branch", "-d", "--", plan.name], in: root, recovery: plan)
    }
}
