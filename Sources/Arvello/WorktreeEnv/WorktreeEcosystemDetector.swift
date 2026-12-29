import Foundation

/// 自动探测到的项目生态环境与本地忽略配置。
struct DetectedWorktreeEnvironment: Equatable, Sendable {
    var ecosystems: [String]
    var ignoredCopyFiles: [WorktreeFileCopyRule]
    var setupCommands: [WorktreeCommandSpec]
    var detectedMarkerFiles: [String]

    init(
        ecosystems: [String] = [],
        ignoredCopyFiles: [WorktreeFileCopyRule] = [],
        setupCommands: [WorktreeCommandSpec] = [],
        detectedMarkerFiles: [String] = []
    ) {
        self.ecosystems = ecosystems
        self.ignoredCopyFiles = ignoredCopyFiles
        self.setupCommands = setupCommands
        self.detectedMarkerFiles = detectedMarkerFiles
    }

    static let empty = DetectedWorktreeEnvironment()
}

/// 准备计划中的单个可执行步骤。
struct WorktreePreparationStep: Identifiable, Hashable, Sendable {
    enum Kind: Hashable, Sendable {
        case copyFile(WorktreeFileCopyRule)
        case symlink(WorktreeSymlinkRule)
        case command(WorktreeCommandSpec)
    }

    enum Source: String, Hashable, Sendable {
        case projectConfig
        case localOverride
        case autoDetected

        var label: String {
            switch self {
            case .projectConfig: String(localized: "项目配置")
            case .localOverride: String(localized: "本机覆盖")
            case .autoDetected: String(localized: "自动探测")
            }
        }
    }

    var id: String
    var kind: Kind
    var source: Source
    var isEnabled: Bool

    init(id: String? = nil, kind: Kind, source: Source, isEnabled: Bool = true) {
        self.kind = kind
        self.source = source
        self.isEnabled = isEnabled
        self.id = id ?? Self.makeID(kind: kind, source: source)
    }

    var commandSpec: WorktreeCommandSpec? {
        if case .command(let spec) = kind { return spec }
        return nil
    }

    var isCommand: Bool {
        if case .command = kind { return true }
        return false
    }

    var title: String {
        switch kind {
        case .copyFile(let rule):
            return rule.source == rule.target
                ? String(localized: "复制 \(rule.source)")
                : String(localized: "复制 \(rule.source) → \(rule.target)")
        case .symlink(let rule):
            return rule.source == rule.target
                ? String(localized: "链接 \(rule.source)")
                : String(localized: "链接 \(rule.source) → \(rule.target)")
        case .command(let spec):
            return spec.name
        }
    }

    var detail: String {
        switch kind {
        case .copyFile(let rule):
            var parts = [rule.overwrite ? String(localized: "允许覆盖") : String(localized: "已存在则跳过")]
            if rule.optional { parts.append(String(localized: "缺失时跳过")) }
            return parts.joined(separator: " · ")
        case .symlink(let rule):
            return rule.optional ? String(localized: "符号链接 · 缺失时跳过") : String(localized: "符号链接")
        case .command(let spec):
            return spec.command
        }
    }

    private static func makeID(kind: Kind, source: Source) -> String {
        switch kind {
        case .copyFile(let rule):
            return "copy:\(source.rawValue):\(rule.source)->\(rule.target)"
        case .symlink(let rule):
            return "symlink:\(source.rawValue):\(rule.source)->\(rule.target)"
        case .command(let spec):
            return "cmd:\(source.rawValue):\(spec.id)"
        }
    }
}

/// 一次工作树环境准备的完整执行计划。
struct WorktreePreparationPlan: Equatable, Sendable {
    var steps: [WorktreePreparationStep]
    var requiresTrust: Bool
    var trustFingerprint: String?
    var detectedEcosystems: [String]

    init(
        steps: [WorktreePreparationStep] = [],
        requiresTrust: Bool = false,
        trustFingerprint: String? = nil,
        detectedEcosystems: [String] = []
    ) {
        self.steps = steps
        self.requiresTrust = requiresTrust
        self.trustFingerprint = trustFingerprint
        self.detectedEcosystems = detectedEcosystems
    }

