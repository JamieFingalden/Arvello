import AppKit
import SwiftUI
import XCTest
@testable import Arvello

/// 只挂载工作树页面，避免加载开发者自己的书签、服务器和平台账号。
@MainActor
final class WorkspaceScaleTests: XCTestCase {
    private struct Stack: View {
        let app: AppModel
        var body: some View {
            ZStack {
                ForEach(app.navigation.visited, id: \.self) { selection in
                    if case let .worktree(id, path) = selection,
                       let model = app.repository(matching: id)?.worktreeModel(for: path) {
                        WorktreeDetailView(model: model, sheet: .constant(nil))
                            .retainedPage(app.selection == selection)
                    }
                }
            }.environment(app)
        }
    }

    private func residentMiB() throws -> Int {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.size)
        let capacity = Int(count)
        let result = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        XCTAssertEqual(result, KERN_SUCCESS)
        return Int(info.resident_size / 1_048_576)
    }

    func testFiftyWorktrees() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["ARVELLO_PERF"] == "1", "设置 ARVELLO_PERF=1 才会运行规模测试")
        let suite = "arvello-scale-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let app = AppModel(navigation: AppNavigationState(defaults: defaults))
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(suite).arvelloResolved
        defer {
            app.repositories = []
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: temp)
        }
        let git = try await GitClient.resolve()
        var targets: [AppModel.Selection] = []
        var refresh = Duration.zero
        for index in 0..<5 {
            let root = temp.appendingPathComponent("项目\(index)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try await git.run(["init", "-q", "-b", "main"], in: root)
            try await git.run(["-c", "user.name=测试", "-c", "user.email=test@example.invalid",
                               "commit", "--allow-empty", "-qm", "基线"], in: root)
            for number in 1...9 {
                let path = temp.appendingPathComponent("检出\(index)-\(number)")
                try await git.run(["worktree", "add", "-qb", "feature-\(number)", path.path], in: root)
            }
            let repository = RepositoryModel(root: root, git: git, app: app)
            app.repositories.append(repository)
            refresh += await ContinuousClock().measure { await repository.refresh(loadForgeMetadata: false) }
            for tree in repository.worktrees {
                targets.append(.worktree(repository: repository.id, worktree: tree.path))
            }
        }
        XCTAssertEqual(targets.count, 50)
        XCTAssertEqual(app.projects.count, 5)
        let host = NSHostingView(rootView: Stack(app: app))
        host.frame = CGRect(x: 0, y: 0, width: 1080, height: 720)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        print("五个仓库刷新合计 \(refresh)，初始常驻内存 \(try residentMiB()) MiB")
        for round in 1...2 {
            var times: [Duration] = []
            for (offset, target) in targets.enumerated() {
                let elapsed = ContinuousClock().measure {
                    app.selection = target
                    host.layoutSubtreeIfNeeded()
                }
                times.append(elapsed)
                try await Task.sleep(for: .milliseconds(20))
                if [0, 9, 49].contains(offset) {
                    try await Task.sleep(for: .milliseconds(200))
                    print("第 \(round) 轮，访问 \(offset + 1) 棵，挂载 \(app.navigation.visited.count) 页，常驻 \(try residentMiB()) MiB，切页同步布局中位数 \(times.sorted()[times.count / 2])")
                }
            }
        }
        app.selection = targets.first
        XCTAssertNotNil(app.selectedWorktreeModel)
        app.repositories = []
        try await Task.sleep(for: .milliseconds(400))
        print("关闭后常驻内存 \(try residentMiB()) MiB")
    }
}
