import XCTest
@testable import Arvello

@MainActor
final class RemoteSessionTests: XCTestCase {
    struct Sandbox {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("arvello-\(UUID())").arvelloResolved
        let server = RemoteServer(host: "dev.invalid")
        var ssh: URL { folder.appendingPathComponent("ssh") }
        var offline: URL { folder.appendingPathComponent("offline") }
        var channel: SSHTransport { SSHTransport(sshExecutable: ssh, server: server) }
        var suite: String { folder.lastPathComponent }
        var defaults: UserDefaults { UserDefaults(suiteName: suite)! }

        init() throws {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try installScript("""
            #!/bin/sh
            test ! -f "$(dirname "$0")/offline" || exit 255
            for argument in "$@"; do script=$argument; done
            export HOME="$(dirname "$0")"
            exec /bin/sh -c "$script"
            """, at: ssh)
        }

        func installScript(_ script: String, at url: URL) throws {
            try script.write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        }

        func clean() {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        }
    }

    func testAliasesAndRetry() {
        XCTAssertEqual(RemoteServer.aliases(in: "Host build DEV *.org !private # c\nHostName not-alias\nHOST=dev -V ci"), ["build","DEV","ci"])
        XCTAssertFalse(RemoteServer(host: "-oProxyCommand=x").isValidDestination)
        var health = RemoteHealth()
        let now = Date()
        for delay in [10,20,40,80,160,300,300] {
            health.record(.failure(ArvelloError.sshNotFound), now: now)
            XCTAssertEqual(health.retryAt, now.addingTimeInterval(Double(delay)))
        }
        health.record(.success("git"), now: now)
        XCTAssertEqual(health.failures, 0)
    }

    func testTrustedAliasUsesConfiguredSSHWithoutScanning() async throws {
        let box = try Sandbox()
        defer { box.clean() }
        try box.installScript("""
        #!/bin/sh
        case "$*" in
            *ControlPath=none*StrictHostKeyChecking=yes*" star "*) echo "git version 2.45" ;;
            *) exit 1 ;;
        esac
        """, at: box.ssh)
        let transport = SSHTransport(sshExecutable: box.ssh, server: RemoteServer(host: "star"))
        let outcome = try await transport.verifyHostKey(using: SSHHostKeyVerifier(sshKeyscanURL: box.offline))
        XCTAssertEqual(outcome, .trusted("git version 2.45"))
    }

    func testNewAliasScansResolvedHostAndHonorsPortOverride() async throws {
        let box = try Sandbox()
        defer { box.clean() }
        let known = box.folder.appendingPathComponent("known_hosts")
        let scan = box.folder.appendingPathComponent("scan")
        let key = box.folder.appendingPathComponent("key")
        _ = try await ProcessRunner.runChecked(executable: URL(fileURLWithPath: "/usr/bin/ssh-keygen"),
            arguments: ["-q", "-t", "ed25519", "-N", "", "-f", key.path])
        try """
        Host star
            HostName dev.invalid
            User developer
            Port 2222
            UserKnownHostsFile \(known.path)
        """.write(to: box.folder.appendingPathComponent("config"), atomically: true, encoding: .utf8)
        // 仅配置解析调用系统 ssh，握手与扫描均在临时目录模拟。
        try box.installScript("""
        #!/bin/sh
        if [ "$1" = -G ]; then exec /usr/bin/ssh -F "$(dirname "$0")/config" "$@"; fi
        echo "No ED25519 host key is known for dev.invalid and you have requested strict checking." >&2
        echo "Host key verification failed." >&2
        exit 255
        """, at: box.ssh)
        try box.installScript("""
        #!/bin/sh
        test "$5" = dev.invalid || exit 1
        printf '[%s]:%s ' "$5" "$4"
        cat "$(dirname "$0")/key.pub"
        """, at: scan)
        let verifier = SSHHostKeyVerifier(knownHostsURL: known, sshKeyscanURL: scan)
        for server in [RemoteServer(host: "star"), RemoteServer(host: "star", user: "other", port: 2223)] {
            let transport = SSHTransport(sshExecutable: box.ssh, server: server)
            guard case .untrusted(let challenge) = try await transport.verifyHostKey(using: verifier) else {
                return XCTFail("首次连接应要求确认指纹")
            }
            XCTAssertEqual(challenge.hostPattern, "[dev.invalid]:\(server.port ?? 2222)")
            try verifier.trust(challenge)
            guard case .mismatch(let conflict) = try await transport.verifyHostKey(using: verifier) else {
                return XCTFail("已有记录且严格握手失败时必须阻止连接")
            }
            XCTAssertThrowsError(try verifier.trust(conflict))
        }
    }

