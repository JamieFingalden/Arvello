import SwiftUI

/// 重新加载有效配置与生态探测，生成计划并启动环境准备（未信任命令保持等待确认）。
@MainActor
func rerunWorktreePreparation(for worktree: Worktree, in repository: RepositoryModel) async {
    let overrideStore = WorktreeEnvLocalOverrideStore()
    async let configTask = WorktreeEnvLocalOverrideStore.loadEffective(
        for: repository.id,
        repoRoot: repository.root,
        git: repository.git,
        store: overrideStore
    )
    async let detectedTask = WorktreeEcosystemDetector.detect(
        in: repository.root,
        git: repository.git
    )
    let (resolved, detected) = await (configTask, detectedTask)
    let plan = WorktreeEcosystemDetector.buildPlan(
        config: resolved,
        detected: detected,
        repoID: repository.id,
        trustStore: repository.preparation.trustStore
    )
    repository.preparation.start(worktree: worktree, plan: plan, autoTrust: false)
}

// MARK: - 工作树详情页环境准备状态条

/// 嵌入 `WorktreeDetailView` 头部，用于展示当前工作树的环境准备进度、命令信任拦截、失败重试与完成提示。
struct WorktreePreparationBanner: View {
    let repository: RepositoryModel
    let worktreePath: URL
    let onOpenLogs: () -> Void

    private var run: WorktreePreparationRun? {
        repository.preparation.run(for: worktreePath)
    }

    var body: some View {
        if let run, run.phase != .idle {
            bannerContent(for: run)
        }
    }

    @ViewBuilder
    private func bannerContent(for run: WorktreePreparationRun) -> some View {
        switch run.phase {
        case .idle:
            EmptyView()

        case .awaitingTrust:
            let commandCount = run.plan.commands.count
            HStack(spacing: ArvelloStyle.Space.sm) {
                Image(systemName: "shield.lefthalf.filled")
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text("环境准备等待信任确认（\(commandCount) 条命令）")
                        .font(.system(size: 12, weight: .semibold))
                    Text(run.plan.commands.map(\.command).prefix(2).joined(separator: " · "))
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Spacer(minLength: ArvelloStyle.Space.sm)
                Button("查看详情") { onOpenLogs() }
                Button("取消") { repository.preparation.cancel(for: worktreePath) }
                Button("信任并执行") {
                    repository.preparation.approveTrustAndRun(for: worktreePath)
                }
                .buttonStyle(.borderedProminent)
            }
            .controlSize(.small)
            .padding(.horizontal, ArvelloStyle.Space.md)
            .padding(.vertical, ArvelloStyle.Space.sm)
            .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: ArvelloStyle.radius))
            .overlay {
                RoundedRectangle(cornerRadius: ArvelloStyle.radius)
                    .stroke(Color.orange.opacity(0.28), lineWidth: 0.6)
            }

