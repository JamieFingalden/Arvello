import CryptoKit
import Foundation

extension AppModel {
    /// 本机副本优先，未配置平台的独立仓库按自身身份保留。
    var platformProjects: [RepositoryModel] {
        var seen = Set<String>()
        return allRepositories.filter { seen.insert($0.platformKey ?? $0.id.identityKey).inserted }
    }

    func claimPipelineNotification(_ pipeline: CIPipeline, in repository: RepositoryModel) -> Bool {
        let key = "\(repository.platformKey ?? repository.id.identityKey):\(pipeline.id):\(pipeline.sha):\(pipeline.status.rawValue)"
        guard !pipelineNotifications.contains(key) else { return false }
        pipelineNotifications.append(key)
        if pipelineNotifications.count > 100 { pipelineNotifications.removeFirst() }
        return true
    }

    func reviewProject(for identity: URL) -> RepositoryModel? {
        platformProjects.first { $0.reviewRoot.path == identity.path }
    }
}

extension RepositoryModel {
    /// 缓存与通知仍兼容已有本机路径。纯远程项目为设置生成独立的键，不用它读写文件。
    var reviewRoot: URL {
        if let local = platformCopies.first(where: { !$0.isRemote }) { return local.root }
        let key = platformKey ?? id.identityKey
        let digest = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return URL(fileURLWithPath: AIReviewGenerationRequest.remotePrefix + digest).appendingPathComponent(origin?.name ?? name)
    }

    var locationLabel: String { server?.displayName ?? String(localized: "本机") }
    var displayNameWithLocation: String { isRemote ? "\(name) · \(locationLabel)" : name }

    func dailyIdentity() async throws -> String {
        try await DailyActivityService.repositoryIdentity(git: git, root: root, location: location)
    }
}

extension AIReviewGenerationRequest {
    // 远程评审缓存和仓库设置以此路径为键，保留旧版标识。
    static let remotePrefix = "/.grove-remote-review/"

    /// 纯远程评审只使用平台返回的差异和讨论，避免本机恰好存在同名路径时读到别的项目。
    func generateReview() async throws -> PullRequestAIReview {
        let remote = repositoryRoot.path.hasPrefix(Self.remotePrefix)
        let directory = remote ? FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) : repositoryRoot
        if remote { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false) }
        defer { if remote { try? FileManager.default.removeItem(at: directory) } }
        return try await CodexPullRequestReviewGenerator.generate(
            pullRequest: pullRequest, files: files, customInstructions: customInstructions,
            selectedAreas: selectedAreas, model: model, reasoningEffort: reasoningEffort,
            service: service, threads: threads, context: logContext, in: directory
        )
    }
}
