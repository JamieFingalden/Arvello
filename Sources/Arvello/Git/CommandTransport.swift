import CryptoKit
import Foundation

/// git 命令与文件操作的执行通道：本机子进程，或经 SSH 在远程服务器上执行。
///
/// 所有 git 交互都汇到这一个抽象上，`GitClient` 的高层方法（状态、diff、提交、
/// 工作树……）因此不知道自己跑在哪 —— 远程服务器上的 git 输出格式与本地完全
/// 一致，解析层一行都不用改。文件原语（存在性、读写、mtime）是给 diff 面板
/// 编辑、冲突重写这类「git 之外」的文件操作用的：本地走 FileManager，
/// 远程走同一条 ssh 连接。
protocol CommandTransport: Sendable {
    /// 错误信息里展示的执行者：本地是 git 路径，远程是 `ssh user@host`。
    var label: String { get }

    /// 在某个仓库路径下执行 git 子命令（`arguments` 不含 `git` 本身）。
    func runGit(
        _ arguments: [String],
        worktreePath: String,
        timeout: Double,
        standardInput: Data?
    ) async throws -> CommandResult

    // MARK: - 文件原语

    func fileExists(atPath path: String) async -> Bool
    func existingPaths(_ paths: [String]) async throws -> Set<String>
    func directoryExists(atPath path: String) async -> Bool
    /// 文件读不出来（不存在、无权限）返回 nil。
    func readData(atPath path: String) async -> Data?
    /// `atomic` 为 true 时先写临时文件再改名（编辑器保存）；
    /// false 原地写 —— 冲突重写要保住文件的权限位和 inode。
    func writeData(_ data: Data, toPath path: String, atomic: Bool) async throws
    func modificationDate(atPath path: String) async -> Date?
    func createDirectory(atPath path: String) async throws
}

extension CommandTransport {
    func existingPaths(_ paths: [String]) async throws -> Set<String> {
        var existing = Set<String>()
        for path in paths where await fileExists(atPath: path) { existing.insert(path) }
        return existing
    }
}

// MARK: - 本机

/// 现状的原样搬运：`ProcessRunner` + `workingDirectory`。语义（符号链接、
/// 原子写、mtime 来源）保持与重构前一致，本地路径不应该感知到这次改动。
struct LocalTransport: CommandTransport {
    let executable: URL
    let environment: [String: String]

    var label: String { executable.path }

    func runGit(
        _ arguments: [String],
        worktreePath: String,
        timeout: Double,
        standardInput: Data?
    ) async throws -> CommandResult {
        try await ProcessRunner.run(
            executable: executable,
            arguments: arguments,
            workingDirectory: URL(fileURLWithPath: worktreePath),
            environment: environment,
            timeout: timeout,
            standardInput: standardInput
        )
    }

    func fileExists(atPath path: String) async -> Bool {
        // 沿用 attributesOfItem 而不是 fileExists：后者会顺着符号链接走，
        // 一个指向已删目标的链接会被误判成「文件没了」（markConflictResolved
        // 依赖这个区别决定 add 还是 rm）。
        (try? FileManager.default.attributesOfItem(atPath: path)) != nil
    }

    func directoryExists(atPath path: String) async -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
            && isDirectory.boolValue
    }

    func readData(atPath path: String) async -> Data? {
        try? Data(contentsOf: URL(fileURLWithPath: path))
    }

    func writeData(_ data: Data, toPath path: String, atomic: Bool) async throws {
        try data.write(
            to: URL(fileURLWithPath: path),
            options: atomic ? .atomic : []
        )
    }

    func modificationDate(atPath path: String) async -> Date? {
        let attributes = try? FileManager.default.attributesOfItem(atPath: path)
        return attributes?[.modificationDate] as? Date
    }

    func createDirectory(atPath path: String) async throws {
        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: path),
            withIntermediateDirectories: true
        )
    }
}

// MARK: - SSH 远程

