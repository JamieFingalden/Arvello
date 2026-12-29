import AppKit
import SwiftUI

extension PullRequestDetailView {
    var isReviewingAI: Bool {
        appModel.isAIReviewing(
            for: repository.reviewRoot,
            pullRequestNumber: pullRequest.number
        )
    }

    var aiReviewHelp: String {
        if !appModel.isAIGenerationEnabled {
            return String(localized: "AI 生成功能已关闭，请先在 Arvello 设置中开启。")
        }
        if !appModel.canUseAIGeneration { return appModel.aiGenerationUnavailableMessage }
        if isLoadingDiff { return String(localized: "代码改动加载完成后才能 Review。") }
        if diffFiles.isEmpty { return String(localized: "这个请求没有可供 Review 的代码改动。") }
        return String(localized: "使用 \(appModel.aiReviewService?.displayName ?? appModel.aiReviewModel.name) 检查所选的 \(aiReviewAreas.count) 项合并风险")
    }

    var aiReviewOptions: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("审查范围")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Button("全选") {
                    aiReviewAreas = Set(PullRequestAIReview.Assessment.Area.allCases)
                }
                .buttonStyle(.borderless)
                .font(ArvelloStyle.caption)
            }
            Text("只会分析并输出勾选项；开始后会记作这个项目的默认选择。")
                .font(ArvelloStyle.caption)
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 7) {
                ForEach(PullRequestAIReview.Assessment.Area.allCases, id: \.self) { area in
                    Toggle(isOn: reviewAreaBinding(area)) {
                        HStack(spacing: 8) {
                            Text(area.displayName)
                                .frame(width: 126, alignment: .leading)
                            Text(area.reviewDescription)
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .toggleStyle(.checkbox)
                    .disabled(aiReviewAreas.count == 1 && aiReviewAreas.contains(area))
                }
            }

            Divider()

            Text("本次 AI Review 提示词")
                .font(.system(size: 13, weight: .semibold))
            Text("当前内容来自项目默认提示词，可以针对这次改动临时修改。安全边界和 JSON 输出格式由 Arvello 固定管理。")
                .font(ArvelloStyle.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            TextEditor(text: $aiReviewInstructions)
                .font(ArvelloStyle.body)
                .scrollContentBackground(.hidden)
                .frame(height: 150)
                .padding(6)
                .background(ArvelloStyle.content, in: RoundedRectangle(cornerRadius: 7))
                .overlay { RoundedRectangle(cornerRadius: 7).stroke(.separator, lineWidth: 0.5) }

            HStack {
                Button("恢复项目默认") {
                    aiReviewInstructions = appModel.aiReviewInstructions(for: repository.reviewRoot)
                }
                Button("恢复 Arvello 默认") {
                    aiReviewInstructions = PullRequestReviewPromptBuilder.defaultInstructions
                }
                Button("保存为项目默认") {
                    appModel.setAIReviewInstructions(aiReviewInstructions, for: repository.reviewRoot)
                }
                Spacer()
                Button("开始 Review") {
                    showsAIReviewOptions = false
                    startAIReview()
                }
                .buttonStyle(.borderedProminent)
                .disabled(!canStartAIReview)
            }
        }
        .padding(14)
        .frame(width: 520)
    }

    func startAIReview() {
        guard canStartAIReview else { return }
        let request = current
        let files = diffFiles
        let model = appModel.aiReviewModel
        let reasoningEffort = appModel.aiReviewReasoningEffort
        guard let service = appModel.aiReviewService else { return }
        let instructions = aiReviewInstructions
        let selectedAreas = aiReviewAreas
        appModel.setAIReviewAreas(selectedAreas, for: repository.reviewRoot)
        appModel.startAIReview(.init(
            pullRequest: request,
            files: files,
            customInstructions: instructions,
            selectedAreas: selectedAreas,
            model: model,
            reasoningEffort: reasoningEffort,
            service: service,
            repositoryRoot: repository.reviewRoot
        ))
    }

    private func reviewAreaBinding(
        _ area: PullRequestAIReview.Assessment.Area
    ) -> Binding<Bool> {
        Binding(
            get: { aiReviewAreas.contains(area) },
            set: { selected in
                if selected {
                    aiReviewAreas.insert(area)
                } else if aiReviewAreas.count > 1 {
                    aiReviewAreas.remove(area)
                }
            }
        )
    }

    func cancelAIReview() {
        appModel.cancelAIReview(
            for: repository.reviewRoot,
            pullRequestNumber: pullRequest.number
        )
    }

    func restoreCachedAIReview(for files: [FileDiff]? = nil) {
        guard let cached = appModel.cachedAIReview(
            for: repository.reviewRoot,
            pullRequestNumber: pullRequest.number
        ) else {
            aiReview = nil
            aiReviewIsStale = false
            return
        }
        aiReview = cached.review
        aiReviewIsStale = files.map {
            cached.diffFingerprint != AIReviewCache.diffFingerprint($0)
        } ?? false
    }

    @ViewBuilder
    var aiReviewSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 7) {
                Label("AI Review", systemImage: "sparkles")
                    .font(ArvelloStyle.sectionTitle)
                if isReviewingAI {
                    ProgressView().controlSize(.mini)
                    Text("正在用 \(activeAIReviewModel) 检查代码…")
                        .font(ArvelloStyle.caption)
                        .foregroundStyle(.secondary)
                } else if let aiReview {
                    Spacer()
                    Label(verdictLabel(aiReview.verdict), systemImage: verdictIcon(aiReview.verdict))
                        .font(ArvelloStyle.caption.weight(.semibold))
                        .foregroundStyle(verdictTint(aiReview.verdict))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(verdictTint(aiReview.verdict).opacity(0.12), in: Capsule())
                }
            }

            if appModel.hasPendingAIReview(for: repository.reviewRoot, pullRequestNumber: current.number) {
                HStack {
                    Label("检测到新提交，等待你决定是否重新审查。", systemImage: "bell.badge")
                        .font(ArvelloStyle.caption.weight(.medium))
                        .foregroundStyle(.orange)
                    Spacer()
                    Button("重新审查") { startAIReview() }
                        .controlSize(.small)
                        .disabled(isReviewingAI || !appModel.canUseAIGeneration)
                }
            }

            if let aiReview {
                if aiReviewIsStale {
                    Label("PR 代码已更新，这份结果基于旧 diff；建议重新 Review。",
                          systemImage: "clock.arrow.trianglehead.counterclockwise.rotate.90")
                        .font(ArvelloStyle.caption.weight(.medium))
                        .foregroundStyle(.orange)
                }

                Text(aiReview.summary)
                    .font(ArvelloStyle.body)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)

                if let note = aiReview.truncationNote {
                    Label("\(note)结论已按信息不足处理。",
                          systemImage: "exclamationmark.triangle.fill")
                        .font(ArvelloStyle.caption)
                        .foregroundStyle(.orange)
                } else if aiReview.wasTruncated {
                    Label("改动过大，只审查了按文件截取的片段；结论已按信息不足处理。",
                          systemImage: "exclamationmark.triangle.fill")
                        .font(ArvelloStyle.caption)
                        .foregroundStyle(.orange)
                }

                VStack(spacing: 7) {
                    ForEach(aiReview.assessments.filter { $0.status != .risk }) { assessment in
                        aiReviewAssessment(assessment)
                    }
                }

                if !aiReview.discussionFindings.isEmpty {
                    Text("风险意见已列入下方讨论区，可以检查内容后逐条发布。")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                }
                Text("AI Review 根据 PR diff 和仓库只读上下文判断合并风险，不能代替实际构建与测试。")
                    .font(ArvelloStyle.caption)
                    .foregroundStyle(.tertiary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var activeAIReviewModel: String {
        appModel.aiReviewingModel(
            for: repository.reviewRoot,
            pullRequestNumber: pullRequest.number
        ) ?? appModel.aiReviewService?.displayName ?? appModel.aiReviewModel.name
    }

    func aiReviewAssessment(_ assessment: PullRequestAIReview.Assessment) -> some View {
        VStack(alignment: .leading, spacing: 10) {
        if assessment.status == .risk, let path = assessment.file {
            let context = ReviewThread(id: assessment.area.rawValue, notes: [], filePath: path,
                                       line: assessment.line, isResolved: false, isResolvable: false,
                                       isOutdated: aiReviewIsStale)
            let excerpt = context.excerpt(in: diffFiles)
            if !excerpt.isEmpty { ReviewCodeExcerpt(lines: excerpt, selectedLine: assessment.line) }
        }
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: assessmentIcon(assessment.status))
                .foregroundStyle(assessmentTint(assessment.status))
                .frame(width: 15)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(assessmentLabel(assessment.area))
                        .font(.system(size: 11.5, weight: .semibold))
                    Text(assessmentStatusLabel(assessment.status))
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(assessmentTint(assessment.status))
                }
                Text(assessment.summary)
                    .font(ArvelloStyle.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                if let evidence = assessment.evidence,
                   !evidence.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text(evidence)
                        .font(ArvelloStyle.caption)
                        .foregroundStyle(.tertiary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let file = assessment.file {
                    Button {
                        locate(path: file, line: assessment.line)
                    } label: {
                        Text(file + (assessment.line.map { ":\($0)" } ?? ""))
                            .font(.system(size: 9.5, design: .monospaced))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .buttonStyle(.borderless)
                    .disabled(aiReviewIsStale)
                    .help("在代码变更中选择这个文件")
                }
            }
            Spacer(minLength: 0)
        }
        if assessment.status == .risk {
            HStack {
                let published = AIReviewAutomation.contains(
                    AIReviewAutomation.marker(head: diffHead, area: AIReviewAutomation.issueKey(assessment)),
                    in: threads, trustedAuthor: repository.currentUserLogin
                )
                Label(published ? String(localized: "AI 审查意见 · 已发布") : String(localized: "AI 审查意见 · 尚未发布"), systemImage: "sparkles")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
                Spacer()
                if !published {
                Button("添加讨论…") {
                    var body = "**AI Review · \(assessment.area.displayName)**\n\n\(assessment.summary)"
                    if let evidence = assessment.evidence, !evidence.isEmpty { body += "\n\n\(evidence)" }
                    if assessmentLocation(assessment) == nil, let file = assessment.file {
                        body += String(localized: "\n\n位置：`\(file)\(assessment.line.map { ":\($0)" } ?? "")`")
                    }
                    openDiscussion(location: assessmentLocation(assessment), body: body)
                }
                .controlSize(.small).disabled(aiReviewIsStale || isReviewingAI)
                .help(assessmentLocation(assessment) == nil ? String(localized: "没有可定位的代码行，将发布为整体讨论") : String(localized: "检查内容后发布到对应代码行"))
                }
            }
        }
        }
        .padding(14)
        .background(ArvelloStyle.content, in: RoundedRectangle(cornerRadius: 10))
        .overlay { RoundedRectangle(cornerRadius: 10).stroke(.separator, lineWidth: 0.5) }
    }

    private enum ExternalMergeState {
        case conflict, failedChecks, pendingChecks, clear
    }

    private var externalMergeState: ExternalMergeState {
        if current.mergeable?.uppercased() == "CONFLICTING" { return .conflict }
        switch current.checks {
        case .failing: return .failedChecks
        case .running: return .pendingChecks
        case .passing, .none: return .clear
        }
    }

    func verdictLabel(_ verdict: PullRequestAIReview.Verdict) -> String {
        switch verdict {
        case .ready:
            switch externalMergeState {
            case .conflict: String(localized: "代码无明显问题，但存在冲突")
            case .failedChecks: String(localized: "代码无明显问题，但检查失败")
            case .pendingChecks: String(localized: "代码可合并，等待检查")
            case .clear: String(localized: "可以合并")
            }
        case .needsChanges: String(localized: "建议修改后合并")
        case .uncertain: String(localized: "暂时无法判断")
        }
    }

    func verdictIcon(_ verdict: PullRequestAIReview.Verdict) -> String {
        switch verdict {
        case .ready:
            switch externalMergeState {
            case .conflict, .failedChecks: "exclamationmark.octagon.fill"
            case .pendingChecks: "clock.fill"
            case .clear: "checkmark.seal.fill"
            }
        case .needsChanges: "exclamationmark.octagon.fill"
        case .uncertain: "questionmark.diamond.fill"
        }
    }

    func verdictTint(_ verdict: PullRequestAIReview.Verdict) -> Color {
        switch verdict {
        case .ready:
            switch externalMergeState {
            case .conflict, .failedChecks: .red
            case .pendingChecks: .orange
            case .clear: .green
            }
        case .needsChanges: .red
        case .uncertain: .orange
        }
    }

    private func assessmentLabel(_ area: PullRequestAIReview.Assessment.Area) -> String {
        area.displayName
    }

    private func assessmentStatusLabel(_ status: PullRequestAIReview.Assessment.Status) -> String {
        switch status {
        case .clear: String(localized: "未发现风险")
        case .risk: String(localized: "存在风险")
        case .unknown: String(localized: "信息不足")
        }
    }

    private func assessmentIcon(_ status: PullRequestAIReview.Assessment.Status) -> String {
        switch status {
        case .clear: "checkmark.circle.fill"
        case .risk: "exclamationmark.triangle.fill"
        case .unknown: "questionmark.circle.fill"
        }
    }

    private func assessmentTint(_ status: PullRequestAIReview.Assessment.Status) -> Color {
        switch status {
        case .clear: .green
        case .risk: .red
        case .unknown: .orange
        }
    }
}
