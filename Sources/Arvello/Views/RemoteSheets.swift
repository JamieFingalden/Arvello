import SwiftUI

/// 添加 / 编辑远程服务器。
///
/// 认证只走 SSH 密钥（ssh-agent、`~/.ssh/config`、默认密钥）：密码提示在
/// GUI 的子进程里没人能回答，BatchMode 会让它立刻失败而不是挂死。
/// 用户在终端里 `ssh 主机` 能免密登录，这里就能连上。
struct RemoteServerSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    /// 编辑时传入既有配置；添加时为 nil。
    let server: RemoteServer?

    init(server: RemoteServer? = nil) {
        self.server = server
    }

    @State private var alias = ""
    @State private var host = ""
    @State private var aliases: [String] = []
    @State private var user = ""
    @State private var port = ""

    enum TestState: Equatable {
        case idle
        case testing
        case passed(String)
        case failed(String)
    }

    @State private var testState: TestState = .idle
    @State private var isSaving = false
    private enum PendingHostKeyAction { case test, save }
    @State private var hostKeyChallenge: SSHHostKeyChallenge?
    @State private var pendingHostKeyAction: PendingHostKeyAction?
    @State private var showingHostKeyConfirm = false
    @State private var showingHostKeyMismatch = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    fields
                        .disabled(isBusy)
                    Divider()
                    testSection
                }
                .padding(18)
            }

            Divider()
            footer
        }
        .frame(width: 520, height: 430)
        .onAppear(perform: populate)
        .alert("确认 SSH 主机指纹", isPresented: $showingHostKeyConfirm) {
            Button("信任并继续") { Task { await trustAndContinue() } }
            Button("取消", role: .cancel) { clearHostKeyPrompt() }
        } message: {
            Text(hostKeyChallenge?.summaryText ?? "")
        }
        .alert("SSH 主机指纹不匹配", isPresented: $showingHostKeyMismatch) {
            Button("知道了", role: .cancel) { clearHostKeyPrompt() }
        } message: {
            Text("存在中间人攻击风险，已阻止连接。请联系服务器管理员核对指纹。\n\n\(hostKeyChallenge?.summaryText ?? "")")
        }
    }

    // MARK: - 区块

    private var header: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(server == nil ? String(localized: "连接远程服务器") : String(localized: "编辑服务器"))
                .font(.system(size: 15, weight: .semibold))
            Text("认证走你的 SSH 密钥：终端里能免密登录的机器，这里就能连上；需要密码的连接不支持。")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var fields: some View {
        VStack(alignment: .leading, spacing: 12) {
            LabeledContent("名称") {
                TextField("开发机", text: $alias)
                    .textFieldStyle(.roundedBorder)
                    .onChange(of: alias) { _, _ in resetTestState() }
            }

            LabeledContent("主机") {
                if !aliases.isEmpty {
                    Menu("SSH 配置") {
                        ForEach(aliases, id: \.self) { name in
                            Button(name) { host = name; user = ""; port = "" }
                        }
                    }.fixedSize()
                }
                TextField("dev.example.com 或 10.0.0.8", text: $host)
                    .textFieldStyle(.roundedBorder)
                    .onChange(of: host) { _, _ in resetTestState() }
            }

            // 用户名和端口都短，并排一行；「可选」写进占位符，不占标签位。
            LabeledContent("账号") {
                HStack(spacing: 8) {
                    TextField("用户名（可选）", text: $user)
                        .textFieldStyle(.roundedBorder)
                        .onChange(of: user) { _, _ in resetTestState() }
                    TextField("22", text: $port)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 90)
                        .onChange(of: port) { _, newValue in
                            let digits = newValue.filter(\.isNumber)
                            let bounded = String(digits.prefix(5))
                            if bounded != newValue { port = bounded }
                            resetTestState()
                        }
                }
            }
        }
    }

    private var testSection: some View {
        HStack(spacing: 10) {
            Button("测试连接") {
                Task { await test() }
            }
            .disabled(draftServer == nil || isBusy)

            if testState == .testing {
                ProgressView()
                    .controlSize(.small)
            }

            testResult
                .font(.callout)
                .lineLimit(2)
                .truncationMode(.tail)

            Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private var testResult: some View {
        switch testState {
        case .idle:
            Text("填好主机后先试一下，通过会显示远端 git 版本。")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
        case .testing:
            Text("正在连接…")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        case .passed(let version):
            Label(version, systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case .failed(let reason):
            Label(reason, systemImage: "xmark.circle.fill")
                .foregroundStyle(.red)
        }
    }

    private var footer: some View {
        HStack {
            if isSaving {
                ProgressView().controlSize(.small)
            }
            Spacer()
            Button("取消") {
                dismiss()
            }
            .keyboardShortcut(.cancelAction)

            Button(server == nil ? String(localized: "添加") : String(localized: "保存")) {
                Task { await save() }
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(draftServer == nil || isBusy)
        }
        .padding(14)
    }

    // MARK: - 状态

    private var isBusy: Bool {
        testState == .testing || isSaving || hostKeyChallenge != nil
    }

    private var trimmedHost: String {
        host.trimmingCharacters(in: .whitespaces)
    }

    /// 表单当前内容对应的配置。主机为空或端口不合法时返回 nil（保存按钮据此禁用）。
    private var draftServer: RemoteServer? {
        guard !trimmedHost.isEmpty else { return nil }
        var portNumber: Int?
        if !port.isEmpty {
            guard let value = Int(port), (1...65535).contains(value) else { return nil }
            portNumber = value
        }
        let trimmedUser = user.trimmingCharacters(in: .whitespaces)

        var value = server ?? RemoteServer()
        value.alias = alias
        value.host = trimmedHost
        value.user = trimmedUser.isEmpty ? nil : trimmedUser
        value.port = portNumber
        return value.isValidDestination ? value : nil
    }

    private func populate() {
        let config = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh/config")
        if let raw = try? String(contentsOf: config, encoding: .utf8) { aliases = RemoteServer.aliases(in: raw) }
        guard let server else { return }
        alias = server.alias
        host = server.host
        user = server.user ?? ""
        port = server.port.map(String.init) ?? ""
    }

    private func resetTestState() {
        clearHostKeyPrompt()
        if testState != .idle { testState = .idle }
    }

    private func clearHostKeyPrompt() {
        hostKeyChallenge = nil
        pendingHostKeyAction = nil
        showingHostKeyConfirm = false
        showingHostKeyMismatch = false
    }

    // MARK: - 动作

    private func ensureHostKeyTrusted(for candidate: RemoteServer, action: PendingHostKeyAction) async -> Bool {
        do {
            switch try await SSHHostKeyVerifier().verify(
                host: candidate.host, port: candidate.port ?? 22, checkMismatch: true
            ) {
            case .trusted:
                return true
            case .untrusted(let challenge):
                hostKeyChallenge = challenge
                pendingHostKeyAction = action
                showingHostKeyConfirm = true
                if action == .test { testState = .idle }
            case .mismatch(let challenge):
                hostKeyChallenge = challenge
                showingHostKeyMismatch = true
                testState = .failed(String(localized: "主机指纹不匹配，已阻止连接"))
            }
        } catch {
            testState = .failed(String(localized: "校验主机指纹失败：\(error.localizedDescription)"))
        }
        return false
    }

    private func trustAndContinue() async {
        guard let challenge = hostKeyChallenge, let action = pendingHostKeyAction,
              let candidate = draftServer, candidate.host == challenge.host,
              (candidate.port ?? 22) == challenge.port else {
            clearHostKeyPrompt()
            return
        }
        clearHostKeyPrompt()
        do {
            try SSHHostKeyVerifier().trust(challenge)
        } catch {
            testState = .failed(String(localized: "保存主机指纹失败：\(error.localizedDescription)"))
            return
        }
        switch action {
        case .test:
            testState = .testing
            await performTest(for: candidate, strictHostKey: true)
        case .save:
            isSaving = true
            defer { isSaving = false }
            await commitSave(candidate)
        }
    }

    private func test() async {
        guard !isBusy, let candidate = draftServer else { return }
        testState = .testing
        guard await ensureHostKeyTrusted(for: candidate, action: .test) else { return }
        await performTest(for: candidate, strictHostKey: true)
    }

    private func performTest(for candidate: RemoteServer, strictHostKey: Bool) async {
        // 测试也带着 BatchMode：密钥不可用时立刻失败，错误信息直接给用户。
        guard let transport = model.remoteTransport(for: candidate) else {
            testState = .failed(String(localized: "找不到系统 ssh"))
            return
        }
        do {
            let probeTransport = strictHostKey ? transport.withHostKeyPolicy(.strict) : transport
            testState = .passed(try await probeTransport.probe())
        } catch {
            testState = .failed(error.localizedDescription)
        }
    }

    private func save() async {
        guard !isBusy, let value = draftServer else { return }
        isSaving = true
        defer { isSaving = false }
        guard await ensureHostKeyTrusted(for: value, action: .save) else { return }
        await commitSave(value)
    }

    private func commitSave(_ value: RemoteServer) async {
        if server == nil {
            model.addRemoteServer(value)
            Task { await model.reconnect(value) }
        } else {
            await model.updateRemoteServer(value)
        }
        dismiss()
    }
}

struct AddRemoteProjectSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let server: RemoteServer
    @State private var path = "~"
    @State private var address = ""
    @State private var mode = 0
    @State private var listing: RemoteDirectory?
    @State private var selected = Set<String>()
    @State private var busy = false
    @State private var message = ""
    @State private var replacing: String?
    @State private var task: Task<Void, Never>?

    private var favorites: [String] { model.connections.favorites[server.id.uuidString] ?? [] }
    private var paths: [String] { model.registeredPaths(on: server) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label(server.displayName, systemImage: "server.rack").font(.headline)
                Spacer()
                Picker("操作", selection: $mode) {
                    Text("添加仓库").tag(0)
                    Text("克隆到服务器").tag(1)
                    Text("管理登记").tag(2)
                }.labelsHidden().pickerStyle(.segmented).fixedSize()
            }
            .onChange(of: mode) { _, _ in
                selected.removeAll()
                listing = nil
                if mode != 0 { replacing = nil }
                message = ""
                path = replacing ?? (mode == 1 ? "" : "~")
            }

            if mode == 2 {
                List(paths, id: \.self) { old in
                    HStack {
                        Text(old).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Button("重新定位") { replacing = old; mode = 0 }
                        Button("取消登记") { model.unregister(old, on: server) }
                    }
                }.overlay { if paths.isEmpty { Text("还没有登记仓库").foregroundStyle(.secondary) } }
                Text("取消登记会保留服务器上的所有文件。").foregroundStyle(.secondary)
            } else {
                if mode == 1 {
                    TextField("SSH 或 HTTPS 仓库地址", text: $address)
                    Text("使用服务器上的 Git 和访问权限。目标目录必须尚不存在。").foregroundStyle(.secondary)
                }
                if let replacing { Text("重新定位 \(replacing)").lineLimit(1) }
                HStack {
                    TextField(mode == 1 ? String(localized: "完整目标路径，如 ~/code/Arvello") : String(localized: "目录或仓库路径"), text: $path)
                        .textFieldStyle(.roundedBorder).onSubmit { if mode == 0 { browse(path) } }
                    if mode == 0 {
                        Button("浏览") { browse(path) }
                        Button("发现仓库") { browse(path, discover: true) }
                        Menu {
                            Button(favorites.contains(path) ? String(localized: "取消收藏") : String(localized: "收藏当前路径")) {
                                model.connections.toggleFavorite(path, on: server)
                            }
                            Divider()
                            ForEach(favorites, id: \.self) { item in Button(item) { browse(item) } }
                        } label: { Image(systemName: "star") }.fixedSize().help("常用目录")
                    }
                }
                if mode == 0 { directoryList }
                else { Spacer() }
            }
        }
        .disabled(busy)
        .padding(18)
        .safeAreaInset(edge: .bottom) {
            HStack {
                if busy { ProgressView().controlSize(.small) }
                Text(message).foregroundStyle(.secondary).lineLimit(3).textSelection(.enabled)
                Spacer()
                Button(busy ? String(localized: "停止") : String(localized: "关闭")) { if busy { task?.cancel() } else { dismiss() } }
                    .keyboardShortcut(.cancelAction)
                if mode != 2 {
                    Button(mode == 1 ? String(localized: "克隆并添加") : selected.isEmpty ? String(localized: "添加路径") : String(localized: "添加所选 \(selected.count) 项")) {
                        perform { channel in
                            if mode == 1 { try await channel.cloneProject(address, into: path) }
                            let targets = selected.isEmpty ? [path] : selected.sorted()
                            var failed = [String]()
                            for (index, item) in targets.enumerated() {
                                try Task.checkCancellation()
                                message = String(localized: "正在添加 \(index+1) / \(targets.count)")
                                if let repo = await model.addRemoteProject(item, on: server) {
                                    if let replacing, replacing != repo.root.path {
                                        model.unregister(replacing, on: server)
                                    }
                                } else { failed.append(item) }
                            }
                            if failed.isEmpty { dismiss() }
                            else { selected = Set(failed); message = String(localized: "未能添加 \(failed.count) 项，请检查连接和路径") }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(busy || path.isEmpty || (mode == 1 && address.isEmpty) || (replacing != nil && selected.count > 1))
                }
            }.padding(14)
        }
        .frame(width: 680, height: 465, alignment: .top)
        .onDisappear { task?.cancel() }
    }

    private var directoryList: some View {
        VStack(alignment: .leading) {
            if let listing {
                HStack {
                    Button("上一级") { browse((listing.path as NSString).deletingLastPathComponent) }
                        .disabled(listing.path == "/")
                    Spacer()
                    if replacing == nil {
                        Button("全选未登记仓库") {
                            selected = Set(listing.entries.filter { $0.repository && !paths.contains($0.path) }.map(\.path))
                        }
                        Button("清空选择") { selected.removeAll() }.disabled(selected.isEmpty)
                    }
                }
                List(listing.entries.filter(\.folder)) { item in
                    HStack {
                        if item.repository && !paths.contains(item.path) {
                            Toggle("", isOn: Binding(get: { selected.contains(item.path) }, set: { value in
                                if value { selected.insert(item.path) } else { selected.remove(item.path) }
                            })).labelsHidden()
                        }
                        Button {
                            browse(item.path)
                        } label: {
                            Label(String(item.path.dropFirst(listing.path == "/" ? 1 : listing.path.count + 1)),
                                  systemImage: item.repository ? "shippingbox" : "folder")
                        }.buttonStyle(.plain)
                        Spacer()
                        if paths.contains(item.path) { Text("已登记").foregroundStyle(.secondary) }
                    }
                }
            } else {
                ContentUnavailableView("选择远程目录", systemImage: "folder", description: Text(String(localized: "输入仓库路径直接添加，或在指定目录内查找三层以内的仓库。")))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onChange(of: path) { _, new in
            if new != listing?.path { listing = nil; selected.removeAll() }
        }
    }

    private func browse(_ target: String, discover: Bool = false) {
        perform { channel in
            let result = try await channel.directory(target, discover: discover)
            try Task.checkCancellation()
            path = result.path
            listing = result
            selected.removeAll()
            message = result.truncated ? String(localized: "已达到 5000 项上限，请缩小目录") : String(localized: "找到 \(result.entries.filter(\.repository).count) 个仓库")
        }
    }

    private func perform(_ operation: @escaping @MainActor (SSHTransport) async throws -> Void) {
        guard !busy else { return }
        guard model.remoteServers.contains(server), let channel = model.remoteTransport(for: server) else {
            message = String(localized: "服务器不可用")
            return
        }
        busy = true
        message = ""
        task = Task {
            defer { busy = false }
            do { try await operation(channel) }
            catch { message = Task.isCancelled ? String(localized: "已停止") : error.localizedDescription }
        }
    }
}