    func testScanningRespectsProxyAndHostKeySettings() throws {
        let verifier = SSHHostKeyVerifier()
        let target = "hostname dev.invalid\nport 2222\n"
        for setting in ["proxyjump bastion", "proxycommand tunnel", "hostkeyalias other",
                        "knownhostscommand lookup", "userknownhostsfile /tmp/custom"] {
            XCTAssertNil(try verifier.directTarget(from: target + setting), setting)
        }
        XCTAssertThrowsError(try verifier.directTarget(from: "hostname -bad\nport 22"))
    }

    func testMultipleServersKeepIndependentConnections() async throws {
        let box = try Sandbox()
        defer { box.clean() }
        let store = RemoteServerStore(defaults: box.defaults)
        let app = AppModel(navigation: AppNavigationState(defaults: box.defaults), remoteServerStore: store,
                           remoteProjectStore: RemoteProjectStore(defaults: box.defaults), sshExecutable: box.ssh)
        let second = RemoteServer(host: "staging.invalid")
        app.addRemoteServer(box.server)
        app.addRemoteServer(second)
        await app.reconnectServers()
        XCTAssertEqual(Set(store.load()), [box.server, second])
        for server in [box.server, second] {
            guard case .ready = app.connections.health[server.id]?.probe else { return XCTFail("两台主机均应可用") }
        }
        app.removeRemoteServer(box.server)
        XCTAssertEqual(store.load(), [second])
        XCTAssertNil(app.connections.health[box.server.id])
        XCTAssertNotNil(app.connections.health[second.id])
        app.removeRemoteServer(second)
    }

    func testRestoreOfflineThenRecoverAndForget() async throws {
        let box = try Sandbox()
        defer { box.clean() }
        let server = box.server
        let local = try await GitClient.resolve()
        try await local.run(["init","-qb","main"], in: box.folder)
        let servers = RemoteServerStore(defaults: box.defaults)
        let projects = RemoteProjectStore(defaults: box.defaults)
        servers.save([server])
        projects.save([server.id.uuidString: [box.folder.path]])
        try Data().write(to: box.offline)
        let app = AppModel(navigation: AppNavigationState(defaults: box.defaults),
                           remoteServerStore: servers, remoteProjectStore: projects, sshExecutable: box.ssh)
        await app.restoreRemoteRepositories()
        XCTAssertTrue(app.remoteRepositories.isEmpty)
        XCTAssertEqual(app.connections.health[server.id]?.failures, 1)
        try FileManager.default.removeItem(at: box.offline)
        await app.pollRemoteRepositories()
        XCTAssertTrue(app.remoteRepositories.isEmpty)
        await app.reconnectServers()
        let repo = try XCTUnwrap(app.remoteRepositories.first)
        XCTAssertEqual(RemoteConnections(defaults: box.defaults).snapshots[repo.id.identityKey]?.branches, ["main"])
        await app.reconnect(server)
        XCTAssertEqual(app.remoteRepositories.count, 1)
        app.removeRemoteServer(server)
        XCTAssertTrue(RemoteConnections(defaults: box.defaults).snapshots.isEmpty)
    }

    func testDiscoveryUsesServerHomeAndSkipsSymlinksAndNestedRepos() async throws {
        let box = try Sandbox()
        defer { box.clean() }
        let git = try await GitClient.resolve()
        let repo = box.folder.appendingPathComponent("组/代码 '$(oops)")
        try await git.run(["init", "-q", repo.path], in: box.folder)
        try await git.run(["init", "-q", "nested"], in: repo)
        try FileManager.default.createSymbolicLink(at: box.folder.appendingPathComponent("alias"), withDestinationURL: repo)
        let found = try await box.channel.directory("~", discover: true)
        let canonical = await box.channel.repositoryRoot(forPath: "~/组/代码 '$(oops)")
        XCTAssertEqual(found.entries.map(\.path), [try XCTUnwrap(canonical).path])
        let listing = try await box.channel.directory("~/组")
        XCTAssertEqual(found.entries, listing.entries)
        let mirror = box.folder.appendingPathComponent("mirror.git")
        try await git.run(["init", "--bare", mirror.path], in: box.folder)
        try await git.run(["config","--file",box.folder.appendingPathComponent(".gitconfig").path,
                           "url.\(mirror.path).insteadOf","https://test.invalid/group/test.git"], in: box.folder)
        try await box.channel.cloneProject("https://test.invalid/group/test.git", into: "~/new dir")
        XCTAssertTrue(FileManager.default.fileExists(atPath: box.folder.appendingPathComponent("new dir/.git").path))
        do {
            try await box.channel.cloneProject("ext::invalid", into: "~/test")
            XCTFail("应拒绝外部协议")
        } catch is RemoteAccessError {}
    }

