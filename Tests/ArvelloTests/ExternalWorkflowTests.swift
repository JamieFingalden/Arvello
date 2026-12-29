import XCTest
@testable import Arvello

final class ExternalWorkflowTests: XCTestCase {
    private func isolatedDefaults() throws -> UserDefaults {
        let suite = "arvello.external.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        return defaults
    }

    func testPreferencesPersistCustomPathsAndCommands() throws {
        let defaults = try isolatedDefaults()
        let preferences = ExternalToolPreferences(defaults: defaults)
        XCTAssertEqual(preferences.load(), ExternalToolConfiguration())
        let configuration = ExternalToolConfiguration(
            editor: .custom, customEditorPath: "/Applications/我的 IDE.app",
            terminal: .custom, customTerminalPath: "/Applications/Term.app",
            diffTool: .custom, customDiffCommand: "compare \"$LOCAL\" \"$REMOTE\"",
            mergeTool: .custom, customMergeCommand: "combine \"$BASE\" \"$MERGED\""
        )
        preferences.save(configuration)
        let loaded = ExternalToolPreferences(defaults: defaults).load()
        XCTAssertEqual(loaded, configuration)
        XCTAssertEqual(defaults.string(forKey: "arvello.external.diffTool"), "custom")
        XCTAssertEqual(loaded.resolveEditorApp { $0 == configuration.customEditorPath }?.path, configuration.customEditorPath)
        XCTAssertEqual(loaded.resolveEditorOption { _ in true }, .custom)
        XCTAssertEqual(loaded.resolveTerminalApp { $0 == configuration.customTerminalPath }?.path, configuration.customTerminalPath)
        XCTAssertNil(loaded.resolveEditorApp { _ in false })
        defaults.set("unknown", forKey: "arvello.external.editor")
        XCTAssertEqual(preferences.load().editor, .auto)
        XCTAssertEqual(preferences.load().mergeTool, .custom)
    }

    func testAutoDetectionAndRemotePreferences() {
        let paths: Set = [
            "/Applications/Cursor.app", "/Applications/Visual Studio Code.app", "/Applications/Zed.app",
            "/Applications/IntelliJ IDEA CE.app", "/Applications/Ghostty.app", "/Applications/kitty.app"
        ]
        var config = ExternalToolConfiguration()
        XCTAssertEqual(config.resolveEditorApp(fileExists: paths.contains)?.path, "/Applications/Cursor.app")
        XCTAssertEqual(config.resolveEditorOption(fileExists: paths.contains), .cursor)
        XCTAssertEqual(config.resolveTerminalApp(fileExists: paths.contains)?.path, "/Applications/Ghostty.app")
        XCTAssertEqual(config.resolveRemoteEditor(preferred: .vscode, fileExists: paths.contains), .vscode)
        config.editor = .vscode
        XCTAssertEqual(config.resolveRemoteEditor(fileExists: paths.contains), .vscode)
        config.editor = .intellij
        XCTAssertEqual(config.resolveEditorApp(fileExists: paths.contains)?.path, "/Applications/IntelliJ IDEA CE.app")
        XCTAssertEqual(config.resolveRemoteEditor(fileExists: paths.contains), .cursor)
        XCTAssertEqual(config.resolveRemoteEditor { $0.contains("Visual Studio Code") }, .vscode)
        XCTAssertNil(config.resolveRemoteEditor { $0.contains("Zed") })
        XCTAssertNil(config.resolveTerminalApp { _ in false })
        XCTAssertEqual(config.resolveTerminalApp { $0.contains("Terminal.app") }?.path,
                       "/System/Applications/Utilities/Terminal.app")
    }

    func testRemoteEditorURLs() {
        let cursor = SystemActions.remoteEditorURL(host: "dev@box", remotePath: "项目/a b#1", editor: .cursor)
        XCTAssertEqual(cursor?.absoluteString, "cursor://vscode-remote/ssh-remote+dev@box/%E9%A1%B9%E7%9B%AE/a%20b%231")
        let vscode = SystemActions.remoteEditorURL(host: "box:2222", remotePath: "/src/a?b%", editor: .vscode)
        XCTAssertEqual(vscode?.absoluteString, "vscode://vscode-remote/ssh-remote+box:2222/src/a%3Fb%25")
        for host in ["", "-oProxyCommand", "a b", "a\nb", "a\u{1}b", "a/b"] {
            XCTAssertNil(SystemActions.remoteEditorURL(host: host, remotePath: "/src", editor: .cursor))
        }
        XCTAssertNil(SystemActions.remoteEditorURL(host: "box", remotePath: "/src", editor: .zed))
    }

