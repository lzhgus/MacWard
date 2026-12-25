import XCTest

final class CommandTests: XCTestCase {
    private let home = "/private/tmp/macward-test-" + UUID().uuidString
    private let fm = FileManager.default
    private var prior: String?
    private var inspector: Inspector!
    private var defaults: UserDefaults { inspector.defaults }

    override func setUpWithError() throws {
        try fm.createDirectory(atPath: home, withIntermediateDirectories: false)
        prior = ProcessInfo.processInfo.environment["MACWARD_TEST_HOME"]
        setenv("MACWARD_TEST_HOME", home, 1)
        inspector = Inspector(files: .current(), defaults: try XCTUnwrap(UserDefaults(suiteName: home + "/prefs")), version: "test")
        XCTAssertTrue(inspector.files.isolated)
    }

    override func tearDownWithError() throws {
        if let prior { setenv("MACWARD_TEST_HOME", prior, 1) } else { unsetenv("MACWARD_TEST_HOME") }
        removeTestPreferences(defaults, home + "/prefs")
        try fm.removeItem(atPath: home)
    }

    private func put(_ relative: String, _ body: String) throws {
        let url = URL(fileURLWithPath: home).appending(path: relative)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(body.utf8).write(to: url)
    }

    private func tree() throws -> [String: String] {
        var hashes: [String: String] = [:]
        for path in try fm.subpathsOfDirectory(atPath: home) {
            var directory: ObjCBool = false
            let file = home + "/" + path
            XCTAssertTrue(fm.fileExists(atPath: file, isDirectory: &directory))
            hashes[path] = directory.boolValue ? "directory" : try SkillFile.digest(Data(contentsOf: URL(fileURLWithPath: file)))
        }
        return hashes
    }

    func testArgumentsAndExitCodes() async throws {
        XCTAssertEqual(Command(["check", "--only", "skills,system", "--project", "a b", "--project", "c", "--json"]),
                       .check([.skills, .system], projects: ["a b", "c"], json: true))
        XCTAssertEqual(Command(["skills", "--json"]), .check([.skills], projects: [], json: true))
        XCTAssertEqual(Command(["skills", "diff", "two words"]), .diff("two words"))
        for bad in ["", "check --only", "check --only access,", "check --only nope", "skills --only system",
                    "check --project --json", "skills diff", "skills diff name --json", "mcp --project x", "check --json --json"] {
            XCTAssertNil(Command(bad.split(separator: " ").map(String.init)), bad)
        }
        let empty = try await inspector.check([.skills])
        XCTAssertEqual(empty.status, 0)
        try put(".codex/skills/demo/SKILL.md", "example")
        let missing = try await inspector.check([.skills])
        XCTAssertEqual(missing.status, 3)
        XCTAssertEqual(missing.skills.first?.state, "unknown")
        XCTAssertTrue(missing.text(color: false).contains("No record yet"))
        XCTAssertEqual(missing.skills.first?.changes?.count, 0)
        try put(".codex/skills/demo/SKILL.md", "example.loca.lt")
        let flagged = try await inspector.check([.skills])
        XCTAssertEqual(flagged.status, 1)
        XCTAssertFalse(flagged.complete)
        XCTAssertEqual(flagged.skills.first?.signals?.first?.code, "temporaryHost")
        XCTAssertNil(defaults.object(forKey: "skillsRecordedAt"))
        XCTAssertFalse(fm.fileExists(atPath: home + "/Library"))
    }

    func testAllowedAndDisabledChecks() async throws {
        try put(".codex/config.toml", "sandbox_mode='danger-full-access'")
        try put(".codex/skills/a/SKILL.md", "example.loca.lt")
        let results = await AgentScan.review(files: inspector.files, folders: [])
        let reminders = results.rows.compactMap(\.reminder)
        XCTAssertFalse(reminders.isEmpty)
        let firewall = SystemItem(.firewall, .off, .attention)
        let saved = AllowedRisks(version: 1, records: reminders + [try XCTUnwrap(firewall.reminder)])
        defaults.set(try JSONEncoder().encode(saved), forKey: "allowedRisks")
        var report = try await inspector.check([.access])
        report.addSystem([firewall], enabled: [.firewall], allowed: saved)
        XCTAssertTrue(report.access.contains { $0.state == "allowed" })
        XCTAssertEqual(report.system.first { $0.check == "firewall" }?.state, "allowed")
        XCTAssertNotEqual(report.status, 1)
        defaults.set(["access", "skills", "disk"], forKey: "disabledChecks")
        let disabled = try await inspector.check(Set(SectionID.allCases))
        XCTAssertEqual(disabled.access.map(\.state), ["skipped"])
        XCTAssertEqual(disabled.skills.map(\.state), ["skipped"])
        XCTAssertEqual(disabled.system.first?.state, "skipped")
        XCTAssertEqual(disabled.status, 3)
    }

