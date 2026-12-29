import Foundation

enum DailyExportFormatter {
    static func formatDay(
        date: Date, commits: [DailyCommit], branches: [DailyBranch] = [],
        calendar: Calendar = .current, timeZone: TimeZone = .current
    ) -> String {
        report(endingOn: date, days: 1, commits: commits, branches: branches, calendar: calendar, timeZone: timeZone)
    }

    static func formatWeekly(
        endingOn endDate: Date = Date(), commits: [DailyCommit], branches: [DailyBranch] = [],
        calendar: Calendar = .current, timeZone: TimeZone = .current
    ) -> String {
        report(endingOn: endDate, days: 7, commits: commits, branches: branches, calendar: calendar, timeZone: timeZone)
    }

    private static func report(
        endingOn date: Date, days: Int, commits: [DailyCommit], branches: [DailyBranch],
        calendar: Calendar, timeZone: TimeZone
    ) -> String {
        var calendar = calendar
        calendar.timeZone = timeZone
        // 按自然日回溯，跨越夏令时的那天不一定有 24 小时。
        let last = calendar.startOfDay(for: date)
        let first = calendar.date(byAdding: .day, value: 1 - days, to: last) ?? last
        let end = calendar.date(byAdding: .day, value: 1, to: last) ?? date
        let formatter = formatter("yyyy-MM-dd", calendar: calendar, timeZone: timeZone)
        let title = days == 1
            ? String(localized: "日报 · \(formatter.string(from: last))")
            : String(localized: "周报 · \(formatter.string(from: first)) 至 \(formatter.string(from: last))")
        return formatRange(
            title: title, commits: commits.filter { $0.date >= first && $0.date < end },
            branches: branches, calendar: calendar, timeZone: timeZone
        )
    }

    static func formatRange(
        title: String, commits: [DailyCommit], branches: [DailyBranch] = [],
        calendar: Calendar = .current, timeZone: TimeZone = .current
    ) -> String {
        let timestamp = formatter("yyyy-MM-dd HH:mm", calendar: calendar, timeZone: timeZone)
        let groups = Dictionary(grouping: commits, by: \.repositoryName).sorted { lhs, rhs in
            lhs.value.count == rhs.value.count ? lhs.key < rhs.key : lhs.value.count > rhs.value.count
        }
        var lines = ["# \(title)", "", String(localized: "共 \(groups.count) 个项目，\(commits.count) 条提交。")]
        if commits.isEmpty { lines += ["", String(localized: "这段时间内没有提交。")] }

        for (project, entries) in groups {
            lines += ["", String(localized: "## \(project)（\(entries.count) 条提交）"), ""]
            let ordered = entries.sorted { lhs, rhs in
                lhs.date == rhs.date ? lhs.id < rhs.id : lhs.date > rhs.date
            }
            for commit in ordered {
                let branch = commit.branch.map { " · `\($0)`" } ?? ""
                let status = commit.knownOnRemote ? String(localized: "本地远端引用已包含") : String(localized: "推送状态未确认")
                let time = timestamp.string(from: commit.date)
                lines.append("- \(time) `\(commit.hash.prefix(8))` \(commit.subject)\(branch) · \(status)")
            }
        }

        let pending = branches.filter { ($0.ahead ?? 0) > 0 }.sorted {
            ($0.repositoryName, $0.name, $0.id) < ($1.repositoryName, $1.name, $1.id)
        }
        if !pending.isEmpty {
            lines += ["", String(localized: "## 待推送分支"), ""]
            for branch in pending {
                lines.append("- \(branch.repositoryName) · `\(branch.name)` · \(branch.label)")
            }
        }
        return lines.joined(separator: "\n")
    }

    private static func formatter(_ pattern: String, calendar: Calendar, timeZone: TimeZone) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = calendar
        formatter.timeZone = timeZone
        formatter.dateFormat = pattern
        return formatter
    }
}
