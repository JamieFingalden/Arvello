import AppKit
import SwiftUI

// MARK: - 颜色工具

extension Color {
    /// 从 GitHub 标签的六位十六进制色值构造颜色（不带 `#`）。
    init?(hex: String) {
        let cleaned = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        guard cleaned.count == 6, let value = UInt32(cleaned, radix: 16) else { return nil }
        self.init(
            .sRGB,
            red: Double((value >> 16) & 0xFF) / 255,
            green: Double((value >> 8) & 0xFF) / 255,
            blue: Double(value & 0xFF) / 255
        )
    }

    /// 在这个背景色上应该用黑字还是白字。
    ///
    /// GitHub 的标签颜色用户可以随便设，从 `f9d0c4` 到 `0e8a16` 都有。
    /// 固定用白字的话浅色标签会完全看不见，所以按感知亮度选。
    var contrastingText: Color {
        guard let components = NSColor(self).usingColorSpace(.sRGB) else { return .black }
        // ITU-R BT.601 的亮度权重：人眼对绿色最敏感，对蓝色最不敏感。
        let luminance = 0.299 * components.redComponent
            + 0.587 * components.greenComponent
            + 0.114 * components.blueComponent
        return luminance > 0.6 ? .black : .white
    }
}

// MARK: - 接入指引

/// 认不出 origin 属于哪个平台时显示的指引。
///
/// 重点是**照着能做完**：命令拼好、可以一键复制、跑完点一下就重新检测。
/// 只说一句「不支持这个远端」等于把用户扔进 glab 的文档里自己找路。
struct ForgeSetupView: View {
    @Environment(AppModel.self) private var appModel
    let repository: RepositoryModel
    let setup: AppModel.ForgeSetup

    @State private var isDetecting = false
    @State private var copiedCommand: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 8) {
                    Label("还没接入这个平台", systemImage: "link.badge.plus")
                        .font(.system(size: 15, weight: .semibold))
                    Text(setup.summary)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if !setup.steps.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(setup.steps) { step in
                            VStack(alignment: .leading, spacing: 5) {
                                Text(step.text)
                                    .font(.system(size: 11.5, weight: .medium))

                                HStack(spacing: 8) {
                                    Text(step.command)
                                        .font(.system(size: 11, design: .monospaced))
                                        .textSelection(.enabled)
                                        .fixedSize(horizontal: false, vertical: true)
                                        .frame(maxWidth: .infinity, alignment: .leading)

                                    Button {
                                        SystemActions.copyToPasteboard(step.command)
                                        copiedCommand = step.command
                                    } label: {
                                        Image(systemName: copiedCommand == step.command
                                              ? "checkmark" : "doc.on.doc")
                                            .font(.system(size: 10))
                                    }
                                    .buttonStyle(.borderless)
                                    .help("复制命令")
                                }
                                .padding(9)
                                .background(ArvelloStyle.content,
                                            in: RoundedRectangle(cornerRadius: 7))
                                .overlay {
                                    RoundedRectangle(cornerRadius: 7).stroke(.separator, lineWidth: 0.5)
                                }
                            }
                        }
                    }
                }

                HStack(spacing: 10) {
                    Button {
                        Task {
                            isDetecting = true
                            await appModel.redetectForges()
                            isDetecting = false
                        }
                    } label: {
                        Label("重新检测", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(isDetecting)

                    if isDetecting { ProgressView().controlSize(.small) }

                    Text("在终端里跑完上面任一条之后点它，不用重启 Arvello。")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                }

                Divider()

                // 明确说清楚「不可用的只是评审那一块」，免得用户以为整个仓库废了。
                Label("工作树、提交、diff、推送这些都不受影响 —— 它们只用 git，跟平台无关。",
                      systemImage: "info.circle")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(22)
            .frame(maxWidth: 620, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}
