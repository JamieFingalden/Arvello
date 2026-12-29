import SwiftUI

extension WorktreeModel {
    var linkedTargets: [WorktreeModel] {
        guard let app, let repository,
              let project = app.projects.first(where: { group in group.repositories.contains { $0 === repository } })
        else { return [] }
        return project.mergedWorktrees.compactMap { item in
            guard item.repository.server?.id != repository.server?.id, !item.worktree.isPrunable, !item.worktree.isBare else { return nil }
            return item.repository.worktreeModel(for: item.worktree.path)
        }
    }

    var transferID: RepoID { RepoID(location: location, root: path) }

    var transferLabel: String {
        "\(repository?.locationLabel ?? "") · \(worktree.checkoutLabel) · \(path.path)"
    }

    func endpoint() throws -> WorktreeTransfer.Endpoint {
        guard let repo = repository, app?.repository(matching: repo.id) === repo,
              repo.worktreeModel(for: path) === self, let origin = repo.origin else {
            throw RemoteAccessError(String(localized: "工作树已关闭，请重新选择"))
        }
        return .init(git: git, path: path, origin: origin)
    }
}

struct WorktreeTransferSheet: View {
    @Environment(\.dismiss) private var dismiss
    let model: WorktreeModel
    @State private var selected: RepoID?
    @State private var reversed = false
    @State private var includeNew = false
    @State private var plan: WorktreeTransfer?
    @State private var endpoints: [ObjectIdentifier] = []
    @State private var mode = 0
    @State private var name = ""
    @State private var path = ""
    @State private var message = ""
    @State private var busy = false
    @State private var confirm = false

    private var other: WorktreeModel? { model.linkedTargets.first { $0.transferID == selected } }
    private var source: WorktreeModel? { reversed ? other : model }
    private var target: WorktreeModel? { reversed ? model : other }
    private var action: String { [String(localized: "快进目标分支"),String(localized: "新建目标工作树"),String(localized: "复制改动")][mode] }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("跨机器工作树").font(.headline)
            Text((reversed ? String(localized: "目标   ") : String(localized: "来源   ")) + model.transferLabel).lineLimit(1).truncationMode(.middle)
            HStack {
                Picker(reversed ? String(localized: "来源") : String(localized: "目标"), selection: $selected) {
                    ForEach(model.linkedTargets, id: \.transferID) { tree in
                        Text(tree.transferLabel).tag(Optional(tree.transferID))
                    }
                }
                Button("交换方向") { reversed.toggle(); plan = nil }
            }
            HStack {
                Picker("操作", selection: $mode) {
                    Text("快进").tag(0)
                    Text("新建工作树").tag(1)
                    Text("未提交改动").tag(2)
                }.pickerStyle(.segmented).fixedSize()
                if mode == 2 { Toggle("包含未跟踪文件", isOn: $includeNew) }
                Spacer()
                Button("比较") { run(false) }.disabled(other == nil)
            }
            if mode == 1 {
                TextField("目标新分支名", text: $name)
                TextField("目标机器上的完整新路径", text: $path)
            }
            if let plan {
                Text("来源 \(plan.head.prefix(10))  →  目标 \(plan.base.prefix(10))   ·   \(plan.before.changes.count) 个来源改动   ·   \(plan.destination.changes.count) 个目标改动")
                    .font(.callout.monospaced())
                ScrollView([.vertical,.horizontal]) {
                    Text(mode == 2 ? String(decoding: plan.patch.prefix(300_000), as: UTF8.self) : plan.preview)
                        .textSelection(.enabled).font(.system(.callout, design: .monospaced)).padding(10)
                }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
                if mode == 2 {
                    if plan.patch.isEmpty { Text("当前没有可复制的改动。").foregroundStyle(.secondary) }
                    Text(String(localized: "按工作区最终内容复制，目标不暂存。请检查敏感文件。") + (plan.patch.count > 300_000 ? String(localized: "预览已截断。") : ""))
                }
            } else {
                ContentUnavailableView("先比较两个工作树", systemImage: "arrow.left.arrow.right",
                                       description: Text("只在确认后写入目标机器。来源文件和上游仓库保持不变。"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            HStack {
                if busy { ProgressView().controlSize(.small) }
                Text(message).lineLimit(3).textSelection(.enabled)
                Spacer()
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(action) { confirm = true }.buttonStyle(.borderedProminent).disabled(!enabled)
            }
        }
        .padding(18).frame(width: 730, height: 560).disabled(busy)
        .onAppear { selected = model.linkedTargets.first?.transferID }
        .onChange(of: selected) { _, _ in plan = nil }
        .onChange(of: includeNew) { _, _ in plan = nil }
        .confirmationDialog(action, isPresented: $confirm) {
            Button(action) { run(true) }
        } message: {
            Text(String(localized: "从 \(source?.transferLabel ?? "") 到 \(target?.transferLabel ?? "")\n") + (mode == 1 ? "\(name) · \(path)" : action))
        }
    }

    private var enabled: Bool {
        guard let plan, other != nil else { return false }
        if mode == 1 { return path.hasPrefix("/") && !name.isEmpty }
        return mode == 0 ? plan.canAdvance : plan.destination.isClean && !plan.patch.isEmpty
    }

    private func run(_ apply: Bool) {
        guard !busy, let source, let target else { return }
        busy = true
        message = ""
        Task {
            defer { busy = false }
            do {
                let a = try source.endpoint()
                let b = try target.endpoint()
                if apply, let plan {
                    guard endpoints == [ObjectIdentifier(source), ObjectIdentifier(target)],
                          a.path == plan.source.path, b.path == plan.target.path,
                          a.origin == plan.source.origin, b.origin == plan.target.origin else {
                        throw RemoteAccessError(String(localized: "工作树已变化，请重新比较"))
                    }
                    try await plan.apply(mode == 0 ? .fastForward : mode == 2 ? .patch : .checkout(URL(fileURLWithPath: path),name))
                    await target.repository?.refresh(loadForgeMetadata: false)
                    self.plan = nil
                    message = String(localized: "已完成") + action
                } else {
                    endpoints = [ObjectIdentifier(source), ObjectIdentifier(target)]
                    plan = try await WorktreeTransfer.compare(a, b, includeNew: includeNew)
                }
            } catch {
                plan = nil
                message = error.localizedDescription
            }
        }
    }
}
