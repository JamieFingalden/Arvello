import Foundation

struct SubmoduleStatus: Sendable, Equatable, Hashable, Identifiable {
    enum State: String, Sendable, Equatable, Hashable {
        case clean, uninitialized, modified, mergeConflict, unknown
    }

    let state: State
    let commitOID: String
    let path: String
    let describe: String?
    var id: String { path }

    static func parse(_ output: String) -> [Self] {
        output.split(whereSeparator: \.isNewline).compactMap { line in
            let state: State = switch line.first {
            case " ": .clean
            case "-": .uninitialized
            case "+": .modified
            case "U": .mergeConflict
            default: .unknown
            }
            let fields = line.dropFirst().split(separator: " ", maxSplits: 1, omittingEmptySubsequences: false)
            guard fields.count == 2, !fields[0].isEmpty, fields[0].allSatisfy(\.isHexDigit) else { return nil }
            var path = String(fields[1])
            var describe: String?
            if path.hasSuffix(")"), let suffix = path.range(of: " (", options: .backwards) {
                describe = String(path[suffix.upperBound...].dropLast())
                path.removeSubrange(suffix.lowerBound...)
            }
            guard !path.isEmpty else { return nil }
            return Self(state: state, commitOID: String(fields[0]), path: path, describe: describe)
        }
    }
}

struct LFSPointer: Sendable, Equatable, Hashable {
    static let versionLine = "version https://git-lfs.github.com/spec/v1"
    static let maxPointerByteCount = 1024

    let version: String
    let oid: String
    let size: Int64

    var sha256: String? {
        guard oid.hasPrefix("sha256:") else { return nil }
        let digest = oid.dropFirst("sha256:".count)
        guard digest.utf8.count == 64, digest.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
        return String(digest)
    }
}

enum CommitSignatureStatus: String, Sendable, Equatable, Hashable {
    case good, bad, untrusted, unsigned, unknown

    var label: String {
        switch self {
        case .good: String(localized: "签名有效")
        case .bad: String(localized: "签名无效")
        case .untrusted: String(localized: "签名不受信任")
        case .unsigned: String(localized: "未签名")
        case .unknown: String(localized: "签名状态未知")
        }
    }
}

struct CommitSignature: Sendable, Equatable, Hashable {
    let status: CommitSignatureStatus
    let signer: String?
    let keyID: String?
    let rawCode: String

    static func parse(_ output: String) -> Self {
        let fields = output.trimmingCharacters(in: .newlines)
            .components(separatedBy: "\u{1f}")
        func field(_ index: Int) -> String? {
            guard fields.indices.contains(index) else { return nil }
            let value = fields[index].trimmingCharacters(in: .whitespaces)
            return value.isEmpty ? nil : value
        }
        let code = field(0) ?? ""
        let status: CommitSignatureStatus = switch code {
        case "G": .good
        case "B", "R": .bad // R 表示签名所用的密钥已吊销。
        case "U", "X", "Y": .untrusted
        case "N": .unsigned
        default: .unknown
        }
        return Self(status: status, signer: field(1), keyID: field(2), rawCode: code)
    }
}

struct LargeUntrackedWarning: Sendable, Equatable, Hashable {
    struct DirectoryEntry: Sendable, Equatable, Hashable, Identifiable {
        let path: String
        let count: Int
        var id: String { path }
    }

    let count: Int
    let threshold: Int
    let topDirectories: [DirectoryEntry]

    var summary: String {
        let detail = topDirectories.map { String(localized: "\($0.path)（\($0.count)）") }.joined(separator: String(localized: "、"))
        return String(localized: "有 \(count) 个未跟踪文件，已达阈值 \(threshold)。主要目录：\(detail)")
    }
}

extension GitClient {
    func submodules(in directory: URL) async throws -> [SubmoduleStatus] {
        try await SubmoduleStatus.parse(run(["submodule", "status"], in: directory))
    }

    static func isLFSPointer(_ data: Data) -> Bool {
        guard data.count <= LFSPointer.maxPointerByteCount,
              let text = String(data: data, encoding: .utf8) else { return false }
        return parseLFSPointer(text) != nil
    }

    static func parseLFSPointer(_ text: String) -> LFSPointer? {
        guard text.utf8.count <= LFSPointer.maxPointerByteCount else { return nil }
        var lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        guard lines.first == LFSPointer.versionLine else { return nil }
        if lines.last == "" { lines.removeLast() }
        var oid: String?
        var size: Int64?
        for line in lines.dropFirst() {
            let fields = line.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: false)
            guard fields.count == 2, !fields[1].isEmpty else { return nil }
            switch fields[0] {
            case "oid":
                guard oid == nil else { return nil }
                oid = String(fields[1])
            case "size":
                guard size == nil, fields[1].utf8.allSatisfy({ (48...57).contains($0) }),
                      let value = Int64(fields[1]) else { return nil }
                size = value
            default:
                guard fields[0].hasPrefix("ext-") else { return nil }
            }
        }
        guard let oid, let size else { return nil }
        let pointer = LFSPointer(version: String(LFSPointer.versionLine.dropFirst("version ".count)),
                                 oid: oid, size: size)
        return pointer.sha256 == nil ? nil : pointer
    }

    func commitSignature(oid: String, in directory: URL) async throws -> CommitSignature {
        guard !oid.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !oid.hasPrefix("-") else {
            throw NSError(domain: "Arvello.Git", code: 1, userInfo: [NSLocalizedDescriptionKey: String(localized: "提交标识无效")])
        }
        let output = try await run(["log", "-1", "--format=%G?%x1f%GS%x1f%GK", oid, "--"], in: directory)
        return CommitSignature.parse(output)
    }

    func largeUntrackedWarning(in directory: URL, threshold: Int = 500) async throws -> LargeUntrackedWarning? {
        let output = try await run(["ls-files", "--others", "--exclude-standard", "-z"], in: directory)
        let paths = output.split(separator: "\0")
        guard paths.count >= threshold else { return nil }
        var counts: [String: Int] = [:]
        for path in paths {
            let folder = path.firstIndex(of: "/").map { String(path[..<$0]) } ?? "."
            counts[folder, default: 0] += 1
        }
        let entries = counts.map { LargeUntrackedWarning.DirectoryEntry(path: $0.key, count: $0.value) }
            .sorted { $0.count == $1.count ? $0.path < $1.path : $0.count > $1.count }
        return LargeUntrackedWarning(count: paths.count, threshold: threshold, topDirectories: Array(entries.prefix(5)))
    }
}
