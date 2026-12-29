import Foundation

struct ArvelloConfigSnapshot: Codable, Sendable, Equatable {
    static let currentSchemaVersion = 1

    struct RemoteServerSnapshot: Codable, Sendable, Equatable {
        var id: UUID
        var alias: String
        var host: String
        var user: String?
        var port: Int?

        var asRemoteServer: RemoteServer {
            RemoteServer(id: id, alias: alias, host: host, user: user, port: port)
        }
    }

    struct AIPreferences: Codable, Sendable, Equatable {
        var isEnabled: Bool
        var provider: String
        var apiBaseURL: String
        var apiModel: String
        var apiThinking: String
        var commitModel: String
        var reviewModel: String
        var reviewReasoningEffort: String
    }

    struct AppearancePreferences: Codable, Sendable, Equatable {
        var appearance: String
        var startup: String
        var authorEmails: [String]
        var overviewAutoRefresh: Bool
        var diffLayout: String?
        var diffFontSize: Double?
    }

    var schemaVersion: Int = currentSchemaVersion
    var exportedAt: Date
    var repositoryPaths: [String]
    var remoteServers: [RemoteServerSnapshot]
    var remoteProjects: [String: [String]]
    var ai: AIPreferences
    var appearance: AppearancePreferences
    var externalToolPreferences: [String: String]
}

extension ArvelloConfigSnapshot.RemoteServerSnapshot {
    init(_ server: RemoteServer) {
        self.init(id: server.id, alias: server.alias, host: server.host, user: server.user, port: server.port)
    }
}

struct ConfigImportResult: Sendable, Equatable {
    let schemaVersion: Int
    let repositoryCount: Int
    let remoteServerCount: Int
    var skippedSensitiveKeys: [String]

    var summary: String {
        var message = String(localized: "已导入配置，现有 \(repositoryCount) 个本地仓库、\(remoteServerCount) 台远程服务器。")
        if !skippedSensitiveKeys.isEmpty { message += String(localized: "已跳过 \(skippedSensitiveKeys.count) 个敏感字段。") }
        return message
    }
}

enum ConfigTransferError: LocalizedError, Sendable {
    case unsupportedSchemaVersion(Int)
    case invalidJSON(String)

    var errorDescription: String? {
        switch self {
        case .unsupportedSchemaVersion(let version): String(localized: "不支持配置版本 \(version)。")
        case .invalidJSON(let message): String(localized: "配置 JSON 无效：\(message)")
        }
    }
}

enum ConfigTransfer {
    enum Keys {
        static let repositories = "arvello.repositories"
        static let remoteServers = "arvello.remote-servers"
        static let remoteProjects = "arvello.remote-projects"
        static let appearance = "arvello.appearance"
        static let startup = "arvello.navigation.startup"
        static let authorEmails = "arvello.daily.authorEmails"
        static let overviewAutoRefresh = "arvello.overview.autoRefresh"
        static let diffLayout = DiffLayout.storageKey
        static let diffFontSize = DiffReading.fontSizeKey
        static let aiEnabled = "arvello.aiGeneration.enabled.v3"
        static let provider = "arvello.aiGeneration.provider.v1"
        static let commitModel = "arvello.aiGeneration.model.v1"
        static let reviewModel = "arvello.aiReview.model.v1"
        static let reviewReasoningEffort = "arvello.aiReview.reasoningEffort.v1"
        static let apiBaseURL = "arvello.aiGeneration.api.baseURL.v1"
        static let apiModel = "arvello.aiGeneration.api.model.v1"
        static let apiThinking = "arvello.aiGeneration.api.thinking.v1"
    }

    static let safeExternalToolKeys = ["arvello.external.editor", "arvello.external.terminal", "arvello.external.diffTool", "arvello.external.mergeTool"]

    static func isSensitiveKey(_ key: String) -> Bool {
        let normalized = key.lowercased().replacingOccurrences(of: "_", with: "").replacingOccurrences(of: "-", with: "")
        return ["apikey", "token", "secret", "password", "passwd", "credential", "privatekey",
                "authorization", "cookie", "keychain", "bearer"].contains { normalized.contains($0) }
    }

    static func sanitizeBaseURL(_ raw: String) -> String {
        guard var parts = URLComponents(string: raw), parts.user != nil || parts.password != nil else { return raw }
        parts.user = nil
        parts.password = nil
        return parts.string ?? ""
    }

