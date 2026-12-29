import Foundation

extension GitClient {
    // MARK: - 工作树管理

    enum WorktreeSource: Sendable {
        /// 检出一个已存在的本地分支。
        case existingBranch(String)
        /// 新建分支，从 startPoint 开始（nil 表示当前 HEAD）。
        case newBranch(name: String, startPoint: String?)
        /// 游离 HEAD，直接指向某个提交 / 标签。
        case detached(String)
    }

    func addWorktree(at path: URL, source: WorktreeSource, in directory: URL) async throws {
        var arguments = ["worktree", "add"]
        switch source {
        case .existingBranch(let branch):
            arguments.append(contentsOf: [path.path, branch])
        case .newBranch(let name, let startPoint):
            arguments.append(contentsOf: ["-b", name, path.path])
            if let startPoint { arguments.append(startPoint) }
        case .detached(let commit):
            arguments.append(contentsOf: ["--detach", path.path, commit])
        }
        try await run(arguments, in: directory)
    }

    func removeWorktree(at path: URL, force: Bool, in directory: URL) async throws {
        var arguments = ["worktree", "remove"]
        if force { arguments.append("--force") }
        arguments.append(path.path)
        try await run(arguments, in: directory)
    }

    func pruneWorktrees(in directory: URL) async throws {
        try await run(["worktree", "prune"], in: directory)
    }

    func lockWorktree(at path: URL, reason: String?, in directory: URL) async throws {
        var arguments = ["worktree", "lock"]
        if let reason, !reason.isEmpty { arguments.append(contentsOf: ["--reason", reason]) }
        arguments.append(path.path)
        try await run(arguments, in: directory)
    }

    func unlockWorktree(at path: URL, in directory: URL) async throws {
        try await run(["worktree", "unlock", path.path], in: directory)
    }

    func moveWorktree(from source: URL, to destination: URL, in directory: URL) async throws {
        try await run(["worktree", "move", source.path, destination.path], in: directory)
    }

    // MARK: - 分支

    func switchBranch(_ name: String, in directory: URL) async throws {
        try await run(["switch", "--", validatedRef(name)], in: directory)
    }

    func renameBranch(from oldName: String, to newName: String, in directory: URL) async throws {
        try await run(["branch", "-m", "--", validatedRef(oldName), validatedRef(newName)], in: directory)
    }

    func deleteBranchForce(_ name: String, in directory: URL) async throws {
        try await run(["branch", "-D", "--", validatedRef(name)], in: directory)
    }

    /// 设置本地分支跟踪的上游。
    func setUpstream(_ upstream: String, for branch: String, in directory: URL) async throws {
        try await run(["branch", "--set-upstream-to=\(upstream)", "--", branch], in: directory)
    }

    /// 取消本地分支的上游跟踪。
    func unsetUpstream(for branch: String, in directory: URL) async throws {
        try await run(["branch", "--unset-upstream", "--", branch], in: directory)
    }

    /// 把某个远端分支抓到本地并建立跟踪关系。给「从 PR 建工作树」用。
    func fetchRefspec(_ refspec: String, remote: String = "origin", in directory: URL) async throws {
        try await run(["fetch", remote, refspec], in: directory, timeout: ProcessRunner.networkTimeout)
    }

    func localBranchExists(_ name: String, in directory: URL) async -> Bool {
        await succeeds(["show-ref", "--verify", "--quiet", "refs/heads/\(name)"], in: directory)
    }

    // MARK: - 标签

    /// 标签名是否已被占用。建标签的弹窗在输入框旁边提示重名用 ——
    /// 让用户当场改名字，比提交时收到一句 "tag 'v1.0' already exists" 友好得多。
    func tagExists(_ name: String, in directory: URL) async -> Bool {
        await succeeds(["show-ref", "--verify", "--quiet", "refs/tags/\(name)"], in: directory)
    }

    /// 仓库里全部本地标签名。建标签弹窗用它推下一个版本号候选
    /// （见 `VersionTag`），只需要名字，不需要它们指向哪。
    func tags(in directory: URL) async -> [String] {
        guard let output = try? await run(["tag", "--list"], in: directory) else { return [] }
        return output
            .split(separator: "\n")
            .map { String($0).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// 在某个提交上打标签。`message` 非空时建附注标签（annotated）—— 它是独立
    /// 对象，能带说明、能被签名，发布版本用的都该是它；空串建轻量标签，只是个指针。
    /// 附注标签的 message 不能为空（否则 git 会去起交互式编辑器），由调用方保证。
    func createTag(_ name: String, message: String, at revision: String, in directory: URL) async throws {
        var arguments = ["tag"]
        if !message.isEmpty { arguments.append(contentsOf: ["--annotate", "--message", message]) }
        // `--` 之后一律当名字 / 提交解释。git 本身也禁止 `-` 开头的 refname，
        // 双保险，怪名字只会得到一句「不是合法标签名」，不会被当成选项。
        arguments.append(contentsOf: ["--", name, revision])
        try await run(arguments, in: directory)
    }

    /// 推送单个标签。标签没有「上游」一说，推送必须显式给远端。
    /// 注意 `git push` 不支持 `--` 分隔符（会被当成 refspec），不能加。
    func pushTag(_ name: String, to remote: String, in directory: URL) async throws {
        try await run(["push", remote, name], in: directory, timeout: ProcessRunner.networkTimeout)
    }

    /// 删除本地标签。远端上的同名标签不受影响 —— 那需要显式的推送删除，
    /// 风险高一个量级，不放进右键菜单里。
    func deleteTag(_ name: String, in directory: URL) async throws {
        try await run(["tag", "--delete", "--", name], in: directory)
    }
}