    static let empty = WorktreePreparationPlan()

    var enabledSteps: [WorktreePreparationStep] {
        steps.filter(\.isEnabled)
    }

    var commands: [WorktreeCommandSpec] {
        enabledSteps.compactMap(\.commandSpec)
    }

    var isEmpty: Bool {
        steps.isEmpty
    }

    /// 切换单个步骤的启用状态并重算命令信任指纹。
    func togglingStep(
        id: String,
        repoID: RepoID,
        trustStore: WorktreeTrustStore = .init()
    ) -> WorktreePreparationPlan {
        var copy = self
        guard let index = copy.steps.firstIndex(where: { $0.id == id }) else { return copy }
        copy.steps[index].isEnabled.toggle()
        return copy.recomputingTrust(repoID: repoID, trustStore: trustStore)
    }

    /// 重新根据当前启用的命令列表计算信任指纹与待信任状态。
    func recomputingTrust(
        repoID: RepoID,
        trustStore: WorktreeTrustStore = .init()
    ) -> WorktreePreparationPlan {
        var copy = self
        let enabledCommands = copy.commands
        if enabledCommands.isEmpty {
            copy.trustFingerprint = nil
            copy.requiresTrust = false
        } else {
            let fingerprint = WorktreeTrustStore.fingerprint(repoID: repoID, commands: enabledCommands)
            copy.trustFingerprint = fingerprint
            copy.requiresTrust = !trustStore.isTrusted(repoID: repoID, fingerprint: fingerprint)
        }
        return copy
    }
}

/// 常见项目生态与忽略配置文件自动探测器。
enum WorktreeEcosystemDetector {
    /// 主工作树根目录下常见的本地忽略配置文件候选列表。
    static let candidateIgnoredConfigFiles = [
        ".env",
        ".env.local",
        ".env.development",
        ".env.development.local",
        ".env.test.local",
        ".npmrc",
        "local.properties"
    ]

    /// 全部生态特征文件候选列表。
    static let candidateMarkerFiles = [
        "Package.swift",
        "pnpm-lock.yaml",
        "yarn.lock",
        "bun.lockb",
        "bun.lock",
        "package-lock.json",
        "package.json",
        "uv.lock",
        "poetry.lock",
        "Pipfile.lock",
        "Cargo.toml",
        "go.mod",
        "Podfile",
        "Gemfile.lock",
        ".gitmodules"
    ]

    /// 探测仓库生态与被 Git 忽略的本地配置文件。
    /// 特征文件与忽略文件合并为单次 `existingPaths` 调用，SSH 下仅产生 1 次探测往返。
    static func detect(in repoRoot: URL, git: GitClient) async -> DetectedWorktreeEnvironment {
        let relativeCandidates = candidateIgnoredConfigFiles + candidateMarkerFiles
        let fullPathByRelative = Dictionary(
            uniqueKeysWithValues: relativeCandidates.map { ($0, repoRoot.appendingPathComponent($0).path) }
        )
        let fullPaths = relativeCandidates.compactMap { fullPathByRelative[$0] }
        let existingFullPaths = (try? await git.transport.existingPaths(fullPaths)) ?? []
        let existingRelativePaths = Set(
            relativeCandidates.filter { rel in
                guard let full = fullPathByRelative[rel] else { return false }
                return existingFullPaths.contains(full)
            }
        )

        let existingEnvFiles = candidateIgnoredConfigFiles.filter { existingRelativePaths.contains($0) }
        var ignoredFiles = Set<String>()
        if !existingEnvFiles.isEmpty {
            ignoredFiles = await filterIgnoredFiles(existingEnvFiles, in: repoRoot, git: git)
        }

        return detect(existingRelativePaths: existingRelativePaths, ignoredFiles: ignoredFiles)
    }

