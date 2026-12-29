import Foundation

/// 对 `git` 命令行的封装。所有跟仓库的交互都从这里走。
///
/// 为什么是命令行而不是 libgit2：工作树（worktree）是 Arvello 的主线功能，而 libgit2
/// 对它的支持一直不完整（`git worktree add` 的一堆语义要自己重实现）。命令行版本
/// 由 git 官方维护、跟用户终端里的行为完全一致，porcelain 输出格式也有向后兼容承诺。
/// 代价是每次调用都要 fork 一个进程，但这个开销（几毫秒）在 GUI 的刷新频率下无所谓。
///
/// 执行通道是可插拔的（`CommandTransport`）：本地走子进程，远程服务器走 ssh。
/// 远端的 git 输出格式与本地一致，所以这个类型里的解析逻辑对两种通道通用。
struct GitClient: Sendable {
    let transport: any CommandTransport
    private var recorder: (history: GitOperationHistory, repository: RepoID, session: UUID)?

    func recording(_ history: GitOperationHistory, repository: RepoID, session: UUID) -> Self {
        var client = self
        client.recorder = (history, repository, session)
        return client
    }

    /// 每条命令额外带上的 `-c` 配置（形如 `user.name=Jamie`，构造时展开成参数对）。
    /// 唯一的来源是 `withIdentityFallback`：远程服务器没配 user.name/user.email
    /// 时注入本机身份，提交、变基这类要写提交人的操作才不会在服务器上直接报
    /// "Committer identity unknown"。
    let configurationArguments: [String]

    /// 每条命令都带上的全局参数。
    static let globalArguments = [
        // 非 ASCII 路径不做八进制转义。不加这个，中文文件名在状态和 diff 里
        // 会变成 `\344\270\255\346\226\207` 这种没法看的东西。
        "-c", "core.quotePath=false",
        // 永不输出 ANSI 颜色码。用户如果在 ~/.gitconfig 里写了 color.ui=always，
        // 不覆盖的话所有解析器都会被转义序列打乱。
        "-c", "color.ui=false",
        // 只读查询不去抢索引锁。GUI 会周期性刷新状态，而用户很可能同时在终端里
        // 跑 git —— 不加这个两边会互相锁死，终端那侧莫名其妙报 "index.lock exists"。
        "--no-optional-locks",
        // 不让 git 顺手跑后台垃圾回收。那个 `git gc --auto` 会继承我们的 stdout
        // 管道并活上好几分钟，把一条本该瞬间返回的命令拖成几分钟（详见 ProcessRunner.drain）。
        // 仓库的 gc 交给用户自己在终端里做，GUI 不该偷偷占着仓库。
        "-c", "gc.auto=0"
    ]

    init(transport: any CommandTransport, configuration: [String] = []) {
        self.transport = transport
        self.configurationArguments = configuration.flatMap { ["-c", $0] }
    }

    /// 本地执行的旧入口，保留成员式初始化的形状（测试和既有调用方在用）。
    init(executable: URL, environment: [String: String]) {
        self.init(transport: LocalTransport(executable: executable, environment: environment))
    }

    static func resolve() async throws -> GitClient {
        guard let executable = await ToolLocator.shared.locate("git") else {
            throw ArvelloError.gitNotFound
        }
        return GitClient(
            executable: executable,
            environment: await ToolLocator.shared.childEnvironment()
        )
    }

    /// 绑定到一台远程服务器的客户端。git 命令在服务器上执行，
    /// 传入的目录路径按远端绝对路径解释。
    ///
    /// 服务器常常没配 user.name/user.email —— 它只是台开发机，用户从没在上面
    /// 直接提交过，`git commit` 一跑就报 "Committer identity unknown"。这里把
    /// 缺口用本机身份补上：用户在 Arvello 里点的提交，署名理应是用户自己。
    /// 探查以 `repoRoot` 为工作目录，仓库级的身份配置（有人给单个项目配独立
    /// 身份）也在视野里，不会被误当缺失而覆盖。
    static func remote(
        _ server: RemoteServer,
        sshExecutable: URL,
        identityFallbackFrom local: GitClient?,
        probingRepoAt repoRoot: URL
    ) async -> GitClient {
        let client = GitClient(transport: SSHTransport(sshExecutable: sshExecutable, server: server))
        guard let local else { return client }
        return await client.withIdentityFallback(from: local, probingRepoAt: repoRoot)
    }

