import AppKit
import Darwin
import Foundation

enum ArvelloLaunchAction: Equatable, Sendable {
    case openRepository(URL)
    case openWorktree(repo: URL, branch: String)
    case openPullRequest(repo: URL, number: Int)
}

enum ArvelloCLI {
    static let urlScheme = "arvello"
    @MainActor static var pendingLaunchAction: ArvelloLaunchAction? = nil

    static func parse(
        arguments: [String],
        currentDirectory: URL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    ) -> ArvelloLaunchAction? {
        parseCommand(arguments, currentDirectory: currentDirectory).action
    }

    static func validationError(for arguments: [String]) -> String? {
        parseCommand(arguments, currentDirectory: URL(fileURLWithPath: FileManager.default.currentDirectoryPath)).error
    }

    private static func parseCommand(
        _ arguments: [String], currentDirectory: URL
    ) -> (action: ArvelloLaunchAction?, error: String?) {
        // 既接受完整的命令行，也接受去掉程序名后的参数。
        var args = arguments[...]
        if let first = args.first, (first as NSString).lastPathComponent.lowercased() == "arvello",
           first == "arvello" || first == "Arvello" || args.count > 1 {
            args = args.dropFirst()
        }
        guard let command = args.first, !command.hasPrefix("-"),
              !args.contains(where: { ["--doctor", "--help", "-h"].contains($0) }) else { return (nil, nil) }

        func repository(_ path: String) -> URL? {
            guard validText(path), !path.hasPrefix("-") else { return nil }
            if path == "." { return currentDirectory.standardizedFileURL }
            let expanded = (path as NSString).expandingTildeInPath
            if expanded.hasPrefix("/") { return URL(fileURLWithPath: expanded).standardizedFileURL }
            return currentDirectory.appendingPathComponent(expanded).standardizedFileURL
        }

        guard ["wt", "worktree", "pr"].contains(command) else {
            guard args.count == 1 else { return (nil, nil) }
            if command.hasPrefix("\(urlScheme):") || command.contains("://") {
                return (URL(string: command).flatMap { parse(url: $0) }, nil)
            }
            return (repository(command).map(ArvelloLaunchAction.openRepository), nil)
        }

        var values = Array(args.dropFirst())
        var path = "."
        let pathError = "请用 --repo <路径> 或最后一个位置参数指定一个仓库。"
        if let flag = values.firstIndex(of: "--repo") {
            guard values.indices.contains(flag + 1) else { return (nil, pathError) }
            path = values[flag + 1]
            values.removeSubrange(flag...flag + 1)
        } else if values.count == 2 {
            path = values.removeLast()
        }
        guard let repo = repository(path), values.count <= 1 else { return (nil, pathError) }
        if command == "pr" {
            guard let value = values.first,
                  let number = positiveNumber(value.hasPrefix("#") ? String(value.dropFirst()) : value)
            else { return (nil, "请提供有效的 PR 编号，例如 arvello pr 123。") }
            return (.openPullRequest(repo: repo, number: number), nil)
        }
        guard let branch = values.first, validBranch(branch) else {
            return (nil, "请提供工作树分支名，例如 arvello wt feature/login。")
        }
        return (.openWorktree(repo: repo, branch: branch), nil)
    }

    private static func validText(_ value: String) -> Bool {
        !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            value.rangeOfCharacter(from: .controlCharacters) == nil
    }

    private static func validBranch(_ value: String) -> Bool {
        validText(value) && !value.hasPrefix("-") && !value.contains(" ")
    }

    private static func positiveNumber(_ value: String) -> Int? {
        guard value.utf8.allSatisfy({ (48...57).contains($0) }), let number = Int(value), number > 0 else { return nil }
        return number
    }

    static func url(for action: ArvelloLaunchAction) -> URL {
        var components = URLComponents()
        components.scheme = urlScheme
        let repo: URL
        var items: [URLQueryItem] = []
        switch action {
        case .openRepository(let root):
            components.host = "open"
            repo = root
        case .openWorktree(let root, let branch):
            components.host = "worktree"
            repo = root
            items.append(URLQueryItem(name: "branch", value: branch))
        case .openPullRequest(let root, let number):
            components.host = "pr"
            repo = root
            items.append(URLQueryItem(name: "number", value: String(number)))
        }
        components.queryItems = [URLQueryItem(name: "repo", value: repo.path)] + items
        // 协议和主机均为常量，所有外部输入都由 URLQueryItem 编码。
        return components.url!
    }

    static func parse(url: URL) -> ArvelloLaunchAction? {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = parts.scheme, [urlScheme, "grove"].contains(scheme.lowercased()), let host = parts.host, parts.user == nil, parts.password == nil,
              parts.port == nil, parts.path.isEmpty, parts.fragment == nil,
              let items = parts.queryItems else { return nil }
        var values: [String: String] = [:]
        for item in items {
            guard let value = item.value, validText(value), values[item.name] == nil else { return nil }
            values[item.name] = value
        }
        guard let path = values["repo"], path.hasPrefix("/") else { return nil }
        let repo = URL(fileURLWithPath: path).standardizedFileURL
        switch host {
        case "open" where values.count == 1:
            return .openRepository(repo)
        case "worktree" where values.count == 2:
            guard let branch = values["branch"], validBranch(branch) else { return nil }
            return .openWorktree(repo: repo, branch: branch)
        case "pr" where values.count == 2:
            guard let raw = values["number"], let number = positiveNumber(raw) else { return nil }
            return .openPullRequest(repo: repo, number: number)
        default:
            return nil
        }
    }

