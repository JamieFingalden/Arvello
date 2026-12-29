import AppKit
import SwiftUI
import XCTest
@testable import Arvello

/// 通过原生列表验证多选与 diff 预览同步，按需输出界面供人工检查。
@MainActor
final class ChangeListSelectionTests: XCTestCase {
    func testMultipleSelectionKeepsBothSidesOfPartiallyStagedFile() async throws {
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(environment["ARVELLO_RENDER"] == "1", "设置 ARVELLO_RENDER=1 才会检查原生列表")
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("arvello-change-selection-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let git = try await GitClient.resolve()
        try await git.run(["init", "-q", "-b", "main"], in: root)
        try await git.run(["config", "user.name", "测试"], in: root)
        try await git.run(["config", "user.email", "t@example.com"], in: root)
        for name in ["drawing_frame_filter.py", "edge_table_filter.py"] {
            try "原内容\n".write(to: root.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        try await git.stageAll(in: root)
        try await git.commit(message: "初始", in: root)
        try "暂存版本\n".write(to: root.appendingPathComponent("drawing_frame_filter.py"), atomically: true, encoding: .utf8)
        try await git.stage(paths: ["drawing_frame_filter.py"], in: root)
        for name in ["drawing_frame_filter.py", "edge_table_filter.py"] {
            try "工作区版本\n".write(to: root.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }

        let model = WorktreeModel(
            worktree: Worktree(path: root, head: nil, branch: "main", isBare: false,
                               isDetached: false, lockReason: nil, prunableReason: nil),
            repository: nil, git: git, app: nil
        )
        await model.refreshChanges()
        let hosting = NSHostingView(rootView: ChangesView(model: model)
            .background(ArvelloStyle.content)
            .environment(AppModel()).environment(\.colorScheme, .light))
        hosting.frame = CGRect(x: 0, y: 0, width: 980, height: 620)
        let window = NSWindow(contentRect: hosting.frame, styleMask: [.titled, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        defer { window.close() }
        window.layoutIfNeeded()
        try await settle(hosting)

        let table = try XCTUnwrap(tableView(in: hosting))
        XCTAssertTrue(table.allowsMultipleSelection)
        let rows = (0..<table.numberOfRows).filter { row in
            table.rowView(atRow: row, makeIfNecessary: true)?.isGroupRowStyle != true
                && table.delegate?.tableView?(table, isGroupRow: row) != true
                && table.delegate?.tableView?(table, shouldSelectRow: row) != false
        }
        XCTAssertEqual(rows.count, 3, "部分暂存文件的两侧都应有独立的行")
        guard rows.count == 3 else { return }

        table.selectRowIndexes(IndexSet(integer: rows[0]), byExtendingSelection: false)
        try await settle(hosting)
        XCTAssertEqual(model.diffSide, .staged)
        table.selectRowIndexes(IndexSet(integer: rows[1]), byExtendingSelection: true)
        try await settle(hosting)
        XCTAssertEqual(table.selectedRowIndexes, IndexSet(rows.prefix(2)))
        XCTAssertEqual(model.diffSide, .worktree)
        XCTAssertEqual(model.selectedPath, "drawing_frame_filter.py")

        table.selectRowIndexes(IndexSet(rows), byExtendingSelection: false)
        try await settle(hosting)
        XCTAssertEqual(table.selectedRowIndexes.count, 3, "diff 更新后应保留多选状态")
        if let path = environment["ARVELLO_CHANGE_SELECTION_RENDER_PATH"] {
            let representation = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
            hosting.cacheDisplay(in: hosting.bounds, to: representation)
            let data = try XCTUnwrap(representation.representation(using: .png, properties: [:]))
            try data.write(to: URL(fileURLWithPath: path))
        }
    }

    private func settle(_ hosting: NSView) async throws {
        try await Task.sleep(for: .milliseconds(200))
        hosting.layoutSubtreeIfNeeded()
    }

    private func tableView(in view: NSView) -> NSTableView? {
        if let table = view as? NSTableView { return table }
        return view.subviews.lazy.compactMap { self.tableView(in: $0) }.first
    }
}
