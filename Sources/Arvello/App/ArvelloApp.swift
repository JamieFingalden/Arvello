import AppKit
import SwiftUI
import UserNotifications

@MainActor
struct ArvelloApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var model: AppModel

    /// 通知点击路由：挂住 delegate 的长命对象。
    /// 点击「CI 失败」通知 → 打开对应仓库的项目主页。
    private let notificationRouter: PipelineNotificationRouter

    init() {
        BundleMigration.migrateLegacyDefaultsIfNeeded(
            library: FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first
        )
        let model = AppModel(failureNotifier: { failure in await FailureNotifier.notify(failure) })
        _model = State(initialValue: model)

        let router = PipelineNotificationRouter()
        notificationRouter = router
        let delegate = appDelegate
        router.openRepository = { root in
            // 主页的分栏自己带加载；这里只负责把仓库送到眼前。
            // 平台通知按项目路由，纯远程项目也能打开。
            if let repo = model.reviewProject(for: root) {
                model.selection = .repositoryHome(repository: repo.id)
            }
        }
        router.reviewPullRequest = { root, number in
            model.startRequestedAIReview(for: root, pullRequestNumber: number)
        }
        router.openFailure = { failure, identity in
            if let repository = model.allRepositories.first(where: { $0.id.identityKey == identity }) {
                model.selection = .repositoryHome(repository: repository.id)
            }
            model.presentedFailure = failure
            delegate.showMainWindow()
        }
        UNUserNotificationCenter.current().delegate = router
        Task { await AIReviewNotifier.registerActions() }
    }

    var body: some Scene {
        Window("Arvello", id: AppDelegate.mainWindowID) {
            MainWindowContent(appDelegate: appDelegate)
                .environment(model)
                .preferredColorScheme(model.navigation.colorScheme)
                .frame(minWidth: 980, minHeight: 620)
        }
        .defaultSize(width: 1280, height: 800)
        .commands { ArvelloCommands(model: model, appDelegate: appDelegate) }

        Settings {
            PreferencesView()
                .environment(model)
                .preferredColorScheme(model.navigation.colorScheme)
        }
    }
}

extension Notification.Name {
    static let arvelloOpenOnboarding = Notification.Name("arvello.openOnboarding")
    static let arvelloDidBootstrap = Notification.Name("arvello.didBootstrap")
}