    /// 用 `local`（本机客户端）的 user.name/user.email 补齐这个客户端在
    /// `repoRoot` 里缺的身份，返回补齐后的新客户端。只补缺失的键 —— 远端
    /// 自己配过的不覆盖，那台机器可能有意用另一个身份。注入走命令行 `-c`，
    /// 只在单条命令里生效，不往远端写任何配置文件。
    func withIdentityFallback(from local: GitClient, probingRepoAt repoRoot: URL) async -> GitClient {
        // 探查没跑成（连接断了之类）时拿不到远端事实，宁可不动：把远端特意
        // 配的身份顶掉，比让 git 报它原本的错误更糟。本机侧固定读家目录 ——
        // 「本机身份」指的就是用户的全局配置。
        guard let remoteIdentity = await Self.identityConfig(of: self, in: repoRoot.path),
              let localIdentity = await Self.identityConfig(
                  of: local, in: FileManager.default.homeDirectoryForCurrentUser.path
              ) else {
            return self
        }
        var configuration: [String] = []
        for key in ["user.name", "user.email"] where remoteIdentity[key] == nil {
            if let value = localIdentity[key] { configuration.append("\(key)=\(value)") }
        }
        return configuration.isEmpty
            ? self
            : GitClient(transport: transport, configuration: configuration)
    }

    /// 这个客户端在 `path` 下生效的 user.name/user.email（跟着工作目录走：
    /// 仓库级配置只有在仓库里才看得见）。确定没配置返回空字典；命令没跑
    /// 起来、探不出结论时返回 nil。
    private static func identityConfig(of client: GitClient, in path: String) async -> [String: String]? {
        // `--get-regexp` 找不到匹配时退出码是 1，跟「跑失败」要区分开。
        let arguments = Self.globalArguments + client.configurationArguments
            + ["config", "--get-regexp", #"^user\.(name|email)$"#]
        guard let result = try? await client.transport.runGit(
            arguments,
            worktreePath: path,
            timeout: ProcessRunner.localTimeout,
            standardInput: nil
        ), result.exitCode == 0 || result.exitCode == 1 else { return nil }
        var values: [String: String] = [:]
        for line in result.stdout.components(separatedBy: "\n") {
            // 行形如 `user.name Jamie Yang`。名字里可以有任意空格，只在第一个
            // 空格处切。
            guard let space = line.firstIndex(of: " ") else { continue }
            let key = String(line[line.startIndex..<space]).trimmingCharacters(in: .whitespaces)
            let value = String(line[line.index(after: space)...]).trimmingCharacters(in: .whitespaces)
            guard key == "user.name" || key == "user.email", !value.isEmpty else { continue }
            values[key] = value
        }
        return values
    }

    // MARK: - 底层调用

    @discardableResult
    func run(
        _ arguments: [String],
        in directory: URL,
        timeout: Double = ProcessRunner.localTimeout,
        recovery: BranchCleanupPlan? = nil
    ) async throws -> String {
        let result = try await runRaw(arguments, in: directory, timeout: timeout, recovery: recovery)
        try ensureSuccess(result, arguments: arguments)
        return result.stdout
    }

    func runRaw(
        _ arguments: [String],
        in directory: URL,
        timeout: Double = ProcessRunner.localTimeout,
        standardInput: Data? = nil,
        recovery: BranchCleanupPlan? = nil
    ) async throws -> CommandResult {
        func execute() async throws -> CommandResult {
            try await transport.runGit(
                Self.globalArguments + configurationArguments + arguments,
                worktreePath: directory.path,
                timeout: timeout,
                standardInput: standardInput
            )
        }
        guard let recorder, let title = GitOperationHistory.title(for: arguments) else {
            return try await execute()
        }
        let entry = GitOperationHistory.Entry(repository: recorder.repository, session: recorder.session,
                                              directory: directory, title: title)
        await recorder.history.begin(entry)
        do {
            try Task.checkCancellation()
            let result = try await execute()
            await recorder.history.finish(entry.id, outcome: result.isSuccess ? .success : .failure(result.exitCode),
                                          recovery: recovery)
            return result
        } catch {
            await recorder.history.finish(entry.id, outcome: error is CancellationError ? .cancelled : .failure(nil))
            throw error
        }
    }

    /// 与 `ProcessRunner.runChecked` 同一套错误语义：非零退出抛
    /// `CommandFailure`，报错优先 stderr，stderr 空时退回 stdout。
    func ensureSuccess(
        _ result: CommandResult, arguments: [String], includeStdout: Bool = false
    ) throws {
        guard !result.isSuccess else { return }
        let message = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        let stdout = result.trimmedStdout
        let output = if message.isEmpty {
            stdout
        } else if includeStdout, !stdout.isEmpty {
            message + "\n" + stdout
        } else {
            message
        }
        throw CommandFailure(
            executable: transport.label,
            arguments: arguments,
            exitCode: result.exitCode,
            output: output
        )
    }

    /// 跑一条允许失败的命令，只关心「成功了没」。用于探测性查询。
    func succeeds(_ arguments: [String], in directory: URL) async -> Bool {
        let result = try? await runRaw(arguments, in: directory)
        return result?.isSuccess ?? false
    }

    // MARK: - 文件原语（转发到传输层）

    /// diff 面板编辑、冲突重写这些「git 之外」的文件操作用。
    /// 本地走 FileManager，远程走同一条 ssh 连接。
    func fileExists(atPath path: String) async -> Bool {
        await transport.fileExists(atPath: path)
    }

    func directoryExists(atPath path: String) async -> Bool {
        await transport.directoryExists(atPath: path)
    }

    func readData(atPath path: String) async -> Data? {
        await transport.readData(atPath: path)
    }

    func writeData(_ data: Data, toPath path: String, atomic: Bool) async throws {
        try await transport.writeData(data, toPath: path, atomic: atomic)
    }

    func modificationDate(atPath path: String) async -> Date? {
        await transport.modificationDate(atPath: path)
    }

    func createDirectory(atPath path: String) async throws {
        try await transport.createDirectory(atPath: path)
    }

    // MARK: - 仓库识别

    /// 找到某个路径所属仓库的主工作树根目录。不是仓库则返回 nil。
    func repositoryRoot(for directory: URL) async -> URL? {
        // `--show-toplevel` 给的是**当前工作树**的根；要拿仓库本体得走 common-dir。
        guard let commonDir = try? await run(
            ["rev-parse", "--path-format=absolute", "--git-common-dir"], in: directory
        ).trimmingCharacters(in: .whitespacesAndNewlines), !commonDir.isEmpty else {
            return nil
        }

        let common = URL(fileURLWithPath: commonDir).arvelloResolved
        // 普通仓库的 common dir 是 `<root>/.git`，裸仓库就是仓库目录本身。
        if common.lastPathComponent == ".git" {
            return common.deletingLastPathComponent()
        }
        return common
    }

    /// 仓库的唯一标识：共享的 `.git` 目录路径。同一仓库的所有工作树都指向它，
    /// 所以可以用来判断「这两个目录是不是同一个仓库」。
    func commonDirectory(for directory: URL) async -> URL? {
        guard let path = try? await run(
            ["rev-parse", "--path-format=absolute", "--git-common-dir"], in: directory
        ).trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty else {
            return nil
        }
        return URL(fileURLWithPath: path).arvelloResolved
    }
}

/// Arvello 自己抛出的错误，跟子进程失败区分开。
enum ArvelloError: LocalizedError, Sendable {
    case gitNotFound
    case sshNotFound
    case ghNotFound
    case ghNotAuthenticated
    case notARepository(URL)
    case noGitHubRemote
    case worktreePathExists(URL)
    case branchAlreadyCheckedOut(branch: String, worktree: URL)
    case operationNotSteppable(RepositoryOperation)
    /// GitHub Actions 不支持 GitLab 的单任务取消和手动任务。
    case jobControlUnsupported
    /// GitHub 的手动触发要指定 workflow 文件，不支持按 ref 直接跑。
    case pipelineRunUnsupported
    /// 没有找到停在目标分支上的工作树。（本地合并 PR 用）
    case noWorktreeOnBranch(String)
    /// 目标工作树还有未提交的改动，直接合并可能把两摊事情搅在一起。
    case worktreeDirty(String)