        case .running(let stepIndex, let total):
            let currentTitle = run.steps.indices.contains(stepIndex)
                ? run.steps[stepIndex].step.title
                : String(localized: "正在准备环境…")
            HStack(spacing: ArvelloStyle.Space.sm) {
                ProgressView()
                    .controlSize(.mini)
                VStack(alignment: .leading, spacing: 2) {
                    Text("正在准备环境（\(min(stepIndex + 1, max(1, total)))/\(max(1, total))）")
                        .font(.system(size: 12, weight: .medium))
                    Text(currentTitle)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Spacer(minLength: ArvelloStyle.Space.sm)
                Button("查看日志") { onOpenLogs() }
                Button("取消") { repository.preparation.cancel(for: worktreePath) }
            }
            .controlSize(.small)
            .padding(.horizontal, ArvelloStyle.Space.md)
            .padding(.vertical, ArvelloStyle.Space.sm)
            .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: ArvelloStyle.radius))
            .overlay {
                RoundedRectangle(cornerRadius: ArvelloStyle.radius)
                    .stroke(Color.accentColor.opacity(0.22), lineWidth: 0.6)
            }

        case .failed(_, let message):
            HStack(spacing: ArvelloStyle.Space.sm) {
                Image(systemName: "exclamationmark.circle.fill")
                    .foregroundStyle(.red)
                VStack(alignment: .leading, spacing: 2) {
                    Text("环境准备失败")
                        .font(.system(size: 12, weight: .semibold))
                    Text(message)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .truncationMode(.tail)
                }
                Spacer(minLength: ArvelloStyle.Space.sm)
                Button("查看日志") { onOpenLogs() }
                Button("仅重试失败") {
                    repository.preparation.retry(for: worktreePath, failedOnly: true)
                }
                .buttonStyle(.borderedProminent)
                Button("全部重试") {
                    repository.preparation.retry(for: worktreePath, failedOnly: false)
                }
                Button("忽略") { repository.preparation.dismiss(for: worktreePath) }
            }
            .controlSize(.small)
            .padding(.horizontal, ArvelloStyle.Space.md)
            .padding(.vertical, ArvelloStyle.Space.sm)
            .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: ArvelloStyle.radius))
            .overlay {
                RoundedRectangle(cornerRadius: ArvelloStyle.radius)
                    .stroke(Color.red.opacity(0.24), lineWidth: 0.6)
            }

        case .cancelled:
            HStack(spacing: ArvelloStyle.Space.sm) {
                Image(systemName: "stop.circle")
                    .foregroundStyle(.secondary)
                Text("环境准备已取消（工作树已保留）")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Spacer(minLength: ArvelloStyle.Space.sm)
                Button("查看日志") { onOpenLogs() }
                Button("继续重试") {
                    repository.preparation.retry(for: worktreePath, failedOnly: true)
                }
                Button("忽略") { repository.preparation.dismiss(for: worktreePath) }
            }
            .controlSize(.small)
            .padding(.horizontal, ArvelloStyle.Space.md)
            .padding(.vertical, ArvelloStyle.Space.sm)
            .background(ArvelloStyle.secondarySurface, in: RoundedRectangle(cornerRadius: ArvelloStyle.radius))
            .overlay {
                RoundedRectangle(cornerRadius: ArvelloStyle.radius)
                    .stroke(ArvelloStyle.subtleBorder, lineWidth: 0.6)
            }

        case .succeeded:
            HStack(spacing: ArvelloStyle.Space.sm) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                Text("环境准备已完成（\(run.steps.count) 个步骤）")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Spacer(minLength: ArvelloStyle.Space.sm)
                Button("查看日志") { onOpenLogs() }
                Button("关闭") { repository.preparation.dismiss(for: worktreePath) }
            }
            .controlSize(.small)
            .padding(.horizontal, ArvelloStyle.Space.md)
            .padding(.vertical, ArvelloStyle.Space.compact)
            .background(Color.green.opacity(0.07), in: RoundedRectangle(cornerRadius: ArvelloStyle.radius))
            .overlay {
                RoundedRectangle(cornerRadius: ArvelloStyle.radius)
                    .stroke(Color.green.opacity(0.20), lineWidth: 0.6)
            }
        }
    }
}

// MARK: - 环境准备流式日志弹窗

/// 展示指定工作树环境准备的每步状态、命令详情与流式输出日志。
struct WorktreePreparationLogSheet: View {
    @Environment(\.dismiss) private var dismiss
    let repository: RepositoryModel
    let worktreePath: URL

    @State private var selectedStepID: String?

    private var run: WorktreePreparationRun? {
        repository.preparation.run(for: worktreePath)
    }

