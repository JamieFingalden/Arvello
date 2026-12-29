import SwiftUI

// MARK: - 工作树行

struct WorktreeRow: View {
    @Environment(\.controlActiveState) private var controlActiveState
    let repository: RepositoryModel
    let worktree: Worktree
    let isSelected: Bool
    /// 这个检出在哪台机器上。混合项目里本地行也标「本机」，远程行始终标服务器名。
    var marker: LocationMarker?

    /// 这一行对应的详情模型。可能还没建（没被选中过），那就只显示静态信息。
    private var detail: WorktreeModel? {
        repository.worktreeModel(for: worktree.path)
    }

    private var validStatus: WorktreeStatus? {
        guard let detail, detail.hasValidStatus else { return nil }
        return detail.status
    }

    private var preparationRun: WorktreePreparationRun? {
        repository.preparation.run(for: worktree.path)
    }

    private var lifecycleSnapshot: WorktreeLifecycleSnapshot? {
        repository.lifecycle.snapshot(for: worktree.path)
    }

    private var currentHeadCommit: String? {
        worktree.head ?? repository.branches.first(where: { $0.name == worktree.branch })?.oid
    }

    private var currentAheadCount: Int {
        if let status = validStatus {
            return status.ahead
        }
        return repository.branches.first(where: { $0.name == worktree.branch })?.ahead ?? 0
    }

    private var currentBehindCount: Int {
        if let status = validStatus {
            return status.behind
        }
        return repository.branches.first(where: { $0.name == worktree.branch })?.behind ?? 0
    }

    private var currentUpstream: String? {
        validStatus?.upstream ?? repository.branches.first(where: { $0.name == worktree.branch })?.upstream
    }

    private var pullRequest: PullRequest? {
        guard let pr = repository.sidebarPullRequest(forBranch: worktree.branch) ?? detail?.linkedPullRequest else {
            return nil
        }
        guard WorktreeBadgeLogic.shouldShowPullRequestBadge(
            pr: pr,
            currentHead: currentHeadCommit,
            aheadCount: currentAheadCount,
            behindCount: currentBehindCount
        ) else {
            return nil
        }
        return pr
    }

    /// 侧栏工作树行展示的 CI 状态。
    private var sidebarCIStatus: (status: CIStatus, label: String)? {
        guard let branch = worktree.branch else { return nil }
        let pipeline = repository.latestPipelineByRef[branch]
        let fallback = repository.pipelineStatusByRef[branch]
        guard let status = WorktreeBadgeLogic.shouldShowCIStatus(
            pipeline: pipeline,
            fallbackStatus: fallback,
            currentHead: currentHeadCommit,
            aheadCount: currentAheadCount,
            behindCount: currentBehindCount,
            upstream: currentUpstream,
            branch: branch
        ) else {
            return nil
        }
        return (status, status.label)
    }

