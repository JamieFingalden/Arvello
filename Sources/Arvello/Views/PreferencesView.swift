import SwiftUI

// MARK: - 偏好设置

struct PreferencesView: View {
    @Environment(AppModel.self) private var model
    @State private var selectedReviewRepositoryPath = ""
    @State private var apiKey = ""
    @State private var apiFeedback: String?
    @State private var externalToolsRefreshID = UUID()
    @State private var trustedCommandCount = 0
    @State private var confirmingRevokeTrust = false

    var body: some View {
        Form {
            updateSection
            OverviewPreferences()
            Section("AI 生成") {
                Toggle("启用提交信息、PR 描述和 AI Review", isOn: aiEnabled)

                Picker("AI 服务", selection: selectedProvider) {
                    ForEach(AIGenerationProvider.allCases) { provider in
                        Text(provider.name).tag(provider)
                    }
                }

                if model.aiProvider == .codex {
                    HStack {
                        Text("Codex 模型")
                        Spacer()
                        if model.isLoadingCodexModels {
                            ProgressView().controlSize(.mini)
                        }
                        Button("获取模型") {
                            Task { await model.fetchCodexModels() }
                        }
                        .disabled(model.isLoadingCodexModels)
                    }

                    LabeledContent("提交与 PR 描述模型") {
                        HStack(spacing: 6) {
                            TextField("模型名", text: codexCommitModel)
                                .textFieldStyle(.roundedBorder)
                            Menu {
                                ForEach(model.codexModels) { option in
                                    Button(option.displayName) {
                                        model.setAICommitModel(option.model)
                                    }
                                }
                            } label: {
                                Image(systemName: "chevron.down")
                            }
                            .menuStyle(.borderlessButton)
                            .menuIndicator(.hidden)
                        }
                    }
                    .disabled(!model.isAIGenerationEnabled)

                    Text(model.codexModels.first { $0.model == model.aiCommitModel }?.summary
                         ?? model.aiCommitModel.summary)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)

                    LabeledContent("AI Review 模型") {
                        HStack(spacing: 6) {
                            TextField("模型名", text: codexReviewModel)
                                .textFieldStyle(.roundedBorder)
                            Menu {
                                ForEach(model.codexModels) { option in
                                    Button(option.displayName) {
                                        model.setAIReviewModel(option.model)
                                    }
                                }
                            } label: {
                                Image(systemName: "chevron.down")
                            }
                            .menuStyle(.borderlessButton)
                            .menuIndicator(.hidden)
                        }
                    }
                    .disabled(!model.isAIGenerationEnabled)

                    Text(model.codexModels.first { $0.model == model.aiReviewModel }?.summary
                         ?? model.aiReviewModel.reviewSummary)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)

                    Picker("AI Review 思考深度", selection: selectedReviewReasoningEffort) {
                        ForEach(model.availableAIReviewReasoningEfforts) { option in
                            Text(option.name).tag(option)
                        }
                    }
                    .disabled(!model.isAIGenerationEnabled)

                    Text(model.aiReviewReasoningEffort.summary)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)

                    LabeledContent("Codex CLI") { ToolStatusLabel(tool: "codex") }

                    Text("生成或 Review 时会把已暂存的 diff、相关提交标题，或 PR 的元信息、检查状态和服务端 diff 发送给 Codex；不会发送未暂存改动、未跟踪文件，也不会主动附加仓库地址。")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    apiConnection

                    LabeledContent("模型") {
                        HStack(spacing: 6) {
                            TextField("", text: apiModel)
                                .textFieldStyle(.roundedBorder)
                            Menu {
                                ForEach(model.apiModels, id: \.self) { option in
                                    Button(option) { model.setAIAPIModel(option) }
                                }
                            } label: {
                                Image(systemName: "chevron.down")
                            }
                            .menuStyle(.borderlessButton)
                            .menuIndicator(.hidden)
                            .disabled(model.apiModels.isEmpty)
                        }
                    }

                    Picker("思考模式", selection: apiThinking) {
                        ForEach(AIAPIThinkingMode.allCases) { mode in
                            Text(mode.name).tag(mode)
                        }
                    }
                    .disabled(!model.isAIGenerationEnabled)

                    Text(model.aiAPIThinking.summary)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    HStack {
                        Label(
                            model.hasAIAPIKey ? String(localized: "API 密钥已保存在 macOS 钥匙串中") : String(localized: "尚未保存 API 密钥"),
                            systemImage: model.hasAIAPIKey ? "key.fill" : "key.slash"
                        )
                        .font(.system(size: 11))
                        .foregroundStyle(model.hasAIAPIKey ? Color.secondary : Color.orange)
                        Spacer()
                        if model.hasAIAPIKey {
                            Button("移除密钥") { removeAPIKey() }
                                .disabled(model.isLoadingAPIModels)
                                .font(.system(size: 11))
                        }
                    }

                    Text("测试连接会先保存已填写的密钥，再调用 /models 获取模型。地址可填 API 根路径或完整的 /chat/completions 地址。模型名也可手动输入，密钥只保存在 macOS 钥匙串。")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Section("AI 调用日志") {
                Text("保留最近 3 天的调用记录，包括模型、触发方式、耗时、结果和服务返回的 token 用量。未返回的用量标记为未知，不保存密钥、提示词或源码正文。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("打开 AI 日志目录") {
                    Task {
                        do {
                            let directory = try await AIUsageLog.shared.openDirectory()
                            NSWorkspace.shared.open(directory)
                        } catch {
                            model.report(title: String(localized: "打开 AI 日志目录失败"), error: error, context: String(localized: "设置 · AI · 使用日志"))
                        }
                    }
                }
            }

            Section("AI Review 默认提示词") {
                if model.platformProjects.isEmpty {
                    Text("打开一个仓库后，可以在这里查看和修改 Arvello 提供的默认 Review 提示词。")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                } else {
                    Picker("项目", selection: $selectedReviewRepositoryPath) {
                        ForEach(model.platformProjects, id: \.id) { repository in
                            Text(repository.displayNameWithLocation).tag(repository.reviewRoot.path)
                        }
                    }

                    TextEditor(text: selectedRepositoryInstructions)
                        .font(.system(size: 11.5))
                        .scrollContentBackground(.hidden)
                        .frame(height: 240)
                        .padding(6)
                        .background(Color(nsColor: .textBackgroundColor),
                                    in: RoundedRectangle(cornerRadius: 7))
                        .overlay { RoundedRectangle(cornerRadius: 7).stroke(.separator, lineWidth: 0.5) }

                    HStack {
                        Text("直接编辑此项目使用的完整评审规则；安全边界和输出格式由 Arvello 固定管理。")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("恢复 Arvello 默认提示词") {
                            guard let repository = selectedReviewRepository else { return }
                            model.resetAIReviewInstructions(for: repository.reviewRoot)
                            selectedRepositoryInstructions.wrappedValue = PullRequestReviewPromptBuilder.defaultInstructions
                        }
                    }

                    Toggle("自动审查新 PR，新推送通知我", isOn: Binding(
                        get: { selectedReviewRepository.map { model.automaticAIReviewEnabled(for: $0.reviewRoot) } ?? false },
                        set: { enabled in
                            if let repository = selectedReviewRepository {
                                model.setAutomaticAIReviewEnabled(enabled, for: repository.reviewRoot)
                            }
                        }
                    ))
                    Text("Arvello 运行期间每分钟检查此项目。新 PR 自动审查；后续推送仅通知，由你决定是否重新审查。确认重审后会参考已有讨论、回复和解决状态。")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)

                    Toggle("自动发布风险发现到讨论区", isOn: Binding(
                        get: { selectedReviewRepository.map { model.automaticAIReviewPublishEnabled(for: $0.reviewRoot) } ?? false },
                        set: { enabled in
                            if let repository = selectedReviewRepository {
                                model.setAutomaticAIReviewPublishEnabled(enabled, for: repository.reviewRoot)
                            }
                        }
                    ))
                    Text("默认关闭。开启后，自动审查发现的风险会以你的账号发布到该项目的 PR/MR 讨论区。关闭时风险意见只保留在 Arvello 与通知里，可在请求详情页用「添加讨论…」检查内容后逐条发布；手动 Review 一律不自动发布。")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)

                    Text("PR 详情里的滑杆按钮还能为单次 Review 临时调整，不会覆盖这里的项目默认值。")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
            }