    private var selectedStep: PreparationStepState? {
        guard let run else { return nil }
        if let selectedStepID, let found = run.steps.first(where: { $0.id == selectedStepID }) {
            return found
        }
        return run.steps.first { $0.status == .running }
            ?? run.steps.first {
                if case .failed = $0.status { return true }
                return false
            }
            ?? run.steps.first
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()

            if let run {
                if run.steps.isEmpty {
                    ArvelloEmptyState(
                        title: String(localized: "没有需要执行的步骤"),
                        systemImage: "checkmark.circle",
                        description: String(localized: "当前环境准备计划不包含启用的文件复制、软链接或命令步骤。")
                    )
                } else {
                    HSplitView {
                        stepList(run)
                            .frame(minWidth: 230, idealWidth: 260, maxWidth: 320)
                        logPane(selectedStep)
                            .frame(minWidth: 380, maxWidth: .infinity)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                ArvelloEmptyState(
                    title: String(localized: "暂无环境准备记录"),
                    systemImage: "terminal",
                    description: String(localized: "此工作树当前没有正在进行或最近保存的环境准备日志。")
                )
            }

            Divider()
            footer
        }
        .frame(width: 760, height: 500)
        .onAppear {
            selectedStepID = selectedStep?.id
        }
    }

    private var header: some View {
        HStack(spacing: ArvelloStyle.Space.md) {
            VStack(alignment: .leading, spacing: 3) {
                Text("环境准备日志")
                    .font(ArvelloStyle.title)
                Text(worktreePath.path)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            if let run {
                phaseBadge(run.phase)
            }
        }
        .padding(ArvelloStyle.Space.lg)
    }

    private func stepList(_ run: WorktreePreparationRun) -> some View {
        List(selection: $selectedStepID) {
            ForEach(run.steps) { state in
                HStack(alignment: .top, spacing: ArvelloStyle.Space.sm) {
                    stepStatusIcon(state.status)
                        .frame(width: 16, height: 16)
                        .padding(.top, 2)

                    VStack(alignment: .leading, spacing: 3) {
                        Text(state.step.title)
                            .font(.system(size: 12, weight: .medium))
                            .lineLimit(2)
                        HStack(spacing: 5) {
                            Badge(text: state.step.source.label, tint: .secondary)
                            if let duration = durationText(state) {
                                Text(duration)
                                    .font(ArvelloStyle.caption)
                                    .foregroundStyle(.tertiary)
                                    .monospacedDigit()
                            }
                        }
                        if case .failed(let message) = state.status {
                            Text(message)
                                .font(ArvelloStyle.caption)
                                .foregroundStyle(.red)
                                .lineLimit(2)
                        } else if case .skipped(let message) = state.status {
                            Text(message)
                                .font(ArvelloStyle.caption)
                                .foregroundStyle(.orange)
                                .lineLimit(2)
                        }
                    }
                }
                .padding(.vertical, 3)
                .tag(state.id)
            }
        }
        .listStyle(.inset)
    }

    @ViewBuilder
    private func logPane(_ state: PreparationStepState?) -> some View {
        if let state {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: ArvelloStyle.Space.sm) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(state.step.title)
                            .font(ArvelloStyle.sectionTitle)
                        Text(state.step.detail)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .textSelection(.enabled)
                    }
                    Spacer()
                    if !state.logText.isEmpty {
                        Button("复制日志") {
                            SystemActions.copyToPasteboard(state.logText)
                        }
                        .controlSize(.small)
                    }
                }
                .padding(ArvelloStyle.Space.md)
                .background(.bar)
                Divider()

                if state.isLogTruncated {
                    Label("输出过长，仅保留最新尾部日志（单步上限 2000 行 / 256 KiB）。", systemImage: "info.circle")
                        .font(ArvelloStyle.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, ArvelloStyle.Space.md)
                        .padding(.vertical, ArvelloStyle.Space.xs)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(ArvelloStyle.secondarySurface)
                    Divider()
                }

                ScrollView {
                    if state.logText.isEmpty {
                        Text(emptyLogHint(for: state.status))
                            .font(ArvelloStyle.metadata)
                            .foregroundStyle(.tertiary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(ArvelloStyle.Space.md)
                    } else {
                        Text(state.logText)
                            .font(.system(size: 11, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(ArvelloStyle.Space.md)
                    }
                }
                .background(Color(nsColor: .textBackgroundColor))
            }
        } else {
            ArvelloEmptyState(
                title: String(localized: "选择一个步骤"),
                systemImage: "doc.text",
                description: String(localized: "从左侧选择步骤查看对应的命令与输出日志。")
            )
        }
    }

    private var footer: some View {
        HStack(spacing: ArvelloStyle.Space.sm) {
            if let run {
                switch run.phase {
                case .awaitingTrust:
                    Button("信任并执行") {
                        repository.preparation.approveTrustAndRun(for: worktreePath)
                    }
                    .buttonStyle(.borderedProminent)
                    Button("取消") {
                        repository.preparation.cancel(for: worktreePath)
                    }
                case .running:
                    ProgressView().controlSize(.small)
                    Button("取消") {
                        repository.preparation.cancel(for: worktreePath)
                    }
                case .failed:
                    Button("仅重试失败步骤") {
                        repository.preparation.retry(for: worktreePath, failedOnly: true)
                    }
                    .buttonStyle(.borderedProminent)
                    Button("全部重试") {
                        repository.preparation.retry(for: worktreePath, failedOnly: false)
                    }
                case .cancelled:
                    Button("继续重试") {
                        repository.preparation.retry(for: worktreePath, failedOnly: true)
                    }
                    .buttonStyle(.borderedProminent)
                case .idle, .succeeded:
                    EmptyView()
                }
            }
            Spacer()
            Button("关闭") { dismiss() }
                .keyboardShortcut(.cancelAction)
        }
        .padding(14)
    }

    @ViewBuilder
    private func stepStatusIcon(_ status: WorktreeStepStatus) -> some View {
        switch status {
        case .pending:
            Image(systemName: "circle")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
        case .running:
            ProgressView().controlSize(.mini)
        case .succeeded:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 12))
                .foregroundStyle(.green)
        case .failed:
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 12))
                .foregroundStyle(.red)
        case .skipped:
            Image(systemName: "arrow.uturn.right.circle.fill")
                .font(.system(size: 12))
                .foregroundStyle(.orange)
        case .cancelled:
            Image(systemName: "stop.circle.fill")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
        }
    }

    private func phaseBadge(_ phase: WorktreePreparationPhase) -> some View {
        switch phase {
        case .idle:
            Badge(text: String(localized: "空闲"), tint: .secondary)
        case .awaitingTrust:
            Badge(text: String(localized: "等待信任"), systemImage: "shield.lefthalf.filled", tint: .orange)
        case .running(let index, let total):
            Badge(text: String(localized: "执行中 \(min(index + 1, max(1, total)))/\(max(1, total))"), tint: .accentColor)
        case .succeeded:
            Badge(text: String(localized: "已完成"), systemImage: "checkmark", tint: .green)
        case .failed:
            Badge(text: String(localized: "失败"), systemImage: "xmark", tint: .red)
        case .cancelled:
            Badge(text: String(localized: "已取消"), tint: .secondary)
        }
    }

    private func durationText(_ state: PreparationStepState) -> String? {
        guard let start = state.startedAt, let end = state.finishedAt else { return nil }
        let seconds = max(0, end.timeIntervalSince(start))
        if seconds < 1 {
            return String(format: "%.0f ms", seconds * 1000)
        }
        return String(format: String(localized: "%.1f 秒"), seconds)
    }

    private func emptyLogHint(for status: WorktreeStepStatus) -> String {
        switch status {
        case .pending: String(localized: "等待执行…")
        case .running: String(localized: "正在运行，等待输出…")
        case .succeeded: String(localized: "步骤执行完成，无额外输出。")
        case .failed: String(localized: "步骤失败，未捕获到输出日志。")
        case .skipped: String(localized: "此步骤已跳过。")
        case .cancelled: String(localized: "此步骤已取消。")
        }
    }
}

