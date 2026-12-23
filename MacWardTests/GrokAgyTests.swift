import XCTest

final class GrokAgyTests: XCTestCase {
    private var home: URL!
    private var project: String { home.appendingPathComponent("project").path }
    private func files(_ env: [String: String] = [:]) -> LocalFiles {
        LocalFiles(home: home.path, isolated: true, environment: env)
    }

    override func setUpWithError() throws {
        home = URL(fileURLWithPath: "/private/tmp").appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(atPath: project + "/.git", withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: home) }

    private func write(_ path: String, _ value: String) throws {
        let url = home.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(value.utf8).write(to: url)
    }

    private func grok(_ settings: String = "", _ args: [String] = [], env: [String: String] = [:]) throws -> AgentContext {
        try write(".grok/config.toml", settings)
        return AgentContext.load(.grok, files: files(env), session: Session.match(.grok, args, environment: env))
    }

    private func agy(_ settings: String = "{}", _ args: [String] = []) throws -> AgentContext {
        try write(".gemini/antigravity-cli/settings.json", settings)
        return AgentContext.load(.agy, files: files(), session: Session.match(.agy, args))
    }

    private func row(_ ctx: AgentContext, _ risk: Risk = .administrator, _ positive: Bool = true) -> Finding {
        Finding(risk, ctx, facts: [Evidence(risk.requirements.last!, .user, .observed(positive),
                                             source: Source(.sample), target: risk == .freshPackage ? "npm" : nil)])
    }

