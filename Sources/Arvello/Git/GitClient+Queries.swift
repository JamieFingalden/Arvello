import Foundation

extension GitClient {
    // MARK: - 查询

    func worktrees(in directory: URL) async throws -> [Worktree] {
        let output = try await run(["worktree", "list", "--porcelain"], in: directory)
        return WorktreeParser.parse(output)
    }

    func status(in directory: URL) async throws -> WorktreeStatus {
        async let operation = currentOperation(in: directory)
        let arguments = Self.globalArguments + configurationArguments + [
            // `--untracked-files=all` 让 git 列出未跟踪**目录里的每个文件**。
            // 默认的 `normal` 会把整个未跟踪目录折叠成一行（`try/`），
            // 那种条目既没法单独暂存，点开也没有 diff 可看 —— 界面上就是一片空白。
            // 代价是没被 gitignore 挡住的巨型目录（node_modules 之类）会拖慢这条命令，
            // 但那种情况本来就该往 .gitignore 里加一行。
            "status", "--porcelain=v2", "--branch", "--untracked-files=all", "-z"
        ]
        let result = try await transport.runGit(
            arguments,
            worktreePath: directory.path,
            timeout: ProcessRunner.localTimeout,
            standardInput: nil
        )
        try ensureSuccess(result, arguments: arguments)
        var status = StatusParser.parse(result.standardOutput)
        status.operation = try await operation
        return status
    }

    /// 批量过滤通知中的忽略文件；已跟踪文件即使匹配忽略规则也必须刷新。
    func hasUnignoredPaths(_ paths: [String], in directory: URL) async -> Bool {
        guard !paths.isEmpty else { return false }
        if paths.contains(".") || paths.contains(".git") { return true }
        let arguments = Self.globalArguments + configurationArguments + ["check-ignore", "--stdin", "-z"]
        guard let result = try? await transport.runGit(
            arguments, worktreePath: directory.path, timeout: ProcessRunner.localTimeout,
            standardInput: Data((paths.joined(separator: "\0") + "\0").utf8)
        ), result.exitCode == 0 || result.exitCode == 1 else {
            // 无法确定时宁可刷新，不能让界面永久停在旧状态。
            return true
        }
        let ignored = Set(result.standardOutput.split(separator: 0).map { String(decoding: $0, as: UTF8.self) })
        return paths.contains { !ignored.contains($0) }
    }

    func branches(in directory: URL) async throws -> [Branch] {
        let output = try await run(
            ["for-each-ref", "--format=\(RefParser.branchFormat)", "refs/heads"], in: directory
        )
        return RefParser.parseBranches(output)
            .sorted { ($0.lastCommitDate ?? .distantPast) > ($1.lastCommitDate ?? .distantPast) }
    }

    func remoteBranches(in directory: URL) async throws -> [RemoteBranch] {
        let output = try await run(
            ["for-each-ref", "--format=\(RefParser.remoteBranchFormat)", "refs/remotes"],
            in: directory
        )
        return RefParser.parseRemoteBranches(output)
            .sorted { ($0.lastCommitDate ?? .distantPast) > ($1.lastCommitDate ?? .distantPast) }
    }

    private static func isUnbornHistoryError(_ result: CommandResult) -> Bool {
        let stderr = result.stderr
        return stderr.contains("does not have any commits yet")
            || stderr.contains("bad default revision 'HEAD'")
    }