    func testLocalEditorLineURLs() {
        for editor in [ExternalEditorOption.cursor, .vscode, .zed] {
            let url = SystemActions.localEditorFileURL(path: "/a b/#?.swift", line: 42, editor: editor)
            XCTAssertEqual(url?.absoluteString, "\(editor.rawValue)://file/a%20b/%23%3F.swift:42")
        }
        XCTAssertNil(SystemActions.localEditorFileURL(path: "/a", line: nil, editor: .cursor))
        XCTAssertNil(SystemActions.localEditorFileURL(path: "/a", line: 0, editor: .vscode))
        XCTAssertNil(SystemActions.localEditorFileURL(path: "/a", line: 1, editor: .xcode))
    }

    func testExternalGitArgumentsKeepPathsSeparate() {
        let path = "-a b.swift"
        let diff = ["difftool", "--no-prompt", "--", path]
        let merge = ["mergetool", "--no-prompt", "--", path]
        XCTAssertEqual(SystemActions.externalDiffArguments(path: path, staged: false, tool: .gitConfig, customCommand: ""), diff)
        XCTAssertEqual(SystemActions.externalMergeArguments(path: path, tool: .gitConfig, customCommand: ""), merge)
        XCTAssertEqual(SystemActions.externalDiffArguments(path: path, staged: true, tool: .vscode, customCommand: ""), [
            "-c", "diff.tool=vscode", "-c", "difftool.vscode.cmd=code --wait --diff \"$LOCAL\" \"$REMOTE\"",
            "difftool", "--no-prompt", "--staged", "--", path
        ])
        let cursor = SystemActions.externalMergeArguments(path: path, tool: .cursor, customCommand: "")
        XCTAssertTrue(cursor.contains("mergetool.cursor.cmd=cursor --wait --merge \"$LOCAL\" \"$REMOTE\" \"$BASE\" \"$MERGED\""))
        let template = "tool \"$LOCAL\" \"$REMOTE\""
        XCTAssertEqual(SystemActions.externalDiffArguments(path: path, staged: false, tool: .custom, customCommand: template),
                       ["-c", "diff.tool=arvello-custom", "-c", "difftool.arvello-custom.cmd=\(template)"] + diff)
        XCTAssertEqual(SystemActions.externalMergeArguments(path: path, tool: .custom, customCommand: template),
                       ["-c", "merge.tool=arvello-custom", "-c", "mergetool.arvello-custom.cmd=\(template)"] + merge)
        XCTAssertEqual(ExternalDiffToolOption.beyondCompare.gitToolName, "bc")
        XCTAssertEqual(ExternalDiffToolOption.kaleidoscope.gitToolName, "ksdiff")
    }

    func testCLIRepositoryWorktreeAndPullRequestArguments() {
        let cwd = URL(fileURLWithPath: "/开发 工作区", isDirectory: true)
        let repo = cwd.appendingPathComponent("项目").standardizedFileURL
        func parse(_ args: String...) -> ArvelloLaunchAction? {
            ArvelloCLI.parse(arguments: args, currentDirectory: cwd)
        }
        XCTAssertEqual(parse("."), .openRepository(cwd.standardizedFileURL))
        XCTAssertEqual(parse("arvello", "./项目"), .openRepository(repo))
        XCTAssertEqual(parse(repo.path), .openRepository(repo))
        XCTAssertEqual(parse("~"), .openRepository(FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL))
        XCTAssertEqual(parse("wt", "feature/a"), .openWorktree(repo: cwd.standardizedFileURL, branch: "feature/a"))
        XCTAssertEqual(parse("worktree", "main", "--repo", repo.path), .openWorktree(repo: repo, branch: "main"))
        XCTAssertEqual(parse("wt", "main", "项目"), .openWorktree(repo: repo, branch: "main"))
        XCTAssertEqual(parse("pr", "#123"), .openPullRequest(repo: cwd.standardizedFileURL, number: 123))
        XCTAssertEqual(parse("pr", "123", "--repo", "项目"), .openPullRequest(repo: repo, number: 123))
        XCTAssertEqual(parse("pr", "#123", repo.path), .openPullRequest(repo: repo, number: 123))
    }

