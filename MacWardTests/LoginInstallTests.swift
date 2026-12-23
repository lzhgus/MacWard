import XCTest
import SwiftUI

final class LoginInstallTests: XCTestCase {

    func testGitTitleKeepsServerSignInReminder() throws {
        let key = Evidence(.unprotectedKey, .user, .observed(true), source: Source(.keys))
        func tool(_ rule: String) -> Tool {
            let context = ClaudePolicy(mode: "default", allow: [rule]).context(home: "/home")
            return Tool.real(Finding(.sshLogin, context, facts: [key]))
        }
        let git = tool("Bash(git push *)")
        let ssh = tool("Bash(ssh *)")
        XCTAssertEqual(git.title, "Git repository access")
        XCTAssertEqual(ssh.title, "Server sign-in")
        XCTAssertNotEqual(git.title, ssh.title)
        XCTAssertEqual(git.id, ssh.id)
        let muted = AllowedRisks(version: 1, records: [try XCTUnwrap(ssh.reminder)])
        XCTAssertEqual(muted.state(git.reminder), .allowed)
    }

    func testGitOnlyWarningAndReminder() throws {
        let key = Evidence(.unprotectedKey, .user, .observed(true), source: Source(.keys))
        func login(_ rules: [String], mode: String = "default") -> Tool {
            let context = ClaudePolicy(mode: mode, allow: rules).context(home: "/home")
            return Tool.real(Finding(.sshLogin, context, facts: [key]))
        }
        let git = "Bash(git push *)", ssh = "Bash(ssh *)"
        let warning = login([git])
        XCTAssertEqual(warning.state, .high)
        XCTAssertEqual(warning.summary, "AI can use your key to connect to a Git repository without asking you. Some Git commands can also run other programs on the server.")
        XCTAssertEqual(warning.steps.first, "Have AI ask before Git connects to the network. Commands like push, pull, fetch, and clone are examples and may not all be allowed.")
        let previous = try XCTUnwrap(login([ssh]).reminder)
        let muted = AllowedRisks(version: 1, records: [previous])
        XCTAssertEqual(muted.state(warning.reminder), .allowed)
        for tool in [login([ssh]), login([git, ssh]), login(["Bash"]), login(["Bash(*)", git]),
                     login([git], mode: "bypassPermissions"), login([git, "Bash(/usr/bin/scp *)"]),
                     login([git, "Bash(sftp *)"]), login([git, "Bash(rsync *)"])] {
            XCTAssertEqual(tool.state, .high)
            XCTAssertEqual(tool.summary, "AI may try to sign in to a server as you. We don’t know whether the server would let it in.")
            XCTAssertEqual(tool.steps.first, "Have the tool ask before connecting to a server.")
        }
        for command in ["git *", "git pull *", "git fetch *", "git clone *", "git ls-remote *"] {
            let tool = login(["Bash(\(command))"], mode: "auto")
            XCTAssertEqual(tool.state, .high)
            XCTAssertEqual(tool.summary, warning.summary)
        }
    }

