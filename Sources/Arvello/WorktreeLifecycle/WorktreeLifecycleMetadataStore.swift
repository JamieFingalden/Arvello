import CryptoKit
import Foundation

/// 工作树的生命周期持久化元数据（仅记录本机观测到的时间和归档标记，不污染仓库）。
struct WorktreeLifecycleMetadata: Codable, Equatable, Sendable {
    var createdAt: Date?
    var lastOpenedAt: Date?
    var archivedAt: Date?
    /// 若为 true，说明当前 Git 锁是由 Arvello 归档时自动加上的，取消归档时应自动解锁。
    var archivedLockedByArvello: Bool = false
    var note: String?

    var isArchived: Bool { archivedAt != nil }

    var isEmpty: Bool {
        createdAt == nil && lastOpenedAt == nil && archivedAt == nil && !archivedLockedByArvello && (note?.isEmpty ?? true)
    }
}

/// 基于 `UserDefaults` 的工作树生命周期元数据与默认偏好设置存储。
/// 键名按 `RepoID.identityKey` 与工作树路径分段编码后取 SHA-256 摘要，避免路径分隔符碰撞。
struct WorktreeLifecycleMetadataStore: Sendable {
    static let defaultStaleDaysKey = "arvello.worktree.lifecycle.defaultStaleDays.v1"
    static let defaultAutoPrepareKey = WorktreeEnvLocalOverrideStore.globalAutoPrepareKey
    static let fallbackStaleDays = 14
    static let archivedLockReason = String(localized: "Arvello 已归档")

    private let customBox: DefaultsBox?

    init(defaults: UserDefaults = .standard) {
        if defaults === UserDefaults.standard {
            self.customBox = nil
        } else {
            // 保留引用供非标准 suite 场景使用的隔离容器
            self.customBox = DefaultsBox(defaults)
        }
    }

    /// Swift 6 下 `UserDefaults` 未标记 Sendable，仅作受控引用封装以兼容测试注入临时 suite。
    private final class DefaultsBox: @unchecked Sendable {
        let defaults: UserDefaults
        init(_ defaults: UserDefaults) { self.defaults = defaults }
    }

    private var defaults: UserDefaults {
        customBox?.defaults ?? UserDefaults.standard
    }

    private func storageKey(for path: URL, in repository: RepoID) -> String {
        let normalizedPath = repository.location.isRemote ? path.path : path.arvelloResolved.path
        let parts = ["worktree-lifecycle", repository.identityKey, normalizedPath]
        let encoded = parts.map { "\($0.utf8.count):\($0)" }.joined()
        let digest = SHA256.hash(data: Data(encoded.utf8)).map { String(format: "%02x", $0) }.joined()
        return "arvello.lifecycle.v1.\(digest)"
    }

    func metadata(for path: URL, in repository: RepoID) -> WorktreeLifecycleMetadata {
        let key = storageKey(for: path, in: repository)
        guard let data = defaults.data(forKey: key),
              let decoded = try? JSONDecoder().decode(WorktreeLifecycleMetadata.self, from: data) else {
            return WorktreeLifecycleMetadata()
        }
        return decoded
    }

    func save(_ metadata: WorktreeLifecycleMetadata, for path: URL, in repository: RepoID) {
        let key = storageKey(for: path, in: repository)
        if metadata.isEmpty {
            defaults.removeObject(forKey: key)
            return
        }
        if let data = try? JSONEncoder().encode(metadata) {
            defaults.set(data, forKey: key)
        }
    }

    func recordOpened(path: URL, in repository: RepoID, at date: Date = Date()) {
        var current = metadata(for: path, in: repository)
        current.lastOpenedAt = max(current.lastOpenedAt ?? .distantPast, date)
        save(current, for: path, in: repository)
    }

    func recordCreated(path: URL, in repository: RepoID, at date: Date = Date()) {
        var current = metadata(for: path, in: repository)
        if current.createdAt == nil {
            current.createdAt = date
        }
        current.lastOpenedAt = max(current.lastOpenedAt ?? .distantPast, date)
        save(current, for: path, in: repository)
    }

    func setArchived(
        _ archived: Bool,
        lockedByArvello: Bool = false,
        for path: URL,
        in repository: RepoID,
        at date: Date = Date()
    ) {
        var current = metadata(for: path, in: repository)
        if archived {
            current.archivedAt = date
            current.archivedLockedByArvello = lockedByArvello
        } else {
            current.archivedAt = nil
            current.archivedLockedByArvello = false
        }
        save(current, for: path, in: repository)
    }

    func setNote(_ note: String?, for path: URL, in repository: RepoID) {
        var current = metadata(for: path, in: repository)
        let trimmed = note?.trimmingCharacters(in: .whitespacesAndNewlines)
        current.note = (trimmed?.isEmpty == false) ? trimmed : nil
        save(current, for: path, in: repository)
    }

    func removeMetadata(for path: URL, in repository: RepoID) {
        defaults.removeObject(forKey: storageKey(for: path, in: repository))
    }

    // MARK: - 全局默认偏好

    var defaultStaleDays: Int {
        get {
            let stored = defaults.object(forKey: Self.defaultStaleDaysKey) as? Int
            return max(1, stored ?? Self.fallbackStaleDays)
        }
        nonmutating set {
            defaults.set(max(1, newValue), forKey: Self.defaultStaleDaysKey)
        }
    }

    var defaultAutoPrepare: Bool {
        get {
            if defaults.object(forKey: Self.defaultAutoPrepareKey) == nil {
                return true
            }
            return defaults.bool(forKey: Self.defaultAutoPrepareKey)
        }
        nonmutating set {
            defaults.set(newValue, forKey: Self.defaultAutoPrepareKey)
        }
    }
}
