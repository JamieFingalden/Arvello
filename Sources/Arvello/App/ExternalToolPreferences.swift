import AppKit
import SwiftUI
import UniformTypeIdentifiers

enum ExternalEditorOption: String, CaseIterable, Identifiable, Codable, Sendable {
    case auto, cursor, vscode, zed, intellij, webstorm, sublime, xcode, custom

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .auto: String(localized: "自动检测")
        case .cursor: "Cursor"
        case .vscode: "Visual Studio Code"
        case .zed: "Zed"
        case .intellij: "IntelliJ IDEA"
        case .webstorm: "WebStorm"
        case .sublime: "Sublime Text"
        case .xcode: "Xcode"
        case .custom: String(localized: "自定义")
        }
    }

    var candidateAppPaths: [String] {
        switch self {
        case .auto, .custom: []
        case .intellij: ["/Applications/IntelliJ IDEA.app", "/Applications/IntelliJ IDEA CE.app"]
        default: ["/Applications/\(displayName).app"]
        }
    }

    var supportsRemoteSSH: Bool { remoteURLScheme != nil }

    var remoteURLScheme: String? {
        switch self {
        case .cursor, .vscode: rawValue
        default: nil
        }
    }
}

enum ExternalTerminalOption: String, CaseIterable, Identifiable, Codable, Sendable {
    case auto, iterm, ghostty, warp, wezterm, kitty, terminal, custom

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .auto: String(localized: "自动检测")
        case .iterm: "iTerm2"
        case .ghostty: "Ghostty"
        case .warp: "Warp"
        case .wezterm: "WezTerm"
        case .kitty: "kitty"
        case .terminal: String(localized: "系统终端")
        case .custom: String(localized: "自定义")
        }
    }

    var candidateAppPaths: [String] {
        switch self {
        case .auto, .custom: []
        case .iterm: ["/Applications/iTerm.app"]
        case .terminal: ["/System/Applications/Utilities/Terminal.app"]
        default: ["/Applications/\(displayName).app"]
        }
    }
}

enum ExternalDiffToolOption: String, CaseIterable, Identifiable, Codable, Sendable {
    case gitConfig, vscode, cursor, opendiff, meld, kaleidoscope, beyondCompare, custom

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .gitConfig: String(localized: "使用 Git 配置")
        case .vscode: "Visual Studio Code"
        case .cursor: "Cursor"
        case .opendiff: "FileMerge (opendiff)"
        case .meld: "Meld"
        case .kaleidoscope: "Kaleidoscope"
        case .beyondCompare: "Beyond Compare"
        case .custom: String(localized: "自定义")
        }
    }

    var gitToolName: String? {
        switch self {
        case .gitConfig, .custom: nil
        case .kaleidoscope: "ksdiff"
        case .beyondCompare: "bc"
        default: rawValue
        }
    }
}

struct ExternalToolConfiguration: Equatable, Codable, Sendable {
    var editor: ExternalEditorOption = .auto
    var customEditorPath = ""
    var terminal: ExternalTerminalOption = .auto
    var customTerminalPath = ""
    var diffTool: ExternalDiffToolOption = .gitConfig
    var customDiffCommand = ""
    var mergeTool: ExternalDiffToolOption = .gitConfig
    var customMergeCommand = ""

    func resolveEditorApp(fileExists: (String) -> Bool = FileManager.default.fileExists(atPath:)) -> URL? {
        resolveEditor(fileExists: fileExists)?.url
    }

    func resolveEditorOption(fileExists: (String) -> Bool = FileManager.default.fileExists(atPath:)) -> ExternalEditorOption? {
        resolveEditor(fileExists: fileExists)?.option
    }

    private func resolveEditor(fileExists: (String) -> Bool) -> (option: ExternalEditorOption, url: URL)? {
        // 自动检测时跳过之前留存的自定义路径。
        let options = editor == .auto ? ExternalEditorOption.allCases.filter { $0 != .custom } : [editor]
        for option in options {
            let paths = option == .custom ? [customEditorPath] : option.candidateAppPaths
            if let url = firstApp(in: paths, fileExists: fileExists) { return (option, url) }
        }
        return nil
    }

    func resolveTerminalApp(fileExists: (String) -> Bool = FileManager.default.fileExists(atPath:)) -> URL? {
        let paths: [String] = switch terminal {
        case .auto: ExternalTerminalOption.allCases.flatMap(\.candidateAppPaths)
        case .custom: [customTerminalPath]
        default: terminal.candidateAppPaths
        }
        return firstApp(in: paths, fileExists: fileExists)
    }

    private func firstApp(in paths: [String], fileExists: (String) -> Bool) -> URL? {
        for path in paths {
            let expanded = (path as NSString).expandingTildeInPath
            if expanded.hasPrefix("/"), fileExists(expanded) { return URL(fileURLWithPath: expanded) }
        }
        return nil
    }

    func resolveRemoteEditor(
        preferred: ExternalEditorOption? = nil,
        fileExists: (String) -> Bool = FileManager.default.fileExists(atPath:)
    ) -> ExternalEditorOption? {
        let options = [preferred ?? .auto, editor, .cursor, .vscode]
        return options.first { $0.supportsRemoteSSH && $0.candidateAppPaths.contains(where: fileExists) }
    }
}