    var body: some View {
        let ciInfo = sidebarCIStatus
        let status = validStatus.map(SidebarStatus.init)
        let pr = pullRequest
        let hasTrailingBadges = ciInfo != nil || pr != nil || status?.isVisible == true

        HStack(spacing: 6) {
            ArvelloSymbolView(
                .worktree(isPrimary: worktree.isPrimary, isBare: worktree.isBare),
                size: .medium,
                role: isSelected && controlActiveState != .inactive ? .accent : .secondary
            )
            .frame(width: 16)
            .help(tooltip)

            WorktreeIdentityLayout(spacing: 5) {
                // 单行显示分支名；同分支的多个工作树补上目录，完整路径仍可悬停查看。
                Text(displayLabel)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(.primary)
                    .help(tooltip)
                    .layoutValue(key: WorktreeIdentityRoleKey.self, value: .branch)

                // 同名分支在哪台机器上，靠这个胶囊区分。
                if let marker {
                    LocationBadge(marker: marker)
                        .layoutValue(key: WorktreeIdentityRoleKey.self, value: .location)
                }

                if worktree.isLocked {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                        .help(worktree.lockReason.flatMap { $0.isEmpty ? nil : String(localized: "已锁定：\($0)") } ?? String(localized: "已锁定的检出：git 清理时会被跳过"))
                        .sidebarFittingItem()
                }
                if worktree.isPrunable {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 9))
                        .foregroundStyle(.orange)
                        .help("目录已不存在，可以清理掉")
                        .sidebarFittingItem()
                }
                if let prepPhase = preparationRun?.phase {
                    switch prepPhase {
                    case .running:
                        ProgressView()
                            .controlSize(.mini)
                            .scaleEffect(0.65)
                            .frame(width: 11, height: 11)
                            .help("正在准备环境…")
                            .sidebarFittingItem()
                    case .awaitingTrust:
                        Image(systemName: "shield.lefthalf.filled")
                            .font(.system(size: 9))
                            .foregroundStyle(.orange)
                            .help("环境准备等待信任命令")
                            .sidebarFittingItem()
                    case .failed(_, let message):
                        Image(systemName: "exclamationmark.circle.fill")
                            .font(.system(size: 9))
                            .foregroundStyle(.red)
                            .help("环境准备失败：\(message)")
                            .sidebarFittingItem()
                    case .idle, .succeeded, .cancelled:
                        EmptyView()
                    }
                }
                if !worktree.isLocked,
                   !worktree.isPrunable,
                   preparationRun?.phase.isRunningOrAwaitingTrust != true,
                   preparationRun?.phase.isFailed != true,
                   let phase = lifecycleSnapshot?.phase {
                    switch phase {
                    case .merged:
                        Image(systemName: "arrow.triangle.merge")
                            .font(.system(size: 8.5))
                            .foregroundStyle(.purple)
                            .help("已合并可回收")
                            .sidebarFittingItem()
                    case .prClosed:
                        Image(systemName: "xmark.square")
                            .font(.system(size: 8.5))
                            .foregroundStyle(.orange)
                            .help("PR 已关闭")
                            .sidebarFittingItem()
                    case .stale:
                        Image(systemName: "clock")
                            .font(.system(size: 8.5))
                            .foregroundStyle(.tertiary)
                            .help("长期未活跃")
                            .sidebarFittingItem()
                    case .archived:
                        Image(systemName: "archivebox")
                            .font(.system(size: 8.5))
                            .foregroundStyle(.tertiary)
                            .help("已归档")
                            .sidebarFittingItem()
                    case .orphaned, .preparing, .prepareFailed, .locked, .active, .ready:
                        EmptyView()
                    }
                }
                if worktree.isDetached, let head = worktree.head {
                    // 游离 HEAD：名字旁边给个短 SHA，其它细节看悬停。
                    Text(String(head.prefix(7)))
                        .font(.system(size: 10, design: .monospaced))
                        .monospacedDigit()
                        .lineLimit(1)
                        .fixedSize()
                        .foregroundStyle(.tertiary)
                        .sidebarFittingItem()
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if let error = detail?.statusReadError {
                Image(systemName: "exclamationmark.triangle")
                    .foregroundStyle(.orange).help("工作树状态读取失败 · \(error)")
            }
            if hasTrailingBadges {
                trailingBadges(ciInfo: ciInfo, status: status, pullRequest: pr)
                    .fixedSize()
                    .layoutPriority(1)
            }
        }
        .frame(height: SidebarMetrics.rowHeight, alignment: .center)
        // plain Button 默认只命中文字和图标；撑满并声明命中形状，
        // 让整条侧栏行（包括中间空白）都能点击。
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    /// 行上显示的名字：分支优先（目录名常常就是分支名，两行叠着反而重复）。
    private var displayLabel: String {
        repository.worktreeDisplayLabel(for: worktree)
    }

    /// 悬停提示把完整信息补齐：检出状态 + 目录名 + 完整路径。
    /// 只挂在图标和名称上，不能挂整行 —— 挂整行会盖住右侧徽章自己的提示，
    /// 「N 个文件有改动」这类含义就永远显示不出来。
    private var tooltip: String {
        var lines = [String(localized: "检出：\(worktree.checkoutLabel)")]
        if worktree.name != displayLabel {
            lines.append(String(localized: "目录：\(worktree.name)"))
        }
        if let marker { lines.append(marker.text) }
        if let reason = worktree.lockReason, !reason.isEmpty {
            lines.append(String(localized: "已锁定：\(reason)"))
        }
        if let prepPhase = preparationRun?.phase {
            switch prepPhase {
            case .running(let index, let total):
                lines.append(String(localized: "正在准备环境（\(min(index + 1, max(1, total)))/\(max(1, total))）"))
            case .awaitingTrust:
                lines.append(String(localized: "环境准备等待信任确认"))
            case .failed(_, let message):
                lines.append(String(localized: "环境准备失败：\(message)"))
            case .idle, .succeeded, .cancelled:
                break
            }
        }
        if let snapshot = lifecycleSnapshot {
            lines.append(String(localized: "状态：\(snapshot.phase.label)"))
            if let note = snapshot.metadata.note, !note.isEmpty {
                lines.append(String(localized: "备注：\(note)"))
            }
        }
        if let error = detail?.statusReadError {
            lines.append(String(localized: "工作树状态读取失败 · ") + error)
        } else if let status = validStatus.map(SidebarStatus.init), status.isVisible {
            lines.append(status.summary)
        }
        lines.append(worktree.path.path)
        return lines.joined(separator: "\n")
    }

    private func trailingBadges(
        ciInfo: (status: CIStatus, label: String)?,
        status: SidebarStatus?,
        pullRequest: PullRequest?
    ) -> some View {
        HStack(spacing: 4) {
            // 侧栏只提示需要关注的流水线状态；若该失败已被后续新提交覆盖，则不展示。
            if let ciInfo {
                Image(systemName: ciInfo.status.systemImage)
                    .font(.system(size: 9))
                    .foregroundStyle(ciInfo.status.tint)
                    .help("CI：\(ciInfo.label)（\(worktree.branch ?? "")）")
            }

            if let status, status.isVisible {
                SidebarStatusBadges(info: status)
            }

            if let pullRequest {
                PullRequestBadge(pullRequest: pullRequest)
            }
        }
    }
}

/// 冲突、进行中的操作优先。同步数字收起后仍可悬停或用旁白读取。
struct SidebarStatus {
    let status: WorktreeStatus
    var isVisible: Bool {
        status.operation != nil || !status.isClean || status.ahead > 0 || status.behind > 0
    }
    var compactSync: Bool {
        (status.operation != nil || status.hasConflicts || (!status.isClean && status.ahead > 0 && status.behind > 0))
            && (status.ahead > 0 || status.behind > 0)
    }
    var summary: String {
        var parts: [String] = []
        if let operation = status.operation { parts.append(operation.label) }
        if status.hasConflicts { parts.append(String(localized: "\(status.conflictCount) 个冲突")) }
        if !status.isClean { parts.append(String(localized: "\(status.changes.count) 个文件有改动")) }
        if status.ahead > 0 { parts.append(String(localized: "领先 \(status.ahead) 个提交")) }
        if status.behind > 0 { parts.append(String(localized: "落后 \(status.behind) 个提交")) }
        return parts.joined(separator: " · ")
    }
}

struct SidebarStatusBadges: View {
    let info: SidebarStatus

