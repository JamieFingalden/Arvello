import CryptoKit
import Foundation

/// 单个文件复制规则：把主工作树里的本地文件复制到新建工作树中。
struct WorktreeFileCopyRule: Codable, Hashable, Sendable {
    var source: String
    var target: String
    var overwrite: Bool
    var optional: Bool

    init(
        source: String,
        target: String? = nil,
        overwrite: Bool = false,
        optional: Bool = true
    ) {
        self.source = source
        self.target = target ?? source
        self.overwrite = overwrite
        self.optional = optional
    }

    private enum CodingKeys: String, CodingKey {
        case source
        case target
        case overwrite
        case optional
    }

    /// 兼容字符串简写（例如 `".env"`）与完整对象写法。
    init(from decoder: Decoder) throws {
        if let single = try? decoder.singleValueContainer(),
           let path = try? single.decode(String.self) {
            self.init(source: path)
            return
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let source = try container.decode(String.self, forKey: .source)
        let target = try container.decodeIfPresent(String.self, forKey: .target) ?? source
        let overwrite = try container.decodeIfPresent(Bool.self, forKey: .overwrite) ?? false
        let optional = try container.decodeIfPresent(Bool.self, forKey: .optional) ?? true
        self.init(source: source, target: target, overwrite: overwrite, optional: optional)
    }
}

/// 单个符号链接规则：在新工作树中创建指向主工作树路径的软链接。
struct WorktreeSymlinkRule: Codable, Hashable, Sendable {
    var source: String
    var target: String
    var optional: Bool

    init(source: String, target: String? = nil, optional: Bool = true) {
        self.source = source
        self.target = target ?? source
        self.optional = optional
    }

    private enum CodingKeys: String, CodingKey {
        case source
        case target
        case optional
    }

    /// 兼容字符串简写（例如 `".venv"`）与完整对象写法。
    init(from decoder: Decoder) throws {
        if let single = try? decoder.singleValueContainer(),
           let path = try? single.decode(String.self) {
            self.init(source: path)
            return
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let source = try container.decode(String.self, forKey: .source)
        let target = try container.decodeIfPresent(String.self, forKey: .target) ?? source
        let optional = try container.decodeIfPresent(Bool.self, forKey: .optional) ?? true
        self.init(source: source, target: target, optional: optional)
    }
}

/// 一条环境准备或清理命令的声明。
struct WorktreeCommandSpec: Codable, Hashable, Sendable, Identifiable {
    var id: String
    var name: String
    var command: String
    var timeoutSeconds: Int
    var continueOnError: Bool

    init(
        id: String? = nil,
        name: String? = nil,
        command: String,
        timeoutSeconds: Int = 300,
        continueOnError: Bool = false
    ) {
        let trimmedName = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedName = trimmedName.isEmpty ? command : trimmedName
        self.name = resolvedName
        self.command = command
        self.timeoutSeconds = timeoutSeconds
        self.continueOnError = continueOnError
        self.id = id ?? Self.stableID(
            name: resolvedName,
            command: command,
            timeoutSeconds: timeoutSeconds,
            continueOnError: continueOnError
        )
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case command
        case timeoutSeconds
        case continueOnError
    }

