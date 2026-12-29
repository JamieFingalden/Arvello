import Foundation
import Observation

struct AIReviewJobKey: Hashable {
    var repositoryPath: String
    var pullRequestNumber: Int

    init(repository: URL, pullRequestNumber: Int) {
        repositoryPath = repository.standardizedFileURL.path
        self.pullRequestNumber = pullRequestNumber
    }
}

struct AIReviewJob {
    var id: UUID
    var serviceName: String
    var head: String?
    var automatic: Bool
    var requestURL: String
}

/// 任务和运行状态共用一个入口。同一请求被替换后，旧任务退出时不能清掉新任务。
@MainActor
@Observable
final class AIReviewQueue {
    private(set) var jobs: [AIReviewJobKey: AIReviewJob] = [:]
    var pending: [AIReviewJobKey: String] = [:]
    @ObservationIgnored var retryAfter: [String: Date] = [:]
    @ObservationIgnored var networkFailures: [String: Int] = [:]
    @ObservationIgnored var cancelledHeads: [String: String] = [:]
    @ObservationIgnored private var tasks: [AIReviewJobKey: Task<Void, Never>] = [:]

    func start(_ job: AIReviewJob, for key: AIReviewJobKey,
               operation: @escaping @MainActor () async -> Void) {
        cancel(key)
        pending.removeValue(forKey: key)
        jobs[key] = job
        tasks[key] = Task { [weak self] in
            guard !Task.isCancelled else { return }
            await operation()
            guard let self, jobs[key]?.id == job.id else { return }
            tasks.removeValue(forKey: key)
            jobs.removeValue(forKey: key)
        }
    }

    func updateHead(_ head: String?, for key: AIReviewJobKey, id: UUID) {
        guard jobs[key]?.id == id else { return }
        jobs[key]?.head = head
    }

    func cancel(_ key: AIReviewJobKey) {
        tasks.removeValue(forKey: key)?.cancel()
        jobs.removeValue(forKey: key)
    }
}
