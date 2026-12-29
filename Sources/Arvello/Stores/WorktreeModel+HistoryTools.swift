import Foundation

extension WorktreeModel {
    var canLoadMoreHistory: Bool { !isLoadingHistory && commits.count >= logQuery.limit }

    @discardableResult
    func loadMoreHistory(pageSize: Int? = nil) async -> Bool {
        guard !isLoadingHistory else { return false }
        let previousCount = commits.count
        logQuery.advancePage(by: pageSize)
        // 重新布局完整提交图，沿用历史刷新时的选中项和取消逻辑。
        await reloadHistory()
        return commits.count > previousCount
    }

    func loadBlame(for filePath: String, revision: String? = nil) async throws -> [BlameLine] {
        try await git.blame(path: filePath, revision: revision, in: path)
    }

    func loadReflog(limit: Int = 100) async throws -> [ReflogEntry] {
        try await git.reflog(in: path, limit: limit)
    }

    func exportPatch(forCommit oid: String) async throws -> String {
        try await git.exportCommitPatch(oid: oid, in: path)
    }

    func exportWorktreePatch(staged: Bool) async throws -> String {
        try await git.exportWorktreePatch(staged: staged, in: path)
    }

    func applyExternalPatch(from url: URL, cached: Bool = false, reverse: Bool = false) async throws {
        let patch = try await Self.readPatch(from: url)
        try await git.applyPatch(patch, in: path, cached: cached, reverse: reverse)
        await refreshChanges()
    }

    private nonisolated static func readPatch(from url: URL) async throws -> String {
        let data = try Data(contentsOf: url)
        guard let patch = String(data: data, encoding: .utf8) else {
            throw NSError(domain: "Arvello.Patch", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: String(localized: "补丁文件不是有效的 UTF-8 文本。")])
        }
        guard !patch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw NSError(domain: "Arvello.Patch", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: String(localized: "补丁文件为空。")])
        }
        return patch
    }

    @discardableResult
    func recoverFromReflog(_ entry: ReflogEntry, newBranchName: String) async -> CleanupResult {
        let branchName = newBranchName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !branchName.isEmpty, !branchName.hasPrefix("-") else {
            return .init(name: branchName, success: false, message: String(localized: "分支名不能为空或以短横线开头。"))
        }
        if await git.localBranchExists(branchName, in: path) {
            return .init(name: branchName, success: false, message: String(localized: "本地分支 \(branchName) 已存在。"))
        }
        do {
            try await git.run(["branch", "--no-track", "--", branchName, entry.oid], in: path)
            await refresh()
            return .init(name: branchName, success: true, message: String(localized: "已从 \(entry.shortOID) 恢复本地分支 \(branchName)。"))
        } catch {
            return .init(name: branchName, success: false, message: error.localizedDescription)
        }
    }
}
