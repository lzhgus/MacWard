import XCTest

final class MoreAgentTests: XCTestCase {
    private var home: URL!
    private var project: String { home.appendingPathComponent("project").path }

    override func setUpWithError() throws {
        home = URL(fileURLWithPath: "/private/tmp").appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(atPath: project + "/.git", withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: home)
    }

    private func files(_ env: [String: String] = [:]) -> LocalFiles {
        LocalFiles(home: home.path, isolated: true, environment: env)
    }

    private func write(_ relative: String, _ text: String = "{}") throws {
        let url = home.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func install(_ agent: Agent, hops: Int = 1) throws {
        let package = try XCTUnwrap(agent.packages.first)
        let version = agent == .pi ? RuleReview.pi : RuleReview.gemini
        let dir = ".local/lib/node_modules/\(package)"
        try write(dir + "/package.json", "{\"name\":\"\(package)\",\"version\":\"\(version)\"}")
        try write(dir + "/index.js")
        let bin = home.appendingPathComponent(".local/bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        for i in 0..<hops {
            let link = bin.appendingPathComponent(i == 0 ? agent.command : "\(agent.command)-\(i)")
            let target = i == hops - 1 ? "../lib/node_modules/\(package)/index.js" : "\(agent.command)-\(i + 1)"
            try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: target)
        }
    }

    private func context(_ agent: Agent, _ args: [String] = [], env: [String: String] = [:]) -> AgentContext {
        .load(agent, files: files(env), session: Session.match(agent, args, environment: env))
    }

    private func fact(_ ctx: AgentContext, _ cap: Capability) -> SourceStatus? {
        ctx.evidence.first { $0.capability == cap }?.status
    }

    private func finding(_ risk: Risk, _ ctx: AgentContext, local: Bool = true) -> Finding {
        let fact = risk.requirements.last!
        return Finding(risk, ctx, facts: [Evidence(fact, .user, .observed(local), source: Source(.sample),
                                                  target: risk == .freshPackage ? "npm" : nil)])
    }

