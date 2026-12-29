import CryptoKit
import Foundation

/// 路径安全守卫错误类型。
enum WorktreePathGuardError: LocalizedError, Equatable, Sendable {
    case emptyPath
    case absolutePath(String)
    case parentTraversal(String)
    case invalidCharacters(String)
    case escapesRoot(String)
    case fileTooLarge(path: String, size: Int64, limit: Int64)
    case trackedFileConflict(String)
    case sourceMissing(String)

    var errorDescription: String? {
        switch self {
        case .emptyPath:
            return String(localized: "路径不能为空")
        case .absolutePath(let path):
            return String(localized: "不允许使用绝对路径：\(path)")
        case .parentTraversal(let path):
            return String(localized: "不允许使用包含 .. 的路径：\(path)")
        case .invalidCharacters(let path):
            return String(localized: "路径包含非法控制字符：\(path)")
        case .escapesRoot(let path):
            return String(localized: "解析后的路径越出工作树根目录：\(path)")
        case .fileTooLarge(let path, let size, let limit):
            let sizeMB = Double(size) / (1024 * 1024)
            let limitMB = Double(limit) / (1024 * 1024)
            return String(format: String(localized: "文件 %@ 大小（%.1f MiB）超过限制（%.0f MiB）"), path, sizeMB, limitMB)
        case .trackedFileConflict(let path):
            return String(localized: "拒绝覆盖 Git 已跟踪文件：\(path)")
        case .sourceMissing(let path):
            return String(localized: "源文件或目录不存在：\(path)")
        }
    }
}

/// 防止配置中的相对路径越界、穿越或覆盖受控文件。
enum WorktreePathGuard {
    /// 单个文件复制上限：32 MiB（与 `WorktreeTransfer` 对齐）。
    static let maxCopyFileBytes: Int64 = 32 * 1024 * 1024

