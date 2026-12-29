import Foundation

struct RemoteDirectory: Sendable {
    struct Entry: Identifiable, Hashable, Sendable {
        var path: String
        var kind: String
        var id: String { path }
        var name: String { (path as NSString).lastPathComponent }
        var repository: Bool { kind == "r" }
        var folder: Bool { kind != "f" }
    }
    let path: String
    let entries: [Entry]
    let truncated: Bool
}

extension SSHTransport {
    /// 仅在用户指定的目录内发现，遇到仓库即停止下钻。用 NUL 分隔，支持文件名里的换行。
    func directory(_ path: String, discover: Bool = false, within root: String? = nil,
                   search: String = "") async throws -> RemoteDirectory {
        let depth = discover ? 3 : (search.isEmpty ? 1 : 12)
        let script = """
        CDPATH=''
        cd -P -- \(Self.remotePath(path)) || exit 1
        \(try Self.directoryGuard(root))
        printf '%s\\0' "$PWD"
        count=0
        scan() {
          for f in "$1"/* "$1"/.[!.]* "$1"/..?*; do
            [ -e "$f" ] && [ ! -L "$f" ] || continue
            name=\u{24}{f##*/}
            [ "$name" != .git ] || continue
            count=$((count+1))
            if [ "$count" -gt 5000 ]; then printf 't\\0'; exit 0; fi
            k=f
            if [ -d "$f" ]; then
              k=d
              if [ -d "$f/.git" ] || [ -f "$f/.git" ] || { [ -d "$f/objects" ] && [ -f "$f/HEAD" ]; }; then k=r; fi
            elif [ ! -f "$f" ]; then continue; fi
            case "$name" in *\(Self.shellQuoted(search))*) printf '%s%s\\0' "$k" "$f";; esac
            if [ "$2" -gt 1 ] && [ "$k" = d ]; then
              case "$name" in node_modules|.build|.venv) continue;; esac
              scan "$f" "$(($2-1))"
            fi
          done
        }
        scan "\u{24}{PWD%/}" \(depth)
        """
        let data = try await execute(script)
        guard let decoded = String(data: data, encoding: .utf8) else { throw RemoteAccessError(String(localized: "目录含有非 UTF-8 文件名")) }
        let values = decoded.split(separator: "\0")
        guard let first = values.first, first.hasPrefix("/") else { throw RemoteAccessError(String(localized: "无法解析目录")) }
        let entries = values.dropFirst().compactMap { field -> RemoteDirectory.Entry? in
            guard let kind = field.first, "rdf".contains(kind), !discover || kind == "r" else { return nil }
            return .init(path: String(field.dropFirst()), kind: String(kind))
        }
        return RemoteDirectory(path: String(first), entries: entries.sorted {
            $0.folder != $1.folder ? $0.folder : $0.path.localizedStandardCompare($1.path) == .orderedAscending
        }, truncated: values.last == "t")
    }

    static func directoryGuard(_ root: String?) throws -> String {
        guard let root else { return "" }
        guard root.hasPrefix("/"), root != "/", !root.contains("\0") else { throw RemoteAccessError(String(localized: "工作树路径无效")) }
        return """
        base=\(shellQuoted(root))
        [ ! -L "$base" ] && [ "$base" = "$(cd -P -- "$base" && pwd -P)" ] || exit 1
        case "$PWD/" in "$base/"*) ;; *) exit 1;; esac
        case "$PWD/" in */.git/*) exit 1;; esac
        """
    }

    func cloneProject(_ address: String, into path: String) async throws {
        let url = URLComponents(string: address)
        let scp = !address.contains("://") && !address.contains("::") && address.hasPrefix("git@")
        guard GitRemote.parse(address) != nil, !address.contains(where: \.isWhitespace),
              scp || (["ssh","https"].contains(url?.scheme) && url?.password == nil &&
                      (url?.scheme == "ssh" || url?.user == nil) && url?.query == nil),
              path.hasPrefix("/") || path.hasPrefix("~/") else {
            throw RemoteAccessError(String(localized: "请使用 SSH 或不含凭据的 HTTPS 仓库地址和完整的目标路径"))
        }
        let script = """
        target=\(Self.remotePath(path))
        if [ -e "$target" ] || [ -L "$target" ]; then echo '目标已存在' >&2; exit 1; fi
        exec git clone -- \(Self.shellQuoted(address)) "$target"
        """
        _ = try await execute(script, timeout: 300)
    }
}

extension SSHTransport {
    static let transferLimit = 32 * 1024 * 1024
    static let editorLimit = 2 * 1024 * 1024

    /// 进入真实父目录后只对单个相对文件名操作，拒绝路径越界与元数据目录。
    private func scopedFile(_ path: String, root: String) throws -> (String, String) {
        let parent = (path as NSString).deletingLastPathComponent
        let name = (path as NSString).lastPathComponent
        guard path.hasPrefix(root + "/"), !["", ".", "..", ".git"].contains(name),
              !path.split(separator: "/").contains(".."), !path.contains("\0") else {
            throw RemoteAccessError(String(localized: "文件路径超出工作树"))
        }
        let start = """
        CDPATH=''
        cd -P -- \(Self.shellQuoted(parent)) || exit 1
        \(try Self.directoryGuard(root))
        """
        return (start, Self.shellQuoted("./" + name))
    }

    func contents(_ path: String, root: String, limit: Int = editorLimit) async throws -> Data {
        let (start, quoted) = try scopedFile(path, root: root)
        let script = """
        \(start)
        target=\(quoted)
        [ ! -L "$target" ] && [ -f "$target" ] || { echo '文件已消失或不是普通文件' >&2; exit 1; }
        head -c \(limit + 1) < "$target"
        """
        let data = try await execute(script, timeout: 90)
        guard data.count <= limit else { throw RemoteAccessError(String(localized: "文件超过 \(limit / 1024 / 1024) MiB 限制")) }
        return data
    }

    func save(_ data: Data, at path: String, root: String, policy: WritePolicy) async throws {
        guard data.count <= Self.transferLimit else { throw RemoteAccessError(String(localized: "文件超过 32 MiB 限制")) }
        let (start, quoted) = try scopedFile(path, root: root)
        _ = try await execute(start + "\n" + Self.atomicWrite(quoted: quoted, policy: policy), timeout: 90, input: data)
    }
}
