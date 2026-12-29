import SwiftUI

// MARK: - 小组件

/// 工作树行的位置标记：这个检出在哪台机器上。
struct LocationMarker: Equatable {
    var text: String
    var systemImage: String?

    /// 本机。只在「混合项目」里显示 —— 纯本地项目里那是默认态，标了反而吵。
    static let local = LocationMarker(text: String(localized: "本机"), systemImage: nil)

    static func server(_ server: RemoteServer) -> LocationMarker {
        LocationMarker(text: server.displayName, systemImage: "server.rack")
    }
}

/// 位置标记的胶囊形态：跟 Badge 一个家族，但更安静 ——
/// 它是身份信息（在哪台机器上），不是需要行动的告警。
struct LocationBadge: View {
    let marker: LocationMarker

    var body: some View {
        LocationCapsuleContentLayout {
            if let systemImage = marker.systemImage {
                Image(systemName: systemImage)
                    .font(SidebarBadgeStyle.iconFont)
                    .sidebarFittingItem()
                    .layoutValue(key: LocationPartKey.self, value: .icon)
            }
            Text(marker.text)
                .font(ArvelloStyle.micro)
                .monospacedDigit()
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutValue(key: LocationPartKey.self, value: .text)
        }
        .sidebarBadgeCapsule(tint: .secondary)
        .help("这份工作树检出在：\(marker.text)")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(marker.text)
    }
}

private struct LocationPartKey: LayoutValueKey {
    enum Value: Sendable {
        case icon, text
    }

    static let defaultValue = Value.text
}

struct LocationCapsuleContentLayout: Layout {
    var maxWidth: CGFloat = 88
    private let readableTextWidth: CGFloat = 22
    private let iconOnlyPadding: CGFloat = 5

    private struct Content {
        var iconWidth: CGFloat
        var textProposal: ProposedViewSize
        var textOffset: CGFloat
        var padding: CGFloat
        var size: CGSize
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        if proposal.width == 0 && proposal.height == 0 { return .zero }
        return content(width: proposal.width, subviews: subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let centerLeading = CGPoint(x: bounds.minX, y: bounds.midY)
        guard !bounds.isEmpty else {
            for subview in subviews {
                subview.place(at: centerLeading, anchor: .leading, proposal: .zero)
            }
            return
        }

        let content = content(width: bounds.width, subviews: subviews)
        for subview in subviews {
            let isIcon = subview[LocationPartKey.self] == .icon
            let offset = isIcon ? content.padding : content.textOffset
            let offer = isIcon ? ProposedViewSize(width: content.iconWidth, height: nil) : content.textProposal
            subview.place(at: CGPoint(x: bounds.minX + offset, y: bounds.midY), anchor: .leading, proposal: offer)
        }
    }

    private func content(width: CGFloat?, subviews: Subviews) -> Content {
        let icon = subviews.first { $0[LocationPartKey.self] == .icon }
        let text = subviews.first { $0[LocationPartKey.self] == .text }
        let iconSize = icon?.sizeThatFits(.unspecified) ?? .zero
        let textIdeal = text?.sizeThatFits(.unspecified) ?? .zero
        let limit = min(width ?? maxWidth, maxWidth)
        let padding = SidebarBadgeStyle.horizontalPadding
        let iconWithGap = iconSize.width + (icon == nil ? 0 : SidebarBadgeStyle.spacing)
        let availableText = limit - 2 * padding - iconWithGap
        let textFloor = min(textIdeal.width, readableTextWidth)
        if icon != nil && availableText < textFloor {
            return Content(iconWidth: iconSize.width, textProposal: .zero, textOffset: iconOnlyPadding,
                           padding: iconOnlyPadding,
                           size: CGSize(width: iconSize.width + 2 * iconOnlyPadding,
                                        height: max(SidebarBadgeStyle.minHeight, iconSize.height)))
        }

        let textWidth = max(textFloor, availableText)
        let textProposal = textWidth >= textIdeal.width ? .unspecified : ProposedViewSize(width: textWidth, height: nil)
        let textSize = text?.sizeThatFits(textProposal) ?? .zero
        // 放置阶段按实际宽度重算，文字保留的空间要达到展开门槛。
        let reservedTextWidth = max(textFloor, textSize.width)
        return Content(iconWidth: iconSize.width, textProposal: textProposal, textOffset: padding + iconWithGap,
                       padding: padding,
                       size: CGSize(width: 2 * padding + iconWithGap + reservedTextWidth,
                                    height: max(SidebarBadgeStyle.minHeight, iconSize.height, textSize.height)))
    }
}

private enum SidebarBadgeStyle {
    static let spacing: CGFloat = 3
    static let horizontalPadding: CGFloat = 6
    static let minHeight: CGFloat = 16
    static let iconFont = Font.system(size: 8.5, weight: .medium)
}

private struct SidebarBadgeCapsuleShape: Shape {
    func path(in rect: CGRect) -> Path {
        rect.isEmpty ? Path() : Capsule().path(in: rect)
    }
}

extension View {
    fileprivate func sidebarBadgeCapsule(tint: Color) -> some View {
        foregroundStyle(tint)
            .background(tint.opacity(0.08), in: SidebarBadgeCapsuleShape())
            .overlay {
                SidebarBadgeCapsuleShape().stroke(tint.opacity(0.18), lineWidth: 0.5)
            }
    }

