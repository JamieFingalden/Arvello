import Foundation

extension GitClient {
    // MARK: - 暂存与提交

    func stage(paths: [String], in directory: URL) async throws {
        guard !paths.isEmpty else { return }
        // 状态列表里的路径是具体文件名，不能让通配符或 pathspec magic 匹配其他文件。
        try await run(["--literal-pathspecs", "add", "--"] + paths, in: directory)
    }

    func stageAll(in directory: URL) async throws {
        try await run(["add", "--all"], in: directory)
    }

    func unstage(paths: [String], in directory: URL) async throws {
        guard !paths.isEmpty else { return }
        // 不显式传 HEAD：首次提交前 reset 会以空树为基准，只清索引、保留工作区。
        try await run(["--literal-pathspecs", "reset", "--quiet", "--"] + paths, in: directory)
    }

    /// 丢弃工作区改动。未跟踪的文件要单独删，`restore` 管不着它们。
    func discard(paths: [String], untracked: [String], in directory: URL) async throws {
        if !paths.isEmpty {
            try await run(["--literal-pathspecs", "restore", "--worktree", "--"] + paths, in: directory)
        }
        guard !untracked.isEmpty else { return }
        if transport is LocalTransport {
            _ = try Self.trashLocalPaths(untracked, in: directory)
        } else {
            try await run(["--literal-pathspecs", "clean", "-fd", "--"] + untracked, in: directory)
        }
    }

