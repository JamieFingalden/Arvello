import Foundation

/// 两端均通过各自的 Git 通道读写。只在确认后发送缺少的对象，不依赖平台推送权限。
struct WorktreeTransfer: Sendable {
    struct Endpoint: Sendable {
        let git: GitClient
        let path: URL
        let origin: GitRemote

        func status() async throws -> WorktreeStatus {
            try Task.checkCancellation()
            guard let raw = await git.remoteURL(in: path), GitRemote.parse(raw) == origin else {
                throw ForgeProjectContext.Failure.originChanged
            }
            let value = try await git.status(in: path)
            guard value.operation == nil, value.conflictedChanges.isEmpty else {
                throw RemoteAccessError(String(localized: "请先结束进行中的 Git 操作并解决冲突"))
            }
            return value
        }

        func bytes(_ args: [String], input: Data? = nil) async throws -> Data {
            try Task.checkCancellation()
            let result = try await git.runRaw(args, in: path, timeout: 120, standardInput: input)
            try git.ensureSuccess(result, arguments: args)
            guard result.standardOutput.count <= 32 * 1024 * 1024 else {
                throw RemoteAccessError(String(localized: "传输内容超过 32 MiB，请分批处理"))
            }
            return result.standardOutput
        }

        func history(_ oid: String) async throws -> [(String, String)] {
            let log = try await git.run(["log","-300","--format=%H %s",oid,"--"], in: path)
            return log.split(separator: "\n").map { line in (String(line.prefix(oid.count)), String(line)) }
        }

        func changes(_ status: WorktreeStatus, includeNew: Bool) async throws -> Data {
            let options = ["diff","--binary","--no-ext-diff","--no-textconv","--src-prefix=a/","--dst-prefix=b/"]
            var data = try await bytes(options + ["HEAD", "--"])
            if includeNew {
                for file in status.changes where file.unstaged == .untracked {
                    guard !file.hasUndecodableName else { throw RemoteAccessError(String(localized: "文件名编码无效")) }
                    let args = options + ["--no-index","--","/dev/null",file.path]
                    let result = try await git.runRaw(args, in: path)
                    if result.exitCode != 1 { try git.ensureSuccess(result, arguments: args) }
                    data.append(result.standardOutput)
                    guard data.count <= 32 * 1024 * 1024 else { throw RemoteAccessError(String(localized: "改动超过 32 MiB")) }
                }
            }
            return data
        }
    }

    enum Action { case fastForward, checkout(URL, String), patch }
    let source: Endpoint
    let target: Endpoint
    let before: WorktreeStatus
    let destination: WorktreeStatus
    let head: String
    let base: String
    let ancestor: String
    let preview: String
    let patch: Data
    let includeNew: Bool
    var canAdvance: Bool { head != base && ancestor == base && destination.branch != nil && destination.isClean }

    static func compare(_ source: Endpoint, _ target: Endpoint, includeNew: Bool) async throws -> Self {
        guard source.origin.platformHost.lowercased() == target.origin.platformHost.lowercased(),
              source.origin.path == target.origin.path else { throw RemoteAccessError(String(localized: "两端不是同一项目")) }
        async let a = source.status()
        async let b = target.status()
        let (before, after) = try await (a,b)
        guard let head = before.oid, let base = after.oid, [head,base].allSatisfy({
            [40,64].contains($0.count) && $0.allSatisfy(\.isHexDigit)
        }) else { throw RemoteAccessError(String(localized: "两端都需要已有提交")) }
        async let sourceHistory = source.history(head)
        async let targetHistory = target.history(base)
        let (left, right) = try await (sourceHistory, targetHistory)
        let ids = Set(right.map(\.0))
        guard let common = left.first(where: { ids.contains($0.0) })?.0 else {
            throw RemoteAccessError(String(localized: "最近 300 条提交里找不到共同提交，请先同步历史"))
        }
        var description = head == base ? String(localized: "两端提交相同") : common == base ? String(localized: "目标可快进") : common == head ? String(localized: "目标已领先") : String(localized: "两端提交已分叉")
        if !after.isClean { description += String(localized: " · 目标有未提交改动") }
        for (label, side, oid, history) in [(String(localized: "来源"),source,head,left),(String(localized: "目标"),target,base,right)] where oid != common {
            let commits = history.prefix(while: { $0.0 != common }).map(\.1).joined(separator: "\n")
            let diff = try await side.bytes(["diff","--stat","-p","--no-textconv","--no-ext-diff",common,oid,"--"])
            description += String(localized: "\n\n\(label)相对共同提交 \(common.prefix(10))\n\(commits)\n") + String(decoding: diff.prefix(300_000), as: UTF8.self)
            if diff.count > 300_000 { description += String(localized: "\n差异预览已截断") }
        }
        let patch = try await source.changes(before, includeNew: includeNew)
        return Self(source: source, target: target, before: before, destination: after, head: head, base: base,
                    ancestor: common, preview: description, patch: patch, includeNew: includeNew)
    }

    private func validate() async throws {
        async let a = source.status()
        async let b = target.status()
        let (current, other) = try await (a,b)
        guard current == before, other == destination else {
            throw RemoteAccessError(String(localized: "预览后分支或工作区有变化，请重新比较"))
        }
    }

    private func copyObjects() async throws {
        let result = try await target.git.runRaw(["cat-file","-e",head+"^{commit}"], in: target.path)
        if result.isSuccess { return }
        let range = [head, "^"+ancestor]
        let estimate = try await source.git.run(["rev-list","--disk-usage","--objects"] + range, in: source.path)
        guard let size = Int(estimate.trimmingCharacters(in: .whitespacesAndNewlines)), size <= 32 * 1024 * 1024 else {
            throw RemoteAccessError(String(localized: "待同步的提交超过 32 MiB，请分批同步"))
        }
        let input = Data((range.joined(separator: "\n") + "\n").utf8)
        let pack = try await source.bytes(["pack-objects","--stdout","--revs"], input: input)
        try await validate()
        _ = try await target.bytes(["index-pack","--stdin","--strict"], input: pack)
    }

    func apply(_ action: Action) async throws {
        try await validate()
        switch action {
        case .patch:
            guard destination.isClean, !patch.isEmpty,
                  try await source.changes(before, includeNew: includeNew) == patch else {
                throw RemoteAccessError(String(localized: "来源改动已变化、为空或目标不干净，请重新比较"))
            }
            _ = try await target.bytes(["apply","--check","--binary","-"], input: patch)
            try await validate()
            _ = try await target.bytes(["apply","--binary","-"], input: patch)
        case .fastForward:
            guard canAdvance else { throw RemoteAccessError(String(localized: "需要目标分支干净并且可快进")) }
            try await copyObjects()
            try await validate()
            _ = try await target.bytes(["merge","--ff-only","--no-overwrite-ignore","--no-autostash",head])
        case .checkout(let path, let branch):
            guard !branch.hasPrefix("-"), !branch.hasPrefix("@{"), !branch.isEmpty,
                  !(await target.git.fileExists(atPath: path.path)) else { throw RemoteAccessError(String(localized: "请指定新分支和不存在的目标路径")) }
            _ = try await target.bytes(["check-ref-format","refs/heads/" + branch])
            try await copyObjects()
            try await validate()
            try await target.git.addWorktree(at: path, source: .newBranch(name: branch, startPoint: head), in: target.path)
        }
    }
}