/// 只持有不可变的 UserDefaults 引用，读写由系统保证线程安全。
struct ExternalToolPreferences: @unchecked Sendable {
    static let shared = ExternalToolPreferences()
    // 分开保存，配置迁移只需读取工具名称，不会带走本机路径或命令模板。
    private enum Key {
        static let editor = "arvello.external.editor"
        static let customEditorPath = "arvello.external.customEditorPath"
        static let terminal = "arvello.external.terminal"
        static let customTerminalPath = "arvello.external.customTerminalPath"
        static let diffTool = "arvello.external.diffTool"
        static let customDiffCommand = "arvello.external.customDiffCommand"
        static let mergeTool = "arvello.external.mergeTool"
        static let customMergeCommand = "arvello.external.customMergeCommand"
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func load() -> ExternalToolConfiguration {
        func string(_ key: String) -> String { defaults.string(forKey: key) ?? "" }
        return ExternalToolConfiguration(
            editor: ExternalEditorOption(rawValue: string(Key.editor)) ?? .auto,
            customEditorPath: string(Key.customEditorPath),
            terminal: ExternalTerminalOption(rawValue: string(Key.terminal)) ?? .auto,
            customTerminalPath: string(Key.customTerminalPath),
            diffTool: ExternalDiffToolOption(rawValue: string(Key.diffTool)) ?? .gitConfig,
            customDiffCommand: string(Key.customDiffCommand),
            mergeTool: ExternalDiffToolOption(rawValue: string(Key.mergeTool)) ?? .gitConfig,
            customMergeCommand: string(Key.customMergeCommand)
        )
    }

    func save(_ configuration: ExternalToolConfiguration) {
        defaults.set(configuration.editor.rawValue, forKey: Key.editor)
        defaults.set(configuration.customEditorPath, forKey: Key.customEditorPath)
        defaults.set(configuration.terminal.rawValue, forKey: Key.terminal)
        defaults.set(configuration.customTerminalPath, forKey: Key.customTerminalPath)
        defaults.set(configuration.diffTool.rawValue, forKey: Key.diffTool)
        defaults.set(configuration.customDiffCommand, forKey: Key.customDiffCommand)
        defaults.set(configuration.mergeTool.rawValue, forKey: Key.mergeTool)
        defaults.set(configuration.customMergeCommand, forKey: Key.customMergeCommand)
    }
}

struct ExternalToolPreferencesSection: View {
    private let preferences: ExternalToolPreferences
    @State private var configuration: ExternalToolConfiguration

    init(preferences: ExternalToolPreferences = .shared) {
        self.preferences = preferences
        _configuration = State(initialValue: preferences.load())
    }

    var body: some View {
        Section("外部工具") {
            Picker("默认编辑器", selection: $configuration.editor) {
                ForEach(ExternalEditorOption.allCases) { Text($0.displayName).tag($0) }
            }
            if configuration.editor == .custom { applicationField($configuration.customEditorPath) }
            status(configuration.resolveEditorApp())

            Picker("默认终端", selection: $configuration.terminal) {
                ForEach(ExternalTerminalOption.allCases) { Text($0.displayName).tag($0) }
            }
            if configuration.terminal == .custom { applicationField($configuration.customTerminalPath) }
            status(configuration.resolveTerminalApp())

            toolPicker(String(localized: "外部 Diff 工具"), selection: $configuration.diffTool, command: $configuration.customDiffCommand,
                       example: "code --wait --diff \"$LOCAL\" \"$REMOTE\"")
            toolPicker(String(localized: "外部 Merge 工具"), selection: $configuration.mergeTool, command: $configuration.customMergeCommand,
                       example: "code --wait --merge \"$LOCAL\" \"$REMOTE\" \"$BASE\" \"$MERGED\"")
        }
        .onChange(of: configuration) { _, value in preferences.save(value) }
    }

    private func status(_ url: URL?) -> some View {
        Text(url.map { String(localized: "已检测到 \($0.path)") } ?? String(localized: "未找到应用"))
            .font(ArvelloStyle.caption)
            .foregroundStyle(.secondary)
            .textSelection(.enabled)
    }

    private func applicationField(_ path: Binding<String>) -> some View {
        HStack {
            TextField("应用路径", text: path)
            Button("选择 .app…") {
                let panel = NSOpenPanel()
                panel.allowedContentTypes = [UTType.application]
                panel.canChooseDirectories = false
                if panel.runModal() == .OK, let url = panel.url { path.wrappedValue = url.path }
            }
        }
    }

    @ViewBuilder
    private func toolPicker(
        _ title: String, selection: Binding<ExternalDiffToolOption>, command: Binding<String>, example: String
    ) -> some View {
        Picker(title, selection: selection) {
            ForEach(ExternalDiffToolOption.allCases) { Text($0.displayName).tag($0) }
        }
        if selection.wrappedValue == .custom {
            TextField("命令模板", text: command, prompt: Text(example))
                .font(.system(.caption, design: .monospaced))
            Text("Git 会通过 Shell 执行此命令，请仅使用可信模板。")
                .font(ArvelloStyle.caption)
                .foregroundStyle(.secondary)
        }
    }
}