    /// 校验并规范化相对路径。拒绝空串、绝对路径、`..` 分段以及 NUL/控制字符。
    static func validateRelativePath(_ raw: String) throws -> String {
        guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw WorktreePathGuardError.emptyPath
        }
        if raw.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || $0.value == 0 }) {
            throw WorktreePathGuardError.invalidCharacters(raw)
        }
        if raw.hasPrefix("/") || raw.hasPrefix("\\") {
            throw WorktreePathGuardError.absolutePath(raw)
        }
        // 拒绝反斜杠，避免跨平台分隔符混用绕过检查。
        if raw.contains("\\") {
            throw WorktreePathGuardError.invalidCharacters(raw)
        }

        let rawSegments = raw.split(separator: "/", omittingEmptySubsequences: true)
        var cleanSegments: [String] = []
        for segment in rawSegments {
            if segment == "." {
                continue
            }
            if segment == ".." {
                throw WorktreePathGuardError.parentTraversal(raw)
            }
            cleanSegments.append(String(segment))
        }
        guard !cleanSegments.isEmpty else {
            throw WorktreePathGuardError.emptyPath
        }
        return cleanSegments.joined(separator: "/")
    }

    /// 将相对路径安全解析到 `root` 之内，同时校验词法路径与符号链接解析后的真实路径边界。
    /// 当末级路径尚不存在时，逐级向上定位最深已存在祖先并先验证其真实路径，拦截经中间软链逃逸。
    static func resolveContained(relativePath: String, within root: URL) throws -> URL {
        let normalized = try validateRelativePath(relativePath)
        let rootStandardized = root.standardizedFileURL
        var candidate = rootStandardized
        let segments = normalized.split(separator: "/").map(String.init)
        for segment in segments {
            candidate.appendPathComponent(segment)
        }
        candidate = candidate.standardizedFileURL

        let rootPath = trimTrailingSlash(rootStandardized.path)
        let rootPrefix = rootPath == "/" ? "/" : rootPath + "/"
        guard candidate.path.hasPrefix(rootPrefix) else {
            throw WorktreePathGuardError.escapesRoot(relativePath)
        }

        let resolvedRoot = trimTrailingSlash(rootStandardized.resolvingSymlinksInPath().path)
        let resolvedPrefix = resolvedRoot == "/" ? "/" : resolvedRoot + "/"

        // 向上查找最深已存在节点（使用 attributesOfItem 捕获悬空软链），直到根目录为止。
        let fm = FileManager.default
        var probe = candidate
        var trailingSegments: [String] = []
        while probe.path != rootPath {
            if let attrs = try? fm.attributesOfItem(atPath: probe.path) {
                let resolvedProbe: URL
                if attrs[.type] as? FileAttributeType == .typeSymbolicLink,
                   let destination = try? fm.destinationOfSymbolicLink(atPath: probe.path) {
                    let targetURL: URL
                    if destination.hasPrefix("/") {
                        targetURL = URL(fileURLWithPath: destination)
                    } else {
                        targetURL = probe.deletingLastPathComponent().appendingPathComponent(destination)
                    }
                    let standardizedTarget = targetURL.standardizedFileURL.resolvingSymlinksInPath()
                    resolvedProbe = standardizedTarget
                } else {
                    resolvedProbe = probe.resolvingSymlinksInPath()
                }

                let resolvedProbePath = trimTrailingSlash(resolvedProbe.path)
                let staysInRoot = resolvedProbePath == resolvedRoot || resolvedProbePath.hasPrefix(resolvedPrefix)
                guard staysInRoot else {
                    throw WorktreePathGuardError.escapesRoot(relativePath)
                }

                var rebuilt = resolvedProbe
                for part in trailingSegments.reversed() {
                    rebuilt.appendPathComponent(part)
                }
                rebuilt = rebuilt.standardizedFileURL
                guard rebuilt.path.hasPrefix(resolvedPrefix) else {
                    throw WorktreePathGuardError.escapesRoot(relativePath)
                }
                return rebuilt
            }
            trailingSegments.append(probe.lastPathComponent)
            probe = probe.deletingLastPathComponent()
        }

        var rebuilt = URL(fileURLWithPath: resolvedRoot)
        for part in trailingSegments.reversed() {
            rebuilt.appendPathComponent(part)
        }
        rebuilt = rebuilt.standardizedFileURL
        guard rebuilt.path.hasPrefix(resolvedPrefix) else {
            throw WorktreePathGuardError.escapesRoot(relativePath)
        }
        return rebuilt
    }

    private static func trimTrailingSlash(_ path: String) -> String {
        guard path.count > 1, path.hasSuffix("/") else { return path }
        return String(path.dropLast())
    }
}

/// 已信任仓库命令的持久化记录（按仓库与执行阶段隔离）。
struct WorktreeTrustRecord: Codable, Equatable, Sendable, Identifiable {
    let repoIdentityKey: String
    let phase: WorktreeCommandContext.Phase
    let fingerprint: String
    let commandSummaries: [String]
    let trustedAt: Date

    var id: String { "\(repoIdentityKey)#\(phase.rawValue)" }

    init(
        repoIdentityKey: String,
        phase: WorktreeCommandContext.Phase = .setup,
        fingerprint: String,
        commandSummaries: [String],
        trustedAt: Date
    ) {
        self.repoIdentityKey = repoIdentityKey
        self.phase = phase
        self.fingerprint = fingerprint
        self.commandSummaries = commandSummaries
        self.trustedAt = trustedAt
    }

    private enum CodingKeys: String, CodingKey {
        case repoIdentityKey
        case phase
        case fingerprint
        case commandSummaries
        case trustedAt
    }

    /// 兼容旧版本未写入 `phase` 字段的记录，默认归属 `.setup`。
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        repoIdentityKey = try container.decode(String.self, forKey: .repoIdentityKey)
        phase = try container.decodeIfPresent(WorktreeCommandContext.Phase.self, forKey: .phase) ?? .setup
        fingerprint = try container.decode(String.self, forKey: .fingerprint)
        commandSummaries = try container.decode([String].self, forKey: .commandSummaries)
        trustedAt = try container.decode(Date.self, forKey: .trustedAt)
    }
}

/// 基于命令内容 SHA256 指纹的信任存储，防止不可信仓库自动执行恶意脚本。
struct WorktreeTrustStore: Sendable {
    static let defaultsKey = "arvello.worktree.trustedCommands.v1"

