import AppKit
import os
import SwiftUI
import XCTest
@testable import Arvello

final class SidebarBadgeLayoutTests: XCTestCase {
    private let ubuntu = LocationMarker(text: "Ubuntu", systemImage: "server.rack")
    private let longHost = LocationMarker(text: "production-ubuntu-server-east-01", systemImage: "server.rack")

    func testBusyStatusPrioritizesConflictAndKeepsSyncDetails() {
        var status = WorktreeStatus.empty
        status.ahead = 123
        status.behind = 42
        status.operation = .rebase
        status.changes = [FileChange(path: "conflict", unstaged: .unmerged, conflict: .bothModified)]
        let badges = SidebarStatus(status: status)
        XCTAssertTrue(badges.compactSync)
        XCTAssertTrue(badges.summary.contains("变基中"))
        XCTAssertTrue(badges.summary.contains("1 个冲突"))
        XCTAssertTrue(badges.summary.contains("领先 123"))
        XCTAssertTrue(badges.summary.contains("落后 42"))
        XCTAssertFalse(SidebarStatus(status: .empty).isVisible)
        status.changes = []
        status.operation = nil
        XCTAssertFalse(SidebarStatus(status: status).compactSync)
    }

    @MainActor
    func testNumericBadgesKeepTheirIntrinsicWidths() throws {
        let one = Badge(text: "1", systemImage: "arrow.up", tint: .secondary)
        let fifteen = Badge(text: "15", systemImage: "arrow.up", tint: .secondary)
        XCTAssertGreaterThan(try size(of: fifteen, width: 200).width, try size(of: one, width: 200).width)

        for badge in [
            Badge(text: "8", systemImage: "pencil", tint: .orange),
            fifteen,
            Badge(text: "128", systemImage: "arrow.up", tint: .secondary)
        ] {
            let ideal = try size(of: badge, width: 200)
            XCTAssertGreaterThan(ideal.width, 20)
            XCTAssertEqual(try size(of: badge, width: 20), ideal, "窄宽提议应保留整个数字胶囊")
        }
    }

    @MainActor
    func testShortLocationBadgesStayCompact() throws {
        let server = LocationBadge(marker: ubuntu)
        let local = LocationBadge(marker: .local)
        XCTAssertLessThan(try size(of: server, width: 200).width, 80)
        XCTAssertLessThan(try size(of: local, width: 200).width, 50)
        XCTAssertGreaterThan(try size(of: local, width: 0).width, 0, "最小宽度查询应保留本机文字")
    }

    @MainActor
    func testLongHostnameIsCappedAndNarrowServerBadgeShowsOnlyItsIcon() throws {
        let server = LocationBadge(marker: ubuntu)
        let longServer = LocationBadge(marker: longHost)
        XCTAssertLessThanOrEqual(try size(of: longServer, width: 200).width, 88)
        XCTAssertLessThanOrEqual(try size(of: longServer, width: 60).width, 60)

        let iconOnly = try size(of: server, width: 30)
        XCTAssertGreaterThan(iconOnly.width, 16)
        XCTAssertLessThan(iconOnly.width, 30)
        XCTAssertEqual(iconOnly, try size(of: longServer, width: 30), "纯图标胶囊的宽度与主机名无关")
        XCTAssertEqual(iconOnly, try size(of: server, width: 0))
    }

    @MainActor
    func testCollapsedLocationBadgeHasNoSizeOrVisiblePixels() throws {
        for marker in [LocationMarker.local, ubuntu] {
            let badge = LocationBadge(marker: marker)
            XCTAssertEqual(try size(of: badge, width: 0, height: 0), .zero)

            let renderer = ImageRenderer(content: CollapsedBadgeCanvas { badge })
            let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
            let isTransparent = (0..<bitmap.pixelsHigh).allSatisfy { y in
                (0..<bitmap.pixelsWide).allSatisfy { x in bitmap.colorAt(x: x, y: y)?.alphaComponent == 0 }
            }
            XCTAssertTrue(isTransparent, "收起 \(marker.text) 后胶囊不应留下描边")
        }
    }

    @MainActor
    func testIdentitySharesWidthWithLocationAndAccessories() throws {
        let longBranch = "feature/very-long-worktree-branch"
        let shortBranch = "fix/fgj"
        let branchIdeal = try size(of: branch(shortBranch)).width
        let ubuntuIdeal = try size(of: LocationBadge(marker: ubuntu)).width
        let iconOnly = try size(of: LocationBadge(marker: ubuntu), width: 0).width

        let short = Measurements()
        let shortIdentity = identity(shortBranch, marker: ubuntu, measurements: short)
        let shortSize = try size(of: shortIdentity, width: 120)
        XCTAssertEqual(short.widths[.branch], branchIdeal)
        XCTAssertEqual(short.widths[.location], ubuntuIdeal)
        XCTAssertEqual(shortSize.width, branchIdeal + 5 + ubuntuIdeal, accuracy: 1)

        let long = Measurements()
        let narrowWidth: CGFloat = 79
        let longSize = try size(of: identity(longBranch, marker: ubuntu, measurements: long), width: narrowWidth)
        let reclaimedBranchWidth = try size(of: branch(longBranch), width: narrowWidth - 5 - iconOnly).width
        XCTAssertEqual(long.widths[.location], iconOnly)
        XCTAssertEqual(long.widths[.branch], reclaimedBranchWidth, "图标折叠节省的宽度应回到分支名")
        XCTAssertLessThanOrEqual(longSize.width, narrowWidth)

        let longLocation = Measurements()
        let cappedSize = try size(of: identity(shortBranch, marker: longHost, measurements: longLocation), width: 110)
        XCTAssertEqual(longLocation.widths[.branch], branchIdeal)
        XCTAssertLessThanOrEqual(try XCTUnwrap(longLocation.widths[.location]), 110 - branchIdeal - 5)
        XCTAssertLessThanOrEqual(cappedSize.width, 110)

        let locked = Measurements()
        let lockIdeal = try size(of: Image(systemName: "lock.fill").font(.system(size: 9))).width
        let lockedSize = try size(of: identity(shortBranch, locked: true, measurements: locked), width: 80)
        XCTAssertEqual(locked.widths[.branch], branchIdeal)
        XCTAssertEqual(locked.widths[.lock], lockIdeal)
        XCTAssertEqual(lockedSize.width, branchIdeal + 5 + lockIdeal, accuracy: 1)
    }

