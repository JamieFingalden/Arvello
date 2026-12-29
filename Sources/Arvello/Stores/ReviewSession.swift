import Foundation
import Observation

/// 一份本地评审进度，按仓库和请求隔离。恢复时不触发任何发布动作。
@MainActor
@Observable
final class ReviewSession {
    enum Tab: String, Codable { case overview, code, checks, review }
    enum Filter: String, Codable, CaseIterable {
        case all = "全部讨论", unresolved = "待解决", resolved = "已解决"

        var label: String {
            switch self {
            case .all: String(localized: "全部讨论")
            case .unresolved: String(localized: "待解决")
            case .resolved: String(localized: "已解决")
            }
        }
    }

    struct Discussion: Codable, Equatable, Identifiable {
        var id = UUID()
        var location: ReviewLocation?
        var head: String
        var body: String

        func canPost(head current: String) -> Bool {
            location == nil || (!head.isEmpty && current == head)
        }
    }

    struct Progress: Codable, Equatable {
        var tab: Tab = .overview
        var file: String?
        var filter: Filter = .all
        var comment = ""
        var replies: [String: String] = [:]
        var drafts: [Discussion] = []
    }

    @ObservationIgnored private var storage: LocalContext<Progress>?
    var value = Progress() {
        didSet {
            if oldValue != value { storage?.save(value == Progress() ? nil : value) }
        }
    }
    private(set) var editing = Discussion(location: nil, head: "", body: "")

    func attach(_ record: LocalContext<Progress>) {
        guard !record.matches(storage) else { return }
        storage = nil
        value = record.read() ?? Progress()
        storage = record
    }

    func open(location: ReviewLocation?, head: String, body: String) {
        if let draft = value.drafts.first(where: { $0.location == location && ($0.head == head || location == nil) }) {
            editing = draft
        } else {
            editing = Discussion(location: location, head: head, body: body)
        }
    }

    var body: String {
        get { editing.body }
        set {
            editing.body = newValue
            var drafts = value.drafts.filter { $0.id != editing.id }
            if !newValue.isEmpty { drafts.append(editing) }
            value.drafts = drafts
        }
    }
}
