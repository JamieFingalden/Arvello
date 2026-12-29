import SwiftUI

struct UpstreamBranch: Identifiable {
    let name: String
    let subject: String
    private let namespace: String

    // 本地分支和远端跟踪分支的短名可能相同，选择和写入都使用完整引用。
    var ref: String { "refs/\(namespace)/\(name)" }
    var id: String { ref }

    init(remote: RemoteBranch) {
        name = remote.name
        subject = remote.subject
        namespace = "remotes"
    }

    init(local: Branch) {
        name = local.name
        subject = local.subject
        namespace = "heads"
    }

    func matches(_ upstream: String?) -> Bool {
        upstream == ref || (namespace == "remotes" && (upstream == name || upstream == "remotes/\(name)"))
    }
}

struct UpstreamSheet: View {
    @Environment(\.dismiss) private var dismiss
    let model: WorktreeModel

    @State private var searchText = ""
    @State private var selected: String?
    @State private var isFetching = false

    private struct BranchGroup: Identifiable {
        let id: String
        let title: String
        var summary: String? = nil
        let branches: [UpstreamBranch]
    }

    private var query: String { searchText.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canEdit: Bool { model.canChangeUpstream && model.activity == nil && !isFetching }

    var body: some View {
        let groups = branchGroups
        let selectedBranch = groups.lazy.flatMap(\.branches).first { $0.id == selected }
        let currentUpstream = model.upstreamSelectionName

        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            searchBar

            if groups.isEmpty {
                if query.isEmpty {
                    ArvelloEmptyState(
                        title: String(localized: "没有可选的上游分支"),
                        systemImage: "arrow.triangle.branch",
                        description: model.repository?.remotes.isEmpty == false
                            ? String(localized: "点击「抓取远端」更新分支列表。") : String(localized: "仓库中没有其他可选分支。")
                    )
                } else {
                    ArvelloEmptyState(title: String(localized: "没有匹配的分支"), systemImage: "magnifyingglass",
                                    description: String(localized: "换个关键词试试。"))
                }
            } else {
                branchList(groups, current: currentUpstream)
            }

            Divider()
            footer(selectedBranch, current: currentUpstream)
        }
        .frame(width: 520, height: 480)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("设置上游分支")
                .font(.system(size: 15, weight: .semibold))
            HStack(spacing: 5) {
                Text(model.worktree.branch ?? model.worktree.checkoutLabel)
                    .font(.system(size: 11, design: .monospaced))
                Text("→")
                Text(model.status.upstream ?? String(localized: "未设上游"))
                    .font(.system(size: 11, design: .monospaced))
            }
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.middle)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var searchBar: some View {
        HStack(spacing: ArvelloStyle.Space.sm) {
            searchField
            if let repository = model.repository, !repository.remotes.isEmpty {
                if isFetching { ProgressView().controlSize(.small) }
                Button("抓取远端") {
                    Task { await fetch(repository) }
                }
                .disabled(!canEdit || repository.activity != nil)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField("搜索分支", text: $searchText)
                .textFieldStyle(.plain)
                .font(ArvelloStyle.metadata)
            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清空搜索")
            }
        }
        .padding(.horizontal, ArvelloStyle.Space.sm)
        .frame(height: ArvelloStyle.toolHitArea)
        .background(ArvelloStyle.secondarySurface, in: RoundedRectangle(cornerRadius: ArvelloStyle.smallRadius))
        .overlay {
            RoundedRectangle(cornerRadius: ArvelloStyle.smallRadius)
                .stroke(Color(nsColor: .separatorColor).opacity(0.5), lineWidth: 0.5)
        }
    }

    private var branchGroups: [BranchGroup] {
        guard let repository = model.repository else { return [] }
        let query = query
        func includes(_ branch: UpstreamBranch) -> Bool {
            query.isEmpty || branch.name.localizedStandardContains(query) || branch.subject.localizedStandardContains(query)
        }

        let byRemote = Dictionary(grouping: repository.remoteBranches, by: repository.remoteName(of:))
        var groups = repository.remotes.compactMap { remote -> BranchGroup? in
            let branches = (byRemote[remote.name] ?? []).map(UpstreamBranch.init(remote:)).filter(includes)
            guard !branches.isEmpty else { return nil }
            return BranchGroup(id: "remote/\(remote.name)", title: remote.name, summary: remote.summary, branches: branches)
        }
        let unresolved = (byRemote[nil] ?? []).map(UpstreamBranch.init(remote:)).filter(includes)
        if !unresolved.isEmpty {
            groups.append(BranchGroup(id: "unresolved", title: String(localized: "未识别远端"), branches: unresolved))
        }
        let locals = repository.branches
            .filter { $0.name != model.worktree.branch }
            .map(UpstreamBranch.init(local:))
            .filter(includes)
        if !locals.isEmpty {
            groups.append(BranchGroup(id: "local", title: String(localized: "本地分支"), branches: locals))
        }
        return groups
    }

    private func branchList(_ groups: [BranchGroup], current: String?) -> some View {
        List(selection: $selected) {
            ForEach(groups) { group in
                Section {
                    ForEach(group.branches) { branch in
                        row(branch, isCurrent: branch.matches(current))
                    }
                } header: {
                    HStack(spacing: 8) {
                        Text(group.title)
                        if let summary = group.summary {
                            Text(summary)
                                .font(ArvelloStyle.metadata)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                }
            }
        }
        .listStyle(.inset)
    }

    private func row(_ branch: UpstreamBranch, isCurrent: Bool) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(branch.name)
                    .font(.system(size: 11.5, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if !branch.subject.isEmpty {
                    Text(branch.subject)
                        .font(.system(size: 9.5))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
            Spacer()
            if isCurrent { Badge(text: String(localized: "当前"), tint: .secondary) }
        }
        .contentShape(Rectangle())
        .tag(branch.id)
        .simultaneousGesture(TapGesture(count: 2).onEnded {
            selected = branch.id
            Task { await confirm(branch) }
        })
    }

    private func footer(_ branch: UpstreamBranch?, current: String?) -> some View {
        HStack {
            if model.status.upstream != nil {
                Button("取消上游跟踪") {
                    Task {
                        if canEdit, await model.unsetUpstream() { dismiss() }
                    }
                }
                .disabled(!canEdit)
            }

            Spacer()

            Button("取消") { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button("设为上游") {
                if let branch { Task { await confirm(branch) } }
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(!canEdit || branch == nil || branch?.matches(current) == true)
        }
        .padding(14)
    }

    private func confirm(_ branch: UpstreamBranch) async {
        guard canEdit, !branch.matches(model.upstreamSelectionName) else { return }
        if await model.setUpstream(branch.ref) { dismiss() }
    }

    private func fetch(_ repository: RepositoryModel) async {
        guard canEdit, repository.activity == nil else { return }
        isFetching = true
        defer { isFetching = false }
        await repository.fetch()
    }
}
