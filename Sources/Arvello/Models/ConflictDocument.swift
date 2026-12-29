import Foundation

/// 冲突两侧的来源，以及对应的标题、动作和说明。
///
/// 变基时 HEAD 停在变基目标上，本地正在重放的提交在 theirs 一侧。
struct ConflictContext: Hashable, Sendable {
    var operation: RepositoryOperation?
    /// 「当前更改」（HEAD，索引第 2 阶段）这一侧的来源。
    var oursLabel: String
    /// 「传入的更改」（索引第 3 阶段）这一侧的来源。
    var theirsLabel: String
    var oursTitle: String = String(localized: "当前更改")
    var theirsTitle: String = String(localized: "传入的更改")
    var oursLegendDetail: String? = nil
    var theirsLegendDetail: String? = nil

    static let unknown = ConflictContext(
        operation: nil,
        oursLabel: String(localized: "HEAD（当前分支）"),
        theirsLabel: String(localized: "正在应用的改动")
    )

    var isRebase: Bool { operation == .rebase }

    var rebaseNotice: String? {
        isRebase ? String(localized: "变基时两侧与合并相反：上方（HEAD）是变基目标，下方是你本地正在重放的提交。") : nil
    }

    static func compactRefName(_ name: String, limit: Int = 24) -> String {
        name.count > limit ? String(name.prefix(limit)) + "…" : name
    }

    static func fallback(for operation: RepositoryOperation?) -> ConflictContext {
        guard operation == .rebase else { return .unknown }
        return ConflictContext(
            operation: .rebase,
            oursLabel: String(localized: "变基目标（HEAD 停在这里）"),
            theirsLabel: String(localized: "正在重放的本地提交"),
            oursTitle: String(localized: "变基目标"),
            theirsTitle: String(localized: "本地提交"),
            oursLegendDetail: String(localized: "HEAD 停在这里"),
            theirsLegendDetail: String(localized: "正在重放的本地提交")
        )
    }

    func title(for side: GitClient.ConflictSide) -> String {
        side == .ours ? oursTitle : theirsTitle
    }

    func label(for side: GitClient.ConflictSide) -> String {
        side == .ours ? oursLabel : theirsLabel
    }

    func legendDetail(for side: GitClient.ConflictSide) -> String {
        switch side {
        case .ours: oursLegendDetail ?? oursLabel
        case .theirs: theirsLegendDetail ?? theirsLabel
        }
    }

    func actionLabel(for side: GitClient.ConflictSide) -> String {
        String(localized: "采用\(title(for: side))")
    }

    func shortOrderName(for side: GitClient.ConflictSide) -> String {
        switch side {
        case .ours: isRebase ? String(localized: "变基目标") : String(localized: "当前")
        case .theirs: isRebase ? String(localized: "本地提交") : String(localized: "传入")
        }
    }

    func label(for resolution: ConflictResolution) -> String {
        switch resolution {
        case .ours: actionLabel(for: .ours)
        case .theirs: actionLabel(for: .theirs)
        case .both: isRebase ? String(localized: "保留双方（变基目标在前）") : String(localized: "保留双方更改")
        case .bothReversed: String(localized: "保留双方（\(shortOrderName(for: .theirs))在前）")
        }
    }

    func doneLabel(for resolution: ConflictResolution) -> String {
        switch resolution {
        case .ours: String(localized: "已采用\(oursTitle)")
        case .theirs: String(localized: "已采用\(theirsTitle)")
        case .both: String(localized: "已保留双方（\(shortOrderName(for: .ours))在前）")
        case .bothReversed: String(localized: "已保留双方（\(shortOrderName(for: .theirs))在前）")
        }
    }

    func kindLabel(for kind: ConflictKind) -> String {
        guard isRebase else { return kind.label }
        return switch kind {
        case .bothModified, .bothAdded, .bothDeleted: kind.label
        case .deletedByThem: String(localized: "本地提交已删除")
        case .deletedByUs: String(localized: "变基目标已删除")
        case .addedByUs: String(localized: "仅变基目标新增")
        case .addedByThem: String(localized: "仅本地提交新增")
        }
    }