/// 在远程服务器上执行命令。走系统 `ssh` 二进制而不是 SSH 库：
/// 密钥、agent、known_hosts、跳板配置全部继承用户的 `~/.ssh`，
/// 用户在终端里能连上，这里就能连上。
///
/// 连接复用靠 ControlMaster：首次握手约一秒，之后同一台服务器的所有
/// 命令共用一条长连接，开销毫秒级 —— 侧边栏批量刷新工作树状态才扛得住。
struct SSHTransport: CommandTransport {
    enum HostKeyPolicy: String, Sendable, Equatable {
        /// 兼容默认路径与既有调用方；首次未确认连接沿用 OpenSSH accept-new。
        case acceptNew = "accept-new"
        /// 经 `SSHHostKeyVerifier` 确认写入 known_hosts 后启用严格校验。
        case strict = "yes"
    }

    let sshExecutable: URL
    let server: RemoteServer
    let hostKeyPolicy: HostKeyPolicy

    init(sshExecutable: URL, server: RemoteServer, hostKeyPolicy: HostKeyPolicy = .acceptNew) {
        self.sshExecutable = sshExecutable
        self.server = server
        self.hostKeyPolicy = hostKeyPolicy
    }

    func withHostKeyPolicy(_ policy: HostKeyPolicy) -> SSHTransport {
        SSHTransport(sshExecutable: sshExecutable, server: server, hostKeyPolicy: policy)
    }

    var label: String { "ssh \(server.destination)" }

