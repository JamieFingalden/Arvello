import Foundation

extension AppModel {
    func isAIReviewing(for repository: URL, pullRequestNumber: Int) -> Bool {
        reviewQueue.jobs[AIReviewJobKey(
            repository: repository,
            pullRequestNumber: pullRequestNumber
        )] != nil
    }

    func aiReviewingModel(for repository: URL, pullRequestNumber: Int) -> String? {
        reviewQueue.jobs[AIReviewJobKey(
            repository: repository,
            pullRequestNumber: pullRequestNumber
        )]?.serviceName
    }

    var activeAIReviewCount: Int { reviewQueue.jobs.count }

    func hasPendingAIReview(for repository: URL, pullRequestNumber: Int) -> Bool {
        reviewQueue.pending[AIReviewJobKey(repository: repository, pullRequestNumber: pullRequestNumber)] != nil
    }

    /// 用户点击通知里的按钮才进入这条路径，重新读取最新提交与历史讨论。
    /// confirmedByUser：这是用户明确确认的重审，发布策略跟自动链路走
    /// （项目开了「自动发布」就发布）；纯手动 Review 不在此列。
    func startRequestedAIReview(for root: URL, pullRequestNumber: Int) {
        guard canUseAIGeneration, !isAIReviewing(for: root, pullRequestNumber: pullRequestNumber), let service = aiReviewService,
              let repository = reviewProject(for: root),
              let request = repository.pullRequests.first(where: { $0.number == pullRequestNumber && $0.isActive }) else { return }
        startAIReview(.init(pullRequest: request, files: [], customInstructions: aiReviewInstructions(for: root),
                            selectedAreas: aiReviewAreas(for: root), model: aiReviewModel,
                            reasoningEffort: aiReviewReasoningEffort, service: service, repositoryRoot: root),
                      confirmedByUser: true)
    }

    func cancelAutomaticAIReviews(for repository: URL? = nil) {
        for (key, job) in reviewQueue.jobs where job.automatic {
            if let repository, key.repositoryPath != repository.standardizedFileURL.path { continue }
            reviewQueue.cancel(key)
        }
    }

    func startAutomaticAIReviewMonitoring() {
        automaticReviewPolling.start(interval: .seconds(60), immediately: true) { [weak self] in
            await self?.pollAutomaticAIReviews()
        }
    }

    func pollAutomaticAIReviews(now: Date = Date()) async {
        await automaticReviewPolling.runIfIdle { await refreshAutomaticReviews(now: now) }
    }

