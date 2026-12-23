import XCTest

func codexWithUserReviewer() throws -> AgentContext {
    var policy = CodexPolicy()
    try policy.apply(Data("approvals_reviewer='user'".utf8), .codex)
    return try policy.context()
}

final class AgentTests: XCTestCase {
    private func fixture(_ test: (URL, LocalFiles) throws -> Void) throws {
        let fm = FileManager.default
        let dir = URL(fileURLWithPath: "/private/tmp").appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: dir) }
        try test(dir, LocalFiles(home: dir.path))
    }

    func testOnlySameCredentialCanCompleteCombination() throws {
        var policy = ClaudePolicy()
        try policy.apply(["permissions": ["allow": ["Read(~/.aws/**)"], "deny": ["Read(~/.config/gcloud/**)"]]], .claude)
        let ctx = policy.context(home: "/Users/sample")
        func check(_ aws: Bool) -> Finding {
            Finding(.cloudCredential, ctx, facts: [
                Evidence(.plaintextCloudSecret, .user, .observed(aws), source: Source(.aws, .aws), target: Source.Path.aws.rawValue),
                Evidence(.plaintextCloudSecret, .user, .observed(!aws), source: Source(.gcloud, .gcloud), target: Source.Path.gcloud.rawValue)
            ])
        }
        XCTAssertEqual(check(true).state, .high)
        XCTAssertEqual(check(false).state, .attention)
        XCTAssertFalse(check(false).assessments.contains { $0.state == .high })
    }

    func testClaudeManagedRulesAndDefaults() throws {
        var policy = ClaudePolicy()
        let defaults = policy.context(home: "/Users/sample")
        XCTAssertEqual(defaults.evidence.first?.source.kind, .defaults)
        XCTAssertTrue(defaults.evidence.first!.status.unknown)
        try policy.apply(["permissions": ["defaultMode": "bypassPermissions"]], .claude)
        try policy.apply(["permissions": ["defaultMode": "default"]], .claudeManaged)
        let effective = policy.context(home: "/Users/sample").evidence.filter { $0.capability == .automaticCommands }
        XCTAssertEqual(effective.count, 1)
        XCTAssertEqual(effective.first?.status, .observed(false))
        XCTAssertEqual(effective.first?.source.kind, .managed)
        try policy.apply(["permissions": ["ask": ["Bash", "Read(~/.aws/**)"]]], .claudeFragments)
        let running = policy.context(home: "/Users/sample", session: Session(agent: .claude, flag: .bypass))
        XCTAssertEqual(running.evidence.first?.status, .observed(false))
        XCTAssertEqual(running.evidence.first { $0.capability == .coversCredentialFile && $0.target == Source.Path.aws.rawValue }?.status, .observed(false))
        XCTAssertEqual(running.evidence.first { $0.target == Source.Path.gcloud.rawValue }?.status, .observed(true))
        XCTAssertThrowsError(try policy.apply(["permissions": ["deny": 42]], .claude))
    }

    func testClaudeSandboxAndOutsideWorkingDirectory() throws {
        var policy = ClaudePolicy()
        try policy.apply(["permissions": ["defaultMode": "manual"], "sandbox": ["enabled": true, "autoAllowBashIfSandboxed": true]], .claude)
        let context = policy.context(home: "/Users/sample", inside: [.aws])
        XCTAssertTrue(context.evidence.first!.status.unknown)
        XCTAssertTrue(context.evidence.first { $0.capability == .permitsAdminTool }!.status.unknown)
        XCTAssertEqual(context.evidence.first { $0.target == Source.Path.aws.rawValue }?.status, .observed(true))
        XCTAssertEqual(context.evidence.first { $0.target == Source.Path.gcloud.rawValue }?.status, .observed(false))
        try policy.apply(["permissions": ["blockReadsOutsideWorkingDirectories": true]], .claudeManaged)
        let session = Session(agent: .claude, flag: .bypass)
        let restricted = policy.context(home: "/Users/sample", session: session)
        XCTAssertEqual(restricted.evidence.last?.status, .observed(false))
    }

    func testCodexManagedPrecedenceAndRequirements() throws {
        var policy = CodexPolicy()
        try policy.apply(Data("approval_policy = 'never'\nsandbox_mode = 'danger-full-access'".utf8), .codex)
        XCTAssertEqual(try policy.context().evidence.first?.status, .observed(true))
        try policy.apply(Data("sandbox_mode = \"read-only\" # lock".utf8), .codexManaged)
        let conflict = try policy.context(session: Session(agent: .codex, flag: .bypass))
        XCTAssertTrue(conflict.evidence.first!.status.unknown)
        let sandboxed = try policy.context()
        XCTAssertEqual(sandboxed.evidence.first?.status, .observed(false))
        XCTAssertEqual(sandboxed.evidence.first { $0.target == Source.Path.aws.rawValue }?.status, .observed(true))
        XCTAssertEqual(sandboxed.evidence.last?.status, .observed(true))
        try policy.apply(Data("allowed_sandbox_modes = ['workspace-write']".utf8), .requirements, requirements: true)
        XCTAssertThrowsError(try policy.context())
    }

    func testCodexUnsupportedSyntaxCannotFallThroughToDefaults() throws {
        for text in ["x = {sandbox_mode = 'read-only'}", "approval_policy = { granular = {} }",
                     "sandbox_mode = '''read-only'''", "sandbox_mode = [\n'hi'\n]", "sandbox_mode = 'a'\nsandbox_mode = 'b'",
                     "default_permissions = 'custom'", "approval_policy = 'untrusted'", "profile = 'work'"] {
            var policy = CodexPolicy()
            XCTAssertThrowsError(try { try policy.apply(Data(text.utf8), .codex); _ = try policy.context() }())
        }
        var policy = CodexPolicy()
        try policy.apply(Data("[profiles.other]\nsandbox_mode = 'danger-full-access'".utf8), .codex)
        XCTAssertEqual(try policy.context().evidence.first?.source.kind, .defaults)
        XCTAssertEqual(try policy.context(session: Session(agent: .codex, flag: .never)).evidence.first?.status, .observed(false))
    }

    func testSessionFlagsAreNotPromptSubstrings() {
        XCTAssertNotEqual(Session.match(.claude, ["--allow-dangerously-skip-permissions"])?.flag, .bypass)
        XCTAssertNotEqual(Session.match(.claude, ["-p", "say --dangerously-skip-permissions"])?.flag, .bypass)
        XCTAssertNil(Session.match(.claude, ["say --dangerously-skip-permissions"]))
        XCTAssertEqual(Session.match(.codex, ["exec", "--yolo"])?.flag, .bypass)
        XCTAssertNil(Session.match(.codex, ["--", "--yolo"]))
        XCTAssertNil(Session.match(.codex, ["explain --yolo"]))
        XCTAssertNil(Session.match(.codex, ["--dangerously-skip-permissions"]))
        XCTAssertEqual(Session.match(.claude, ["--permission-mode", "bypassPermissions"])?.flag, .bypass)
        XCTAssertEqual(Session.match(.claude, ["--dangerously-skip-permissions"])?.flag, .bypass)
        XCTAssertEqual(Session.match(.codex, ["--dangerously-bypass-approvals-and-sandbox"])?.flag, .bypass)
        XCTAssertEqual(Session.match(.codex, ["-a", "never", "--sandbox=danger-full-access"])?.flag, .fullAndNever)
        XCTAssertEqual(Session.match(.codex, ["--sandbox", "danger-full-access"])?.flag, .fullAccess)
    }

    func testSudoRequiresUnrestrictedRootRule() {
        for command in ["ALL", "/bin/zsh", "/usr/bin/python3"] {
            let line = "    (ALL : ALL) NOPASSWD: " + command
            XCTAssertEqual(SudoRule.parse(exit: 0, output: line), .observed(true))
            XCTAssertEqual(SudoRule.parse(exit: 1, output: line), .unreadable)
        }
        for line in ["(root) NOPASSWD: /bin/zsh -c fixed", "(daemon) NOPASSWD: ALL",
                     "(root) NOPASSWD: /usr/bin/true", "(ALL) NOPASSWD: ALL, !/bin/sh"] {
            XCTAssertEqual(SudoRule.parse(exit: 0, output: line), .limitedRule)
        }
        XCTAssertEqual(SudoRule.parse(exit: 0, output: "(ALL) ALL"), .observed(false))
        XCTAssertEqual(SudoRule.parse(exit: 0, output: "unrecognized"), .unsupported)
    }

    func testFileBoundsSymlinksAndChanges() throws {
        try fixture { root, files in
            let url = root.appendingPathComponent("test")
            XCTAssertNil(try files.data(url.path))
            try Data(repeating: 1, count: LocalFiles.limit).write(to: url)
            XCTAssertFalse(files.unchanged())
            XCTAssertEqual(try files.data(url.path)?.count, LocalFiles.limit)
            let fresh = LocalFiles(home: root.path)
            _ = try fresh.data(url.path)
            XCTAssertTrue(fresh.unchanged())
            try Data(repeating: 1, count: LocalFiles.limit + 1).write(to: url)
            XCTAssertThrowsError(try files.data(url.path))
            XCTAssertThrowsError(try files.data(root.path))
            let link = root.appendingPathComponent("link")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root)
            XCTAssertThrowsError(try files.data(link.appendingPathComponent("any").path))
            for path in ["Desktop", "Downloads", "Documents", "Library/Mobile Documents", "Library/CloudStorage", "Volumes"] {
                XCTAssertFalse(files.allowed(root.path + "/" + path + "/file"))
            }
        }
    }

    func testSyntheticSecretsNeverLeaveParsing() throws {
        try fixture { dir, files in
            let secret = UUID().uuidString.replacingOccurrences(of: "-", with: "") + "12345678"
            let aws = files.resolve(.aws), cloud = files.resolve(.gcloud)
            for path in [aws, cloud] {
                try FileManager.default.createDirectory(at: URL(fileURLWithPath: path).deletingLastPathComponent(),
                                                        withIntermediateDirectories: true)
            }
            try Data("[default]\naws_secret_access_key=\(secret)".utf8).write(to: URL(fileURLWithPath: aws))
            try Data("{\n\"refresh_token\":\"1//\(secret)\"}".utf8).write(to: URL(fileURLWithPath: cloud))
            let facts = AgentContext.targets.flatMap { Credentials.read($0, files: files) }
            XCTAssertEqual(facts.map(\.source.line), [2, 2])
            XCTAssertEqual(facts.map(\.status), [.observed(true), .observed(true)])
            let session = try XCTUnwrap(Session.match(.codex, ["--yolo", secret]))
            let finding = Finding(.cloudCredential, try CodexPolicy().context(session: session), facts: facts)
            XCTAssertEqual(finding.state, .high)
            let tool = Tool.real(finding)
            try Data("{\(secret)".utf8).write(to: URL(fileURLWithPath: cloud))
            let failure = Credentials.read(.gcloud, files: files)
            XCTAssertTrue(failure.first!.status.unknown)
            var parser = CodexPolicy()
            let bad = Data("sandbox_mode = \(secret)".utf8)
            XCTAssertThrowsError(try parser.apply(bad, .codex)) { error in
                XCTAssertFalse(String(reflecting: error).contains(secret))
            }
            for output in [facts, session, finding, finding.assessments, tool, tool.title, tool.summary,
                           tool.impact, tool.sources, failure, SystemItem.samples] as [Any] {
                XCTAssertFalse(String(reflecting: output).contains(secret))
                XCTAssertFalse(String(describing: output).contains(secret))
            }
        }
    }

    func testMissingAndPlaceholderCredentials() throws {
        try fixture { dir, files in
            XCTAssertEqual(Credentials.read(.aws, files: files).first?.status, .observed(false))
            try FileManager.default.createDirectory(at: dir.appendingPathComponent(".aws"), withIntermediateDirectories: true)
            for value in ["", "EXAMPLE", "$AWS_SECRET_ACCESS_KEY", "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx",
                          "YOUR_SECRET_ACCESS_KEY", "placeholder"] {
                let config = "aws_secret_access_key=\(value)\ncredential_process = /never/execute\naws_access_key_id = ABC123"
                try Data(config.utf8).write(to: URL(fileURLWithPath: files.resolve(.aws)))
                XCTAssertEqual(Credentials.read(.aws, files: files).first?.status, .observed(false))
            }
        }
    }

    func testSkippedSudoAfterCommandExclusionIsToolIndependent() {
        for agent in [Agent.claude, .codex, .gemini, .grok] {
            var context = AgentContext(agent: agent, session: nil)
            context.add(.automaticCommands, false, Source(.configuration))
            context.add(.permitsAdminTool, true, Source(.defaults))
            func assess(_ rules: SourceStatus...) -> Finding {
                Finding(.administrator, context, facts: rules.map {
                    Evidence(.passwordlessHighImpactRule, .user, $0, source: Source(.sudo))
                })
            }

            for row in [assess(.skipped), assess(.limitedRule), assess(.skipped, .limitedRule)] {
                XCTAssertEqual(row.state, .normal, agent.rawValue)
                XCTAssertTrue(row.missing.isEmpty)
            }
            for row in [assess(), assess(.unreadable), assess(.changed), assess(.skipped, .unreadable)] {
                XCTAssertEqual(row.state, .unknown, agent.rawValue)
                XCTAssertEqual(row.missing, [.passwordlessHighImpactRule])
            }
            XCTAssertEqual(assess(.observed(true)).state, .attention, agent.rawValue)
        }
    }

    func testSkippedSudoDoesNotClearPiOrAutomaticReview() throws {
        try fixture { root, _ in
            let files = LocalFiles(home: root.path, isolated: true)
            let skipped = Evidence(.passwordlessHighImpactRule, .user, .skipped, source: Source(.sudo))
            let automatic = ClaudePolicy(mode: "auto").context(home: root.path, version: RuleReview.claude)
            for ctx in [automatic, try CodexPolicy().context(), AgentContext.load(.pi, files: files)] {
                let row = Finding(.administrator, ctx, facts: [skipped])
                XCTAssertEqual(row.state, ctx.agent == .pi ? .attention : .unknown)
                XCTAssertTrue(row.missing.contains(.passwordlessHighImpactRule))
            }
        }
    }

    func testSandboxExcludesLimitedRuleButKeepsBroadOrUnreadableRules() throws {
        let sandbox = try codexWithUserReviewer()
        func assess(_ status: SourceStatus) -> Finding {
            Finding(.administrator, sandbox, facts: [
                Evidence(.passwordlessHighImpactRule, .user, status, source: Source(.sudo))
            ])
        }

        let limited = assess(.limitedRule)
        XCTAssertEqual(limited.state, .normal)
        XCTAssertTrue(limited.missing.isEmpty)
        XCTAssertEqual(limited.assessments.first?.conclusion, .ruledOut)
        XCTAssertTrue(limited.evidence.contains { $0.status == .limitedRule })
        for command in ["ALL", "/bin/zsh"] {
            let broad = assess(SudoRule.parse(exit: 0, output: "(root) NOPASSWD: " + command))
            XCTAssertEqual(broad.state, .attention)
            XCTAssertEqual(broad.concerns, [.passwordlessHighImpactRule])
        }
        XCTAssertEqual(assess(.unreadable).state, .unknown)
        XCTAssertEqual(assess(.unreadable).missing, [.passwordlessHighImpactRule])
    }

    func testRestrictedAndUnreadableRulesHaveDifferentSummaries() {
        let policy = ClaudePolicy(mode: "bypassPermissions")
        let running = Session(agent: .claude, flag: .bypass)
        func summary(_ session: Session?, _ rule: SourceStatus) -> Tool {
            let ctx = policy.context(home: "/home", session: session)
            let fact = Evidence(.passwordlessHighImpactRule, .user, rule, source: Source(.sudo))
            return Tool.real(Finding(.administrator, ctx, facts: [fact]))
        }
        XCTAssertNotEqual(summary(running, .limitedRule).summary, summary(running, .unreadable).summary)
        XCTAssertNotEqual(summary(running, .limitedRule).summary, summary(nil, .limitedRule).summary)
    }

    func testAdministratorNeedsAllThreeFacts() throws {
        var policy = ClaudePolicy()
        try policy.apply(["permissions": ["allow": ["Bash"]]], .claude)
        func assess(_ status: SourceStatus) -> Finding {
            Finding(.administrator, policy.context(home: "/Users/test"),
                    facts: [Evidence(.passwordlessHighImpactRule, .user, status, source: Source(.sudo))])
        }
        XCTAssertEqual(assess(.observed(true)).state, .high)
        XCTAssertEqual(assess(.limitedRule).state, .attention)
        XCTAssertEqual(assess(.limitedRule).missing, [.passwordlessHighImpactRule])
        try policy.apply(["sandbox": ["enabled": true]], .claudeManaged)
        XCTAssertEqual(assess(.observed(true)).missing, [.permitsAdminTool])
        XCTAssertNotEqual(assess(.observed(true)).state, .high)
    }

    func testGrantAndTargetExclusionAreSeparate() throws {
        var policy = ClaudePolicy()
        try policy.apply(["permissions": ["allow": ["Read"], "deny": ["Read(~/.aws/**)"]]], .claude)
        let aws = policy.context(home: "/Users/test").evidence.filter { $0.target == Source.Path.aws.rawValue }
        XCTAssertEqual(aws.map(\.status), [.observed(true), .observed(false)])
    }

    func testBlockedCredentialSourceStaysUnknown() throws {
        try fixture { root, files in
            let hidden = root.appendingPathComponent("Documents")
            try FileManager.default.createSymbolicLink(at: root.appendingPathComponent(".aws"), withDestinationURL: hidden)
            XCTAssertEqual(Credentials.read(.aws, files: files).first?.status, .unreadable)
        }
    }

    func testClaudeDefaultVersionThreshold() {
        let policy = ClaudePolicy()
        for version in ["2.1.283", "2.1.356", "2.1.1000", "2.10.0", "3.0.0"] {
            let context = policy.context(home: "/Users/test", version: version)
            XCTAssertTrue(context.usesAuto)
            XCTAssertEqual(context.evidence.first?.status, .classifier)
            XCTAssertEqual(context.evidence.first?.source.kind, .defaults)
            XCTAssertTrue(context.evidence.suffix(4).allSatisfy { $0.status == .observed(true) })
        }
        for version in [nil, "2.1.9", "2.1.282", "1.99.999", "2.x.356", "2.1.356-preview"] {
            let context = policy.context(home: "/Users/test", version: version)
            XCTAssertFalse(context.usesAuto)
            XCTAssertTrue(context.evidence.first!.status.unknown)
            XCTAssertTrue(context.evidence.suffix(4).allSatisfy { $0.status.unknown })
        }
    }

    func testClaudeVersionLineAcrossAllScopes() throws {
        for (version, expected) in [("2.1.357", CheckState.normal), ("2.1.999", .normal),
                                    ("2.2.0", .unknown), ("3.0.1", .unknown), (nil, .normal)] {
            try fixture { root, _ in
                let home = root.path
                let fm = FileManager.default
                if let version {
                    try fm.createDirectory(atPath: home + "/.local/bin", withIntermediateDirectories: true)
                    try fm.createSymbolicLink(atPath: home + "/.local/bin/claude", withDestinationPath: "../versions/\(version)")
                }
                try fm.createDirectory(atPath: home + "/.claude", withIntermediateDirectories: true)
                let json = #"{"permissions":{"defaultMode":"bypassPermissions"}}"#
                try Data(json.utf8).write(to: root.appendingPathComponent(".claude/settings.json"))
                let files = LocalFiles(home: home, isolated: true)
                let session = Session(agent: .claude, flag: .bypass)
                let folder = home + "/project"
                try fm.createDirectory(atPath: folder, withIntermediateDirectories: true)
                let project = ProjectReview(folder, base: files, agents: [.claude], installers: [])
                let contexts = [AgentContext.load(.claude, files: files),
                                AgentContext.load(.claude, files: files, session: session),
                                try XCTUnwrap(project.contexts.first)]
                for context in contexts {
                    for present in [false, true] {
                        let key = Evidence(.plaintextCloudSecret, .user, .observed(present), source: Source(.aws))
                        let result = Finding(.cloudCredential, context, facts: [key])
                        XCTAssertEqual(result.state, present ? .high : expected)
                    }
                    let partial = Evidence(.passwordlessHighImpactRule, .user, .unreadable, source: Source(.sudo))
                    XCTAssertEqual(Finding(.administrator, context, facts: [partial]).state, .attention)
                }
            }
        }
    }

    func testVersionLimitOnlyChangesNormalFindings() throws {
        let policy = ClaudePolicy(mode: "default")
        let newer = policy.context(home: "/private/tmp", version: "2.10.0")
        let codex = try codexWithUserReviewer()
        let cases: [(Risk, Capability)] = [(.administrator, .passwordlessHighImpactRule), (.cloudCredential, .plaintextCloudSecret),
                                           (.sshLogin, .unprotectedKey), (.freshPackage, .noWaitingPeriod)]
        for (risk, capability) in cases {
            let facts = [Evidence(capability, .user, .observed(false), source: Source(.sample))]
            let finding = Finding(risk, newer, facts: facts)
            XCTAssertEqual(finding.state, .unknown)
            XCTAssertEqual(finding.limitation, .version)
            XCTAssertEqual(Tool.real(finding).summary, "This version of Claude Code is newer than the rules in this version of MacWard.")
            XCTAssertEqual(Finding(risk, codex, facts: facts).state, .normal)
        }
        XCTAssertNil(Finding(.cloudCredential, newer, facts: []).limitation)
    }

    func testVersionFromEntryWithoutExecutingOrFollowingIt() throws {
        try fixture { root, files in
            let bin = root.appendingPathComponent(".local/bin")
            let fm = FileManager.default
            try fm.createDirectory(at: bin, withIntermediateDirectories: true)
            let path = bin.appendingPathComponent("claude")
            try fm.createSymbolicLink(atPath: path.path, withDestinationPath: "../share/claude/versions/2.1.356")
            XCTAssertEqual(files.claudeVersion(), "2.1.356")
            try fm.removeItem(at: path)
            let package = root.appendingPathComponent(".local/lib/node_modules/@anthropic-ai/claude-code")
            try fm.createDirectory(at: package, withIntermediateDirectories: true)
            try Data(#"{"version":"2.10.0"}"#.utf8).write(to: package.appendingPathComponent("package.json"))
            try fm.createSymbolicLink(atPath: path.path, withDestinationPath: "../lib/node_modules/@anthropic-ai/claude-code/cli.js")
            XCTAssertEqual(files.claudeVersion(), "2.10.0")
        }
    }

    func testAutoSessionDenialsAndPlan() throws {
        var policy = ClaudePolicy()
        try policy.apply(["permissions": ["defaultMode": "plan"]], .claude)
        let plan = policy.context(home: "/Users/test", version: "2.1.356")
        XCTAssertTrue(plan.evidence.suffix(4).allSatisfy { $0.status.unknown })
        let session = try XCTUnwrap(Session.match(.claude, ["--permission-mode", "auto"]))
        let running = policy.context(home: "/Users/test", session: session)
        XCTAssertEqual(running.evidence.first?.status, .classifier)
        XCTAssertTrue(running.evidence.suffix(4).allSatisfy { $0.status == .observed(true) })
        try policy.apply(["permissions": ["defaultMode": "auto", "deny": ["Read(~/.aws/**)"],
                                           "ask": ["Read(~/.config/gcloud/**)"]]], .claudeManaged)
        XCTAssertTrue(policy.context(home: "/Users/test").evidence.suffix(4).allSatisfy { $0.status == .observed(false) })
        var outside = ClaudePolicy()
        try outside.apply(["permissions": ["blockReadsOutsideWorkingDirectories": true]], .claude)
        let blocked = outside.context(home: "/Users/test", version: "2.1.356", inside: [.aws])
        XCTAssertEqual(blocked.evidence.suffix(4).map(\.status), [.observed(true), .observed(true), .observed(false), .observed(false)])
    }

    func testAutoDisableAtEitherLevelWins() throws {
        let session = Session(agent: .claude, flag: .auto)
        for lock in [["disableAutoMode": "disable"], ["permissions": ["disableAutoMode": "disable"]]] as [[String: Any]] {
            var policy = ClaudePolicy()
            try policy.apply(lock, .claude)
            for mode in [nil, "auto"] {
                if let mode { try policy.apply(["permissions": ["defaultMode": mode]], .claudeManaged) }
                for s in [nil, session] {
                    let value = policy.context(home: "/Users/test", version: "2.1.356", session: s)
                    XCTAssertFalse(value.usesAuto)
                    XCTAssertEqual(value.evidence.first?.status, .observed(false))
                    XCTAssertTrue(value.evidence.suffix(4).allSatisfy { $0.status == .observed(false) })
                }
            }
        }
    }

    func testBuiltInCodexSandboxesAllowOutsideReads() throws {
        for option in ["sandbox_mode = 'workspace-write'", "sandbox_mode = 'read-only'",
                       "default_permissions = ':workspace'", "default_permissions = ':read-only'", ""] {
            var policy = CodexPolicy()
            try policy.apply(Data(option.utf8), .codex)
            let context = try policy.context()
            XCTAssertEqual(context.evidence.first?.status, option.contains("read-only") ? .observed(false) : .classifier)
            XCTAssertTrue(context.evidence.suffix(4).allSatisfy { $0.status == .observed(true) })
        }
    }

    func testIgnoreUnrelatedMultilineTomlWithoutInterpretingItsText() throws {
        for quotes in ["'''", "\"\"\""] {
            let text = """
            instructions = \(quotes)
            approval_policy = "never"
            [fake]
            # ] = [
            \(quotes)
            args = [
                ["#]", "[", "x = y"], # ] [
                \(quotes)
                sandbox_mode = "danger-full-access"
                \(quotes)
            ]
            sandbox_mode = "read-only"
            [mcp_servers.sample]
            description = \(quotes)
            approval_policy = "never"
            \(quotes)
            """
            var policy = CodexPolicy()
            try policy.apply(Data(text.utf8), .codex)
            XCTAssertNil(policy.settings["approval_policy"])
            XCTAssertEqual(policy.settings["sandbox_mode"]?.value, "read-only")
            XCTAssertEqual(policy.settings["sandbox_mode"]?.source.line, 12)
            XCTAssertEqual(try policy.context().evidence.first?.source.kind, .defaults)
            XCTAssertThrowsError(try policy.apply(Data("approval_policy = \(quotes)\nnever\n\(quotes)".utf8), .codex))
        }
    }

    func testCloudRiskRequiresPlaintextAndPermissionForTheSameFile() throws {
        let auto = ClaudePolicy().context(home: "/Users/test", version: "2.1.356")
        var manual = ClaudePolicy()
        try manual.apply(["permissions": ["defaultMode": "manual"]], .claude)
        let off = manual.context(home: "/Users/test")
        let uncertain = ClaudePolicy().context(home: "/Users/test")
        func finding(_ context: AgentContext, _ status: SourceStatus) -> Finding {
            Finding(.cloudCredential, context, facts: [
                Evidence(.plaintextCloudSecret, .user, status, source: Source(.aws, .aws), target: Source.Path.aws.rawValue),
                Evidence(.plaintextCloudSecret, .user, .observed(false), source: Source(.gcloud, .gcloud), target: Source.Path.gcloud.rawValue)
            ])
        }
        for context in [auto, off, uncertain, try CodexPolicy().context()] {
            let clean = finding(context, .observed(false))
            XCTAssertEqual(clean.state, .normal)
            XCTAssertTrue(clean.missing.isEmpty)
            XCTAssertTrue(clean.concerns.isEmpty)
            XCTAssertEqual(finding(context, .unreadable).state, .unknown)
        }
        XCTAssertEqual(finding(auto, .observed(true)).state, .high)
        XCTAssertEqual(finding(try CodexPolicy().context(), .observed(true)).state, .high)
        XCTAssertEqual(finding(off, .observed(true)).state, .attention)
        XCTAssertEqual(finding(uncertain, .observed(true)).state, .attention)
    }

    func testAdditionalSessionOptions() throws {
        let secret = UUID().uuidString
        let claude = ["--allowedTools", "--allowed-tools", "--add-dir", "--allow-dangerously-skip-permissions",
                      "--agent", "--agents", "--setting-sources"]
        let codex = ["--add-dir", "--full-auto", "--dangerously-bypass-hook-trust", "--ignore-user-config",
                     "--ignore-rules", "--trust"]
        for (agent, flags) in [(Agent.claude, claude), (.codex, codex)] {
            for flag in flags {
                XCTAssertNil(Session.match(agent, ["--", flag]))
                XCTAssertNil(Session.match(agent, ["explain " + flag]))
                for args in [[flag, secret], [flag + "=" + secret]] {
                    guard let session = Session.match(agent, args) else { XCTFail(flag); continue }
                    XCTAssertFalse(String(reflecting: session).contains(secret))
                    let context = agent == .claude ? ClaudePolicy().context(home: "/private/tmp", session: session)
                        : try CodexPolicy().context(session: session)
                    let clean = Evidence(.plaintextCloudSecret, .user, .observed(false), source: Source(.aws))
                    XCTAssertEqual(Finding(.cloudCredential, context, facts: [clean]).state, .unknown, flag)
                }
            }
        }
        for mode in ["default", "plan", "acceptEdits", "manual", "dontAsk"] {
            let session = try XCTUnwrap(Session.match(.claude, ["--permission-mode", mode, "--allowedTools", "Bash"]))
            let ctx = ClaudePolicy(mode: "bypassPermissions").context(home: "/private/tmp", session: session)
            let key = Evidence(.unprotectedKey, .user, .observed(false), source: Source(.keys))
            XCTAssertEqual(Finding(.sshLogin, ctx, facts: [key]).limitation, .options)
            XCTAssertNotEqual(ctx.evidence.first?.status, .observed(true))
            XCTAssertNil(Session.match(.claude, ["--permission-mode", mode, "--disallowedTools", "Bash", "--restricted"]))
        }
        for args in [["--setting-sources=project,local"], ["--setting-sources", ""], ["--setting-sources", "notuser"]] {
            XCTAssertNotNil(Session.match(.claude, args))
        }
        for args in [["-c", "sandbox_workspace_write.writable_roots=[]"], ["--config=permissions.demo.network.enabled=true"],
                     ["-cprojects.x.trust_level=trusted"]] {
            XCTAssertTrue(try XCTUnwrap(Session.match(.codex, args)).extraPermissions)
        }
        for agent in [Agent.claude, .codex] {
            XCTAssertEqual(Session.match(agent, ["--add-dir", "X"])?.key, "")
        }
    }

    func testRoutineOptionsDoNotAddSessions() throws {
        for args in [["-p", "hi"], ["--print"], ["--mcp-config", "x"], ["--plugin-dir=x"], ["--plugin-url", "x"],
                     ["--chrome"], ["--bare"], ["--safe-mode"], ["--permission-prompt-tool", "x"],
                     ["--restricted", "--tools=Bash"], ["--setting-sources=user"], ["--setting-sources", "local, user,project"]] {
            XCTAssertNil(Session.match(.claude, args))
            XCTAssertFalse(try XCTUnwrap(Session.match(.claude, args + ["--permission-mode=auto"])).extraPermissions)
        }
        for args in [["-C", "/x"], ["--cd=/x"], ["--subagents"], ["--enable", "hooks"], ["--disable=network_proxy"],
                     ["-c", "hooks.x=[]"], ["-cmcp_servers.x={}"], ["-cagents.x={}"], ["-capps.x={}"], ["-cfeatures.apps=true"]] {
            XCTAssertNil(Session.match(.codex, args))
            XCTAssertFalse(try XCTUnwrap(Session.match(.codex, args + ["--yolo"])).extraPermissions)
        }
        let proxy = try XCTUnwrap(Session.match(.codex, ["-cfeatures.network_proxy=true"]))
        XCTAssertTrue(proxy.proxy)
        XCTAssertFalse(proxy.extraPermissions)
        let profile = try XCTUnwrap(Session.match(.codex, ["-pX", "-sread-only", "-anever"]))
        XCTAssertTrue(profile.profile)
        XCTAssertFalse(profile.extraPermissions)
    }

    func testExtraOptionsNoteOnlyForWarningsAndReview() throws {
        for extra in [false, true] {
            let options = extra ? ["--allowedTools", "Bash(ssh *)"] : []
            let session = try XCTUnwrap(Session.match(.claude, ["--permission-mode", "auto"] + options))
            let context = ClaudePolicy().context(home: "/private/tmp", version: "2.1.357", session: session)
            let key = Evidence(.unprotectedKey, .user, .observed(true), source: Source(.keys))
            let review = Finding(.sshLogin, context, facts: [key])
            XCTAssertEqual(review.state, .attention)
            XCTAssertEqual(review.showsExtraOptionsNote, extra)
            let missing = Finding(.sshLogin, context, facts: [])
            XCTAssertEqual(missing.state, .unknown)
            XCTAssertFalse(missing.showsExtraOptionsNote)
        }
    }

    func testExtraOptionsPreserveKnownRisks() throws {
        try fixture { root, _ in
            let files = LocalFiles(home: root.path, isolated: true)
            for (agent, args) in [(Agent.claude, ["--allowedTools", "Bash", "--permission-mode=auto"]),
                                  (.claude, ["--agents={}", "--dangerously-skip-permissions"]),
                                  (.codex, ["--add-dir", "X", "--yolo"])] {
                let session = try XCTUnwrap(Session.match(agent, args))
                let ctx = AgentContext.load(agent, files: files, session: session)
                for present in [false, true] {
                    let key = Evidence(.plaintextCloudSecret, .user, .observed(present), source: Source(.aws))
                    XCTAssertEqual(Finding(.cloudCredential, ctx, facts: [key]).state, present ? .high : .unknown)
                }
                if session.flag == .bypass {
                    let rule = Evidence(.passwordlessHighImpactRule, .user, .unreadable, source: Source(.sudo))
                    XCTAssertEqual(Finding(.administrator, ctx, facts: [rule]).state, .attention)
                }
            }
            let args = ["-s", "read-only", "--add-dir", "X"]
            let session = try XCTUnwrap(Session.match(.codex, args))
            let ctx = AgentContext.load(.codex, files: files, session: session)
            let key = Evidence(.unprotectedKey, .user, .observed(false), source: Source(.keys))
            XCTAssertEqual(Finding(.sshLogin, ctx, facts: [key]).state, .unknown)
            XCTAssertEqual(session.key, Session.match(.codex, Array(args.prefix(2)))?.key)
        }
    }

    func testHomebrewClaudeEntries() throws {
        try fixture { root, _ in
            let files = LocalFiles(home: root.path, isolated: true)
            let fm = FileManager.default
            for prefix in ["/opt/homebrew", "/usr/local"] {
                let bin = root.path + prefix + "/bin"
                try fm.createDirectory(atPath: bin, withIntermediateDirectories: true)
                for (target, version) in [("../Caskroom/claude-code/2.2.0/claude", "2.2.0"),
                                          (prefix + "/Caskroom/claude-code@latest/v3.0.0/claude", "v3.0.0"),
                                          ("../Caskroom/claude-code@other/3.0.0/claude", nil),
                                          ("../Caskroom/claude-code/3.0.0/bin/claude", nil),
                                          ("../Caskroom/claude-code/3.0.0/other", nil),
                                          ("../fake/Caskroom/claude-code/3.0.0/claude", nil),
                                          ("../Caskroom/claude-code/3.0.0/fake/../claude", nil),
                                          ("/tmp/Caskroom/claude-code/3.0.0/claude", nil),
                                          ("../Caskroom/claude-code/versions/3.0.0", nil)] {
                    try fm.createSymbolicLink(atPath: bin + "/claude", withDestinationPath: target)
                    XCTAssertEqual(files.claudeVersion(), version)
                    try fm.removeItem(atPath: bin + "/claude")
                }
            }
        }
    }

    func testNonstandardVersionLines() {
        for version in ["2.2.0-beta.1", "2.2", "v3.0.0", "3.0.0\n", "", "invalid", "2"] {
            XCTAssertTrue(RuleReview.newerClaude(version))
        }
        for version in ["2.1.400-beta.1", "v2.1", "2.1.999", nil] {
            XCTAssertFalse(RuleReview.newerClaude(version))
        }
        XCTAssertFalse(ClaudePolicy().context(home: "/private/tmp", version: "2.1.400-beta.1").usesAuto)
    }

    func testPackageGrantAloneCannotConfirmAdminCommands() {
        for rule in ["npm *", "npm:*", "pnpm *", "yarn *"] {
            let context = ClaudePolicy(mode: "manual", allow: ["Bash(\(rule))"]).context(home: "/private/tmp")
            let finding = Finding(.administrator, context, facts: [])
            XCTAssertEqual(finding.state, .unknown, rule)
            XCTAssertTrue(finding.missing.contains(.automaticCommands), rule)
            XCTAssertTrue(finding.concerns.isEmpty)
        }
    }

    func testPackageGrantWithUnprotectedKeyNeedsReview() {
        let context = ClaudePolicy(mode: "manual", allow: ["Bash(npm *)"]).context(home: "/private/tmp")
        let key = Evidence(.unprotectedKey, .user, .observed(true), source: Source(.keys))
        let finding = Finding(.sshLogin, context, facts: [key])
        XCTAssertEqual(finding.state, .attention)
        XCTAssertEqual(finding.concerns, [.unprotectedKey])
        XCTAssertEqual(finding.missing, [.automaticSSH])
    }

    func testUnrestrictedRootPackageManagerRequiresAllAdminConditions() {
        let automatic = ClaudePolicy(mode: "bypassPermissions").context(home: "/private/tmp")
        let manual = ClaudePolicy(mode: "manual").context(home: "/private/tmp")
        let sandbox = ClaudePolicy(mode: "bypassPermissions", sandbox: true).context(home: "/private/tmp")
        for name in ["npm", "pnpm", "yarn"] {
            for suffix in ["", " *"] {
                let rule = "(root) NOPASSWD: /opt/homebrew/bin/" + name + suffix
                let status = SudoRule.parse(exit: 0, output: rule)
                XCTAssertEqual(status, .observed(true), rule)
                let facts = [Evidence(.passwordlessHighImpactRule, .user, status, source: Source(.sudo))]
                XCTAssertEqual(Finding(.administrator, automatic, facts: facts).state, .high)
                XCTAssertEqual(Finding(.administrator, manual, facts: facts).state, .attention)
                XCTAssertEqual(Finding(.administrator, sandbox, facts: facts).state, .attention)
            }
        }
    }

    func testRunnerAliasesAndFixedCommands() {
        func check(_ command: String, broad: Bool) {
            let policy = ClaudePolicy(mode: "manual", allow: ["Bash(\(command))"])
            let status = policy.context(home: "/private/tmp").evidence.first?.status
            XCTAssertEqual(status, broad ? .unsupported : .observed(false), command)
            let rule = "(root) NOPASSWD: /opt/homebrew/bin/" + command
            XCTAssertEqual(SudoRule.parse(exit: 0, output: rule), broad ? .observed(true) : .limitedRule, command)
        }
        for runner in ["npm exec", "npm x", "pnpm dlx", "pnpm exec", "yarn dlx", "mise x", "npm exec --",
                       "mise exec node@20 --", "mise x node@20 --", "mise x --"] {
            check(runner + " *", broad: true)
            check(runner + " test *", broad: false)
        }
        for command in ["npm run *", "npm install *", "npm test", "pnpm run *", "yarn run *", "mise x -- test -- *"] {
            check(command, broad: false)
        }
    }

    func testEnvironmentRunnersAndSudo() {
        for command in ["uvx", "bunx", "script", "tmux", "devbox run", "direnv exec", "mise exec",
                        "mise exec --", "mise exec --quiet --", "devbox run --", "devbox run -q", "direnv exec .", "direnv exec /tmp"] {
            let p = ClaudePolicy(mode: "manual", allow: ["Bash(\(command) *)"])
            XCTAssertEqual(p.context(home: "/private/tmp").evidence.first?.status, .unsupported, command)
            let rule = "(root) NOPASSWD: /opt/homebrew/bin/" + command
            XCTAssertEqual(SudoRule.parse(exit: 0, output: rule + (command.contains(" ") ? " *" : "")), .observed(true))
            XCTAssertEqual(SudoRule.parse(exit: 0, output: rule + " fixed"), .limitedRule)
        }
        for command in ["mise install", "devbox list", "direnv status", "devbox run test", "mise exec -- test",
                        "direnv exec . test", "make", "npm run", "docker exec"] {
            let p = ClaudePolicy(mode: "manual", allow: ["Bash(\(command) *)"])
            XCTAssertEqual(p.context(home: "/private/tmp").evidence.first?.status, .observed(false))
            XCTAssertEqual(SudoRule.parse(exit: 0, output: "(root) NOPASSWD: /usr/bin/" + command + " *"), .limitedRule)
        }
    }

    func testSessionScansWholeArgumentsUntilSeparator() {
        let skip = "--dangerously-skip-permissions"
        for prefix in [["--resume"], ["--continue"], ["-c"], ["--add-dir", "X"], ["--mcp-config", "X"]] {
            XCTAssertEqual(Session.match(.claude, prefix + [skip])?.flag, .bypass)
        }
        let args = ["--effort", "high", "--input-format", "json", "--output-format", "json", "--model", "X",
                    "--permission-prompt-tool", "X", "--setting-sources", "user", "--settings", "{}",
                    "--thinking", "X", "--allow-dangerously-skip-permissions"]
        XCTAssertEqual(Session.match(.claude, args + ["--permission-mode=auto"])?.flag, .auto)
        XCTAssertEqual(Session.match(.claude, args + [skip])?.flag, .bypass)
        XCTAssertNotNil(Session.match(.claude, args + ["--permission-mode", "default"]))
        XCTAssertNil(Session.match(.claude, ["--continue", "--", skip]))
        for prefix in [["resume"], ["--search"], ["--enable", "X", "--listen", "X", "--remote", "X",
                                                  "-c", "features.test=true"]] {
            XCTAssertEqual(Session.match(.codex, prefix + ["--yolo"])?.flag, .bypass)
        }
        XCTAssertNil(Session.match(.codex, ["--yolo=false", "say --yolo"]))
        XCTAssertEqual(Session.match(.codex, ["--yolo", "--", "--profile"])?.flag, .bypass)
    }

    func testCodexOverridesAndQuotes() {
        for args in [["-s=danger-full-access", "-a=never"], ["--sandbox", "danger-full-access", "--ask-for-approval=never"],
                     ["-c", "sandbox_mode='danger-full-access'", "--config=approval_policy=\"never\""],
                     ["--config", "approval_policy = 'never'", "-c=sandbox_mode=danger-full-access"]] {
            XCTAssertEqual(Session.match(.codex, args)?.flag, .fullAndNever)
        }
        XCTAssertNil(Session.match(.codex, ["-c", "features.approval_policy=never"]))
        XCTAssertEqual(Session.match(.codex, ["--config", "sandbox_mode=read-only", "-a=never"])?.flag, .readOnlyNever)
        XCTAssertEqual(Session.match(.codex, ["-s", "workspace-write", "-a", "never"])?.flag, .workspaceNever)
        XCTAssertEqual(Session.match(.codex, ["-c", "features.a=true", "-a", "never"])?.flag, .never)
    }

    func testUncertainSessionsAndArgumentLimit() throws {
        for args in [["--profile", "X"], ["-p=X"], ["--yolo", "-s", "read-only"],
                     ["-a", "never", "--config", "approval_policy=on-request"]] {
            XCTAssertEqual(Session.match(.codex, args)?.flag, .uncertain)
        }
        for args in [["--settings={}"], ["--settings", "X", "--allow-dangerously-skip-permissions"],
                     ["--permission-mode=auto", "--dangerously-skip-permissions"]] {
            XCTAssertEqual(Session.match(.claude, args)?.flag, .uncertain)
        }
        let args = Array(repeating: "x", count: 127) + ["--yolo"]
        XCTAssertEqual(Session.match(.codex, args)?.flag, .bypass)
        XCTAssertEqual(Session.match(.codex, args + ["x"])?.flag, .uncertain)
        XCTAssertNil(Session.match(.codex, ["--"] + args))
        let session = try XCTUnwrap(Session.match(.codex, ["--profile", "X"]))
        let context = AgentContext.load(.codex, files: LocalFiles(), session: session)
        for present in [true, false] {
            let facts = [Evidence(.plaintextCloudSecret, .user, .observed(present), source: Source(.aws)),
                         Evidence(.passwordlessHighImpactRule, .user, .observed(present), source: Source(.sudo))]
            for risk in [Risk.administrator, .cloudCredential] {
                XCTAssertEqual(Finding(risk, context, facts: facts).state, .unknown)
            }
        }
    }

    func testRuntimePreloadAndScriptBoundary() {
        let path = "/pkg/@openai/codex/bin/codex.js"
        let args = ["--require", "/pkg/preload.js", "--trace-warnings", path, "--yolo"]
        XCTAssertEqual(Session.script(args)?.1, 3)
        XCTAssertNil(Session.script(["/other.js", path, "--yolo"]))
        XCTAssertNil(Session.script(["-e", path, "--yolo"]))
        XCTAssertNil(Session.script(["explain " + path, "--yolo"]))
    }

    func testProcessPathsAndRuntimeScripts() throws {
        try fixture { root, files in
            let fm = FileManager.default
            var children: [Process] = []
            defer {
                for child in children where child.isRunning {
                    child.terminate()
                    child.waitUntilExit()
                }
            }
            func start(_ file: String, _ args: [String]) throws {
                let url = root.appendingPathComponent(file)
                try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.copyItem(at: URL(fileURLWithPath: "/usr/bin/awk"), to: url)
                let child = Process()
                child.executableURL = url
                // Read stdin explicitly; a bare getline opens the arguments as files and exits at once.
                child.arguments = ["BEGIN { getline line < \"/dev/stdin\"; exit }"] + args
                child.standardInput = Pipe()
                child.standardOutput = FileHandle.nullDevice
                child.standardError = FileHandle.nullDevice
                try child.run()
                children.append(child)
            }
            try start(".local/share/claude/versions/2.1.356", ["--permission-mode=auto"])
            let skip = "--dangerously-skip-permissions"
            try start(".local/share/claude/versions/2.1.355", [skip])
            try start(".local/share/claude/versions/2.1.354", [skip, "--add-dir", "X"])
            try start("native", ["-a=never"])
            try fm.createDirectory(at: root.appendingPathComponent(".local/bin"), withIntermediateDirectories: true)
            try fm.createSymbolicLink(atPath: root.path + "/.local/bin/codex", withDestinationPath: "../../native")
            try start("node", ["--profile", "--trace-warnings", "/pkg/@openai/codex/bin/codex.js", "-s=danger-full-access"])
            try start("bun", ["--silent", "/pkg/@anthropic-ai/claude-code/cli.js", "--settings={}"])
            let found = Session.running(files: files, pids: children.map(\.processIdentifier))
            XCTAssertTrue(children.allSatisfy(\.isRunning))
            func has(_ agent: Agent, _ flag: Session.Flag) -> Bool {
                found[agent]?.values.contains { $0.session.flag == flag } == true
            }
            let bypass = try XCTUnwrap(found[.claude]).values.filter { $0.session.flag == .bypass }
            XCTAssertEqual(bypass.count, 1)
            let merged = try XCTUnwrap(bypass.first).session
            XCTAssertEqual(merged.key, "bypass")
            XCTAssertTrue(merged.extraPermissions)
            let context = ClaudePolicy().context(home: root.path, session: merged)
            for present in [true, false] {
                let key = Evidence(.unprotectedKey, .user, .observed(present), source: Source(.keys))
                let finding = Finding(.sshLogin, context, facts: [key])
                XCTAssertEqual(finding.state, present ? .high : .unknown)
                XCTAssertEqual(finding.showsExtraOptionsNote, present)
            }
            XCTAssertTrue(has(.claude, .auto))
            XCTAssertTrue(has(.codex, .never))
            XCTAssertTrue(has(.codex, .fullAccess))
            XCTAssertFalse(has(.codex, .uncertain))
            XCTAssertTrue(has(.claude, .uncertain))
        }
    }

    func testBroadBashAllowCannotRuleOutCommands() {
        for rule in ["sudo *", "bash -c *", "sh", "zsh:*", "python3 *", "node *", "env *", "xargs *",
                     "* suffix", "/bin/sh -c *"] {
            let policy = ClaudePolicy(mode: "default", allow: ["Bash(\(rule))"])
            let fact = policy.context(home: "/home").evidence.first
            XCTAssertEqual(fact?.status, .unsupported)
            XCTAssertEqual(fact?.source.field, .rules)
        }
        let safe = ClaudePolicy(mode: "default", allow: ["Bash(git status)"])
        XCTAssertEqual(safe.context(home: "/home").evidence.first?.status, .observed(false))
    }

    func testTopLevelInlineTripleQuotesAreUnsupported() {
        for quotes in ["'''", "\"\"\""] {
            var policy = CodexPolicy()
            let line = "other = { text = \(quotes)abc\(quotes) }"
            XCTAssertThrowsError(try policy.apply(Data(line.utf8), .codex))
        }
    }

    func testConfigAloneCountsAsInstalled() throws {
        try fixture { root, _ in
            let files = LocalFiles(home: root.path, isolated: true)
            for agent in [Agent.claude, .codex, .pi, .gemini] {
                let file = URL(fileURLWithPath: files.resolve(agent.settings))
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data().write(to: file)
                XCTAssertTrue(files.installed(agent))
            }
        }
    }

    func testNestedCloudCredentialsAndDepthLimit() throws {
        try fixture { _, files in
            let url = URL(fileURLWithPath: files.resolve(.gcloud))
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let secret = UUID().uuidString
            var json = "{\"refresh_token\":\"\", \"source_credentials\": {\n\"refresh_token\":\"\(secret)\"}}"
            try Data(json.utf8).write(to: url)
            let evidence = Credentials.read(.gcloud, files: files)
            XCTAssertEqual(evidence.first?.status, .observed(true))
            XCTAssertEqual(evidence.first?.source.line, 2)
            XCTAssertFalse(String(describing: evidence).contains(secret))
            let finding = Finding(.cloudCredential, try CodexPolicy().context(), facts: evidence)
            XCTAssertFalse(String(reflecting: Tool.real(finding)).contains(secret))
            for _ in 0..<10 { json = "{\"source_credentials\":" + json + "}" }
            for invalid in [json, "{\"source_credentials\":42}"] {
                try Data(invalid.utf8).write(to: url)
                XCTAssertEqual(Credentials.read(.gcloud, files: files).first?.status, .unsupported)
            }
        }
    }

    func testReadDirectoryDeniesDescendantsOnly() {
        for pattern in ["~/.aws", "~/.aws/", "~/.aw*", "//home/.aws"] {
            let p = ClaudePolicy(mode: "auto", deny: ["Read(\(pattern))"])
            let facts = p.context(home: "/home").evidence.filter { $0.capability == .coversCredentialFile }
            XCTAssertEqual(facts.map(\.status), [.observed(false), .observed(true)])
        }
        let p = ClaudePolicy(mode: "auto", deny: ["Read(~/.aw)"])
        XCTAssertEqual(p.context(home: "/home").evidence.last { $0.target == Source.Path.aws.rawValue }?.status, .observed(true))
    }

    func testReadDenialWithUnsandboxedBypassIsUncertain() {
        for rule in ["Read", "Read(~/.aws/**)"] {
            var policy = ClaudePolicy(mode: "bypassPermissions", deny: [rule])
            func aws() -> [SourceStatus] {
                policy.context(home: "/home").evidence.filter { $0.target == Source.Path.aws.rawValue }.map(\.status)
            }
            XCTAssertEqual(aws(), [.observed(true), .unsupported])
            policy.sandbox = true
            XCTAssertEqual(aws().last, .observed(false))
        }
    }

    func testMDMRequirementsOverrideSystemPerKey() throws {
        var p = CodexPolicy()
        let mdm = "allowed_approval_policies=['never']\ndefault_permissions=':workspace'"
        let system = "allowed_approval_policies=['on-request']\ndefault_permissions=':read-only'\nallowed_sandbox_modes=['read-only']"
        try p.applyRequirements(system: Data(system.utf8), mdm: Data(mdm.utf8))
        XCTAssertEqual(p.required["allowed_approval_policies"], ["never"])
        XCTAssertEqual(p.settings["default_permissions"]?.value, ":workspace")
        XCTAssertEqual(p.required["allowed_sandbox_modes"], ["read-only"])
    }

    func testAdditionalDirectoriesNormalizeBeforeMatching() {
        for (dir, allowed) in [("/HOME/other/../.AWS", true), ("~/.aws/../other", false)] {
            let p = ClaudePolicy(mode: "default", directories: [dir])
            let fact = p.context(home: "/home").evidence.last { $0.target == Source.Path.aws.rawValue }
            XCTAssertEqual(fact?.status, .observed(allowed))
        }
    }

    func testSymlinkSettingsHaveSeparateReason() throws {
        try fixture { root, _ in
            let files = LocalFiles(home: root.path, isolated: true)
            for agent in Agent.allCases {
                let file = URL(fileURLWithPath: files.resolve(agent.settings))
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try FileManager.default.createSymbolicLink(at: file, withDestinationURL: root.appendingPathComponent("missing"))
                let context = AgentContext.load(agent, files: files)
                XCTAssertEqual(context.evidence.first?.status, .symlink)
            }
        }
    }

    func testNpmScriptEntryNames() {
        for (name, agent) in [("claude", Agent.claude), ("codex", .codex)] {
            let args = ["--require", "/pkg/init.js", "/nvm/v22/bin/" + name, "--resume"]
            XCTAssertEqual(Session.script(args)?.0, agent)
            XCTAssertEqual(Session.script(args)?.1, 2)
            XCTAssertNil(Session.script(["/bin/" + name + "-other"]))
            XCTAssertNil(Session.script(["/other.js", "/bin/" + name]))
        }
    }

    func testErasedProcessArguments() {
        for agent in Agent.allCases {
            XCTAssertEqual(Session.match(agent, ["", "", ""])?.flag, .uncertain)
            XCTAssertNil(Session.match(agent, []))
            XCTAssertNil(Session.match(agent, [""]))
            XCTAssertNil(Session.match(agent, ["", "text"]))
        }
    }

    func testCodexAutoReviewerConfigAndManagement() throws {
        var policy = CodexPolicy()
        try policy.apply(Data("approvals_reviewer='auto_review'".utf8), .codex)
        let auto = try policy.context()
        XCTAssertEqual(auto.evidence.first?.status, .classifier)
        XCTAssertEqual(auto.evidence.first?.source.field?.rawValue, "approvals_reviewer")
        let rule = Evidence(.passwordlessHighImpactRule, .user, .limitedRule, source: Source(.sudo))
        XCTAssertEqual(Finding(.administrator, auto, facts: [rule]).state, .unknown)
        try policy.apply(Data("approvals_reviewer='user'".utf8), .codexManaged)
        XCTAssertEqual(try policy.context().evidence.first?.status, .observed(false))
        try policy.apply(Data("approvals_reviewer='auto_review'".utf8), .codexProfile)
        XCTAssertEqual(try policy.context().evidence.first?.status, .classifier)
        XCTAssertEqual(try policy.context().evidence.first?.source.path, .codexProfile)
        try policy.apply(Data("approval_policy='never'".utf8), .codex)
        XCTAssertEqual(try policy.context().evidence.first?.status, .observed(false))
        try policy.apply(Data("sandbox_mode='danger-full-access'".utf8), .codex)
        XCTAssertEqual(try policy.context().evidence.first?.status, .observed(true))
    }

    func testCodexAutoReviewerLaunchOverrides() throws {
        for args in [["--approve-for-me"], ["--not-so-yolo"], ["-c", "approvals_reviewer=auto_review"],
                     ["--config=approvals_reviewer='auto_review'"]] {
            let session = try XCTUnwrap(Session.match(.codex, args))
            let ctx = try CodexPolicy().context(session: session)
            XCTAssertEqual(ctx.evidence.first?.status, .classifier)
            XCTAssertEqual(ctx.evidence.first?.source.kind, .session)
        }
        var policy = CodexPolicy()
        try policy.apply(Data("approval_policy='never'\nsandbox_mode='danger-full-access'".utf8), .codex)
        let shortcut = try XCTUnwrap(Session.match(.codex, ["--approve-for-me"]))
        let ctx = try policy.context(session: shortcut)
        XCTAssertEqual(ctx.evidence.first?.status, .classifier)
        XCTAssertTrue(ctx.evidence[1].status.unknown)
        let reviewer = try XCTUnwrap(Session.match(.codex, ["-c", "approvals_reviewer=auto_review"]))
        XCTAssertEqual(try policy.context(session: reviewer).evidence.first?.status, .observed(true))
        try policy.apply(Data("approvals_reviewer='user'".utf8), .codexManaged)
        XCTAssertEqual(try policy.context(session: shortcut).evidence.first?.status, .observed(false))
    }

    func testCodexInvalidOrConflictingReviewer() throws {
        var policy = CodexPolicy()
        XCTAssertThrowsError(try policy.apply(Data("approvals_reviewer='other'".utf8), .codex))
        for args in [["-c", "approvals_reviewer=other"], ["--approve-for-me", "--yolo"],
                     ["--approve-for-me", "-c", "approvals_reviewer=user"]] {
            XCTAssertEqual(Session.match(.codex, args)?.flag, .uncertain)
        }
        var restricted = CodexPolicy()
        try restricted.apply(Data("allowed_approvals_reviewers=['user']".utf8), .requirements, requirements: true)
        try restricted.apply(Data("approvals_reviewer='auto_review'".utf8), .codex)
        XCTAssertThrowsError(try restricted.context())
    }

    func testBashCommandPrefixWildcardsAndInterpreters() {
        for command in ["sudo*", "python*", "su*", "pyth* -c *", "/bin/da*", "dash *", "ksh:*",
                        "fish *", "perl *", "ruby *", "osascript *"] {
            let p = ClaudePolicy(mode: "manual", allow: ["Bash(\(command))"])
            XCTAssertEqual(p.context(home: "/home").evidence.first?.status, .unsupported)
        }
        for command in ["ls*", "git status", "sudoku*", "pythonista*"] {
            let p = ClaudePolicy(mode: "manual", allow: ["Bash(\(command))"])
            XCTAssertEqual(p.context(home: "/home").evidence.first?.status, .observed(false))
        }
    }

    func testProfileDefersToExplicitSandboxAndApproval() throws {
        for args in [["--profile", "X", "--yolo"], ["--yolo", "-p=X"]] {
            XCTAssertEqual(Session.match(.codex, args)?.flag, .bypass)
        }
        XCTAssertEqual(Session.match(.codex, ["-p", "X", "-s", "danger-full-access", "-a", "never"])?.flag, .fullAndNever)
        for args in [["-p", "X", "-a", "never"], ["--profile=X", "-s", "danger-full-access"]] {
            XCTAssertEqual(Session.match(.codex, args)?.flag, .uncertain)
        }
        let args = ["-p", "X", "-s", "read-only", "-a", "on-request"]
        XCTAssertEqual(Session.match(.codex, args)?.flag, .uncertain)
        let session = try XCTUnwrap(Session.match(.codex, args + ["-c", "approvals_reviewer=user"]))
        XCTAssertNotEqual(session.flag, .uncertain)
        var policy = CodexPolicy()
        try policy.apply(Data("sandbox_mode='danger-full-access'".utf8), .codex)
        XCTAssertEqual(try policy.context(session: session).evidence.first?.status, .observed(false))
    }

    func testCodexCommandMatrixForConfigAndSession() throws {
        for sandbox in ["read-only", "workspace-write", "danger-full-access"] {
            for approval in ["on-request", "never"] {
                for reviewer in [nil, "user", "auto_review"] {
                    var config = "sandbox_mode='\(sandbox)'\napproval_policy='\(approval)'"
                    var args = ["-s", sandbox, "-a", approval]
                    if let reviewer {
                        config += "\napprovals_reviewer='\(reviewer)'"
                        args += ["-c", "approvals_reviewer=\(reviewer)"]
                    }
                    var p = CodexPolicy()
                    try p.apply(Data(config.utf8), .codex)
                    let session = try XCTUnwrap(Session.match(.codex, args))
                    let implicit = reviewer == nil && sandbox == "workspace-write"
                    let expected: SourceStatus = sandbox == "danger-full-access" ? .observed(true) :
                        approval == "on-request" && (implicit || reviewer == "auto_review") ? .classifier : .observed(false)
                    for context in [try p.context(), try CodexPolicy().context(session: session)] {
                        let command = try XCTUnwrap(context.evidence.first { $0.capability == .automaticCommands })
                        XCTAssertEqual(command.status, expected, config)
                        if expected == .classifier {
                            let explicit: Source.Kind = context.session == nil ? .configuration : .session
                            XCTAssertEqual(command.source.kind, implicit ? .defaults : explicit)
                            if command.source.kind != .session { XCTAssertEqual(command.source.field, .reviewer) }
                        }
                        for cap in [Capability.permitsConnection, .resolvesNewVersions] {
                            XCTAssertEqual(context.evidence.first { $0.capability == cap }?.status, expected, config)
                        }
                        let rule = Evidence(.passwordlessHighImpactRule, .user, .limitedRule, source: Source(.sudo))
                        let finding = Finding(.administrator, context, facts: [rule])
                        XCTAssertFalse(finding.uncertainSession, config)
                        XCTAssertEqual(finding.state, expected == .classifier ? .unknown :
                            expected == .observed(true) ? .attention : .normal, config)
                    }
                }
            }
        }
    }

    func testInlineTablesKeepTopLevelSettings() throws {
        for value in ["{ a = [\n[1], [2]\n] } # =",
                      "{ a = [ # } ]\n[1], [2] # }\n] }",
                      "{ a = [\n']#}', \"[ { ] }\", \"\\\"}\" # }\n] }",
                      "{ nested = { a = [\n[1], [2]\n] }, other = [{k = [3]}] }"] {
            let text = "x = \(value)\nsandbox_mode = 'danger-full-access'\napproval_policy = 'never'"
            var p = CodexPolicy()
            try p.apply(Data(text.utf8), .codex)
            XCTAssertEqual(p.settings["approval_policy"]?.value, "never")
            XCTAssertEqual(try p.context().evidence.first?.status, .observed(true))
        }
    }

    func testUnbalancedTomlContainersFailClosed() {
        for value in ["{ a = [1] # }", "{ a = [1 } ]", "[{ a = '}' ]", "{ nested = { x = [1] }"] {
            var p = CodexPolicy()
            XCTAssertThrowsError(try p.apply(Data("x = \(value)".utf8), .codex))
        }
    }

    func testCodexAttachedShortOptions() {
        XCTAssertEqual(Session.match(.codex, ["-sdanger-full-access", "-anever"])?.flag, .fullAndNever)
        XCTAssertEqual(Session.match(.codex, ["-csandbox_mode='danger-full-access'", "-capproval_policy=never"])?.flag, .fullAndNever)
        XCTAssertEqual(Session.match(.codex, ["-pwork"])?.flag, .uncertain)
        XCTAssertEqual(Session.match(.codex, ["-pwork", "--yolo"])?.flag, .bypass)
        XCTAssertNil(Session.match(.claude, ["-pwork", "-anever", "-sdanger-full-access"]))
        XCTAssertNil(Session.match(.codex, ["--", "-anever"]))
    }

    func testCodexConfigProfilesStayUncertain() {
        for args in [["-c", "profile='work'"], ["--config=default_permissions=':workspace'"],
                     ["--yolo", "-cdefault_permissions='custom'"], ["-cprofile=X"]] {
            XCTAssertEqual(Session.match(.codex, args)?.flag, .uncertain)
        }
        XCTAssertNil(Session.match(.codex, ["-cfeatures.profile=true"]))
    }

    func testSharedCommandListAndRestrictedSudo() {
        for name in ["eval", "exec", "npx", "bun", "deno", "php", "find", "awk", "lua", "python3.12"] {
            let p = ClaudePolicy(mode: "manual", allow: ["Bash(\(name) *)"])
            XCTAssertEqual(p.context(home: "/home").evidence.first?.status, .unsupported, name)
            let rule = "(root) NOPASSWD: /usr/bin/" + name
            XCTAssertEqual(SudoRule.parse(exit: 0, output: rule), .observed(true), name)
            XCTAssertEqual(SudoRule.parse(exit: 0, output: rule + " fixed"), .limitedRule, name)
        }
    }

    func testEmptySettingsDirectoryCountsAsInstalled() throws {
        try fixture { root, files in
            for (name, agent) in [(".claude", Agent.claude), (".codex", .codex)] {
                try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: false)
                XCTAssertTrue(files.installed(agent))
            }
        }
    }

    func testUnrestrictedBashCanBypassReadDenial() {
        for allow in ["Bash", "Bash(*)"] {
            var p = ClaudePolicy(mode: "manual", allow: [allow], deny: ["Read(~/.aws)"])
            func aws() -> [SourceStatus] {
                p.context(home: "/home").evidence.filter { $0.target == Source.Path.aws.rawValue }.map(\.status)
            }
            XCTAssertEqual(aws(), [.observed(true), .unsupported])
            p.sandbox = true
            XCTAssertEqual(aws().last, .observed(false))
            p.sandbox = false
            p.deny.append("Bash")
            XCTAssertEqual(aws().last, .observed(false))
        }
    }

    func testManagedConflictsWithDirectCodexFlags() throws {
        for source in [Source.Path.codexManaged, .codexProfile] {
            var p = CodexPolicy()
            try p.apply(Data("sandbox_mode='read-only'\napproval_policy='on-request'".utf8), source)
            for args in [["--yolo"], ["-sdanger-full-access"], ["--ask-for-approval", "never"]] {
                let session = try XCTUnwrap(Session.match(.codex, args))
                let context = try p.context(session: session)
                let rule = Evidence(.passwordlessHighImpactRule, .user, .observed(true), source: Source(.sudo))
                XCTAssertEqual(Finding(.administrator, context, facts: [rule]).state, .unknown)
            }
            let same = try XCTUnwrap(Session.match(.codex, ["-sread-only", "-aon-request"]))
            XCTAssertEqual(try p.context(session: same).evidence.first?.status, .observed(false))
            let config = try XCTUnwrap(Session.match(.codex, ["-c", "sandbox_mode='danger-full-access'"]))
            XCTAssertEqual(try p.context(session: config).evidence.first?.status, .observed(false))
            try p.apply(Data("sandbox_mode='danger-full-access'\napproval_policy='never'".utf8), source)
            let safe = try XCTUnwrap(Session.match(.codex, ["--sandbox=read-only"]))
            XCTAssertTrue(try p.context(session: safe).evidence.first!.status.unknown)
            let yolo = Session.match(.codex, ["--yolo"])
            XCTAssertEqual(try p.context(session: yolo).evidence.first?.status, .observed(true))
        }
    }
}