    private func fixture(_ body: (URL, LocalFiles) throws -> Void) throws {
        let home = URL(fileURLWithPath: "/private/tmp").appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: home) }
        try body(home, LocalFiles(home: home.path))
    }

    private func fact(_ context: AgentContext, _ cap: Capability, _ target: String? = nil) -> SourceStatus? {
        context.evidence.first { $0.capability == cap && ($0.target == nil || $0.target == target) }?.status
    }

    func testLinkedSettingsDirectoriesCountWithoutFollowing() throws {
        try fixture { home, files in
            for agent in [Agent.claude, .codex] {
                try FileManager.default.createSymbolicLink(at: home.appendingPathComponent(agent == .claude ? ".claude" : ".codex"),
                                                          withDestinationURL: home.appendingPathComponent("Documents/absent"))
                XCTAssertTrue(files.installed(agent))
                XCTAssertEqual(AgentContext.load(agent, files: files).evidence.first?.status, .symlink)
            }
        }
    }

    func testClaudeLoginAndInstallPermissions() {
        for rule in ["ssh *", "git *", "git push *", "git fetch *", "git clone *", "git pull *"] {
            let ctx = ClaudePolicy(mode: "default", allow: ["Bash(\(rule))"]).context(home: "/home")
            XCTAssertEqual(fact(ctx, .automaticSSH), .observed(true))
        }
        let restricted = ClaudePolicy(mode: "manual", allow: ["Bash(git status)", "Bash(npm install *)"]).context(home: "/home")
        XCTAssertEqual(fact(restricted, .automaticSSH), .observed(false))
        XCTAssertEqual(fact(restricted, .automaticInstall, "npm"), .observed(true))
        XCTAssertEqual(fact(restricted, .automaticInstall, "pnpm"), .observed(false))
        let auto = ClaudePolicy(mode: "auto").context(home: "/home")
        XCTAssertEqual(fact(auto, .automaticSSH), .classifier)
        XCTAssertEqual(fact(auto, .automaticInstall, "npm"), .classifier)
        let blocked = ClaudePolicy(mode: "bypassPermissions", deny: ["Bash"]).context(home: "/home")
        XCTAssertEqual(fact(blocked, .automaticSSH), .observed(false))
        XCTAssertEqual(fact(blocked, .automaticInstall, "pnpm"), .observed(false))
        let box = ClaudePolicy(mode: "bypassPermissions", sandbox: true).context(home: "/home")
        XCTAssertEqual(fact(box, .permitsConnection)?.unknown, true)
        XCTAssertEqual(fact(box, .canReadKey)?.unknown, true)
        let partial = ClaudePolicy(mode: "manual", allow: ["Bash(git push)", "Bash(python *)"]).context(home: "/home")
        XCTAssertEqual(fact(partial, .automaticSSH)?.unknown, true)
        XCTAssertEqual(fact(partial, .automaticInstall, "npm")?.unknown, true)
    }

    func testWorkspaceNetworkAndSessionOverrides() throws {
        var p = CodexPolicy()
        try p.apply(Data("approvals_reviewer='user'".utf8), .codex)
        let defaults = try p.context()
        XCTAssertEqual(fact(defaults, .permitsConnection), .observed(false))
        XCTAssertEqual(fact(defaults, .resolvesNewVersions, "npm"), .observed(false))
        try p.apply(Data("[sandbox_workspace_write]\nnetwork_access = true".utf8), .codex)
        XCTAssertEqual(fact(try p.context(), .permitsConnection), .observed(true))
        let session = try XCTUnwrap(Session.match(.codex, ["-c", "sandbox_workspace_write.network_access=false"]))
        XCTAssertEqual(fact(try p.context(session: session), .permitsConnection), .observed(false))
        let readOnly = try p.context(session: Session.match(.codex, ["-sread-only"]))
        XCTAssertEqual(fact(readOnly, .writableDestination), .observed(false))
        try p.apply(Data("[features.network_proxy]\nenabled = true".utf8), .codex)
        XCTAssertEqual(fact(try p.context(), .permitsConnection)?.unknown, true)
    }

    func testDefaultAutoSummaryOnlyWhenImplicit() {
        let policy = ClaudePolicy()
        let implicit = policy.context(home: "/home", version: "2.1.356")
        let session = policy.context(home: "/home", session: Session(agent: .claude, flag: .auto))
        func summary(_ context: AgentContext) -> LocalizedStringKey {
            Tool.real(Finding(.administrator, context, facts: [])).summary
        }
        XCTAssertEqual(summary(implicit), "If auto mode is available, AI reviews requests first and may not ask you. We can't tell whether it would allow changes to your Mac.")
        XCTAssertEqual(summary(session), "AI reviews requests without asking you each time. We can’t tell whether it would allow changes to your Mac.")
    }

    private func put(_ value: String, _ name: String, _ home: URL) throws {
        let url = home.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(value.utf8).write(to: url)
    }

    private func manager(_ name: String, _ version: String, _ home: URL) throws {
        try put(#"{"name":"\#(name)","version":"\#(version)"}"#, "lib/node_modules/\(name)/package.json", home)
        try FileManager.default.createDirectory(at: home.appendingPathComponent("bin"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: home.path + "/bin/" + name,
                                                  withDestinationPath: "../lib/node_modules/\(name)/bin/cli.js")
    }

    func testKeyHeadersAndSkippedFiles() throws {
        try fixture { home, files in
            let pem = "-----BEGIN RSA PRIVATE KEY-----\n"
            let plain = pem + "MIIB" + String(repeating: "A", count: 100)
            for name in ["a.pub", "known_hosts", "config", "authorized_keys", "dir/a"] {
                try put(plain, ".ssh/" + name, home)
            }
            try FileManager.default.createSymbolicLink(atPath: home.path + "/.ssh/link", withDestinationPath: "dir/a")
            try put(pem + "Proc-Type: 4,ENCRYPTED\nDEK-Info: AES-128-CBC,AA\n", ".ssh/rsa", home)
            try put("-----BEGIN ENCRYPTED PRIVATE KEY-----\nMIIB", ".ssh/encrypted", home)
            let incomplete = files.keyEvidence()
            XCTAssertTrue(incomplete.status.unknown)
            XCTAssertTrue(incomplete.source.partial)
            try put("-----BEGIN EC PRIVATE KEY-----\nMHcCAQEE", ".ssh/ec", home)
            try put(plain, ".ssh/plain", home)
            try put("-----BEGIN PRIVATE KEY-----\nMIIB", ".ssh/pkcs8", home)
            let keys = LocalFiles(home: home.path).keyEvidence()
            XCTAssertEqual(keys.source.keyCount, 3)
            XCTAssertTrue(keys.source.partial)
            XCTAssertEqual(keys.status, .observed(true))
        }
    }

    private func ssh(_ home: URL) -> [SystemItem] {
        LocalFiles(home: home.path, isolated: true).sshChecks()
    }

    func testSSHFirstGlobalAndUserBeforeSystem() throws {
        try fixture { home, _ in
            try put("ForwardAgent yes\nStrictHostKeyChecking no", "etc/ssh/ssh_config", home)
            try put("", ".ssh/known_hosts", home)
            XCTAssertEqual(ssh(home).map(\.state), [.attention, .attention])
            for scope in ["", "Host *\n", "Host !example \"*\"\n", "Match all\n"] {
                try put(scope + "forwardagent = \"no\"\nStrictHostKeyChecking=ask\nForwardAgent yes\nMatch exec ignored\nStrictHostKeyChecking off", ".ssh/config", home)
                XCTAssertEqual(ssh(home).map(\.state), [.normal, .normal])
            }
            try put("ForwardAgent no", ".ssh/config", home)
            XCTAssertEqual(ssh(home).map(\.state), [.normal, .attention])
        }
    }

    func testSSHScopedAndConditionalRules() throws {
        try fixture { home, _ in
            let risk = "ForwardAgent yes\nStrictHostKeyChecking off"
            for host in ["example", "*.example.com", "192.168.*", "\"one\" two !three"] {
                try put("Host \(host)\n\(risk)\nHost other\nForwardAgent no\nStrictHostKeyChecking ask", ".ssh/config", home)
                XCTAssertEqual(ssh(home).map(\.value), [.scoped, .scoped])
                XCTAssertEqual(ssh(home).map(\.state), [.normal, .normal])
            }
            try put("Match exec ignored\n\(risk)\nHost *\nForwardAgent no\nStrictHostKeyChecking yes", ".ssh/config", home)
            XCTAssertEqual(ssh(home).map(\.state), [.unknown, .unknown])
            try put("Match host example\n\(risk)\nMatch all\n\(risk)", ".ssh/config", home)
            XCTAssertEqual(ssh(home).map(\.state), [.attention, .attention])
            try put("Match user example\nForwardAgent no\nStrictHostKeyChecking ask", ".ssh/config", home)
            XCTAssertEqual(ssh(home).map(\.state), [.normal, .normal])
        }
    }

    func testSSHValuesAndInvalidHostCheck() throws {
        try fixture { home, _ in
            for socket in ["$AGENT", "/tmp/socket", "\"a path\"", "yes"] {
                try put("ForwardAgent \(socket) # note\nStrictHostKeyChecking accept-new", ".ssh/config", home)
                XCTAssertEqual(ssh(home).map(\.value), [.on, .acceptNew])
            }
            try put("ForwardAgent no\nStrictHostKeyChecking unexpected", ".ssh/config", home)
            XCTAssertEqual(ssh(home).map(\.state), [.normal, .unknown])
            try put("ForwardAgent yes no\nStrictHostKeyChecking yes", ".ssh/config", home)
            XCTAssertEqual(ssh(home).map(\.state), [.unknown, .normal])
        }
    }

    func testSSHAllHostWildcardEquivalents() throws {
        try fixture { home, _ in
            for host in ["?*", "**", "!example *?*", "*??"] {
                try put("Host \(host)\nForwardAgent yes\nStrictHostKeyChecking no", ".ssh/config", home)
                XCTAssertEqual(ssh(home).map(\.state), [.attention, .attention])
            }
            for host in ["?", "??", "a?*", "!** example"] {
                try put("Host \(host)\nForwardAgent yes", ".ssh/config", home)
                XCTAssertEqual(ssh(home).first?.value, .scoped)
            }
        }
    }

    func testSSHBooleanAliases() throws {
        try fixture { home, _ in
            try put("ForwardAgent false\nStrictHostKeyChecking TRUE", ".ssh/config", home)
            XCTAssertEqual(ssh(home).map(\.value), [.off, .on])
            try put("ForwardAgent TRUE\nStrictHostKeyChecking false", ".ssh/config", home)
            XCTAssertEqual(ssh(home).map(\.state), [.attention, .attention])
        }
    }

    func testSSHLinksHaveASpecificReason() throws {
        try fixture { home, _ in
            try put("", ".ssh/target", home)
            for name in ["config", "example.pub"] {
                try FileManager.default.createSymbolicLink(atPath: home.path + "/.ssh/" + name, withDestinationPath: "target")
            }
            let items = ssh(home)
            XCTAssertEqual(items.map(\.state), [.unknown, .unknown, .unknown])
            XCTAssertEqual(items.map(\.value), [.symlink, .symlink, .symlink])
        }
    }

    func testSSHDirectoryLimitOnlyAffectsStrength() throws {
        try fixture { home, _ in
            for n in 0...128 { try put("", ".ssh/\(n).pub", home) }
            try put("ForwardAgent yes\nStrictHostKeyChecking ask", ".ssh/config", home)
            XCTAssertEqual(ssh(home).map(\.state), [.unknown, .attention, .normal])
        }
    }

    func testSSHIncludesUseOwnBaseAndLexicalOrder() throws {
        try fixture { home, _ in
            try put("Include \"~/Extra files/one\" missing\nInclude conf.d/*/*.conf", ".ssh/config", home)
            try put("Include parts/absent*", "Extra files/one", home)
            try put("ForwardAgent no", ".ssh/conf.d/a/2.conf", home)
            try put("ForwardAgent yes", ".ssh/conf.d/a/1.conf", home)
            try put("Include /etc/ssh/sub/entry", "etc/ssh/ssh_config", home)
            try put("Include system-?.conf", "etc/ssh/sub/entry", home)
            try put("StrictHostKeyChecking off", "etc/ssh/system-a.conf", home)
            XCTAssertEqual(ssh(home).map(\.state), [.attention, .attention])
            try put("ForwardAgent no", "Extra files/one", home)
            XCTAssertEqual(ssh(home).map(\.state), [.normal, .attention])
        }
    }

    func testSSHIncludeCannotBroadenScopeAndRestoresCaller() throws {
        try fixture { home, _ in
            try put("Host example\nInclude rules\nStrictHostKeyChecking no", ".ssh/config", home)
            try put("Host *\nForwardAgent yes", ".ssh/rules", home)
            XCTAssertEqual(ssh(home).map(\.value), [.scoped, .scoped])
            try put("Include rules\nStrictHostKeyChecking no", ".ssh/config", home)
            try put("Host example\nForwardAgent yes", ".ssh/rules", home)
            XCTAssertEqual(ssh(home).map(\.value), [.scoped, .off])
            try put("Match exec ignored\nInclude rules", ".ssh/config", home)
            try put("Match all\nForwardAgent yes", ".ssh/rules", home)
            XCTAssertEqual(ssh(home).first?.state, .unknown)
        }
    }

    func testSSHIncludeLimitsAndUnreadableConfigs() throws {
        try fixture { home, _ in
            try put("", ".ssh/part", home)
            for rule in ["Include config", "Include %h.conf", "Include $DIR/config",
                         "Include " + String(repeating: "part ", count: 70), "Include \"unclosed"] {
                try put(rule, ".ssh/config", home)
                XCTAssertEqual(ssh(home).map(\.state), [.unknown, .unknown])
            }
            let config = home.appendingPathComponent(".ssh/config")
            try put("ForwardAgent no", ".ssh/config", home)
            XCTAssertEqual(chmod(config.path, 0), 0)
            XCTAssertEqual(ssh(home).map(\.state), [.unknown, .unknown])
            XCTAssertEqual(chmod(config.path, 0o600), 0)
            try Data([0xff]).write(to: config)
            XCTAssertEqual(ssh(home).map(\.state), [.unknown, .unknown])
            try Data(repeating: 32, count: LocalFiles.limit + 1).write(to: config)
            XCTAssertEqual(ssh(home).map(\.state), [.unknown, .unknown])
            try put("Include link/*", ".ssh/config", home)
            try FileManager.default.createSymbolicLink(atPath: home.path + "/.ssh/link", withDestinationPath: ".")
            XCTAssertEqual(ssh(home).map(\.state), [.unknown, .unknown])
            try FileManager.default.removeItem(at: config)
            try FileManager.default.createSymbolicLink(atPath: config.path, withDestinationPath: "part")
            XCTAssertEqual(ssh(home).map(\.state), [.unknown, .unknown])
        }
    }

    func testSSHSystemLinkRequiresSafeLocalTarget() throws {
        try fixture { home, _ in
            try put("", ".ssh/known_hosts", home)
            try put("Include crypto.conf", "etc/ssh/ssh_config", home)
            try put("ForwardAgent yes", "etc/ssh/crypto/apple.conf", home)
            let target = home.path + "/etc/ssh/crypto/apple.conf"
            let link = home.path + "/etc/ssh/crypto.conf"
            let fm = FileManager.default
            try fm.createSymbolicLink(atPath: link, withDestinationPath: "crypto/apple.conf")
            XCTAssertEqual(ssh(home).map(\.state), [.attention, .normal])
            for mode: mode_t in [0o664, 0o646] {
                XCTAssertEqual(chmod(target, mode), 0)
                XCTAssertEqual(ssh(home).map(\.state), [.unknown, .unknown])
            }
            XCTAssertEqual(chmod(target, 0o644), 0)
            try fm.removeItem(atPath: link)
            try fm.createSymbolicLink(atPath: link, withDestinationPath: "/etc/ssh/crypto/apple.conf")
            XCTAssertEqual(ssh(home).map(\.state), [.attention, .normal])
            try fm.removeItem(atPath: link)
            try fm.createSymbolicLink(atPath: link, withDestinationPath: "crypto/second")
            try fm.createSymbolicLink(atPath: home.path + "/etc/ssh/crypto/second", withDestinationPath: "apple.conf")
            XCTAssertEqual(ssh(home).map(\.state), [.unknown, .unknown])
            try fm.removeItem(atPath: link)
            try put("ForwardAgent no", "etc/ssh-other/outside", home)
            try fm.createSymbolicLink(atPath: link, withDestinationPath: home.path + "/etc/ssh-other/outside")
            XCTAssertEqual(ssh(home).map(\.state), [.unknown, .unknown])
            try fm.removeItem(atPath: link)
            try fm.createSymbolicLink(atPath: link, withDestinationPath: "crypto")
            XCTAssertEqual(ssh(home).map(\.state), [.unknown, .unknown])
            try fm.removeItem(atPath: link)
            try fm.createSymbolicLink(atPath: home.path + "/.ssh/config", withDestinationPath: target)
            XCTAssertEqual(ssh(home).map(\.state), [.unknown, .unknown])
        }
    }

    func testSSHDefaultsAndIndependentStrengthRow() throws {
        try fixture { home, _ in
            XCTAssertTrue(ssh(home).isEmpty)
            try put("", ".ssh/unrelated", home)
            try put("", ".ssh/id_example-cert.pub", home)
            XCTAssertTrue(ssh(home).isEmpty)
            try put("", ".ssh/known_hosts", home)
            XCTAssertEqual(ssh(home).map(\.check), [.forwarding, .hostCheck])
            XCTAssertEqual(ssh(home).map(\.state), [.normal, .normal])
            XCTAssertEqual(ssh(home).map(\.value), [.defaultOff, .defaultAsk])
            try put("Include missing *.conf", ".ssh/config", home)
            XCTAssertEqual(ssh(home).map(\.state), [.normal, .normal])
            try put("", ".ssh/id_example", home)
            XCTAssertEqual(ssh(home).map(\.state), [.unknown, .normal, .normal])
        }
    }

    func testSSHKeyTypesAndStrengthBoundaries() throws {
        func field(_ bytes: Data) -> Data {
            var n = UInt32(bytes.count).bigEndian
            return withUnsafeBytes(of: &n) { Data($0) } + bytes
        }
        func key(_ type: String, _ parts: [Data]) -> String {
            let blob = parts.reduce(field(Data(type.utf8))) { $0 + field($1) }
            return "\(type) \(blob.base64EncodedString()) synthetic-comment"
        }
        let ed = key("ssh-ed25519", [Data(repeating: 1, count: 32)])
        let dsa = key("ssh-dss", Array(repeating: Data([1]), count: 4))
        func rsa(_ first: UInt8) -> String {
            key("ssh-rsa", [Data([1,0,1]), Data([0,first]) + Data(repeating: 1, count: 255)])
        }
        let application = Data("ssh:".utf8)
        let skEd = "sk-ssh-ed25519@openssh.com", skEC = "sk-ecdsa-sha2-nistp256@openssh.com"
        let point = Data([4]) + Data(repeating: 1, count: 64)
        var good = [ed, rsa(128), key(skEd, [Data(repeating: 1, count: 32), application]),
                    key(skEC, [Data("nistp256".utf8), point, application])]
        for (curve, size) in [("nistp256", 65), ("nistp384", 97), ("nistp521", 133)] {
            good.append(key("ecdsa-sha2-" + curve, [Data(curve.utf8), Data([4]) + Data(repeating: 1, count: size-1)]))
        }
        try fixture { home, _ in
            func strength(_ text: String) throws -> CheckState? {
                try put(text, ".ssh/example.pub", home)
                return LocalFiles(home: home.path, isolated: true).sshChecks().first?.state
            }
            for text in good { XCTAssertEqual(try strength(text), .normal) }
            for text in [rsa(127), dsa] { XCTAssertEqual(try strength(text), .attention) }
            try FileManager.default.createSymbolicLink(atPath: home.path + "/.ssh/link.pub", withDestinationPath: "example.pub")
            XCTAssertEqual(try strength(ed), .unknown)
            try FileManager.default.removeItem(at: home.appendingPathComponent(".ssh/link.pub"))
            for text in ["", "ssh-rsa bad", key("unknown", []), key("ssh-ed25519", []),
                         key(skEd, [Data(repeating: 1, count: 32)]), key(skEC, [Data("nistp384".utf8), point, application]),
                         ed.replacingOccurrences(of: "ssh-ed25519", with: "ssh-rsa")] {
                XCTAssertEqual(try strength(text), .unknown)
            }
        }
    }

    func testOpenSSHHeaderAndHardware() throws {
        func field(_ value: Data) -> Data { Data([0, 0, 0, UInt8(value.count)]) + value }
        for (cipher, algorithm, expected) in [("none", "ssh-ed25519", true), ("aes256-ctr", "ssh-ed25519", false),
                                               ("none", "sk-ssh-ed25519@openssh.com", false)] {
            try fixture { home, files in
                var data = Data("openssh-key-v1\0".utf8)
                data += field(Data(cipher.utf8))
                data += field(Data((cipher == "none" ? "none" : "bcrypt").utf8))
                data += field(Data()) + Data([0, 0, 0, 1])
                data += field(field(Data(algorithm.utf8)) + Data(repeating: 0, count: 36))
                try put("-----BEGIN OPENSSH PRIVATE KEY-----\n" + data.base64EncodedString(), ".ssh/key", home)
                XCTAssertEqual(files.keyEvidence().status, .observed(expected))
            }
        }
    }

    func testUnknownAndBoundedSSH() throws {
        try fixture { home, files in
            XCTAssertEqual(files.keyEvidence().status, .observed(false))
            try put("-----BEGIN OPENSSH PRIVATE KEY-----\nbroken", ".ssh/bad", home)
            XCTAssertTrue(LocalFiles(home: home.path).keyEvidence().status.unknown)
            try put(String(repeating: "x", count: LocalFiles.limit + 1), ".ssh/bad", home)
            XCTAssertTrue(LocalFiles(home: home.path).keyEvidence().status.unknown)
            for i in 0...128 { try put("", ".ssh/\(i).pub", home) }
            XCTAssertTrue(LocalFiles(home: home.path).keyEvidence().status.unknown)
        }
    }

    func testReleaseAgeVersionsAndOverrides() throws {
        func check(_ name: String, _ version: String, _ rc: String, _ status: SourceStatus,
                   _ minutes: Double? = nil, path: String = ".npmrc") throws {
            try fixture { home, files in
                try manager(name, version, home)
                try put(rc, path, home)
                let facts = files.packageEvidence(bins: [home.path + "/bin"])
                XCTAssertEqual(facts.count, 1)
                XCTAssertEqual(facts.first?.status, status)
                XCTAssertEqual(facts.first?.source.minutes, minutes)
            }
        }
        try check("npm", "11.21.3", "", .observed(true), 0)
        try check("npm", "11.21.3", "min-release-age=0.5", .observed(false), 720)
        try check("npm", "11.21.3", "min-release-age=2", .observed(false), 2880)
        try check("npm", "11.21.3", "min-release-age=3\nmin-release-age-exclude[]=vendor", .exceptions)
        try check("npm", "11.21.3", "before=2099-01-01\nmin-release-age=2", .observed(true), 0)
        try check("npm", "11.21.3", "before=invalid", .unsupported)
        try check("npm", "11.9.0", "min-release-age=7", .observed(true), 0)
        try check("npm", "broken", "", .unsupported)
        try check("npm", "11.21.3", "min-release-age=invalid\n//registry.invalid/:_authToken=TEST_TOKEN", .unsupported)
        try check("npm", "11.21.3", "min-release-age-exclude[]=foo\nmin-release-age=1", .exceptions)
        try check("pnpm", "11.0.0", "other:\n  minimumReleaseAge: 0", .unsupported, path: "Library/Preferences/pnpm/config.yaml")
        try check("pnpm", "10.32.1", "", .observed(true), 0)
        try check("pnpm", "10.32.1", "minimum-release-age=60", .observed(false), 60)
        try check("pnpm", "10.32.1", "minimumReleaseAge=1440", .observed(true), 0, path: "Library/Preferences/pnpm/rc")
        try check("pnpm", "10.15.0", "minimum-release-age=60", .observed(true), 0)
        try check("pnpm", "11.0.0", "minimum-release-age=0", .unsupported)
        try check("pnpm", "11.0.0", "minimumReleaseAge: 0", .observed(true), 0, path: "Library/Preferences/pnpm/config.yaml")
    }

    func testCompleteLocalRisksAndSecretIsolation() throws {
        try fixture { home, files in
            let marker = "SYNTHETIC_ONLY_783251"
            try put("-----BEGIN PRIVATE KEY-----\nMIIB" + marker, ".ssh/" + marker, home)
            try manager("npm", "11.21.3", home)
            try put("//registry.invalid/:_authToken=" + marker, ".npmrc", home)
            let key = files.keyEvidence()
            let managers = files.packageEvidence(bins: [home.path + "/bin"])
            for ctx in [ClaudePolicy(mode: "bypassPermissions").context(home: home.path),
                        try CodexPolicy().context(session: Session.match(.codex, ["--yolo"]))] {
                for finding in [Finding(.sshLogin, ctx, facts: [key]), Finding(.freshPackage, ctx, facts: managers)] {
                    XCTAssertEqual(finding.state, .high)
                    let result = try XCTUnwrap(finding.assessments.first)
                    for cap in finding.risk.requirements {
                        for status in [SourceStatus.observed(false), .unreadable] {
                            let facts = result.evidence.map {
                                $0.capability == cap ? Evidence(cap, .user, status, source: $0.source) : $0
                            }
                            let checked = Assessment(finding.risk, in: ctx.scope, tool: ctx.agent.rawValue,
                                                     target: finding.risk == .freshPackage ? "npm" : nil, evidence: facts)
                            XCTAssertEqual(checked.conclusion, status.unknown ? .unknown : .ruledOut)
                        }
                    }
                    for value in [String(reflecting: finding), String(reflecting: finding.evidence),
                                  String(reflecting: Tool.real(finding))] {
                        XCTAssertFalse(value.contains(marker))
                    }
                }
            }
        }
    }

    func testNoCrossManagerPairingAndShortDelay() throws {
        try fixture { home, files in
            let bins = [home.path + "/bin"]
            XCTAssertTrue(files.packageEvidence(bins: bins).isEmpty)
            try manager("npm", "11.21.3", home)
            try manager("pnpm", "10.32.1", home)
            try put("min-release-age=2", ".npmrc", home)
            let ctx = ClaudePolicy(mode: "default", allow: ["Bash(npm install *)"]).context(home: home.path)
            let facts = files.packageEvidence(bins: bins)
            XCTAssertEqual(facts.count, 2)
            XCTAssertNotEqual(Finding(.freshPackage, ctx, facts: facts).state, .high)
            try put("min-release-age=0.25", ".npmrc", home)
            let short = LocalFiles(home: home.path).packageEvidence(bins: bins).filter { $0.target == "npm" }
            let manual = ClaudePolicy(mode: "default").context(home: home.path)
            XCTAssertEqual(Finding(.freshPackage, manual, facts: short).state, .normal)
            XCTAssertEqual(Finding(.freshPackage, ctx, facts: short).state, .attention)
        }
    }

    func testGeneratedKeysAndWorkspaceRisk() async throws {
        let home = URL(fileURLWithPath: "/private/tmp").appendingPathComponent(UUID().uuidString)
        let ssh = home.appendingPathComponent(".ssh")
        try FileManager.default.createDirectory(at: ssh, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let marker = "SYNTHETIC_COMMENT_ONLY"
        var policy = CodexPolicy()
        try policy.apply(Data("sandbox_workspace_write.network_access = true".utf8), .codex)
        for pass in ["synthetic-only", ""] {
            let path = ssh.appendingPathComponent(pass.isEmpty ? "plain" : "protected").path
            let result = await runCheckCommand("/usr/bin/ssh-keygen", ["-q", "-t", "ed25519", "-N", pass,
                                                 "-C", marker, "-f", path], timeout: 4, captureOutput: false)
            XCTAssertEqual(result?.exit, 0)
            let files = LocalFiles(home: home.path)
            let key = files.keyEvidence()
            XCTAssertEqual(key.status, .observed(pass.isEmpty))
            XCTAssertEqual(key.source.keyCount, pass.isEmpty ? 1 : 0)
            XCTAssertTrue(files.unchanged())
            let finding = Finding(.sshLogin, try policy.context(), facts: [key])
            XCTAssertEqual(finding.state == .high, pass.isEmpty)
            XCTAssertFalse(String(reflecting: Tool.real(finding)).contains(marker))
        }
    }

    func testScopedCommandsAndNetworkLimits() throws {
        let scoped = ClaudePolicy(mode: "manual", allow: ["Bash(git push *)", "Bash(pnpm add *)"],
                                  deny: ["Bash(sudo *)", "Read(~/.aws/**)"]).context(home: "/home")
        XCTAssertEqual(fact(scoped, .automaticSSH), .observed(true))
        XCTAssertEqual(fact(scoped, .canReadKey), .observed(true))
        XCTAssertEqual(fact(scoped, .automaticInstall, "pnpm"), .observed(true))
        let limited = ClaudePolicy(mode: "manual", allow: ["Bash(git push origin main)", "Bash(npm ci)"]).context(home: "/home")
        XCTAssertEqual(fact(limited, .automaticSSH)?.unknown, true)
        XCTAssertEqual(fact(limited, .automaticInstall, "npm"), .observed(false))
        let user = ClaudePolicy(mode: "manual", allow: ["Bash(ssh *)"], ask: ["Bash(ssh *)"]).context(home: "/home")
        XCTAssertNotEqual(fact(user, .automaticSSH), .observed(true))
        let network = try XCTUnwrap(Session.match(.codex, ["-csandbox_workspace_write.network_access=true"]))
        let context = try CodexPolicy().context(session: network)
        XCTAssertEqual(fact(context, .resolvesNewVersions), .observed(true))
        var managed = CodexPolicy()
        try managed.apply(Data("approvals_reviewer='user'\n[sandbox_workspace_write]\nnetwork_access = false".utf8), .codexManaged)
        XCTAssertEqual(fact(try managed.context(session: network), .permitsConnection), .observed(false))
        let review = try CodexPolicy().context(session: Session.match(.codex, ["--approve-for-me"]))
        XCTAssertEqual(fact(review, .permitsConnection), .classifier)
    }

    func testMalformedAndConflictingManagerPolicies() throws {
        try fixture { home, files in
            try manager("pnpm", "10.32.1", home)
            try put("minimum-release-age=120", ".npmrc", home)
            try put("minimum-release-age=1440", "Library/Preferences/pnpm/rc", home)
            let bins = [home.path + "/bin"]
            XCTAssertEqual(files.packageEvidence(bins: bins).first?.source.minutes, 120)
            try put("minimum-release-age=\u{24}{DELAY}", ".npmrc", home)
            XCTAssertEqual(LocalFiles(home: home.path).packageEvidence(bins: bins).first?.status, .unsupported)
        }
        try fixture { home, files in
            try manager("npm", "11.21.3", home)
            try put("min-release-age=0\nbefore=2020-01-01", ".npmrc", home)
            XCTAssertEqual(files.packageEvidence(bins: [home.path + "/bin"]).first?.status, .observed(false))
        }
    }

    func testCodexOfflineWithProtectedKeyAndZeroWait() throws {
        try fixture { home, files in
            try put("-----BEGIN ENCRYPTED PRIVATE KEY-----\nMIIB", ".ssh/key", home)
            try manager("npm", "11.21.3", home)
            let context = try codexWithUserReviewer()
            let managers = files.packageEvidence(bins: [home.path + "/bin"])
            XCTAssertEqual(managers.first?.status, .observed(true))
            XCTAssertEqual(Finding(.sshLogin, context, facts: [files.keyEvidence()]).state, .normal)
            XCTAssertEqual(Finding(.freshPackage, context, facts: managers).state, .normal)
        }
    }

    func testCodexOfflineKeepsKeyCountInNormalSummary() throws {
        try fixture { home, files in
            for i in 1...2 { try put("-----BEGIN PRIVATE KEY-----\nMIIB", ".ssh/key\(i)", home) }
            let context = try codexWithUserReviewer()
            let item = Finding(.sshLogin, context, facts: [files.keyEvidence()])
            XCTAssertEqual(item.state, .normal)
            let expected: LocalizedStringKey = "We found \(2) SSH keys without a password. Under the current settings, \(context.agent.rawValue) can’t use them to connect over the network."
            XCTAssertEqual(String(reflecting: Tool.real(item).summary), String(reflecting: expected))
        }
    }

    func testBypassWithoutKeysIsNormal() throws {
        try fixture { home, files in
            let context = ClaudePolicy().context(home: home.path, session: Session(agent: .claude, flag: .bypass))
            XCTAssertEqual(Finding(.sshLogin, context, facts: [files.keyEvidence()]).state, .normal)
        }
    }

    func testShortWaitRequiresAllOtherConditionsForTheSameManager() throws {
        try fixture { home, files in
            try manager("pnpm", "10.32.1", home)
            try put("minimum-release-age=60", ".npmrc", home)
            let facts = files.packageEvidence(bins: [home.path + "/bin"])
            let unrestricted = try CodexPolicy().context(session: Session.match(.codex, ["--yolo"]))
            let actionable = Finding(.freshPackage, unrestricted, facts: facts)
            XCTAssertEqual(actionable.state, .attention)
            XCTAssertEqual(actionable.assessments.first?.conclusion, .ruledOut)
            for cap in [Capability.automaticInstall, .writableDestination, .resolvesNewVersions] {
                for status in [SourceStatus.observed(false), .unsupported] {
                    var context = unrestricted
                    context.evidence.removeAll { $0.capability == cap }
                    context.evidence.append(Evidence(cap, context.scope, status, source: Source(.session)))
                    let item = Finding(.freshPackage, context, facts: facts)
                    XCTAssertEqual(item.state, status.unknown ? .unknown : .normal)
                    XCTAssertEqual(item.missing, status.unknown ? [cap] : [])
                }
            }
            let mixed = ClaudePolicy(mode: "manual", allow: ["Bash(npm install *)"]).context(home: home.path)
            let longWait = Evidence(.noWaitingPeriod, .user, .observed(false), source: Source(.configuration), target: "npm")
            XCTAssertEqual(Finding(.freshPackage, mixed, facts: facts + [longWait]).state, .normal)
        }
    }

    func testDefaultClaudeKeepsKeyConcernButNotZeroWait() {
        let context = ClaudePolicy().context(home: "/home", version: "2.1.356")
        let key = Evidence(.unprotectedKey, .user, .observed(true), source: Source(.keys))
        let npm = Evidence(.noWaitingPeriod, .user, .observed(true), source: Source(.defaults), target: "npm")
        XCTAssertEqual(Finding(.sshLogin, context, facts: [key]).state, .attention)
        XCTAssertEqual(Finding(.freshPackage, context, facts: [npm]).state, .unknown)
    }

    func testPnpmStrictDefaultsAndOverrides() throws {
        for version in ["11.0.0", "12.1.0"] {
            for (yaml, expected) in [
                ("", SourceStatus.unsupported),
                ("minimumReleaseAgeStrict: false", .unsupported),
                ("minimumReleaseAge: 0\nminimumReleaseAgeStrict: false", .observed(true)),
                ("minimumReleaseAge: 1440\nminimumReleaseAgeStrict: false", .unsupported),
                ("minimumReleaseAgeStrict: true", .observed(false)),
                ("minimumReleaseAge: 1440", .observed(false)),
                ("minimumReleaseAge: 0", .observed(true)),
                ("minimumReleaseAge: 5\nminimumReleaseAgeStrict: maybe", .unsupported)
            ] {
                try fixture { home, files in
                    try manager("pnpm", version, home)
                    if !yaml.isEmpty { try put(yaml, "Library/Preferences/pnpm/config.yaml", home) }
                    let age = try XCTUnwrap(files.packageEvidence(bins: [home.path + "/bin"]).first)
                    XCTAssertEqual(age.status, expected)
                    if expected.unknown { XCTAssertNil(age.source.minutes) }
                    if expected == .observed(true) { XCTAssertEqual(age.source.minutes, 0) }
                    if expected == .observed(false) { XCTAssertEqual(age.source.minutes, 1440) }
                }
            }
        }
    }

    func testNonKeysAndPEMPreamble() throws {
        try fixture { home, files in
            try put("", ".ssh/empty", home)
            try put("backup\nnothing here", ".ssh/backup", home)
            try Data(repeating: 255, count: 2048).write(to: home.appendingPathComponent(".ssh/binary"))
            XCTAssertEqual(files.keyEvidence().status, .observed(false))
            let preface = String(repeating: "x", count: 850) + "\r\nnotes\n"
            try put(preface + "-----BEGIN EC PRIVATE KEY-----\nMHcCAQEE", ".ssh/key", home)
            let found = LocalFiles(home: home.path).keyEvidence()
            XCTAssertEqual(found.status, .observed(true))
            XCTAssertFalse(found.source.partial)
        }
    }

    func testClaudeCommandNamesAndUnknownSubcommands() {
        func status(_ command: String, _ target: String? = nil) -> SourceStatus? {
            let ctx = ClaudePolicy(mode: "manual", allow: ["Bash(\(command))"]).context(home: "/home")
            return fact(ctx, target == nil ? .automaticSSH : .automaticInstall, target)
        }
        for name in ["/usr/bin/ssh", "scp", "sftp", "rsync", "git ls-remote", "/usr/bin/git pull"] {
            XCTAssertEqual(status(name + " *"), .observed(true), name)
        }
        for (name, commands) in [("npm", ["update", "exec"]), ("pnpm", ["up", "dlx", "update"])] {
            for command in commands {
                XCTAssertEqual(status("/opt/bin/\(name) \(command) *", name), .observed(true))
            }
        }
        XCTAssertEqual(status("git custom *"), .unsupported)
        for name in ["npm", "pnpm"] {
            XCTAssertEqual(status("\(name) custom *", name), .unsupported)
            for command in ["run", "view", "test"] {
                XCTAssertEqual(status("\(name) \(command) *", name), .observed(false))
            }
        }
        for command in ["status", "diff", "log"] {
            XCTAssertEqual(status("git \(command) *"), .observed(false))
        }
    }

    func testProfileDoesNotAssumeWorkspaceNetworkDefault() throws {
        for (box, expected) in [("workspace-write", SourceStatus.unsupported), ("read-only", .observed(false)),
                                ("danger-full-access", .observed(true))] {
            let args = ["--profile", "test", "-a", "never", "-s", box]
            let session = try XCTUnwrap(Session.match(.codex, args))
            let ctx = try CodexPolicy().context(session: session)
            for cap in [Capability.permitsConnection, .resolvesNewVersions] { XCTAssertEqual(fact(ctx, cap), expected) }
            if box == "workspace-write" {
                for enabled in [true, false] {
                    let explicit = try XCTUnwrap(Session.match(.codex, args + ["-c", "sandbox_workspace_write.network_access=\(enabled)"]))
                    XCTAssertEqual(fact(try CodexPolicy().context(session: explicit), .permitsConnection), .observed(enabled))
                }
            }
        }
    }

    func testBypassCanUseSSHDespiteGitOrReadRestrictions() {
        for rule in ["Bash(git push --force *)", "Read(~/.ssh/**)", "Read"] {
            let ctx = ClaudePolicy(mode: "bypassPermissions", deny: [rule]).context(home: "/home")
            let item = Finding(.sshLogin, ctx, facts: [Evidence(.unprotectedKey, .user, .observed(true), source: Source(.keys))])
            XCTAssertEqual(item.state, .high)
        }
        let blocked = ClaudePolicy(mode: "bypassPermissions", deny: ["Bash(ssh *)"]).context(home: "/home")
        XCTAssertNotEqual(fact(blocked, .automaticSSH), .observed(true))
    }

    func testLegacyBeforeAndExactRCNames() throws {
        func result(_ name: String, _ rc: String, legacy: Bool = false) throws -> Evidence {
            var value: Evidence?
            try fixture { home, files in
                try manager(name, legacy ? "9.9.0" : name == "npm" ? "11.21.3" : "10.32.1", home)
                try put(rc, name == "npm" ? ".npmrc" : "Library/Preferences/pnpm/rc", home)
                value = files.packageEvidence(bins: [home.path + "/bin"]).first
            }
            return try XCTUnwrap(value)
        }
        XCTAssertEqual(try result("npm", "before=2020-01-01", legacy: true).status, .observed(false))
        XCTAssertEqual(try result("npm", "before=bad", legacy: true).status, .unsupported)
        XCTAssertEqual(try result("pnpm", "", legacy: true).status, .observed(true))
        for value in ["7", "7 # x", "7 ; x", "\"7\"", "'7'"] {
            XCTAssertEqual(try result("npm", "min-release-age=" + value).source.minutes, 10080)
            XCTAssertEqual(try result("pnpm", "minimum-release-age=" + value).source.minutes, 7)
        }
        for key in ["Min-Release-Age", "min_release_age", "minReleaseAge"] {
            XCTAssertEqual(try result("npm", key + "=7").status, .observed(true))
        }
        for key in ["minimumReleaseAge", "Minimum-Release-Age"] {
            XCTAssertEqual(try result("pnpm", key + "=60").status, .observed(true))
        }
    }

    func testVersionManagerOnlyDependsOnOtherConditions() throws {
        for dir in [".nvm", ".volta", ".fnm", ".local/share/fnm", "Library/Application Support/fnm"] {
            try fixture { home, files in
                try FileManager.default.createDirectory(at: home.appendingPathComponent(dir), withIntermediateDirectories: true)
                let managers = files.packageEvidence(bins: [])
                XCTAssertFalse(managers.isEmpty)
                let offline = Finding(.freshPackage, try codexWithUserReviewer(), facts: managers)
                XCTAssertEqual(offline.state, .normal)
                XCTAssertTrue(offline.missing.isEmpty)
                let manual = ClaudePolicy(mode: "manual").context(home: home.path)
                XCTAssertEqual(Finding(.freshPackage, manual, facts: managers).state, .normal)
                let open = ClaudePolicy(mode: "bypassPermissions").context(home: home.path)
                let unresolved = Finding(.freshPackage, open, facts: managers)
                XCTAssertEqual(unresolved.state, .unknown)
                XCTAssertEqual(unresolved.missing, [.noWaitingPeriod])
                let partial = ClaudePolicy(mode: "manual", allow: ["Bash(npm install *)"]).context(home: home.path)
                XCTAssertEqual(Finding(.freshPackage, partial, facts: managers).state, .unknown)
            }
        }
    }

    func testSandboxAutoAllowDefaultByVersion() {
        for (version, enabled, expected) in [("2.1.323", nil, SourceStatus.unsupported),
                                             ("2.1.324", nil, .observed(false)),
                                             ("2.1.356", true, .unsupported),
                                             ("2.1.323", false, .observed(false))] {
            let ctx = ClaudePolicy(mode: "manual", sandbox: true, autoSandbox: enabled).context(home: "/home", version: version)
            for cap in [Capability.automaticCommands, .automaticSSH, .automaticInstall] {
                XCTAssertEqual(fact(ctx, cap, "npm"), expected)
            }
        }
    }

    func testAutoModeResolvesExplicitSSHBeforeClassifier() {
        let explicit = ClaudePolicy(mode: "auto", allow: ["Bash(ssh *)"]).context(home: "/home")
        XCTAssertEqual(fact(explicit, .automaticSSH), .observed(true))
        XCTAssertEqual(fact(explicit, .automaticInstall, "npm"), .classifier)
        let broad = ClaudePolicy(mode: "auto", allow: ["Bash(*)"]).context(home: "/home")
        XCTAssertEqual(fact(broad, .automaticSSH), .classifier)
    }

    func testAutoModeDropsBroadPackageAndExecutionRules() {
        for name in ["npm", "pnpm"] {
            let run = name == "npm" ? "exec" : "dlx"
            for suffix in [" *", "*", ":*", " \(run) *"] {
                let rule = "Bash(\(name)\(suffix))"
                let auto = ClaudePolicy(mode: "auto", allow: [rule]).context(home: "/home")
                XCTAssertEqual(fact(auto, .automaticInstall, name), .classifier, rule)
                let manual = ClaudePolicy(mode: "manual", allow: [rule]).context(home: "/home")
                XCTAssertEqual(fact(manual, .automaticInstall, name), .observed(true), rule)
            }
            for command in ["install", "add", "i", "update", "up"] {
                let rules = ["Bash(\(name) *)", "Bash(\(name) \(command) *)"]
                let ctx = ClaudePolicy(mode: "auto", allow: rules).context(home: "/home")
                XCTAssertEqual(fact(ctx, .automaticInstall, name), .observed(true), command)
            }
        }
    }

    func testLocalCommandsDoNotGrantRemoteOrInstallAccess() {
        let git = ["add", "commit", "checkout", "switch", "branch", "stash", "show", "restore", "merge", "rebase", "tag", "reset"]
        for cmd in git {
            let ctx = ClaudePolicy(mode: "manual", allow: ["Bash(git \(cmd) *)"]).context(home: "/home")
            XCTAssertEqual(fact(ctx, .automaticSSH), .observed(false), cmd)
        }
        for cmd in ["ls", "ci", "outdated", "why"] {
            let ctx = ClaudePolicy(mode: "manual", allow: ["Bash(npm \(cmd) *)", "Bash(pnpm \(cmd) *)"]).context(home: "/home")
            XCTAssertEqual(fact(ctx, .automaticInstall, "npm"), .observed(false), cmd)
            XCTAssertEqual(fact(ctx, .automaticInstall, "pnpm"), .unsupported, cmd)
        }
    }

    func testExplicitSSHIsIndependentOfGitRestrictions() {
        let key = Evidence(.unprotectedKey, .user, .observed(true), source: Source(.keys))
        for mode in ["manual", "auto"] {
            let deny = ["Bash(git push --force *)"]
            for grants in [["Bash(ssh *)"], ["Bash(git push *)", "Bash(/usr/bin/ssh *)"]] {
                let ctx = ClaudePolicy(mode: mode, allow: grants, deny: deny).context(home: "/home")
                XCTAssertEqual(Finding(.sshLogin, ctx, facts: [key]).state, .high)
            }
            let blocked = ClaudePolicy(mode: mode, allow: ["Bash(ssh *)"], deny: ["Bash(ssh *)"]).context(home: "/home")
            XCTAssertNotEqual(Finding(.sshLogin, blocked, facts: [key]).state, .high)
            let git = ClaudePolicy(mode: mode, allow: ["Bash(git ls-remote *)"], deny: ["Bash(scp *)"]).context(home: "/home")
            XCTAssertEqual(Finding(.sshLogin, git, facts: [key]).state, .high)
        }
    }
}