    func testCLIErrorsAndSystemFlags() {
        for args in [["wt"], ["worktree", "--repo", "."], ["pr"], ["pr", "0"], ["pr", "##1"],
                     ["pr", "abc"], ["pr", "-3"], ["wt", "main", "--repo"]] {
            XCTAssertNil(ArvelloCLI.parse(arguments: args))
            XCTAssertNotNil(ArvelloCLI.validationError(for: args))
        }
        for args in [[], ["--doctor", "."], ["--help"], ["-h"], ["-psn_0_123"], ["-NSDocumentRevisionsDebugMode", "YES"]] {
            XCTAssertNil(ArvelloCLI.parse(arguments: args))
            XCTAssertNil(ArvelloCLI.validationError(for: args))
        }
    }

    func testCLIURLRoundTripAndValidation() throws {
        let repo = URL(fileURLWithPath: "/工作 目录/仓库 & #1")
        let actions: [ArvelloLaunchAction] = [
            .openRepository(repo), .openWorktree(repo: repo, branch: "feature/中文+a&b"), .openPullRequest(repo: repo, number: 2)
        ]
        for action in actions {
            let url = ArvelloCLI.url(for: action)
            XCTAssertEqual(url.scheme, "arvello")
            let legacy = url.absoluteString.replacingOccurrences(of: "arvello://", with: "grove://")
            XCTAssertEqual(ArvelloCLI.parse(arguments: [legacy]), action)
            XCTAssertEqual(ArvelloCLI.parse(url: url), action)
            XCTAssertEqual(ArvelloCLI.parse(arguments: [url.absoluteString]), action)
        }
        for invalid in [
            "https://open?repo=/a", "arvello://unknown?repo=/a", "arvello://open", "arvello://open?repo=relative",
            "arvello://open?repo=/a&repo=/b", "arvello://pr?repo=/a&number=0", "arvello://worktree?repo=/a&branch=",
            "arvello://user@open?repo=/a", "arvello://open/path?repo=/a", "arvello://open?repo=/a#x"
        ] {
            let url = try XCTUnwrap(URL(string: invalid))
            XCTAssertNil(ArvelloCLI.parse(url: url), invalid)
        }
    }