private extension Session.Flag {
    static let never = Self.codex(sandbox: nil, approval: "never", reviewer: nil)
    static let fullAccess = Self.codex(sandbox: "danger-full-access", approval: nil, reviewer: nil)
    static let fullAndNever = Self.codex(sandbox: "danger-full-access", approval: "never", reviewer: nil)
    static let readOnlyNever = Self.codex(sandbox: "read-only", approval: "never", reviewer: nil)
    static let workspaceNever = Self.codex(sandbox: "workspace-write", approval: "never", reviewer: nil)
}

extension AgentTests {
    func testCodexExecReviewerAndRequirements() throws {
        for args in [["exec", "--approvals-reviewer", "auto-review"],
                     ["exec", "resume", "--last", "--approvals-reviewer=auto_review"],
                     ["exec", "fork", "--approvals-reviewer=auto-review"]] {
            let session = try XCTUnwrap(Session.match(.codex, args))
            let context = try CodexPolicy().context(session: session)
            XCTAssertEqual(context.evidence.first?.status, .classifier)
            XCTAssertEqual(context.evidence.first?.source.kind, .session)
        }
        let user = try XCTUnwrap(Session.match(.codex, ["exec", "--approvals-reviewer=user"]))
        XCTAssertEqual(try CodexPolicy().context(session: user).evidence.first?.status, .observed(false))
        let resume = try XCTUnwrap(Session.match(.codex, ["exec", "--approvals-reviewer=user", "resume",
                                                         "--last", "--approvals-reviewer=auto-review"]))
        XCTAssertEqual(try CodexPolicy().context(session: resume).evidence.first?.status, .classifier)
        XCTAssertNil(Session.match(.codex, ["exec", "--service-tier", "flex"]))
        XCTAssertEqual(Session.match(.codex, ["exec", "--approvals-reviewer=other"])?.flag, .uncertain)
        var restricted = CodexPolicy()
        try restricted.applyRequirements(system: Data("allowed_approvals_reviewers=['user']".utf8), mdm: nil)
        XCTAssertEqual(try restricted.context().evidence.first?.status, .observed(false))
    }