    // 配置文件还需排除以查询参数传递的凭据。
    private static func safeURL(_ raw: String) -> String {
        let clean = sanitizeBaseURL(raw)
        guard var parts = URLComponents(string: clean) else { return "" }
        guard let items = parts.queryItems else { return clean }
        let filtered = items.filter { !isSensitiveKey($0.name) && $0.name.lowercased() != "key" }
        guard filtered.count != items.count else { return clean }
        parts.queryItems = filtered.isEmpty ? nil : filtered
        return parts.string ?? ""
    }

    static func exportSnapshot(from defaults: UserDefaults = .standard, now: Date = Date()) -> ArvelloConfigSnapshot {
        let settings = AIGenerationSettings(defaults: defaults)
        let tools = Dictionary(uniqueKeysWithValues: safeExternalToolKeys.compactMap { key in
            defaults.string(forKey: key).map { (key, $0) }
        })
        return ArvelloConfigSnapshot(
            exportedAt: now,
            repositoryPaths: defaults.stringArray(forKey: Keys.repositories) ?? [],
            remoteServers: RemoteServerStore(defaults: defaults).load().map { .init($0) },
            remoteProjects: RemoteProjectStore(defaults: defaults).load().filter { !isSensitiveKey($0.key) },
            ai: .init(
                isEnabled: defaults.bool(forKey: Keys.aiEnabled),
                provider: defaults.string(forKey: Keys.provider) ?? settings.provider.rawValue,
                apiBaseURL: safeURL(settings.apiBaseURL), apiModel: settings.apiModel,
                apiThinking: defaults.string(forKey: Keys.apiThinking) ?? settings.apiThinking.rawValue,
                commitModel: settings.commitModel.rawValue, reviewModel: settings.reviewModel.rawValue,
                reviewReasoningEffort: defaults.string(forKey: Keys.reviewReasoningEffort) ?? settings.reviewReasoningEffort.rawValue
            ),
            appearance: .init(
                appearance: defaults.string(forKey: Keys.appearance) ?? "system",
                startup: defaults.string(forKey: Keys.startup) ?? "lastPage",
                authorEmails: defaults.stringArray(forKey: Keys.authorEmails) ?? [],
                overviewAutoRefresh: defaults.object(forKey: Keys.overviewAutoRefresh) as? Bool ?? true,
                diffLayout: defaults.string(forKey: Keys.diffLayout),
                diffFontSize: defaults.object(forKey: Keys.diffFontSize) as? Double
            ),
            externalToolPreferences: tools
        )
    }

    static func encode(_ snapshot: ArvelloConfigSnapshot) throws -> Data {
        var safe = snapshot
        safe.ai.apiBaseURL = safeURL(snapshot.ai.apiBaseURL)
        safe.externalToolPreferences = snapshot.externalToolPreferences.filter { safeExternalToolKeys.contains($0.key) }
        safe.remoteProjects = snapshot.remoteProjects.filter { !isSensitiveKey($0.key) }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(safe)
    }

    private static func validate(_ version: Int) throws {
        guard version == ArvelloConfigSnapshot.currentSchemaVersion else {
            throw ConfigTransferError.unsupportedSchemaVersion(version)
        }
    }

