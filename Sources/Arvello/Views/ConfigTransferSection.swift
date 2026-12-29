import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ConfigTransferSection: View {
    private let defaults: UserDefaults
    private let onImported: ((ConfigImportResult) -> Void)?
    @State private var feedback: (success: Bool, message: String)?

    init(defaults: UserDefaults = .standard, onImported: ((ConfigImportResult) -> Void)? = nil) {
        self.defaults = defaults
        self.onImported = onImported
    }

    var body: some View {
        Section("配置导入与导出") {
            Text("配置包含仓库路径、服务器地址和使用偏好，不包含 API 密钥与 SSH 密钥。导入会合并仓库列表并更新偏好。")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("导出配置（JSON）…", action: exportConfig)
                Button("导入配置（JSON）…", action: importConfig)
            }
            if let feedback {
                Label(feedback.message, systemImage: feedback.success ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(feedback.success ? Color.green : Color.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func exportConfig() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "arvello-config.json"
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try ConfigTransfer.write(to: url, from: defaults)
            feedback = (true, String(localized: "已导出到 \(url.lastPathComponent)。"))
        } catch {
            feedback = (false, String(localized: "导出失败：\(error.localizedDescription)"))
        }
    }

    private func importConfig() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let result = try ConfigTransfer.readAndImport(from: url, into: defaults)
            feedback = (true, result.summary)
            onImported?(result)
        } catch {
            feedback = (false, String(localized: "导入失败：\(error.localizedDescription)"))
        }
    }
}