    /// 兼容字符串简写（例如 `"npm ci"`）与完整对象写法。
    init(from decoder: Decoder) throws {
        if let single = try? decoder.singleValueContainer(),
           let command = try? single.decode(String.self) {
            self.init(command: command)
            return
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let id = try container.decodeIfPresent(String.self, forKey: .id)
        let command = try container.decode(String.self, forKey: .command)
        let name = try container.decodeIfPresent(String.self, forKey: .name)
        let timeoutSeconds = try container.decodeIfPresent(Int.self, forKey: .timeoutSeconds) ?? 300
        let continueOnError = try container.decodeIfPresent(Bool.self, forKey: .continueOnError) ?? false
        self.init(
            id: id,
            name: name,
            command: command,
            timeoutSeconds: timeoutSeconds,
            continueOnError: continueOnError
        )
    }

    /// 根据命令内容生成稳定的标识，便于 UI 勾选状态与等价比较保持确定。
    static func stableID(
        name: String,
        command: String,
        timeoutSeconds: Int,
        continueOnError: Bool
    ) -> String {
        let payload = "\(name)\0\(command)\0\(timeoutSeconds)\0\(continueOnError)"
        let digest = SHA256.hash(data: Data(payload.utf8))
        return "cmd-" + digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}

/// 生命周期治理相关的仓库配置项。
struct WorktreeLifecycleConfig: Codable, Hashable, Sendable {
    static let defaultStaleDays = 14
    static let defaultProtectedBranches = ["main", "master", "develop"]

    var staleDays: Int?
    var protectedBranches: [String]?

    init(staleDays: Int? = nil, protectedBranches: [String]? = nil) {
        self.staleDays = staleDays
        self.protectedBranches = protectedBranches
    }

    /// 实际生效的过期天数阈值（保证至少为 1 天）。
    var effectiveStaleDays: Int {
        max(1, staleDays ?? Self.defaultStaleDays)
    }

    /// 实际生效的受保护分支列表。
    var effectiveProtectedBranches: [String] {
        if let protectedBranches, !protectedBranches.isEmpty {
            return protectedBranches
        }
        return Self.defaultProtectedBranches
    }
}

/// 仓库级工作树环境配置文件 `.arvello/worktree.json` 的结构定义。
struct WorktreeEnvConfig: Codable, Equatable, Sendable {
    static let relativeConfigPath = ".arvello/worktree.json"
    static let currentSchemaVersion = 1

    var schemaVersion: Int
    var autoPrepare: Bool
    var copyFiles: [WorktreeFileCopyRule]
    var symlinkPaths: [WorktreeSymlinkRule]
    var setupCommands: [WorktreeCommandSpec]
    var teardownCommands: [WorktreeCommandSpec]
    var lifecycle: WorktreeLifecycleConfig

    /// 标记 JSON 中是否显式声明了 `setupCommands` 字段（即使是空数组 `[]`）。
    /// 显式声明后不再静默叠加自动探测命令，避免违背项目配置意图。
    var hasExplicitSetupCommands: Bool

    init(
        schemaVersion: Int = Self.currentSchemaVersion,
        autoPrepare: Bool = true,
        copyFiles: [WorktreeFileCopyRule] = [],
        symlinkPaths: [WorktreeSymlinkRule] = [],
        setupCommands: [WorktreeCommandSpec] = [],
        teardownCommands: [WorktreeCommandSpec] = [],
        lifecycle: WorktreeLifecycleConfig = .init(),
        hasExplicitSetupCommands: Bool? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.autoPrepare = autoPrepare
        self.copyFiles = copyFiles
        self.symlinkPaths = symlinkPaths
        self.setupCommands = setupCommands
        self.teardownCommands = teardownCommands
        self.lifecycle = lifecycle
        self.hasExplicitSetupCommands = hasExplicitSetupCommands ?? !setupCommands.isEmpty
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case autoPrepare
        case copyFiles
        case symlinkPaths
        case setupCommands
        case teardownCommands
        case lifecycle
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? Self.currentSchemaVersion
        autoPrepare = try container.decodeIfPresent(Bool.self, forKey: .autoPrepare) ?? true
        copyFiles = try container.decodeIfPresent([WorktreeFileCopyRule].self, forKey: .copyFiles) ?? []
        symlinkPaths = try container.decodeIfPresent([WorktreeSymlinkRule].self, forKey: .symlinkPaths) ?? []
        hasExplicitSetupCommands = container.contains(.setupCommands)
        setupCommands = try container.decodeIfPresent([WorktreeCommandSpec].self, forKey: .setupCommands) ?? []
        teardownCommands = try container.decodeIfPresent([WorktreeCommandSpec].self, forKey: .teardownCommands) ?? []
        lifecycle = try container.decodeIfPresent(WorktreeLifecycleConfig.self, forKey: .lifecycle) ?? .init()
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schemaVersion, forKey: .schemaVersion)
        try container.encode(autoPrepare, forKey: .autoPrepare)
        try container.encode(copyFiles, forKey: .copyFiles)
        try container.encode(symlinkPaths, forKey: .symlinkPaths)
        // 仅在显式声明或非空时输出 setupCommands，保证反序列化后保留“是否显式声明”语义。
        if hasExplicitSetupCommands || !setupCommands.isEmpty {
            try container.encode(setupCommands, forKey: .setupCommands)
        }
        try container.encode(teardownCommands, forKey: .teardownCommands)
        try container.encode(lifecycle, forKey: .lifecycle)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.schemaVersion == rhs.schemaVersion
            && lhs.autoPrepare == rhs.autoPrepare
            && lhs.copyFiles == rhs.copyFiles
            && lhs.symlinkPaths == rhs.symlinkPaths
            && lhs.setupCommands == rhs.setupCommands
            && lhs.teardownCommands == rhs.teardownCommands
            && lhs.lifecycle == rhs.lifecycle
    }

    static func decode(from data: Data) throws -> WorktreeEnvConfig {
        try JSONDecoder().decode(WorktreeEnvConfig.self, from: data)
    }

    func encodedJSON() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }
}

/// 仅保存在本机 UserDefaults 中的仓库覆盖配置，不污染仓库文件。
struct WorktreeEnvLocalOverride: Codable, Equatable, Sendable {
    var autoPrepare: Bool?
    var copyFiles: [WorktreeFileCopyRule]
    var symlinkPaths: [WorktreeSymlinkRule]
    var setupCommands: [WorktreeCommandSpec]
    var teardownCommands: [WorktreeCommandSpec]
    var staleDays: Int?
    var protectedBranches: [String]?

