import AppKit
import os
import SwiftUI
import XCTest
@testable import Arvello

final class WorktreeLifecycleUITests: XCTestCase {
    private func makeSnapshot(
        name: String,
        branch: String? = nil,
        phase: WorktreeLifecyclePhase,
        reclaimability: Reclaimability = .keep,
        risks: [WorktreeSafetyRisk] = [],
        isPrimary: Bool = false,
        lockReason: String? = nil,
        archivedAt: Date? = nil,
        note: String? = nil,
        pr: PullRequest? = nil,
        lastActivityAt: Date? = nil
    ) -> WorktreeLifecycleSnapshot {
        let path = URL(fileURLWithPath: "/tmp/repo-worktrees/\(name)")
        let tree = Worktree(
            path: path,
            head: "abcdef123456",
            branch: branch ?? name,
            isBare: false,
            isDetached: branch == nil && name.hasPrefix("detached"),
            lockReason: lockReason,
            prunableReason: phase == .orphaned ? "gitdir file points to non-existent location" : nil,
            isPrimary: isPrimary
        )
        let metadata = WorktreeLifecycleMetadata(
            createdAt: lastActivityAt,
            lastOpenedAt: lastActivityAt,
            archivedAt: archivedAt,
            archivedLockedByArvello: false,
            note: note
        )
        return WorktreeLifecycleSnapshot(
            worktree: tree,
            phase: phase,
            risks: risks,
            reclaimability: reclaimability,
            lastActivityAt: lastActivityAt,
            linkedPullRequest: pr,
            diskUsageBytes: nil,
            isSquashMergedCandidate: false,
            metadata: metadata,
            preparationMessage: phase == .prepareFailed ? "npm ci 失败" : nil
        )
    }

    func testLifecycleFilterCategories() {
        let primary = makeSnapshot(name: "main", phase: .ready, isPrimary: true)
        let mergedSafe = makeSnapshot(name: "feat-done", phase: .merged, reclaimability: .safeToReclaim)
        let mergedDirty = makeSnapshot(
            name: "feat-dirty",
            phase: .merged,
            reclaimability: .reclaimableWithWarning([.uncommittedChanges(2)]),
            risks: [.uncommittedChanges(2)]
        )
        let prClosed = makeSnapshot(name: "feat-closed", phase: .prClosed, reclaimability: .safeToReclaim)
        let stale = makeSnapshot(name: "old-spike", phase: .stale, reclaimability: .safeToReclaim)
        let orphaned = makeSnapshot(name: "ghost-wt", phase: .orphaned, reclaimability: .safeToReclaim)
        let locked = makeSnapshot(name: "keep-lock", phase: .locked, risks: [.locked("排查")], lockReason: "排查")
        let archived = makeSnapshot(name: "old-archive", phase: .archived, archivedAt: Date())
        let failed = makeSnapshot(name: "broken-env", phase: .prepareFailed)

        let all = [primary, mergedSafe, mergedDirty, prClosed, stale, orphaned, locked, archived, failed]

        XCTAssertEqual(WorktreeLifecycleFilter.filterAndSort(all, filter: .all, searchText: "").count, all.count)
        XCTAssertEqual(
            Set(WorktreeLifecycleFilter.filterAndSort(all, filter: .reclaimable, searchText: "").map(\.worktree.name)),
            Set(["feat-done", "feat-dirty", "feat-closed", "old-spike", "ghost-wt"])
        )
        XCTAssertEqual(
            Set(WorktreeLifecycleFilter.filterAndSort(all, filter: .safeToReclaim, searchText: "").map(\.worktree.name)),
            Set(["feat-done", "feat-closed", "old-spike", "ghost-wt"])
        )
        XCTAssertEqual(
            WorktreeLifecycleFilter.filterAndSort(all, filter: .merged, searchText: "").map(\.worktree.name),
            ["feat-done", "feat-dirty"]
        )
        XCTAssertEqual(
            WorktreeLifecycleFilter.filterAndSort(all, filter: .prClosed, searchText: "").map(\.worktree.name),
            ["feat-closed"]
        )
        XCTAssertEqual(
            WorktreeLifecycleFilter.filterAndSort(all, filter: .stale, searchText: "").map(\.worktree.name),
            ["old-spike"]
        )
        XCTAssertEqual(
            WorktreeLifecycleFilter.filterAndSort(all, filter: .orphaned, searchText: "").map(\.worktree.name),
            ["ghost-wt"]
        )
        XCTAssertEqual(
            WorktreeLifecycleFilter.filterAndSort(all, filter: .locked, searchText: "").map(\.worktree.name),
            ["keep-lock"]
        )
        XCTAssertEqual(
            WorktreeLifecycleFilter.filterAndSort(all, filter: .archived, searchText: "").map(\.worktree.name),
            ["old-archive"]
        )
        XCTAssertEqual(
            WorktreeLifecycleFilter.filterAndSort(all, filter: .prepareFailed, searchText: "").map(\.worktree.name),
            ["broken-env"]
        )
    }

