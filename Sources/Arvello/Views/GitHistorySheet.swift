import SwiftUI

struct GitHistorySheet: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var pending: GitOperationHistory.Entry?
    @State private var result: CleanupResult?
    @State private var recovering = false
    @State private var showsReflog = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Git 操作历史").font(.title2.weight(.semibold))
                    Text(showsReflog ? String(localized: "当前工作树最近 100 条 HEAD 变动") : String(localized: "本次运行最近 100 条写操作 · 仅在内存中保留"))
                        .font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Picker("历史类型", selection: $showsReflog) {
                    Text("操作记录").tag(false)
                    Text("Reflog 历史").tag(true)
                }
                .labelsHidden().pickerStyle(.segmented).frame(width: 216).disabled(recovering)
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction).disabled(recovering)
            }.padding(18)
            Divider()
            if showsReflog {
                if let model = app.selectedWorktreeModel {
                    ReflogHistoryView(model: model, recovering: $recovering)
                        .id(ObjectIdentifier(model))
                } else {
                    ContentUnavailableView("未选择工作树", systemImage: "folder",
                                           description: Text("请先在侧边栏选择工作树，再查看 Reflog。"))
                }
            } else {
                operations
            }
        }
        .frame(width: 760, height: 520)
        .interactiveDismissDisabled(recovering)
        .alert("恢复本地分支？", isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
               presenting: pending) { entry in
            Button("取消", role: .cancel) {}
            Button("恢复分支") {
                guard let repo = app.repository(matching: entry.repository) else {
                    result = .init(name: entry.title, success: false, message: String(localized: "原仓库已关闭。"))
                    return
                }
                recovering = true
                Task {
                    result = await repo.recoverBranch(entry)
                    recovering = false
                }
            }
        } message: { entry in
            if let plan = entry.recovery {
                Text("在 \(entry.repository.rootPath) 恢复 \(plan.name) 到 \(plan.oid.prefix(12))。保留现有同名分支，不切换检出。")
            }
        }
    }

    @ViewBuilder
    private var operations: some View {
        if app.gitHistory.entries.isEmpty {
            ContentUnavailableView("暂无记录", systemImage: "clock",
                description: Text("暂存、提交、同步或清理分支后可在这里查看结果。"))
        } else {
            List(app.gitHistory.entries) { entry in
                row(entry).padding(.vertical, 5)
            }.listStyle(.inset)
        }
        Divider()
        if let result {
            Label(result.message, systemImage: result.success ? "checkmark.circle" : "exclamationmark.triangle")
                .foregroundStyle(result.success ? Color.green : .orange)
                .lineLimit(3).textSelection(.enabled).padding(16)
        } else {
            Text("可在原仓库关闭前恢复已清理的本地分支。工作树、未提交改动和上游设置无法恢复。")
                .font(.callout).foregroundStyle(.secondary).padding(16)
        }
    }

    private func row(_ entry: GitOperationHistory.Entry) -> some View {
        let location = entry.repository.location.server?.displayName ?? String(localized: "本机")
        let path = "\(location) · \(entry.directory.path)"
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(entry.title).fontWeight(.medium)
                    if let plan = entry.recovery {
                        Text("\(plan.name) · \(plan.oid.prefix(8))").lineLimit(1).truncationMode(.middle)
                            .foregroundStyle(.secondary)
                    }
                }
                Text(path).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(path)
            }
            Spacer()
            if entry.recovered {
                Text("分支已恢复").foregroundStyle(.secondary)
            } else if entry.recovery != nil {
                Button("恢复分支…") { pending = entry }
                    .disabled(recovering || app.repository(matching: entry.repository)?.canRecover(entry) != true)
            }
            VStack(alignment: .trailing, spacing: 5) {
                Text(entry.outcome.label)
                    .foregroundStyle(tint(entry.outcome))
                Text(entry.started, format: .dateTime.hour().minute().second())
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }.fixedSize()
        }
    }

    private func tint(_ outcome: GitOperationHistory.Outcome) -> Color {
        switch outcome {
        case .running: .accentColor
        case .success: .green
        case .failure: .orange
        case .cancelled: .secondary
        }
    }
}

