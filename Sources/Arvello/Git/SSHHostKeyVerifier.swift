import Foundation

struct SSHHostKeyFingerprint: Sendable, Equatable, Hashable, Identifiable {
    let keyType: String
    let bits: Int
    let fingerprint: String
    let comment: String
    let hostKeyLine: String
    var id: String { fingerprint }
}

struct SSHHostKeyChallenge: Sendable, Equatable, Identifiable {
    let host: String
    let port: Int
    let hostPattern: String
    let keys: [SSHHostKeyFingerprint]
    let isMismatch: Bool
    let existingFingerprints: [String]
    var id: String { ([hostPattern, String(isMismatch)] + keys.map(\.fingerprint)).joined(separator: "|") }

    var summaryText: String {
        let message = isMismatch ? String(localized: "主机 \(hostPattern) 的密钥已变更，请先核对指纹。") : String(localized: "首次连接 \(hostPattern)，请核对主机指纹。")
        var lines = [message]
        if !existingFingerprints.isEmpty {
            lines.append(String(localized: "原指纹：") + existingFingerprints.joined(separator: String(localized: "、")))
        }
        return (lines + keys.map { String(localized: "\($0.keyType)（\($0.bits) 位） \($0.fingerprint)") }).joined(separator: "\n")
    }
}

enum SSHHostKeyCheckOutcome: Sendable, Equatable {
    case trusted(String)
    case untrusted(SSHHostKeyChallenge)
    case mismatch(SSHHostKeyChallenge)
}

enum SSHHostKeyVerifierError: LocalizedError, Sendable {
    case invalidHost(String)
    case invalidPort(Int)
    case noKeysScanned(String)
    case commandFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidHost(let host): String(localized: "SSH 主机名无效：\(host)")
        case .invalidPort(let port): String(localized: "SSH 端口无效：\(port)")
        case .noKeysScanned(let host): String(localized: "未能获取 \(host) 的主机密钥。")
        case .commandFailed(let message): String(localized: "SSH 主机密钥操作失败：\(message)")
        }
    }
}

struct SSHHostKeyVerifier: Sendable {
    let knownHostsURL: URL
    let sshKeygenURL: URL
    let sshKeyscanURL: URL

    init(
        knownHostsURL: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh/known_hosts"),
        sshKeygenURL: URL = URL(fileURLWithPath: "/usr/bin/ssh-keygen"),
        sshKeyscanURL: URL = URL(fileURLWithPath: "/usr/bin/ssh-keyscan")
    ) {
        self.knownHostsURL = knownHostsURL
        self.sshKeygenURL = sshKeygenURL
        self.sshKeyscanURL = sshKeyscanURL
    }

    private static func bareHost(_ host: String) -> String {
        if host.hasPrefix("["), host.hasSuffix("]"), host.contains(":") {
            return String(host.dropFirst().dropLast())
        }
        return host
    }

    static func validate(host: String, port: Int) throws {
        let name = bareHost(host)
        // 禁止主机列表、通配符和网段，防止一次确认信任多个地址。
        let forbidden = CharacterSet(charactersIn: "@,*!?[]/\\#|").union(.whitespacesAndNewlines).union(.controlCharacters)
        guard !name.isEmpty, !name.hasPrefix("-"), name.rangeOfCharacter(from: forbidden) == nil else {
            throw SSHHostKeyVerifierError.invalidHost(host)
        }
        guard (1...65535).contains(port) else { throw SSHHostKeyVerifierError.invalidPort(port) }
    }

    static func hostPattern(host: String, port: Int) -> String {
        port == 22 ? host : "[\(bareHost(host))]:\(port)"
    }