    // 图标和短 SHA 以完整尺寸显示，空间连一项也容不下时收起该项。
    func sidebarFittingItem() -> some View {
        ViewThatFits(in: .horizontal) {
            self
            Color.clear.frame(width: 0, height: 0)
        }
    }
}

struct Badge: View {
    let text: String
    let systemImage: String?
    let tint: Color

    init(text: String, systemImage: String? = nil, tint: Color) {
        self.text = text
        self.systemImage = systemImage
        self.tint = tint
    }

    var body: some View {
        HStack(spacing: SidebarBadgeStyle.spacing) {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(SidebarBadgeStyle.iconFont)
            }
            Text(text)
                .font(ArvelloStyle.micro)
                .monospacedDigit()
                .lineLimit(1)
        }
        .fixedSize()
        .padding(.horizontal, SidebarBadgeStyle.horizontalPadding)
        .frame(minHeight: SidebarBadgeStyle.minHeight)
        .sidebarBadgeCapsule(tint: tint)
        .accessibilityElement(children: .combine)
    }
}

struct PullRequestBadge: View {
    let pullRequest: PullRequest

    var body: some View {
        ArvelloSymbolView(.pullRequest(status: pullRequest.status), size: .medium, role: .custom(tint),
                        isDecorative: false)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(helpText)
            .help(helpText)
    }

    static let iconBundle = Bundle.main.url(forResource: "Arvello_Arvello", withExtension: "bundle")
        .flatMap { Bundle(url: $0) } ?? Bundle.module

    static func iconImage(for status: PullRequest.Status) -> NSImage? {
        iconBundle.url(forResource: iconName(for: status), withExtension: "png")
            .flatMap { NSImage(contentsOf: $0) }
    }

    static func iconName(for status: PullRequest.Status) -> String {
        switch status {
        case .open: "pull-request-open"
        case .draft: "pull-request-draft"
        case .merged: "pull-request-merged"
        case .closed: "pull-request-closed"
        }
    }

    private var tint: Color {
        switch pullRequest.status {
        case .open: pullRequest.checks.isFailing ? .red : .green
        case .draft: .gray
        case .merged: Color(red: 146 / 255, green: 79 / 255, blue: 247 / 255)
        case .closed: .orange
        }
    }

    private var helpText: String {
        var parts = ["PR #\(pullRequest.number) · \(pullRequest.status.label)"]
        if let review = pullRequest.review.label { parts.append(review) }
        if let checks = pullRequest.checks.label { parts.append(checks) }
        return parts.joined(separator: " · ")
    }
}

extension PullRequest.CheckRollup {
    var isFailing: Bool {
        if case .failing = self { return true }
        return false
    }
}

// MARK: - 工作树行徽章展示决策逻辑

enum WorktreeBadgeLogic {
    /// 判断 upstream 是否跟踪了目标分支 ref（例如 origin/feature 跟踪 feature）。
    static func isTracking(upstream: String?, ref: String) -> Bool {
        guard let upstream = upstream?.trimmingCharacters(in: .whitespacesAndNewlines), !upstream.isEmpty,
              !ref.isEmpty else {
            return false
        }
        let cleanRef = ref.hasPrefix("refs/heads/") ? String(ref.dropFirst("refs/heads/".count)) : ref
        if upstream == cleanRef { return true }
        let stripped = RefParser.stripRemotePrefix(upstream)
        return stripped == cleanRef
    }

    /// 判定是否应在侧栏展示已合并/已关闭的 PR 图标。
    /// 规则：
    /// 1. 活跃中的 PR（.open / .draft）始终展示；
    /// 2. 已结束的 PR（.merged / .closed）：
    ///    - 若落后远端（behind > 0），说明本地尚未包含远端合并后的新提交，展示合并图标；
    ///    - 若 PR 记录了 headRefOid，且与当前工作树 HEAD 匹配（相同提交），说明当前仍处于该合并点，展示图标（即使 ahead > 0）；
    ///    - 若 headRefOid 与当前 HEAD 不匹配，且本地有新提交向前移动（ahead > 0），不展示；
    ///    - 仅在 headRefOid 缺失时，才退回根据 aheadCount > 0 判定。
    static func shouldShowPullRequestBadge(
        pr: PullRequest,
        currentHead: String?,
        aheadCount: Int,
        behindCount: Int = 0
    ) -> Bool {
        if pr.isActive { return true }
        return !hasNewCommitsSinceMerge(pr: pr, currentHead: currentHead, aheadCount: aheadCount, behindCount: behindCount)
    }