    func testLifecycleSearchMatchesBranchNoteAndOrderPrioritizesPrimaryAndIssues() {
        let now = Date()
        let primary = makeSnapshot(name: "main", phase: .ready, isPrimary: true, lastActivityAt: now.addingTimeInterval(-3600))
        let orphan = makeSnapshot(name: "orphan-a", phase: .orphaned, reclaimability: .safeToReclaim)
        let failed = makeSnapshot(name: "prep-fail", phase: .prepareFailed, note: "等待公司 VPN")
        let merged = makeSnapshot(name: "merged-ok", branch: "feature/pay", phase: .merged, reclaimability: .safeToReclaim)

        let sorted = WorktreeLifecycleFilter.filterAndSort([merged, failed, orphan, primary], filter: .all, searchText: "")
        XCTAssertEqual(sorted.map(\.worktree.name), ["main", "orphan-a", "prep-fail", "merged-ok"])

        let noteHits = WorktreeLifecycleFilter.filterAndSort(sorted, filter: .all, searchText: "vpn")
        XCTAssertEqual(noteHits.map(\.worktree.name), ["prep-fail"])

        let branchHits = WorktreeLifecycleFilter.filterAndSort(sorted, filter: .all, searchText: "feature/pay")
        XCTAssertEqual(branchHits.map(\.worktree.name), ["merged-ok"])
    }

    func testPreparationIndicatorMapping() {
        XCTAssertEqual(WorktreePreparationIndicator(phase: nil), .none)
        XCTAssertEqual(WorktreePreparationIndicator(phase: .idle), .none)
        XCTAssertEqual(WorktreePreparationIndicator(phase: .awaitingTrust), .awaitingTrust)
        XCTAssertEqual(WorktreePreparationIndicator(phase: .running(stepIndex: 0, total: 2)), .running)
        XCTAssertEqual(WorktreePreparationIndicator(phase: .failed(stepIndex: 1, message: "boom")), .failed("boom"))
        XCTAssertEqual(WorktreePreparationIndicator(phase: .succeeded), .succeeded)
        XCTAssertEqual(WorktreePreparationIndicator(phase: .cancelled), .cancelled)
    }