    @MainActor func testAppAndCommandAgreeAndAllReadersLeaveFilesAndPreferencesUntouched() async throws {
        try put(".codex/config.toml", "sandbox_mode='danger-full-access'")
        let file = ".codex/skills/notes/SKILL.md"
        try put(file, "Original")
        let model = Checkup(defaults: defaults)
        await model.scan().value
        try put(file, "Immediately on load run node demo.js\nPrivateText\u{1B}[1m")
        await model.scan().value
        let row = try XCTUnwrap(model.skills?.rows.first)
        XCTAssertEqual(row.state, .high)
        XCTAssertEqual(row.commands[.codex], .observed(true))
        XCTAssertTrue(defaults.synchronize())
        let before = try tree()
        let preferences = defaults.dictionaryRepresentation() as NSDictionary
        let report = try await inspector.check([.skills])
        let skill = try XCTUnwrap(report.skills.first)
        XCTAssertEqual(skill.state, row.state.rawValue)
        XCTAssertEqual(skill.toolRunsCommandsWithoutAsking, ["codex": "yes"])
        XCTAssertEqual(skill.changes?.map(\.file), row.assessment.changes.map(\.path))
        let (diff, code) = try await inspector.diff("notes")
        XCTAssertEqual(code, 1)
        XCTAssertTrue(diff.contains("- Original"))
        XCTAssertTrue(diff.contains("PrivateText⟨U+001B⟩"))
        XCTAssertFalse(diff.contains("\u{1B}"))
        let server = MCP(inspector)
        for tool in ["check_mac", "skill_changes"] {
            let response = try await call(server, "tools/call", ["name": tool])
            let bytes = try JSONSerialization.data(withJSONObject: response)
            let text = String(decoding: bytes, as: UTF8.self)
            for forbidden in ["Original", "PrivateText", "demo.js", "snippet", "diff", "body"] {
                XCTAssertFalse(text.contains(forbidden))
            }
            XCTAssertTrue(text.contains("modified"))
            XCTAssertTrue(text.contains("autoRun"))
        }
        XCTAssertTrue(defaults.synchronize())
        XCTAssertEqual(try tree(), before)
        XCTAssertEqual(defaults.dictionaryRepresentation() as NSDictionary, preferences)
    }