            ExternalToolPreferencesSection().id(externalToolsRefreshID)

            Section("命令行工具") {
                Text("Arvello 会自动查找系统中已安装的 git、GitHub CLI（gh）和 GitLab CLI（glab）。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                LabeledContent("git") { ToolStatusLabel(tool: "git") }
                LabeledContent("gh") { ToolStatusLabel(tool: "gh") }
                LabeledContent("glab") { ToolStatusLabel(tool: "glab") }
                ArvelloCLIControls()
            }

            ConfigTransferSection { _ in
                externalToolsRefreshID = UUID()
                Task { await model.redetectForges() }
            }

            Section("工作树位置") {
                Text("新工作树默认创建在 <仓库>-worktrees/<分支名> 里 —— 仓库的兄弟目录。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)

                Toggle(
                    "新建工作树后默认自动准备环境",
                    isOn: Binding(
                        get: { model.defaultWorktreeAutoPrepare },
                        set: { model.setDefaultWorktreeAutoPrepare($0) }
                    )
                )

                Stepper(
                    value: Binding(
                        get: { model.defaultWorktreeStaleDays },
                        set: { model.setDefaultWorktreeStaleDays($0) }
                    ),
                    in: 1...365
                ) {
                    Text("默认长期未活跃阈值：\(model.defaultWorktreeStaleDays) 天")
                }
                Text("仓库级 `.arvello/worktree.json` 或本机覆盖可单独调整该仓库的阈值。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)

                HStack {
                    Text("已信任命令仓库：\(trustedCommandCount) 个")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("撤销所有命令信任", role: .destructive) {
                        confirmingRevokeTrust = true
                    }
                    .disabled(trustedCommandCount == 0)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 620, height: 720)
        .onAppear {
            if selectedReviewRepositoryPath.isEmpty {
                selectedReviewRepositoryPath = model.platformProjects.first?.reviewRoot.path ?? ""
            }
            trustedCommandCount = Set(WorktreeTrustStore().allRecords().map(\.repoIdentityKey)).count
        }
        .alert("撤销所有已信任的工作树命令？", isPresented: $confirmingRevokeTrust) {
            Button("取消", role: .cancel) {}
            Button("全部撤销", role: .destructive) {
                WorktreeTrustStore().revokeAll()
                trustedCommandCount = 0
            }
        } message: {
            Text("撤销后，所有仓库在下次执行环境准备或清理前命令时都需要重新确认信任。")
        }
    }

    private var updateSection: some View {
        let checker = model.updateChecker
        return Section("版本与更新") {
            HStack {
                Text("当前版本 v\(checker.currentVersion)")
                Spacer()
                Button("检查更新") { Task { await checker.checkForUpdates() } }
                    .disabled(checker.status == .checking)
            }
            switch checker.status {
            case .idle:
                Text("从 GitHub Releases 检查新版本。").foregroundStyle(.secondary)
            case .checking:
                ProgressView("正在检查更新…").controlSize(.small)
            case .upToDate:
                Text("已是最新版本")
            case let .available(latest, url, _):
                HStack {
                    Text("发现新版本 \(latest)")
                    Spacer()
                    Link("前往 Release 下载", destination: url)
                    Button("复制 brew 升级命令") {
                        SystemActions.copyToPasteboard("brew upgrade --cask arvello")
                    }
                }
            case .failed(let message):
                Text(message).foregroundStyle(.orange)
            }
        }
    }

    private var hasPendingKey: Bool {
        !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    @ViewBuilder
    private var apiConnection: some View {
        TextField("https://api.openai.com/v1", text: apiBaseURL)
            .textFieldStyle(.roundedBorder)
            .disabled(model.isLoadingAPIModels)
            .onChange(of: model.aiAPIBaseURL) { apiFeedback = nil }
        if AIAPIConfiguration(baseURL: model.aiAPIBaseURL, model: "", apiKey: "").usesInsecureRemoteHTTP {
            Label("当前使用明文 HTTP 连接非本机地址，API 密钥与代码内容可能被窃听，建议改用 HTTPS。",
                  systemImage: "exclamationmark.triangle")
                .font(.caption)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        }
        HStack {
            SecureField("API 密钥", text: $apiKey)
                .textFieldStyle(.roundedBorder)
                .onSubmit { saveAPIKey(apiKey) }
                .onChange(of: apiKey) { if !apiKey.isEmpty { apiFeedback = nil } }
            Button("保存密钥") { saveAPIKey(apiKey) }
                .disabled(!hasPendingKey)
            Button("测试连接") {
                guard !hasPendingKey || saveAPIKey(apiKey) else { return }
                apiFeedback = nil
                Task {
                    let connected = await model.fetchAPIModels()
                    apiFeedback = connected ? String(localized: "连接成功（\(model.apiModels.count) 个模型）") : String(localized: "连接失败，详见错误提示")
                }
            }
            .disabled(!model.hasAIAPIKey && !hasPendingKey)
        }
        .disabled(model.isLoadingAPIModels)
        if model.isLoadingAPIModels {
            ProgressView("正在获取模型…").controlSize(.small)
        } else if let apiFeedback {
            Text(apiFeedback).font(.caption)
        }
    }

    private var aiEnabled: Binding<Bool> {
        Binding(
            get: { model.isAIGenerationEnabled },
            set: { enabled in
                if !enabled || AIEnableConfirmation.confirm() {
                    model.setAIGenerationEnabled(enabled)
                }
            }
        )
    }

    private var codexCommitModel: Binding<String> {
        Binding(
            get: { model.aiCommitModel.rawValue },
            set: { value in
                guard let selected = AIGenerationModel(rawValue: value) else { return }
                model.setAICommitModel(selected)
            }
        )
    }

    private var codexReviewModel: Binding<String> {
        Binding(
            get: { model.aiReviewModel.rawValue },
            set: { value in
                guard let selected = AIGenerationModel(rawValue: value) else { return }
                model.setAIReviewModel(selected)
            }
        )
    }

    private var selectedProvider: Binding<AIGenerationProvider> {
        Binding(
            get: { model.aiProvider },
            set: { model.setAIProvider($0) }
        )
    }

    private var apiBaseURL: Binding<String> {
        Binding(get: { model.aiAPIBaseURL }, set: { model.setAIAPIBaseURL($0) })
    }

    private var apiModel: Binding<String> {
        Binding(get: { model.aiAPIModel }, set: { model.setAIAPIModel($0) })
    }

    private var apiThinking: Binding<AIAPIThinkingMode> {
        Binding(get: { model.aiAPIThinking }, set: { model.setAIAPIThinking($0) })
    }

    @discardableResult
    private func saveAPIKey(_ key: String) -> Bool {
        guard !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        do {
            try model.saveAIAPIKey(key)
            apiKey = ""
            apiFeedback = String(localized: "密钥已保存")
            return true
        } catch {
            apiFeedback = String(localized: "保存密钥失败，详见错误提示")
            model.report(title: String(localized: "保存 AI API 密钥失败"), error: error, context: String(localized: "设置 · AI · API 密钥 · macOS 钥匙串"))
            return false
        }
    }

    private func removeAPIKey() {
        do {
            try model.removeAIAPIKey()
            apiFeedback = nil
            apiKey = ""
        } catch {
            model.report(title: String(localized: "移除 AI API 密钥失败"), error: error, context: String(localized: "设置 · AI · API 密钥 · macOS 钥匙串"))
        }
    }

    private var selectedReviewReasoningEffort: Binding<AIReviewReasoningEffort> {
        Binding(
            get: { model.aiReviewReasoningEffort },
            set: { model.setAIReviewReasoningEffort($0) }
        )
    }

    private var selectedReviewRepository: RepositoryModel? {
        model.platformProjects.first { $0.reviewRoot.path == selectedReviewRepositoryPath }
            ?? model.platformProjects.first
    }

    private var selectedRepositoryInstructions: Binding<String> {
        Binding(
            get: {
                guard let repository = selectedReviewRepository else { return "" }
                return model.aiReviewInstructions(for: repository.reviewRoot)
            },
            set: { instructions in
                guard let repository = selectedReviewRepository else { return }
                model.setAIReviewInstructions(instructions, for: repository.reviewRoot)
            }
        )
    }
}

private struct ArvelloCLIControls: View {
    @State private var location: ArvelloCLIInstaller.InstallLocation = .localBin
    @State private var installed = false
    @State private var errorMessage: String?

    var body: some View {
        Picker("arvello 安装位置", selection: $location) {
            ForEach(ArvelloCLIInstaller.InstallLocation.allCases) { location in
                Text(location.displayName).tag(location)
            }
        }
        .onChange(of: location, initial: true) { _, location in
            installed = ArvelloCLIInstaller.isInstalled(location: location)
            errorMessage = nil
        }
        LabeledContent("arvello") {
            Text(installed ? String(localized: "已安装到 \(ArvelloCLIInstaller.targetURL(for: location).path)") : String(localized: "未安装"))
                .font(ArvelloStyle.caption)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
        }
        HStack {
            Button(installed ? String(localized: "重新安装") : String(localized: "安装 arvello 命令")) { updateInstallation(install: true) }
            Button("卸载") { updateInstallation(install: false) }
                .disabled(!installed)
        }
        if let errorMessage {
            Text(errorMessage).font(ArvelloStyle.caption).foregroundStyle(.red)
        }
        if let warning = ArvelloCLIInstaller.pathWarning(for: location) {
            Text(warning).font(ArvelloStyle.caption).foregroundStyle(.orange)
        }
    }

    private func updateInstallation(install: Bool) {
        do {
            if install {
                guard let executable = Bundle.main.executableURL else {
                    errorMessage = String(localized: "安装失败，无法定位 Arvello 可执行文件。")
                    return
                }
                try ArvelloCLIInstaller.install(executable: executable, location: location)
            } else {
                try ArvelloCLIInstaller.uninstall(location: location)
            }
            errorMessage = nil
        } catch {
            errorMessage = String(localized: "\(install ? String(localized: "安装") : String(localized: "卸载")) arvello 命令失败：\(error.localizedDescription)")
        }
        installed = ArvelloCLIInstaller.isInstalled(location: location)
    }
}

private struct ToolStatusLabel: View {
    let tool: String
    @State private var path: String?
    @State private var checked = false

    var body: some View {
        Group {
            if let path {
                Text(path)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            } else if checked {
                Label("未找到", systemImage: "xmark.circle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.red)
            } else {
                ProgressView().controlSize(.mini)
            }
        }
        .task {
            path = await ToolLocator.shared.locate(tool)?.path
            checked = true
        }
    }
}
