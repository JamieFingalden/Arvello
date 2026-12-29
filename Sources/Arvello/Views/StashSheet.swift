import SwiftUI

struct StashSheet: View {
    let model: WorktreeModel
    @Environment(\.dismiss) private var dismiss

    @State private var message = ""
    @State private var includeUntracked = true
    @State private var entries: [StashEntry] = []
    @State private var selectedRef: String?
    @State private var selectedDiff: [FileDiff] = []
    @State private var listError: String?
    @State private var diffError: String?
    @State private var loading = true
    @State private var loadingDiff = false
    @State private var previewRevision = 0
    @State private var working = false
    @State private var conflicted = false
    @State private var confirmPop = false
    @State private var confirmDrop = false

    private enum Action { case apply, pop, drop }

    private struct PreviewRequest: Hashable {
        let ref: String?
        let revision: Int
    }

    private var previewRequest: PreviewRequest { PreviewRequest(ref: selectedRef, revision: previewRevision) }
    private var selected: StashEntry? { entries.first { $0.ref == selectedRef } }
    private var clean: Bool { model.hasValidStatus && model.status.isClean }
    private var busy: Bool { working || loading || model.activity != nil }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("贮藏（Stash）").font(ArvelloStyle.title)
                Text("\(model.worktree.name) · \(model.worktree.checkoutLabel)")
                    .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                Spacer()
                Button { Task { await reload() } } label: {
                    Label("刷新", systemImage: "arrow.clockwise").labelStyle(.iconOnly)
                }
                .help("刷新贮藏列表").disabled(busy)
            }.padding(ArvelloStyle.Space.lg)
            Divider()
            creationBar
            Divider()
            HStack(spacing: 0) {
                stashList.frame(width: 280)
                Divider()
                preview.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if conflicted {
                HStack {
                    Label("已进入冲突解决流程，请在变更视图中解决冲突", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Spacer()
                    Button("前往解决冲突") { dismiss() }
                }
                .padding(ArvelloStyle.Space.md).background(Color.orange.opacity(0.1))
            }
            Divider()
            footer
        }
        .frame(width: 820, height: 540)
        .interactiveDismissDisabled(working)
        .task { await reload() }
        .task(id: previewRequest) { await loadPreview() }
    }

    private var creationBar: some View {
        HStack(spacing: ArvelloStyle.Space.md) {
            TextField("贮藏说明（可选）", text: $message)
            Toggle("包含未跟踪文件", isOn: $includeUntracked)
            if working { ProgressView().controlSize(.small) }
            Button("新建贮藏") {
                working = true
                Task {
                    defer { working = false }
                    if await model.pushStash(message: message, includeUntracked: includeUntracked) {
                        message = ""
                        await reload()
                    }
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(clean)
            .help(clean ? String(localized: "工作区没有未提交的改动") : String(localized: "保存当前改动并清理工作区"))
        }
        .disabled(busy || conflicted || model.status.hasConflicts)
        .padding(ArvelloStyle.Space.md)
    }

    @ViewBuilder private var stashList: some View {
        if loading {
            ArvelloLoadingState(title: String(localized: "正在读取贮藏…"))
        } else if let listError {
            ArvelloEmptyState(title: String(localized: "无法读取贮藏"), systemImage: "exclamationmark.triangle",
                            description: listError, isError: true) {
                Button("重试") { Task { await reload() } }.disabled(busy)
            }
        } else if entries.isEmpty {
            ArvelloEmptyState(title: String(localized: "暂无贮藏"), systemImage: "archivebox", description: String(localized: "新建贮藏后，改动会保存在这里。"))
        } else {
            List(entries, selection: $selectedRef) { entry in
                VStack(alignment: .leading, spacing: ArvelloStyle.Space.xs) {
                    HStack {
                        Text(entry.ref).font(.callout.monospaced())
                        if let branch = entry.branch { Badge(text: branch, tint: .accentColor).lineLimit(1) }
                    }
                    Text(entry.message).lineLimit(2)
                    if let date = entry.date {
                        Text(date.formatted(date: .abbreviated, time: .shortened))
                            .font(ArvelloStyle.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, ArvelloStyle.Space.xs)
                .tag(entry.ref)
            }
            .listStyle(.inset).disabled(working)
        }
    }

    @ViewBuilder private var preview: some View {
        if selected == nil {
            ArvelloEmptyState(title: String(localized: "未选择贮藏"), systemImage: "doc.text.magnifyingglass", description: String(localized: "从左侧选择一条贮藏来预览改动。"))
        } else if loadingDiff {
            ArvelloLoadingState(title: String(localized: "正在读取差异…"))
        } else if let diffError {
            ArvelloEmptyState(title: String(localized: "无法预览贮藏"), systemImage: "exclamationmark.triangle",
                            description: diffError, isError: true) {
                Button("重试") { previewRevision += 1 }.disabled(busy)
            }
        } else if selectedDiff.isEmpty {
            ArvelloEmptyState(title: String(localized: "没有可预览的差异"), systemImage: "doc", description: String(localized: "这条贮藏没有可显示的文件改动。"))
        } else {
            DiffContentView(files: selectedDiff, showsFileHeaders: true, allowSplit: false)
                .id(previewRequest)
        }
    }

    private var footer: some View {
        HStack {
            if let entry = selected {
                Group {
                    Button("应用") { perform(.apply, entry) }.help(String(localized: "应用改动并保留贮藏"))
                    Button("弹出…") { confirmPop = true }
                        .alert("弹出 \(entry.ref)？", isPresented: $confirmPop) {
                            Button("取消", role: .cancel) {}
                            Button("弹出") { perform(.pop, entry) }
                        } message: {
                            Text("应用成功后将移除该条贮藏。遇到冲突时仍会保留贮藏。")
                        }
                    Button("删除…", role: .destructive) { confirmDrop = true }
                        .alert("删除 \(entry.ref)？", isPresented: $confirmDrop) {
                            Button("取消", role: .cancel) {}
                            Button("删除", role: .destructive) { perform(.drop, entry) }
                        } message: {
                            Text("将永久删除「\(entry.message)」，无法恢复。")
                        }
                }.disabled(busy || conflicted || model.status.hasConflicts)
            }
            Spacer()
            Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction).disabled(working)
        }.padding(ArvelloStyle.Space.md)
    }

    private func reload() async {
        loading = true
        defer { loading = false }
        listError = nil
        selectedRef = nil
        entries = []
        do {
            entries = try await model.loadStashes()
            selectedRef = entries.first?.ref
            previewRevision += 1
        } catch {
            listError = error.localizedDescription
        }
    }

    private func loadPreview() async {
        selectedDiff = []
        diffError = nil
        guard let entry = selected else { loadingDiff = false; return }
        loadingDiff = true
        defer { if !Task.isCancelled { loadingDiff = false } }
        do {
            let files = try await model.stashShow(ref: entry.ref)
            guard !Task.isCancelled, selected == entry else { return }
            selectedDiff = files
        } catch {
            guard !Task.isCancelled, selected == entry else { return }
            diffError = error.localizedDescription
        }
    }

    private func perform(_ action: Action, _ entry: StashEntry) {
        guard !busy, !conflicted else { return }
        working = true
        Task {
            defer { working = false }
            // 贮藏编号会在其他工作树新增或删除条目时改变，执行前复核列表。
            do {
                guard try await model.loadStashes() == entries else {
                    listError = String(localized: "贮藏列表已变化，请刷新并重新选择。")
                    selectedRef = nil
                    return
                }
            } catch {
                listError = error.localizedDescription
                selectedRef = nil
                return
            }
            switch action {
            case .apply:
                conflicted = await model.applyStash(ref: entry.ref).enteredConflict
            case .pop:
                let outcome = await model.popStash(ref: entry.ref)
                conflicted = outcome.enteredConflict
                if outcome.isSuccess { await reload() }
            case .drop:
                if await model.dropStash(ref: entry.ref) { await reload() }
            }
        }
    }
}