    init(
        autoPrepare: Bool? = nil,
        copyFiles: [WorktreeFileCopyRule] = [],
        symlinkPaths: [WorktreeSymlinkRule] = [],
        setupCommands: [WorktreeCommandSpec] = [],
        teardownCommands: [WorktreeCommandSpec] = [],
        staleDays: Int? = nil,
        protectedBranches: [String]? = nil
    ) {
        self.autoPrepare = autoPrepare
        self.copyFiles = copyFiles
        self.symlinkPaths = symlinkPaths
        self.setupCommands = setupCommands
        self.teardownCommands = teardownCommands
        self.staleDays = staleDays
        self.protectedBranches = protectedBranches
    }

    private enum CodingKeys: String, CodingKey {
        case autoPrepare
        case copyFiles
        case symlinkPaths
        case setupCommands
        case teardownCommands
        case staleDays
        case protectedBranches
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        autoPrepare = try container.decodeIfPresent(Bool.self, forKey: .autoPrepare)
        copyFiles = try container.decodeIfPresent([WorktreeFileCopyRule].self, forKey: .copyFiles) ?? []
        symlinkPaths = try container.decodeIfPresent([WorktreeSymlinkRule].self, forKey: .symlinkPaths) ?? []
        setupCommands = try container.decodeIfPresent([WorktreeCommandSpec].self, forKey: .setupCommands) ?? []
        teardownCommands = try container.decodeIfPresent([WorktreeCommandSpec].self, forKey: .teardownCommands) ?? []
        staleDays = try container.decodeIfPresent(Int.self, forKey: .staleDays)
        protectedBranches = try container.decodeIfPresent([String].self, forKey: .protectedBranches)
    }

    var isEmpty: Bool {
        autoPrepare == nil
            && copyFiles.isEmpty
            && symlinkPaths.isEmpty
            && setupCommands.isEmpty
            && teardownCommands.isEmpty
            && staleDays == nil
            && protectedBranches == nil
    }
}

/// 合并「项目配置」与「本机仓库覆盖」后的最终配置快照。
struct ResolvedWorktreeEnvConfig: Equatable, Sendable {
    var projectConfig: WorktreeEnvConfig?
    var projectConfigError: String?
    var localOverride: WorktreeEnvLocalOverride
    var autoPrepare: Bool
    var copyFiles: [WorktreeFileCopyRule]
    var symlinkPaths: [WorktreeSymlinkRule]
    var setupCommands: [WorktreeCommandSpec]
    var teardownCommands: [WorktreeCommandSpec]
    var lifecycle: WorktreeLifecycleConfig

    var projectConfigHasExplicitSetupCommands: Bool {
        projectConfig?.hasExplicitSetupCommands ?? false
    }

    var hasProjectConfig: Bool {
        projectConfig != nil
    }

    var hasLocalOverride: Bool {
        !localOverride.isEmpty
    }
}

/// 管理本机仓库级环境覆盖及项目 `.arvello/worktree.json` 的读取与合并。
struct WorktreeEnvLocalOverrideStore: Sendable {
    static let globalAutoPrepareKey = "arvello.worktree.defaultAutoPrepare"

    private nonisolated(unsafe) let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// 全局默认的「创建工作树后自动准备环境」开关。
    var defaultAutoPrepare: Bool {
        get { defaults.object(forKey: Self.globalAutoPrepareKey) as? Bool ?? true }
        nonmutating set { defaults.set(newValue, forKey: Self.globalAutoPrepareKey) }
    }

    private func context(for repoID: RepoID) -> LocalContext<WorktreeEnvLocalOverride> {
        LocalContext(defaults: defaults, parts: [String(localized: "工作树环境覆盖"), repoID.identityKey])
    }

    func load(for repoID: RepoID) -> WorktreeEnvLocalOverride? {
        context(for: repoID).read()
    }

    func save(_ override: WorktreeEnvLocalOverride?, for repoID: RepoID) {
        guard let override, !override.isEmpty else {
            context(for: repoID).save(nil)
            return
        }
        context(for: repoID).save(override)
    }

    func clear(for repoID: RepoID) {
        context(for: repoID).save(nil)
    }