// MARK: - 工作树环境配置编辑器

/// 管理仓库级 `.arvello/worktree.json` 与本机覆盖配置（不污染仓库）。
struct WorktreeEnvConfigSheet: View {
    @Environment(\.dismiss) private var dismiss
    let repository: RepositoryModel
    var onSaved: (() -> Void)? = nil

    enum Scope: String, CaseIterable, Identifiable {
        case localOverride
        case projectConfig

        var id: String { rawValue }
        var label: String {
            switch self {
            case .localOverride: String(localized: "本机覆盖（不写入仓库）")
            case .projectConfig: String(localized: "项目配置（.arvello/worktree.json）")
            }
        }
    }

    struct EditableCopyRule: Identifiable {
        let id = UUID()
        var source: String = ""
        var target: String = ""
        var overwrite: Bool = false
        var optional: Bool = true

        init(rule: WorktreeFileCopyRule? = nil) {
            if let rule {
                source = rule.source
                target = rule.target
                overwrite = rule.overwrite
                optional = rule.optional
            }
        }

        var asRule: WorktreeFileCopyRule? {
            let trimmedSource = source.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedSource.isEmpty else { return nil }
            let trimmedTarget = target.trimmingCharacters(in: .whitespacesAndNewlines)
            return WorktreeFileCopyRule(
                source: trimmedSource,
                target: trimmedTarget.isEmpty ? trimmedSource : trimmedTarget,
                overwrite: overwrite,
                optional: optional
            )
        }
    }

    struct EditableSymlinkRule: Identifiable {
        let id = UUID()
        var source: String = ""
        var target: String = ""
        var optional: Bool = true

        init(rule: WorktreeSymlinkRule? = nil) {
            if let rule {
                source = rule.source
                target = rule.target
                optional = rule.optional
            }
        }

        var asRule: WorktreeSymlinkRule? {
            let trimmedSource = source.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedSource.isEmpty else { return nil }
            let trimmedTarget = target.trimmingCharacters(in: .whitespacesAndNewlines)
            return WorktreeSymlinkRule(
                source: trimmedSource,
                target: trimmedTarget.isEmpty ? trimmedSource : trimmedTarget,
                optional: optional
            )
        }
    }

    struct EditableCommandRule: Identifiable {
        let id = UUID()
        var name: String = ""
        var command: String = ""
        var timeoutSeconds: Int = 300
        var continueOnError: Bool = false

        init(spec: WorktreeCommandSpec? = nil) {
            if let spec {
                name = spec.name
                command = spec.command
                timeoutSeconds = spec.timeoutSeconds
                continueOnError = spec.continueOnError
            }
        }

        var asSpec: WorktreeCommandSpec? {
            let trimmedCmd = command.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedCmd.isEmpty else { return nil }
            let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
            return WorktreeCommandSpec(
                name: trimmedName.isEmpty ? nil : trimmedName,
                command: trimmedCmd,
                timeoutSeconds: max(1, timeoutSeconds),
                continueOnError: continueOnError
            )
        }
    }

    @State private var scope: Scope = .localOverride
    @State private var isLoading = true
    @State private var isSaving = false
    @State private var loadError: String?
    @State private var saveError: String?
    @State private var detected: DetectedWorktreeEnvironment = .empty
    @State private var hasExistingProjectConfig = false
    @State private var hasTrustedCommands = false
    @State private var confirmingRevokeTrust = false

