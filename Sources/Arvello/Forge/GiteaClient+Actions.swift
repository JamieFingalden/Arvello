import Foundation

extension GiteaClient {
    // Forgejo 与 Gitea 使用不同的运行记录字段和状态词表。
    private struct Action: Decodable {
        let id: Int
        let status: String
        let conclusion: String?
        let head_branch, prettyref, head_sha, commit_sha: String?
        let display_title, title, name, event, html_url: String?
        let created_at, updated_at, created, updated: Date?

        var result: CIStatus {
            if status == "failure" { return .failed }
            if status == "completed" || status == "in_progress" {
                return .github(status: status, conclusion: conclusion)
            }
            return .gitlab(status)
        }
    }

    func pipelines(in directory: URL, limit: Int) async throws -> [CIPipeline] {
        struct Runs: Decodable { let workflow_runs: [Action] }
        let runs: Runs = try await Self.decode(request(["actions", "runs"], query: [
            .init(name: "limit", value: String(limit))
        ]))
        return runs.workflow_runs.prefix(max(0, limit)).map {
            CIPipeline(id: $0.id, status: $0.result, ref: $0.head_branch ?? $0.prettyref ?? "",
                       sha: $0.head_sha ?? $0.commit_sha ?? "", title: $0.display_title ?? $0.title,
                       trigger: $0.event, createdAt: $0.created_at ?? $0.created, duration: nil,
                       webURL: $0.html_url, updatedAt: $0.updated_at ?? $0.updated)
        }
    }

    func jobs(pipelineID: Int, in directory: URL) async throws -> [CIJob] {
        struct Jobs: Decodable { let jobs: [Action] }
        let response: Jobs = try await Self.decode(request(["actions", "runs", String(pipelineID), "jobs"]))
        return response.jobs.map {
            CIJob(id: $0.id, name: $0.name ?? String($0.id), stage: nil, status: $0.result,
                  duration: nil, queuedDuration: nil, allowFailure: false, webURL: $0.html_url)
        }
    }

    func jobLog(jobID: Int, in directory: URL) async throws -> String {
        let data = try await request(["actions", "jobs", String(jobID), "logs"])
        guard let log = String(data: data, encoding: .utf8) else { throw GiteaClientError.unsupported }
        return log
    }

    func retryJob(jobID: Int, in directory: URL) async throws { throw GiteaClientError.unsupported }
    func cancelJob(jobID: Int, in directory: URL) async throws { throw GiteaClientError.unsupported }
    func runManualJob(jobID: Int, in directory: URL) async throws { throw GiteaClientError.unsupported }
    func retryPipeline(id: Int, in directory: URL) async throws { throw GiteaClientError.unsupported }
    func cancelPipeline(id: Int, in directory: URL) async throws { throw GiteaClientError.unsupported }
    func workflows(in directory: URL) async throws -> [CIWorkflow] { throw GiteaClientError.unsupported }
    func runPipeline(ref: String, workflow: Int?, inputs: [String: String], in directory: URL) async throws {
        throw GiteaClientError.unsupported
    }
}