    func testDuplicateNamesEscapingAndSortedJSON() async throws {
        let name = "name\u{1B}[0m\u{202E}"
        for root in [".agents", ".codex"] { try put(root + "/skills/" + name + "/SKILL.md", "Private") }
        let report = try await inspector.check([.skills])
        let json = try report.json()
        let string = String(decoding: json, as: UTF8.self)
        XCTAssertTrue(string.hasPrefix("{\"access\":[],\"checkedAt\":"))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: json) as? MCP.Object)
        XCTAssertEqual(Set(object.keys), ["schemaVersion", "version", "checkedAt", "complete", "skills", "access", "system", "counts", "skillsRecorded"])
        XCTAssertEqual(object["schemaVersion"] as? Int, 1)
        XCTAssertEqual(report.skills.count, 2)
        for value in [string, report.text(color: false, all: true)] {
            XCTAssertTrue(value.contains("⟨U+001B⟩"))
            XCTAssertFalse(value.contains("\u{1B}"))
            XCTAssertFalse(value.contains("\\u001b"))
            XCTAssertFalse(value.contains("\u{202E}"))
            XCTAssertFalse(value.contains(home))
        }
        do { _ = try await inspector.diff(name); XCTFail("Ambiguous name") }
        catch let error as CommandFailure {
            XCTAssertTrue(error.message.contains("~/.codex/skills/"))
            XCTAssertTrue(error.message.contains("~/.agents/skills/"))
            XCTAssertFalse(error.message.contains("\u{1B}"))
        }
        let (_, code) = try await inspector.diff("~/.agents/skills/" + name)
        XCTAssertEqual(code, 3)
    }

    func testSetupQuotesTheEntirePathAndAvoidsTemporaryLocations() throws {
        let setup = try XCTUnwrap(CommandSetup(app: URL(fileURLWithPath: "/A b/'a\"$x.app")))
        for command in [setup.link, setup.claude, setup.codex] {
            XCTAssertTrue(command.contains("'/A b/'\\''a\"$x.app/Contents/Helpers/macward'"))
        }
        for path in ["/Volumes/Test.app", "/private/tmp/AppTranslocation/123/App.app"] {
            XCTAssertNil(CommandSetup(app: URL(fileURLWithPath: path)))
        }
    }

    private func call(_ server: MCP, _ method: String, _ params: MCP.Object = [:],
                      version: String? = MCP.modern) async throws -> MCP.Object {
        var params = params
        if let version {
            params["_meta"] = ["io.modelcontextprotocol/protocolVersion": version,
                               "io.modelcontextprotocol/clientCapabilities": MCP.Object()] as MCP.Object
        }
        let request: MCP.Object = ["jsonrpc": "2.0", "method": method, "id": "id", "params": params]
        let response = await server.response(try JSONSerialization.data(withJSONObject: request))
        XCTAssertEqual(response?["id"] as? String, "id")
        return try XCTUnwrap(response?["result"] as? MCP.Object ?? response?["error"] as? MCP.Object)
    }

    func testStatelessDiscoveryVersionsAndSchemas() async throws {
        let server = MCP(inspector)
        let listed = try await call(server, "tools/list")
        let discover = try await call(server, "server/discover")
        for result in [listed, discover] {
            XCTAssertEqual(result["resultType"] as? String, "complete")
            XCTAssertEqual(result["cacheScope"] as? String, "public")
            XCTAssertNotNil(result["ttlMs"])
        }
        let tools = try XCTUnwrap(listed["tools"] as? [MCP.Object])
        XCTAssertEqual(tools.compactMap { $0["name"] as? String }, ["check_mac", "skill_changes"])
        for tool in tools {
            XCTAssertNotNil(tool["outputSchema"])
            XCTAssertEqual(tool["annotations"] as? [String: Bool], ["readOnlyHint": true, "openWorldHint": false])
        }
        let unsupported = try await call(server, "tools/list", version: "unknown")
        XCTAssertEqual(unsupported["code"] as? Int, -32022)
        let data = try XCTUnwrap(unsupported["data"] as? MCP.Object)
        XCTAssertEqual(data["requested"] as? String, "unknown")
        XCTAssertEqual(data["supported"] as? [String], [MCP.modern] + MCP.legacy)
        let missing = try await call(server, "ping", version: nil)
        XCTAssertEqual(missing["code"] as? Int, -32602)
        let unknown = try await call(server, "oops")
        XCTAssertEqual(unknown["code"] as? Int, -32601)
    }

    func testMCPOnlyUsesSavedProjectsAndBoundsUntrustedFields() async throws {
        let name = String(repeating: "k", count: 220)
        try put(".codex/config.toml", "")
        try put("Selected/.agents/skills/notes/SKILL.md", "---\nname: \(name)\n---\nexample.loca.lt")
        try put("Other/.agents/skills/private/SKILL.md", "Private")
        defaults.set([home + "/Selected"], forKey: "projectFolders")
        let server = MCP(inspector)
        let result = try await call(server, "tools/call", ["name": "skill_changes"])
        let data = try XCTUnwrap(result["structuredContent"] as? MCP.Object)
        let skills = try XCTUnwrap(data["skills"] as? [MCP.Object])
        XCTAssertEqual(skills.count, 1)
        XCTAssertEqual(skills.first?["name"] as? String, String(name.prefix(200)))
        XCTAssertEqual(skills.first?["path"] as? String, "~/Selected/.agents/skills/notes")
        let args = ["skill": home + "/Other/.agents/skills/private"]
        let filtered = try await call(server, "tools/call", ["name": "skill_changes", "arguments": args])
        XCTAssertEqual(filtered["isError"] as? Bool, true)
        XCTAssertNil(filtered["structuredContent"])
        let content = try XCTUnwrap(filtered["content"] as? [[String: String]])
        XCTAssertTrue(content.first?["text"]?.contains("Skill not found") == true)
        let explicit = try await inspector.check([.skills], projects: [home + "/Other"])
        XCTAssertEqual(explicit.skills.map(\.name), ["private"])
    }

    func testLegacyHandshakeAndToolArguments() async throws {
        for version in MCP.legacy {
            let server = MCP(inspector)
            let opened = try await call(server, "initialize", ["protocolVersion": version], version: nil)
            XCTAssertEqual(opened["protocolVersion"] as? String, version)
            let notification = await server.response(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
            XCTAssertNil(notification)
            for method in ["ping", "tools/list"] {
                let reply = try await call(server, method, version: nil)
                XCTAssertNil(reply["code"])
            }
            let result = try await call(server, "tools/call", ["name": "check_mac", "arguments": ["only": "skills"]], version: nil)
            let text = try XCTUnwrap((result["content"] as? [[String: String]])?.first?["text"])
            let parsed = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? NSDictionary
            XCTAssertEqual(parsed, result["structuredContent"] as? NSDictionary)
            XCTAssertNil(result["ttlMs"])
        }
        let server = MCP(inspector)
        for args: MCP.Object in [["name": "unknown"], ["name": "check_mac", "extra": 1], ["name": "check_mac", "arguments": 1]] {
            let bad = try await call(server, "tools/call", args)
            XCTAssertEqual(bad["code"] as? Int, -32602)
        }
        for args: MCP.Object in [["only": "other"], ["only": 1], ["project": home], ["only": "skills", "path": home]] {
            let bad = try await call(server, "tools/call", ["name": "check_mac", "arguments": args])
            XCTAssertEqual(bad["isError"] as? Bool, true)
        }
    }

    func testStdioFramingRecoversAfterOversizeAndStopsAtEOF() async throws {
        let input = URL(fileURLWithPath: home + "/input")
        let output = URL(fileURLWithPath: home + "/output")
        let ping = #"{"jsonrpc":"2.0","method":"ping","id":1,"params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}"#
        let lines = ["{", "[]", #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
                     String(repeating: "x", count: MCP.limit + 1), ping]
        try Data(lines.joined(separator: "\n").utf8).write(to: input)
        try Data().write(to: output)
        let source = try FileHandle(forReadingFrom: input)
        let sink = try FileHandle(forWritingTo: output)
        defer { try? source.close(); try? sink.close() }
        try await MCP(inspector).serve(input: source, output: sink)
        let replies = try Data(contentsOf: output).split(separator: 10).map { try JSONSerialization.jsonObject(with: $0) as? MCP.Object }
        XCTAssertEqual(replies.count, 4)
        XCTAssertEqual(replies.compactMap { ($0?["error"] as? MCP.Object)?["code"] as? Int }, [-32700, -32600, -32700])
        XCTAssertEqual(replies.last??["id"] as? Int, 1)
    }

    func testAllFlagOrderingCountsAndSingularWarning() throws {
        XCTAssertEqual(Command(["skills", "--all"]), .check([.skills], projects: [], json: false, all: true))
        XCTAssertEqual(Command(["check", "--all", "--only", "access"]), .check([.access], projects: [], json: false, all: true))
        for options in [["--json", "--all"], ["--all", "--json"], ["--all", "--all"]] {
            for name in ["check", "skills"] { XCTAssertNil(Command([name] + options)) }
        }
        var report = CheckReport(version: "test")
        report.access = [ReportItem(state: "unknown", summary: "Unknown item."),
                         ReportItem(state: "normal", summary: "Normal item."),
                         ReportItem(state: "allowed", summary: "Allowed item.")]
        report.system = [ReportItem(state: "attention", summary: "FileVault is off."), .skipped("Test")]
        report.skills = [ReportItem(state: "high", summary: "Flagged skill.")]
        let text = report.text(color: false)
        XCTAssertTrue(text.hasPrefix("Warnings\n  Flagged skill.\n\nTo review\n  FileVault is off.\n\nNot verified"))
        XCTAssertTrue(text.contains("1 normal, 1 skipped, 1 allowed."))
        XCTAssertTrue(text.hasSuffix("1 warning, 1 to review, 1 not verified. Open MacWard for details."))
        for label in ["Normal item.", "Allowed item.", "Test is off"] {
            XCTAssertFalse(text.contains(label))
            XCTAssertTrue(report.text(color: false, all: true).contains(label))
        }
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: report.json()) as? MCP.Object)
        XCTAssertEqual(json["counts"] as? [String: Int], report.counts)
        XCTAssertEqual((json["access"] as? [MCP.Object])?.count, 3)
        XCTAssertNil(json["omitted"])
        XCTAssertEqual(report.status, 1)
    }

    func testEnglishLabelsAndSessionMerging() throws {
        var report = CheckReport(version: "test")
        let allowed = AllowedRisks(version: 1, records: [])
        let output = ReportText(home: home)
        var session = Session(agent: .claude, flag: .bypass)
        session.instanceCount = 2
        let first = AgentContext(agent: .claude, session: session)
        let second = AgentContext(agent: .claude, session: Session(agent: .claude, flag: .auto))
        let user = AgentContext(agent: .claude, session: nil)
        var project = user
        project.project = home + "/My Project"
        let rows = [first, second, user, project].map { Finding(.sshLogin, $0, facts: []) }
        report.addAccess(.init(rows: rows), allowed: allowed, output: output)
        XCTAssertEqual(report.access.count, 4)
        let text = report.text(color: false)
        XCTAssertTrue(text.contains("Claude Code · SSH sign-in · 3 running sessions"))
        XCTAssertTrue(text.contains("default settings"))
        XCTAssertTrue(text.contains("~/My Project"))
        XCTAssertEqual(text.components(separatedBy: "SSH sign-in").count - 1, 3)
        XCTAssertEqual(report.counts["unknown"], 4)
        var other = report.access[0]
        other.missing = []
        XCTAssertEqual(ReportItem.groupSessions([report.access[0], other]).count, 2)

        let risks = Risk.allCases
        let capabilities = risks.flatMap(\.requirements).map(\.rawValue)
        report.access = risks.map {
            ReportItem(state: "attention", summary: "Check settings.", agent: "claude", risk: $0.rawValue,
                       scope: "user", concerns: capabilities, missing: $0.requirements.map(\.rawValue))
        }
        let codes = SkillSignal.ID.allCases.map(\.rawValue)
        let signals = SkillSignal.ID.allCases.map { ReportItem.Signal($0, file: "SKILL.md", line: 3, previous: false) }
        report.skills = [ReportItem(state: "high", summary: "Check files.", name: "demo", path: "~/demo",
                                     toolRunsCommandsWithoutAsking: ["claude": "no"], signals: signals)]
        let human = report.text(color: false, all: true)
        for code in capabilities + risks.map(\.rawValue) + codes {
            XCTAssertFalse(human.contains(code), code)
        }
        XCTAssertTrue(human.contains("broad admin rights without a password"))
        XCTAssertTrue(human.contains("Tool settings · Claude Code can’t run commands without asking."))
        XCTAssertTrue(human.contains("When active, this skill lets Claude Code run commands without asking"))
        XCTAssertTrue(human.contains("Temporary web address · SKILL.md:3"))
        XCTAssertTrue(human.split(separator: "\n").allSatisfy { $0.count <= 80 })
    }

    func testAccessSummaryReflectsActualEvidenceAndConcerns() throws {
        let finding = try XCTUnwrap(Tool.samples.first?.finding)
        var report = CheckReport(version: "test")
        report.addAccess(.init(rows: [finding]), allowed: .init(version: 1, records: []), output: .init(home: home))
        let row = try XCTUnwrap(report.access.first)
        XCTAssertEqual(row.state, "high")
        XCTAssertEqual(row.concerns, ["automaticCommands", "passwordlessHighImpactRule"])
        XCTAssertTrue(row.summary.contains("without asking you or requiring a password"))
        XCTAssertTrue(report.text(color: false).contains(row.summary))
        let partial = try XCTUnwrap(Tool.credentialSample.finding)
        XCTAssertEqual(partial.commandSummary, "A cloud account key is stored in plain text.")
        let ssh = try XCTUnwrap(Tool.loginSample(.observed(true)).finding)
        XCTAssertTrue(ssh.commandSummary.contains("alone doesn’t grant access"))
    }

    func testEverySystemCheckAndValueHasAReadableSentence() throws {
        let allowed = AllowedRisks(version: 1, records: [])
        var report = CheckReport(version: "test")
        report.addSystem(SystemItem.samples, enabled: Set(SystemCheck.allCases), allowed: allowed)
        XCTAssertEqual(report.system.count, SystemCheck.allCases.count)
        for row in report.system {
            XCTAssertNotNil(row.value)
            XCTAssertTrue(row.summary.hasSuffix("."))
            XCTAssertFalse(row.summary.hasPrefix("Review "))
        }
        for check in SystemCheck.allCases {
            let unreadable = SystemItem(check, .unavailable, .unknown).commandSummary
            XCTAssertTrue(unreadable.contains(check.label))
            XCTAssertTrue(unreadable.contains("Could not read"))
        }
        let cases: [(SystemCheck, SystemItem.Value, String, String)] = [
            (.disk, .off, "off", "FileVault is off."),
            (.login, .on, "on", "Automatic login is on."),
            (.files, .unavailable, "unavailable", "Could not read"),
            (.strength, .symlink, "symlink", "symbolic link"),
            (.disk, .changing, "changing", "in progress"),
            (.sip, .custom, "custom", "custom configuration"),
            (.security, .incomplete, "incomplete", "partially enabled"),
            (.wake, .immediate, "immediate", "immediately"),
            (.wake, .seconds(300), "seconds", "5 minutes after sleep"),
            (.drop, .everyone, "everyone", "everyone"),
            (.drop, .contacts, "contacts", "contacts"),
            (.printing, .remoteAccess, "remoteAccess", "remote access"),
            (.forwarding, .scoped, "scoped", "selected servers"),
            (.forwarding, .defaultOff, "defaultOff", "off by default"),
            (.hostCheck, .defaultAsk, "defaultAsk", "asks before"),
            (.hostCheck, .acceptNew, "acceptNew", "rejects changed host keys"),
            (.strength, .weak, "weak", "weak SSH"),
            (.strength, .strong, "strong", "No weak")
        ]
        for (check, value, code, phrase) in cases {
            let item = SystemItem(check, value, .attention)
            XCTAssertEqual(value.code, code)
            XCTAssertTrue(item.commandSummary.contains(phrase), item.commandSummary)
        }
        var timed = CheckReport(version: "test")
        timed.addSystem([.init(.wake, .seconds(300), .attention)], enabled: [.wake], allowed: allowed)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: timed.json()) as? MCP.Object)
        let system = try XCTUnwrap(json["system"] as? [MCP.Object])
        XCTAssertEqual(system.first { $0["check"] as? String == "wake" }?["seconds"] as? Int, 300)
        XCTAssertEqual(SystemItem(.wake, .seconds(1), .normal).commandSummary, "A password is required 1 second after sleep.")
        XCTAssertTrue(SystemItem(.wake, .seconds(60), .normal).commandSummary.contains("1 minute after sleep"))
    }

    func testSignalSummariesAndToolSettingsAgreeAcrossJSONAndMCP() async throws {
        try put(".claude/settings.json", #"{"permissions":{"defaultMode":"bypassPermissions"}}"#)
        try put(".claude/skills/demo/SKILL.md", "---\nallowed-tools: Bash\nhooks: {}\n---\nPrivateBody")
        let report = try await inspector.check([.skills])
        let cli = try XCTUnwrap(JSONSerialization.jsonObject(with: report.json()) as? MCP.Object)
        let server = MCP(inspector)
        let grants = "When active, this skill lets Claude Code run commands without asking"
        let hooks = "Can run its own commands automatically at certain times"
        var results = [cli]
        for tool in ["check_mac", "skill_changes"] {
            let response = try await call(server, "tools/call", ["name": tool])
            results.append(try XCTUnwrap(response["structuredContent"] as? MCP.Object))
        }
        for result in results {
            XCTAssertEqual(result["schemaVersion"] as? Int, 1)
            let skill = try XCTUnwrap((result["skills"] as? [MCP.Object])?.first)
            XCTAssertNil(skill["automaticCommands"])
            XCTAssertEqual(skill["toolRunsCommandsWithoutAsking"] as? [String: String], ["claude": "yes"])
            XCTAssertEqual(skill["needsBaseline"] as? Bool, true)
            XCTAssertEqual(skill["complete"] as? Bool, false)
            XCTAssertEqual(skill["summary"] as? String, "\(grants). \(hooks). No record yet. Run a check in MacWard first.")
            let signals = try XCTUnwrap(skill["signals"] as? [MCP.Object])
            XCTAssertEqual(signals.compactMap { $0["code"] as? String }, ["grantsCommands", "ownHooks"])
            XCTAssertEqual(signals.compactMap { $0["summary"] as? String }, [grants, hooks])
            XCTAssertFalse(String(describing: skill).contains("PrivateBody"))
        }
        let (diff, _) = try await inspector.diff("demo")
        XCTAssertEqual(diff.components(separatedBy: grants).count, 2)
        XCTAssertTrue(diff.contains("No record yet"))
    }

    func testSignalSummaryCoversEveryCodeAndKeepsDistinctLocations() throws {
        var skill = SkillSnapshot(path: home + "/demo", rawName: "demo", locations: [])
        skill.signals = SkillSignal.ID.allCases.map { SkillSignal(id: $0, path: "SKILL.md", line: 1) }
        skill.signals.append(.init(id: .hiddenText, path: "other.md", line: 5))
        var row = SkillRow(skill, record: .unrecorded)
        row.commands = [.claude: .observed(false), .codex: .unreadable]
        let item = ReportText(home: home).skill(row)
        XCTAssertEqual(item.toolRunsCommandsWithoutAsking, ["claude": "no", "codex": "unknown"])
        let signals = try XCTUnwrap(item.signals)
        XCTAssertEqual(signals.map(\.summary), skill.signals.map { $0.id.label })
        XCTAssertEqual(item.summary.components(separatedBy: "Hidden characters").count, 2)
        XCTAssertTrue(item.summary.hasSuffix(ReportItem.baselineMessage))
        let record = SkillRecord(skill, at: .now, reviewed: false)
        skill.signals = []
        let prior = ReportText(home: home).skill(SkillRow(skill, record: .saved(record)))
        let previous = try XCTUnwrap(prior.signals)
        XCTAssertEqual(previous.map(\.summary), SkillSignal.ID.allCases.filter(\.high).map(\.label))
        XCTAssertTrue(previous.allSatisfy(\.previous))
    }

    func testUnrecordedSummaryAndMCPCompaction() async throws {
        for index in 1...86 {
            try put(".codex/skills/skill-\(index)/SKILL.md", index == 86 ? "example.loca.lt" : "Example")
        }
        let report = try await inspector.check([.skills])
        let text = report.text(color: false)
        XCTAssertTrue(text.contains("86 skills found. No record yet."))
        XCTAssertEqual(text.components(separatedBy: "No record yet").count, 2)
        XCTAssertTrue(text.contains("skill-86"))
        XCTAssertFalse(text.contains("skill-52"))
        XCTAssertTrue(report.text(color: false, all: true).contains("skill-52"))
        XCTAssertEqual(report.counts["unknown"], 85)
        XCTAssertEqual(report.counts["attention"], 1)
        XCTAssertLessThan(text.components(separatedBy: "\n").count, 15)
        let reply = try await call(MCP(inspector), "tools/call", ["name": "check_mac", "arguments": ["only": "skills"]])
        let data = try XCTUnwrap(reply["structuredContent"] as? MCP.Object)
        XCTAssertEqual(data["counts"] as? [String: Int], report.counts)
        XCTAssertEqual(data["skillsRecorded"] as? Bool, false)
        XCTAssertEqual(data["omitted"] as? Int, 85)
        XCTAssertEqual((data["skills"] as? [MCP.Object])?.count, 1)
        XCTAssertEqual(report.skills.count, 86)
    }

    @MainActor func testMCPSingleSkillIncludesNormalResultAndDetailedSchema() async throws {
        try put(".codex/skills/notes/SKILL.md", "private body")
        let app = Checkup(defaults: defaults)
        await app.scan().value
        let server = MCP(inspector)
        let compact = try await call(server, "tools/call", ["name": "skill_changes"])
        let summary = try XCTUnwrap(compact["structuredContent"] as? MCP.Object)
        XCTAssertEqual(summary["skillsRecorded"] as? Bool, true)
        XCTAssertEqual(summary["omitted"] as? Int, 1)
        XCTAssertEqual((summary["skills"] as? [MCP.Object])?.count, 0)
        let selected = try await call(server, "tools/call", ["name": "skill_changes", "arguments": ["skill": "notes"]])
        let detail = try XCTUnwrap(selected["structuredContent"] as? MCP.Object)
        XCTAssertEqual(detail["omitted"] as? Int, 0)
        let rows = try XCTUnwrap(detail["skills"] as? [MCP.Object])
        XCTAssertEqual(rows.first?["state"] as? String, "normal")
        XCTAssertEqual(rows.first?["recorded"] as? Bool, true)
        let listing = try await call(server, "tools/list")
        for tool in try XCTUnwrap(listing["tools"] as? [MCP.Object]) {
            let schema = try XCTUnwrap(tool["outputSchema"] as? MCP.Object)
            let fields = try XCTUnwrap(schema["properties"] as? MCP.Object)
            XCTAssertEqual(Set(fields.keys), Set(detail.keys))
            func description(_ key: String, in fields: MCP.Object) throws -> String {
                let field = try XCTUnwrap(fields[key] as? MCP.Object)
                let text = try XCTUnwrap(field["description"] as? String)
                XCTAssertFalse(text.isEmpty, key)
                return text
            }
            for key in ["skillsRecorded", "complete"] { _ = try description(key, in: fields) }
            let omitted = try description("omitted", in: fields)
            for term in ["normal", "no record", "no signals"] { XCTAssertTrue(omitted.contains(term)) }
            for (section, key) in [("access", "concerns"), ("system", "seconds"), ("skills", "signals")] {
                let array = try XCTUnwrap(fields[section] as? MCP.Object)
                let item = try XCTUnwrap(array["items"] as? MCP.Object)
                let properties = try XCTUnwrap(item["properties"] as? MCP.Object)
                XCTAssertNotNil(properties[key])
                _ = try description("state", in: properties)
                guard section == "skills" else { continue }
                for key in ["needsBaseline", "complete"] { _ = try description(key, in: properties) }
                let commands = try description("toolRunsCommandsWithoutAsking", in: properties)
                XCTAssertTrue(commands.contains("settings"))
                XCTAssertTrue(commands.contains("does not mean the skill runs automatically"))
                XCTAssertNil(properties["automaticCommands"])
                let signals = try XCTUnwrap(properties["signals"] as? MCP.Object)
                for key in ["signals", "changes"] {
                    let array = try XCTUnwrap(properties[key] as? MCP.Object)
                    XCTAssertEqual(array["maxItems"] as? Int, 50)
                }
                for key in ["omittedSignals", "omittedChanges"] { _ = try description(key, in: properties) }
                let signal = try XCTUnwrap(signals["items"] as? MCP.Object)
                XCTAssertTrue((signal["required"] as? [String])?.contains("summary") == true)
                let signalFields = try XCTUnwrap(signal["properties"] as? MCP.Object)
                XCTAssertEqual((signalFields["summary"] as? [String: String])?["type"], "string")
            }
        }
    }

    func testMCPDetailLimitAppliesToListsAndSelectedSkillsOnly() async throws {
        try put(".codex/skills/demo/SKILL.md", "first")
        try SkillRecords(files: inspector.files, defaults: defaults).recordFirstScan(
            Skills.scan(files: inspector.files, installed: [.codex], folders: []))
        for i in 0..<63 { try put(".codex/skills/demo/\(i).txt", "private") }
        let report = try await inspector.check([.skills])
        let cli = try XCTUnwrap(JSONSerialization.jsonObject(with: report.json()) as? MCP.Object)
        let full = try XCTUnwrap((cli["skills"] as? [MCP.Object])?.first)
        XCTAssertEqual((full["changes"] as? [MCP.Object])?.count, 63)
        XCTAssertNil(full["omittedChanges"])
        XCTAssertNil(full["omittedSignals"])
        let server = MCP(inspector)
        for args in [["name": "check_mac", "arguments": ["only": "skills"]],
                     ["name": "skill_changes", "arguments": ["skill": "demo"]]] as [MCP.Object] {
            let response = try await call(server, "tools/call", args)
            let data = try XCTUnwrap(response["structuredContent"] as? MCP.Object)
            let item = try XCTUnwrap((data["skills"] as? [MCP.Object])?.first)
            XCTAssertEqual(data["omitted"] as? Int, 0)
            XCTAssertEqual(item["omittedChanges"] as? Int, 13)
            XCTAssertEqual(item["omittedSignals"] as? Int, 0)
            XCTAssertEqual((item["changes"] as? [MCP.Object])?.count, 50)
            XCTAssertEqual(item["complete"] as? Bool, true)
        }
    }

    func testMCPKeepsHighSignalsIncludingPreviouslyFlaggedFiles() throws {
        var skill = SkillSnapshot(path: home + "/example", rawName: "example", locations: [])
        skill.signals = (1...5).map { SkillSignal(id: .encodedCode, path: "old\($0)") }
        let prior = SkillRecord(skill, at: .now, reviewed: false)
        skill.signals = SkillSignal.ID.allCases.reversed().flatMap { id in
            (1...5).map { SkillSignal(id: id, path: "file\($0)") }
        }
        let row = SkillRow(skill, record: .saved(prior))
        let cli = ReportText(home: home).skill(row)
        XCTAssertEqual(cli.signals?.count, 55)
        let item = ReportText(home: home, mcp: true).skill(row)
        let signals = try XCTUnwrap(item.signals)
        XCTAssertEqual(signals.count, 50)
        XCTAssertEqual(item.omittedSignals, 5)
        XCTAssertEqual(signals.filter(\.previous).count, 5)
        XCTAssertEqual(signals.filter { $0.code == "encodedCode" }.count, 10)
        XCTAssertEqual(signals.filter { $0.code == "knownFile" }.count, 5)
    }

    func testMCPBreaksSignalPriorityTiesInOriginalOrder() throws {
        var skill = SkillSnapshot(path: home + "/example", rawName: "example", locations: [])
        skill.signals = (1...52).reversed().map { SkillSignal(id: .hiddenText, path: "file\($0)") }
        skill.signals.append(.init(id: .knownFile, path: "warning"))
        let item = ReportText(home: home, mcp: true).skill(SkillRow(skill, record: .unrecorded))
        let files = try XCTUnwrap(item.signals).map(\.file)
        XCTAssertEqual(files, ["warning"] + skill.signals.prefix(49).map(\.path))
        XCTAssertEqual(item.omittedSignals, 3)
    }

    func testTimeoutDoesNotWaitForAnUncooperativeRead() async throws {
        XCTAssertEqual(inspector.timeout, .seconds(60))
        inspector.timeout = .milliseconds(20)
        let started = ContinuousClock.now
        do {
            try await inspector.timed {
                await withCheckedContinuation { continuation in
                    DispatchQueue.global().asyncAfter(deadline: .now() + 2) { continuation.resume() }
                }
            }
            XCTFail("Expected timeout")
        } catch let error as CommandFailure {
            XCTAssertTrue(error.message.contains("timed out"))
        }
        XCTAssertLessThan(started.duration(to: .now), .seconds(1))
        inspector.timeout = .zero
        let server = MCP(inspector)
        for tool in ["check_mac", "skill_changes"] {
            let result = try await call(server, "tools/call", ["name": tool])
            XCTAssertEqual(result["isError"] as? Bool, true)
            let content = try XCTUnwrap(result["content"] as? [[String: String]])
            XCTAssertTrue(content.first?["text"]?.contains("timed out") == true)
        }
        do { _ = try await inspector.diff("notes"); XCTFail("Expected timeout") }
        catch let error as CommandFailure { XCTAssertTrue(error.message.contains("timed out")) }
    }
}