    var errorDescription: String? {
        switch self {
        case .gitNotFound:
            String(localized: "找不到 git。请先安装 Xcode 命令行工具：在终端里运行 xcode-select --install")
        case .sshNotFound:
            String(localized: "找不到 ssh。远程服务器功能需要系统自带的 ssh（/usr/bin/ssh）。")
        case .ghNotFound:
            String(localized: "找不到 GitHub CLI。PR 功能需要它：brew install gh")
        case .ghNotAuthenticated:
            String(localized: "GitHub CLI 尚未登录。请在终端里运行 gh auth login")
        case .notARepository(let url):
            String(localized: "\(url.lastPathComponent) 不是一个 git 仓库")
        case .noGitHubRemote:
            String(localized: "这个仓库没有 GitHub 远端，无法使用 PR 功能")
        case .worktreePathExists(let url):
            String(localized: "目录已存在：\(url.path)")
        case .branchAlreadyCheckedOut(let branch, let worktree):
            String(localized: "分支 \(branch) 已经在工作树「\(worktree.lastPathComponent)」里检出了。git 不允许同一分支同时存在于两个工作树。")
        case .jobControlUnsupported:
            String(localized: "此平台不支持单独取消或手动启动任务。")
        case .pipelineRunUnsupported:
            String(localized: "请先选择支持手动触发的 GitHub Actions 工作流。")
        case .noWorktreeOnBranch(let branch):
            String(localized: "没有找到停在「\(branch)」分支上的工作树。请先检出或创建一个「\(branch)」的工作树，再在本地合并。")
        case .worktreeDirty(let name):
            String(localized: "工作树「\(name)」还有未提交的改动。先提交或贮藏它们，再在本地合并。")
        case .operationNotSteppable(let operation):
            String(localized: "\(operation.label)的状态无法从 Arvello 里继续或中止，请在终端处理。")
        }
    }
}