    func log(
        in directory: URL,
        limit: Int = 100,
        skip: Int = 0,
        revision: String? = nil,
        query: LogQuery? = nil,
        remotes: [String] = []
    ) async throws -> [CommitSummary] {
        var arguments = ["log", "--format=\(LogParser.format)"]
        arguments.append("--max-count=\(query?.limit ?? limit)")
        if skip > 0 { arguments.append("--skip=\(skip)") }
        // 拓扑序：把同一条分支的提交聚在一起。默认的时间序会把不同分支的
        // 提交按时间穿插，画出来的道反复横跳，图根本读不懂。
        // git 自己的 `--graph` 也是默认开启它的。
        arguments.append("--topo-order")

        if let query {
            // `--grep` / `--author` 默认按正则解释。用户在搜索框里敲 `foo(bar)`
            // 或者 `C++` 时，正则会把它们理解成完全不同的东西 ——
            // 要么报错，要么静默匹配到别的提交。强制当字面量。
            if !query.text.isEmpty || !query.authors.isEmpty {
                arguments.append("--fixed-strings")
                arguments.append("--regexp-ignore-case")
            }
            if !query.text.isEmpty { arguments.append("--grep=\(query.text)") }
            if !query.codeSearch.isEmpty { arguments.append("-S\(query.codeSearch)") }
            // 只有单个普通路径才能跟踪改名，通配符和路径规则仍交给 Git 匹配。
            if !query.path.isEmpty, !query.path.hasPrefix(":"),
               !query.path.contains(where: { "*?[".contains($0) }) {
                arguments.append("--follow")
            }
            // 多个 `--author` 之间 git 按「或」处理，正好是多选想要的语义。
            for author in query.authors { arguments.append("--author=\(author)") }
            if query.allBranches { arguments.append("--all") }
        }

        if let revision { arguments.append(revision) }

        if let query, !query.path.isEmpty {
            // `--` 之后一律当路径，避免以 `-` 开头或者跟分支重名的路径被误解析。
            arguments.append("--")
            arguments.append(query.path)
        }
        let result = try await runRaw(arguments, in: directory)
        // 空仓库（还没有任何提交）跑 git log 会以非零状态退出。那不是错误，
        // 只是「还没有历史」，返回空数组比抛错更贴合用户预期。
        if !result.isSuccess {
            if Self.isUnbornHistoryError(result) { return [] }
            try ensureSuccess(result, arguments: arguments)
        }
        return LogParser.parse(result.stdout, remotes: remotes)
    }

    func blame(path: String, revision: String? = nil, in directory: URL) async throws -> [BlameLine] {
        var arguments = ["--literal-pathspecs", "blame", "--line-porcelain"]
        if let revision = revision?.trimmingCharacters(in: .whitespacesAndNewlines), !revision.isEmpty {
            guard !revision.hasPrefix("-") else { throw CocoaError(.fileReadCorruptFile) }
            arguments.append(revision)
        }
        arguments.append(contentsOf: ["--", path])
        return Self.parseBlamePorcelain(try await run(arguments, in: directory))
    }

    static func parseBlamePorcelain(_ output: String) -> [BlameLine] {
        var lines: [BlameLine] = []
        var current: BlameLine?
        // 按字节拆分换行，避免 Swift 把 CRLF 合成一个字符。仅元数据去掉末尾的回车。
        for bytes in output.utf8.split(separator: 10) {
            if bytes.first == 9 {
                if var line = current {
                    line.content = String(decoding: bytes.dropFirst(), as: UTF8.self)
                    lines.append(line)
                }
                current = nil
                continue
            }
            let metadata = String(decoding: bytes.dropLast(bytes.last == 13 ? 1 : 0), as: UTF8.self)
            if current == nil {
                let fields = metadata.split(separator: " ")
                guard fields.count == 3 || fields.count == 4,
                      fields[0].allSatisfy(\.isHexDigit), Int(fields[1]) != nil,
                      let number = Int(fields[2]), fields.count == 3 || Int(fields[3]) != nil else { continue }
                current = BlameLine(lineNumber: number, oid: String(fields[0]), authorName: "",
                                    authorEmail: "", authorTime: .distantPast, summary: "", content: "")
                continue
            }
            guard let space = metadata.firstIndex(of: " ") else { continue }
            let key = metadata[..<space]
            let value = metadata[metadata.index(after: space)...]
            switch key {
            case "author": current?.authorName = String(value)
            case "author-mail":
                current?.authorEmail = value.trimmingCharacters(in: CharacterSet(charactersIn: "<>"))
            case "author-time":
                if let seconds = TimeInterval(value) { current?.authorTime = Date(timeIntervalSince1970: seconds) }
            case "summary": current?.summary = String(value)
            default: break
            }
        }
        return lines
    }

    func reflog(in directory: URL, limit: Int = 100) async throws -> [ReflogEntry] {
        let arguments = ["reflog", "-n", "\(max(1, limit))", "--format=%gd%x1f%H%x1f%h%x1f%gs%x1f%s%x1f%an%x1f%at%x1e"]
        let result = try await runRaw(arguments, in: directory)
        if !result.isSuccess {
            if Self.isUnbornHistoryError(result) { return [] }
            try ensureSuccess(result, arguments: arguments)
        }
        return Self.parseReflog(result.stdout)
    }

