import SwiftUI

struct GiteaPreferences: View {
    @Environment(AppModel.self) private var app
    @State private var address = ""
    @State private var token = ""
    @State private var feedback = ""
    @State private var busy = false

    var body: some View {
        Section("Gitea / Forgejo") {
            ForEach(app.giteaServers.urls, id: \.self) { url in
                HStack {
                    Text(url.absoluteString)
                    Spacer()
                    Button("移除", role: .destructive) { update(url, token: nil) }
                }
            }
            TextField("服务器地址", text: $address, prompt: Text("https://codeberg.org"))
            SecureField("访问令牌", text: $token)
            Text("请输入 HTTPS 站点地址。令牌仅保存在此 Mac 的钥匙串中。")
                .font(ArvelloStyle.caption).foregroundStyle(.secondary)
            HStack {
                Button("测试连接并保存") {
                    guard let url = GiteaServers.parse(address) else {
                        feedback = String(localized: "请输入有效的 HTTPS 服务器地址。")
                        return
                    }
                    update(url, token: token.trimmingCharacters(in: .whitespacesAndNewlines))
                }
                .disabled(token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if busy { ProgressView().controlSize(.small) }
                Text(feedback).font(ArvelloStyle.caption).textSelection(.enabled)
            }
        }
        .disabled(busy)
    }

    private func update(_ url: URL, token: String?) {
        busy = true
        feedback = ""
        Task {
            defer { busy = false }
            do {
                if let token {
                    let client = GiteaClient(config: .init(baseURL: url, owner: "", repo: "", token: token))
                    let user = try await client.user()
                    try app.giteaServers.update(url, token: token)
                    feedback = String(localized: "已连接为 \(user.login)")
                    address = ""
                    self.token = ""
                } else {
                    try app.giteaServers.update(url, token: nil)
                }
                await app.redetectForges()
            } catch {
                feedback = error.localizedDescription
            }
        }
    }
}
