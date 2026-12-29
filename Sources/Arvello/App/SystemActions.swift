import AppKit
import Foundation

/// 跟系统其他 app 打交道：在 Finder 显示、在终端打开、用编辑器打开、开网页。
enum SystemActions {
    static func revealInFinder(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    static func openInBrowser(_ string: String) {
        guard let url = URL(string: string) else { return }
        NSWorkspace.shared.open(url)
    }

    static func openInTerminal(
        _ url: URL, preferences: ExternalToolConfiguration = ExternalToolPreferences.shared.load()
    ) {
        open(url, with: preferences.resolveTerminalApp() ?? ExternalToolConfiguration().resolveTerminalApp())
    }

    static func openInEditor(
        _ url: URL, preferences: ExternalToolConfiguration = ExternalToolPreferences.shared.load()
    ) {
        open(url, with: preferences.resolveEditorApp())
    }

    // 直接把目录交给应用打开，无需 AppleScript 的自动化权限。
    private static func open(_ url: URL, with application: URL?) {
        guard let application else {
            NSWorkspace.shared.open(url)
            return
        }
        NSWorkspace.shared.open([url], withApplicationAt: application, configuration: NSWorkspace.OpenConfiguration())
    }

    static func openFile(
        in worktree: URL, path: String, line: Int? = nil,
        preferences: ExternalToolConfiguration = ExternalToolPreferences.shared.load()
    ) {
        let file = worktree.appendingPathComponent(path)
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        if let editor = preferences.resolveEditorOption(),
           let location = localEditorFileURL(path: file.path, line: line, editor: editor),
           NSWorkspace.shared.open(location) { return }
        openInEditor(file, preferences: preferences)
    }

    static func localEditorFileURL(path: String, line: Int?, editor: ExternalEditorOption) -> URL? {
        guard let line, line > 0, path.hasPrefix("/"),
              [.cursor, .vscode, .zed].contains(editor) else { return nil }
        var components = URLComponents()
        components.scheme = editor.rawValue
        components.host = "file"
        components.path = "\(path):\(line)"
        return components.url
    }

    static func remoteEditorURL(host: String, remotePath: String, editor: ExternalEditorOption) -> URL? {
        let invalid = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)
            .union(CharacterSet(charactersIn: "/\\?#"))
        guard let scheme = editor.remoteURLScheme, !host.isEmpty, !host.hasPrefix("-"),
              host.rangeOfCharacter(from: invalid) == nil else { return nil }
        let path = remotePath.hasPrefix("/") ? remotePath : "/" + remotePath
        var components = URLComponents()
        components.scheme = scheme
        components.host = "vscode-remote"
        components.path = "/ssh-remote+\(host)\(path)"
        return components.url
    }

    @discardableResult
    static func openRemoteInEditor(
        host: String, remotePath: String, editor: ExternalEditorOption? = nil,
        preferences: ExternalToolConfiguration = ExternalToolPreferences.shared.load()
    ) -> Bool {
        guard let selected = preferences.resolveRemoteEditor(preferred: editor),
              let url = remoteEditorURL(host: host, remotePath: remotePath, editor: selected) else { return false }
        return NSWorkspace.shared.open(url)
    }

    @discardableResult
    static func openRemoteInEditor(
        server: RemoteServer, remotePath: String, editor: ExternalEditorOption? = nil,
        preferences: ExternalToolConfiguration = ExternalToolPreferences.shared.load()
    ) -> Bool {
        var destination = server.destination
        if let port = server.port, port != 22 { destination += ":\(port)" }
        return openRemoteInEditor(host: destination, remotePath: remotePath, editor: editor, preferences: preferences)
    }

    static func externalDiffArguments(
        path: String, staged: Bool, tool: ExternalDiffToolOption, customCommand: String
    ) -> [String] {
        var arguments = toolConfiguration(tool, customCommand: customCommand, merge: false)
        arguments += ["difftool", "--no-prompt"]
        if staged { arguments.append("--staged") }
        return arguments + ["--", path]
    }

    static func externalMergeArguments(
        path: String, tool: ExternalDiffToolOption, customCommand: String
    ) -> [String] {
        toolConfiguration(tool, customCommand: customCommand, merge: true) + ["mergetool", "--no-prompt", "--", path]
    }

    // 只对这次 Git 调用生效，文件名始终作为独立参数传递。
    private static func toolConfiguration(
        _ tool: ExternalDiffToolOption, customCommand: String, merge: Bool
    ) -> [String] {
        let mode = merge ? "merge" : "diff"
        let command: String?
        switch tool {
        case .gitConfig:
            return []
        case .custom:
            guard !customCommand.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
            command = customCommand
        case .cursor, .vscode:
            let executable = tool == .cursor ? "cursor" : "code"
            command = merge
                ? "\(executable) --wait --merge \"$LOCAL\" \"$REMOTE\" \"$BASE\" \"$MERGED\""
                : "\(executable) --wait --diff \"$LOCAL\" \"$REMOTE\""
        case .kaleidoscope:
            command = merge
                ? "ksdiff --merge --output \"$MERGED\" --base \"$BASE\" -- \"$LOCAL\" \"$REMOTE\""
                : "ksdiff --partial-changeset --relative-path \"$MERGED\" -- \"$LOCAL\" \"$REMOTE\""
        default:
            command = nil
        }
        let name = tool.gitToolName ?? "arvello-custom"
        var arguments = ["-c", "\(mode).tool=\(name)"]
        if let command { arguments += ["-c", "\(mode)tool.\(name).cmd=\(command)"] }
        return arguments
    }

    static func openExternalDiff(
        in worktree: URL, path: String, staged: Bool = false,
        preferences: ExternalToolConfiguration = ExternalToolPreferences.shared.load()
    ) async throws {
        let arguments = externalDiffArguments(
            path: path, staged: staged, tool: preferences.diffTool, customCommand: preferences.customDiffCommand
        )
        try await launchGit(in: worktree, arguments: arguments)
    }

    static func openExternalMerge(
        in worktree: URL, path: String,
        preferences: ExternalToolConfiguration = ExternalToolPreferences.shared.load()
    ) async throws {
        let arguments = externalMergeArguments(
            path: path, tool: preferences.mergeTool, customCommand: preferences.customMergeCommand
        )
        try await launchGit(in: worktree, arguments: arguments)
    }

    // 用户可能需要很久才能完成合并。只检查启动错误，不等待退出，也不设置超时。
    private static func launchGit(in worktree: URL, arguments: [String]) async throws {
        guard let git = await ToolLocator.shared.locate("git"),
              FileManager.default.isExecutableFile(atPath: git.path) else { throw ArvelloError.gitNotFound }
        let environment = await ToolLocator.shared.childEnvironment()
        let process = Process()
        process.executableURL = git
        process.currentDirectoryURL = worktree
        process.arguments = arguments
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
    }

    static func copyToPasteboard(_ string: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(string, forType: .string)
    }
}