    static func parseReflog(_ output: String) -> [ReflogEntry] {
        output.split(separator: "\u{1E}").compactMap { record in
            let fields = record.trimmingCharacters(in: .newlines)
                .split(separator: "\u{1F}", omittingEmptySubsequences: false)
            guard fields.count == 7, let seconds = TimeInterval(fields[6]) else { return nil }
            return ReflogEntry(selector: String(fields[0]), oid: String(fields[1]), shortOID: String(fields[2]),
                               action: String(fields[3]), subject: String(fields[4]), authorName: String(fields[5]),
                               date: Date(timeIntervalSince1970: seconds))
        }
    }

    func exportCommitPatch(oid: String, in directory: URL) async throws -> String {
        let trimmed = oid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("-") else { throw CocoaError(.fileReadCorruptFile) }
        return try await run(["format-patch", "-1", "--stdout", trimmed], in: directory)
    }

    func exportWorktreePatch(staged: Bool, in directory: URL) async throws -> String {
        var arguments = ["diff", "--no-color", "--no-ext-diff", "--find-renames"]
        if staged { arguments.append("--cached") }
        return try await run(arguments, in: directory)
    }

    /// 仓库里出现过的提交人，按出现频次排序。用来填筛选下拉框。
    ///
    /// 只扫最近若干条提交而不是整个历史：大仓库全量扫一遍要几秒，
    /// 而筛选框里真正会被选的几乎总是最近活跃的那几个人。
    func authors(in directory: URL, sampling limit: Int = 2000) async -> [CommitAuthor] {
        // `%aN` / `%aE` 会走 .mailmap —— 用户如果配了 mailmap 把多个身份
        // 归并成一个，这里就直接是归并后的结果，不用我们再猜。
        guard let output = try? await run(
            ["log", "--format=%aN\u{1F}%aE", "--max-count=\(limit)", "--all"], in: directory
        ) else { return [] }

        var counts: [CommitAuthor: Int] = [:]
        for line in output.components(separatedBy: "\n") {
            let fields = line.components(separatedBy: "\u{1F}")
            guard fields.count >= 2 else { continue }
            let name = fields[0].trimmingCharacters(in: .whitespaces)
            let email = fields[1].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty || !email.isEmpty else { continue }
            let key = CommitAuthor(name: name, email: email, count: 0)
            counts[key, default: 0] += 1
        }

        return counts
            .map { CommitAuthor(name: $0.key.name, email: $0.key.email, count: $0.value) }
            .sorted {
                $0.count != $1.count ? $0.count > $1.count
                    : $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
    }

    /// 工作区 diff（未暂存的改动）。传 `staged: true` 拿暂存区 diff。
    func diff(in directory: URL, paths: [String] = [], staged: Bool) async throws -> [FileDiff] {
        var arguments = ["--literal-pathspecs", "diff", "--no-color", "--no-ext-diff", "--find-renames"]
        if staged { arguments.append("--cached") }
        if !paths.isEmpty {
            arguments.append("--")
            arguments.append(contentsOf: paths)
        }
        let output = try await run(arguments, in: directory)
        return DiffParser.parse(output)
    }

    /// 未跟踪文件没有 diff 可言（git 不认识它）。这里手工造一个「全是新增行」的
    /// FileDiff，让界面上未跟踪文件和已跟踪文件的预览体验一致。
    func untrackedFileDiff(in directory: URL, path: String) async -> FileDiff? {
        let fileURL = directory.appendingPathComponent(path)

        // 目录进不了 diff。正常情况下 `--untracked-files=all` 已经把未跟踪目录
        // 展开成具体文件了，走到这里的只剩子模块、符号链接这类特殊条目 ——
        // 给个二进制标记，界面会显示「无法按行比较」，总好过一片空白。
        // 存在性检查走传输层：远程仓库的未跟踪文件同样要能预览。
        let exists = await fileExists(atPath: fileURL.path)
        guard exists else { return nil }
        if await directoryExists(atPath: fileURL.path) {
            return FileDiff(oldPath: nil, newPath: path, hunks: [], isBinary: true,
                            isNewFile: true, isDeletedFile: false, isRename: false,
                            isModeChangeOnly: false, oldMode: nil, newMode: nil)
        }

        guard let data = await readData(atPath: fileURL.path) else { return nil }

        // 判定二进制：前 8000 字节里出现 NUL 就当二进制处理 —— 这也是 git 自己的启发式。
        let sample = data.prefix(8000)
        if sample.contains(0) {
            return FileDiff(oldPath: nil, newPath: path, hunks: [], isBinary: true,
                            isNewFile: true, isDeletedFile: false, isRename: false,
                            isModeChangeOnly: false, oldMode: nil, newMode: nil)
        }

        let content = CommandResult.decode(data)
        var lines = content.components(separatedBy: "\n")
        // 文件以换行结尾时会切出一个末尾空串，那不是真的一行。
        if lines.last == "" { lines.removeLast() }

        let diffLines = lines.enumerated().map { index, text in
            DiffLine(id: index + 1, kind: .addition, text: text, oldNumber: nil, newNumber: index + 1)
        }
        let hunk = DiffHunk(
            id: 1,
            header: "@@ -0,0 +1,\(diffLines.count) @@",
            oldStart: 0, oldCount: 0, newStart: 1, newCount: diffLines.count,
            lines: diffLines
        )
        return FileDiff(oldPath: nil, newPath: path, hunks: diffLines.isEmpty ? [] : [hunk],
                        isBinary: false, isNewFile: true, isDeletedFile: false, isRename: false,
                        isModeChangeOnly: false, oldMode: nil, newMode: nil)
    }

    func commitDiff(in directory: URL, oid: String) async throws -> [FileDiff] {
        // 合并提交用 `-m` 展开成「相对每个父提交」的 diff，不然 git 默认什么都不输出。
        let output = try await run(
            ["show", "--no-color", "--no-ext-diff", "--find-renames", "--format=", "-m", "--first-parent", oid],
            in: directory
        )
        return DiffParser.parse(output)
    }

    // MARK: - AI 提交信息上下文

    /// 这里只读取索引，不能退回普通 `git diff`：未暂存内容不在用户授权的发送边界内。
    func stagedDiffText(in directory: URL) async throws -> String {
        try await run(["diff", "--cached", "--no-color", "--no-ext-diff", "--find-renames"], in: directory)
    }

    func stagedDiffStat(in directory: URL) async throws -> String {
        try await run(["diff", "--cached", "--stat", "--no-color", "--no-ext-diff", "--find-renames"], in: directory)
    }

    /// 只拿标题；合并提交由提示词构造器再统一过滤，避免其他调用点忘记这条风格规则。
    func recentCommitSubjects(in directory: URL, limit: Int) async throws -> [String] {
        let result = try await runRaw(
            ["log", "--max-count=\(limit)", "--format=%s", "--no-merges"],
            in: directory
        )
        guard result.isSuccess else { return [] }
        return result.stdout
            .components(separatedBy: "\n")
            .filter { !$0.isEmpty }
    }

    /// PR 目标写的是短分支名。只在本地分支和 origin 跟踪分支里解析，避免把用户输入
    /// 当成任意 revision 表达式，也不会因为工作区里还有改动就把它们带进 PR 上下文。
    func resolveBaseCommit(_ branch: String, in directory: URL) async -> String? {
        let name = branch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        let candidates = ["refs/heads/\(name)", "refs/remotes/origin/\(name)"]
        for candidate in candidates {
            guard let result = try? await runRaw(
                ["rev-parse", "--verify", "--end-of-options", "\(candidate)^{commit}"],
                in: directory
            ), result.isSuccess else { continue }
            let oid = result.trimmedStdout
            if !oid.isEmpty { return oid }
        }
        return nil
    }

    func committedDiff(from baseOID: String, in directory: URL) async throws -> String {
        try await run(
            ["diff", "--no-color", "--no-ext-diff", "--find-renames", "\(baseOID)...HEAD"],
            in: directory
        )
    }

    func committedDiffStat(from baseOID: String, in directory: URL) async throws -> String {
        try await run(
            ["diff", "--stat", "--no-color", "--no-ext-diff", "--find-renames", "\(baseOID)...HEAD"],
            in: directory
        )
    }

    func commitSubjects(from baseOID: String, in directory: URL) async throws -> [String] {
        let output = try await run(
            ["log", "--max-count=50", "--format=%s", "--no-merges", "\(baseOID)..HEAD"],
            in: directory
        )
        return output.components(separatedBy: "\n").filter { !$0.isEmpty }
    }

    /// 检查工作树是不是正处在某个多步操作中间。
    ///
    /// 靠 git 目录里的哨兵文件判断 —— 这是 git 自己在 shell 提示符脚本里用的办法，
    /// 没有别的命令能直接问出来。注意工作树的 git 目录是 `<repo>/.git/worktrees/<name>`，
    /// 不是主仓库的 `.git`，所以必须现问一次。存在性检查走传输层，
    /// 远程工作树同样能识别出「变基中 / 合并中」。
    func currentOperation(in directory: URL) async throws -> RepositoryOperation? {
        let gitDir = try await gitDirectory(in: directory)
        // 变基期间也可能存在 MERGE_HEAD，所以检测顺序决定界面上提供的操作。
        let markers: [(String, RepositoryOperation)] = [
            ("rebase-merge", .rebase), ("rebase-apply", .rebase),
            ("CHERRY_PICK_HEAD", .cherryPick), ("REVERT_HEAD", .revert),
            ("MERGE_HEAD", .merge), ("BISECT_LOG", .bisect)
        ]
        let paths = markers.map { gitDir.appendingPathComponent($0.0).path }
        let found = try await transport.existingPaths(paths)
        return markers.indices.first { found.contains(paths[$0]) }.map { markers[$0].1 }
    }

    /// 这个工作树自己的 git 目录。主工作树是 `<repo>/.git`，
    /// 其他工作树是 `<repo>/.git/worktrees/<name>` —— 操作状态文件都在这里。
    func gitDirectory(in directory: URL) async throws -> URL {
        let path = try await run(
            ["rev-parse", "--path-format=absolute", "--git-dir"], in: directory
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        return URL(fileURLWithPath: path)
    }

    /// 仓库配置的所有远端。多远端的仓库推送时要让用户选推到哪个。
    func remotes(in directory: URL) async throws -> [NamedRemote] {
        let output = try await run(["remote", "-v"], in: directory)
        return RemoteListParser.parse(output)
    }

    /// 远端 `origin` 的 URL，用来判断这个仓库有没有 GitHub 远端。
    func remoteURL(in directory: URL, remote: String = "origin") async -> String? {
        let result = try? await runRaw(["remote", "get-url", remote], in: directory)
        guard let result, result.isSuccess else { return nil }
        let url = result.trimmedStdout
        return url.isEmpty ? nil : url
    }

    /// 直接查询服务器，不能用可能尚未修剪的本地远端跟踪引用判断分支是否存在。
    func remoteBranchOID(_ branch: String, remote: String = "origin", in directory: URL) async throws -> String? {
        let ref = "refs/heads/\(branch)"
        let arguments = ["ls-remote", "--exit-code", "--heads", remote, ref]
        let result = try await runRaw(arguments, in: directory, timeout: ProcessRunner.networkTimeout)
        if result.exitCode == 2 { return nil }
        try ensureSuccess(result, arguments: arguments)
        return result.stdout.split(separator: "\n").compactMap { line -> String? in
            let fields = line.split(separator: "\t")
            guard fields.count == 2, fields[1] == ref else { return nil }
            return String(fields[0])
        }.first
    }

    /// 远端的默认分支（`origin/HEAD` 指向谁）。新建分支时拿它当默认起点。
    func defaultBranch(in directory: URL, knownRefs: Set<String>? = nil) async -> String? {
        if let result = try? await runRaw(["symbolic-ref", "--short", "refs/remotes/origin/HEAD"], in: directory),
           result.isSuccess {
            let value = result.trimmedStdout
            if !value.isEmpty { return RefParser.stripRemotePrefix(value) }
        }
        // origin/HEAD 没设（克隆方式或 git 版本导致）时的兜底：挑一个常见名字。
        for candidate in ["main", "master", "develop"] {
            if let knownRefs {
                if knownRefs.contains("refs/heads/\(candidate)") || knownRefs.contains("refs/remotes/origin/\(candidate)") {
                    return candidate
                }
                continue
            }
            if await succeeds(["show-ref", "--verify", "--quiet", "refs/heads/\(candidate)"], in: directory) {
                return candidate
            }
            if await succeeds(["show-ref", "--verify", "--quiet", "refs/remotes/origin/\(candidate)"], in: directory) {
                return candidate
            }
        }
        return nil
    }
}