private struct ReflogHistoryView: View {
    let model: WorktreeModel
    @Binding var recovering: Bool
    @State private var entries: [ReflogEntry] = []
    @State private var loading = true
    @State private var errorMessage: String?
    @State private var refreshID = UUID()
    @State private var result: CleanupResult?
    @State private var pending: ReflogEntry?
    @State private var branchName = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: ArvelloStyle.Space.md) {
                Text(model.repository?.name ?? model.path.lastPathComponent)
                    .font(ArvelloStyle.sectionTitle).lineLimit(1)
                Text(model.location.server?.displayName ?? String(localized: "本机"))
                    .foregroundStyle(.secondary).lineLimit(1)
                Text(model.path.path).font(ArvelloStyle.metadata).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle).help(model.path.path)
                Spacer()
                Button {
                    result = nil
                    refreshID = UUID()
                } label: {
                    Label("刷新", systemImage: "arrow.clockwise")
                }
                .disabled(loading || recovering)
            }
            .padding(.horizontal, ArvelloStyle.Space.lg).padding(.vertical, ArvelloStyle.Space.md)
            Divider()
            if loading {
                ArvelloLoadingState(title: String(localized: "正在读取 Reflog…"))
            } else if let errorMessage {
                ArvelloEmptyState(title: String(localized: "无法读取 Reflog"), systemImage: "exclamationmark.triangle",
                                description: errorMessage, isError: true) {
                    Button("重试") { refreshID = UUID() }
                }
            } else if entries.isEmpty {
                ArvelloEmptyState(title: String(localized: "暂无 Reflog 记录"), systemImage: "clock",
                                description: String(localized: "当前工作树还没有可查看的 HEAD 变动。"))
            } else {
                List(entries) { entry in
                    row(entry).padding(.vertical, ArvelloStyle.Space.xs)
                }
                .listStyle(.inset).disabled(recovering)
            }
            Divider()
            Group {
                if let result {
                    Label(result.message, systemImage: result.success ? "checkmark.circle" : "exclamationmark.triangle")
                        .foregroundStyle(result.success ? Color.green : .orange)
                        .lineLimit(3).textSelection(.enabled)
                } else {
                    Text("恢复会在指定提交上新建本地分支，当前检出保持不变。").foregroundStyle(.secondary)
                }
            }
            .font(ArvelloStyle.metadata).padding(ArvelloStyle.Space.lg)
        }
        .task(id: refreshID) {
            loading = true
            errorMessage = nil
            defer { if !Task.isCancelled { loading = false } }
            do {
                let loaded = try await model.loadReflog(limit: 100)
                if !Task.isCancelled { entries = loaded }
            } catch {
                if !Task.isCancelled { errorMessage = error.localizedDescription }
            }
        }
        .sheet(item: $pending) { entry in
            recoverySheet(entry)
        }
    }

    private func row(_ entry: ReflogEntry) -> some View {
        HStack(spacing: ArvelloStyle.Space.md) {
            VStack(alignment: .leading, spacing: ArvelloStyle.Space.xs) {
                Text(entry.selector)
                Text(entry.shortOID).foregroundStyle(.secondary).help(entry.oid)
            }
            .font(ArvelloStyle.metadata.monospaced()).fixedSize()
            VStack(alignment: .leading, spacing: ArvelloStyle.Space.xs) {
                Text(entry.action).font(ArvelloStyle.sectionTitle).help(entry.action)
                if entry.subject != entry.action {
                    Text(entry.subject).foregroundStyle(.secondary).help(entry.subject)
                }
                HStack {
                    Text(entry.authorName)
                    Text(entry.date, format: .dateTime.year().month().day().hour().minute().second())
                        .monospacedDigit()
                }
                .font(ArvelloStyle.caption).foregroundStyle(.secondary)
            }
            .lineLimit(1)
            Spacer()
            Button("复制 SHA") {
                SystemActions.copyToPasteboard(entry.oid)
                result = .init(name: entry.selector, success: true, message: String(localized: "已复制 \(entry.shortOID) 的完整 SHA。"))
            }
            Button("新建分支恢复…") {
                branchName = "recover/\(entry.shortOID)"
                pending = entry
            }
        }
        .buttonStyle(.bordered).controlSize(.small)
    }

    private func recoverySheet(_ entry: ReflogEntry) -> some View {
        VStack(alignment: .leading, spacing: ArvelloStyle.Space.lg) {
            Text("新建分支恢复").font(ArvelloStyle.title)
            Text("\(entry.selector) · \(entry.shortOID) · \(entry.subject)")
                .foregroundStyle(.secondary).lineLimit(2)
            TextField("新分支名", text: $branchName).textFieldStyle(.roundedBorder)
            HStack {
                if recovering { ProgressView().controlSize(.small) }
                Spacer()
                Button("取消") { pending = nil }.keyboardShortcut(.cancelAction)
                Button("新建分支") {
                    recovering = true
                    Task {
                        result = await model.recoverFromReflog(entry, newBranchName: branchName)
                        recovering = false
                        pending = nil
                        refreshID = UUID()
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(branchName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .disabled(recovering).interactiveDismissDisabled(recovering)
        .padding(ArvelloStyle.Space.section).frame(width: 420)
    }
}