    func testWorktreeComparisonFastForwardCheckoutAndPatch() async throws {
        let box = try Sandbox()
        defer { box.clean() }
        let git = try await GitClient.resolve()
        let ssh = GitClient(transport: box.channel)
        let a = box.folder.appendingPathComponent("from")
        let b = box.folder.appendingPathComponent("to")
        let c = box.folder.appendingPathComponent("new")
        let url = "https://example.invalid/group/project.git"
        let origin = try XCTUnwrap(GitRemote.parse(url))
        let source = WorktreeTransfer.Endpoint(git: git, path: a, origin: origin)
        let target = WorktreeTransfer.Endpoint(git: ssh, path: b, origin: origin)
        try await git.run(["init","-b","main",a.path], in: box.folder)
        let commit = ["-c","user.name=测试","-c","user.email=t@example.invalid","commit","-qm"]
        let file = a.appendingPathComponent("说明.txt")
        try Data("第一版\n".utf8).write(to: file)
        try await git.run(["add","."], in: a)
        try await git.run(commit + ["初始"], in: a)
        try await git.run(["clone",a.path,b.path], in: box.folder)
        try await git.run(["remote","add","origin",url], in: a)
        try await ssh.run(["remote","set-url","origin",url], in: b)
        try Data("新版\n".utf8).write(to: file)
        try await git.run(["add","."], in: a)
        try await git.run(commit + ["更新说明"], in: a)
        let plan = try await WorktreeTransfer.compare(source, target, includeNew: false)
        XCTAssertTrue(plan.canAdvance)
        XCTAssertTrue(plan.preview.contains("更新说明"))
        XCTAssertEqual(try String(contentsOf: b.appendingPathComponent("说明.txt"), encoding: .utf8),"第一版\n")
        try await plan.apply(.fastForward)
        XCTAssertEqual(try String(contentsOf: b.appendingPathComponent("说明.txt"), encoding: .utf8),"新版\n")
        let options = try await WorktreeTransfer.compare(source, target, includeNew: false)
        try await options.apply(.checkout(c, "backup"))
        XCTAssertEqual(try String(contentsOf: c.appendingPathComponent("说明.txt"), encoding: .utf8),"新版\n")
        let binary = Data([0,1,3,0,50,255])
        try binary.write(to: b.appendingPathComponent("二进制.bin"))
        try Data("草稿\n".utf8).write(to: b.appendingPathComponent("说明.txt"))
        let patch = try await WorktreeTransfer.compare(target, source, includeNew: true)
        try await patch.apply(.patch)
        XCTAssertEqual(try Data(contentsOf: a.appendingPathComponent("二进制.bin")),binary)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8),"草稿\n")
        do {
            try await patch.apply(.patch)
            XCTFail("目标改变后不应重放")
        } catch is RemoteAccessError {}
    }


    func testFilesStayInsideTreeAndGuardOverwrites() async throws {
        let box = try Sandbox()
        defer { box.clean() }
        let channel = box.channel
        let base = try await channel.directory("~").path
        let root = base + "/工作区"
        try FileManager.default.createDirectory(atPath: root + "/子目录", withIntermediateDirectories: true)
        let path = root + "/子目录/a'b$1.md"
        let original = Data("初稿\n".utf8)
        let updated = Data("修改\n".utf8)
        try await channel.save(original, at: path, root: root, policy: .create)
        let found = try await channel.directory(root, within: root, search: "b$1")
        XCTAssertEqual(found.entries.map(\.path), [path])
        try await channel.save(updated, at: path, root: root, policy: .unchanged(original))
        for policy: SSHTransport.WritePolicy in [.create,.unchanged(original)] {
            do {
                try await channel.save(original, at: path, root: root, policy: policy)
                XCTFail("不应覆盖其他人更新过的内容")
            } catch is CommandFailure {}
        }
        let final = try await channel.contents(path, root: root)
        XCTAssertEqual(final, updated)
        try FileManager.default.createSymbolicLink(atPath: root + "/link", withDestinationPath: base)
        do {
            _ = try await channel.contents(root + "/link/ssh", root: root)
            XCTFail("不应读取工作树外的文件")
        } catch is CommandFailure {}
        do {
            try await channel.save(original, at: root + "/link/x", root: root, policy: .create)
            XCTFail("不应写入工作树外")
        } catch is CommandFailure {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: base + "/x"))
    }

}