    /// 纯函数版本：根据已存在的相对路径集合和已确认忽略的文件集合生成探测结果。
    static func detect(
        existingRelativePaths: Set<String>,
        ignoredFiles: Set<String>
    ) -> DetectedWorktreeEnvironment {
        let copyRules = candidateIgnoredConfigFiles
            .filter { existingRelativePaths.contains($0) && ignoredFiles.contains($0) }
            .map { WorktreeFileCopyRule(source: $0, target: $0, overwrite: false, optional: true) }

        var ecosystems: [String] = []
        var commands: [WorktreeCommandSpec] = []
        let markers = candidateMarkerFiles.filter { existingRelativePaths.contains($0) }

        // Swift
        if existingRelativePaths.contains("Package.swift") {
            ecosystems.append("Swift")
            commands.append(WorktreeCommandSpec(name: String(localized: "解析 Swift 依赖"), command: "swift package resolve"))
        }

        // Node.js（按锁文件优先级只选一项）
        if existingRelativePaths.contains("pnpm-lock.yaml") {
            ecosystems.append("Node.js (pnpm)")
            commands.append(WorktreeCommandSpec(name: String(localized: "安装 pnpm 依赖"), command: "pnpm install --frozen-lockfile"))
        } else if existingRelativePaths.contains("yarn.lock") {
            ecosystems.append("Node.js (Yarn)")
            commands.append(WorktreeCommandSpec(name: String(localized: "安装 Yarn 依赖"), command: "yarn install --frozen-lockfile"))
        } else if existingRelativePaths.contains("bun.lockb") || existingRelativePaths.contains("bun.lock") {
            ecosystems.append("Node.js (Bun)")
            commands.append(WorktreeCommandSpec(name: String(localized: "安装 Bun 依赖"), command: "bun install --frozen-lockfile"))
        } else if existingRelativePaths.contains("package-lock.json") {
            ecosystems.append("Node.js (npm)")
            commands.append(WorktreeCommandSpec(name: String(localized: "安装 npm 依赖"), command: "npm ci"))
        } else if existingRelativePaths.contains("package.json") {
            ecosystems.append("Node.js (npm)")
            commands.append(WorktreeCommandSpec(name: String(localized: "安装 npm 依赖"), command: "npm install"))
        }

        // Python（按锁文件优先级只选一项）
        if existingRelativePaths.contains("uv.lock") {
            ecosystems.append("Python (uv)")
            commands.append(WorktreeCommandSpec(name: String(localized: "同步 uv 依赖"), command: "uv sync"))
        } else if existingRelativePaths.contains("poetry.lock") {
            ecosystems.append("Python (Poetry)")
            commands.append(WorktreeCommandSpec(name: String(localized: "安装 Poetry 依赖"), command: "poetry install"))
        } else if existingRelativePaths.contains("Pipfile.lock") {
            ecosystems.append("Python (Pipenv)")
            commands.append(WorktreeCommandSpec(name: String(localized: "同步 Pipenv 依赖"), command: "pipenv sync"))
        }

        // Rust
        if existingRelativePaths.contains("Cargo.toml") {
            ecosystems.append("Rust")
            commands.append(WorktreeCommandSpec(name: String(localized: "预取 Rust 依赖"), command: "cargo fetch"))
        }

        // Go
        if existingRelativePaths.contains("go.mod") {
            ecosystems.append("Go")
            commands.append(WorktreeCommandSpec(name: String(localized: "下载 Go 模块"), command: "go mod download"))
        }

        // CocoaPods
        if existingRelativePaths.contains("Podfile") {
            ecosystems.append("CocoaPods")
            commands.append(WorktreeCommandSpec(name: String(localized: "安装 CocoaPods 依赖"), command: "pod install"))
        }

        // Ruby
        if existingRelativePaths.contains("Gemfile.lock") {
            ecosystems.append("Ruby")
            commands.append(WorktreeCommandSpec(name: String(localized: "安装 Ruby 依赖"), command: "bundle install"))
        }

        // Git Submodules
        if existingRelativePaths.contains(".gitmodules") {
            ecosystems.append("Git Submodules")
            commands.append(
                WorktreeCommandSpec(name: String(localized: "初始化 Git 子模块"), command: "git submodule update --init --recursive")
            )
        }

        return DetectedWorktreeEnvironment(
            ecosystems: ecosystems,
            ignoredCopyFiles: copyRules,
            setupCommands: commands,
            detectedMarkerFiles: markers
        )
    }