    static func trashLocalPaths(_ paths: [String], in directory: URL) throws -> [URL] {
        let manager = FileManager.default
        let root = directory.resolvingSymlinksInPath()
        // 先校验整批路径。逐级检查父目录，不沿符号链接走到工作树外，末级链接只移走链接本身。
        let targets = try paths.compactMap { path -> URL? in
            let components = path.split(separator: "/").filter { $0 != "." }
            let invalid = CommandFailure(executable: String(localized: "废纸篓"), arguments: [], exitCode: 1,
                                         output: String(localized: "无法移入废纸篓，工作树内的相对路径无效：\(path)"))
            guard !path.hasPrefix("/"), !path.contains("\0"), !components.isEmpty,
                  !components.contains(".."), !components.contains(where: { $0.lowercased() == ".git" })
            else { throw invalid }
            var target = root
            for (offset, component) in components.enumerated() {
                target.appendPathComponent(String(component), isDirectory: false)
                do {
                    let attributes = try manager.attributesOfItem(atPath: target.path)
                    if offset < components.count - 1, attributes[.type] as? FileAttributeType != .typeDirectory {
                        throw invalid
                    }
                } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                    return nil
                }
            }
            return target
        }
        var trashed: [URL] = []
        for target in targets {
            var destination: NSURL?
            try manager.trashItem(at: target, resultingItemURL: &destination)
            if let destination { trashed.append(destination as URL) }
        }
        return trashed
    }

    /// 把一个补丁应用到索引或工作区。分行暂存 / 取消暂存 / 丢弃都走这里。
    ///
    /// 补丁从 stdin 喂进去，不落临时文件 —— 少一处需要清理的东西，
    /// 也避免临时文件路径里有中文或空格时的各种转义问题。
    /// 远程通道下 stdin 由 ssh 原样转发，行为一致。
    func applyPatch(
        _ patch: String,
        in directory: URL,
        cached: Bool,
        reverse: Bool
    ) async throws {
        var arguments = ["apply"]
        if cached { arguments.append("--cached") }
        if reverse { arguments.append("--reverse") }
        // 空白字符问题不该在这里报警：补丁是我们从 git 自己的 diff 里裁出来的，
        // 原样是什么就是什么，跑出一堆 warning 只会淹没真正的错误。
        arguments.append("--whitespace=nowarn")

        let full = Self.globalArguments + configurationArguments + arguments
        let result = try await runRaw(arguments, in: directory, standardInput: Data(patch.utf8))
        try ensureSuccess(result, arguments: full)
    }

    func commit(message: String, amend: Bool = false, in directory: URL) async throws {
        var arguments = ["commit", "--message", message]
        if amend { arguments.append("--amend") }
        try await run(arguments, in: directory)
    }

    // MARK: - 同步
    //
    // 这一组都要走网络，超时给得比本地查询宽松得多：慢的远端、大的仓库，
    // 几十秒是正常的，按本地查询的 30 秒来卡会误伤。

    func fetch(in directory: URL, prune: Bool = true) async throws {
        var arguments = ["fetch", "--all"]
        // 顺手清掉远端已删除的分支引用。不清的话「上游已消失」永远检测不出来，
        // PR 合并后留下的本地分支就一直显示成正常状态。
        if prune { arguments.append("--prune") }
        try await run(arguments, in: directory, timeout: ProcessRunner.networkTimeout)
    }

    /// `remote` / `branch` 都为 nil 时是裸 `git pull`，按分支自己的上游拉。
    /// 指定远端时不依赖上游配置 —— 没推过途的分支也能从任意远端拉。
    /// 注意带上 branch：`git pull <remote>` 不带 refspec 时会拉远端的 HEAD，
    /// 通常不是想要的分支。
    func pull(in directory: URL, remote: String? = nil, branch: String? = nil) async throws {
        // `--rebase`：分叉时把本地提交重放到远端最新之上，绝不产生
        // "Merge branch 'main' of ..." 合并提交。冲突会停在变基中间，
        // 由界面的冲突面板接手，跟显式变基是同一条路。
        // `--autostash`：工作区有未提交改动时先自动存起来，变基完再恢复，
        // 不然裸 pull --rebase 会直接拒绝执行。
        var arguments = ["pull", "--rebase", "--autostash"]
        if let remote { arguments.append(remote) }
        if let branch { arguments.append(branch) }
        try await run(arguments, in: directory, timeout: ProcessRunner.networkTimeout)
    }

    /// 推送。
    ///
    /// `remote` 为 nil 时跑裸 `git push`，由分支自己配置的上游决定推去哪 ——
    /// 这跟用户在终端里敲 `git push` 的行为完全一致，不会有意外。
    /// 指定了 remote 就显式推到那个远端；指定 destinationBranch 时用完整引用锁定目标分支。
    @discardableResult
    func push(
        in directory: URL,
        remote: String?,
        branch: String?,
        destinationBranch: String? = nil,
        setUpstream: Bool,
        forceWithLease: Bool = false
    ) async throws -> String {
        var arguments = Self.pushArguments(
            remote: remote,
            branch: branch,
            destinationBranch: destinationBranch,
            setUpstream: setUpstream,
            forceWithLease: forceWithLease
        )
        arguments.insert("--porcelain", at: 1)
        let result = try await runRaw(
            arguments,
            in: directory,
            timeout: ProcessRunner.networkTimeout
        )
        // porcelain 将分支被拒绝的原因写到 stdout，连同 stderr 一起保留。
        try ensureSuccess(result, arguments: arguments, includeStdout: true)
        return result.stdout
    }

    /// 推送后读取实际更新的跟踪引用，不能用推送前的 HEAD 快照代表结果。
    func pushedTrackingCommit(
        from output: String,
        for branch: String,
        remote: String?,
        in directory: URL
    ) async -> (branch: String, sha: String, target: String)? {
        let lines = output.components(separatedBy: .newlines)
        let targets = lines.filter { $0.hasPrefix("To ") }
        // 多推送地址或没有推当前分支时不猜测；porcelain 结果才是实际更新的引用。
        guard targets.count == 1 else { return nil }
        let refs = lines.compactMap { line -> String? in
            let fields = line.components(separatedBy: "\t")
            guard fields.count >= 2, fields[0] != "!", fields[0] != "-" else { return nil }
            let pair = fields[1].components(separatedBy: ":")
            guard pair.count == 2, pair[0] == "refs/heads/\(branch)",
                  pair[1].hasPrefix("refs/heads/") else { return nil }
            return String(pair[1].dropFirst("refs/heads/".count))
        }
        guard refs.count == 1 else { return nil }
        let destination = refs[0]
        let resolvedRemote: String
        if let remote {
            resolvedRemote = remote
        } else {
            guard let name = try? await run(
                ["for-each-ref", "--format=%(push:remotename)", "refs/heads/\(branch)"], in: directory
            ).trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return nil }
            resolvedRemote = name
        }
        // ponytail: 只监控标准 fetch 映射；自定义引用映射需解析 refspec 后再读对应跟踪引用。
        let prefix = "refs/remotes/\(resolvedRemote)/"
        guard let fetch = try? await run(["config", "--get-all", "remote.\(resolvedRemote).fetch"], in: directory)
            .trimmingCharacters(in: .whitespacesAndNewlines),
              fetch == "+refs/heads/*:\(prefix)*" || fetch == "refs/heads/*:\(prefix)*",
              let sha = try? await run(["rev-parse", "--verify", "\(prefix)\(destination)^{commit}"], in: directory)
                .trimmingCharacters(in: .whitespacesAndNewlines), !sha.isEmpty else { return nil }
        return (destination, sha, String(targets[0].dropFirst(3)))
    }

    /// 在指定工作树里开始一次普通合并。服务端拒绝自动合并、需要本地
    /// 解决时用它。冲突时 git 以非零退出，`run` 会抛错 —— 调用方随后用
    /// `currentOperation` 确认是否进入「合并中」，是则走既有的继续/中止流程。
    func startMerge(message: String, of revision: String, in directory: URL) async throws {
        try await run(
            ["merge", "--no-edit", "--no-progress", "-m", message, revision],
            in: directory,
            timeout: ProcessRunner.networkTimeout
        )
    }

    static func pushArguments(
        remote: String?,
        branch: String?,
        destinationBranch: String? = nil,
        setUpstream: Bool,
        forceWithLease: Bool
    ) -> [String] {
        var arguments = ["push"]
        if forceWithLease { arguments.append("--force-with-lease") }
        if setUpstream { arguments.append("--set-upstream") }
        if let remote {
            arguments.append(remote)
            // 显式指定远端时必须连分支一起给：只给远端的话，git 会按
            // `push.default` 配置决定推哪些分支，有些配置下会一次推一堆。
            if let branch, let destinationBranch {
                arguments.append("refs/heads/\(branch):refs/heads/\(destinationBranch)")
            } else if let branch {
                arguments.append(branch)
            }
        }
        return arguments
    }

    /// 删除远端上的分支。破坏性、直接作用于远端仓库，影响所有协作者 ——
    /// 调用方必须先经用户确认。
    func deleteRemoteBranch(_ branch: String, on remote: String, in directory: URL) async throws {
        try await run(
            Self.remoteBranchDeleteArguments(remote: remote, branch: branch),
            in: directory,
            timeout: ProcessRunner.networkTimeout
        )
    }

    static func remoteBranchDeleteArguments(remote: String, branch: String) -> [String] {
        ["push", remote, "--delete", branch]
    }

    /// 上游是否正好指向本地 HEAD 改写前的位置。
    ///
    /// 普通 amend 后 `HEAD@{1}` 是远端已有的旧提交、`HEAD` 是新提交。
    /// 这个判断不依赖 reflog 的英文动作文本，并且比看到 non-fast-forward
    /// 就建议强推安全得多：远端单纯领先时不会命中。
    func upstreamMatchesPreviousHead(in directory: URL) async -> Bool {
        async let upstream = try? run(["rev-parse", "--verify", "@{upstream}"], in: directory)
        async let previousHead = try? run(["rev-parse", "--verify", "HEAD@{1}"], in: directory)
        let (upstreamOID, previousOID) = await (upstream, previousHead)
        guard let upstreamOID, let previousOID else { return false }
        return upstreamOID.trimmingCharacters(in: .whitespacesAndNewlines)
            == previousOID.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