    /// 跨并发调用保护 UserDefaults 的读改写原子性（macOS 14 兼容，不使用 Mutex）。
    private static let storageLock = NSLock()
    private nonisolated(unsafe) let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// 指纹规范序列化结构：只要命令文本、名称、超时、容错标记、阶段或顺序变化，指纹立即失效。
    private struct CanonicalCommand: Codable {
        let name: String
        let command: String
        let timeoutSeconds: Int
        let continueOnError: Bool
    }

    private static func storageKey(repoID: RepoID, phase: WorktreeCommandContext.Phase) -> String {
        "\(repoID.identityKey)#\(phase.rawValue)"
    }

    static func fingerprint(
        repoID: RepoID,
        commands: [WorktreeCommandSpec],
        phase: WorktreeCommandContext.Phase = .setup
    ) -> String {
        let canonical = commands.map {
            CanonicalCommand(
                name: $0.name,
                command: $0.command,
                timeoutSeconds: $0.timeoutSeconds,
                continueOnError: $0.continueOnError
            )
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let encoded = (try? encoder.encode(canonical)) ?? Data()
        var payload = Data("\(repoID.identityKey)\0\(phase.rawValue)".utf8)
        payload.append(0)
        payload.append(encoded)
        let digest = SHA256.hash(data: payload)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    func isTrusted(
        repoID: RepoID,
        commands: [WorktreeCommandSpec],
        phase: WorktreeCommandContext.Phase = .setup
    ) -> Bool {
        guard !commands.isEmpty else { return true }
        let expected = Self.fingerprint(repoID: repoID, commands: commands, phase: phase)
        return isTrusted(repoID: repoID, fingerprint: expected, phase: phase)
    }

    func isTrusted(
        repoID: RepoID,
        fingerprint: String,
        phase: WorktreeCommandContext.Phase = .setup
    ) -> Bool {
        let records = loadMap()
        return records[Self.storageKey(repoID: repoID, phase: phase)]?.fingerprint == fingerprint
    }

    func trust(
        repoID: RepoID,
        commands: [WorktreeCommandSpec],
        phase: WorktreeCommandContext.Phase = .setup
    ) {
        guard !commands.isEmpty else { return }
        let record = WorktreeTrustRecord(
            repoIdentityKey: repoID.identityKey,
            phase: phase,
            fingerprint: Self.fingerprint(repoID: repoID, commands: commands, phase: phase),
            commandSummaries: commands.map(\.command),
            trustedAt: Date()
        )
        mutateMap { records in
            records[Self.storageKey(repoID: repoID, phase: phase)] = record
        }
    }

    /// 撤销指定仓库全部阶段（setup 与 teardown）的命令信任。
    func revoke(repoID: RepoID) {
        let key = repoID.identityKey
        mutateMap { records in
            records = records.filter { entry in
                entry.value.repoIdentityKey != key && entry.key != key
            }
        }
    }

    func revokeAll() {
        Self.storageLock.lock()
        defer { Self.storageLock.unlock() }
        defaults.removeObject(forKey: Self.defaultsKey)
    }

    func allRecords() -> [WorktreeTrustRecord] {
        loadMap().values.sorted { $0.trustedAt > $1.trustedAt }
    }

    private func loadMap() -> [String: WorktreeTrustRecord] {
        Self.storageLock.lock()
        defer { Self.storageLock.unlock() }
        guard let data = defaults.data(forKey: Self.defaultsKey) else { return [:] }
        return (try? JSONDecoder().decode([String: WorktreeTrustRecord].self, from: data)) ?? [:]
    }

    private func mutateMap(_ body: (inout [String: WorktreeTrustRecord]) -> Void) {
        Self.storageLock.lock()
        defer { Self.storageLock.unlock() }
        var map: [String: WorktreeTrustRecord] = [:]
        if let data = defaults.data(forKey: Self.defaultsKey),
           let decoded = try? JSONDecoder().decode([String: WorktreeTrustRecord].self, from: data) {
            map = decoded
        }
        body(&map)
        if map.isEmpty {
            defaults.removeObject(forKey: Self.defaultsKey)
        } else if let encoded = try? JSONEncoder().encode(map) {
            defaults.set(encoded, forKey: Self.defaultsKey)
        }
    }
}
