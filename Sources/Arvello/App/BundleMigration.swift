import Foundation

enum BundleMigration {
    static let migrationFlagKey = "arvello.migration.grove.v1"
    static let legacySuites = ["com.grove.app", "local.jamie.Grove"]

    static func currentKey(_ key: String) -> String {
        key.hasPrefix("grove.") ? "arvello." + key.dropFirst("grove.".count) : key
    }

    @discardableResult
    static func migrateLegacyDefaultsIfNeeded(
        suites: [String] = legacySuites,
        target: UserDefaults = .standard,
        library: URL? = nil
    ) -> Int {
        guard !target.bool(forKey: migrationFlagKey) else { return 0 }
        let oldFlag = "grove.migration.legacyBundleDefaults.v1"
        var count = 0
        for suite in suites {
            let legacy = target.persistentDomain(forName: suite) ?? [:]
            for (key, value) in legacy where key != oldFlag &&
                (key.hasPrefix("grove.") || key.hasPrefix("sidebar.projectExpanded.")) {
                let destination = currentKey(key)
                guard target.object(forKey: destination) == nil else { continue }
                target.set(value, forKey: destination)
                count += 1
            }
            // 新版 Grove 已导入过旧偏好，不能重新引入用户此后删除的仓库或设置。
            if legacy[oldFlag] as? Bool == true { break }
        }
        if let library {
            // 只复制应用数据，不搬运 SSH 套接字，也不覆盖已生成的缓存。
            let manager = FileManager.default
            for (parent, folder) in [("Caches", "AIReviews"), ("Caches", "Overview"), ("Logs", "AI")] {
                let base = library.appendingPathComponent(parent)
                let source = base.appendingPathComponent("Grove/\(folder)")
                let destination = base.appendingPathComponent("Arvello/\(folder)")
                guard manager.fileExists(atPath: source.path), !manager.fileExists(atPath: destination.path) else { continue }
                do {
                    try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try manager.copyItem(at: source, to: destination)
                } catch {
                    NSLog("迁移旧版 %@ 失败，原目录保持不变：%@", folder, error.localizedDescription)
                }
            }
        }
        target.set(true, forKey: migrationFlagKey)
        return count
    }
}