    /// 结合合并后的配置与自动探测结果生成可执行的准备计划。
    static func buildPlan(
        config: ResolvedWorktreeEnvConfig,
        detected: DetectedWorktreeEnvironment,
        repoID: RepoID,
        trustStore: WorktreeTrustStore = .init()
    ) -> WorktreePreparationPlan {
        var steps: [WorktreePreparationStep] = []

        // 1. 合并复制规则：自动探测 < 项目配置 < 本机覆盖（按规范化目标路径去重，高优先级覆盖低优先级）
        let mergedCopySteps = mergeStepsByTarget(
            autoDetected: detected.ignoredCopyFiles.map {
                WorktreePreparationStep(kind: .copyFile($0), source: .autoDetected)
            },
            projectConfig: (config.projectConfig?.copyFiles ?? []).map {
                WorktreePreparationStep(kind: .copyFile($0), source: .projectConfig)
            },
            localOverride: config.localOverride.copyFiles.map {
                WorktreePreparationStep(kind: .copyFile($0), source: .localOverride)
            },
            targetKey: { step in
                guard case .copyFile(let rule) = step.kind else { return step.id }
                return normalizedKey(rule.target)
            }
        )
        steps.append(contentsOf: mergedCopySteps)

        // 2. 合并软链接规则：项目配置 < 本机覆盖
        let mergedSymlinkSteps = mergeStepsByTarget(
            autoDetected: [],
            projectConfig: (config.projectConfig?.symlinkPaths ?? []).map {
                WorktreePreparationStep(kind: .symlink($0), source: .projectConfig)
            },
            localOverride: config.localOverride.symlinkPaths.map {
                WorktreePreparationStep(kind: .symlink($0), source: .localOverride)
            },
            targetKey: { step in
                guard case .symlink(let rule) = step.kind else { return step.id }
                return normalizedKey(rule.target)
            }
        )
        steps.append(contentsOf: mergedSymlinkSteps)

        // 3. 合并初始化命令：若项目配置显式声明了 setupCommands，则不再静默叠加自动探测命令。
        if config.projectConfigHasExplicitSetupCommands {
            for cmd in config.projectConfig?.setupCommands ?? [] {
                steps.append(WorktreePreparationStep(kind: .command(cmd), source: .projectConfig))
            }
        } else {
            for cmd in detected.setupCommands {
                steps.append(WorktreePreparationStep(kind: .command(cmd), source: .autoDetected))
            }
        }
        for cmd in config.localOverride.setupCommands {
            steps.append(WorktreePreparationStep(kind: .command(cmd), source: .localOverride))
        }

        let plan = WorktreePreparationPlan(
            steps: steps,
            requiresTrust: false,
            trustFingerprint: nil,
            detectedEcosystems: detected.ecosystems
        )
        return plan.recomputingTrust(repoID: repoID, trustStore: trustStore)
    }

    private static func filterIgnoredFiles(
        _ candidates: [String],
        in repoRoot: URL,
        git: GitClient
    ) async -> Set<String> {
        let arguments = ["check-ignore", "--"] + candidates
        guard let result = try? await git.runRaw(arguments, in: repoRoot),
              result.exitCode == 0 || result.exitCode == 1 else {
            return []
        }
        guard result.exitCode == 0 else { return [] }
        return Set(
            result.stdout
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        )
    }

    private static func normalizedKey(_ raw: String) -> String {
        (try? WorktreePathGuard.validateRelativePath(raw)) ?? raw
    }

    private static func mergeStepsByTarget(
        autoDetected: [WorktreePreparationStep],
        projectConfig: [WorktreePreparationStep],
        localOverride: [WorktreePreparationStep],
        targetKey: (WorktreePreparationStep) -> String
    ) -> [WorktreePreparationStep] {
        var result: [WorktreePreparationStep] = []
        var indexByKey: [String: Int] = [:]
        for step in autoDetected + projectConfig + localOverride {
            let key = targetKey(step)
            if let existing = indexByKey[key] {
                result[existing] = step
            } else {
                indexByKey[key] = result.count
                result.append(step)
            }
        }
        return result
    }
}