    private func official(_ binary: String = "grok-1.0.116-macos-aarch64") throws {
        let link = home.appendingPathComponent(".grok/bin/grok")
        try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: link)
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "../downloads/" + binary)
    }

    func testGrokDetectsOfficialLinkOnly() throws {
        try write(".grok/config.toml", "")
        XCTAssertFalse(files().installed(.grok))
        XCTAssertTrue(files().uncheckedTools.contains("Grok Build"))
        try official("grok-1.0.116-darwin-arm64")
        XCTAssertEqual(files().grokVersion(), "1.0.116")
        try official("grok-other")
        XCTAssertFalse(files().installed(.grok))
        try official()
        XCTAssertTrue(files().installed(.grok))
        XCTAssertFalse(files().uncheckedTools.contains("Grok Build"))
        XCTAssertEqual(files().grokVersion(), "1.0.116")
        try official("grok-macos-x86_64")
        XCTAssertTrue(files().installed(.grok))
        XCTAssertNil(files().grokVersion())
        try write(".grok/version.json", #"{"version":"1.0.116"}"#)
        XCTAssertEqual(files().grokVersion(), "1.0.116")
    }

    func testGrokRedirectedHome() throws {
        for name in ["GROK_HOME", "GROK_CONFIG", "GROK_CONFIG_PATH"] {
            XCTAssertEqual(Session.match(.grok, ["--yolo"], environment: [name:"secret"])?.flag, .uncertain)
            XCTAssertEqual(try row(grok("", ["--yolo"], env: [name:"secret"])).state, .unknown)
        }
    }

    func testGrokAlwaysApproveFromFlagAndConfig() throws {
        try official()
        for args in [["--yolo"], ["--always-approve"], ["--permission-mode", "bypassPermissions"],
                     ["--permission-mode=always-approve"]] {
            let ctx = try grok("[ui]\npermission_mode='ask'", args)
            for risk in [Risk.administrator, .sshLogin, .freshPackage] { XCTAssertEqual(row(ctx, risk).state, .high) }
        }
        try write(".grok/managed_config.toml", "[ui]\npermission_mode='ask'")
        for value in ["permission_mode='always-approve'", "permission_mode=\"bypassPermissions\"", "yolo=true", "approval_mode='always-approve'"] {
            XCTAssertEqual(try row(grok("[ui]\n" + value)).state, .high)
        }
        try write("etc/grok/managed_config.toml", "ui.yolo=true")
        try write(".grok/managed_config.toml", "")
        XCTAssertEqual(try row(grok()).state, .high)
        XCTAssertEqual(try row(grok("ui.permission_mode='ask'"), .administrator, false).state, .normal)
    }

    func testGrokLockedBypassIsUnknown() throws {
        for (path, value) in [(".grok", "disable_bypass_permissions_mode=true"), ("etc/grok", "yolo=false")] {
            try write(path + "/requirements.toml", "[ui]\n" + value)
            XCTAssertEqual(try row(grok("", ["--yolo"])).state, .unknown)
            try write(path + "/requirements.toml", "")
        }
    }

    func testGrokInheritsClaudeBypass() throws {
        let grant = #"{"permissions":{"defaultMode":"bypassPermissions"}}"#
        try write(".claude/settings.json", grant)
        let inherited = try grok()
        XCTAssertEqual(row(inherited).state, .high)
        XCTAssertEqual(inherited.evidence.first { $0.capability == .automaticCommands }?.source.path, .claude)
        for args in [["-p", "example"], ["agent"], ["--permission-mode", "ask"]] {
            XCTAssertEqual(try row(grok("", args)).state, .attention)
        }
        XCTAssertNotEqual(try row(grok("claude_compat.imported=true")).state, .high)
        XCTAssertEqual(try row(grok("ui.permission_mode='ask'")).state, .attention)
        try write(".grok/requirements.toml", "ui.disable_bypass_permissions_mode=true")
        XCTAssertEqual(try row(grok()).state, .unknown)
        try write(".grok/requirements.toml", "")
        try write(".claude/settings.json", "{}")
        XCTAssertNotEqual(try row(grok()).state, .high)
        try write(".claude/settings.local.json", grant)
        XCTAssertEqual(try row(grok()).state, .high)
        try write("Library/Application Support/ClaudeCode/managed-settings.json", grant)
        XCTAssertEqual(try row(grok("claude_compat.imported=true")).state, .high)
    }

    func testGrokClaudeRulesAreReviewOnly() throws {
        try write(".claude/settings.json", #"{"permissions":{"allow":["Bash"]}}"#)
        try official()
        XCTAssertEqual(try row(grok("ui.permission_mode='ask'"), .administrator, false).state, .attention)
        XCTAssertEqual(try row(grok("ui.permission_mode='ask'\nclaude_compat.imported=true"), .administrator, false).state, .normal)
    }

    func testGrokDefaultIsClassifier() throws {
        for value in ["", "ui.permission_mode='auto'"] {
            let ctx = try grok(value)
            XCTAssertEqual(row(ctx).state, .attention)
            XCTAssertTrue(ctx.evidence.contains { $0.capability == .automaticCommands && $0.status == .classifier })
        }
    }

    func testGrokAskIsNormalOnlyWithoutRules() throws {
        try official()
        for mode in ["ask", "default"] {
            let base = "[ui]\npermission_mode='\(mode)'"
            for ctx in [try grok(base), try grok("", ["--permission-mode", mode])] {
                for risk in [Risk.administrator, .sshLogin, .freshPackage] {
                    let finding = row(ctx, risk, risk != .administrator)
                    XCTAssertEqual(finding.state, .normal)
                    XCTAssertEqual(finding.evidence.first { $0.capability == risk.requirements.first }?.status, .observed(false))
                }
            }
            XCTAssertEqual(try row(grok(base, ["--allow", "synthetic"]), .administrator, false).state, .attention)
            XCTAssertEqual(try row(grok(base + "\n[permission]\nallow=['x']"), .administrator, false).state, .attention)
            XCTAssertEqual(try row(grok(base + "\n[permission]\nrules=[\n{action='allow',tool='bash'}\n]"), .administrator, false).state, .attention)
        }
    }

    func testGrokLegacyApprovalModeDoesNotConfirmInteractiveAsk() throws {
        try official()
        for mode in ["ask", "default"] {
            let ctx = try grok("[ui]\napproval_mode='\(mode)'")
            for risk in [Risk.administrator, .sshLogin, .freshPackage] {
                XCTAssertEqual(row(ctx, risk, false).state, .unknown)
            }
            XCTAssertEqual(row(ctx, .cloudCredential).state, .attention)
        }
        XCTAssertEqual(try row(grok("[ui]\napproval_mode='always-approve'")).state, .high)
    }

    func testGrokAskScanAndVersionLimits() async throws {
        try write(".grok/config.toml", "ui.permission_mode='ask'")
        for binary in ["grok-macos-aarch64", "grok-1.1.0-macos-aarch64"] {
            try official(binary)
            let ctx = AgentContext.load(.grok, files: files())
            for risk in Risk.allCases { XCTAssertEqual(row(ctx, risk, false).state, .unknown) }
        }
        try official()
        let scan = await AgentScan.scan(files: files())
        let admin = try XCTUnwrap(scan.first { $0.risk == .administrator })
        XCTAssertEqual(admin.state, .normal)
        XCTAssertTrue(admin.missing.isEmpty)
        let ctx = AgentContext.load(.grok, files: files())
        XCTAssertEqual(row(ctx).state, .attention) // An independently confirmed broad sudo rule still matters.
        let failed = Evidence(.passwordlessHighImpactRule, .user, .unreadable, source: Source(.sudo))
        XCTAssertEqual(Finding(.administrator, ctx, facts: [failed]).state, .unknown)
    }

    func testGrokUnverifiedModesStayConservative() throws {
        try official()
        XCTAssertEqual(try row(grok("ui.yolo=false"), .administrator, false).state, .unknown)
        for args in [["--permission-mode", "plan"], ["--permission-mode", "dontAsk"], ["-p", "prompt"], ["agent"]] {
            let ctx = try grok("ui.permission_mode='ask'", args)
            for risk in [Risk.administrator, .sshLogin, .freshPackage] {
                XCTAssertEqual(row(ctx, risk, false).state, .unknown)
            }
            XCTAssertEqual(row(ctx, .cloudCredential).state, .attention)
            XCTAssertEqual(row(ctx, .cloudCredential, false).state, .unknown)
        }
    }

    func testGrokAgentServerIsUnknown() throws {
        for args in [["agent", "stdio"], ["agent", "serve"], ["agent", "headless"]] {
            XCTAssertEqual(try row(grok("ui.yolo=true", args)).state, .unknown)
        }
    }

    func testGrokAgentExplicitApprovalSurvivesServerMode() throws {
        for mode in ["stdio", "serve", "headless"] {
            let args = ["agent", "--always-approve", mode]
            XCTAssertEqual(try row(grok("", args)).state, .high)
            XCTAssertEqual(try row(grok("", ["agent", mode, "--yolo"])).state, .high)
            XCTAssertEqual(try row(grok("", args + ["--sandbox", "strict"])).state, .unknown)
        }
    }

    func testGrokSandboxDisabledIsCLIOnly() throws {
        for args in [["--sandbox", "disabled"], ["--sandbox=disabled"], ["--sandbox", "off"]] {
            XCTAssertEqual(try row(grok("ui.yolo=true\nsandbox.profile='strict'", args)).state, .high)
        }
        XCTAssertEqual(try row(grok("", ["--yolo"], env: ["GROK_SANDBOX":"disabled"])).state, .unknown)
        XCTAssertEqual(try row(grok("ui.yolo=true\nsandbox.profile='disabled'")).state, .unknown)
    }

    func testGrokRuleAliasesAndToolFilter() throws {
        for alias in ["--allowedTools", "--allowed-tools"] {
            XCTAssertEqual(try row(grok("ui.permission_mode='ask'", [alias, "Bash"])).state, .attention)
            XCTAssertEqual(Session.match(.grok, [alias + "=Bash"]), Session.match(.grok, ["--allow", "Bash"]))
        }
        XCTAssertEqual(try row(grok("", ["--yolo", "--disallowedTools=Read(*)"]), .cloudCredential).state, .unknown)
        XCTAssertEqual(Session.match(.grok, ["--disallowedTools", "Read(*)"]), Session.match(.grok, ["--deny", "Read(*)"]))
        XCTAssertNil(Session.match(.grok, ["--disallowed-tools", "Read"]))
    }

    func testGrokOtherModesAndInvalid() throws {
        try official()
        XCTAssertEqual(try row(grok("ui.permission_mode='acceptEdits'")).state, .attention)
        for invalid in ["ui.permission_mode='unknown'", "ui.yolo='true'", "[ui]\nyolo=true\npermission_mode='ask'",
                        "ui.yolo=false\nui.yolo=true", "[ui", "permission.allow=123", "sandbox.profile=1"] {
            XCTAssertEqual(try row(grok(invalid)).state, .unknown)
        }
        XCTAssertEqual(try row(grok("x=\"\"\"\nui.yolo=true\n\"\"\"\nui.permission_mode='ask'"), .administrator, false).state, .normal)
    }

    func testGrokOtherClaudeModesReview() throws {
        for mode in ["auto", "acceptEdits", "dontAsk"] {
            try write(".claude/settings.json", "{\"permissions\":{\"defaultMode\":\"\(mode)\"}}")
            XCTAssertEqual(try row(grok()).state, .attention)
        }
    }

    func testGrokBypassCanExposePlaintextKeys() throws {
        try official()
        for ctx in [try grok("ui.yolo=true"), try grok("", ["--always-approve"])] {
            XCTAssertEqual(row(ctx, .cloudCredential).state, .high)
            XCTAssertEqual(row(ctx, .cloudCredential, false).state, .normal)
        }
        XCTAssertEqual(try row(grok("ui.yolo=true\npermission.deny=['Read(*)']"), .cloudCredential).state, .unknown)
        XCTAssertEqual(try row(grok("ui.yolo=true\nsandbox.profile='strict'"), .cloudCredential).state, .unknown)
        XCTAssertEqual(try row(grok("ui.permission_mode='plan'"), .cloudCredential).state, .attention)
    }

    func testGrokReadsOutsideProject() throws {
        try official()
        for mode in ["ask", "default", "auto"] {
            let base = "ui.permission_mode='\(mode)'"
            let ctx = try grok(base)
            let cloud = row(ctx, .cloudCredential)
            XCTAssertEqual(cloud.state, .high)
            XCTAssertTrue(cloud.evidence.allSatisfy { $0.status == .observed(true) })
            XCTAssertEqual(row(ctx, .cloudCredential, false).state, .normal)
            for restriction in ["permission.deny=['Read(*)']", "permission.ask=['Read(*)']", "sandbox.profile='strict'"] {
                XCTAssertEqual(try row(grok(base + "\n" + restriction), .cloudCredential).state, .unknown)
            }
        }
    }

    func testGrokSandboxedBypass() throws {
        for ctx in [try grok("ui.yolo=true\nsandbox.profile='strict'"), try grok("", ["--yolo", "--sandbox", "workspace"]),
                    try grok("", ["--yolo"], env: ["GROK_SANDBOX":"read-only"])] {
            for risk in Risk.allCases { XCTAssertEqual(row(ctx, risk).state, .unknown) }
        }
    }

    func testGrokProjectRulesNeverLower() throws {
        try write("project/.grok/config.toml", "ui.yolo=true\npermission.allow=['Bash']")
        func check() throws -> CheckState {
            let review = ProjectReview(project, base: files(), agents: [.grok], installers: [])
            XCTAssertTrue(review.notices.contains(.trust(.grok)))
            return row(try XCTUnwrap(review.contexts.first)).state
        }
        try write(".grok/config.toml", "ui.permission_mode='ask'")
        XCTAssertEqual(try check(), .attention)
        try write(".grok/config.toml", "ui.yolo=true")
        XCTAssertEqual(try check(), .high)
        try write(".grok/config.toml", "ui.permission_mode='ask'")
        try write("project/.grok/config.toml", "permission.deny=['Read(*)']")
        let review = ProjectReview(project, base: files(), agents: [.grok], installers: [])
        XCTAssertEqual(row(try XCTUnwrap(review.contexts.first), .cloudCredential).state, .high)
        try write("project/.grok/config.toml", "")
        try write("project/.claude/settings.json", #"{"permissions":{"defaultMode":"bypassPermissions"}}"#)
        XCTAssertEqual(try check(), .attention)
    }

    func testGrokRememberedGrants() throws {
        try official()
        let encoded = project.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!
        try write(".grok/config.toml", "ui.permission_mode='ask'")
        try write(".grok/sessions/\(encoded)/permission_client.toml", "not TOML")
        let review = ProjectReview(project, base: files(), agents: [.grok], installers: [])
        XCTAssertEqual(row(try XCTUnwrap(review.contexts.first), .administrator, false).state, .attention)
        XCTAssertEqual(row(AgentContext.load(.grok, files: files()), .administrator, false).state, .attention)
    }

    func testGrokListsGrantsWithoutReadingSessionFiles() throws {
        try official()
        let ask = "ui.permission_mode='ask'"
        let folder = ".grok/sessions/synthetic-repo/"
        XCTAssertEqual(try row(grok(ask), .administrator, false).state, .normal)
        try write(folder + "session.json", "synthetic")
        XCTAssertEqual(try row(grok(ask), .administrator, false).state, .normal)
        try write(".grok/sessions/another/session.json", "")
        try write(folder + "permission.toml", "synthetic")
        let local = files()
        for session in [nil, Session.match(.grok, ["--permission-mode", "ask"])] {
            let ctx = AgentContext.load(.grok, files: local, session: session)
            let finding = row(ctx, .administrator, false)
            XCTAssertEqual(finding.state, .attention)
            XCTAssertEqual(finding.review, .rules)
            XCTAssertEqual(finding.evidence.first { $0.capability == .automaticCommands }?.source.path, .grokGrants)
            XCTAssertFalse(String(describing: finding).contains("synthetic-repo"))
        }
        // In-place content changes must not invalidate a directory-only scan.
        for name in ["session.json", "permission.toml"] {
            let handle = try FileHandle(forWritingTo: home.appendingPathComponent(folder + name))
            try handle.write(contentsOf: Data("changed".utf8))
            try handle.close()
        }
        XCTAssertTrue(local.unchanged())
        let review = ProjectReview(project, base: files(), agents: [.grok], installers: [])
        XCTAssertEqual(row(try XCTUnwrap(review.contexts.first), .administrator, false).state, .normal)
    }

    func testGrokUnreadableSessionDirectory() throws {
        try official()
        let ask = "ui.permission_mode='ask'"
        let dir = home.appendingPathComponent(".grok/sessions/0")
        try write(".grok/sessions/0/session.json", "")
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: dir.path)
        XCTAssertEqual(try row(grok(ask), .administrator, false).state, .unknown)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
    }

    func testGrokSessionDirectoryLimitAndFirstGrant() throws {
        try official()
        let root = home.appendingPathComponent(".grok/sessions")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        func addDirectories(_ range: Range<Int>) throws {
            for n in range {
                try FileManager.default.createDirectory(at: root.appendingPathComponent(String(n)), withIntermediateDirectories: false)
            }
        }

        try addDirectories(0..<65)
        XCTAssertEqual(try row(grok("ui.permission_mode='ask'"), .administrator, false).state, .normal)

        try addDirectories(65..<4096)
        try write(".grok/sessions/0/permission.toml", "")
        let local = files()
        XCTAssertEqual(row(AgentContext.load(.grok, files: local), .administrator, false).state, .attention)
        try write(".grok/sessions/1/session.json", "")
        XCTAssertTrue(local.unchanged()) // The scan stopped at the first grant.
        try FileManager.default.removeItem(at: root.appendingPathComponent("0/permission.toml"))
        XCTAssertFalse(local.unchanged())

        try addDirectories(4096..<4097)
        XCTAssertEqual(row(AgentContext.load(.grok, files: files()), .administrator, false).state, .unknown)
    }

    func testGrokOtherProjectGrantsDoNotMakeThisProjectWider() async throws {
        try official()
        try write(".grok/sessions/other/permission_client.toml", "")
        let scan = await AgentScan.review(files: files(), folders: [project])
        XCTAssertTrue(scan.rows.contains { $0.scope == .user && $0.review == .rules })
        XCTAssertFalse(scan.rows.contains { $0.difference == .wider })
    }

    func testTerminalSessionsKeepSeparateRemindersWithoutArguments() async throws {
        try official()
        let secret = "synthetic-argument"
        let g = try XCTUnwrap(Session.match(.grok, ["--allow", secret, "--yolo"]))
        let a = try XCTUnwrap(Session.match(.agy, ["--add-dir", secret, "--dangerously-skip-permissions"]))
        let scan = await AgentScan.review(files: files(), folders: [], running: [
            .grok: [g.key: (g, [])], .agy: [a.key: (a, [])]
        ])
        XCTAssertEqual(Set(scan.rows.map(\.agent)), [.grok, .agy])
        let sessions = scan.rows.filter { $0.scope != .user && $0.risk == .administrator }
        XCTAssertEqual(sessions.count, 2)
        let reminders = sessions.compactMap { Tool.real($0).reminder }
        XCTAssertEqual(Set(reminders.map(\.subject)).count, 2)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(reminders), as: UTF8.self).contains(secret))
        XCTAssertTrue(scan.rows.allSatisfy { $0.fixes.isEmpty })
    }

    func testGrokClaudeTopLevelModeAndPrecedence() throws {
        try write(".claude/settings.json", #"{"defaultMode":"bypassPermissions"}"#)
        XCTAssertEqual(try row(grok()).state, .high)
        try write(".claude/settings.json", #"{"defaultMode":"bypassPermissions","permissions":{"defaultMode":"plan"}}"#)
        XCTAssertEqual(try row(grok()).state, .attention)
    }

    func testGrokReadRulesAndSandboxPrecedence() throws {
        XCTAssertEqual(try row(grok("", ["--deny", "Read(*)"]), .cloudCredential).state, .unknown)
        XCTAssertEqual(try row(grok("", ["--deny", "Bash(*)"]), .cloudCredential).state, .high)
        XCTAssertEqual(try row(grok("permission.rules=[{ action='allow', tool='read' }]"), .cloudCredential).state, .high)
        XCTAssertEqual(try row(grok("permission.rules=[{ action='deny', tool='read' }]"), .cloudCredential).state, .unknown)
        XCTAssertEqual(try row(grok("ui.yolo=true\nsandbox.profile='strict'", ["--sandbox=off"])).state, .high)
    }

    func testAgySettingsAloneStayVisibleUntilRunning() async throws {
        try write(".gemini/antigravity-cli/settings.json", "{}")
        let idle = await AgentScan.review(files: files(), folders: [])
        XCTAssertEqual(idle.uncheckedTools, [Agent.agy.rawValue])
        XCTAssertTrue(idle.rows.isEmpty)
        let running = await AgentScan.review(files: files(), folders: [], running: [.agy: [:]])
        XCTAssertTrue(running.uncheckedTools.isEmpty)
        XCTAssertEqual(Set(running.rows.map(\.agent)), [.agy])
    }

    func testAgyDetectedSeparatelyFromApp() async throws {
        try write(".gemini/antigravity-cli/settings.json", "{}")
        XCTAssertFalse(files().installed(.agy))
        try write(".local/bin/agy", "fixture")
        try write("Applications/Antigravity.app", "fixture")
        let result = await AgentScan.review(files: files(), folders: [])
        XCTAssertEqual(Set(result.rows.map(\.agent)), [.agy])
        XCTAssertEqual(result.uncheckedTools, ["Antigravity App"])
    }

    func testAgyUnknownVersionBlocksNormal() throws {
        for risk in Risk.allCases {
            XCTAssertEqual(try row(agy(#"{"toolPermission":"always-proceed"}"#), risk, false).state,
                           risk == .administrator ? .attention : .unknown)
        }
    }

    func testAgyAlwaysProceed() throws {
        for ctx in [try agy(#"{"toolPermission":"always-proceed"}"#), try agy("{}", ["--dangerously-skip-permissions"])] {
            for risk in Risk.allCases { XCTAssertEqual(row(ctx, risk).state, .high) }
        }
    }

    func testAgyStrict() throws {
        let ctx = try agy(#"{"toolPermission":"strict","agentMode":"auto"}"#)
        for risk in Risk.allCases { XCTAssertEqual(row(ctx, risk).state, .unknown) }
    }

    func testAgyAskingModesBlameTheMissingVersion() throws {
        for data in [#"{"agentMode":""}"#, #"{"agentMode":"","toolPermission":"strict"}"#] {
            let ctx = try agy(data)
            for risk in Risk.allCases {
                let item = row(ctx, risk, false)
                XCTAssertEqual(item.state, .unknown)
                XCTAssertEqual(item.limitation, risk == .cloudCredential ? .unverified : .missingVersion)
            }
        }
        for data in [#"{"agentMode":"plan"}"#, #"{"agentMode":"","permissions":{"allow":["fixture"]},"toolPermission":"strict"}"#] {
            XCTAssertEqual(try row(agy(data), .sshLogin, false).limitation, .unverified)
        }
    }

    func testAgySandboxProceed() throws {
        let ctx = try agy(#"{"toolPermission":"proceed-in-sandbox"}"#)
        for risk in Risk.allCases { XCTAssertEqual(row(ctx, risk).state, .unknown) }
    }

    func testAgyModesMatrix() throws {
        for mode in ["", "default", "plan", "auto", "accept-edits", "other"] {
            let ctx = try agy("{\"agentMode\":\"\(mode)\"}")
            // An empty mode asks first, but a confirmed broad sudo rule still matters.
            XCTAssertEqual(row(ctx).state, ["", "auto", "accept-edits"].contains(mode) ? .attention : .unknown)
        }
        XCTAssertEqual(RuleReview.agy, "1.6.3")
        for ctx in [try agy(#"{"agentMode":"auto"}"#), try agy("{}", ["--mode", "auto"]),
                    try agy(#"{"agentMode":"plan"}"#, ["--mode=auto"])] {
            XCTAssertEqual(row(ctx, .cloudCredential).state, .high)
            XCTAssertEqual(row(ctx, .cloudCredential, false).state, .unknown)
        }
        let base = try agy()
        XCTAssertTrue(base.evidence.contains { $0.status == .classifier && $0.source.kind == .defaults })
        XCTAssertEqual(row(base, .cloudCredential).state, .attention)
        XCTAssertEqual(row(base, .cloudCredential, false).state, .unknown)
    }

    func testAgyAllowRules() throws {
        XCTAssertEqual(try row(agy(#"{"permissions":{"allow":["fixture"]},"agentMode":"plan"}"#)).state, .attention)
        for data in ["{", #"{"toolPermission":false}"#, #"{"permissions":{"allow":"x"}}"#, #"{"allowNonWorkspaceAccess":1}"#] {
            XCTAssertEqual(try row(agy(data)).state, .unknown)
        }
    }

    func testAgyNonWorkspaceAccess() throws {
        for ctx in [try agy(#"{"agentMode":"auto","allowNonWorkspaceAccess":true}"#),
                    try agy("{}", ["--mode", "auto", "--add-dir", "synthetic"])] {
            XCTAssertEqual(row(ctx, .cloudCredential).state, .high)
            XCTAssertEqual(row(ctx, .cloudCredential, false).state, .attention)
        }
        XCTAssertEqual(try row(agy(#"{"allowNonWorkspaceAccess":true}"#), .cloudCredential).state, .attention)
    }

    func testAgySessionFlags() throws {
        XCTAssertEqual(try row(agy(#"{"agentMode":"auto"}"#, ["--mode", "plan"])).state, .unknown)
        XCTAssertEqual(try row(agy(#"{"agentMode":"plan"}"#, ["--mode=auto"])).state, .attention)
        for flag in ["--settings", "--remote-agent", "--server"] {
            XCTAssertEqual(try row(agy("{}", [flag, "synthetic", "--dangerously-skip-permissions"])).state, .unknown)
        }
        XCTAssertEqual(try row(agy("{}", ["--add-dir=synthetic"]), .cloudCredential).state, .attention)
        XCTAssertNil(Session.match(.agy, ["--sandbox"]))
    }
}
