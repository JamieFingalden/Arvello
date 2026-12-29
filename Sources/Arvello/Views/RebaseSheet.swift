import SwiftUI

// MARK: - 变基

/// 选一个目标分支，把当前分支重放上去。
///
/// 变基会改写历史，所以这个弹窗的重点不是「选哪个分支」，而是把
/// **将要发生什么**说清楚：重放几个提交、已推送的提交会不会被改写。
struct RebaseSheet: View {
    @Environment(\.dismiss) private var dismiss
    let model: WorktreeModel

    @State private var target = ""
    @State private var autostash = true
    @State private var preview: GitClient.RebasePreview?
    @State private var targetExists = true
    @State private var isWorking = false

    private var repository: RepositoryModel? { model.repository }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            form
            Divider()
            footer
        }
        .frame(width: 540, height: 480)
        .onAppear {
            target = model.suggestedRebaseTarget ?? ""
            Task { await refreshPreview() }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("变基")
                .font(.system(size: 15, weight: .semibold))
            HStack(spacing: 5) {
                Text(model.worktree.branch ?? String(localized: "当前分支"))
                    .font(.system(size: 11, design: .monospaced))
                Text("重放到")
                Text(target.isEmpty ? "?" : target)
                    .font(.system(size: 11, design: .monospaced))
                Text("之上")
            }
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var form: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("目标")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)

                    HStack(spacing: 6) {
                        TextField("origin/main", text: $target)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 11.5, design: .monospaced))
                            .onSubmit { Task { await refreshPreview() } }

                        Menu {
                            if let remotes = repository?.remoteBranches, !remotes.isEmpty {
                                Section("远端分支") {
                                    ForEach(remotes.prefix(30)) { branch in
                                        Button(branch.name) { pick(branch.name) }
                                    }
                                }
                            }
                            if let locals = repository?.branches, !locals.isEmpty {
                                Section("本地分支") {
                                    ForEach(locals.prefix(30)) { branch in
                                        Button(branch.name) { pick(branch.name) }
                                    }
                                }
                            }
                        } label: {
                            Image(systemName: "list.bullet")
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .fixedSize()
                    }

                    if !target.isEmpty && !targetExists {
                        Label("找不到这个引用。抓取一次远端，或者从右边的列表里选。",
                              systemImage: "exclamationmark.triangle.fill")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.orange)
                    }
                }

                Toggle("自动暂存未提交的改动（--autostash）", isOn: $autostash)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 11.5))
                    .help("变基前自动 stash，结束后自动还原。不勾的话工作区一脏 git 就会拒绝。")

                Divider()

                // 把「将要发生什么」摊开。变基是改写历史的操作，
                // 点之前看不到影响范围的话，出了事只能靠 reflog 补救。
                VStack(alignment: .leading, spacing: 6) {
                    Text("将要发生")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)

                    if let preview {
                        if preview.commitsToReplay > 0 {
                            Label("\(preview.commitsToReplay) 个提交会被重放到 \(target) 上，它们的 SHA 会全部变化。",
                                  systemImage: "arrow.triangle.branch")
                                .font(.system(size: 11.5))
                                .fixedSize(horizontal: false, vertical: true)
                        } else if preview.isFastForward {
                            Label("分支落后 \(target) \(preview.commitsBehind) 个提交，变基会直接快进到 \(target)，不改写任何历史。",
                                  systemImage: "arrow.up.circle")
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        } else {
                            Label("已经在 \(target) 之上了，没有提交需要重放。",
                                  systemImage: "checkmark.circle")
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                        }
                    } else if targetExists {
                        ProgressView().controlSize(.small)
                    }

                    if model.status.ahead > 0, model.status.upstream != nil {
                        Label(String(localized: "这个分支已经推到 \(model.status.upstream!)。变基之后再推需要强制推送，")
                              + String(localized: "而别人如果已经基于它工作，会受影响。"),
                              systemImage: "exclamationmark.triangle.fill")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if !model.status.isClean {
                        Label(autostash
                              ? "工作区有 \(model.status.changes.count) 个未提交改动，会被自动暂存并在结束后还原。"
                              : "工作区有 \(model.status.changes.count) 个未提交改动 —— 不勾自动暂存的话 git 会拒绝执行。",
                              systemImage: autostash ? "info.circle" : "exclamationmark.triangle.fill")
                            .font(.system(size: 10.5))
                            .foregroundStyle(autostash ? AnyShapeStyle(.secondary) : AnyShapeStyle(Color.orange))
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Label("中途遇到冲突会停下来，Arvello 会在顶部给出「继续 / 跳过 / 中止」。",
                          systemImage: "info.circle")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(18)
        }
    }

    private var footer: some View {
        HStack {
            if isWorking { ProgressView().controlSize(.small) }
            Spacer()
            Button("取消") { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button("开始变基") {
                Task {
                    isWorking = true
                    await model.rebase(onto: target.trimmingCharacters(in: .whitespaces), autostash: autostash)
                    isWorking = false
                    dismiss()
                }
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(target.trimmingCharacters(in: .whitespaces).isEmpty
                      || !targetExists || isWorking || preview?.isUpToDate == true)
        }
        .padding(14)
    }

    private func pick(_ name: String) {
        target = name
        Task { await refreshPreview() }
    }

    private func refreshPreview() async {
        let trimmed = target.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else {
            targetExists = true
            preview = nil
            return
        }
        preview = nil
        let result = await model.rebasePreview(onto: trimmed)
        targetExists = result != nil
        preview = result
    }
}