    var body: some View {
        let status = info.status
        HStack(spacing: 4) {
            if let operation = status.operation {
                Image(systemName: operation.systemImage)
                    .font(ArvelloStyle.micro).foregroundStyle(.orange)
                    .help(operation.label)
            }
            if status.hasConflicts {
                Badge(text: "\(status.conflictCount)", systemImage: "exclamationmark.triangle.fill", tint: .red)
                    .help("有冲突未解决")
            } else if !status.isClean {
                Badge(text: "\(status.changes.count)", systemImage: "pencil", tint: .orange)
                    .help("\(status.changes.count) 个文件有改动")
            }

            if info.compactSync {
                Image(systemName: status.ahead == 0 ? "arrow.down" : status.behind == 0 ? "arrow.up" : "arrow.up.arrow.down")
                    .font(ArvelloStyle.micro).foregroundStyle(.secondary)
                    .help(info.summary)
            } else if status.ahead > 0 && status.behind > 0 {
                HStack(spacing: 3) {
                    Image(systemName: "arrow.up")
                    Text("\(status.ahead)")
                    Image(systemName: "arrow.down")
                        .foregroundStyle(.purple)
                    Text("\(status.behind)")
                        .foregroundStyle(.purple)
                }
                .lineLimit(1)
                .fixedSize()
                .font(ArvelloStyle.micro)
                .monospacedDigit()
                .padding(.horizontal, 6)
                .padding(.vertical, 1.5)
                .background(Color.primary.opacity(0.06), in: Capsule())
                .help("领先 \(status.ahead) 个提交，落后 \(status.behind) 个提交")
            } else if status.ahead > 0 {
                Badge(text: "\(status.ahead)", systemImage: "arrow.up", tint: .secondary)
                    .help("领先上游 \(status.ahead) 个提交")
            } else if status.behind > 0 {
                Badge(text: "\(status.behind)", systemImage: "arrow.down", tint: .purple)
                    .help("落后上游 \(status.behind) 个提交")
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(info.summary)
    }
}

struct WorktreeIdentityRoleKey: LayoutValueKey {
    enum Value: Sendable {
        case branch, location, accessory
    }

    static let defaultValue = Value.accessory
}

struct WorktreeIdentityLayout: Layout {
    var spacing: CGFloat
    private let branchReadableWidth: CGFloat = 44
    private let branchMinimumWithLocation: CGFloat = 28

    private struct Item {
        var proposal: ProposedViewSize
        var size: CGSize
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let sizes = items(for: proposal, subviews: subviews).map(\.size).filter { $0.width > 0 }
        return CGSize(width: totalWidth(sizes), height: sizes.map(\.height).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var gap: CGFloat = 0
        for (subview, item) in zip(subviews, items(for: ProposedViewSize(bounds.size), subviews: subviews)) {
            let visible = item.size.width > 0
            subview.place(at: CGPoint(x: x + (visible ? gap : 0), y: bounds.midY),
                          anchor: .leading, proposal: item.proposal)
            if visible {
                x += gap + item.size.width
                gap = spacing
            }
        }
    }

    private func totalWidth(_ sizes: [CGSize]) -> CGFloat {
        sizes.reduce(0) { $0 + $1.width } + CGFloat(max(0, sizes.count - 1)) * spacing
    }

    private func items(for proposal: ProposedViewSize, subviews: Subviews) -> [Item] {
        func measure(_ index: Int, _ offer: ProposedViewSize) -> Item {
            Item(proposal: offer, size: subviews[index].sizeThatFits(offer))
        }

        let ideal = subviews.indices.map { measure($0, .unspecified) }
        guard let available = proposal.width, totalWidth(ideal.map(\.size)) > available else { return ideal }

        var result = ideal
        var remaining = available
        var accessoryGap: CGFloat = 0
        for index in subviews.indices where subviews[index][WorktreeIdentityRoleKey.self] == .accessory {
            let cost = ideal[index].size.width + accessoryGap
            if cost <= remaining {
                remaining -= cost
                accessoryGap = spacing
            } else {
                result[index] = measure(index, .zero)
            }
        }
        let budget = max(0, remaining - accessoryGap)
        let branch = subviews.firstIndex { $0[WorktreeIdentityRoleKey.self] == .branch }
        let branchIdeal = branch.map { ideal[$0].size.width } ?? 0
        var branchWidth = budget
        if let location = subviews.firstIndex(where: { $0[WorktreeIdentityRoleKey.self] == .location }) {
            let minimum = measure(location, ProposedViewSize(width: 0, height: nil)).size.width
            let identityGap = branchIdeal > 0 ? spacing : 0
            let branchMinimum = min(branchIdeal, branchMinimumWithLocation)
            if minimum + identityGap + branchMinimum <= budget {
                let branchFloor = min(branchIdeal, branchReadableWidth)
                let maxForLocation = min(ideal[location].size.width, budget - branchFloor - identityGap)
                if maxForLocation < ideal[location].size.width {
                    let offer = ProposedViewSize(width: max(minimum, maxForLocation), height: nil)
                    result[location] = measure(location, offer)
                }
                // 胶囊收成纯图标时，实际省下的宽度直接还给分支名。
                branchWidth = max(0, budget - result[location].size.width - identityGap)
            } else {
                // 收起胶囊，把余下宽度留给分支名。
                result[location] = measure(location, .zero)
            }
        }
        if let branch, branchWidth < branchIdeal {
            let offer = branchWidth > 0 ? ProposedViewSize(width: branchWidth, height: nil) : .zero
            result[branch] = measure(branch, offer)
            // 保留已分配的宽度，避免字形取整后放置阶段跌破胶囊显示门槛。
            result[branch].size.width = branchWidth
        }
        return result
    }
}