    func testCLIInstallerReplacesDanglingLinkAndProtectsRegularFiles() throws {
        let manager = FileManager.default
        let home = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: home) }
        let executable = home.appendingPathComponent("Arvello")
        try Data("Arvello".utf8).write(to: executable)
        try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        let target = try ArvelloCLIInstaller.install(executable: executable, homeDirectory: home)
        XCTAssertEqual(target.path, home.appendingPathComponent(".local/bin/arvello").path)
        XCTAssertEqual(ArvelloCLIInstaller.installedExecutablePath(at: target), executable.standardizedFileURL.path)
        XCTAssertTrue(ArvelloCLIInstaller.isInstalled(currentExecutable: executable, homeDirectory: home))
        let moved = home.appendingPathComponent("Moved")
        try manager.moveItem(at: executable, to: moved)
        XCTAssertFalse(ArvelloCLIInstaller.isInstalled(currentExecutable: executable, homeDirectory: home))
        try ArvelloCLIInstaller.install(executable: moved, homeDirectory: home)
        XCTAssertTrue(ArvelloCLIInstaller.isInstalled(currentExecutable: moved, homeDirectory: home))
        try ArvelloCLIInstaller.uninstall(homeDirectory: home)
        XCTAssertNil(ArvelloCLIInstaller.installedExecutablePath(at: target))
        try ArvelloCLIInstaller.uninstall(homeDirectory: home)
        let unrelated = Data("保留".utf8)
        try unrelated.write(to: target)
        XCTAssertThrowsError(try ArvelloCLIInstaller.install(executable: moved, homeDirectory: home))
        XCTAssertThrowsError(try ArvelloCLIInstaller.uninstall(homeDirectory: home))
        XCTAssertEqual(try Data(contentsOf: target), unrelated)
        XCTAssertEqual(ArvelloCLIInstaller.targetURL(for: .usrLocalBin).path, "/usr/local/bin/arvello")
        XCTAssertNil(ArvelloCLIInstaller.pathWarning(for: .usrLocalBin, pathEnvironment: "/usr/local/bin:/usr/bin"))
        XCTAssertNotNil(ArvelloCLIInstaller.pathWarning(for: .usrLocalBin, pathEnvironment: "/usr/bin"))
    }

    private func commit(_ project: String, _ title: String, _ seconds: TimeInterval, remote: Bool = false) -> DailyCommit {
        DailyCommit(repositoryIdentity: project, repositoryKey: project, repositoryName: project,
                    hash: "abcdef0123456789", authorEmail: "dev@example.com", date: Date(timeIntervalSince1970: seconds),
                    subject: title, branch: remote ? "main" : nil, knownOnRemote: remote)
    }

    func testDailyMarkdownGroupingAndBranches() throws {
        let commits = [commit("A", "第三条", 0), commit("B", "首条", 60, remote: true), commit("B", "次条", 0)]
        let pending = DailyBranch(repositoryIdentity: "B", repositoryKey: "B", repositoryName: "B",
                                  name: "dev", ahead: 2, upstream: "origin/dev", upstreamGone: false)
        var synced = pending
        synced.name = "synced"
        synced.ahead = 0
        let report = DailyExportFormatter.formatDay(
            date: Date(timeIntervalSince1970: 0), commits: commits, branches: [pending, synced],
            calendar: Calendar(identifier: .gregorian), timeZone: try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        )
        let projects = report.components(separatedBy: "\n## ")
        XCTAssertEqual(projects.map { String($0.prefix(1)) }, ["#", "B", "A", "待"])
        XCTAssertTrue(report.contains("1970-01-01 00:01 `abcdef01` 首条 · `main` · 本地远端引用已包含"))
        XCTAssertTrue(report.contains("推送状态未确认"))
        let first = try XCTUnwrap(report.range(of: "首条"))
        let second = try XCTUnwrap(report.range(of: "次条"))
        XCTAssertLessThan(first.lowerBound, second.lowerBound)
        XCTAssertTrue(report.contains("## 待推送分支"))
        XCTAssertTrue(report.contains("`dev` · 领先上游 2 个提交"))
        XCTAssertFalse(report.contains("synced"))
    }

    func testWeeklyCalendarBoundariesAndEmptyReport() throws {
        let calendar = Calendar(identifier: .gregorian)
        let zone = try XCTUnwrap(TimeZone(secondsFromGMT: 8 * 3600))
        let start: TimeInterval = -8 * 3600
        let end = start + 7 * 86400
        let commits = [
            commit("B", "开始", start), commit("A", "结束", end - 1),
            commit("C", "之前", start - 1), commit("D", "之后", end)
        ]
        let report = DailyExportFormatter.formatWeekly(
            endingOn: Date(timeIntervalSince1970: end - 100), commits: commits, calendar: calendar, timeZone: zone
        )
        XCTAssertTrue(report.contains("1970-01-01 00:00"))
        XCTAssertTrue(report.contains("1970-01-07 23:59"))
        XCTAssertFalse(report.contains("之前"))
        XCTAssertFalse(report.contains("之后"))
        XCTAssertEqual(report.components(separatedBy: "\n## ").dropFirst().map { String($0.prefix(1)) }, ["A", "B"])
        let empty = DailyExportFormatter.formatRange(title: "自定范围", commits: [], calendar: calendar, timeZone: zone)
        XCTAssertTrue(empty.contains("# 自定范围"))
        XCTAssertTrue(empty.contains("没有提交"))
    }

    func testOnboardingDismissalIsReversible() throws {
        let defaults = try isolatedDefaults()
        XCTAssertTrue(OnboardingPreferences.shouldShowAutomatically(defaults: defaults))
        OnboardingPreferences.setDismissed(true, defaults: defaults)
        XCTAssertFalse(OnboardingPreferences.shouldShowAutomatically(defaults: defaults))
        OnboardingPreferences.setDismissed(false, defaults: defaults)
        XCTAssertTrue(OnboardingPreferences.shouldShowAutomatically(defaults: defaults))
    }
}