    private func refreshAutomaticReviews(now: Date) async {
        guard canUseAIGeneration, let service = aiReviewService else { return }
        for repository in platformProjects where automaticAIReviewEnabled(for: repository.reviewRoot) {
            guard !Task.isCancelled else { return }
            guard let forge = repository.forge else { continue }
            let expectedOrigin = repository.origin
            let retryKey = repository.reviewRoot.path
            guard (reviewQueue.retryAfter[retryKey] ?? .distantPast) <= now else { continue }
            var step = String(localized: "读取开放 PR 列表")
            do {
                // ponytail: 每轮最多检查 1000 个开放请求；超大仓库可改为平台事件订阅。
                let requests = try await forge.pullRequests(in: repository.root, limit: RepositoryModel.openPullRequestLimit, state: .open)
                guard repository.origin == expectedOrigin, allRepositories.contains(where: { $0 === repository }) else { continue }
                repository.updateOpenPullRequests(requests, fromOrigin: expectedOrigin)
                let activeNumbers = Set(requests.filter(\.isActive).map(\.number))
                reviewQueue.pending = reviewQueue.pending.filter {
                    $0.key.repositoryPath != repository.reviewRoot.standardizedFileURL.path || activeNumbers.contains($0.key.pullRequestNumber)
                }
                for (key, job) in reviewQueue.jobs where job.automatic && key.repositoryPath == repository.reviewRoot.standardizedFileURL.path {
                    if !activeNumbers.contains(key.pullRequestNumber) {
                        reviewQueue.cancel(key)
                    }
                }
                for request in requests where request.isActive {
                    guard !Task.isCancelled, canUseAIGeneration, automaticAIReviewEnabled(for: repository.reviewRoot),
                          repository.origin == expectedOrigin else { break }
                    step = String(localized: "PR #\(request.number) · 读取最新提交 · \(request.url)")
                    let head: String
                    if let listedHead = request.headRefOid, !listedHead.isEmpty {
                        head = listedHead
                    } else {
                        head = try await forge.reviewHead(number: request.number, in: repository.root)
                    }
                    guard !Task.isCancelled, repository.origin == expectedOrigin else { break }
                    guard !head.isEmpty else { continue }
                    let key = AIReviewJobKey(repository: repository.reviewRoot, pullRequestNumber: request.number)
                    if let job = reviewQueue.jobs[key], !job.automatic || job.head == head { continue }
                    if let job = reviewQueue.jobs[key], job.automatic {
                        cancelAIReview(for: repository.reviewRoot, pullRequestNumber: request.number, suppressAutomatic: false)
                    }
                    let reviewedHead = aiGenerationSettings.automaticReviewHead(for: request.url)
                    if reviewedHead == head {
                        reviewQueue.pending.removeValue(forKey: key)
                        continue
                    }
                    let initialHead = aiGenerationSettings.initialReviewHead(for: request.url)
                    let cached = cachedAIReview(for: repository.reviewRoot, pullRequestNumber: request.number)
                    let previous = cached.flatMap { $0.requestURL == nil || $0.requestURL == request.url ? $0 : nil }
                    let hasNewCommit = reviewedHead != nil
                        || (initialHead.map { $0 != head } ?? (previous != nil && previous?.head != head))
                    if hasNewCommit {
                        reviewQueue.pending[key] = head
                        if !aiGenerationSettings.hasNotifiedReviewHead(head, for: request.url) {
                            aiGenerationSettings.setNotifiedReviewHead(head, for: request.url)
                            await aiReviewUpdateNotifier(repository.reviewRoot, request, head)
                        }
                        continue
                    }
                    guard reviewQueue.cancelledHeads[request.url] != head,
                          (reviewQueue.retryAfter["\(request.url):\(head)"] ?? .distantPast) <= now,
                          activeAIReviewCount < 2 else { continue }
                    if initialHead == nil { aiGenerationSettings.setInitialReviewHead(head, for: request.url) }
                    startAIReview(.init(
                        pullRequest: request, files: [],
                        customInstructions: aiReviewInstructions(for: repository.reviewRoot),
                        selectedAreas: aiReviewAreas(for: repository.reviewRoot), model: aiReviewModel,
                        reasoningEffort: aiReviewReasoningEffort, service: service,
                        repositoryRoot: repository.reviewRoot
                    ), automatic: true, expectedHead: head)
                }
                reviewQueue.networkFailures.removeValue(forKey: retryKey)
                reviewQueue.retryAfter.removeValue(forKey: retryKey)
            } catch is CancellationError {
                return
            } catch {
                if AIReviewAutomation.isTransientNetworkFailure(error) {
                    let previous = reviewQueue.networkFailures[retryKey] ?? 0
                    let failures = min(previous + 1, 3)
                    reviewQueue.networkFailures[retryKey] = failures
                    reviewQueue.retryAfter[retryKey] = now.addingTimeInterval(failures < 3 ? 60 : 300)
                    // 短暂断网先等下一轮；持续失败只通知一次，完整检查成功后重置。
                    guard failures == 3, previous < 3 else { continue }
                } else {
                    reviewQueue.networkFailures.removeValue(forKey: retryKey)
                    reviewQueue.retryAfter[retryKey] = now.addingTimeInterval(300)
                }
                report(title: String(localized: "自动 AI Review 检查失败"), error: error, repository: repository, context: step)
            }
        }
    }

