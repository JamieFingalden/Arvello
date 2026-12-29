import Foundation
import Observation

/// 只保留本次运行的写操作摘要。命令参数、提交正文、补丁与进程输出都不入历史。
@MainActor
@Observable
final class GitOperationHistory {
    enum Outcome: Equatable, Sendable {
        case running, success, cancelled, failure(Int32?)

        var label: String {
            switch self {
            case .running: String(localized: "执行中")
            case .success: String(localized: "成功")
            case .cancelled: String(localized: "已取消")
            case .failure(let code): code.map { String(localized: "失败 · 退出码 \($0)") } ?? String(localized: "执行中断")
            }
        }
    }

    struct Entry: Identifiable, Sendable {
        let id = UUID()
        let started = Date()
        let repository: RepoID
        let session: UUID
        let directory: URL
        let title: String
        var outcome: Outcome = .running
        var recovery: BranchCleanupPlan?
        var recovered = false
    }

    private(set) var entries: [Entry] = []

    func begin(_ entry: Entry) {
        entries.insert(entry, at: 0)
        trim()
    }

    func finish(_ id: UUID, outcome: Outcome, recovery: BranchCleanupPlan? = nil) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[index].outcome = outcome
        if outcome == .success { entries[index].recovery = recovery }
        trim()
    }

    func markRecovered(_ id: UUID) {
        if let index = entries.firstIndex(where: { $0.id == id }) { entries[index].recovered = true }
    }

    private func trim() {
        while entries.count > 100, let index = entries.lastIndex(where: { $0.outcome != .running }) {
            entries.remove(at: index)
        }
    }

    /// 只接受 Arvello 发出的已知写命令，定时刷新和只读查询不占列表。
    nonisolated static func title(for arguments: [String]) -> String? {
        let args = arguments.drop(while: { $0 == "--literal-pathspecs" })
        guard let verb = args.first else { return nil }
        let option = args.dropFirst().first
        switch verb {
        case "worktree":
            return ["add": String(localized: "新建工作树"), "remove": String(localized: "移除工作树"), "prune": String(localized: "清理工作树"),
                    "lock": String(localized: "锁定工作树"), "unlock": String(localized: "解锁工作树"), "move": String(localized: "移动工作树"),
                    "repair": String(localized: "修复工作树")][option ?? ""]
        case "stash":
            return option == "list" || option == "show" ? nil : String(localized: "贮藏管理")
        case "switch": return String(localized: "切换分支")
        case "branch":
            if option == "-d" { return String(localized: "删除本地分支") }
            if option == "-D" { return String(localized: "强制删除本地分支") }
            if option == "-m" || option == "-M" { return String(localized: "重命名分支") }
            if option == "--set-upstream-to" || option?.hasPrefix("--set-upstream-to=") == true { return String(localized: "设置上游分支") }
            if option == "--unset-upstream" { return String(localized: "取消上游分支") }
            return option == "--no-track" ? String(localized: "恢复本地分支") : nil
        case "reset":
            return option == "--soft" || option == "--mixed" || option == "--hard" ? String(localized: "重置提交") : String(localized: "取消暂存")
        case "tag":
            if option == "--delete" { return String(localized: "删除本地标签") }
            return option == "--" || option == "--annotate" ? String(localized: "创建标签") : nil
        case "push": return args.contains("--delete") ? String(localized: "删除远端分支") : String(localized: "推送")
        case "apply": return args.contains("--cached") ? String(localized: "修改暂存区") : String(localized: "应用补丁")
        default:
            return ["add": String(localized: "暂存"), "restore": String(localized: "丢弃改动"), "clean": String(localized: "清理未跟踪文件"),
                    "commit": String(localized: "提交"), "fetch": String(localized: "抓取"), "pull": String(localized: "拉取"), "rebase": String(localized: "变基"), "merge": String(localized: "合并"),
                    "cherry-pick": String(localized: "拣选"), "revert": String(localized: "回退"), "checkout": String(localized: "检出"), "rm": String(localized: "移除文件")][verb]
        }
    }
}