    /// ControlMaster 的 socket 目录。`%C` 是 OpenSSH 对
    /// `%l%h%p%r` 的哈希，避免长路径超出 socket 名字长度限制。
    private static let controlDirectory: URL = {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Arvello/ssh", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }()

    /// 远端脚本的头一段。跟 `ToolLocator.childEnvironment` 给本地进程的
    /// 约束一致：输出必须是稳定的机器格式、绝不弹凭据提示和编辑器。
    /// 非交互 ssh 不加载完整登录配置，git 可能不在默认 PATH 里，兜一份。
    private static let remoteScriptPrefix =
        "export LC_ALL=C GIT_TERMINAL_PROMPT=0 GIT_PAGER=cat PAGER=cat GIT_EDITOR=true GIT_SEQUENCE_EDITOR=true; "
        + "export PATH=\"/usr/local/bin:/usr/bin:/bin:$PATH\"; "

    private var baseArguments: [String] {
        [
            // 只走密钥认证。密码提示在 GUI 里没人能回答，必须立刻失败。
            "-o", "BatchMode=yes",
            "-o", "ConnectTimeout=10",
            // 保活：休眠唤醒 / 网络切换后，残留的 TCP 连接靠这两个参数在
            // 45 秒内被判死并重建，而不是每条命令都干等 30 秒看门狗超时。
            "-o", "ServerAliveInterval=15",
            "-o", "ServerAliveCountMax=3",
            "-o", "ControlMaster=auto",
            // 严格探测需要重新握手，不能复用此前建立的连接。
            "-o", hostKeyPolicy == .strict ? "ControlPath=none" : "ControlPath=\(Self.controlDirectory.path)/cm-%C",
            "-o", "ControlPersist=10m",
            "-o", "StrictHostKeyChecking=\(hostKeyPolicy.rawValue)",
        ] + (server.port.map { ["-p", String($0)] } ?? [])
            + [server.destination]
    }

    // MARK: - 命令拼装（拆出来是为了可测试）

    /// 单引号包裹一段文本，内嵌单引号换成 `'\''` —— shell 里最稳的转义方式。
    static func shellQuoted(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// 远端脚本：进到工作树目录后把 git 参数原样交给远端 shell。
    func gitScript(_ arguments: [String], worktreePath: String) -> String {
        let gitArguments = arguments.map(Self.shellQuoted).joined(separator: " ")
        // 只展开远端家目录，余下路径仍按字面转义，空格和 shell 元字符不会执行。
        return "cd -- \(Self.remotePath(worktreePath)) && exec git \(gitArguments)"
    }

    static func remotePath(_ path: String) -> String {
        if path == "~" { return "\"$HOME\"" }
        if path.hasPrefix("~/") { return "\"$HOME\"" + shellQuoted(String(path.dropFirst())) }
        return shellQuoted(path)
    }

    func execute(_ script: String, timeout: Double = 30, input: Data? = nil) async throws -> Data {
        guard !script.contains("\0") else { throw RemoteAccessError(String(localized: "路径中含有无效字符")) }
        let result = try await run(script: script, timeout: timeout, standardInput: input)
        return try checked(result, script: script).standardOutput
    }

    private func fullScript(_ command: String) -> String {
        Self.remoteScriptPrefix + command
    }

    /// 完整的本地 argv（测试里断言它的形状，不真的连服务器）。
    func sshArguments(script: String) -> [String] {
        baseArguments + [fullScript(script)]
    }

    // MARK: - 执行

    private func run(
        script: String,
        timeout: Double,
        standardInput: Data? = nil
    ) async throws -> CommandResult {
        guard server.isValidDestination else { throw RemoteAccessError(String(localized: "SSH 主机、账号或端口无效")) }
        return try await ProcessRunner.run(
            executable: sshExecutable,
            arguments: sshArguments(script: script),
            environment: ProcessInfo.processInfo.environment,
            timeout: timeout,
            standardInput: standardInput
        )
    }

    /// 非零退出转成 `CommandFailure`，报错优先 stderr（跟 ProcessRunner.runChecked
    /// 同一套规则；ssh 的连接错误都写在 stderr）。
    @discardableResult
    private func checked(_ result: CommandResult, script: String) throws -> CommandResult {
        guard !result.isSuccess else { return result }
        let message = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallback = result.trimmedStdout
        throw CommandFailure(
            executable: label,
            arguments: [fullScript(script)],
            exitCode: result.exitCode,
            output: message.isEmpty ? fallback : message
        )
    }

    func runGit(
        _ arguments: [String],
        worktreePath: String,
        timeout: Double,
        standardInput: Data?
    ) async throws -> CommandResult {
        let script = gitScript(arguments, worktreePath: worktreePath)
        return try await run(script: script, timeout: timeout, standardInput: standardInput)
    }

    /// 表单原始输入先交给远端解析；不能先构造 URL，否则 `~/` 会展开成本机家目录。
    func repositoryRoot(forPath path: String) async -> URL? {
        let script = gitScript(["rev-parse", "--path-format=absolute", "--git-common-dir"], worktreePath: path)
        guard let result = try? await run(script: script, timeout: ProcessRunner.localTimeout),
              result.isSuccess else { return nil }
        let commonPath = result.stdout.trimmingCharacters(in: .newlines)
        guard commonPath.hasPrefix("/") else { return nil }
        // Git 已返回绝对路径。本机标准化会根据本机目录是否存在剥掉 /private 前缀。
        let common = URL(fileURLWithPath: commonPath, isDirectory: true)
        return common.lastPathComponent == ".git" ? common.deletingLastPathComponent() : common
    }

    // MARK: - 文件原语

    /// 只回传序号，文件名包含空格、引号或换行都不会干扰结果分隔。
    func existingPaths(_ paths: [String]) async throws -> Set<String> {
        guard !paths.isEmpty else { return [] }
        let script = paths.enumerated().map { index, path in
            "if test -e \(Self.shellQuoted(path)); then echo \(index); fi"
        }.joined(separator: "; ")
        let result = try await run(script: script, timeout: 15)
        let output = try checked(result, script: script).stdout
        return Set(try output.split(separator: "\n").map { line in
            guard let index = Int(line), paths.indices.contains(index) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return paths[index]
        })
    }

    func fileExists(atPath path: String) async -> Bool {
        let script = "test -e \(Self.shellQuoted(path))"
        let result = try? await run(script: script, timeout: 15)
        return result?.isSuccess ?? false
    }

    func directoryExists(atPath path: String) async -> Bool {
        let script = "test -d \(Self.shellQuoted(path))"
        let result = try? await run(script: script, timeout: 15)
        return result?.isSuccess ?? false
    }

    func readData(atPath path: String) async -> Data? {
        let script = "cat \(Self.shellQuoted(path))"
        guard let result = try? await run(script: script, timeout: 60),
              result.isSuccess else { return nil }
        return result.standardOutput
    }

    func writeData(_ data: Data, toPath path: String, atomic: Bool) async throws {
        let quoted = Self.shellQuoted(path)
        let script: String
        if atomic {
            script = Self.atomicWrite(quoted: quoted)
        } else {
            script = "cat > \(quoted)"
        }
        let result = try await run(script: script, timeout: 60, standardInput: data)
        try checked(result, script: script)
    }

    func modificationDate(atPath path: String) async -> Date? {
        // GNU coreutils（Linux）写 `-c %Y`，BSD（macOS 服务器）写 `-f %m`。
        // 两种都试，谁成出谁。
        let quoted = Self.shellQuoted(path)
        let script = "stat -c %Y \(quoted) 2>/dev/null || stat -f %m \(quoted)"
        guard let result = try? await run(script: script, timeout: 15),
              result.isSuccess,
              let seconds = Double(result.trimmedStdout) else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }

    func createDirectory(atPath path: String) async throws {
        let script = "mkdir -p \(Self.shellQuoted(path))"
        let result = try await run(script: script, timeout: 30)
        try checked(result, script: script)
    }

    // MARK: - 连接检测

    /// 先让 OpenSSH 按实际配置完成严格握手。只有主机校验被拒时才需要生成确认提示。
    func verifyHostKey(using verifier: SSHHostKeyVerifier = .init()) async throws -> SSHHostKeyCheckOutcome {
        try SSHHostKeyVerifier.validate(host: server.host, port: server.port ?? 22)
        let strict = withHostKeyPolicy(.strict)
        do {
            return .trusted(try await strict.probe())
        } catch let failure as CommandFailure where failure.exitCode == 255 &&
            failure.output.contains("Host key verification failed") {
            // ssh-keyscan 不读 SSH 配置。用与握手相同的账号、端口和别名解析最终目标。
            let config = try await ProcessRunner.runChecked(
                executable: sshExecutable, arguments: ["-G", "-T"] + strict.baseArguments
            )
            guard let target = try verifier.directTarget(from: config.stdout) else {
                throw RemoteAccessError(String(localized: "请先在终端通过 SSH 核对 \(server.destination) 的主机指纹，再重试。") + "\n" + failure.output)
            }
            return try await verifier.challengeAfterRejection(host: target.host, port: target.port, failure: failure)
        }
    }

    /// 连接与远端 git 可用性检测。成功返回 `git version …` 描述。
    /// 添加/编辑服务器的表单和侧边栏的状态点都用它。
    func probe() async throws -> String {
        let script = "command -v git >/dev/null && git --version"
        let result = try await run(script: script, timeout: 20)
        let success = try checked(result, script: script)
        let version = success.trimmedStdout
        return version.isEmpty ? String(localized: "git 可用") : version
    }
}

struct RemoteAccessError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

extension SSHTransport {
    enum WritePolicy {
        case replace
        case create
        case unchanged(Data)
    }

    /// 临时文件与目标同目录，失败时清理。上传用硬链接原子占位，编辑在替换前复核原始内容。
    static func atomicWrite(quoted: String, policy: WritePolicy = .replace) -> String {
        var check = ""
        var commit = "mv -f -- \"$temporary\" \"$target\""
        switch policy {
        case .replace: break
        case .create:
            check = "[ ! -e \"$target\" ] || { echo '同名文件已存在' >&2; exit 1; }"
            commit = "ln -- \"$temporary\" \"$target\""
        case .unchanged(let original):
            let hash = SHA256.hash(data: original).map { String(format: "%02x", $0) }.joined()
            check = """
            if command -v sha256sum >/dev/null; then
              current=$(sha256sum < "$target") || exit 1
            else
              current=$(shasum -a 256 < "$target") || exit 1
            fi
            [ "\u{24}{current%% *}" = '\(hash)' ] || { echo '文件在保存前已被修改，请重新加载' >&2; exit 1; }
            """
        }
        return """
        target=\(quoted)
        if [ -L "$target" ]; then printf '%s\\n' '无法原子保存符号链接，请编辑链接指向的文件。' >&2; exit 1; fi
        if [ -e "$target" ] && [ ! -f "$target" ]; then echo '目标不是普通文件' >&2; exit 1; fi
        umask 077
        temporary=$(mktemp "\u{24}{target}.arvello-XXXXXX") || exit 1
        trap 'rm -f -- "$temporary"' EXIT
        trap 'exit 1' HUP INT TERM
        if [ -e "$target" ]; then cp -p -- "$target" "$temporary" || exit 1; fi
        cat > "$temporary" || exit 1
        [ ! -L "$target" ] && [ ! -d "$target" ] || exit 1
        \(check)
        \(commit)
        """
    }
}