private struct MainWindowContent: View {
    let appDelegate: AppDelegate
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        RootView()
            .onAppear {
                appDelegate.openMainWindow = { [openWindow] in
                    openWindow(id: AppDelegate.mainWindowID)
                }
            }
            .onOpenURL { url in
                guard let action = ArvelloCLI.parse(url: url) else { return }
                guard model.toolsReady else {
                    ArvelloCLI.pendingLaunchAction = action
                    return
                }
                appDelegate.showMainWindow()
                Task { await handleLaunchAction(action, in: model) }
            }
            .task {
                let firstLaunch = !model.toolsReady
                await model.bootstrap()
                if let pending = ArvelloCLI.pendingLaunchAction {
                    ArvelloCLI.pendingLaunchAction = nil
                    await handleLaunchAction(pending, in: model)
                } else if firstLaunch {
                    // 工具就绪时仓库可能还在恢复，等启动流程结束再判断是否需要向导。
                    NotificationCenter.default.post(name: .arvelloDidBootstrap, object: model)
                }
            }
    }

    private func handleLaunchAction(_ action: ArvelloLaunchAction, in model: AppModel) async {
        switch action {
        case .openRepository(let url):
            await model.openRepository(at: url)
        case .openWorktree(let repo, let branch):
            guard let repository = await model.openRepository(at: repo, select: false) else { return }
            if let tree = repository.worktrees.first(where: {
                !$0.isPrunable && ($0.branch == branch || $0.name == branch)
            }) {
                model.selection = .worktree(repository: repository.id, worktree: tree.path)
            } else {
                model.selectDefaultWorktree(in: repository)
                model.report(title: String(localized: "未找到工作树「\(branch)」"), detail: String(localized: "请检查分支名或工作树目录名。"), repository: repository)
            }
        case .openPullRequest(let repo, let number):
            guard let repository = await model.openRepository(at: repo, select: false) else { return }
            var request = (repository.pullRequests + repository.listPullRequests).first { $0.number == number }
            if request == nil {
                request = try? await repository.forge?.pullRequest(number: number, in: repository.root)
            }
            if let pr = request {
                var projectKey: String?
                if let origin = repository.origin, let forge = repository.forge {
                    projectKey = WorkspaceItem.projectIdentity(provider: forge.kind, origin: origin)
                }
                model.navigation.route = .init(repository: repository.id, projectKey: projectKey, pullRequest: pr)
            } else {
                model.report(title: String(localized: "未找到拉取请求 #\(number)"), detail: String(localized: "请检查编号、平台连接和访问权限。"), repository: repository)
            }
            model.selection = .repositoryHome(repository: repository.id)
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    static let mainWindowID = "arvello-main"
    var openMainWindow: (() -> Void)?

    func showMainWindow() {
        // 按场景标识恢复或重建主窗口，不能误唤起隐藏的设置窗口。
        openMainWindow?()
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(
        _ sender: NSApplication,
        hasVisibleWindows flag: Bool
    ) -> Bool {
        guard !flag, openMainWindow != nil else {
            return true
        }
        showMainWindow()
        return false
    }
}

/// 菜单栏命令。做成独立类型是因为 `@State` 的模型没法直接在 `.commands` 闭包里捕获。
struct ArvelloCommands: Commands {
    @Environment(\.openSettings) private var openSettings
    @FocusedValue(\.arvelloPanels) private var panels
    let model: AppModel
    let appDelegate: AppDelegate

    var body: some Commands {
        CommandGroup(after: .appInfo) {
            Button("打开欢迎向导…") {
                appDelegate.showMainWindow()
                Task { @MainActor in
                    NotificationCenter.default.post(name: .arvelloOpenOnboarding, object: model)
                }
            }
            Button("检查更新…") {
                openSettings()
                Task { await model.updateChecker.checkForUpdates() }
            }
        }

        CommandGroup(replacing: .newItem) {
            Button("打开仓库…") {
                Task { await FolderPicker.openRepository(into: model) }
            }
            .keyboardShortcut("o", modifiers: .command)
        }

        CommandGroup(after: .toolbar) {
            Button("变更") { showTab(.changes) }
                .keyboardShortcut("1", modifiers: .command)
                .disabled(model.selectedWorktreeModel == nil)
            Button("历史") { showTab(.history) }
                .keyboardShortcut("2", modifiers: .command)
                .disabled(model.selectedWorktreeModel == nil)

            Button("命令面板…") { panels?.showPalette() }
                .keyboardShortcut("k", modifiers: .command)
                .disabled(panels == nil)

            Button("Git 操作历史…") { panels?.showHistory() }
                .keyboardShortcut("h", modifiers: [.command, .shift])
                .disabled(panels == nil)

            Button("刷新") {
                Task { await model.runPaletteCommand(.refresh) }
            }
            .keyboardShortcut("r", modifiers: .command)
            .disabled(model.navigation.page == .repositories && model.selectedRepository == nil)

            Button("抓取远端") {
                Task { await model.selectedRepository?.fetch() }
            }
            .keyboardShortcut("f", modifiers: [.command, .shift])
            .disabled(model.selectedRepository?.hasRemote != true)
        }
    }

    private func showTab(_ tab: WorktreeModel.Tab) {
        guard let worktree = model.selectedWorktreeModel else { return }
        model.navigation.show(.repositories)
        worktree.tab = tab
    }
}

enum FolderPicker {
    /// 选一个目录并作为仓库打开。
    @MainActor
    static func openRepository(into model: AppModel) async {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "打开")
        panel.message = String(localized: "选择一个 git 仓库目录")

        guard panel.runModal() == .OK, let url = panel.url else { return }
        await model.openRepository(at: url)
    }

    /// 选一个目录作为新工作树的位置。允许选不存在的路径（用 `nameFieldStringValue`）。
    @MainActor
    static func chooseWorktreeLocation(suggesting url: URL) -> URL? {
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.prompt = String(localized: "选择")
        panel.message = String(localized: "选择新工作树的位置")
        panel.nameFieldStringValue = url.lastPathComponent
        panel.directoryURL = url.deletingLastPathComponent()
        return panel.runModal() == .OK ? panel.url : nil
    }
}
