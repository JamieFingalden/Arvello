import Foundation

/// 统计和点击后的列表使用同一套判定。一个请求可以有多个原因，但在收件箱只占一行。
enum WorkspaceFocus: String, CaseIterable, Hashable {
    case open = "开放 PR / MR"
    case inbox = "需我处理"
    case review = "请求我评审"
    case changes = "评审要求修改"
    case failure = "CI 检查失败"
    case conflict = "Git 合并冲突"

    var label: String {
        switch self {
        case .open: String(localized: "开放 PR / MR")
        case .inbox: String(localized: "需我处理")
        case .review: String(localized: "请求我评审")
        case .changes: String(localized: "评审要求修改")
        case .failure: String(localized: "CI 检查失败")
        case .conflict: String(localized: "Git 合并冲突")
        }
    }

    func contains(_ item: WorkspaceItem) -> Bool {
        switch self {
        case .open: item.pullRequest?.isActive == true
        case .inbox: !item.inboxReasons.isEmpty
        default: item.inboxReasons.contains(rawValue)
        }
    }

    static func counts(in items: [WorkspaceItem]) -> [Self: Int] {
        var counts: [Self: Int] = [:]
        for item in items {
            for focus in allCases where focus.contains(item) { counts[focus, default: 0] += 1 }
        }
        return counts
    }
}

struct WorkspaceFilter: Equatable {
    var inbox = true {
        didSet { if inbox != oldValue { focus = nil } }
    }
    var project = ""
    var type = ""
    var state = ""
    var relatedOnly = false
    var focus: WorkspaceFocus?

    var hasFilters: Bool { self != WorkspaceFilter(inbox: inbox) }

    mutating func show(_ target: WorkspaceFocus) {
        self = WorkspaceFilter(inbox: target != .open)
        if target == .open {
            type = WorkspaceItem.Kind.pullRequest.rawValue
            state = String(localized: "开放 / 草稿")
        } else if target != .inbox {
            focus = target
        }
    }

    func visible(in items: [WorkspaceItem]) -> [WorkspaceItem] {
        items.filter {
            (!inbox || (focus ?? .inbox).contains($0)) && (project.isEmpty || $0.projectKey == project) &&
            $0.matches(type: type, status: state) && (!relatedOnly || $0.relatedToMe)
        }.sorted {
            if inbox && $0.priority != $1.priority { return $0.priority > $1.priority }
            let lhs = $0.timestamp ?? .distantPast
            let rhs = $1.timestamp ?? .distantPast
            return lhs == rhs ? $0.id < $1.id : lhs > rhs
        }
    }
}
