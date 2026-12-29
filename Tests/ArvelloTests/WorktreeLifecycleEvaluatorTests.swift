import XCTest
@testable import Arvello

final class WorktreeLifecycleEvaluatorTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func makeWorktree(
        name: String = "feature-a",
        branch: String? = "feature/a",
        head: String? = "abc1234",
        isPrimary: Bool = false,
        lockReason: String? = nil,
        prunableReason: String? = nil
    ) -> Worktree {
        Worktree(
            path: URL(fileURLWithPath: "/tmp/repo-worktrees/\(name)"),
            head: head,
            branch: branch,
            isBare: false,
            isDetached: branch == nil,
            lockReason: lockReason,
            prunableReason: prunableReason,
            isPrimary: isPrimary
        )
    }

    private func makeBranch(
        name: String = "feature/a",
        oid: String = "abc1234",
        upstream: String? = nil,
        ahead: Int = 0,
        behind: Int = 0,
        upstreamIsGone: Bool = false,
        lastCommitDate: Date? = nil
    ) -> Branch {
        Branch(
            name: name,
            oid: oid,
            upstream: upstream,
            ahead: ahead,
            behind: behind,
            upstreamIsGone: upstreamIsGone,
            worktreePath: nil,
            lastCommitDate: lastCommitDate,
            subject: "测试提交"
        )
    }

    private func makeStatus(
        branch: String? = "feature/a",
        ahead: Int = 0,
        behind: Int = 0,
        changesCount: Int = 0,
        operation: RepositoryOperation? = nil
    ) -> WorktreeStatus {
        let changes = (0..<changesCount).map {
            FileChange(path: "file-\($0).swift", originalPath: nil, staged: nil, unstaged: .modified, conflict: nil)
        }
        return WorktreeStatus(
            branch: branch,
            upstream: nil,
            ahead: ahead,
            behind: behind,
            oid: nil,
            changes: changes,
            operation: operation
        )
    }

    private func makePR(
        number: Int = 42,
        state: String = "OPEN",
        headRefOid: String? = "abc1234"
    ) -> PullRequest {
        PullRequest(
            number: number,
            title: "测试 PR",
            state: state,
            isDraft: false,
            headRefName: "feature/a",
            baseRefName: "main",
            url: "https://github.com/org/repo/pull/\(number)",
            author: nil,
            updatedAt: now,
            additions: 1,
            deletions: 0,
            changedFiles: 1,
            reviewDecision: nil,
            mergeable: nil,
            isCrossRepository: false,
            labels: [],
            statusCheckRollup: nil,
            body: nil,
            headRepositoryOwner: nil,
            headRefOid: headRefOid
        )
    }

    private func baseInput(
        worktree: Worktree? = nil,
        branch: Branch? = nil,
        status: WorktreeStatus? = nil,
        hasValidStatus: Bool = true,
        defaultBranch: String? = "main",
        defaultBranchOID: String? = "main-oid",
        mergedOIDs: Set<String> = [],
        hasMergedSnapshot: Bool = true,
        pr: PullRequest? = nil,
        metadata: WorktreeLifecycleMetadata = .init(),
        preparation: WorktreePreparationIndicator = .none,
        staleDays: Int = 14
    ) -> WorktreeLifecycleInput {
        WorktreeLifecycleInput(
            worktree: worktree ?? makeWorktree(),
            branch: branch ?? makeBranch(lastCommitDate: now.addingTimeInterval(-3600)),
            status: status ?? makeStatus(),
            hasValidStatus: hasValidStatus,
            defaultBranch: defaultBranch,
            defaultBranchOID: defaultBranchOID,
            mergedOIDs: mergedOIDs,
            hasMergedSnapshot: hasMergedSnapshot,
            linkedPullRequest: pr,
            metadata: metadata,
            preparation: preparation,
            staleDays: staleDays,
            protectedBranches: ["main", "master", "develop"],
            now: now
        )
    }

    func testPhasePriorityOrder() {
        var archived = WorktreeLifecycleMetadata()
        archived.archivedAt = now

        // 1. orphaned 优先级最高（高于 preparing/archived/locked）
        let orphaned = WorktreeLifecycleEvaluator.evaluate(baseInput(
            worktree: makeWorktree(lockReason: "手动锁定", prunableReason: "目录丢失"),
            hasValidStatus: false,
            metadata: archived,
            preparation: .running
        ))
        XCTAssertEqual(orphaned.phase, .orphaned)
        // 状态未知时即使是 orphaned 也不判定为 safeToReclaim
        if case .reclaimableWithWarning(let risks) = orphaned.reclaimability {
            XCTAssertTrue(risks.contains(.statusUnknown))
        } else {
            XCTFail("状态未知的 orphaned 工作树应带风险提示")
        }

        // 2. preparing 高于 prepareFailed / archived / locked
        let preparing = WorktreeLifecycleEvaluator.evaluate(baseInput(
            worktree: makeWorktree(lockReason: "锁定"),
            metadata: archived,
            preparation: .running
        ))
        XCTAssertEqual(preparing.phase, .preparing)
        XCTAssertEqual(preparing.reclaimability, .keep)

        let awaitingTrust = WorktreeLifecycleEvaluator.evaluate(baseInput(
            metadata: archived,
            preparation: .awaitingTrust
        ))
        XCTAssertEqual(awaitingTrust.phase, .preparing)

        // 3. prepareFailed 高于 archived / locked
        let failed = WorktreeLifecycleEvaluator.evaluate(baseInput(
            worktree: makeWorktree(lockReason: "锁定"),
            metadata: archived,
            preparation: .failed("npm ci 失败")
        ))
        XCTAssertEqual(failed.phase, .prepareFailed)
        XCTAssertEqual(failed.preparationMessage, "npm ci 失败")

        // 4. archived 高于 locked
        let isArchived = WorktreeLifecycleEvaluator.evaluate(baseInput(
            worktree: makeWorktree(lockReason: "Arvello 已归档"),
            metadata: archived
        ))
        XCTAssertEqual(isArchived.phase, .archived)
        XCTAssertEqual(isArchived.reclaimability, .keep)

        // 5. locked 高于 merged
        let locked = WorktreeLifecycleEvaluator.evaluate(baseInput(
            worktree: makeWorktree(lockReason: "移动硬盘"),
            mergedOIDs: ["abc1234"]
        ))
        XCTAssertEqual(locked.phase, .locked)
        XCTAssertEqual(locked.reclaimability, .keep)
        XCTAssertTrue(locked.risks.contains(.locked("移动硬盘")))

        // 6. merged 高于 prClosed / stale / active
        let merged = WorktreeLifecycleEvaluator.evaluate(baseInput(
            branch: makeBranch(lastCommitDate: now.addingTimeInterval(-30 * 86_400)),
            status: makeStatus(changesCount: 1),
            mergedOIDs: ["abc1234"]
        ))
        XCTAssertEqual(merged.phase, .merged)
        XCTAssertEqual(merged.reclaimability, .reclaimableWithWarning([.uncommittedChanges(1)]))

        // 7. prClosed
        let closed = WorktreeLifecycleEvaluator.evaluate(baseInput(
            pr: makePR(state: "CLOSED", headRefOid: "abc1234")
        ))
        XCTAssertEqual(closed.phase, .prClosed)
        XCTAssertEqual(closed.reclaimability, .safeToReclaim)
        XCTAssertTrue(closed.risks.contains(.unmergedBranchRequiresForce))

        // 8. stale
        let stale = WorktreeLifecycleEvaluator.evaluate(baseInput(
            branch: makeBranch(lastCommitDate: now.addingTimeInterval(-15 * 86_400))
        ))
        XCTAssertEqual(stale.phase, .stale)
        XCTAssertEqual(stale.reclaimability, .safeToReclaim)

        // 9. active（有未提交改动 / 开放 PR / 未推送提交 / 进行中操作）
        let activeDirty = WorktreeLifecycleEvaluator.evaluate(baseInput(
            status: makeStatus(changesCount: 2)
        ))
        XCTAssertEqual(activeDirty.phase, .active)
        XCTAssertTrue(activeDirty.risks.contains(.uncommittedChanges(2)))

        let activePR = WorktreeLifecycleEvaluator.evaluate(baseInput(
            pr: makePR(state: "OPEN")
        ))
        XCTAssertEqual(activePR.phase, .active)

        let activeAhead = WorktreeLifecycleEvaluator.evaluate(baseInput(
            status: makeStatus(ahead: 3)
        ))
        XCTAssertEqual(activeAhead.phase, .active)
        XCTAssertTrue(activeAhead.risks.contains(.unpushedCommits(3)))

        let activeMerge = WorktreeLifecycleEvaluator.evaluate(baseInput(
            status: makeStatus(operation: .merge)
        ))
        XCTAssertEqual(activeMerge.phase, .active)
        XCTAssertTrue(activeMerge.risks.contains(.ongoingOperation(.merge)))

        // 10. ready
        let ready = WorktreeLifecycleEvaluator.evaluate(baseInput())
        XCTAssertEqual(ready.phase, .ready)
        XCTAssertEqual(ready.reclaimability, .keep)
    }

    func testFreshBranchFromDefaultIsNotMarkedMerged() {
        let fresh = WorktreeLifecycleEvaluator.evaluate(baseInput(
            worktree: makeWorktree(head: "main-oid"),
            branch: makeBranch(oid: "main-oid", upstreamIsGone: false),
            defaultBranchOID: "main-oid",
            mergedOIDs: ["main-oid"]
        ))
        XCTAssertEqual(fresh.phase, .ready)
        XCTAssertEqual(fresh.reclaimability, .keep)

        // 若上游已删除，即使 HEAD 与默认分支相同仍判定为 merged
        let goneBranch = WorktreeLifecycleEvaluator.evaluate(baseInput(
            worktree: makeWorktree(head: "main-oid"),
            branch: makeBranch(oid: "main-oid", upstreamIsGone: true),
            defaultBranchOID: "main-oid",
            mergedOIDs: ["main-oid"]
        ))
        XCTAssertEqual(goneBranch.phase, .merged)
        XCTAssertEqual(goneBranch.reclaimability, .safeToReclaim)
    }

    func testSquashMergedPRIsDetectedAndFlagged() {
        // 压缩合并后 HEAD 不在 mergedOIDs 中，但 PR 已合并且无新提交
        let squash = WorktreeLifecycleEvaluator.evaluate(baseInput(
            worktree: makeWorktree(head: "feature-tip"),
            branch: makeBranch(oid: "feature-tip"),
            status: makeStatus(ahead: 0, behind: 0),
            mergedOIDs: ["main-oid"],
            pr: makePR(state: "MERGED", headRefOid: "feature-tip")
        ))
        XCTAssertEqual(squash.phase, .merged)
        XCTAssertTrue(squash.isSquashMergedCandidate)
        XCTAssertTrue(squash.risks.contains(.unmergedBranchRequiresForce))
        XCTAssertEqual(squash.reclaimability, .safeToReclaim)

        // PR 合并后若分支上产生了新提交，则不再判定为 merged
        let continued = WorktreeLifecycleEvaluator.evaluate(baseInput(
            worktree: makeWorktree(head: "new-commit-after-merge"),
            branch: makeBranch(oid: "new-commit-after-merge"),
            status: makeStatus(ahead: 1, behind: 0),
            mergedOIDs: ["main-oid"],
            pr: makePR(state: "MERGED", headRefOid: "old-merged-tip")
        ))
        XCTAssertEqual(continued.phase, .active)
        XCTAssertFalse(continued.isSquashMergedCandidate)
    }

    func testUnknownStatusNeverBecomesSafeToReclaim() {
        let unknown = WorktreeLifecycleEvaluator.evaluate(baseInput(
            status: nil,
            hasValidStatus: false,
            mergedOIDs: ["abc1234"]
        ))
        XCTAssertEqual(unknown.phase, .merged)
        XCTAssertFalse(unknown.isSafeToReclaim)
        XCTAssertEqual(unknown.reclaimability, .reclaimableWithWarning([.statusUnknown]))
    }

    func testPrimaryAndProtectedBranchesAreImmuneToMerged() {
        let primary = WorktreeLifecycleEvaluator.evaluate(baseInput(
            worktree: makeWorktree(name: "repo", branch: "main", head: "main-oid", isPrimary: true),
            branch: makeBranch(name: "main", oid: "main-oid", lastCommitDate: now.addingTimeInterval(-90 * 86_400)),
            mergedOIDs: ["main-oid"],
            pr: makePR(state: "MERGED", headRefOid: "main-oid")
        ))
        XCTAssertEqual(primary.phase, .ready)
        XCTAssertEqual(primary.reclaimability, .keep)
        XCTAssertTrue(primary.risks.contains(.primaryWorktree))

        let protectedSecondary = WorktreeLifecycleEvaluator.evaluate(baseInput(
            worktree: makeWorktree(name: "develop", branch: "develop", head: "dev-oid", isPrimary: false),
            branch: makeBranch(name: "develop", oid: "dev-oid", upstreamIsGone: true),
            mergedOIDs: ["dev-oid"],
            pr: makePR(state: "MERGED", headRefOid: "dev-oid")
        ))
        XCTAssertNotEqual(protectedSecondary.phase, .merged)
        XCTAssertEqual(protectedSecondary.reclaimability, .keep)

        // 受保护分支即使关联 PR 已关闭也不应判为 prClosed 或可回收
        let protectedClosedPR = WorktreeLifecycleEvaluator.evaluate(baseInput(
            worktree: makeWorktree(name: "develop", branch: "develop", head: "dev-oid", isPrimary: false),
            branch: makeBranch(name: "develop", oid: "dev-oid"),
            pr: makePR(state: "CLOSED", headRefOid: "dev-oid")
        ))
        XCTAssertNotEqual(protectedClosedPR.phase, .prClosed)
        XCTAssertEqual(protectedClosedPR.reclaimability, .keep)

        // 游离 HEAD 不应被标记为 squash-merge 候选分支
        let detachedMergedPR = WorktreeLifecycleEvaluator.evaluate(baseInput(
            worktree: makeWorktree(name: "detached", branch: nil, head: "tip-oid", isPrimary: false),
            branch: nil,
            mergedOIDs: ["main-oid"],
            pr: makePR(state: "MERGED", headRefOid: "tip-oid")
        ))
        XCTAssertFalse(detachedMergedPR.isSquashMergedCandidate)
        XCTAssertNotEqual(detachedMergedPR.phase, .merged)
    }

    func testSummarizeCountsAndDiskTotal() {
        let s1 = WorktreeLifecycleEvaluator.evaluate(baseInput(worktree: makeWorktree(name: "m", head: "m-oid"), mergedOIDs: ["m-oid"]))
        var s2Input = baseInput(worktree: makeWorktree(name: "d", head: "d-oid"), status: makeStatus(changesCount: 1), mergedOIDs: ["d-oid"])
        s2Input.diskUsageBytes = 1024
        let s2 = WorktreeLifecycleEvaluator.evaluate(s2Input)
        var s3Input = baseInput(worktree: makeWorktree(name: "r", head: "r-oid"))
        s3Input.diskUsageBytes = 2048
        let s3 = WorktreeLifecycleEvaluator.evaluate(s3Input)

        let summary = WorktreeLifecycleEvaluator.summarize([s1, s2, s3])
        XCTAssertEqual(summary.totalCount, 3)
        XCTAssertEqual(summary.mergedCount, 2)
        XCTAssertEqual(summary.readyCount, 1)
        XCTAssertEqual(summary.safeToReclaimCount, 1)
        XCTAssertEqual(summary.reclaimWithWarningCount, 1)
        XCTAssertEqual(summary.totalDiskUsageBytes, 3072)
    }
}