    func testCodexReviewerProjectChangeAndOldReminder() throws {
        let old = try codexWithUserReviewer()
        let sudo = Evidence(.passwordlessHighImpactRule, .user, .observed(true), source: Source(.sudo))
        func row(_ context: AgentContext) -> Finding { Finding(.administrator, context, facts: [sudo]) }
        let saved = try XCTUnwrap(Tool.real(row(old)).reminder)
        let muted = AllowedRisks(version: 1, records: [saved])
        let current = try CodexPolicy().context()
        let limited = Evidence(.passwordlessHighImpactRule, .user, .limitedRule, source: Source(.sudo))
        XCTAssertEqual(Finding(.administrator, old, facts: [limited]).state, .normal)
        XCTAssertEqual(Finding(.administrator, current, facts: [limited]).state, .unknown)
        let base = row(current)
        XCTAssertEqual(muted.state(Tool.real(base).reminder), .changed)
        var explicit = CodexPolicy()
        try explicit.apply(Data("approvals_reviewer='auto_review'".utf8), .projectCodex)
        var same = row(try explicit.context(project: "/project"))
        XCTAssertNil(ProjectChange.compare(&same, to: base))
        try explicit.apply(Data("sandbox_mode='danger-full-access'".utf8), .projectCodex)
        XCTAssertEqual(muted.state(Tool.real(row(try explicit.context())).reminder), .changed)
        var full = row(try explicit.context(project: "/project"))
        XCTAssertEqual(ProjectChange.compare(&full, to: base), .wider)
        XCTAssertEqual(muted.state(Tool.real(full).reminder), .active)
    }
}
