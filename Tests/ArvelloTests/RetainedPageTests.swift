import AppKit
import Observation
import SwiftUI
import XCTest
@testable import Arvello

@MainActor
final class RetainedPageTests: XCTestCase {
    func testPruneUsesRepositoryIdentityAndClearsStaleRoute() throws {
        let suite = "arvello-pages-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let app = AppModel(navigation: AppNavigationState(defaults: defaults))
        let root = URL(fileURLWithPath: "/tmp/project")
        let path = URL(fileURLWithPath: "/tmp/same-worktree")
        let git = GitClient(executable: URL(fileURLWithPath: "/usr/bin/git"), environment: [:])
        let local = RepositoryModel(root: root, git: git, app: app)
        let remote = RepositoryModel(root: root, git: git, app: app, server: RemoteServer(host: "test.invalid"))
        app.repositories = [local]
        app.remoteRepositories = [remote]
        let remotePage = AppModel.Selection.worktree(repository: remote.id, worktree: path)
        app.selection = remotePage
        app.selection = .worktree(repository: local.id, worktree: path)
        app.navigation.route = .init(repository: local.id, worktree: path, commit: "abc")
        app.navigation.show(.daily)
        app.reconcileNavigation(for: local.id, livePaths: [])
        XCTAssertEqual(app.selection, .repositoryHome(repository: local.id))
        XCTAssertEqual(app.navigation.page, .daily)
        XCTAssertNil(app.navigation.route)
        XCTAssertTrue(app.navigation.visited.contains(remotePage))
        app.repositories = []
        XCTAssertNil(app.selection)
        XCTAssertEqual(app.navigation.visited, [remotePage])
        app.remoteRepositories = []
        XCTAssertTrue(app.navigation.visited.isEmpty)
    }

    func testRecentWorktreesProtectEditorAndRepositoryHome() throws {
        let suite = "arvello-pages-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let nav = AppNavigationState(defaults: defaults)
        let root = URL(fileURLWithPath: "/tmp/arvello-pages")
        let id = RepoID(location: .local, root: root)
        let home = AppModel.Selection.repositoryHome(repository: id)
        let pages = (0..<15).map { AppModel.Selection.worktree(repository: id, worktree: root.appendingPathComponent("\($0)")) }
        nav.selected(home)
        for page in pages { nav.selected(page, protecting: { $0 == pages[0] }) }
        XCTAssertEqual(nav.visited.count, AppNavigationState.worktreePageLimit + 1)
        XCTAssertTrue(nav.visited.contains(pages[0]))
        XCTAssertTrue(nav.visited.contains(home))
        XCTAssertTrue(nav.visited.contains(pages[14]))
        XCTAssertFalse(nav.visited.contains(pages[1]))
        nav.selected(pages[1])
        XCTAssertTrue(nav.visited.contains(pages[1]))
        XCTAssertFalse(nav.visited.contains(pages[0]))
    }

    func testInactivePagesDoNotHandleCommitShortcutOrKeepInputFocus() async throws {
        let state = PageState()
        let hosting = NSHostingView(rootView: Pages(state: state))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 600, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = hosting
        defer { window.orderOut(nil); window.contentView = nil }
        window.makeKeyAndOrderFront(nil)
        await settle(hosting)
        let editor = try XCTUnwrap(descendants(hosting).compactMap { $0 as? NSTextView }
            .first { $0.string == state.drafts[0] })
        XCTAssertTrue(window.makeFirstResponder(editor))
        await settle(hosting)
        XCTAssertTrue(window.firstResponder === editor)
        let shortcut = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
            modifierFlags: .command, timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        XCTAssertTrue(hosting.performKeyEquivalent(with: shortcut))
        XCTAssertEqual(state.commits, [1, 0])

        state.page = 1
        await settle(hosting)
        _ = hosting.performKeyEquivalent(with: shortcut)
        XCTAssertEqual(state.commits, [1, 0], "全局页面不能触发隐藏工作树的提交快捷键")
        XCTAssertFalse(window.firstResponder === editor, "隐藏页面必须释放文本输入焦点")

        state.page = 2
        await settle(hosting)
        XCTAssertTrue(hosting.performKeyEquivalent(with: shortcut))
        XCTAssertEqual(state.commits, [1, 1], "只能提交当前可见的工作树")
        let secondEditor = try XCTUnwrap(descendants(hosting).compactMap { $0 as? NSTextView }
            .first { $0.string == state.drafts[1] })
        XCTAssertTrue(window.makeFirstResponder(secondEditor))
        state.history = true
        await settle(hosting)
        XCTAssertTrue(window.firstResponder === secondEditor, "隐藏页面的分栏更新不能抢走当前页面焦点")

        state.page = 0
        state.history = false
        await settle(hosting)
        XCTAssertTrue(window.makeFirstResponder(editor))
        await settle(hosting)
        state.history = true
        await settle(hosting)
        _ = hosting.performKeyEquivalent(with: shortcut)
        XCTAssertEqual(state.commits, [1, 1], "History 后方保留的 Changes 页面也必须禁用")
        XCTAssertFalse(window.firstResponder === editor, "子页面隐藏时也必须释放输入焦点")

        state.history = false
        await settle(hosting)
        XCTAssertTrue(hosting.performKeyEquivalent(with: shortcut))
        XCTAssertEqual(state.commits, [2, 1], "返回 Changes 后快捷键应恢复")
        XCTAssertEqual(state.drafts, ["未提交的草稿", "另一个工作树"], "禁用页面不能清空输入")
        XCTAssertEqual(state.appearances, [1, 1], "切页不能重建已有工作树视图")
    }

    private func settle(_ hosting: NSView) async {
        hosting.layoutSubtreeIfNeeded()
        try? await Task.sleep(for: .milliseconds(100))
        hosting.layoutSubtreeIfNeeded()
    }

    private func descendants(_ view: NSView) -> [NSView] {
        view.subviews.flatMap { [$0] + descendants($0) }
    }

    @Observable fileprivate final class PageState {
        var page = 0
        var history = false
        var drafts = ["未提交的草稿", "另一个工作树"]
        var commits = [0, 0]
        var appearances = [0, 0]
    }

    private struct Pages: View {
        @Bindable var state: PageState

        var body: some View {
            ZStack {
                ZStack {
                    CommitPage(state: state, index: 0).retainedPage(!state.history)
                    Text("History").retainedPage(state.history)
                }
                .retainedPage(state.page == 0)
                Text("Daily / Workspace").retainedPage(state.page == 1)
                CommitPage(state: state, index: 1).retainedPage(state.page == 2)
            }
        }
    }

    private struct CommitPage: View {
        @Bindable var state: PageState
        @FocusState private var focused: Bool
        let index: Int

        var body: some View {
            VStack {
                TextEditor(text: $state.drafts[index])
                    .focused($focused)
                Button("提交") { state.commits[index] += 1 }
                    .keyboardShortcut(.return, modifiers: .command)
            }
            .onAppear { state.appearances[index] += 1 }
        }
    }
}