    func testPiDefaultAndRestrictedTools() throws {
        let defaults = context(.pi)
        for risk in Risk.allCases { XCTAssertEqual(finding(risk, defaults).state, .high) }
        try write(".pi/agent/settings.json", #"{"defaultTools":["-bash","+grep"]}"#)
        let restricted = context(.pi)
        XCTAssertEqual(fact(restricted, .automaticCommands), .observed(false))
        XCTAssertEqual(fact(restricted, .automaticRead), .observed(true))
        XCTAssertEqual(fact(restricted, .automaticInstall), .observed(false))
        try write(".pi/agent/settings.json", #"{"defaultTools":[]}"#)
        XCTAssertEqual(fact(context(.pi), .automaticRead), .observed(false))
        XCTAssertEqual(fact(context(.pi, ["-t", "+bash"]), .automaticCommands), .observed(true))
        XCTAssertEqual(fact(context(.pi, ["--tools=grep"]), .automaticRead), .observed(true))
    }

    func testPiSessionSelectionAndApprovalOnlyMeansProjectTrust() throws {
        for flag in ["-a", "--approve", "-na", "--no-approve"] {
            XCTAssertNil(Session.match(.pi, [flag]))
            XCTAssertEqual(fact(context(.pi, [flag, "-t", "read"]), .automaticCommands), .observed(false))
        }
        for flag in ["-nt", "-nbt", "--no-tools", "--no-builtin-tools"] {
            let ctx = context(.pi, [flag])
            XCTAssertEqual(fact(ctx, .automaticRead), .observed(false))
            XCTAssertEqual(fact(ctx, .automaticCommands), .observed(false))
        }
        for args in [["-xt", "bash"], ["--exclude-tools=b*"], ["-t", "read,bash", "-xt", "bash"], ["--tools=-bash"]] {
            XCTAssertEqual(fact(context(.pi, args), .automaticCommands), .observed(false))
        }
        XCTAssertEqual(fact(context(.pi, ["-t", "bash"]), .automaticRead), .observed(true))
        XCTAssertNil(Session.match(.pi, ["--", "-nt"]))
        XCTAssertEqual(Session.match(.pi, ["-t", "read,+bash"])?.flag, .uncertain)
        XCTAssertEqual(Session.match(.pi, ["-t", "unknown"])?.flag, .uncertain)
    }

    func testPiExtensionsCapAllWarningsAndRespectProjectTrust() throws {
        try write(".pi/agent/settings.json")
        try write("project/.pi/extensions/example.ts", "synthetic")
        try write(".pi/agent/trust.json", "{\"\(project)\":false}")
        func review() -> ProjectReview { ProjectReview(project, base: files(), agents: [.pi], installers: []) }
        XCTAssertEqual(finding(.administrator, try XCTUnwrap(review().contexts.first)).state, .high)
        try write(".pi/agent/trust.json", "{\"\(home.path)\":true}")
        let ext = try XCTUnwrap(review().contexts.first)
        for risk in Risk.allCases { XCTAssertEqual(finding(risk, ext).state, .attention) }
        try write("project/.pi/settings.json", #"{"defaultTools":["read"]}"#)
        XCTAssertEqual(fact(try XCTUnwrap(review().contexts.first), .automaticCommands), .observed(false))
        try write(".pi/agent/extensions/example.ts")
        for risk in Risk.allCases { XCTAssertEqual(finding(risk, context(.pi)).state, .attention) }
    }

    func testInvalidSettingsCannotPassEvenWhenLocalRiskAbsent() throws {
        for (agent, path, invalid) in [(Agent.pi, ".pi/agent/settings.json", #"{"defaultTools":["mystery"]}"#),
                                       (.gemini, ".gemini/settings.json", #"{"general":{"defaultApprovalMode":"yolo"}}"#)] {
            for value in ["{", "[]", #"{"a":1,"a":2}"#, invalid] {
                try write(path, value)
                let ctx = context(agent)
                for risk in Risk.allCases {
                    XCTAssertEqual(finding(risk, ctx, local: false).state, .unknown)
                }
            }
        }
        for text in [#"{"tools":{"sandbox":"other"}}"#, #"{"tools":{"allowed":"bash"}}"#,
                     #"{"security":{"disableYoloMode":1}}"#, #"{"context":{"includeDirectories":[0]}}"#] {
            try write(".gemini/settings.json", text)
            XCTAssertEqual(finding(.administrator, context(.gemini)).state, .unknown)
        }
    }

    func testRedirectedSettingsNeverReadOrRetained() throws {
        for (agent, keys) in [(Agent.pi, ["PI_CODING_AGENT_DIR"]),
                              (.gemini, ["GEMINI_CLI_HOME", "GEMINI_CLI_SYSTEM_SETTINGS_PATH",
                                         "GEMINI_CLI_SYSTEM_DEFAULTS_PATH", "GEMINI_CLI_TRUSTED_FOLDERS_PATH"])] {
            for key in keys {
                let env = [key: "/unreadable/secret"]
                XCTAssertEqual(Session.match(agent, [], environment: env)?.flag, .uncertain)
                let ctx = context(agent, env: env)
                XCTAssertEqual(finding(.cloudCredential, ctx, local: false).state, .unknown)
                XCTAssertFalse(String(reflecting: ctx).contains("secret"))
            }
        }
        XCTAssertEqual(Session.match(.pi, ["--agent-dir=/other"])?.flag, .uncertain)
        XCTAssertEqual(Session.match(.pi, ["--agent-dir", "/other", "-t", "bash"])?.flag, .uncertain)
    }

    func testGeminiApprovalModesAndSandbox() throws {
        try install(.gemini)
        for mode in ["default", "auto_edit", "plan"] {
            try write(".gemini/settings.json", "{\"general\":{\"defaultApprovalMode\":\"\(mode)\"}}")
            let ctx = context(.gemini)
            XCTAssertEqual(fact(ctx, .automaticCommands), .observed(false))
            XCTAssertEqual(finding(.cloudCredential, ctx, local: false).state, .normal)
            XCTAssertEqual(finding(.administrator, ctx, local: false).state, mode == "auto_edit" ? .attention : .normal)
        }
        try write(".gemini/settings.json")
        for args in [["--yolo"], ["-y"], ["--approval-mode", "yolo"], ["--approval-mode=yolo"]] {
            let ctx = context(.gemini, args)
            XCTAssertEqual(fact(ctx, .automaticCommands), .observed(true))
            for risk in Risk.allCases { XCTAssertEqual(finding(risk, ctx).state, .high) }
            let open = context(.gemini, args + ["--no-sandbox"])
            for risk in Risk.allCases { XCTAssertEqual(finding(risk, open).state, .high) }
        }
        XCTAssertEqual(Session.match(.gemini, ["--approval-mode", "new"])?.flag, .uncertain)
        XCTAssertEqual(Session.match(.gemini, ["-y", "--approval-mode=plan"])?.flag, .uncertain)
        try write(".gemini/settings.json", #"{"security":{"disableYoloMode":true}}"#)
        XCTAssertNotEqual(fact(context(.gemini, ["-y"]), .automaticCommands), .observed(true))
    }

    func testGeminiPoliciesAndExtraDirectoriesAreReviewOnly() throws {
        try write(".gemini/settings.json", #"{"tools":{"allowed":["secret"]},"context":{"includeDirectories":["secret"]}}"#)
        let ctx = context(.gemini)
        XCTAssertEqual(finding(.administrator, ctx, local: false).state, .attention)
        XCTAssertEqual(finding(.cloudCredential, ctx, local: false).state, .attention)
        XCTAssertFalse(String(reflecting: ctx).contains("secret"))
        try write(".gemini/settings.json")
        try write("project/.gemini/policies/ignored.toml")
        for args in [["--policy", "secret"], ["--admin-policy=secret"], ["--allowed-tools", "secret"]] {
            let row = finding(.administrator, context(.gemini, args), local: false)
            XCTAssertEqual(row.state, .attention)
            XCTAssertFalse(String(reflecting: row).contains("secret"))
        }
        XCTAssertEqual(finding(.cloudCredential, context(.gemini, ["--include-directories", "secret"]), local: false).state, .attention)
        for path in [".gemini/policies", "Library/Application Support/GeminiCli/policies"] {
            let file = path + "/rules.toml"
            try write(file, "secret")
            XCTAssertEqual(finding(.administrator, context(.gemini)).state, .attention)
            try FileManager.default.removeItem(at: home.appendingPathComponent(file))
        }
    }

    func testGeminiTrustAndLayerOrder() throws {
        try install(.gemini)
        let base = "Library/Application Support/GeminiCli/"
        try write(base + "system-defaults.json", #"{"general":{"defaultApprovalMode":"auto_edit"}}"#)
        try write(".gemini/settings.json", #"{"general":{"defaultApprovalMode":"plan"}}"#)
        try write("project/.gemini/settings.json", #"{"tools":{"allowed":["x"]}}"#)
        func review(_ env: [String: String] = [:]) -> ProjectReview {
            ProjectReview(project, base: files(env), agents: [.gemini], installers: [])
        }
        func state(_ env: [String: String] = [:]) throws -> CheckState {
            finding(.administrator, try XCTUnwrap(review(env).contexts.first), local: false).state
        }
        XCTAssertTrue(review().notices.contains(.trust(.gemini)))
        XCTAssertEqual(try state(), .normal)
        try write(".gemini/trustedFolders.json", "{\"\(project)\":\"DO_NOT_TRUST\"}")
        XCTAssertEqual(try state(), .normal)
        XCTAssertEqual(try state(["GEMINI_CLI_TRUST_WORKSPACE":"true"]), .attention)
        try write(".gemini/trustedFolders.json", "{\"\(home.path)\":\"TRUST_FOLDER\"}")
        XCTAssertEqual(try state(), .attention)
        try write(base + "settings.json", #"{"tools":{"allowed":[]}}"#)
        XCTAssertEqual(try state(), .normal)
        try write(base + "settings.json", #"{"tools":{"sandbox":false}}"#)
        XCTAssertEqual(finding(.administrator, context(.gemini, ["-y"])).state, .high)
        XCTAssertNotEqual(finding(.administrator, context(.gemini, ["-y"], env: ["GEMINI_SANDBOX":"true"])).state, .high)
        XCTAssertEqual(finding(.administrator, context(.gemini, ["-y", "-s"], env: ["GEMINI_SANDBOX":"false"])).state, .high)
    }

    func testUnsupportedToolsAreInformationalAndDoNotImplyGemini() async throws {
        let empty = await AgentScan.review(files: files(), folders: [])
        XCTAssertTrue(empty.rows.isEmpty)
        XCTAssertTrue(empty.uncheckedTools.isEmpty)
        for path in ["Applications/Antigravity.app", ".grok/bin/grok", ".config/opencode/opencode.json",
                     ".copilot/settings.json", ".kimi-code/config.toml", "Applications/Zed.app", ".cline/data/globalState.json"] {
            try write(path, "not settings")
        }
        let result = await AgentScan.review(files: files(), folders: [])
        XCTAssertEqual(result.uncheckedTools, ["Antigravity App", "Grok Build", "OpenCode", "Copilot CLI", "Kimi Code", "Zed", "Cline"])
        XCTAssertTrue(result.rows.isEmpty)
        var baseline = IssueBaseline([:])
        XCTAssertEqual(baseline.compare(tools: result.rows.map(Tool.real), settings: [], allowed: AllowedRisks(version: 1, records: [])), 0)
        XCTAssertTrue(baseline.levels?.isEmpty == true)
    }

    func testVersionsAndScriptEntryPoints() throws {
        XCTAssertEqual(RuleReview.pi, "1.11.0")
        XCTAssertEqual(RuleReview.gemini, "0.74.1")
        XCTAssertEqual(Calendar(identifier: .gregorian).dateComponents([.year, .month, .day], from: RuleReview.date),
                       DateComponents(year: 2026, month: 12, day: 23))
        for (agent, package, reviewed, later) in [
            (Agent.pi, "@earendil-works/pi-coding-agent", "1.11.0", "1.12.0"),
            (.gemini, "@google/gemini-cli", "0.74.1", "0.75.0")
        ] {
            let root = ".local/lib/node_modules/\(package)"
            try write(root + "/index.js")
            let entry = home.appendingPathComponent(".local/bin/\(agent.command)")
            try FileManager.default.createDirectory(at: entry.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(atPath: entry.path, withDestinationPath: "../lib/node_modules/\(package)/index.js")
            XCTAssertTrue(files().installed(agent))
            XCTAssertEqual(Session.script(["/bin/node", entry.path])?.0, agent)
            XCTAssertEqual(Session.script(["/bin/node", "/\(root)/index.js"])?.0, agent)
            for version in [reviewed, later] {
                try write(root + "/package.json", "{\"name\":\"\(package)\",\"version\":\"\(version)\"}")
                let base = context(agent)
                let local = try XCTUnwrap(ProjectReview(project, base: files(), agents: [agent], installers: []).contexts.first)
                let session = context(agent, agent == .pi ? ["-nt"] : ["--approval-mode=plan"])
                for ctx in [base, session, local] {
                    XCTAssertEqual(finding(.cloudCredential, ctx, local: false).state, version == later ? .unknown : .normal)
                }
                let open = context(agent, agent == .pi ? ["-t", "bash"] : ["-y", "--no-sandbox"])
                XCTAssertEqual(finding(.administrator, open).state, .high)
            }
        }
    }

    func testNewToolsHaveSeparateBaselinesAndNoFixes() throws {
        let rows = [finding(.administrator, context(.pi)), finding(.administrator, context(.gemini, ["--yolo", "--no-sandbox"]))]
        var baseline = IssueBaseline([:])
        XCTAssertEqual(baseline.compare(tools: rows.map(Tool.real), settings: [], allowed: AllowedRisks(version: 1, records: [])), 2)
        XCTAssertEqual(baseline.levels?.count, 2)
        let a = try XCTUnwrap(Tool.real(rows[0]).reminder)
        let b = try XCTUnwrap(Tool.real(rows[1]).reminder)
        XCTAssertFalse(a.covers(b))
        for row in rows {
            for fix in Fix.allCases { XCTAssertNil(row.fixState(fix)) }
        }
        for agent in [Agent.pi, .gemini] {
            XCTAssertNil(finding(.freshPackage, context(agent)).fixState(.npm))
        }
    }

    func testPiProjectAndSessionOverrides() async throws {
        try write(".pi/agent/settings.json", #"{"defaultProjectTrust":"always","defaultTools":["read"]}"#)
        try write("project/.pi/settings.json", #"{"defaultTools":["bash"]}"#)
        let result = await AgentScan.review(files: files(), folders: [project])
        XCTAssertTrue(result.rows.contains { $0.scope.folder == project && $0.agent == .pi && $0.difference == .wider })
        try write(".pi/agent/trust.json", "{\"\(project)\":false}")
        let skipped = await AgentScan.review(files: files(), folders: [project])
        XCTAssertFalse(skipped.rows.contains { $0.scope.folder == project })
        XCTAssertTrue(skipped.projects.first?.notices.contains(.trust(.pi)) == true)
        try write(".pi/agent/trust.json", "{\"\(project)\":null,\"\(home.path)\":true}")
        try write(".pi/agent/settings.json", #"{"defaultProjectTrust":"never","defaultTools":["read"]}"#)
        let inherited = try XCTUnwrap(ProjectReview(project, base: files(), agents: [.pi], installers: []).contexts.first)
        XCTAssertEqual(fact(inherited, .automaticCommands), .observed(true))
        XCTAssertEqual(fact(context(.pi, ["-t", "*", "-xt", "bash"]), .automaticCommands), .observed(false))
        XCTAssertEqual(fact(context(.pi, ["-t", "+bash,-read"]), .automaticCommands), .observed(true))
    }

    func testGeminiFolderTrustAndRules() async throws {
        try install(.gemini)
        try write(".gemini/settings.json", #"{"security":{"folderTrust":{"enabled":false}}}"#)
        try write("project/.gemini/settings.json", #"{"context":{"includeDirectories":["x"]}}"#)
        let result = await AgentScan.review(files: files(), folders: [project])
        XCTAssertTrue(result.rows.contains { $0.scope.folder == project && $0.review == .directories && $0.state == .attention })
        let skipped = await AgentScan.review(files: files(["GEMINI_CLI_TRUST_WORKSPACE":"false"]), folders: [project])
        XCTAssertFalse(skipped.rows.contains { $0.scope.folder == project })
        try write(".gemini/settings.json")
        try write(".gemini/trustedFolders.json", "{\"\(project)\":\"TRUST_FOLDER\"}")
        try write("project/.gemini/settings.json", #"{"general":{"defaultApprovalMode":"invalid"}}"#)
        XCTAssertEqual(ProjectReview(project, base: files(), agents: [.gemini], installers: []).issues, [.settings(.gemini)])
        try write(".gemini/policies/unrelated.txt")
        try write("project/.gemini/policies/policy.toml")
        XCTAssertEqual(finding(.administrator, context(.gemini), local: false).state, .normal)
        try write("Library/Application Support/GeminiCli/policies/policy")
        XCTAssertEqual(finding(.administrator, context(.gemini), local: false).state, .attention)
    }

    func testPolicyFailuresAndExtensionLimits() throws {
        try write(".pi/agent/settings.json", #"{"defaultProjectTrust":"invalid"}"#)
        XCTAssertEqual(finding(.administrator, context(.pi), local: false).state, .unknown)
        try write(".pi/agent/settings.json", #"{"defaultTools":["read"]}"#)
        let url = home.appendingPathComponent(".pi/agent/extensions")
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: home)
        XCTAssertEqual(finding(.cloudCredential, context(.pi), local: false).state, .unknown)
        try write(".gemini/settings.json")
        try FileManager.default.createSymbolicLink(at: home.appendingPathComponent(".gemini/policies"), withDestinationURL: home)
        XCTAssertEqual(finding(.administrator, context(.gemini), local: false).state, .unknown)
    }

    func testGeminiUntrustedFolderDoesNotAutoApprove() throws {
        try install(.gemini)
        try write(".gemini/settings.json", #"{"tools":{"allowed":["all"]},"general":{"defaultApprovalMode":"auto_edit"}}"#)
        try write(".gemini/trustedFolders.json", "{\"\(home.path)\":\"TRUST_FOLDER\",\"\(project)\":\"DO_NOT_TRUST\"}")
        try write("project/.gemini/settings.json", #"{"tools":{"allowed":["all"]}}"#)
        let review = ProjectReview(project, base: files(), agents: [.gemini], installers: [])
        XCTAssertEqual(finding(.administrator, try XCTUnwrap(review.contexts.first), local: false).state, .normal)
        XCTAssertEqual(finding(.administrator, context(.gemini), local: false).state, .attention)
    }

    func testToolDetectionFromBinariesWithoutSettings() async throws {
        for name in ["pi", "gemini", "opencode", "copilot", "kimi", "cline"] {
            let file = ".local/bin/" + name
            try write(file)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: home.appendingPathComponent(file).path)
        }
        let result = await AgentScan.review(files: files(), folders: [])
        XCTAssertTrue(result.rows.isEmpty)
        try write(".pi/agent/settings.json")
        try write(".gemini/settings.json")
        XCTAssertTrue(files().installed(.pi))
        XCTAssertTrue(files().installed(.gemini))
        XCTAssertEqual(result.uncheckedTools, ["OpenCode", "Copilot CLI", "Kimi Code", "Cline"])
    }

    func testGeminiAliasesAndSandboxPrecedence() throws {
        for args in [["-yp", "example"], ["--approvalMode=yolo"], ["--approvalMode", "yolo"],
                     ["--sandbox", "false", "-y"], ["-ys", "false"], ["-y", "--sandbox=false"]] {
            XCTAssertEqual(finding(.administrator, context(.gemini, args)).state, .high, "\(args)")
        }
        for args in [["-ys"], ["-sy"], ["-y", "--sandbox", "true"], ["-y", "-s"]] {
            let bounded = context(.gemini, args)
            XCTAssertEqual(fact(bounded, .automaticCommands), .observed(true))
            for risk in Risk.allCases { XCTAssertNotEqual(finding(risk, bounded).state, .high) }
            XCTAssertEqual(finding(.administrator, context(.gemini, args, env: ["GEMINI_SANDBOX":"false"])).state, .high)
        }
        for args in [["-yz"], ["--approvalMode=unknown"], ["--sandbox=unknown", "-y"], ["-ys", "--no-sandbox"]] {
            XCTAssertEqual(Session.match(.gemini, args)?.flag, .uncertain)
        }
        try write(".gemini/settings.json", #"{"tools":{"sandbox":true}}"#)
        XCTAssertNotEqual(finding(.administrator, context(.gemini, ["--yolo"])).state, .high)
        XCTAssertEqual(finding(.administrator, context(.gemini, ["-y", "-s"], env: ["GEMINI_SANDBOX":"0"])).state, .high)
        XCTAssertNotEqual(finding(.administrator, context(.gemini, ["-y", "--no-sandbox"], env: ["GEMINI_SANDBOX":"true"])).state, .high)
    }

    func testPiExtensionsFromSettingsAndSession() throws {
        for key in ["extensions", "packages"] {
            let config = "{\"defaultTools\":[],\"\(key)\":[\"synthetic\"]}"
            try write(".pi/agent/settings.json", config)
            for risk in Risk.allCases { XCTAssertEqual(finding(risk, context(.pi), local: false).state, .attention) }
            try write(".pi/agent/settings.json")
            try write("project/.pi/settings.json", config)
            for trusted in [false, true] {
                try write(".pi/agent/trust.json", "{\"\(project)\":\(trusted)}")
                let review = ProjectReview(project, base: files(), agents: [.pi], installers: [])
                let ctx = try XCTUnwrap(review.contexts.first)
                XCTAssertEqual(finding(.administrator, ctx).state, trusted ? .attention : .high)
            }
        }
        try write(".pi/agent/settings.json", #"{"extensions":["-builtin:mcp","+builtin:tool-search"]}"#)
        XCTAssertEqual(finding(.administrator, context(.pi)).state, .high)
        try write(".pi/agent/settings.json", #"{"packages":[{"source":"npm:synthetic"}]}"#)
        XCTAssertEqual(finding(.administrator, context(.pi)).state, .attention)
        try write(".pi/agent/settings.json")
        for args in [["-e", "synthetic"], ["--extension=synthetic"], ["--extension", "synthetic", "-t", "read"]] {
            let session = context(.pi, args)
            XCTAssertFalse(String(reflecting: session).contains("synthetic"))
            for risk in Risk.allCases { XCTAssertEqual(finding(risk, session).state, .attention) }
        }
    }

    func testPiMCPIsPresenceOnlyAndScoped() throws {
        try install(.pi)
        try write("project/.pi/mcp.json", "deliberately not JSON")
        for trusted in [false, true] {
            try write(".pi/agent/trust.json", "{\"\(project)\":\(trusted)}")
            let review = ProjectReview(project, base: files(), agents: [.pi], installers: [])
            let ctx = try XCTUnwrap(review.contexts.first)
            for risk in Risk.allCases { XCTAssertEqual(finding(risk, ctx).state, trusted ? .attention : .high) }
        }
        try write(".pi/agent/mcp.json", "not JSON")
        let local = files()
        let ctx = AgentContext.load(.pi, files: local)
        try write(".pi/agent/mcp.json", "different")
        XCTAssertTrue(local.unchanged())
        for risk in Risk.allCases {
            XCTAssertEqual(finding(risk, ctx, local: false).state, .normal)
            XCTAssertEqual(finding(risk, context(.pi, ["--no-mcp"])).state, .high)
            XCTAssertEqual(finding(risk, context(.pi, ["--no-mcp", "-e", "extra"])).state, .attention)
        }
    }

    func testMissingVersionAndLinkDepth() throws {
        for agent in [Agent.pi, .gemini] {
            let args = agent == .pi ? ["-nt"] : ["--approval-mode", "plan"]
            for ctx in [context(agent), context(agent, args)] {
                XCTAssertEqual(finding(.cloudCredential, ctx, local: false).state, .unknown)
            }
            try install(agent, hops: 8)
            XCTAssertTrue(files().installed(agent))
            XCTAssertEqual(finding(.cloudCredential, context(agent), local: false).state, .normal)
            let bin = home.appendingPathComponent(".local/bin")
            try FileManager.default.moveItem(at: bin.appendingPathComponent(agent.command), to: bin.appendingPathComponent(agent.command + "-0"))
            try FileManager.default.createSymbolicLink(atPath: bin.appendingPathComponent(agent.command).path, withDestinationPath: agent.command + "-0")
            XCTAssertNil(files().packageVersion(agent))
        }
    }

    func testGeminiTrustedMCPAndAdditionalInstallLocations() throws {
        try install(.gemini)
        for flag in [false, true] {
            try write(".gemini/settings.json", "{\"mcpServers\":{\"private-name\":{\"trust\":\(flag)}}}")
            let ctx = context(.gemini)
            XCTAssertEqual(finding(.administrator, ctx, local: false).state, flag ? .attention : .normal)
            XCTAssertFalse(String(reflecting: ctx).contains("private-name"))
        }
        try write(".gemini/settings.json", #"{"mcpServers":{"name":{"trust":"true"}}}"#)
        XCTAssertEqual(finding(.administrator, context(.gemini), local: false).state, .unknown)
        try write(".kimi-code/bin/kimi")
        try FileManager.default.createDirectory(at: home.appendingPathComponent("Applications/Cursor.app"), withIntermediateDirectories: true)
        XCTAssertEqual(Set(files().uncheckedTools), ["Kimi Code", "Cursor"])
    }

    func testTrustAndProjectErrorsAreNotManaged() throws {
        for (agent, trust, settings) in [(Agent.pi, ".pi/agent/trust.json", ".pi/settings.json"),
                                         (.gemini, ".gemini/trustedFolders.json", ".gemini/settings.json")] {
            func origin() -> Source.Kind? {
                let local = LocalFiles(home: home.path, isolated: true, project: project)
                return AgentContext.load(agent, files: local).evidence.first?.source.kind
            }
            try write(trust, "{")
            XCTAssertEqual(origin(), .configuration)
            try write(trust, "{\"\(project)\":\(agent == .pi ? "true" : "\"TRUST_FOLDER\"")}")
            try write("project/" + settings, "{")
            XCTAssertEqual(origin(), .configuration)
        }
    }

    func testToolSpecificAdvice() throws {
        try install(.gemini)
        let ctx = AgentContext.load(.gemini, files: files(), inside: Set(AgentContext.targets))
        let gemini = Tool.real(finding(.cloudCredential, ctx, local: false))
        XCTAssertFalse(String(reflecting: gemini.summary).contains("Claude Code"))
        let pi = Tool.real(finding(.cloudCredential, context(.pi)))
        XCTAssertTrue(String(reflecting: pi.steps[0]).contains("read"))
        XCTAssertTrue(String(reflecting: pi.steps[0]).contains("bash"))
    }

    func testPiMCPReviewIncludesAllFourRowsWithoutPackageManagers() async throws {
        try write(".pi/agent/settings.json", #"{"defaultProjectTrust":"always","defaultTools":[]}"#)
        try write("project/.pi/mcp.json", "not JSON")
        let projectScan = await AgentScan.review(files: files(), folders: [project])
        let changes = projectScan.rows.filter { $0.scope.folder == project && $0.state == .attention }
        XCTAssertEqual(Set(changes.map(\.risk)), Set(Risk.allCases))
        try write(".pi/agent/mcp.json", "not JSON")
        let defaults = await AgentScan.scan(files: files())
        XCTAssertEqual(Set(defaults.filter { $0.state == .attention }.map(\.risk)), Set(Risk.allCases))
    }

    func testGeminiEnvironmentOverridesAnAlreadyParsedSession() {
        let session = Session.match(.gemini, ["-y", "-s"])
        let ctx = AgentContext.load(.gemini, files: files(["GEMINI_SANDBOX":"false"]), session: session)
        XCTAssertEqual(finding(.administrator, ctx).state, .high)
    }

    func testGeminiCamelCasePermissions() {
        for flag in ["--allowedTools", "--adminPolicy"] {
            XCTAssertEqual(finding(.administrator, context(.gemini, [flag + "=fixture"])).review, .rules)
        }
        XCTAssertEqual(finding(.cloudCredential, context(.gemini, ["--includeDirectories", "fixture"])).review, .directories)
        for flag in ["--skipTrust", "--skip-trust"] {
            XCTAssertEqual(Session.match(.gemini, [flag])?.extraPermissions, true)
        }
    }

    func testVersionFromRunningPackageOnly() throws {
        for agent in [Agent.pi, .gemini] {
            let name = try XCTUnwrap(agent.packages.first)
            let root = ".nvm/synthetic/node_modules/" + name
            let script = home.appendingPathComponent(root + "/dist/cli.js").path
            let version = agent == .pi ? RuleReview.pi : RuleReview.gemini
            try write(root + "/package.json", "{\"name\":\"other\",\"version\":\"\(version)\"}")
            XCTAssertNil(files().packageVersion(agent, script: script))
            try write(root + "/package.json", "{\"name\":\"\(name)\",\"version\":\"\(version)\"}")
            let local = files()
            XCTAssertNil(local.packageVersion(agent))
            var session = try XCTUnwrap(Session.match(agent, agent == .pi ? ["-nt"] : ["--approval-mode=plan"]))
            session.packageVersion = local.packageVersion(agent, script: script)
            let ctx = AgentContext.load(agent, files: local, session: session)
            XCTAssertEqual(finding(.cloudCredential, ctx, local: false).state, .normal)
            XCTAssertFalse(String(reflecting: ctx).contains(script))
            XCTAssertEqual(finding(.cloudCredential, context(agent), local: false).state, .unknown)
        }
    }

    func testRunningCommandLinkOutsideFixedBins() throws {
        for agent in [Agent.pi, .gemini] {
            let name = try XCTUnwrap(agent.packages.first)
            let root = ".nvm/test/lib/node_modules/" + name
            let bin = home.appendingPathComponent(".nvm/test/bin")
            let path = bin.appendingPathComponent(agent.command).path
            try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
            try write(root + "/cli.js")
            try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: "../lib/node_modules/" + name + "/cli.js")
            try write(root + "/package.json", #"{"name":"other","version":"1.0.0"}"#)
            XCTAssertNil(files().packageVersion(agent, script: path))
            try write(root + "/package.json", "{\"name\":\"\(name)\",\"version\":\"1.0.0\"}")
            XCTAssertEqual(files().packageVersion(agent, script: path), "1.0.0")
            XCTAssertNil(files().packageVersion(agent))
            XCTAssertNil(files().packageVersion(agent, script: bin.path + "/../bin/" + agent.command))
        }
    }

    func testRunningCommandLinkRejectsUnsafeMetadata() throws {
        let name = try XCTUnwrap(Agent.gemini.packages.first)
        let metadata = "{\"name\":\"\(name)\",\"version\":\"1.0.0\"}"
        for kind in ["Downloads", "directory", "pipe", "oversize", "symlink"] {
            let root = kind + "/node_modules/" + name
            try write(root + "/cli.js")
            let manifest = home.appendingPathComponent(root + "/package.json")
            switch kind {
            case "pipe": XCTAssertEqual(mkfifo(manifest.path, 0o600), 0)
            case "directory": try FileManager.default.createDirectory(at: manifest, withIntermediateDirectories: false)
            case "oversize": try write(root + "/package.json", metadata + String(repeating: " ", count: LocalFiles.limit))
            case "symlink":
                try write("outside.json", metadata)
                try FileManager.default.createSymbolicLink(at: manifest, withDestinationURL: home.appendingPathComponent("outside.json"))
            default: try write(root + "/package.json", metadata)
            }
            let bin = home.appendingPathComponent("bin-" + kind)
            try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
            let path = bin.appendingPathComponent("gemini").path
            try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: "../" + root + "/cli.js")
            XCTAssertNil(files().packageVersion(.gemini, script: path))
        }
    }

    func testPiExtensionKeepsShortWaitingPeriodReview() throws {
        try install(.pi)
        try write(".pi/agent/extensions/fixture")
        let ctx = context(.pi)
        for minutes in [1, 720, 1439, 1440] {
            var source = Source(.configuration, .npmrc, field: .npmAge)
            source.minutes = Double(minutes)
            let wait = Evidence(.noWaitingPeriod, .user, .observed(false), source: source, target: "npm")
            XCTAssertEqual(Finding(.freshPackage, ctx, facts: [wait]).state, minutes < 1440 ? .attention : .normal)
        }
    }

    func testPiExtensionReviewRequiresWarningOrMissingBash() throws {
        try install(.pi)
        try write(".pi/agent/extensions/fixture")
        for risk in Risk.allCases {
            XCTAssertEqual(finding(risk, context(.pi), local: false).state, .normal)
            XCTAssertEqual(finding(risk, context(.pi)).state, .attention)
            XCTAssertEqual(finding(risk, context(.pi, ["-xt", "bash"]), local: false).state, .attention)
        }
    }

    func testPiBuiltinExclusionsAndPrecedence() throws {
        try write(".pi/agent/mcp.json")
        for entries in [["!builtin:mcp"], ["!builtin:*"], ["-builtin:mcp", "+builtin:mcp"], ["+builtin:mcp", "-builtin:mcp"]] {
            let values = entries.joined(separator: "\",\"")
            try write(".pi/agent/settings.json", "{\"extensions\":[\"\(values)\"]}")
            XCTAssertEqual(finding(.administrator, context(.pi)).state, .high)
        }
        try write(".pi/agent/settings.json", #"{"defaultProjectTrust":"always","extensions":["+builtin:mcp","!builtin:mcp"]}"#)
        XCTAssertEqual(finding(.administrator, context(.pi)).state, .attention)
        func projectState() throws -> CheckState {
            let local = try XCTUnwrap(ProjectReview(project, base: files(), agents: [.pi], installers: []).contexts.first)
            return finding(.administrator, local).state
        }
        try write("project/.pi/settings.json", #"{"extensions":["+builtin:mcp","!builtin:mcp"]}"#)
        XCTAssertEqual(try projectState(), .high)
        try write("project/.pi/settings.json", #"{"extensions":["-builtin:mcp","+builtin:mcp"]}"#)
        XCTAssertEqual(try projectState(), .attention)
    }

    func testBuiltinMCPDisabledAndProjectOverride() throws {
        try write(".pi/agent/mcp.json")
        try write(".pi/agent/settings.json", #"{"extensions":["-builtin:mcp"],"defaultProjectTrust":"always"}"#)
        XCTAssertEqual(finding(.administrator, context(.pi)).state, .high)
        try write("project/.pi/settings.json", #"{"extensions":["+builtin:mcp"]}"#)
        let local = try XCTUnwrap(ProjectReview(project, base: files(), agents: [.pi], installers: []).contexts.first)
        XCTAssertEqual(finding(.administrator, local).state, .attention)
    }

    func testOnlyEnvironmentSandboxSuppressesIdenticalResults() async throws {
        try install(.gemini)
        try write(".aws/credentials", "aws_secret_access_key = " + String(repeating: "abcdefghij", count: 4))
        let env = try XCTUnwrap(Session.match(.gemini, [], environment: ["GEMINI_SANDBOX":"false"]))
        let a = await AgentScan.review(files: files(), folders: [], running: [.gemini: [env.key:(env, [])]])
        XCTAssertFalse(a.rows.contains { $0.sessionFlag != nil })
        let b = await AgentScan.review(files: files(), folders: [], running: [.gemini: [env.key:(env, [.aws])]])
        XCTAssertTrue(b.rows.contains { $0.sessionFlag != nil })
    }
}
