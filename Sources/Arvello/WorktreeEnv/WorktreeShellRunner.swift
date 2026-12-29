import Foundation

/// 环境准备或清理命令的运行上下文。
struct WorktreeCommandContext: Sendable {
    enum Phase: String, Codable, Sendable {
        case setup
        case teardown
    }

    var worktreePath: URL
    var repositoryRoot: URL
    var branch: String?
    var phase: Phase

    var worktreeName: String {
        worktreePath.lastPathComponent
    }

    /// 注入给子进程的非交互式环境变量。
    var environmentVariables: [String: String] {
        [
            "ARVELLO_WORKTREE_PATH": worktreePath.path,
            "ARVELLO_REPO_ROOT": repositoryRoot.path,
            "ARVELLO_BRANCH": branch ?? "",
            "ARVELLO_WORKTREE_NAME": worktreeName,
            "ARVELLO_PHASE": phase.rawValue,
            "GIT_TERMINAL_PROMPT": "0",
            "CI": "true",
            "PAGER": "cat",
            "GIT_PAGER": "cat"
        ]
    }
}

/// 命令流式输出片段。
struct WorktreeLogChunk: Sendable, Equatable {
    var text: String
    var isError: Bool
    var timestamp: Date

    init(text: String, isError: Bool, timestamp: Date = Date()) {
        self.text = text
        self.isError = isError
        self.timestamp = timestamp
    }
}

/// 工作树文件复制、软链接与命令执行抽象（供单元测试注入替身）。
protocol WorktreeCommandExecutor: Sendable {
    func copyFile(_ rule: WorktreeFileCopyRule, context: WorktreeCommandContext) async throws
    func createSymlink(_ rule: WorktreeSymlinkRule, context: WorktreeCommandContext) async throws
    func runCommand(
        _ spec: WorktreeCommandSpec,
        context: WorktreeCommandContext,
        onOutput: @Sendable (WorktreeLogChunk) async -> Void
    ) async throws -> Int32
}

/// 真实环境执行器：按 `GitClient.transport` 自动分发本机与 SSH 远程流式执行。
struct LiveWorktreeCommandExecutor: WorktreeCommandExecutor {
    let git: GitClient

    init(git: GitClient) {
        self.git = git
    }

    func copyFile(_ rule: WorktreeFileCopyRule, context: WorktreeCommandContext) async throws {
        let sourceRel = try WorktreePathGuard.validateRelativePath(rule.source)
        let targetRel = try WorktreePathGuard.validateRelativePath(rule.target)

        // 绝不覆盖新工作树中 Git 已跟踪文件（探测异常时 fail-closed 拒绝继续）。
        try await ensureNotTrackedByGit(relativePath: targetRel, in: context.worktreePath)

        if let ssh = git.transport as? SSHTransport {
            try await copyFileRemotely(
                sourceRel: sourceRel,
                targetRel: targetRel,
                overwrite: rule.overwrite,
                optional: rule.optional,
                context: context,
                ssh: ssh
            )
            return
        }

        let sourceURL = try WorktreePathGuard.resolveContained(
            relativePath: sourceRel,
            within: context.repositoryRoot
        )
        let targetURL = try WorktreePathGuard.resolveContained(
            relativePath: targetRel,
            within: context.worktreePath
        )

        let fm = FileManager.default
        guard fm.fileExists(atPath: sourceURL.path) else {
            if rule.optional { return }
            throw WorktreePathGuardError.sourceMissing(sourceRel)
        }

        let attributes = try fm.attributesOfItem(atPath: sourceURL.path)
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        if attributes[.type] as? FileAttributeType == .typeRegular,
           size > WorktreePathGuard.maxCopyFileBytes {
            throw WorktreePathGuardError.fileTooLarge(
                path: sourceRel,
                size: size,
                limit: WorktreePathGuard.maxCopyFileBytes
            )
        }

        // 用 attributesOfItem 判定目标是否存在，避免悬空符号链接被误判为不存在。
        let targetExists = (try? fm.attributesOfItem(atPath: targetURL.path)) != nil
        if targetExists {
            guard rule.overwrite else { return }
            try fm.removeItem(at: targetURL)
        }

        let parent = targetURL.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        try fm.copyItem(at: sourceURL, to: targetURL)
    }