    static func decode(_ data: Data) throws -> ArvelloConfigSnapshot {
        struct Header: Decodable { let schemaVersion: Int }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            try validate(decoder.decode(Header.self, from: data).schemaVersion)
            return try decoder.decode(ArvelloConfigSnapshot.self, from: data)
        } catch let error as DecodingError {
            throw ConfigTransferError.invalidJSON(error.localizedDescription)
        }
    }

    static func exportJSON(from defaults: UserDefaults = .standard, now: Date = Date()) throws -> Data {
        try encode(exportSnapshot(from: defaults, now: now))
    }

    private static func unique(_ paths: [String]) -> [String] {
        var seen = Set<String>()
        return paths.filter { seen.insert($0).inserted }
    }

    @discardableResult
    static func importSnapshot(
        _ snapshot: ArvelloConfigSnapshot, into defaults: UserDefaults = .standard, mergeRepositories: Bool = true
    ) throws -> ConfigImportResult {
        try validate(snapshot.schemaVersion)
        let existing = mergeRepositories ? defaults.stringArray(forKey: Keys.repositories) ?? [] : []
        let paths = unique(existing + snapshot.repositoryPaths)
        let serverStore = RemoteServerStore(defaults: defaults)
        var servers = serverStore.load()
        for server in snapshot.remoteServers.map(\.asRemoteServer) where server.isValidDestination {
            if let index = servers.firstIndex(where: { $0.id == server.id }) {
                servers[index] = server
            } else {
                servers.append(server)
            }
        }

        let projectStore = RemoteProjectStore(defaults: defaults)
        var projects = projectStore.load()
        let serverIDs = Set(servers.map(\.id))
        for (key, imported) in snapshot.remoteProjects {
            guard let id = UUID(uuidString: key), serverIDs.contains(id) else { continue }
            let previous = mergeRepositories ? projects[id.uuidString] ?? [] : []
            projects[id.uuidString] = unique(previous + imported)
        }
        defaults.set(paths, forKey: Keys.repositories)
        serverStore.save(servers)
        projectStore.save(projects)

        let ai = snapshot.ai
        defaults.set(ai.isEnabled, forKey: Keys.aiEnabled)
        defaults.set(ai.provider, forKey: Keys.provider)
        defaults.set(safeURL(ai.apiBaseURL), forKey: Keys.apiBaseURL)
        defaults.set(ai.apiModel, forKey: Keys.apiModel)
        defaults.set(ai.apiThinking, forKey: Keys.apiThinking)
        defaults.set(ai.commitModel, forKey: Keys.commitModel)
        defaults.set(ai.reviewModel, forKey: Keys.reviewModel)
        defaults.set(ai.reviewReasoningEffort, forKey: Keys.reviewReasoningEffort)

        let appearance = snapshot.appearance
        defaults.set(appearance.appearance, forKey: Keys.appearance)
        defaults.set(appearance.startup, forKey: Keys.startup)
        defaults.set(appearance.authorEmails, forKey: Keys.authorEmails)
        defaults.set(appearance.overviewAutoRefresh, forKey: Keys.overviewAutoRefresh)
        if let layout = appearance.diffLayout { defaults.set(layout, forKey: Keys.diffLayout) }
        if let size = appearance.diffFontSize {
            defaults.set(min(DiffReading.maxFontSize, max(DiffReading.minFontSize, size)), forKey: Keys.diffFontSize)
        }
        for (key, value) in snapshot.externalToolPreferences {
            let current = BundleMigration.currentKey(key)
            guard safeExternalToolKeys.contains(current), !isSensitiveKey(current) else { continue }
            if current == key || snapshot.externalToolPreferences[current] == nil {
                defaults.set(value, forKey: current)
            }
        }
        let skipped = Set(snapshot.externalToolPreferences.keys).union(snapshot.remoteProjects.keys).filter(isSensitiveKey)
        return ConfigImportResult(schemaVersion: snapshot.schemaVersion, repositoryCount: paths.count,
                                  remoteServerCount: servers.count, skippedSensitiveKeys: skipped.sorted())
    }

    @discardableResult
    static func importJSON(
        _ data: Data, into defaults: UserDefaults = .standard, mergeRepositories: Bool = true
    ) throws -> ConfigImportResult {
        let snapshot = try decode(data)
        // Codable 会忽略未知字段，另行记录其中被跳过的敏感键名，不保存字段值。
        var skipped = Set<String>()
        func collect(_ value: Any) {
            if let object = value as? [String: Any] {
                for (key, nested) in object {
                    if isSensitiveKey(key) { skipped.insert(key) } else { collect(nested) }
                }
            } else if let items = value as? [Any] {
                items.forEach(collect)
            }
        }
        collect(try JSONSerialization.jsonObject(with: data))
        var result = try importSnapshot(snapshot, into: defaults, mergeRepositories: mergeRepositories)
        result.skippedSensitiveKeys = skipped.union(result.skippedSensitiveKeys).sorted()
        return result
    }

    static func write(to url: URL, from defaults: UserDefaults = .standard) throws {
        try exportJSON(from: defaults).write(to: url, options: .atomic)
    }

    @discardableResult
    static func readAndImport(
        from url: URL, into defaults: UserDefaults = .standard, mergeRepositories: Bool = true
    ) throws -> ConfigImportResult {
        try importJSON(Data(contentsOf: url), into: defaults, mergeRepositories: mergeRepositories)
    }
}
