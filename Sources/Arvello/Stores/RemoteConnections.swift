import Foundation
import Network
import Observation
import AppKit

enum RemoteProbe: Equatable {
    case unknown, checking, ready(String), failed(String)
}

struct RemoteHealth {
    var probe = RemoteProbe.unknown
    var retryAt = Date.distantPast
    var failures = 0
    var lastSuccess: Date?

    mutating func record(_ result: Result<String, Error>, now: Date = Date()) {
        switch result {
        case .success(let version):
            probe = .ready(version)
            lastSuccess = now
            failures = 0
            retryAt = now.addingTimeInterval(60)
        case .failure(let error):
            probe = .failed(error.localizedDescription)
            failures = min(6, failures + 1)
            retryAt = now.addingTimeInterval(min(300, 10 * pow(2, Double(failures - 1))))
        }
    }
}

struct RemoteSnapshot: Codable, Equatable {
    var updated: Date
    var branches: [String]
    var changed: Int
    var behind: Int
}

@Observable @MainActor
final class RemoteConnections {
    var favorites: [String: [String]] {
        didSet { defaults.set(favorites, forKey: "arvello.remote-folders") }
    }

    func toggleFavorite(_ path: String, on server: RemoteServer) {
        let key = server.id.uuidString
        var paths = favorites[key] ?? []
        if paths.contains(path) { paths.removeAll { $0 == path } }
        else { paths.append(path) }
        favorites[key] = paths
    }

    var health: [UUID: RemoteHealth] = [:]
    var snapshots: [String: RemoteSnapshot]
    @ObservationIgnored var running: [UUID: UUID] = [:]
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let monitor = NWPathMonitor()
    @ObservationIgnored private var connected: Bool?
    @ObservationIgnored private var wakeTask: Task<Void, Never>?
    private static let key = "arvello.remote-snapshots"

    init(defaults: UserDefaults) {
        self.defaults = defaults
        favorites = defaults.dictionary(forKey: "arvello.remote-folders") as? [String: [String]] ?? [:]
        snapshots = defaults.data(forKey: Self.key).flatMap {
            try? JSONDecoder().decode([String: RemoteSnapshot].self, from: $0)
        } ?? [:]
    }

    deinit {
        monitor.cancel()
        wakeTask?.cancel()
    }

    func observe(_ app: AppModel) {
        guard wakeTask == nil else { return }
        wakeTask = Task { [weak app] in
            for await _ in NSWorkspace.shared.notificationCenter.notifications(named: NSWorkspace.didWakeNotification) {
                await app?.reconnectServers()
            }
        }
        monitor.pathUpdateHandler = { [weak self, weak app] path in
            let available = path.status == .satisfied
            Task { @MainActor in
                let recovered = self?.connected == false && available
                self?.connected = available
                if recovered { await app?.reconnectServers() }
            }
        }
        monitor.start(queue: DispatchQueue(label: "arvello.remote-network"))
    }

    func forget(_ server: RemoteServer) {
        favorites[server.id.uuidString] = nil
        running[server.id] = nil
        health[server.id] = nil
        snapshots = snapshots.filter { !$0.key.hasPrefix(server.id.uuidString + ":") }
        save()
    }

    func save() {
        defaults.set(try? JSONEncoder().encode(snapshots), forKey: Self.key)
    }

    func capture(_ repository: RepositoryModel) {
        let statuses = repository.worktrees.compactMap { tree -> WorktreeStatus? in
            guard let model = repository.worktreeModel(for: tree.path), model.statusReadError == nil else { return nil }
            return model.status
        }
        guard statuses.count == repository.worktrees.count, !statuses.isEmpty else { return }
        let key = repository.id.identityKey
        let now = Date()
        var value = RemoteSnapshot(updated: now, branches: repository.worktrees.map(\.checkoutLabel),
                                   changed: statuses.filter { !$0.isClean }.count,
                                   behind: statuses.filter { $0.behind > 0 }.count)
        if let previous = snapshots[key], now.timeIntervalSince(previous.updated) < 60 {
            value.updated = previous.updated
            if value == previous { return }
            value.updated = now
        }
        snapshots[key] = value
        save()
    }
}