    func createSymlink(_ rule: WorktreeSymlinkRule, context: WorktreeCommandContext) async throws {
        let sourceRel = try WorktreePathGuard.validateRelativePath(rule.source)
        let targetRel = try WorktreePathGuard.validateRelativePath(rule.target)

        // 探测异常时 fail-closed 拒绝继续。
        try await ensureNotTrackedByGit(relativePath: targetRel, in: context.worktreePath)

        if let ssh = git.transport as? SSHTransport {
            try await createSymlinkRemotely(
                sourceRel: sourceRel,
                targetRel: targetRel,
                optional: rule.optional,
                context: context,
                ssh: ssh
            )
            return
        }

        let sourceURL = try WorktreePathGuard.resolveContained(
            relativePath: sourceRel,
            within: context.repositoryRoot
        )
        let targetURL = try WorktreePathGuard.resolveContained(
            relativePath: targetRel,
            within: context.worktreePath
        )

        let fm = FileManager.default
        let sourceExists = (try? fm.attributesOfItem(atPath: sourceURL.path)) != nil
        guard sourceExists else {
            if rule.optional { return }
            throw WorktreePathGuardError.sourceMissing(sourceRel)
        }

        // 目标已存在（包括悬空符号链接）时不覆盖。
        if (try? fm.attributesOfItem(atPath: targetURL.path)) != nil {
            return
        }

        let parent = targetURL.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: targetURL.path, withDestinationPath: sourceURL.path)
    }

    func runCommand(
        _ spec: WorktreeCommandSpec,
        context: WorktreeCommandContext,
        onOutput: @Sendable (WorktreeLogChunk) async -> Void
    ) async throws -> Int32 {
        let timeout = Double(max(1, spec.timeoutSeconds))

        if let ssh = git.transport as? SSHTransport {
            let envExports = context.environmentVariables
                .sorted { $0.key < $1.key }
                .map { "export \($0.key)=\(SSHTransport.shellQuoted($0.value))" }
                .joined(separator: "; ")
            let script = """
            cd -- \(SSHTransport.remotePath(context.worktreePath.path)) && \(envExports) && exec /bin/sh -c \(SSHTransport.shellQuoted(spec.command)) </dev/null
            """
            return try await StreamingProcessRunner.run(
                executable: ssh.sshExecutable,
                arguments: ssh.sshArguments(script: script),
                workingDirectory: nil,
                environment: ProcessInfo.processInfo.environment,
                timeout: timeout,
                onOutput: onOutput
            )
        }

        var environment = await ToolLocator.shared.childEnvironment()
        for (key, value) in context.environmentVariables {
            environment[key] = value
        }
        return try await StreamingProcessRunner.run(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", spec.command],
            workingDirectory: context.worktreePath,
            environment: environment,
            timeout: timeout,
            onOutput: onOutput
        )
    }

    // MARK: - 远程文件原语脚本

    private func copyFileRemotely(
        sourceRel: String,
        targetRel: String,
        overwrite: Bool,
        optional: Bool,
        context: WorktreeCommandContext,
        ssh: SSHTransport
    ) async throws {
        let srcRoot = SSHTransport.remotePath(context.repositoryRoot.path)
        let dstRoot = SSHTransport.remotePath(context.worktreePath.path)
        let src = SSHTransport.shellQuoted(sourceRel)
        let dst = SSHTransport.shellQuoted(targetRel)
        let maxBytes = WorktreePathGuard.maxCopyFileBytes
        let script = """
        set -e
        src_root=\(srcRoot)
        dst_root=\(dstRoot)
        src="$src_root"/\(src)
        dst="$dst_root"/\(dst)
        if [ ! -e "$src" ] && [ ! -L "$src" ]; then
          \(optional ? "exit 0" : "echo '源文件不存在' >&2; exit 1")
        fi
        real_src_root=$(cd -- "$src_root" && pwd -P)
        real_dst_root=$(cd -- "$dst_root" && pwd -P)
        src_dir=$(dirname -- "$src")
        real_src_dir=$(cd -- "$src_dir" && pwd -P)
        case "$real_src_dir/" in
          "$real_src_root/"*) ;;
          *) echo '源路径越出仓库根目录' >&2; exit 1 ;;
        esac
        if [ -L "$src" ]; then
          if command -v realpath >/dev/null 2>&1; then
            real_src=$(realpath -- "$src")
          else
            real_src=""
          fi
          case "$real_src" in
            "$real_src_root/"*) ;;
            *) echo '符号链接源路径越出仓库根目录或无法解析' >&2; exit 1 ;;
          esac
        fi
        if [ -f "$src" ] && [ ! -L "$src" ]; then
          size=$(wc -c < "$src" | tr -d '[:space:]')
          if [ "$size" -gt \(maxBytes) ]; then
            echo '文件超过 32 MiB 复制限制' >&2
            exit 1
          fi
        fi
        dst_dir=$(dirname -- "$dst")
        # 先向上查找目标父目录的最近已存在祖先并校验边界，再执行 mkdir/rm，防止通过软链目录越界操作。
        probe="$dst_dir"
        while [ ! -e "$probe" ] && [ ! -L "$probe" ] && [ "$probe" != "$dst_root" ] && [ "$probe" != "/" ]; do
          probe=$(dirname -- "$probe")
        done
        if [ -L "$probe" ] && [ ! -d "$probe" ]; then
          echo '目标祖先路径是失效符号链接' >&2; exit 1
        fi
        real_probe=$(cd -- "$probe" && pwd -P)
        if [ "$real_probe" != "$real_dst_root" ]; then
          case "$real_probe/" in
            "$real_dst_root/"*) ;;
            *) echo '目标祖先路径越出工作树根目录' >&2; exit 1 ;;
          esac
        fi
        mkdir -p -- "$dst_dir"
        real_dst_dir=$(cd -- "$dst_dir" && pwd -P)
        if [ "$real_dst_dir" != "$real_dst_root" ]; then
          case "$real_dst_dir/" in
            "$real_dst_root/"*) ;;
            *) echo '目标路径越出工作树根目录' >&2; exit 1 ;;
          esac
        fi
        if [ -e "$dst" ] || [ -L "$dst" ]; then
          \(overwrite ? "rm -rf -- \"$dst\"" : "exit 0")
        fi
        cp -Rp -- "$src" "$dst"
        """
        _ = try await ssh.execute(script, timeout: 60)
    }

    private func createSymlinkRemotely(
        sourceRel: String,
        targetRel: String,
        optional: Bool,
        context: WorktreeCommandContext,
        ssh: SSHTransport
    ) async throws {
        let srcRoot = SSHTransport.remotePath(context.repositoryRoot.path)
        let dstRoot = SSHTransport.remotePath(context.worktreePath.path)
        let src = SSHTransport.shellQuoted(sourceRel)
        let dst = SSHTransport.shellQuoted(targetRel)
        let script = """
        set -e
        src_root=\(srcRoot)
        dst_root=\(dstRoot)
        src="$src_root"/\(src)
        dst="$dst_root"/\(dst)
        if [ ! -e "$src" ] && [ ! -L "$src" ]; then
          \(optional ? "exit 0" : "echo '源路径不存在' >&2; exit 1")
        fi
        real_src_root=$(cd -- "$src_root" && pwd -P)
        real_dst_root=$(cd -- "$dst_root" && pwd -P)
        src_dir=$(dirname -- "$src")
        real_src_dir=$(cd -- "$src_dir" && pwd -P)
        case "$real_src_dir/" in
          "$real_src_root/"*) ;;
          *) echo '源路径越出仓库根目录' >&2; exit 1 ;;
        esac
        if [ -L "$src" ]; then
          if command -v realpath >/dev/null 2>&1; then
            real_src=$(realpath -- "$src")
          else
            real_src=""
          fi
          case "$real_src" in
            "$real_src_root/"*) ;;
            *) echo '符号链接源路径越出仓库根目录或无法解析' >&2; exit 1 ;;
          esac
        fi
        dst_dir=$(dirname -- "$dst")
        # 先向上查找目标父目录的最近已存在祖先并校验边界，再执行 mkdir，防止通过软链目录越界创建目录。
        probe="$dst_dir"
        while [ ! -e "$probe" ] && [ ! -L "$probe" ] && [ "$probe" != "$dst_root" ] && [ "$probe" != "/" ]; do
          probe=$(dirname -- "$probe")
        done
        if [ -L "$probe" ] && [ ! -d "$probe" ]; then
          echo '目标祖先路径是失效符号链接' >&2; exit 1
        fi
        real_probe=$(cd -- "$probe" && pwd -P)
        if [ "$real_probe" != "$real_dst_root" ]; then
          case "$real_probe/" in
            "$real_dst_root/"*) ;;
            *) echo '目标祖先路径越出工作树根目录' >&2; exit 1 ;;
          esac
        fi
        mkdir -p -- "$dst_dir"
        real_dst_dir=$(cd -- "$dst_dir" && pwd -P)
        if [ "$real_dst_dir" != "$real_dst_root" ]; then
          case "$real_dst_dir/" in
            "$real_dst_root/"*) ;;
            *) echo '目标路径越出工作树根目录' >&2; exit 1 ;;
          esac
        fi
        if [ -e "$dst" ] || [ -L "$dst" ]; then
          exit 0
        fi
        ln -s -- "$src" "$dst"
        """
        _ = try await ssh.execute(script, timeout: 30)
    }

    /// 校验目标路径未被 Git 跟踪。仅 exitCode == 1 视为确认未跟踪；其他错误一律 fail-closed 抛错。
    private func ensureNotTrackedByGit(relativePath: String, in worktreePath: URL) async throws {
        let arguments = ["ls-files", "--error-unmatch", "--", relativePath]
        let result = try await git.runRaw(arguments, in: worktreePath)
        if result.exitCode == 0 {
            throw WorktreePathGuardError.trackedFileConflict(relativePath)
        }
        if result.exitCode == 1 {
            return
        }
        try git.ensureSuccess(result, arguments: arguments)
    }
}