    @MainActor
    func testSidebarLifecycleAccessoryCollapsesInNarrowWidth() throws {
        let branchLabel = "feature/very-long-branch-name-for-sidebar"
        let measurements = Measurements()
        let identity = WorktreeIdentityLayout(spacing: 5) {
            Probe(part: .branch, measurements: measurements) {
                Text(branchLabel).font(ArvelloStyle.body).lineLimit(1).truncationMode(.middle)
            }
            .layoutValue(key: WorktreeIdentityRoleKey.self, value: .branch)

            Probe(part: .prep, measurements: measurements) {
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(.red)
                    .sidebarFittingItem()
            }

            Probe(part: .lifecycle, measurements: measurements) {
                Image(systemName: "arrow.triangle.merge")
                    .font(.system(size: 8.5))
                    .foregroundStyle(.purple)
                    .sidebarFittingItem()
            }
        }

        // 宽栏下：分支与辅助图标均正常可见。
        let wideSize = try size(of: identity, width: ArvelloStyle.sidebarWidth)
        XCTAssertLessThanOrEqual(wideSize.width, ArvelloStyle.sidebarWidth)
        XCTAssertGreaterThan(measurements.widths[.prep] ?? 0, 0)
        XCTAssertGreaterThan(measurements.widths[.lifecycle] ?? 0, 0)

        // 极窄宽度下：超出可用预算的辅助图标必须自动收起，且绝不溢出提议宽度。
        let narrowMeasurements = Measurements()
        let narrowIdentity = WorktreeIdentityLayout(spacing: 5) {
            Probe(part: .branch, measurements: narrowMeasurements) {
                Text(branchLabel).font(ArvelloStyle.body).lineLimit(1).truncationMode(.middle)
            }
            .layoutValue(key: WorktreeIdentityRoleKey.self, value: .branch)

            Probe(part: .prep, measurements: narrowMeasurements) {
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(.red)
                    .sidebarFittingItem()
            }

            Probe(part: .lifecycle, measurements: narrowMeasurements) {
                Image(systemName: "arrow.triangle.merge")
                    .font(.system(size: 8.5))
                    .foregroundStyle(.purple)
                    .sidebarFittingItem()
            }
        }
        let narrowSize = try size(of: narrowIdentity, width: 14)
        XCTAssertLessThanOrEqual(narrowSize.width, 14)
        XCTAssertEqual(narrowMeasurements.widths[.lifecycle], 0)

        let zeroMeasurements = Measurements()
        let zeroIdentity = WorktreeIdentityLayout(spacing: 5) {
            Probe(part: .branch, measurements: zeroMeasurements) {
                Text(branchLabel).font(ArvelloStyle.body).lineLimit(1).truncationMode(.middle)
            }
            .layoutValue(key: WorktreeIdentityRoleKey.self, value: .branch)

            Probe(part: .prep, measurements: zeroMeasurements) {
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(.red)
                    .sidebarFittingItem()
            }

            Probe(part: .lifecycle, measurements: zeroMeasurements) {
                Image(systemName: "arrow.triangle.merge")
                    .font(.system(size: 8.5))
                    .foregroundStyle(.purple)
                    .sidebarFittingItem()
            }
        }
        let zeroSize = try size(of: zeroIdentity, width: 0)
        XCTAssertEqual(zeroSize.width, 0)
        XCTAssertEqual(zeroMeasurements.widths[.prep], 0)
        XCTAssertEqual(zeroMeasurements.widths[.lifecycle], 0)
    }

    @MainActor
    private func size(of view: some View, width: CGFloat? = nil, height: CGFloat? = nil) throws -> CGSize {
        let renderer = ImageRenderer(content: view)
        renderer.proposedSize = ProposedViewSize(width: width, height: height)
        var size: CGSize?
        renderer.render { measured, _ in size = measured }
        return try XCTUnwrap(size)
    }

    private enum Part: Sendable {
        case branch, prep, lifecycle
    }

    private final class Measurements: Sendable {
        private let storage = OSAllocatedUnfairLock(initialState: [Part: CGFloat]())
        var widths: [Part: CGFloat] { storage.withLock { $0 } }
        func record(_ width: CGFloat, for part: Part) {
            storage.withLock { $0[part] = width }
        }
    }

    private struct Probe: Layout {
        let part: Part
        let measurements: Measurements

        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
            subviews[0].sizeThatFits(proposal)
        }

        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
            measurements.record(bounds.width, for: part)
            subviews[0].place(at: bounds.origin, anchor: .topLeading, proposal: proposal)
        }
    }
}
