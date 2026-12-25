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
        XCTAssertEqual(skill.automaticCommands, ["codex": "yes"])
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
        XCTAssertEqual(Set(object.keys), ["schemaVersion", "version", "checkedAt", "complete", "skills", "access", "system"])
        XCTAssertEqual(object["schemaVersion"] as? Int, 1)
        XCTAssertEqual(report.skills.count, 2)
        for value in [string, report.text(color: false)] {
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
        let content = try XCTUnwrap(filtered["structuredContent"] as? MCP.Object)
        XCTAssertEqual((content["skills"] as? [MCP.Object])?.count, 0)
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
}