extension AppModel {
    func registeredPaths(on server: RemoteServer) -> [String] {
        registeredRemoteProjects[server.id.uuidString] ?? []
    }

    func reconnectServers(force: Bool = true, startup: Bool = false) async {
        let active = selectedRepository?.server?.id
        let servers = remoteServers.sorted { $0.id == active && $1.id != active }
        await RepositoryRefreshScheduler.refreshRepositories(servers) { [weak self] server in
            await self?.reconnect(server, force: force, startup: startup)
        }
    }

    /// 同一主机串行恢复，配置被编辑或删除后丢弃旧通道返回的结果。
    func reconnect(_ server: RemoteServer, force: Bool = true, startup: Bool = false) async {
        let id = server.id
        guard remoteServers.contains(server), connections.running[id] == nil, !Task.isCancelled else { return }
        let token = UUID()
        connections.running[id] = token
        func current() -> Bool {
            connections.running[id] == token && remoteServers.contains(server) && !Task.isCancelled
        }
        var health = connections.health[id] ?? RemoteHealth()
        defer {
            if connections.running[id] == token {
                connections.running[id] = nil
                if connections.health[id]?.probe == .checking { connections.health[id] = health }
            }
        }
        let recovering = health.failures > 0
        let due = force || health.retryAt <= Date()
        if !due && health.failures > 0 { return }
        guard let transport = remoteTransport(for: server) else {
            health.record(.failure(ArvelloError.sshNotFound))
            connections.health[id] = health
            return
        }
        if due {
            if force || health.failures > 0 { connections.health[id, default: health].probe = .checking }
            do {
                let version = try await transport.probe()
                guard current() else { return }
                health.record(.success(version))
            } catch {
                guard current() else { return }
                health.record(.failure(error))
            }
            connections.health[id] = health
            guard health.failures == 0 else { return }
        }
        let selected = selectedRepository
        let pending = remoteRepositories(for: server).sorted { $0 === selected && $1 !== selected }
        for repository in pending where due || repository === selected {
            guard current() else { return }
            guard !repository.isRefreshing, repository.activity == nil,
                  remoteRepositories.contains(where: { $0 === repository }) else { continue }
            let previous = repository.platformKey
            await repository.refresh(loadForgeMetadata: false)
            if current(), !repository.didReportReadFailure, recovering || previous != repository.platformKey {
                await repository.refreshPullRequests(ifNeeded: true)
                await repository.refreshPipelineStatuses()
            }
            if repository.didReportReadFailure && current() {
                do { _ = try await transport.probe() }
                catch {
                    guard current() else { return }
                    health.record(.failure(error))
                    connections.health[id] = health
                    return
                }
            }
        }
        guard due, current() else { return }
        for path in registeredPaths(on: server) {
            func missing(_ path: String) -> Bool {
                !remoteRepositories(for: server).contains { $0.root.path == path }
            }
            guard current(), missing(path), let root = await transport.repositoryRoot(forPath: path),
                  current(), registeredPaths(on: server).contains(path),
                  let client = await remoteGitClient(for: server, probingRepoAt: root),
                  current(), registeredPaths(on: server).contains(path) else { continue }
            register(path, as: root.path, on: server)
            guard missing(root.path) else { continue }
            let repository = RepositoryModel(root: root, git: client, app: self, server: server)
            remoteRepositories.append(repository)
            await repository.refresh(loadForgeMetadata: false)
            guard current(), remoteRepositories.contains(where: { $0 === repository }) else { continue }
            if !startup {
                if !navigation.hasUserNavigated {
                    navigation.restore(in: self)
                    if selection == nil { selectDefaultWorktree(in: repository, restoring: true) }
                }
                await repository.refreshPullRequests(ifNeeded: true)
                await repository.refreshPipelineStatuses()
            }
        }
    }
}