    static func hasNewCommitsSinceMerge(
        pr: PullRequest,
        currentHead: String?,
        aheadCount: Int,
        behindCount: Int = 0
    ) -> Bool {
        // 1. 若落后远端，本地不可能有领先合并点的新提交
        if behindCount > 0 {
            return false
        }

        // 2. 如果有明确的 headRefOid，直接与当前提交进行精确比对
        if let currentHead, let prHead = pr.headRefOid, !prHead.isEmpty {
            let normalizedCurrent = currentHead.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let normalizedPR = prHead.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if normalizedCurrent.hasPrefix(normalizedPR) || normalizedPR.hasPrefix(normalizedCurrent) {
                // 当前提交正是被合并的提交，没有新提交
                return false
            } else {
                // HEAD 已经移动，且本地有新提交向前推进
                return aheadCount > 0
            }
        }

        // 3. 只有在缺少 headRefOid 时，才以领先上游判断
        return aheadCount > 0
    }

    /// 判定是否应在侧栏展示 CI 状态图标。
    /// 规则：
    /// 1. 成功态（.success）不展示在侧边栏（保留在 CI 详情页）；
    /// 2. 运行中或等待中的状态（!isFinal）始终展示；
    /// 3. 已终态的异常状态（.failed, .canceled 等）：
    ///    - 若工作树跟踪的是其他上游（例如 feature 跟踪 main），ahead/behind 并不描述与远端 feature 的关系，不能据此隐藏失败；
    ///    - 若本地分支落后远端（behind > 0），远端流水线正是针对远端最新提交执行的，绝不能隐去失败提示；
    ///    - 若流水线记录了 sha，且与当前工作树 HEAD 匹配（SHA 相同），说明失败正对应当前提交，必须展示（即使 ahead > 0）；
    ///    - 只有当本地跟踪对应远端分支、未落后远端且本地切实产生新提交（ahead > 0 且 HEAD SHA 不同）时，才隐去旧失败。
    static func shouldShowCIStatus(
        pipeline: CIPipeline?,
        fallbackStatus: CIStatus?,
        currentHead: String?,
        aheadCount: Int,
        behindCount: Int = 0,
        upstream: String? = nil,
        branch: String? = nil
    ) -> CIStatus? {
        if let pipeline {
            guard pipeline.status != .success else { return nil }
            if pipeline.status.isFinal && hasNewCommitsSincePipeline(
                pipeline,
                currentHead: currentHead,
                aheadCount: aheadCount,
                behindCount: behindCount,
                upstream: upstream,
                branch: branch
            ) {
                return nil
            }
            return pipeline.status
        } else if let fallback = fallbackStatus, fallback != .success {
            if fallback.isFinal {
                let targetRef = branch ?? ""
                if let upstream = upstream?.trimmingCharacters(in: .whitespacesAndNewlines), !upstream.isEmpty, !targetRef.isEmpty {
                    if !isTracking(upstream: upstream, ref: targetRef) {
                        return fallback
                    }
                }
                if behindCount > 0 {
                    return fallback
                }
                if aheadCount > 0 {
                    return nil
                }
            }
            return fallback
        }
        return nil
    }

    static func hasNewCommitsSincePipeline(
        _ pipeline: CIPipeline,
        currentHead: String?,
        aheadCount: Int,
        behindCount: Int = 0,
        upstream: String? = nil,
        branch: String? = nil
    ) -> Bool {
        // 1. 如果流水线带有 sha，直接与当前工作树 HEAD 进行精确比对
        if let currentHead, !pipeline.sha.isEmpty {
            let normalizedCurrent = currentHead.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let normalizedPipeline = pipeline.sha.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if normalizedCurrent.hasPrefix(normalizedPipeline) || normalizedPipeline.hasPrefix(normalizedCurrent) {
                // SHA 相同：正好是当前提交，绝不能隐去（即使 ahead > 0）
                return false
            }
        }

        let targetRef = !pipeline.ref.isEmpty ? pipeline.ref : (branch ?? "")

        // 2. 检查本地分支是否跟踪了不同的上游（例如 feature 跟踪 main）：
        // 若本地跟踪的是其他分支（如 main），则 aheadCount/behindCount 描述的是相对于 main 的关系，
        // 并不描述本地与远端 targetRef 的关系，不能据此判定本地已覆盖远端流水线失败。
        if let upstream = upstream?.trimmingCharacters(in: .whitespacesAndNewlines), !upstream.isEmpty, !targetRef.isEmpty {
            if !isTracking(upstream: upstream, ref: targetRef) {
                // 跟踪的是其他分支，远端该分支的流水线失败绝不能被隐去
                return false
            }
        }

        // 3. 如果本地分支落后远端（behind > 0），远端流水线正是针对远端最新提交执行的；
        // 本地绝不可能「在流水线之后产生新提交」，因此失败状态绝不能被隐去。
        if behindCount > 0 {
            return false
        }

        // 4. SHA 不同且本地切实向前产生新提交（ahead > 0，且 behind == 0）：
        // 判定为「已被本地新提交覆盖」，隐去旧失败；
        // 若 ahead == 0，说明本地并无新提交，不应判定为已有新提交。
        return aheadCount > 0
    }
}