    @MainActor
    func testIdentityHidesLocationBeforeBranchBecomesUnreadable() throws {
        for marker in [LocationMarker.local, ubuntu] {
            let locationMinimum = try size(of: LocationBadge(marker: marker), width: 0).width
            for label in ["fix/fgj", "feature/very-long-worktree-branch", "dev"] {
                let minimumBranchWidth = min(try size(of: branch(label)).width, 28)
                let threshold = locationMinimum + 5 + minimumBranchWidth
                let budget = threshold - 1
                let measurements = Measurements()
                let row = identity(label, marker: marker, measurements: measurements)
                let expected = try size(of: branch(label), width: budget).width

                XCTAssertLessThanOrEqual(try size(of: row, width: budget).width, budget)
                XCTAssertEqual(measurements.widths[.location], 0, "\(marker.text) 应让出空间给分支名")
                XCTAssertEqual(measurements.widths[.branch], expected, "分支名应获得全部可用宽度")
                XCTAssertGreaterThanOrEqual(expected, minimumBranchWidth, "分支名应保留可读宽度")

                XCTAssertLessThanOrEqual(try size(of: row, width: threshold).width, threshold)
                XCTAssertEqual(measurements.widths[.location], locationMinimum, "刚好放得下时应保留胶囊")
                XCTAssertEqual(measurements.widths[.branch], try size(of: branch(label), width: minimumBranchWidth).width)
                XCTAssertEqual(try size(of: row, width: 0).width, 0)
            }
        }
    }

    @MainActor
    func testDefaultSidebarWidthFitsBranchLocationAndBothBadges() throws {
        let changed = Badge(text: "8", systemImage: "pencil", tint: .orange)
        let ahead = Badge(text: "15", systemImage: "arrow.up", tint: .secondary)
        let measurements = Measurements()
        let row = HStack(spacing: 6) {
            ArvelloSymbolView(.worktree(isPrimary: false, isBare: false), size: .medium, role: .secondary)
                .frame(width: 16)
            identity("fix/fgj", marker: ubuntu, measurements: measurements)
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 4) {
                Probe(part: .changed, measurements: measurements) { changed }
                Probe(part: .ahead, measurements: measurements) { ahead }
            }
            .fixedSize()
            .layoutPriority(1)
        }
        .padding(.leading, 18)
        .padding(.horizontal, 8)

        let rowSize = try size(of: row, width: ArvelloStyle.sidebarWidth)
        XCTAssertLessThanOrEqual(rowSize.width, ArvelloStyle.sidebarWidth)
        XCTAssertEqual(measurements.widths[.branch], try size(of: branch("fix/fgj")).width)
        XCTAssertEqual(measurements.widths[.location], try size(of: LocationBadge(marker: ubuntu)).width)
        XCTAssertEqual(measurements.widths[.changed], try size(of: changed).width)
        XCTAssertEqual(measurements.widths[.ahead], try size(of: ahead).width)
    }

    @MainActor
    private func branch(_ label: String) -> some View {
        Text(label).font(ArvelloStyle.body).lineLimit(1).truncationMode(.middle)
    }

    @MainActor
    private func identity(
        _ label: String, marker: LocationMarker? = nil, locked: Bool = false, measurements: Measurements
    ) -> some View {
        WorktreeIdentityLayout(spacing: 5) {
            Probe(part: .branch, measurements: measurements) { branch(label) }
                .layoutValue(key: WorktreeIdentityRoleKey.self, value: .branch)
            if let marker {
                Probe(part: .location, measurements: measurements) { LocationBadge(marker: marker) }
                    .layoutValue(key: WorktreeIdentityRoleKey.self, value: .location)
            }
            if locked {
                Probe(part: .lock, measurements: measurements) {
                    Image(systemName: "lock.fill").font(.system(size: 9))
                }
            }
        }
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
        case branch, location, lock, changed, ahead
    }

    // 给零尺寸子视图留一圈透明像素，以便检查残留描边。
    private struct CollapsedBadgeCanvas: Layout {
        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
            CGSize(width: 24, height: 24)
        }

        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
            subviews[0].place(at: CGPoint(x: bounds.midX, y: bounds.midY), proposal: .zero)
        }
    }

    private final class Measurements: Sendable {
        private let storage = OSAllocatedUnfairLock(initialState: [Part: CGFloat]())

        var widths: [Part: CGFloat] { storage.withLock { $0 } }

        func record(_ width: CGFloat, for part: Part) {
            storage.withLock { $0[part] = width }
        }
    }

    // 透传布局提议，在实际放置时记录子视图的尺寸。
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
