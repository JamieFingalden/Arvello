import SwiftUI

struct MergeBranchSheet: View {
    let model: WorktreeModel
    @Environment(\.dismiss) private var dismiss
    @State private var searchText = ""
    @State private var selectedRef: String?
    @State private var working = false
    @State private var conflicted = false

    private struct BranchGroup: Identifiable {
        let id: String
        let title: String
        let branches: [UpstreamBranch]
    }

    private var canMerge: Bool {
        !working && !conflicted && model.activity == nil && !model.status.hasConflicts && model.steppableOperation == nil
    }

    private var branchGroups: [BranchGroup] {
        guard let repository = model.repository else { return [] }
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        func matches(_ branch: UpstreamBranch) -> Bool {
            query.isEmpty || branch.name.localizedStandardContains(query) || branch.subject.localizedStandardContains(query)
        }
        let locals = repository.branches.filter { $0.name != model.worktree.branch }
            .map(UpstreamBranch.init(local:)).filter(matches)
        var groups: [BranchGroup] = []
        if !locals.isEmpty {
            groups.append(BranchGroup(id: "local", title: String(localized: "本地分支"), branches: locals))
        }
        let remotes = Dictionary(grouping: repository.remoteBranches, by: repository.remoteName(of:))
        for remote in remotes.keys.sorted(by: { ($0 ?? "") < ($1 ?? "") }) {
            let branches = (remotes[remote] ?? []).map(UpstreamBranch.init(remote:)).filter(matches)
            if !branches.isEmpty {
                groups.append(BranchGroup(id: "remote/\(remote ?? "")", title: String(localized: "远端分支 · \(remote ?? String(localized: "未识别远端"))"),
                                          branches: branches))
            }
        }
        return groups
    }

    var body: some View {
        let groups = branchGroups
        let selected = groups.lazy.flatMap(\.branches).first { $0.id == selectedRef }
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: ArvelloStyle.Space.xs) {
                Text("合并分支").font(ArvelloStyle.title)
                Text("\(selected?.name ?? "?") → \(model.worktree.checkoutLabel)")
                    .font(.callout.monospaced()).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
            }.padding(ArvelloStyle.Space.lg)
            Divider()
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("搜索分支名或最近提交标题", text: $searchText).textFieldStyle(.plain)
                if !searchText.isEmpty {
                    Button { searchText = "" } label: {
                        Label("清空搜索", systemImage: "xmark.circle.fill").labelStyle(.iconOnly)
                    }.buttonStyle(.borderless)
                }
            }
            .padding(ArvelloStyle.Space.md)
            .disabled(working || conflicted)
            if model.hasValidStatus && !model.status.isClean && !conflicted {
                Label("工作区有未提交的改动，可能会阻止合并。", systemImage: "info.circle")
                    .font(ArvelloStyle.metadata).foregroundStyle(.secondary)
                    .padding(.horizontal, ArvelloStyle.Space.md).padding(.bottom, ArvelloStyle.Space.sm)
            }
            Divider()
            if groups.isEmpty {
                ArvelloEmptyState(title: String(localized: "没有匹配的分支"), systemImage: "arrow.triangle.branch",
                                description: String(localized: "请检查搜索条件或刷新仓库分支。"))
            } else {
                List(selection: $selectedRef) {
                    ForEach(groups) { group in
                        Section(group.title) {
                            ForEach(group.branches) { branch in
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(branch.name).font(.callout.monospaced()).lineLimit(1).truncationMode(.middle)
                                    if !branch.subject.isEmpty {
                                        Text(branch.subject).font(ArvelloStyle.caption).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                                .tag(branch.id)
                                .simultaneousGesture(TapGesture(count: 2).onEnded { merge(branch) })
                            }
                        }
                    }
                }.listStyle(.inset).disabled(!canMerge)
            }
            if conflicted {
                Label("合并遇到冲突，已进入冲突解决流程。请在变更视图的「冲突」区解决后继续或中止。",
                      systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                    .padding(ArvelloStyle.Space.md).background(Color.orange.opacity(0.1))
            }
            Divider()
            HStack {
                if working { ProgressView().controlSize(.small) }
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction).disabled(working)
                Button(conflicted ? String(localized: "前往解决冲突") : String(localized: "合并")) {
                    if conflicted { dismiss() }
                    else if let selected { merge(selected) }
                }
                .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                .disabled(!conflicted && (selected == nil || !canMerge))
            }.padding(ArvelloStyle.Space.md)
        }
        .frame(width: 520, height: 480)
        .interactiveDismissDisabled(working)
    }

    private func merge(_ branch: UpstreamBranch) {
        guard canMerge else { return }
        selectedRef = branch.id
        working = true
        Task {
            defer { working = false }
            // 同名本地分支可能遮蔽远端跟踪分支，歧义时使用完整引用。
            let ambiguous = model.repository?.branches.contains { $0.name == branch.name } == true
                && model.repository?.remoteBranches.contains { $0.name == branch.name } == true
            let outcome = await model.mergeBranch(ambiguous ? branch.ref : branch.name)
            if outcome.isSuccess { dismiss() }
            conflicted = outcome.enteredConflict
        }
    }
}
