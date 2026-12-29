import Foundation

extension GitClient {
    // MARK: - 变基

    /// 把当前分支重放到 `onto` 上。
    ///
    /// `--autostash` 会在开始前自动把未提交的改动 stash 起来、结束后再还原。
    /// 没有它的话，工作区一脏 git 就直接拒绝，用户得先手工 stash 一次 ——
    /// 而「我改了点东西，顺手同步一下主干」恰恰是最常见的变基场景。
    func rebase(onto: String, autostash: Bool, in directory: URL) async throws {
        var arguments = ["rebase"]
        if autostash { arguments.append("--autostash") }
        arguments.append(onto)
        // 变基要重放提交、可能跑 hook，比普通本地查询慢得多。
        try await run(arguments, in: directory, timeout: ProcessRunner.networkTimeout)
    }

    enum OperationStep: String, Sendable {
        case cont = "--continue"
        case skip = "--skip"
        case abort = "--abort"
    }

    typealias RebaseStep = OperationStep

    /// 多步操作中途的出路：继续 / 跳过 / 中止。合并、变基、拣选、回退共用一套。
    /// 没有它们的话，一旦冲突用户就被卡在半截状态里，只能回终端 —— 那等于功能没做完。
    ///
    /// `--continue` 需要提交信息时会去起编辑器；环境里 `GIT_EDITOR=true` 让它直接接受默认信息。
    func operationStep(_ step: OperationStep, of operation: RepositoryOperation, in directory: URL) async throws {
        guard let command = operation.commandName else {
            throw ArvelloError.operationNotSteppable(operation)
        }
        try await run([command, step.rawValue], in: directory, timeout: ProcessRunner.networkTimeout)
    }

    func rebaseStep(_ step: RebaseStep, in directory: URL) async throws {
        try await operationStep(step, of: .rebase, in: directory)
    }

