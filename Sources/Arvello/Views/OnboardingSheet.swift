import SwiftUI

enum OnboardingPreferences {
    static let dismissedKey = "arvello.onboarding.dismissed"

    static func shouldShowAutomatically(defaults: UserDefaults = .standard) -> Bool {
        !defaults.bool(forKey: dismissedKey)
    }

    static func setDismissed(_ dismissed: Bool, defaults: UserDefaults = .standard) {
        defaults.set(dismissed, forKey: dismissedKey)
    }
}

struct OnboardingSheet: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openSettings) private var openSettings

    var onOpenPreferences: (() -> Void)? = nil
    var onOpenLocalRepository: (() -> Void)? = nil
    var onConnectRemoteServer: (() -> Void)? = nil

    @State private var step = 0
    @State private var optedOut = !OnboardingPreferences.shouldShowAutomatically()
    @State private var installed: Set<String> = []
    @State private var detecting = true
    @State private var copiedCommand: String?
    @State private var showsServer = false

    private let titles = [String(localized: "检查开发工具"), String(localized: "了解 AI 辅助"), String(localized: "打开第一个仓库")]

    var body: some View {
        VStack(alignment: .leading, spacing: ArvelloStyle.Space.lg) {
            HStack {
                Text("欢迎使用 Arvello").font(ArvelloStyle.title)
                Spacer()
                Text("第 \(step + 1) 步，共 \(titles.count) 步")
                    .font(ArvelloStyle.metadata)
                    .foregroundStyle(.secondary)
            }
            ProgressView(value: Double(step + 1), total: Double(titles.count))
            Text(titles[step]).font(ArvelloStyle.sectionTitle)
            VStack(alignment: .leading, spacing: ArvelloStyle.Space.md) {
                switch step {
                case 0: tools
                case 1: ai
                default: repositories
                }
            }
            .font(ArvelloStyle.body)
            .frame(maxWidth: .infinity, minHeight: 200, alignment: .topLeading)
            Divider()
            HStack {
                Toggle("以后不再自动显示", isOn: $optedOut)
                    .onChange(of: optedOut) { _, value in OnboardingPreferences.setDismissed(value) }
                Spacer()
                Button("上一步") { step -= 1 }.disabled(step == 0)
                Button(step == titles.count - 1 ? String(localized: "完成") : String(localized: "下一步")) {
                    if step == titles.count - 1 { dismiss() } else { step += 1 }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(ArvelloStyle.Space.section)
        .frame(width: 520)
        .task { await detectTools() }
        .sheet(isPresented: $showsServer) { RemoteServerSheet().environment(app) }
    }

    @ViewBuilder
    private var tools: some View {
        Text("Git 用于本地操作。要查看评审请求，请登录 gh 或 glab，或在设置中添加 Gitea 服务器。")
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        VStack(spacing: ArvelloStyle.Space.sm) {
            toolRow("git", platform: nil)
            toolRow("gh", platform: .github)
            toolRow("glab", platform: .gitlab)
        }
        .padding(ArvelloStyle.Space.md)
        .background(ArvelloStyle.secondarySurface, in: RoundedRectangle(cornerRadius: ArvelloStyle.radius))
        Button("重新检测") {
            Task { await detectTools(refresh: true) }
        }
        .disabled(detecting)
    }

    private func toolRow(_ name: String, platform: ForgeKind?) -> some View {
        let found = installed.contains(name)
        let ready = found && (platform.map { app.availability(of: $0).isReady } ?? true)
        let status = ready ? (platform == nil ? String(localized: "已安装") : String(localized: "已登录")) : (found ? String(localized: "未登录") : String(localized: "未安装"))
        let install = name == "git" ? "xcode-select --install" : "brew install \(name)"
        let command = found ? "\(name) auth login" : install

        return HStack(spacing: ArvelloStyle.Space.sm) {
            Text(name).monospaced().frame(width: 48, alignment: .leading)
            if detecting {
                Text("检测中…").foregroundStyle(.secondary)
            } else {
                Label(status, systemImage: ready ? "checkmark.circle.fill" : "minus.circle")
                    .foregroundStyle(ready ? Color.green : Color.secondary)
                Spacer()
                if !ready {
                    Button(copiedCommand == command ? String(localized: "已复制") : (found ? String(localized: "复制登录命令") : String(localized: "复制安装命令"))) {
                        SystemActions.copyToPasteboard(command)
                        copiedCommand = command
                    }
                    .controlSize(.small)
                    .help(command)
                }
            }
        }
        .frame(maxWidth: .infinity, minHeight: ArvelloStyle.buttonHeight, alignment: .leading)
    }

    private func detectTools(refresh: Bool = false) async {
        detecting = true
        copiedCommand = nil
        // 重新探测平台时，AppModel 会先调用 ToolLocator.shared.forgetMissingTools()。
        if refresh { await app.redetectForges() }
        var names = Set<String>()
        for name in ["git", "gh", "glab"] {
            if await ToolLocator.shared.locate(name) != nil { names.insert(name) }
        }
        installed = names
        detecting = false
    }

    @ViewBuilder
    private var ai: some View {
        Label("AI 辅助为可选功能，默认关闭。", systemImage: "sparkles")
        Text("启用后，可以生成提交信息、起草 PR 描述，或辅助审查代码。")
        Text("在设置的「AI 生成」中选择 Codex CLI 或 OpenAI 兼容 API。API Key 保存在 macOS 钥匙串中。")
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        Button("前往 AI 设置") {
            if let onOpenPreferences { onOpenPreferences() } else { openSettings() }
        }
    }

    @ViewBuilder
    private var repositories: some View {
        Text("选择本机的 Git 仓库，或通过 SSH 连接远程开发服务器。")
        Button {
            dismiss()
            if let onOpenLocalRepository {
                onOpenLocalRepository()
            } else {
                Task { await FolderPicker.openRepository(into: app) }
            }
        } label: {
            Label("打开本地仓库…", systemImage: "folder")
        }
        Button {
            if let onConnectRemoteServer {
                dismiss()
                onConnectRemoteServer()
            } else {
                showsServer = true
            }
        } label: {
            Label("连接远程服务器…", systemImage: "server.rack")
        }
        Text("安装命令行工具后，在仓库目录运行 `arvello .` 即可打开 Arvello。")
            .font(ArvelloStyle.metadata)
            .foregroundStyle(.secondary)
    }
}