    /// - Parameter confirmedByUser: 用户在通知里点了「重新审查」——重审本身是
    ///   用户明确发起的，发布策略跟随自动链路的项目开关。
    func startAIReview(
        _ request: AIReviewGenerationRequest,
        automatic: Bool = false,
        expectedHead: String? = nil,
        confirmedByUser: Bool = false
    ) {
        let key = AIReviewJobKey(repository: request.repositoryRoot, pullRequestNumber: request.pullRequest.number)
        let repository = reviewProject(for: request.repositoryRoot)
        let directory = repository?.root ?? request.repositoryRoot
        let forge = repository?.forge
        let expectedOrigin = repository?.origin
        let jobID = UUID()
        let job = AIReviewJob(id: jobID, serviceName: request.service.displayName, head: expectedHead, automatic: automatic, requestURL: request.pullRequest.url)
        reviewQueue.start(job, for: key) { [weak self] in
            guard let self else { return }
            var input = request
            var head = expectedHead
            var step = String(localized: "准备评审")
            @MainActor func validate() async throws {
                try Task.checkCancellation()
                guard reviewQueue.jobs[key]?.id == jobID else { throw CancellationError() }
                if automatic {
                    guard canUseAIGeneration, automaticAIReviewEnabled(for: input.repositoryRoot) else { throw CancellationError() }
                }
                if let repository, let forge {
                    step = String(localized: "校验 PR 状态与提交版本")
                    guard repository.origin == expectedOrigin,
                          allRepositories.contains(where: { $0 === repository }) else { throw CancellationError() }
                    let fresh = try await forge.pullRequest(number: input.pullRequest.number, in: directory)
                    guard fresh.isActive, fresh.url == request.pullRequest.url else { throw CancellationError() }
                    guard try await forge.reviewHead(number: fresh.number, in: directory) == head else {
                        throw ReviewDiscussionError.changedHead
                    }
                    try Task.checkCancellation()
                    guard repository.origin == expectedOrigin, reviewQueue.jobs[key]?.id == jobID else { throw CancellationError() }
                }
            }
            do {
                if let forge {
                    step = String(localized: "读取最新提交")
                    head = try await forge.reviewHead(number: input.pullRequest.number, in: directory)
                    if let expectedHead, head != expectedHead { throw ReviewDiscussionError.changedHead }
                    try Task.checkCancellation()
                    guard reviewQueue.jobs[key]?.id == jobID else { throw CancellationError() }
                    reviewQueue.updateHead(head, for: key, id: jobID)
                    if let head, aiGenerationSettings.initialReviewHead(for: input.pullRequest.url) == nil {
                        aiGenerationSettings.setInitialReviewHead(head, for: input.pullRequest.url)
                    }
                    step = String(localized: "读取 PR 详情")
                    input.pullRequest = try await forge.pullRequest(number: input.pullRequest.number, in: directory)
                    step = String(localized: "读取 PR 差异")
                    input.files = try await forge.pullRequestDiff(number: input.pullRequest.number, in: directory)
                    step = String(localized: "读取评审讨论")
                    input.threads = try await forge.reviewThreads(number: input.pullRequest.number, in: directory)
                } else if automatic { throw ReviewDiscussionError.unavailable }
                // 发布链路的去重与回复匹配只信任当前用户自己的评论——
                // marker 是明文，平台上任何人都能复制伪造；见
                // AIReviewAutomation.contains。只在这次会发布时取一次身份。
                let publishesFindings = (automatic || confirmedByUser)
                    && aiGenerationSettings.automaticReviewPublishEnabled(for: input.repositoryRoot)
                var trustedAuthor: String?
                if publishesFindings, let forge {
                    trustedAuthor = try? await forge.currentUser(in: directory)
                }
                try await validate()
                if automatic, let head,
                   AIReviewAutomation.contains(
                       AIReviewAutomation.marker(head: head, area: "complete"),
                       in: input.threads, trustedAuthor: trustedAuthor
                   ) {
                    aiGenerationSettings.setAutomaticReviewHead(head, for: input.pullRequest.url)
                    return
                }
                let cached = cachedAIReview(for: input.repositoryRoot, pullRequestNumber: input.pullRequest.number)
                let fingerprint = AIReviewCache.diffFingerprint(input.files)
                let result: PullRequestAIReview
                if automatic, let cached, cached.head == head, cached.requestURL == input.pullRequest.url, cached.diffFingerprint == fingerprint {
                    result = cached.review
                } else {
                    input.logContext = .init(trigger: automatic ? "自动" : "手动",
                                             pullRequestNumber: input.pullRequest.number, head: head)
                    step = String(localized: "\(input.service.displayName) · 生成 AI 评审")
                    result = try await aiReviewGenerator(input)
                }
                try await validate()
                saveAIReview(result, diffFingerprint: fingerprint, for: input.repositoryRoot,
                             pullRequestNumber: input.pullRequest.number, head: head, requestURL: input.pullRequest.url)
                // 「这个 head 已完成」的记录时机分两种：
                // - 发布（未开启、或非自动/非确认路径）：保存即完成——不记录的话
                //   60 秒轮询会对同一个 head 无限重复评审。
                // - 发布：全部风险发现发完才记录。部分发布失败时保持未记录，
                //   下一轮轮询用缓存结果重试补发，不会重新生成。
                // 发布与生成分离：只有自动链路（或用户在通知里确认的重审）、且该项目
                // 显式开启了「自动发布」，风险发现才以用户账号发到平台讨论区。
                // 纯手动 Review 一律不自动发布，结果保留在本地，
                // 由详情页的「添加讨论…」逐条发布。
                if publishesFindings, let forge, let head {
                    for assessment in result.discussionFindings {
                        let marker = AIReviewAutomation.marker(head: head, area: AIReviewAutomation.issueKey(assessment))
                        if AIReviewAutomation.contains(marker, in: input.threads, trustedAuthor: trustedAuthor) { continue }
                        try await validate()
                        let body = AIReviewAutomation.body(for: assessment, head: head)
                        if let thread = AIReviewAutomation.existingDiscussion(for: assessment, threads: input.threads, trustedAuthor: trustedAuthor) {
                            step = String(localized: "回复评审讨论 \(thread.id)")
                            try await forge.reply(number: input.pullRequest.number, thread: thread, body: body, in: directory)
                        } else {
                            step = String(localized: "发布评审讨论\(assessment.file.map { " · \($0)" } ?? "")")
                            try await forge.createDiscussion(number: input.pullRequest.number, body: body,
                                location: AIReviewAutomation.location(for: assessment, files: input.files),
                                expectedHead: head, in: directory)
                        }
                    }
                    try await validate()
                    try Task.checkCancellation()
                    aiGenerationSettings.setAutomaticReviewHead(head, for: input.pullRequest.url)
                    reviewQueue.pending.removeValue(forKey: key)
                    noteAIReviewChange()
                } else if let head {
                    aiGenerationSettings.setAutomaticReviewHead(head, for: input.pullRequest.url)
                    reviewQueue.pending.removeValue(forKey: key)
                    noteAIReviewChange()
                }
            } catch is CancellationError {
                // 用户取消、请求结束或设置关闭时静默停止。
            } catch ReviewDiscussionError.changedHead {
                // 下一轮仅提醒新提交，旧版本的结果不能继续发布。
            } catch {
                if reviewQueue.jobs[key]?.id == jobID {
                    if automatic { reviewQueue.retryAfter["\(input.pullRequest.url):\(head ?? "")"] = Date().addingTimeInterval(300) }
                    let source = repository == nil ? String(localized: "\(input.repositoryRoot.lastPathComponent) · 本机 · \(input.repositoryRoot.path) · ") : ""
                    report(title: automatic ? String(localized: "自动 AI Review 失败") : String(localized: "AI Review 失败"), error: error,
                           repository: repository, context: "\(source)PR #\(input.pullRequest.number) · \(step) · \(input.pullRequest.url)")
                }
            }
        }
    }

    func cancelAIReview(for repository: URL, pullRequestNumber: Int, suppressAutomatic: Bool = true) {
        let key = AIReviewJobKey(repository: repository, pullRequestNumber: pullRequestNumber)
        if suppressAutomatic, let job = reviewQueue.jobs[key], job.automatic, let head = job.head {
            reviewQueue.cancelledHeads[job.requestURL] = head
        }
        reviewQueue.cancel(key)
    }
}