    /// 变基会重放多少个提交。变基前拿它给用户一个「将要发生什么」的预览。
    func commitCount(from base: String, to head: String = "HEAD", in directory: URL) async -> Int? {
        guard let output = try? await run(
            ["rev-list", "--count", "\(base)..\(head)"], in: directory
        ) else { return nil }
        return Int(output.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// 变基预览：要重放几个提交、落后目标几个提交。
    ///
    /// `target..HEAD` 为 0 只说明「HEAD 没有 target 缺的提交」，此时分支可能在
    /// 目标**之下**（落后）—— 这恰恰是最该变基的场景：纯落后时变基就是一次
    /// 快进，同步主干且不改写任何历史。只看这一个数字会把「落后待快进」
    /// 误判成「已经最新」，还把按钮禁掉。
    struct RebasePreview: Sendable, Equatable {
        var commitsToReplay: Int
        /// HEAD 落后目标的提交数（`HEAD..target`）。
        var commitsBehind: Int

        var isUpToDate: Bool { commitsToReplay == 0 && commitsBehind == 0 }
        /// 没有本地提交、纯粹落后：变基是一次快进。
        var isFastForward: Bool { commitsToReplay == 0 && commitsBehind > 0 }
    }

    /// 目标引用不存在或算不出来时返回 nil。
    func rebasePreview(onto target: String, in directory: URL) async -> RebasePreview? {
        guard await refExists(target, in: directory) else { return nil }
        let (toReplay, behind) = await (
            commitCount(from: target, in: directory),
            commitCount(from: "HEAD", to: target, in: directory)
        )
        guard let toReplay, let behind else { return nil }
        return RebasePreview(commitsToReplay: toReplay, commitsBehind: behind)
    }

    /// 这个引用存不存在。变基目标可能是用户手敲的，先验一下比让 git 报错友好。
    func refExists(_ ref: String, in directory: URL) async -> Bool {
        await succeeds(["rev-parse", "--verify", "--quiet", "\(ref)^{commit}"], in: directory)
    }

    // MARK: - 冲突

    enum ConflictSide: String, Sendable {
        /// 当前侧：HEAD，索引第 2 阶段。合并时是当前分支；**变基时是变基目标**，因为 HEAD 停在那儿。
        case ours
        /// 传入侧：索引第 3 阶段。合并时是被合入的分支；变基时是正在重放的提交。
        case theirs

        var checkoutFlag: String {
            switch self {
            case .ours: "--ours"
            case .theirs: "--theirs"
            }
        }
    }

    /// 整个文件采用一侧。
    ///
    /// 那一侧有内容就检出再 add；那一侧是「删除」就 rm。两种都以「索引里不再有
    /// 未合并条目」结束，也就是 git 眼里的已解决。一侧不存在时 `checkout --ours`
    /// 会报 "does not have our version"，所以必须先看 `kind` 再决定走哪条。
    func resolveConflict(
        path: String,
        taking side: ConflictSide,
        kind: ConflictKind,
        in directory: URL
    ) async throws {
        let sideHasContent = side == .ours ? kind.oursExists : kind.theirsExists
        if sideHasContent {
            try await run(["--literal-pathspecs", "checkout", side.checkoutFlag, "--", path], in: directory)
            try await stage(paths: [path], in: directory)
        } else {
            try await run(["--literal-pathspecs", "rm", "--quiet", "--", path], in: directory)
        }
    }

    /// 把工作区里现在的内容当作解决结果。文件还在就 add，被用户删了就 rm。
    func markConflictResolved(path: String, in directory: URL) async throws {
        let url = directory.appendingPathComponent(path)
        // 存在性语义与本地版一致：不顺着符号链接走到目标（attributesOfItem），
        // 一个指向已删目标的链接会被判成「文件没了」然后被 rm 掉。
        if await fileExists(atPath: url.path) {
            try await stage(paths: [path], in: directory)
        } else {
            try await run(["--literal-pathspecs", "rm", "--quiet", "--", path], in: directory)
        }
    }

    /// 把文件恢复成 git 刚合并完、带冲突标记的样子。用户改乱了想重来时用。
    /// 只对索引里仍未合并的路径有效 —— 一旦 add 过，三个阶段就没了，重来只能中止整个操作。
    /// 注意重建出来的标记标签是固定的 `ours` / `theirs`，不再是分支名。
    func restoreConflictMarkers(path: String, in directory: URL) async throws {
        try await run(["--literal-pathspecs", "checkout", "--merge", "--", path], in: directory)
    }

    /// 冲突两侧各是谁。
    ///
    /// 每种操作把「传入侧」记在不同地方：合并是 `MERGE_HEAD`，变基是 `REBASE_HEAD`
    /// 加 `rebase-merge/` 目录里的 `head-name` / `onto`，拣选和回退各有自己的 `*_HEAD`。
    /// 这里把它们统一翻译成两句人话，供两个按钮旁边显示。
    func conflictContext(
        operation: RepositoryOperation?,
        branch: String?,
        in directory: URL
    ) async -> ConflictContext {
        let current = branch ?? "HEAD"

        switch operation {
        case .merge:
            var incoming = await refName(pointingAt: "MERGE_HEAD", in: directory)
            if incoming == nil { incoming = await commitSummary("MERGE_HEAD", in: directory) }
            return ConflictContext(
                operation: operation,
                oursLabel: String(localized: "\(current)（当前分支）"),
                theirsLabel: String(localized: "\(incoming ?? "MERGE_HEAD")（正在合入）")
            )

        case .rebase:
            let gitDir = try? await gitDirectory(in: directory)
            // 状态文件在远端服务器上时也要读得到 —— 冲突上下文的说明
            // （「来自哪个分支」）不因通道而异。读失败按「不知道」处理。
            func stateFile(_ name: String) async -> String? {
                guard let gitDir else { return nil }
                for stateDirectory in ["rebase-merge", "rebase-apply"] {
                    let url = gitDir.appendingPathComponent(stateDirectory).appendingPathComponent(name)
                    if let data = await readData(atPath: url.path),
                       let text = String(data: data, encoding: .utf8) {
                        return text.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                }
                return nil
            }
            let rebasedBranch = await stateFile("head-name").flatMap { name -> String? in
                let prefix = "refs/heads/"
                let branch = name.hasPrefix(prefix) ? String(name.dropFirst(prefix.count)) : name
                return branch.isEmpty || branch == "detached HEAD" ? nil : branch
            }
            let ontoRef: String?
            if let onto = await stateFile("onto"), !onto.isEmpty {
                ontoRef = await refName(pointingAt: onto, in: directory) ?? String(onto.prefix(7))
            } else {
                ontoRef = nil
            }
            let ontoName = ontoRef ?? String(localized: "变基目标")
            let compactOntoRef = ontoRef.map { ConflictContext.compactRefName($0) }
            let summary = await commitSummary("REBASE_HEAD", in: directory)
            var incoming = String(localized: "正在重放的提交")
            if let summary { incoming += " \(summary)" }
            if let rebasedBranch { incoming += String(localized: "（来自 \(rebasedBranch)）") }
            var oursLegendDetail = String(localized: "HEAD 停在这里")
            if let ontoRef, compactOntoRef != ontoRef {
                oursLegendDetail = "\(ontoRef) · \(oursLegendDetail)"
            }
            return ConflictContext(
                operation: operation,
                oursLabel: String(localized: "\(ontoName)（变基目标，HEAD 停在这里）"),
                theirsLabel: incoming,
                oursTitle: compactOntoRef.map { String(localized: "变基目标（\($0)）") } ?? String(localized: "变基目标"),
                theirsTitle: rebasedBranch.map { String(localized: "本地提交（\(ConflictContext.compactRefName($0))）") } ?? String(localized: "本地提交"),
                oursLegendDetail: oursLegendDetail,
                theirsLegendDetail: summary.map { String(localized: "正在重放 \($0)") } ?? String(localized: "正在重放的本地提交")
            )

        case .cherryPick:
            let summary = await commitSummary("CHERRY_PICK_HEAD", in: directory) ?? ""
            return ConflictContext(
                operation: operation,
                oursLabel: String(localized: "\(current)（当前分支）"),
                theirsLabel: String(localized: "拣选的提交 \(summary)").trimmingCharacters(in: .whitespaces)
            )

        case .revert:
            let summary = await commitSummary("REVERT_HEAD", in: directory) ?? ""
            return ConflictContext(
                operation: operation,
                oursLabel: String(localized: "\(current)（当前分支）"),
                theirsLabel: String(localized: "回退 \(summary) 产生的改动").replacingOccurrences(of: "  ", with: " ")
            )

        case .bisect, nil:
            // 没有操作却有冲突：`git stash pop`、`git checkout -m`、`git apply -3` 之类。
            return ConflictContext(
                operation: operation,
                oursLabel: String(localized: "\(current)（当前分支）"),
                theirsLabel: String(localized: "正在应用的改动（stash 或补丁）")
            )
        }
    }

    /// 指向某个提交的第一个分支名（本地优先，其次远端）。没有就 nil。
    func refName(pointingAt object: String, in directory: URL) async -> String? {
        guard let result = try? await runRaw(
            ["for-each-ref", "--points-at", object, "--format=%(refname:short)", "refs/heads", "refs/remotes"],
            in: directory
        ), result.isSuccess else { return nil }
        return result.stdout
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty }
    }

    /// `abc1234「提交标题」`。标题太长就截断 —— 这是放在按钮旁边的说明，不是提交详情。
    func commitSummary(_ ref: String, in directory: URL) async -> String? {
        guard let result = try? await runRaw(
            ["log", "-1", "--format=%h%x1f%s", ref], in: directory
        ), result.isSuccess else { return nil }
        let parts = result.trimmedStdout.components(separatedBy: "\u{1F}")
        guard let hash = parts.first, !hash.isEmpty else { return nil }
        var subject = parts.count > 1 ? parts[1] : ""
        if subject.count > 40 { subject = String(subject.prefix(40)) + "…" }
        return subject.isEmpty ? hash : String(localized: "\(hash)「\(subject)」")
    }
}

extension GitClient {
    enum ResetMode: String, CaseIterable, Identifiable, Sendable {
        case soft = "--soft"
        case mixed = "--mixed"
        case hard = "--hard"

        var id: String { rawValue }

        var label: String {
            switch self {
            case .soft: String(localized: "软重置（保留暂存区和工作区）")
            case .mixed: String(localized: "混合重置（保留工作区，取消暂存）")
            case .hard: String(localized: "硬重置（丢弃已跟踪文件的所有改动）")
            }
        }
    }

    /// 有些子命令会把空目标当作默认引用，或把以短横线开头的目标当作操作选项。
    func validatedRef(_ value: String) throws -> String {
        let ref = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ref.isEmpty, !ref.hasPrefix("-"), !ref.contains("\0") else {
            throw CommandFailure(executable: transport.label, arguments: [], exitCode: 1,
                                 output: String(localized: "请指定有效的提交、分支或贮藏引用。"))
        }
        return ref
    }

    func cherryPick(revision: String, in directory: URL) async throws {
        try await run(["cherry-pick", validatedRef(revision)], in: directory, timeout: ProcessRunner.networkTimeout)
    }

    func revert(revision: String, in directory: URL) async throws {
        try await run(["revert", "--no-edit", validatedRef(revision)], in: directory, timeout: ProcessRunner.networkTimeout)
    }

    func reset(to revision: String, mode: ResetMode, in directory: URL) async throws {
        try await run(["reset", mode.rawValue, validatedRef(revision)], in: directory, timeout: ProcessRunner.networkTimeout)
    }

    func mergeBranch(_ branch: String, in directory: URL) async throws {
        try await run(["merge", "--no-edit", "--no-progress", validatedRef(branch)],
                      in: directory, timeout: ProcessRunner.networkTimeout)
    }
}