    /// 读取仓库级 `.arvello/worktree.json`（兼容本地与 SSH 远程）。
    static func loadProjectConfig(
        repoRoot: URL,
        git: GitClient
    ) async -> (config: WorktreeEnvConfig?, error: String?) {
        let configPath = repoRoot.appendingPathComponent(WorktreeEnvConfig.relativeConfigPath).path
        guard let data = await git.readData(atPath: configPath) else {
            return (nil, nil)
        }
        do {
            return (try WorktreeEnvConfig.decode(from: data), nil)
        } catch {
            return (nil, String(localized: "解析 \(WorktreeEnvConfig.relativeConfigPath) 失败：\(error.localizedDescription)"))
        }
    }

    /// 将仓库级配置写入 `.arvello/worktree.json`（自动创建 `.arvello` 目录）。
    static func saveProjectConfig(
        _ config: WorktreeEnvConfig,
        repoRoot: URL,
        git: GitClient
    ) async throws {
        let dirPath = repoRoot.appendingPathComponent(".arvello").path
        let filePath = repoRoot.appendingPathComponent(WorktreeEnvConfig.relativeConfigPath).path
        try await git.createDirectory(atPath: dirPath)
        let data = try config.encodedJSON()
        try await git.writeData(data, toPath: filePath, atomic: true)
    }

    /// 按优先级合并：`自动探测默认方案` < `.arvello/worktree.json` < `本机仓库覆盖`。
    static func merge(
        projectConfig: WorktreeEnvConfig?,
        projectConfigError: String? = nil,
        localOverride: WorktreeEnvLocalOverride?,
        defaultAutoPrepare: Bool = true
    ) -> ResolvedWorktreeEnvConfig {
        let override = localOverride ?? WorktreeEnvLocalOverride()
        let autoPrepare = override.autoPrepare ?? projectConfig?.autoPrepare ?? defaultAutoPrepare

        // 按规范化目标路径去重，后者（本机覆盖）优先覆盖前者（项目配置）。
        let copyFiles = mergeByTarget(
            primary: projectConfig?.copyFiles ?? [],
            overlay: override.copyFiles,
            target: \.target
        )
        let symlinkPaths = mergeByTarget(
            primary: projectConfig?.symlinkPaths ?? [],
            overlay: override.symlinkPaths,
            target: \.target
        )
        let setupCommands = (projectConfig?.setupCommands ?? []) + override.setupCommands
        let teardownCommands = (projectConfig?.teardownCommands ?? []) + override.teardownCommands
        let lifecycle = WorktreeLifecycleConfig(
            staleDays: override.staleDays ?? projectConfig?.lifecycle.staleDays,
            protectedBranches: override.protectedBranches ?? projectConfig?.lifecycle.protectedBranches
        )

        return ResolvedWorktreeEnvConfig(
            projectConfig: projectConfig,
            projectConfigError: projectConfigError,
            localOverride: override,
            autoPrepare: autoPrepare,
            copyFiles: copyFiles,
            symlinkPaths: symlinkPaths,
            setupCommands: setupCommands,
            teardownCommands: teardownCommands,
            lifecycle: lifecycle
        )
    }

    /// 加载某仓库最终生效的工作树环境配置。
    static func loadEffective(
        for repoID: RepoID,
        repoRoot: URL,
        git: GitClient
    ) async -> ResolvedWorktreeEnvConfig {
        await loadEffective(for: repoID, repoRoot: repoRoot, git: git, store: .init())
    }

    static func loadEffective(
        for repoID: RepoID,
        repoRoot: URL,
        git: GitClient,
        store: WorktreeEnvLocalOverrideStore
    ) async -> ResolvedWorktreeEnvConfig {
        let (projectConfig, error) = await loadProjectConfig(repoRoot: repoRoot, git: git)
        let localOverride = store.load(for: repoID)
        return merge(
            projectConfig: projectConfig,
            projectConfigError: error,
            localOverride: localOverride,
            defaultAutoPrepare: store.defaultAutoPrepare
        )
    }

    private static func mergeByTarget<Rule>(
        primary: [Rule],
        overlay: [Rule],
        target: KeyPath<Rule, String>
    ) -> [Rule] {
        var result: [Rule] = []
        var indexByKey: [String: Int] = [:]
        for rule in primary + overlay {
            let raw = rule[keyPath: target]
            let key = (try? WorktreePathGuard.validateRelativePath(raw)) ?? raw
            if let existingIndex = indexByKey[key] {
                result[existingIndex] = rule
            } else {
                indexByKey[key] = result.count
                result.append(rule)
            }
        }
        return result
    }
}
