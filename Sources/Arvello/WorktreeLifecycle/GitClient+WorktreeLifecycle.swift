import Foundation

extension GitClient {
    /// 修复因目录移动或手动修改导致的 worktree 管理文件引用失配（`git worktree repair`）。
    func repairWorktrees(paths: [URL] = [], in directory: URL) async throws {
        var arguments = ["worktree", "repair"]
        arguments.append(contentsOf: paths.map(\.path))
        try await run(arguments, in: directory)
    }

    /// 一次性计算已合入 `targetOID` 的全部本地分支提交 OID（用于分支清理和健康巡检复用）。
    func mergedLocalBranchOIDs(into targetOID: String, in directory: URL) async throws -> Set<String> {
        let output = try await run(
            ["for-each-ref", "--merged=\(targetOID)", "--format=%(objectname)", "refs/heads"],
            in: directory
        )
        return Set(output.split(separator: "\n").map(String.init))
    }

    /// 按需统计单个工作树目录磁盘占用（字节）。仅在治理中心显式加载时调用，不参与后台轮询。
    func worktreeDiskUsageBytes(at path: URL) async -> Int64? {
        if let ssh = transport as? SSHTransport {
            let quoted = SSHTransport.shellQuoted(path.path)
            guard let data = try? await ssh.execute("du -sk -- \(quoted) 2>/dev/null", timeout: 20) else {
                return nil
            }
            return Self.parseDuKilobytes(CommandResult.decode(data))
        }
        guard FileManager.default.fileExists(atPath: path.path) else { return nil }
        let duExecutable = URL(fileURLWithPath: "/usr/bin/du")
        guard let result = try? await ProcessRunner.run(
            executable: duExecutable,
            arguments: ["-sk", path.path],
            environment: ProcessInfo.processInfo.environment,
            timeout: 20,
            standardInput: nil
        ), result.isSuccess else {
            return nil
        }
        return Self.parseDuKilobytes(result.stdout)
    }

    private static func parseDuKilobytes(_ output: String) -> Int64? {
        let firstLine = output.split(separator: "\n", maxSplits: 1).first ?? ""
        let token = firstLine.split(whereSeparator: { $0.isWhitespace }).first ?? ""
        guard let kilobytes = Int64(token), kilobytes >= 0 else { return nil }
        let (bytes, overflow) = kilobytes.multipliedReportingOverflow(by: 1024)
        return overflow ? nil : bytes
    }
}