    func kindExplanation(for kind: ConflictKind) -> String {
        guard isRebase else { return kind.explanation }
        return switch kind {
        case .bothModified, .bothAdded, .bothDeleted: kind.explanation
        case .deletedByThem: String(localized: "变基目标修改了这个文件，本地提交把它删了。")
        case .deletedByUs: String(localized: "变基目标删除了这个文件，本地提交又修改了它。")
        case .addedByUs: String(localized: "只有变基目标有这个文件（通常来自重命名冲突）。")
        case .addedByThem: String(localized: "只有本地提交有这个文件（通常来自重命名冲突）。")
        }
    }
}

/// 一个带冲突标记的文件，按「普通文本 / 冲突块」切成段。
///
/// 段是不可变的原始解析结果；用户对每个块的选择另存（见 `WorktreeModel.ConflictEditor`），
/// 渲染时再合成。这样每个块都能撤销：撤销就是把这个块的选择删掉，重新渲染、重新写盘。
struct ConflictDocument: Hashable, Sendable {
    var segments: [ConflictSegment]
    /// 原文件末尾有没有换行。git 写标记时保留了文件本来的结尾，改写时也得保留 ——
    /// 凭空加一个换行会在最终 diff 里多出一处跟冲突无关的改动。
    var endsWithNewline: Bool
    /// 原文件带 UTF-8 BOM。`String(data:encoding:)` 解码时会吃掉它，写回时得补上。
    var hasByteOrderMark = false

    static let empty = ConflictDocument(segments: [], endsWithNewline: false)

    var blocks: [ConflictBlock] {
        segments.compactMap {
            if case .conflict(let block) = $0 { return block }
            return nil
        }
    }

    /// 按给定的选择合成全文。没做选择的块原样保留标记，跟磁盘上 git 写的一致。
    func rendered(with resolutions: [Int: ConflictResolution]) -> String {
        var lines: [String] = []
        for segment in segments {
            switch segment {
            case .text(let text):
                lines.append(contentsOf: text)
            case .conflict(let block):
                if let resolution = resolutions[block.id] {
                    lines.append(contentsOf: block.lines(for: resolution))
                } else {
                    lines.append(contentsOf: block.rawLines)
                }
            }
        }
        var text = lines.joined(separator: "\n")
        if endsWithNewline, !lines.isEmpty { text += "\n" }
        return text
    }
}

enum ConflictSegment: Hashable, Sendable {
    /// 冲突块之间的普通内容，按行存。行尾的 `\r`（CRLF 文件）留在行里不动。
    case text([String])
    case conflict(ConflictBlock)
}

/// 一个 `<<<<<<<` … `>>>>>>>` 块。
struct ConflictBlock: Identifiable, Hashable, Sendable {
    var id: Int
    /// `<<<<<<< HEAD` 整行原文。
    var oursMarker: String
    var ours: [String]
    /// diff3 / zdiff3 风格才有的 `||||||| 共同祖先` 行；默认风格没有。
    var baseMarker: String?
    var base: [String]
    var separator: String
    var theirs: [String]
    /// `>>>>>>> feature` 整行原文。
    var theirsMarker: String

    /// `<<<<<<< HEAD` 里 HEAD 那部分。这是 git 亲手写的、关于这一侧是谁的说明，界面上标在块头。
    var oursLabel: String { Self.label(of: oursMarker) }
    var theirsLabel: String { Self.label(of: theirsMarker) }
    var baseLabel: String? { baseMarker.map(Self.label(of:)) }

    /// 块在磁盘上的原样：标记行 + 两侧内容。
    var rawLines: [String] {
        var lines = [oursMarker] + ours
        if let baseMarker {
            lines.append(baseMarker)
            lines.append(contentsOf: base)
        }
        lines.append(separator)
        lines.append(contentsOf: theirs)
        lines.append(theirsMarker)
        return lines
    }

    func lines(for resolution: ConflictResolution) -> [String] {
        switch resolution {
        case .ours: ours
        case .theirs: theirs
        case .both: ours + theirs
        case .bothReversed: theirs + ours
        }
    }

    static func label(of marker: String) -> String {
        var rest = marker.drop(while: { $0 == "<" || $0 == ">" || $0 == "|" })
        if rest.first == " " { rest = rest.dropFirst() }
        var label = String(rest)
        if label.hasSuffix("\r") { label.removeLast() }
        return label
    }
}

/// 对一个冲突块的选择。
enum ConflictResolution: String, Hashable, Sendable, CaseIterable {
    case ours
    case theirs
    /// 两侧都留，索引第 2 阶段在前。
    case both
    case bothReversed
}