    static func sanitizeHostKeyLines(from scanOutput: String) -> [String] {
        scanOutput.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n").compactMap { raw in
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#"),
                  raw.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else { return nil }
            return line
        }
    }

    static func parseFingerprints(from output: String, hostKeyLines: [String] = []) -> [SSHHostKeyFingerprint] {
        var remaining = hostKeyLines
        return output.split(whereSeparator: \.isNewline).compactMap { line in
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count >= 3, let bits = Int(fields[0]), bits > 0,
                  fields[1].contains(":"), let type = fields.last,
                  type.hasPrefix("("), type.hasSuffix(")") else { return nil }
            let keyType = String(type.dropFirst().dropLast())
            let index = remaining.firstIndex { entry in
                let parts = entry.split(whereSeparator: \.isWhitespace)
                let offset = entry.hasPrefix("@") ? 2 : 1
                return parts.indices.contains(offset) && parts[offset].lowercased().contains(keyType.lowercased())
            }
            let entry = remaining.isEmpty ? "" : remaining.remove(at: index ?? 0)
            return SSHHostKeyFingerprint(
                keyType: keyType, bits: bits, fingerprint: String(fields[1]),
                comment: fields.dropFirst(2).dropLast().joined(separator: " "), hostKeyLine: entry
            )
        }
    }

    private func knownLines(host: String, port: Int) async throws -> [String] {
        try Self.validate(host: host, port: port)
        guard FileManager.default.fileExists(atPath: knownHostsURL.path) else { return [] }
        let pattern = Self.hostPattern(host: host, port: port)
        let result = try await ProcessRunner.run(
            executable: sshKeygenURL, arguments: ["-F", pattern, "-f", knownHostsURL.path]
        )
        if result.exitCode == 1, result.stderr.isEmpty { return [] }
        guard result.isSuccess else { throw SSHHostKeyVerifierError.commandFailed(result.stderr) }
        return Self.sanitizeHostKeyLines(from: result.stdout)
    }

    func hasKnownHost(host: String, port: Int = 22) async throws -> Bool {
        let lines = try await knownLines(host: host, port: port)
        return !lines.isEmpty
    }

    private func fingerprints(for lines: [String]) async throws -> [SSHHostKeyFingerprint] {
        guard !lines.isEmpty else { return [] }
        let input = Data((lines.joined(separator: "\n") + "\n").utf8)
        let result = try await ProcessRunner.run(
            executable: sshKeygenURL, arguments: ["-lf", "-"], standardInput: input
        )
        guard result.isSuccess else { throw SSHHostKeyVerifierError.commandFailed(result.stderr) }
        let keys = Self.parseFingerprints(from: result.stdout, hostKeyLines: lines)
        guard keys.count == lines.count else {
            throw SSHHostKeyVerifierError.commandFailed(String(localized: "无法逐条确认主机密钥指纹。"))
        }
        return keys
    }

    func knownHostFingerprints(host: String, port: Int = 22) async throws -> [SSHHostKeyFingerprint] {
        try await fingerprints(for: knownLines(host: host, port: port))
    }

    func fetchChallenge(
        host: String, port: Int = 22, isMismatch: Bool = false, existingFingerprints: [String] = []
    ) async throws -> SSHHostKeyChallenge {
        try Self.validate(host: host, port: port)
        let pattern = Self.hostPattern(host: host, port: port)
        let result = try await ProcessRunner.run(
            executable: sshKeyscanURL, arguments: ["-T", "10", "-p", String(port), Self.bareHost(host)], timeout: 15
        )
        let lines = Self.sanitizeHostKeyLines(from: result.stdout)
        guard !lines.isEmpty else { throw SSHHostKeyVerifierError.noKeysScanned(pattern) }
        guard result.isSuccess else { throw SSHHostKeyVerifierError.commandFailed(result.stderr) }
        let keys = try await fingerprints(for: lines)
        return SSHHostKeyChallenge(host: host, port: port, hostPattern: pattern, keys: keys,
                                   isMismatch: isMismatch, existingFingerprints: existingFingerprints)
    }

    /// 仅在直连且信任记录写入默认文件时使用 keyscan，避免绕过跳板或写错主机。
    func directTarget(from config: String) throws -> (host: String, port: Int)? {
        var host: String?
        var port: Int?
        for line in config.split(whereSeparator: \.isNewline) {
            let parts = line.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard parts.count == 2 else { continue }
            let value = String(parts[1])
            switch parts[0] {
            case "hostname": host = value
            case "port": port = Int(value)
            case "proxyjump", "proxycommand", "hostkeyalias", "knownhostscommand":
                if value != "none" { return nil }
            case "userknownhostsfile":
                guard let first = value.split(separator: " ").first,
                      (String(first) as NSString).expandingTildeInPath == knownHostsURL.path else { return nil }
            default: break
            }
        }
        guard let host, let port else { return nil }
        try Self.validate(host: host, port: port)
        return (host, port)
    }

    /// OpenSSH 已拒绝本次握手。有旧记录时只展示差异，不能通过重新扫描覆盖信任决定。
    func challengeAfterRejection(host: String, port: Int, failure: CommandFailure) async throws -> SSHHostKeyCheckOutcome {
        let existing = try await knownHostFingerprints(host: host, port: port).map(\.fingerprint)
        if existing.isEmpty {
            // 只有 OpenSSH 明确报告新主机时才允许信任，不能覆盖系统级的撤销或冲突。
            guard failure.output.contains("host key is known for") else { throw failure }
            return .untrusted(try await fetchChallenge(host: host, port: port))
        }
        let challenge = try await fetchChallenge(host: host, port: port, isMismatch: true, existingFingerprints: existing)
        return .mismatch(challenge)
    }

    func trust(_ challenge: SSHHostKeyChallenge) throws {
        try Self.validate(host: challenge.host, port: challenge.port)
        let pattern = Self.hostPattern(host: challenge.host, port: challenge.port)
        guard !challenge.isMismatch else {
            throw SSHHostKeyVerifierError.commandFailed(String(localized: "请先核对新指纹并移除 \(pattern) 的旧记录。"))
        }
        guard !challenge.keys.isEmpty else { throw SSHHostKeyVerifierError.noKeysScanned(pattern) }
        let entries = try challenge.keys.map { key in
            let line = key.hostKeyLine
            let fields = line.split(separator: " ")
            guard challenge.hostPattern == pattern, fields.count >= 3,
                  fields[0].lowercased() == pattern.lowercased(),
                  Self.sanitizeHostKeyLines(from: line) == [line] else {
                throw SSHHostKeyVerifierError.commandFailed(String(localized: "主机密钥记录与 \(pattern) 不匹配。"))
            }
            return line
        }

        let manager = FileManager.default
        let parent = knownHostsURL.deletingLastPathComponent()
        let permissions: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        try manager.createDirectory(at: parent, withIntermediateDirectories: true, attributes: permissions)
        try manager.setAttributes(permissions, ofItemAtPath: parent.path)
        var content = manager.fileExists(atPath: knownHostsURL.path)
            ? try String(contentsOf: knownHostsURL, encoding: .utf8) : ""
        var seen = Set(Self.sanitizeHostKeyLines(from: content))
        if !content.isEmpty, !content.hasSuffix("\n") { content += "\n" }
        for entry in entries where seen.insert(entry).inserted {
            content += entry + "\n"
        }
        try Data(content.utf8).write(to: knownHostsURL, options: .atomic)
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: knownHostsURL.path)
    }
}