    // 本机覆盖编辑状态
    @State private var localAutoPrepareMode: Int = 0 // 0=跟随默认/项目, 1=开启, 2=关闭
    @State private var localCopyRules: [EditableCopyRule] = []
    @State private var localSymlinkRules: [EditableSymlinkRule] = []
    @State private var localSetupCommands: [EditableCommandRule] = []
    @State private var localTeardownCommands: [EditableCommandRule] = []
    @State private var localStaleDaysText = ""
    @State private var localProtectedBranchesText = ""

    // 项目配置编辑状态
    @State private var projectAutoPrepare = true
    @State private var projectCopyRules: [EditableCopyRule] = []
    @State private var projectSymlinkRules: [EditableSymlinkRule] = []
    @State private var projectSetupCommands: [EditableCommandRule] = []
    @State private var projectTeardownCommands: [EditableCommandRule] = []
    @State private var projectStaleDaysText = ""
    @State private var projectProtectedBranchesText = ""
    @State private var projectExplicitSetupCommands = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()

            if isLoading {
                ArvelloLoadingState(title: String(localized: "正在读取环境配置…"))
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: ArvelloStyle.Space.lg) {
                        Picker("配置层级", selection: $scope) {
                            ForEach(Scope.allCases) { item in
                                Text(item.label).tag(item)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()

                        if let loadError {
                            Label(loadError, systemImage: "exclamationmark.triangle.fill")
                                .font(ArvelloStyle.metadata)
                                .foregroundStyle(.orange)
                        }

                        if !detected.ecosystems.isEmpty {
                            detectedBanner
                        }

                        if scope == .localOverride {
                            localEditor
                        } else {
                            projectEditor
                        }

                        if let validationError {
                            Label(validationError, systemImage: "xmark.octagon.fill")
                                .font(ArvelloStyle.metadata)
                                .foregroundStyle(.red)
                        }
                        if let saveError {
                            Label(saveError, systemImage: "exclamationmark.triangle.fill")
                                .font(ArvelloStyle.metadata)
                                .foregroundStyle(.red)
                        }
                    }
                    .padding(18)
                }
            }