// MARK: - 独立流式进程执行器（不修改 ProcessRunner.swift）

private final class StreamingAtomicFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    @discardableResult
    func setIfUnset() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if value { return false }
        value = true
        return true
    }

    func set() {
        setIfUnset()
    }

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

private enum StreamingProcessRunner {
    static func run(
        executable: URL,
        arguments: [String],
        workingDirectory: URL?,
        environment: [String: String],
        timeout: Double,
        onOutput: @Sendable (WorktreeLogChunk) async -> Void
    ) async throws -> Int32 {
        try Task.checkCancellation()

        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = workingDirectory
        process.environment = environment

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        // 非交互执行：stdin 接 /dev/null，避免任何提示卡死进程。
        process.standardInput = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            throw CommandLaunchFailure(
                executable: executable.path,
                underlying: error.localizedDescription
            )
        }

        let terminationRequested = StreamingAtomicFlag()
        let timedOut = StreamingAtomicFlag()
        let noMoreWriters = StreamingAtomicFlag()

        return try await withTaskCancellationHandler {
            let watchdog = Task {
                try? await Task.sleep(for: .seconds(timeout))
                guard !Task.isCancelled, process.isRunning else { return }
                timedOut.set()
                terminate(process, once: terminationRequested)
            }
            defer { watchdog.cancel() }

            let (stream, continuation) = AsyncStream.makeStream(of: WorktreeLogChunk.self)
            let stdoutHandle = stdoutPipe.fileHandleForReading
            let stderrHandle = stderrPipe.fileHandleForReading
            // 在后台 Task 中并发排水两个管道，当前调用栈直接消费流，避免要求 onOutput 逃逸。
            let drainTask = Task {
                let exitWatcher = Task {
                    await waitForExit(process)
                    noMoreWriters.set()
                }
                async let stdoutDone: Void = drainStream(
                    stdoutHandle,
                    isError: false,
                    stopWhen: noMoreWriters,
                    yield: { continuation.yield($0) }
                )
                async let stderrDone: Void = drainStream(
                    stderrHandle,
                    isError: true,
                    stopWhen: noMoreWriters,
                    yield: { continuation.yield($0) }
                )
                _ = await (stdoutDone, stderrDone)
                await exitWatcher.value
                continuation.finish()
            }

            for await chunk in stream {
                await onOutput(chunk)
            }
            await drainTask.value

            try Task.checkCancellation()
            if timedOut.isSet {
                throw CommandTimeout(
                    executable: executable.path,
                    arguments: arguments,
                    seconds: timeout
                )
            }
            return process.terminationStatus
        } onCancel: {
            terminate(process, once: terminationRequested)
        }
    }

    /// SIGTERM 后等待 2 秒再升级 SIGKILL；仅当子进程自身是进程组组长时才向进程组发信号，避免误伤宿主进程组。
    private static func terminate(_ process: Process, once requested: StreamingAtomicFlag) {
        guard requested.setIfUnset(), process.isRunning else { return }
        let pid = process.processIdentifier
        if pid > 0 && getpgid(pid) == pid {
            kill(-pid, SIGTERM)
        } else {
            process.terminate()
        }
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 2) {
            guard process.isRunning, pid > 0 else { return }
            if getpgid(pid) == pid {
                kill(-pid, SIGKILL)
            } else {
                kill(pid, SIGKILL)
            }
        }
    }

    private static func drainStream(
        _ handle: FileHandle,
        isError: Bool,
        stopWhen noMoreWriters: StreamingAtomicFlag,
        yield: @escaping @Sendable (WorktreeLogChunk) -> Void
    ) async {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let descriptor = handle.fileDescriptor
                let flags = fcntl(descriptor, F_GETFL, 0)
                if flags != -1 {
                    _ = fcntl(descriptor, F_SETFL, flags | O_NONBLOCK)
                }

                var buffer = [UInt8](repeating: 0, count: 16 * 1024)
                var pending = Data()
                let clock = ContinuousClock()
                var exitDrainDeadline: ContinuousClock.Instant?

                loop: while true {
                    if noMoreWriters.isSet {
                        if let deadline = exitDrainDeadline {
                            if clock.now >= deadline { break loop }
                        } else {
                            exitDrainDeadline = clock.now.advanced(by: .seconds(1))
                        }
                    }

                    var descriptors = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
                    let ready = poll(&descriptors, 1, 100)

                    if ready > 0 {
                        let count = buffer.withUnsafeMutableBytes { pointer in
                            read(descriptor, pointer.baseAddress, pointer.count)
                        }
                        if count > 0 {
                            pending.append(contentsOf: buffer[0..<count])
                            let text = drainValidUTF8Prefix(from: &pending)
                            if !text.isEmpty {
                                yield(WorktreeLogChunk(text: text, isError: isError))
                            }
                            continue
                        }
                        if count == 0 { break loop }
                        if errno == EAGAIN || errno == EINTR { continue }
                        break loop
                    }

                    if ready == 0 {
                        if noMoreWriters.isSet { break loop }
                        continue
                    }

                    if errno == EINTR { continue }
                    break loop
                }

                // 结束时冲刷剩余字节，非法 UTF-8 以替换字符显示。
                if !pending.isEmpty {
                    let remainder = String(decoding: pending, as: UTF8.self)
                    if !remainder.isEmpty {
                        yield(WorktreeLogChunk(text: remainder, isError: isError))
                    }
                }

                try? handle.close()
                continuation.resume()
            }
        }
    }

    /// 避免在多字节 UTF-8 字符中间截断产生乱码替换字符。
    private static func drainValidUTF8Prefix(from data: inout Data) -> String {
        guard !data.isEmpty else { return "" }
        if let full = String(data: data, encoding: .utf8) {
            data.removeAll(keepingCapacity: true)
            return full
        }
        // 最多回退 3 字节寻找完整 UTF-8 边界。
        let maxTrim = min(3, data.count)
        for trim in 1...maxTrim {
            let prefix = data.dropLast(trim)
            if let text = String(data: prefix, encoding: .utf8) {
                data = Data(data.suffix(trim))
                return text
            }
        }
        // 确实包含非法字节，按有损替换全部输出。
        let fallback = String(decoding: data, as: UTF8.self)
        data.removeAll(keepingCapacity: true)
        return fallback
    }

    private static func waitForExit(_ process: Process) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumed = StreamingAtomicFlag()
            let finish: @Sendable () -> Void = {
                guard resumed.setIfUnset() else { return }
                continuation.resume()
            }
            process.terminationHandler = { _ in finish() }
            if !process.isRunning { finish() }
        }
    }
}
