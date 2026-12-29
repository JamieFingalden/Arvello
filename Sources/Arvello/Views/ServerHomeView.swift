import SwiftUI

struct ServerHomeView: View {
    @Environment(AppModel.self) private var app
    let server: RemoteServer
    @Binding var sheet: RootView.ActiveSheet?
    @State private var query = ""
    @State private var onlyPending = false
    @State private var order = 0
    @State private var environment = ""

    private var health: RemoteHealth { app.connections.health[server.id] ?? RemoteHealth() }
    private var online: Bool { if case .ready = health.probe { return true }; return false }

    private struct Project: Identifiable {
        var id: String
        var name: String { (id as NSString).lastPathComponent }
        let repository: RepositoryModel?
        let snapshot: RemoteSnapshot?
        let prs: Int?
        let failures: Int
        var pending: Int { (snapshot?.changed ?? 0) + (snapshot?.behind ?? 0) + failures + (prs ?? 0) }
    }

    private var projects: [Project] {
        let repos = app.remoteRepositories(for: server)
        return app.registeredPaths(on: server).map { path in
            let repo = repos.first { $0.root.path == path }
            return Project(id: path, repository: repo,
                           snapshot: app.connections.snapshots[server.id.uuidString + ":" + path],
                           prs: repo?.hasLoadedOpenPullRequests == true ? repo?.pullRequests.filter(\.isActive).count : nil,
                           failures: repo?.pipelineStatusByRef.values.filter { $0 == .failed }.count ?? 0)
        }
    }

    private func visible(_ all: [Project]) -> [Project] {
        all.filter { item in
            (!onlyPending || item.pending > 0 || item.repository == nil || item.repository?.didReportReadFailure == true) &&
            (query.isEmpty || item.id.localizedCaseInsensitiveContains(query) ||
             item.snapshot?.branches.contains { $0.localizedCaseInsensitiveContains(query) } == true)
        }.sorted { a, b in
            if order == 1 && a.pending != b.pending { return a.pending > b.pending }
            if order == 2 { return a.id.localizedStandardCompare(b.id) == .orderedAscending }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    var body: some View {
        let all = projects
        let items = visible(all)
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Image(systemName: "server.rack").font(.title).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 3) {
                    Text(server.displayName).font(.title2.bold()).lineLimit(1)
                    Text(server.destination + (server.port.map { String(localized: " · 端口 \($0)") } ?? ""))
                        .font(.callout.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                }
                Spacer()
                Button { Task { await app.reconnect(server) } } label: {
                    Label("重新连接", systemImage: "arrow.clockwise")
                }.disabled(health.probe == .checking)
                Button("管理项目") { sheet = .addRemoteProject(server) }.buttonStyle(.borderedProminent)
            }
            connection
            Divider()
            HStack(spacing: 18) {
                Label("\(all.count) 个仓库", systemImage: "shippingbox")
                Label("\(all.reduce(0) { $0 + ($1.snapshot?.branches.count ?? 0) }) 个工作树", systemImage: "tree")
                Label("\(all.reduce(0) { $0 + ($1.snapshot?.changed ?? 0) }) 个有改动", systemImage: "pencil")
                if all.contains(where: { $0.repository?.pipelineStatusByRef.isEmpty == false }) {
                    Label("\(all.reduce(0) { $0 + $1.failures }) 个分支 CI 失败", systemImage: "xmark.circle")
                }
            }.font(.callout)
            HStack {
                TextField("搜索路径或分支", text: $query).textFieldStyle(.roundedBorder)
                Toggle("仅看待办", isOn: $onlyPending)
                Picker("排序", selection: $order) {
                    Text("名称").tag(0)
                    Text("待办优先").tag(1)
                    Text("路径").tag(2)
                }.fixedSize()
            }
            if items.isEmpty {
                ContentUnavailableView(all.isEmpty ? String(localized: "尚未添加仓库") : String(localized: "没有匹配的项目"),
                                       systemImage: "folder", description: Text(all.isEmpty ? String(localized: "通过管理项目发现或克隆仓库。") : String(localized: "调整搜索或筛选条件。")))
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(items) { item in
                            project(item)
                            Divider()
                        }
                    }
                }
            }
        }
        .padding(22)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task(id: online ? server : nil) {
            guard online, let channel = app.remoteTransport(for: server) else { return }
            do {
                let data = try await channel.execute("uname -sm; df -Ph \"$HOME\" | tail -1 | awk '{print $4}'; git config --global user.name || true")
                try Task.checkCancellation()
                let lines = String(decoding: data, as: UTF8.self).split(separator: "\n")
                environment = zip([String(localized: "系统"), String(localized: "可用空间"), String(localized: "Git 用户")], lines).map { "\($0) \($1)" }.joined(separator: "   ·   ")
            } catch { environment = String(localized: "环境信息暂不可用") }
        }
    }

    @ViewBuilder
    private var connection: some View {
        switch health.probe {
        case .unknown, .checking:
            ProgressView("正在检测连接…").controlSize(.small)
        case .ready(let version):
            Text("已连接   ·   \(version)   \(environment)").font(.callout).foregroundStyle(.secondary).lineLimit(2)
        case .failed(let reason):
            VStack(alignment: .leading, spacing: 4) {
                Text("已离线，显示上次快照   ·   \(health.retryAt.formatted(date: .omitted, time: .standard)) 重试").foregroundStyle(.orange)
                Text(reason).font(.callout).foregroundStyle(.secondary).lineLimit(3).textSelection(.enabled)
            }
        }
    }

    private func project(_ item: Project) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(item.name).font(.headline)
                if let count = item.prs { Text("\(count) \(item.repository?.forge?.kind.shortTerm ?? String(localized: "评审"))").foregroundStyle(.secondary) }
                if item.failures > 0 { Text("\(item.failures) CI 失败").foregroundStyle(.red) }
                Spacer()
                if let repo = item.repository, online, !repo.didReportReadFailure {
                    Button("项目主页") { app.selection = .repositoryHome(repository: repo.id) }
                    Menu("工作树") {
                        ForEach(repo.worktrees) { tree in
                            Button(tree.checkoutLabel) { app.selection = .worktree(repository: repo.id, worktree: tree.path) }
                        }
                    }.fixedSize().disabled(repo.worktrees.isEmpty)
                } else if online {
                    Button("检查路径") { sheet = .addRemoteProject(server) }
                }
            }
            Text(item.id).font(.callout.monospaced()).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
            if let state = item.snapshot {
                HStack {
                    Text(state.branches.joined(separator: " · ")).lineLimit(1)
                    Spacer()
                    Text("\(state.changed) 有改动   \(state.behind) 落后")
                    Text("更新于 \(state.updated.formatted(date: .abbreviated, time: .shortened))")
                }.font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}