    @discardableResult
    static func openInApp(_ action: ArvelloLaunchAction) -> Bool {
        NSWorkspace.shared.open(url(for: action))
    }
}

enum ArvelloCLIInstaller {
    enum InstallLocation: String, CaseIterable, Identifiable, Sendable {
        case localBin, usrLocalBin

        var id: String { rawValue }
        var displayName: String { self == .localBin ? "~/.local/bin/arvello" : "/usr/local/bin/arvello" }
    }

    private enum InstallError: LocalizedError {
        case occupied(String)
        case missing(String)

        var errorDescription: String? {
            switch self {
            case .occupied(let path): "为保护已有文件，无法替换或删除 \(path)。"
            case .missing(let path): "找不到 Arvello 可执行文件 \(path)。"
            }
        }
    }

    static func targetURL(
        for location: InstallLocation = .localBin,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        switch location {
        case .localBin: homeDirectory.appendingPathComponent(".local/bin/arvello")
        case .usrLocalBin: URL(fileURLWithPath: "/usr/local/bin/arvello")
        }
    }

    static func installedExecutablePath(at target: URL) -> String? {
        guard let path = try? FileManager.default.destinationOfSymbolicLink(atPath: target.path) else { return nil }
        return URL(fileURLWithPath: path, relativeTo: target.deletingLastPathComponent()).standardizedFileURL.path
    }

    static func isInstalled(
        currentExecutable: URL, location: InstallLocation = .localBin,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> Bool {
        let target = targetURL(for: location, homeDirectory: homeDirectory)
        guard let path = installedExecutablePath(at: target), FileManager.default.fileExists(atPath: path) else {
            return false
        }
        return URL(fileURLWithPath: path).resolvingSymlinksInPath().path == currentExecutable.resolvingSymlinksInPath().path
    }

    static func isInstalled(
        location: InstallLocation = .localBin,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> Bool {
        guard let executable = Bundle.main.executableURL else { return false }
        return isInstalled(currentExecutable: executable, location: location, homeDirectory: homeDirectory)
    }

    // 不跟随目标链接，即使旧版本应用已被移走，也能更新或移除失效的链接。
    private static func replaceableItemExists(at target: URL, executable: URL?) throws -> Bool {
        let manager = FileManager.default
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try manager.attributesOfItem(atPath: target.path)
        } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
            return false
        }
        let type = attributes[.type] as? FileAttributeType
        if type == .typeSymbolicLink { return true }
        // 旧版本可能直接复制了可执行文件。仅同名不能证明它属于 Arvello。
        if type == .typeRegular, let executable, manager.isExecutableFile(atPath: target.path),
           let size = attributes[.size] as? NSNumber, size.intValue > 0,
           target.resolvingSymlinksInPath().path != executable.resolvingSymlinksInPath().path,
           manager.contentsEqual(atPath: target.path, andPath: executable.path) { return true }
        throw InstallError.occupied(target.path)
    }

    @discardableResult
    static func install(
        executable: URL, location: InstallLocation = .localBin,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) throws -> URL {
        let manager = FileManager.default
        let target = targetURL(for: location, homeDirectory: homeDirectory)
        let directory = target.deletingLastPathComponent()
        var isDirectory: ObjCBool = false
        guard manager.fileExists(atPath: executable.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
            throw InstallError.missing(executable.path)
        }
        // 入口本身或指向入口的别名不能作为新链接的目的地。
        let source = executable.resolvingSymlinksInPath()
        guard source.path != directory.resolvingSymlinksInPath().appendingPathComponent(target.lastPathComponent).path,
              executable.standardizedFileURL.path != target.standardizedFileURL.path else {
            throw InstallError.occupied(target.path)
        }
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        if try replaceableItemExists(at: target, executable: executable) {
            // 在同目录原子替换链接，创建失败时保留旧入口。
            let temporary = directory.appendingPathComponent(".arvello-\(UUID().uuidString)")
            try manager.createSymbolicLink(at: temporary, withDestinationURL: executable)
            if rename(temporary.path, target.path) != 0 {
                let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                try? manager.removeItem(at: temporary)
                throw error
            }
        } else {
            try manager.createSymbolicLink(at: target, withDestinationURL: executable)
        }
        return target
    }

    static func uninstall(
        location: InstallLocation = .localBin,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) throws {
        let target = targetURL(for: location, homeDirectory: homeDirectory)
        guard try replaceableItemExists(at: target, executable: Bundle.main.executableURL) else { return }
        if unlink(target.path) != 0, errno != ENOENT {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    static func pathWarning(
        for location: InstallLocation = .localBin,
        pathEnvironment: String? = ProcessInfo.processInfo.environment["PATH"]
    ) -> String? {
        let directory = targetURL(for: location).deletingLastPathComponent().path
        let paths = (pathEnvironment ?? "").split(separator: ":")
        if paths.contains(where: { (String($0) as NSString).standardizingPath == directory }) { return nil }
        return "当前 PATH 未包含 \(directory)，请将该目录加入 PATH 后再使用 arvello。"
    }
}
