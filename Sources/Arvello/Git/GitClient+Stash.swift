import Foundation

struct StashEntry: Identifiable, Hashable, Sendable {
    let index: Int
    let ref: String
    let branch: String?
    let message: String
    let date: Date?

    var id: String { ref }

    fileprivate static func parse(_ record: Substring, position: Int) -> Self? {
        let fields = record.split(separator: "\u{1F}", maxSplits: 2, omittingEmptySubsequences: false)
        guard fields.count == 3 else { return nil }
        let ref = fields[0].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ref.isEmpty else { return nil }
        let prefix = "stash@{"
        let index = ref.hasPrefix(prefix) && ref.hasSuffix("}")
            ? Int(ref.dropFirst(prefix.count).dropLast()) : nil
        let subject = String(fields[2])
        var branch: String?
        var message = subject
        // 只剥离已知的来源前缀，保留说明中的冒号和无法识别的原始主题。
        if let prefix = ["WIP on ", "On "].first(where: { subject.hasPrefix($0) }),
           let colon = subject.firstIndex(of: ":") {
            let name = subject[..<colon].dropFirst(prefix.count)
            if !name.isEmpty && name != "(no branch)" { branch = String(name) }
            message = subject[subject.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        return Self(index: index ?? position, ref: ref, branch: branch, message: message,
                    date: DateParsing.iso8601(String(fields[1])))
    }
}

extension GitClient {
    func stashList(in directory: URL) async throws -> [StashEntry] {
        let output = try await run(["stash", "list", "--format=%gd%x1f%aI%x1f%gs%x1e"], in: directory)
        return output.split(separator: "\u{1E}").enumerated().compactMap { offset, record in
            StashEntry.parse(record, position: offset)
        }
    }

    @discardableResult
    func stashPush(message: String? = nil, includeUntracked: Bool = true, in directory: URL) async throws -> Bool {
        var arguments = ["stash", "push"]
        if includeUntracked { arguments.append("-u") }
        if let trimmed = message?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
            arguments += ["-m", trimmed]
        }
        let output = try await run(arguments, in: directory)
        return !output.contains("No local changes to save")
    }

    func stashShow(ref: String, in directory: URL) async throws -> [FileDiff] {
        let output = try await run(["stash", "show", "-p", "--include-untracked", validatedRef(ref)], in: directory)
        return DiffParser.parse(output)
    }

    func stashApply(ref: String, in directory: URL) async throws {
        try await run(["stash", "apply", validatedRef(ref)], in: directory, timeout: ProcessRunner.networkTimeout)
    }

    func stashPop(ref: String, in directory: URL) async throws {
        try await run(["stash", "pop", validatedRef(ref)], in: directory, timeout: ProcessRunner.networkTimeout)
    }

    func stashDrop(ref: String, in directory: URL) async throws {
        try await run(["stash", "drop", validatedRef(ref)], in: directory)
    }
}