            Divider()
            footer
        }
        .frame(width: 680, height: 600)
        .task { await load() }
        .alert("撤销此仓库的命令信任？", isPresented: $confirmingRevokeTrust) {
            Button("取消", role: .cancel) {}
            Button("撤销信任", role: .destructive) {
                repository.preparation.trustStore.revoke(repoID: repository.id)
                hasTrustedCommands = false
                onSaved?()
            }
        } message: {
            Text("撤销后，此仓库在下次执行环境准备或清理前命令时都需要重新确认信任。")
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("工作树环境配置")
                .font(ArvelloStyle.title)
            Text("配置优先级：自动探测 < 项目配置（\(WorktreeEnvConfig.relativeConfigPath)）< 本机覆盖。修改命令后下次执行需重新信任。")
                .font(ArvelloStyle.caption)
                .foregroundStyle(.secondary)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var detectedBanner: some View {
        HStack(spacing: ArvelloStyle.Space.sm) {
            Image(systemName: "sparkle.magnifyingglass")
                .foregroundStyle(.secondary)
            Text("已探测生态：\(detected.ecosystems.joined(separator: String(localized: "、")))")
                .font(ArvelloStyle.metadata)
                .foregroundStyle(.secondary)
            Spacer()
            Button("从自动探测填充") {
                applyDetectedDefaults()
            }
            .controlSize(.small)
        }
        .padding(.horizontal, ArvelloStyle.Space.md)
        .padding(.vertical, ArvelloStyle.Space.sm)
        .background(ArvelloStyle.secondarySurface, in: RoundedRectangle(cornerRadius: ArvelloStyle.radius))
        .overlay {
            RoundedRectangle(cornerRadius: ArvelloStyle.radius)
                .stroke(ArvelloStyle.subtleBorder, lineWidth: 0.5)
        }
    }

    private var localEditor: some View {
        VStack(alignment: .leading, spacing: ArvelloStyle.Space.lg) {
            Text("仅保存在本机，不会修改仓库文件。适合存放个人环境差异或私有命令。")
                .font(ArvelloStyle.caption)
                .foregroundStyle(.secondary)

            Picker("自动准备", selection: $localAutoPrepareMode) {
                Text("跟随项目/全局默认").tag(0)
                Text("始终开启").tag(1)
                Text("始终关闭").tag(2)
            }
            .pickerStyle(.segmented)

            copyRulesSection(rules: $localCopyRules)
            symlinkRulesSection(rules: $localSymlinkRules)
            commandRulesSection(title: String(localized: "附加准备命令（Setup）"), commands: $localSetupCommands)
            commandRulesSection(title: String(localized: "附加清理命令（Teardown）"), commands: $localTeardownCommands)
            lifecycleSection(staleDays: $localStaleDaysText, protectedBranches: $localProtectedBranchesText, isLocal: true)
        }
    }

    private var projectEditor: some View {
        VStack(alignment: .leading, spacing: ArvelloStyle.Space.lg) {
            HStack {
                Text(hasExistingProjectConfig
                     ? "保存后会覆盖仓库根目录下的 \(WorktreeEnvConfig.relativeConfigPath)。"
                     : "仓库尚无 \(WorktreeEnvConfig.relativeConfigPath)，保存后将创建该文件供团队共享。")
                    .font(ArvelloStyle.caption)
                    .foregroundStyle(.secondary)
                Spacer()
            }

            Toggle("创建工作树后默认自动准备环境", isOn: $projectAutoPrepare)
            Toggle("显式接管 Setup 命令（不再叠加自动探测依赖安装命令）", isOn: $projectExplicitSetupCommands)
                .font(ArvelloStyle.metadata)

            copyRulesSection(rules: $projectCopyRules)
            symlinkRulesSection(rules: $projectSymlinkRules)
            commandRulesSection(title: String(localized: "环境准备命令（Setup）"), commands: $projectSetupCommands)
            commandRulesSection(title: String(localized: "删除前清理命令（Teardown）"), commands: $projectTeardownCommands)
            lifecycleSection(staleDays: $projectStaleDaysText, protectedBranches: $projectProtectedBranchesText, isLocal: false)
        }
    }

    private func copyRulesSection(rules: Binding<[EditableCopyRule]>) -> some View {
        VStack(alignment: .leading, spacing: ArvelloStyle.Space.sm) {
            HStack {
                Text("复制文件规则")
                    .font(ArvelloStyle.sectionTitle)
                Spacer()
                Button("添加文件") {
                    rules.wrappedValue.append(EditableCopyRule())
                }
                .controlSize(.small)
            }
            if rules.wrappedValue.isEmpty {
                Text("无自定义复制规则。自动探测仍会识别被忽略的 .env、.npmrc 等文件。")
                    .font(ArvelloStyle.caption)
                    .foregroundStyle(.tertiary)
            } else {
                ForEach(rules) { $rule in
                    HStack(spacing: 6) {
                        TextField("源相对路径（如 .env）", text: $rule.source)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 11, design: .monospaced))
                        Image(systemName: "arrow.right")
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                        TextField("目标路径（留空同源）", text: $rule.target)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 11, design: .monospaced))
                        Toggle("覆盖", isOn: $rule.overwrite)
                            .toggleStyle(.checkbox)
                            .font(ArvelloStyle.caption)
                        Toggle("可选", isOn: $rule.optional)
                            .toggleStyle(.checkbox)
                            .font(ArvelloStyle.caption)
                        Button {
                            rules.wrappedValue.removeAll { $0.id == rule.id }
                        } label: {
                            Image(systemName: "trash").foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                        .help("移除规则")
                    }
                }
            }
        }
    }

    private func symlinkRulesSection(rules: Binding<[EditableSymlinkRule]>) -> some View {
        VStack(alignment: .leading, spacing: ArvelloStyle.Space.sm) {
            HStack {
                Text("软链接规则")
                    .font(ArvelloStyle.sectionTitle)
                Spacer()
                Button("添加链接") {
                    rules.wrappedValue.append(EditableSymlinkRule())
                }
                .controlSize(.small)
            }
            if rules.wrappedValue.isEmpty {
                Text("无软链接规则。适合共享只读或大型本地目录（如 .venv、Pods）。")
                    .font(ArvelloStyle.caption)
                    .foregroundStyle(.tertiary)
            } else {
                ForEach(rules) { $rule in
                    HStack(spacing: 6) {
                        TextField("源相对路径（如 .venv）", text: $rule.source)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 11, design: .monospaced))
                        Image(systemName: "arrow.right")
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                        TextField("目标路径（留空同源）", text: $rule.target)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 11, design: .monospaced))
                        Toggle("可选", isOn: $rule.optional)
                            .toggleStyle(.checkbox)
                            .font(ArvelloStyle.caption)
                        Button {
                            rules.wrappedValue.removeAll { $0.id == rule.id }
                        } label: {
                            Image(systemName: "trash").foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                        .help("移除规则")
                    }
                }
            }
        }
    }

    private func commandRulesSection(title: String, commands: Binding<[EditableCommandRule]>) -> some View {
        VStack(alignment: .leading, spacing: ArvelloStyle.Space.sm) {
            HStack {
                Text(title)
                    .font(ArvelloStyle.sectionTitle)
                Spacer()
                Button("添加命令") {
                    commands.wrappedValue.append(EditableCommandRule())
                }
                .controlSize(.small)
            }
            if commands.wrappedValue.isEmpty {
                Text("无自定义命令。")
                    .font(ArvelloStyle.caption)
                    .foregroundStyle(.tertiary)
            } else {
                ForEach(commands) { $item in
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 6) {
                            TextField("名称（可选）", text: $item.name)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 140)
                            TextField("Shell 命令（如 pnpm install --frozen-lockfile）", text: $item.command)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 11, design: .monospaced))
                            Button {
                                commands.wrappedValue.removeAll { $0.id == item.id }
                            } label: {
                                Image(systemName: "trash").foregroundStyle(.secondary)
                            }
                            .buttonStyle(.borderless)
                            .help("移除命令")
                        }
                        HStack(spacing: 12) {
                            HStack(spacing: 4) {
                                Text("超时（秒）")
                                    .font(ArvelloStyle.caption)
                                    .foregroundStyle(.secondary)
                                TextField("300", value: $item.timeoutSeconds, format: .number)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 64)
                                    .font(ArvelloStyle.caption)
                            }
                            Toggle("失败时继续", isOn: $item.continueOnError)
                                .toggleStyle(.checkbox)
                                .font(ArvelloStyle.caption)
                        }
                    }
                    .padding(ArvelloStyle.Space.sm)
                    .background(ArvelloStyle.secondarySurface, in: RoundedRectangle(cornerRadius: ArvelloStyle.smallRadius))
                }
            }
        }
    }

    private func lifecycleSection(
        staleDays: Binding<String>,
        protectedBranches: Binding<String>,
        isLocal: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: ArvelloStyle.Space.sm) {
            Text("生命周期参数")
                .font(ArvelloStyle.sectionTitle)
            HStack(spacing: ArvelloStyle.Space.lg) {
                HStack(spacing: 6) {
                    Text("不活跃阈值（天）")
                        .font(ArvelloStyle.metadata)
                    TextField(
                        isLocal ? "跟随项目/默认" : "\(WorktreeLifecycleConfig.defaultStaleDays)",
                        text: staleDays
                    )
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 96)
                }
                HStack(spacing: 6) {
                    Text("受保护分支")
                        .font(ArvelloStyle.metadata)
                    TextField("main, master, develop", text: protectedBranches)
                        .textFieldStyle(.roundedBorder)
                }
            }
            Text("受保护分支不会被自动判定为「已合并可回收」。多个分支名用英文逗号分隔。")
                .font(ArvelloStyle.caption)
                .foregroundStyle(.tertiary)
        }
    }

    private var footer: some View {
        HStack {
            if scope == .localOverride {
                Button("清除本机覆盖", role: .destructive) {
                    WorktreeEnvLocalOverrideStore().clear(for: repository.id)
                    localAutoPrepareMode = 0
                    localCopyRules = []
                    localSymlinkRules = []
                    localSetupCommands = []
                    localTeardownCommands = []
                    localStaleDaysText = ""
                    localProtectedBranchesText = ""
                    onSaved?()
                }
                .disabled(isLoading || isSaving)
            }
            if hasTrustedCommands {
                Button("撤销此仓库命令信任", role: .destructive) {
                    confirmingRevokeTrust = true
                }
                .disabled(isLoading || isSaving)
            }
            if isSaving {
                ProgressView().controlSize(.small)
            }
            Spacer()
            Button("取消") { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button("保存") {
                Task { await save() }
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(isLoading || isSaving || validationError != nil)
        }
        .padding(14)
    }

    private var validationError: String? {
        let copyRules = scope == .localOverride ? localCopyRules : projectCopyRules
        for rule in copyRules {
            guard let built = rule.asRule else { continue }
            do {
                _ = try WorktreePathGuard.validateRelativePath(built.source)
                _ = try WorktreePathGuard.validateRelativePath(built.target)
            } catch {
                return String(localized: "复制规则路径非法：\(error.localizedDescription)")
            }
        }
        let symlinkRules = scope == .localOverride ? localSymlinkRules : projectSymlinkRules
        for rule in symlinkRules {
            guard let built = rule.asRule else { continue }
            do {
                _ = try WorktreePathGuard.validateRelativePath(built.source)
                _ = try WorktreePathGuard.validateRelativePath(built.target)
            } catch {
                return String(localized: "软链接规则路径非法：\(error.localizedDescription)")
            }
        }
        let staleText = (scope == .localOverride ? localStaleDaysText : projectStaleDaysText)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !staleText.isEmpty, (Int(staleText) ?? 0) < 1 {
            return String(localized: "不活跃阈值必须是大于或等于 1 的整数。")
        }
        return nil
    }

    private func load() async {
        isLoading = true
        defer { isLoading = false }
        async let projectResult = WorktreeEnvLocalOverrideStore.loadProjectConfig(
            repoRoot: repository.root,
            git: repository.git
        )
        async let detectedEnv = WorktreeEcosystemDetector.detect(in: repository.root, git: repository.git)
        let (loadedProject, env) = await (projectResult, detectedEnv)
        guard !Task.isCancelled else { return }
        detected = env
        loadError = loadedProject.error
        hasTrustedCommands = repository.preparation.trustStore.allRecords().contains {
            $0.repoIdentityKey == repository.id.identityKey
        }
        if let project = loadedProject.config {
            hasExistingProjectConfig = true
            projectAutoPrepare = project.autoPrepare
            projectCopyRules = project.copyFiles.map { EditableCopyRule(rule: $0) }
            projectSymlinkRules = project.symlinkPaths.map { EditableSymlinkRule(rule: $0) }
            projectSetupCommands = project.setupCommands.map { EditableCommandRule(spec: $0) }
            projectTeardownCommands = project.teardownCommands.map { EditableCommandRule(spec: $0) }
            projectStaleDaysText = project.lifecycle.staleDays.map(String.init) ?? ""
            projectProtectedBranchesText = project.lifecycle.protectedBranches?.joined(separator: ", ") ?? ""
            projectExplicitSetupCommands = project.hasExplicitSetupCommands
        }
        if let local = WorktreeEnvLocalOverrideStore().load(for: repository.id) {
            if let auto = local.autoPrepare {
                localAutoPrepareMode = auto ? 1 : 2
            } else {
                localAutoPrepareMode = 0
            }
            localCopyRules = local.copyFiles.map { EditableCopyRule(rule: $0) }
            localSymlinkRules = local.symlinkPaths.map { EditableSymlinkRule(rule: $0) }
            localSetupCommands = local.setupCommands.map { EditableCommandRule(spec: $0) }
            localTeardownCommands = local.teardownCommands.map { EditableCommandRule(spec: $0) }
            localStaleDaysText = local.staleDays.map(String.init) ?? ""
            localProtectedBranchesText = local.protectedBranches?.joined(separator: ", ") ?? ""
        }
    }

    private func applyDetectedDefaults() {
        let copy = detected.ignoredCopyFiles.map { EditableCopyRule(rule: $0) }
        let commands = detected.setupCommands.map { EditableCommandRule(spec: $0) }
        if scope == .localOverride {
            if localCopyRules.isEmpty { localCopyRules = copy }
            if localSetupCommands.isEmpty { localSetupCommands = commands }
        } else {
            if projectCopyRules.isEmpty { projectCopyRules = copy }
            if projectSetupCommands.isEmpty {
                projectSetupCommands = commands
                projectExplicitSetupCommands = !commands.isEmpty
            }
        }
    }

    private func parseProtectedBranches(_ raw: String) -> [String]? {
        let items = raw
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return items.isEmpty ? nil : items
    }

    private func save() async {
        saveError = nil
        isSaving = true
        defer { isSaving = false }

        if scope == .localOverride {
            let autoPrepare: Bool? = switch localAutoPrepareMode {
            case 1: true
            case 2: false
            default: nil
            }
            let staleTrimmed = localStaleDaysText.trimmingCharacters(in: .whitespacesAndNewlines)
            let override = WorktreeEnvLocalOverride(
                autoPrepare: autoPrepare,
                copyFiles: localCopyRules.compactMap(\.asRule),
                symlinkPaths: localSymlinkRules.compactMap(\.asRule),
                setupCommands: localSetupCommands.compactMap(\.asSpec),
                teardownCommands: localTeardownCommands.compactMap(\.asSpec),
                staleDays: staleTrimmed.isEmpty ? nil : Int(staleTrimmed),
                protectedBranches: parseProtectedBranches(localProtectedBranchesText)
            )
            WorktreeEnvLocalOverrideStore().save(override, for: repository.id)
            onSaved?()
            dismiss()
        } else {
            let staleTrimmed = projectStaleDaysText.trimmingCharacters(in: .whitespacesAndNewlines)
            let config = WorktreeEnvConfig(
                schemaVersion: WorktreeEnvConfig.currentSchemaVersion,
                autoPrepare: projectAutoPrepare,
                copyFiles: projectCopyRules.compactMap(\.asRule),
                symlinkPaths: projectSymlinkRules.compactMap(\.asRule),
                setupCommands: projectSetupCommands.compactMap(\.asSpec),
                teardownCommands: projectTeardownCommands.compactMap(\.asSpec),
                lifecycle: WorktreeLifecycleConfig(
                    staleDays: staleTrimmed.isEmpty ? nil : Int(staleTrimmed),
                    protectedBranches: parseProtectedBranches(projectProtectedBranchesText)
                ),
                hasExplicitSetupCommands: projectExplicitSetupCommands
            )
            do {
                try await WorktreeEnvLocalOverrideStore.saveProjectConfig(
                    config,
                    repoRoot: repository.root,
                    git: repository.git
                )
                hasExistingProjectConfig = true
                onSaved?()
                dismiss()
            } catch {
                saveError = String(localized: "保存项目配置失败：\(error.localizedDescription)")
            }
        }
    }
}
