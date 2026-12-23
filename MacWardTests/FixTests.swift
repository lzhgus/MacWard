import XCTest

final class FixTests: XCTestCase {
    private var home: URL!
    private var defaults: UserDefaults!
    private let domain = "/private/tmp/macward-test-" + UUID().uuidString
    private var editor: FixEditor { FixEditor(files: LocalFiles(home: home.path, isolated: true), defaults: defaults) }
    private var claude: URL { home.appendingPathComponent(".claude/settings.json") }
    private var npm: URL { home.appendingPathComponent(".npmrc") }

    private var preferences: URL { home.appendingPathComponent("Library/Preferences") }
    private var pnpmDir: URL { preferences.appendingPathComponent("pnpm") }
    private var pnpmRC: URL { pnpmDir.appendingPathComponent("rc") }

    override func setUpWithError() throws {
        home = URL(fileURLWithPath: "/private/tmp/macward-test-" + UUID().uuidString, isDirectory: true)
        defaults = UserDefaults(suiteName: domain)!
        try FileManager.default.createDirectory(at: preferences, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: claude.deletingLastPathComponent(), withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        removeTestPreferences(defaults, domain)
        try FileManager.default.removeItem(at: home)
    }

    private func write(_ text: String, to url: URL) throws {
        try Data(text.utf8).write(to: url)
    }

    func testModePreservesBytesMetadataAndUndoAfterRestart() throws {
        let original = "{\r\n \"permissions\" : { \"defaultMode\" : \"auto\", \"allow\":[] },\r\n \"env\":{\"token\":\"secret-fake\", \"array\":[1, {\"a\":\"}\\\"\"}]} }"
        try write(original, to: claude)
        XCTAssertEqual(chmod(claude.path, 0o640), 0)
        XCTAssertEqual(setxattr(claude.path, "org.macward.test", "abc", 3, 0, 0), 0)
        let plan = try editor.plan(.claude)
        XCTAssertEqual(try String(contentsOf: claude), original)
        try editor.commit(plan)
        XCTAssertEqual(try String(contentsOf: claude), original.replacingOccurrences(of: "\"auto\"", with: "\"default\""))
        let attributes = try FileManager.default.attributesOfItem(atPath: claude.path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o640)
        XCTAssertEqual(getxattr(claude.path, "org.macward.test", nil, 0, 0, 0), 3)
        let reopened = FixEditor(files: LocalFiles(home: home.path, isolated: true), defaults: UserDefaults(suiteName: domain)!)
        try reopened.commit(reopened.plan(.claude, undo: true))
        XCTAssertEqual(try String(contentsOf: claude), original)
    }

    func testMissingModeAndObjectRoundTrip() throws {
        for original in ["{  }", "{ \"permissions\": { } }", "{\"a\":true, \"permissions\":{\"deny\":[\"Read\"]}}", "{\"b\":2}\r\n"] {
            try write(original, to: claude)
            try editor.commit(editor.plan(.claude))
            try editor.commit(editor.plan(.claude, undo: true))
            XCTAssertEqual(try String(contentsOf: claude), original)
        }
    }

    func testNpmCRLFCommentsAndSingleKeyUndo() throws {
        let before = "; header\r\nmin-release-age = \"0\"  # comment\r\n//example/:_authToken=fake-secret\r\n"
        try write(before, to: npm)
        let plan = try editor.plan(.npm)
        try editor.commit(plan)
        let after = before.replacingOccurrences(of: "\"0\"", with: "\"1\"")
        XCTAssertEqual(try String(contentsOf: npm), after)
        let saved = try PropertyListSerialization.data(fromPropertyList: defaults.persistentDomain(forName: domain)!, format: .xml, options: 0)
        XCTAssertFalse(String(decoding: saved, as: UTF8.self).contains("fake-secret"))
        XCTAssertFalse(String(describing: plan).contains("fake-secret"))
        try write(after + "other=yes\r\n", to: npm)
        try editor.commit(editor.plan(.npm, undo: true))
        XCTAssertEqual(try String(contentsOf: npm), before + "other=yes\r\n")
    }

    func testNpmMissingKeyRestoresNoFinalNewline() throws {
        let original = "; comment\r\nignore-scripts=true"
        try write(original, to: npm)
        try editor.commit(editor.plan(.npm))
        XCTAssertTrue(try String(contentsOf: npm).contains("min-release-age=1\r\n"))
        try editor.commit(editor.plan(.npm, undo: true))
        XCTAssertEqual(try String(contentsOf: npm), original)
    }

    func testCreate0600AndUndoBothFiles() throws {
        for (kind, url) in [(Fix.claude, claude), (.npm, npm)] {
            try editor.commit(editor.plan(kind))
            let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            XCTAssertEqual(attrs[.posixPermissions] as? Int, 0o600)
            try editor.commit(editor.plan(kind, undo: true))
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        }
    }

    func testUndoKeepsNewContentAndRefusesChangedKey() throws {
        try editor.commit(editor.plan(.claude))
        try write("{\"permissions\":{\"defaultMode\":\"default\",\"deny\":[\"Read\"]}}", to: claude)
        try editor.commit(editor.plan(.claude, undo: true))
        XCTAssertEqual(try String(contentsOf: claude), "{\"permissions\":{\"deny\":[\"Read\"]}}")
        try editor.commit(editor.plan(.npm))
        try write("min-release-age=2", to: npm)
        XCTAssertThrowsError(try editor.plan(.npm, undo: true))
        XCTAssertEqual(try String(contentsOf: npm), "min-release-age=2")
    }

    func testMalformedOrDuplicateKeysAreRejected() throws {
        for bad in ["{", "[]", "{\"x\":1,\"\\u0078\":2}", "{\"permissions\":{\"defaultMode\":\"auto\",\"defaultMode\":\"auto\"}}",
                    "{\"permissions\":false}", "{\"extra\":[{\"a\":1,\"a\":2}]}"] {
            try write(bad, to: claude)
            XCTAssertThrowsError(try editor.plan(.claude))
        }
        for bad in ["a=2\na=1", "min-release-age=0\nmin-release-age=0", "bad line", "min-release-age=secret"] {
            try write(bad, to: npm)
            XCTAssertThrowsError(try editor.plan(.npm))
        }
    }

    func testUnsafeFilesAndParentsAreRejected() throws {
        let fm = FileManager.default
        try write("{}", to: claude)
        try fm.createSymbolicLink(at: npm, withDestinationURL: claude)
        XCTAssertThrowsError(try editor.plan(.npm))
        try fm.removeItem(at: npm)
        try fm.linkItem(at: claude, to: npm)
        XCTAssertThrowsError(try editor.plan(.claude))
        try fm.removeItem(at: npm)
        for mode: mode_t in [0o400, 0o1600, 0o2600, 0o4600] {
            XCTAssertEqual(chmod(claude.path, mode), 0)
            var info = stat()
            XCTAssertEqual(lstat(claude.path, &info), 0)
            // The OS can clear setuid/setgid on an unprivileged chmod.
            if info.st_mode & 0o7777 == mode { XCTAssertThrowsError(try editor.plan(.claude)) }
            info.st_mode = S_IFREG | mode
            XCTAssertFalse(FixEditor.safe(info))
        }
        XCTAssertEqual(chmod(claude.path, 0o600), 0)
        var info = stat()
        XCTAssertEqual(lstat(claude.path, &info), 0)
        info.st_flags |= UInt32(UF_IMMUTABLE)
        XCTAssertFalse(FixEditor.safe(info))
        info.st_flags = 0
        info.st_uid = getuid() + 1
        XCTAssertFalse(FixEditor.safe(info))
        let moved = home.appendingPathComponent("moved")
        try fm.moveItem(at: claude.deletingLastPathComponent(), to: moved)
        XCTAssertThrowsError(try editor.plan(.claude))
        try fm.createSymbolicLink(at: claude.deletingLastPathComponent(), withDestinationURL: moved)
        XCTAssertThrowsError(try editor.plan(.claude))
        try fm.createDirectory(at: npm, withIntermediateDirectories: false)
        XCTAssertThrowsError(try editor.plan(.npm))
    }

    func testStalePreviewAndFailedReplaceLeaveOriginalAlone() throws {
        try write("{}", to: claude)
        let plan = try editor.plan(.claude)
        try write("{ \"other\":true }", to: claude)
        XCTAssertThrowsError(try editor.commit(plan))
        let next = try editor.plan(.claude)
        XCTAssertThrowsError(try editor.commit(next, beforeReplace: { throw FixError.write }))
        XCTAssertEqual(try String(contentsOf: claude), "{ \"other\":true }")
        XCTAssertFalse(editor.hasUndo(.claude))
    }

    private func install(_ version: String = "11.21.3") throws {
        let bin = home.appendingPathComponent(".local/bin")
        let pkg = home.appendingPathComponent(".local/lib/node_modules/npm")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: pkg, withIntermediateDirectories: true)
        try write("{\"name\":\"npm\",\"version\":\"\(version)\"}", to: pkg.appendingPathComponent("package.json"))
        try FileManager.default.createSymbolicLink(atPath: bin.path + "/npm", withDestinationPath: pkg.path + "/bin/npm-cli.js")
        try FileManager.default.createSymbolicLink(atPath: bin.path + "/claude", withDestinationPath: "../versions/2.1.357")
    }

    @MainActor
    func testClaudeDefaultScanSkipsSudoWithoutCreatingAnIssue() async throws {
        try install()
        try write(#"{"permissions":{"defaultMode":"default"}}"#, to: claude)
        let project = home.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: project.appendingPathComponent(".git"), withIntermediateDirectories: true)
        let result = await AgentScan.review(files: editor.files, folders: [project.path])
        let row = try XCTUnwrap(result.rows.first { $0.agent == .claude && $0.scope == .user && $0.risk == .administrator })
        XCTAssertEqual(row.state, .normal)
        XCTAssertTrue(row.missing.isEmpty)
        XCTAssertTrue(row.evidence.contains { $0.capability == .passwordlessHighImpactRule && $0.status == .skipped })
        XCTAssertTrue(result.projects.first?.issues.isEmpty == true)
        XCTAssertFalse(result.rows.contains { $0.scope.folder != nil && $0.risk == .administrator })

        let model = Checkup(defaults: defaults)
        model.checkedAt = .now
        model.tools = [Tool.real(row)]
        XCTAssertEqual(model.normal, 1)
        XCTAssertEqual(model.unknown, 0)
        XCTAssertEqual(model.pending, 0)
        XCTAssertTrue(model.menuItems(.access).isEmpty)
        XCTAssertTrue(Priority.topThree(model.priorities).isEmpty)
        XCTAssertNil(model.tools.first?.reminder)
        var baseline = IssueBaseline([:])
        XCTAssertEqual(baseline.compare(tools: model.tools, settings: [], allowed: .load(defaults)), 0)
    }

    func testLosingEvidenceDoesNotImproveReview() throws {
        try install()
        try write(#"{"permissions":{"defaultMode":"bypassPermissions"}}"#, to: claude)
        let files = editor.files
        let context = AgentContext.load(.claude, files: files)
        let rule = Evidence(.passwordlessHighImpactRule, .user, .unreadable, source: Source(.sudo))
        let original = Finding(.administrator, context, facts: [rule])
        XCTAssertEqual(original.state, .attention)

        // With no other automatic commands, the rescan will skip sudo altogether.
        var rows = [original]
        FixPreview.add(to: &rows, files: files)
        XCTAssertNotNil(rows[0].fixes[.claude])

        // A bypass session still needs the unreadable rule. Review → unknown is not an improvement.
        let session = Session(agent: .claude, flag: .bypass)
        let running = AgentContext.load(.claude, files: files, session: session)
        rows = [original, Finding(.administrator, running, facts: [rule])]
        FixPreview.add(to: &rows, files: files)
        XCTAssertNil(rows[0].fixes[.claude])
    }

    func testPreviewBlocksWideAllowAndOldNpm() async throws {
        try install("11.9.0")
        try write("{\"permissions\":{\"allow\":[\"Bash(*)\"]}}", to: claude)
        let rows = await AgentScan.scan(files: editor.files)
        XCTAssertFalse(rows.isEmpty)
        XCTAssertTrue(rows.allSatisfy { $0.fixes.isEmpty })
        try write("{\"permissions\":{\"defaultMode\":\"bypassPermissions\"}}", to: claude)
        let old = await AgentScan.scan(files: editor.files)
        XCTAssertTrue(old.contains { $0.fixes[.claude] != nil })
        XCTAssertFalse(old.contains { $0.fixes[.npm] != nil })
    }

    func testPreviewAndRescanNoRealHomeOrManagedOverride() async throws {
        try install()
        let rows = await AgentScan.scan(files: editor.files)
        XCTAssertTrue(rows.contains { $0.fixes[.claude] != nil })
        let plan = try XCTUnwrap(rows.first { $0.risk == .freshPackage }?.fixes[.npm])
        XCTAssertFalse(FileManager.default.fileExists(atPath: npm.path))
        try editor.commit(plan)
        let after = await AgentScan.scan(files: editor.files)
        XCTAssertEqual(after.first { $0.risk == .freshPackage }?.state, .normal)
        let managed = home.appendingPathComponent("Library/Application Support/ClaudeCode")
        try FileManager.default.createDirectory(at: managed, withIntermediateDirectories: true)
        try write("{\"permissions\":{\"defaultMode\":\"auto\"}}", to: managed.appendingPathComponent("managed-settings.json"))
        let blocked = await AgentScan.scan(files: editor.files)
        XCTAssertFalse(blocked.contains { $0.fixes[.claude] != nil })
    }

    func testChangesDuringStagingAndNewFileRace() throws {
        try write("min-release-age=0", to: npm)
        let original = try editor.plan(.npm)
        XCTAssertThrowsError(try editor.commit(original, beforeReplace: {
            try write("other=yes", to: self.npm)
        }))
        XCTAssertEqual(try String(contentsOf: npm), "other=yes")
        let missing = try editor.plan(.claude)
        XCTAssertThrowsError(try editor.commit(missing, beforeReplace: {
            try self.write("{}", to: self.claude)
        }))
        XCTAssertEqual(try String(contentsOf: claude), "{}")
    }

    func testNpmOverridesAndInvalidValuesBlockTheEdit() throws {
        for entry in ["before=2030-01-01", "min-release-age-exclude[]=foo", "min-release-age=0\rbroken=1",
                      "min-release-age[]=1", "min-release-age=\u{0}"] {
            try write(entry, to: npm)
            XCTAssertThrowsError(try editor.plan(.npm))
        }
    }

    func testNoVersionOrActiveSessionDoesNotOfferFixes() throws {
        try write("{\"permissions\":{\"defaultMode\":\"auto\"}}", to: claude)
        let ctx = ClaudePolicy(mode: "auto").context(home: home.path)
        let session = ClaudePolicy(mode: "auto").context(home: home.path,
                         session: Session(agent: .claude, flag: .bypass))
        let key = Evidence(.unprotectedKey, .user, .observed(true), source: Source(.keys))
        var rows = [Finding(.sshLogin, ctx, facts: [key]), Finding(.sshLogin, session, facts: [key])]
        FixPreview.add(to: &rows, files: editor.files)
        XCTAssertTrue(rows.allSatisfy { $0.fixes.isEmpty })
        try install()
        FixPreview.add(to: &rows, files: editor.files)
        XCTAssertNotNil(rows[0].fixes[.claude])
        XCTAssertTrue(rows[1].fixes.isEmpty)
    }

    func testConfigBackupHasOnlyOneValidatedValue() throws {
        try write("{\"env\":{\"secret\":\"fake-token\"},\"permissions\":{\"defaultMode\":\"auto\"}}", to: claude)
        let plan = try editor.plan(.claude)
        try editor.commit(plan)
        let record = try XCTUnwrap(defaults.data(forKey: Fix.claude.key))
        XCTAssertFalse(String(decoding: record, as: UTF8.self).contains("fake-token"))
        XCTAssertEqual(try JSONDecoder().decode(FixRecord.self, from: record).previous, "auto")
        XCTAssertFalse(String(describing: plan).contains("fake-token"))
    }

    @MainActor
    func testIsolatedHomeConfirmRecheckAndRestart() async throws {
        try install()
        let original = ProcessInfo.processInfo.environment["MACWARD_TEST_HOME"]
        setenv("MACWARD_TEST_HOME", home.path, 1)
        defer {
            if let original { setenv("MACWARD_TEST_HOME", original, 1) }
            else { unsetenv("MACWARD_TEST_HOME") }
        }
        let files = LocalFiles.current()
        guard files.isolated, files.home == home.path else { return XCTFail("Home override missing") }
        let prefs = files.preferences
        XCTAssertFalse(prefs === UserDefaults.standard)
        let model = Checkup(defaults: defaults)
        await model.scan().value
        XCTAssertTrue(model.settings.isEmpty)
        XCTAssertFalse(model.tools.contains(where: \.currentProcess))
        let plan = try XCTUnwrap(model.tools.compactMap { $0.finding?.fixes[.npm] }.first)
        XCTAssertFalse(FileManager.default.fileExists(atPath: npm.path))
        try write("min-release-age=2", to: npm)
        await model.confirm(plan)
        XCTAssertEqual(try String(contentsOf: npm), "min-release-age=2")
        XCTAssertTrue(model.undoable.isEmpty)
        try FileManager.default.removeItem(at: npm)
        await model.scan().value
        let confirmed = try XCTUnwrap(model.tools.compactMap { $0.finding?.fixes[.npm] }.first)
        await model.confirm(confirmed)
        XCTAssertTrue(model.undoable.contains(.npm))
        XCTAssertEqual(model.tools.first { $0.risk == .freshPackage }?.state, .normal)
        let reopened = Checkup(defaults: UserDefaults(suiteName: domain)!)
        await reopened.scan().value
        let undo = try XCTUnwrap(reopened.undoPlan(.npm))
        await reopened.confirm(undo)
        XCTAssertFalse(FileManager.default.fileExists(atPath: npm.path))
        XCTAssertTrue(reopened.undoable.isEmpty)
        let mode = try XCTUnwrap(reopened.tools.compactMap { $0.finding?.fixes[.claude] }.first)
        await reopened.confirm(mode)
        XCTAssertTrue(reopened.undoable.contains(.claude))
        XCTAssertEqual(reopened.tools.first { $0.risk == .freshPackage }?.state, .normal)
        await reopened.confirm(try XCTUnwrap(reopened.undoPlan(.claude)))
        XCTAssertFalse(FileManager.default.fileExists(atPath: claude.path))
    }

    func testACLAndMetadataArePreserved() throws {
        try write("min-release-age=0", to: npm)
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/chmod")
        task.arguments = ["+a", "everyone deny execute", npm.path]
        task.standardError = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        task.terminationHandler = { _ in done.signal() }
        try task.run()
        guard done.wait(timeout: .now() + 3) == .success else { task.terminate(); return XCTFail("ACL setup timed out") }
        XCTAssertEqual(task.terminationStatus, 0)
        try editor.commit(editor.plan(.npm))
        let list = try XCTUnwrap(acl_get_file(npm.path, ACL_TYPE_EXTENDED))
        defer { acl_free(UnsafeMutableRawPointer(list)) }
        var entry: acl_entry_t?
        XCTAssertEqual(acl_get_entry(list, Int32(ACL_FIRST_ENTRY.rawValue), &entry), 0)
        XCTAssertNotNil(entry)
    }

    private func installPnpm(_ version: String = "10.32.1") throws {
        let pkg = home.appendingPathComponent(".local/lib/node_modules/pnpm")
        try FileManager.default.createDirectory(at: pkg, withIntermediateDirectories: true)
        try write("{\"name\":\"pnpm\",\"version\":\"\(version)\"}", to: pkg.appendingPathComponent("package.json"))
        try FileManager.default.createSymbolicLink(atPath: home.path + "/.local/bin/pnpm", withDestinationPath: pkg.path + "/bin/pnpm.cjs")
    }

    private func packageRow(_ files: LocalFiles, session: Bool = true) -> Finding {
        let flag = session ? Session(agent: .claude, flag: .bypass) : nil
        let context = ClaudePolicy(mode: "bypassPermissions").context(home: home.path, session: flag)
        var rows = [Finding(.freshPackage, context, facts: files.packageEvidence())]
        FixPreview.add(to: &rows, files: files)
        return rows[0]
    }

    func testSessionOffersSeparateInstallerFixesOnly() throws {
        try install()
        XCTAssertNotNil(packageRow(editor.files).fixes[.npm])
        try installPnpm("10.16.0")
        let row = packageRow(editor.files)
        XCTAssertEqual(row.state, .high)
        XCTAssertEqual(Set(row.fixes.keys.map(\.rawValue)), ["npm", "pnpm"])
        XCTAssertEqual(Set(packageRow(editor.files, session: false).fixes.keys), [.claude, .npm, .pnpm])
    }

    func testTwoInstallerEditsAndUndoInEitherOrder() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: pnpmDir, withIntermediateDirectories: false)
        for original in [nil, "", "other=yes\r\n# note", "min-release-age='0' ; note\r\n"] {
            let other = original?.replacingOccurrences(of: "min-release-age='0'", with: "minimum-release-age='60'")
            for order in [[Fix.npm, .pnpm], [.pnpm, .npm]] {
                for undo in [order, Array(order.reversed())] {
                    if let original { try write(original, to: npm) }
                    if let other { try write(other, to: pnpmRC) }
                    for fix in order { try editor.commit(editor.plan(fix)) }
                    let contents = try String(contentsOf: npm)
                    XCTAssertFalse(contents.contains("minimum-release-age"))
                    XCTAssertTrue(contents.contains("min-release-age=1") || contents.contains("min-release-age='1'"))
                    XCTAssertTrue(try String(contentsOf: pnpmRC).contains("1440"))
                    try editor.commit(editor.plan(undo[0], undo: true))
                    XCTAssertTrue(editor.hasUndo(undo[1]))
                    try editor.commit(editor.plan(undo[1], undo: true))
                    for (url, text) in [(npm, original), (pnpmRC, other)] {
                        if let text { XCTAssertEqual(try Data(contentsOf: url), Data(text.utf8)) }
                        else { XCTAssertFalse(fm.fileExists(atPath: url.path)) }
                    }
                    XCTAssertTrue(fm.fileExists(atPath: pnpmDir.path))
                }
            }
        }
    }

    func testNpmrcOverridesPnpmButShortNativeWaitIsEditable() throws {
        try install()
        try installPnpm()
        let rc = home.appendingPathComponent("Library/Preferences/pnpm/rc")
        try FileManager.default.createDirectory(at: rc.deletingLastPathComponent(), withIntermediateDirectories: true)
        try write("minimum-release-age=600", to: npm)
        try write("minimum-release-age=5", to: rc)
        let row = packageRow(editor.files)
        XCTAssertEqual(row.evidence.first { $0.capability == .noWaitingPeriod && $0.target == "pnpm" }?.source.minutes, 600)
        XCTAssertEqual(row.fixes.keys.map(\.rawValue), ["npm"])
        XCTAssertEqual(row.blockedFixes[.pnpm], .npmrcOverride)
        try write("min-release-age=0", to: npm)
        let fallback = packageRow(editor.files)
        XCTAssertEqual(fallback.evidence.first { $0.capability == .noWaitingPeriod && $0.target == "pnpm" }?.source.minutes, 5)
        XCTAssertTrue(fallback.blockedFixes.isEmpty)
        XCTAssertEqual(fallback.fixes[.pnpm]?.record.previous, "5")
        try write("not a setting", to: rc)
        XCTAssertEqual(packageRow(editor.files).fixes.keys.map(\.rawValue), ["npm"])
        try FileManager.default.removeItem(at: rc)
        try FileManager.default.createSymbolicLink(at: rc, withDestinationURL: npm)
        XCTAssertEqual(packageRow(editor.files).fixes.keys.map(\.rawValue), ["npm"])
    }

    func testLegacyAndYAMLPnpmDoNotOfferAnEdit() throws {
        try install()
        for version in ["10.15.0", "11.0.0"] {
            try installPnpm(version)
            let yaml = home.appendingPathComponent("Library/Preferences/pnpm/config.yaml")
            try FileManager.default.createDirectory(at: yaml.deletingLastPathComponent(), withIntermediateDirectories: true)
            try write("minimumReleaseAge: 0", to: yaml)
            XCTAssertEqual(packageRow(editor.files).fixes.keys.map(\.rawValue), ["npm"])
            try FileManager.default.removeItem(at: home.appendingPathComponent(".local/bin/pnpm"))
        }
    }

    func testNoUnrelatedBlockedFixForManualMode() throws {
        try write("{\"permissions\":{\"defaultMode\":\"default\"}}", to: claude)
        let context = ClaudePolicy(mode: "default").context(home: home.path)
        var rows = [Finding(.cloudCredential, context, facts: [
            Evidence(.plaintextCloudSecret, .user, .observed(true), source: Source(.aws), target: Source.Path.aws.rawValue)
        ])]
        FixPreview.add(to: &rows, files: editor.files)
        XCTAssertEqual(rows[0].state, .attention)
        XCTAssertTrue(rows[0].blockedFixes.isEmpty)
    }

    @MainActor
    func testPartialFixNoticeAndUndoRevalidation() async throws {
        try install()
        try installPnpm()
        try write("{\"permissions\":{\"defaultMode\":\"bypassPermissions\"}}", to: claude)
        let original = ProcessInfo.processInfo.environment["MACWARD_TEST_HOME"]
        setenv("MACWARD_TEST_HOME", home.path, 1)
        defer {
            if let original { setenv("MACWARD_TEST_HOME", original, 1) }
            else { unsetenv("MACWARD_TEST_HOME") }
        }
        guard LocalFiles.current().home == home.path else { return XCTFail("Missing override") }
        let model = Checkup(defaults: defaults)
        await model.scan().value
        let plan = try XCTUnwrap(model.tools.compactMap { $0.finding?.fixes[.npm] }.first)
        await model.confirm(plan)
        XCTAssertEqual(model.fixNotice, "npm now waits one day. pnpm can still install new releases immediately.")
        XCTAssertEqual(model.tools.first { $0.risk == .freshPackage }?.state, .high)
        XCTAssertEqual(model.undoable, [.npm])
        XCTAssertEqual(chmod(npm.path, 0), 0)
        await model.scan().value
        XCTAssertTrue(model.undoable.isEmpty)
        XCTAssertTrue(editor.hasUndo(.npm))
        XCTAssertEqual(chmod(npm.path, 0o600), 0)
        await model.scan().value
        XCTAssertEqual(model.undoable, [.npm])
        try write("min-release-age=2", to: npm)
        await model.scan().value
        XCTAssertFalse(editor.hasUndo(.npm))
        XCTAssertTrue(model.undoable.isEmpty)
        let pnpm = Fix.pnpm
        let next = try XCTUnwrap(model.tools.compactMap { $0.finding?.fixes[pnpm] }.first)
        await model.confirm(next)
        XCTAssertEqual(model.undoable, [pnpm])
        XCTAssertEqual(try String(contentsOf: npm), "min-release-age=2")
        XCTAssertEqual(try String(contentsOf: pnpmRC), "minimum-release-age=1440\n")
        try FileManager.default.removeItem(at: pnpmRC)
        await model.scan().value
        XCTAssertTrue(editor.hasUndo(pnpm))
        XCTAssertTrue(model.undoable.isEmpty)
    }

    func testCreatesOnlyPnpmDirectoryAndRemovesItOnUndo() throws {
        let fm = FileManager.default
        let plan = try editor.plan(.pnpm)
        XCTAssertFalse(fm.fileExists(atPath: pnpmDir.path))
        try editor.commit(plan)
        XCTAssertFalse(fm.fileExists(atPath: npm.path))
        XCTAssertEqual(try fm.attributesOfItem(atPath: pnpmDir.path)[.posixPermissions] as? Int, 0o700)
        XCTAssertEqual(try fm.attributesOfItem(atPath: pnpmRC.path)[.posixPermissions] as? Int, 0o600)
        XCTAssertEqual(try String(contentsOf: pnpmRC), "minimum-release-age=1440\n")
        try editor.commit(editor.plan(.pnpm, undo: true))
        XCTAssertFalse(fm.fileExists(atPath: pnpmDir.path))
        XCTAssertTrue(fm.fileExists(atPath: preferences.path))
    }

    func testUndoKeepsNonEmptyOrReplacedPnpmDirectory() throws {
        let fm = FileManager.default
        try editor.commit(editor.plan(.pnpm))
        let extra = pnpmDir.appendingPathComponent(".other")
        try write("keep", to: extra)
        try editor.commit(editor.plan(.pnpm, undo: true))
        XCTAssertEqual(try String(contentsOf: extra), "keep")
        XCTAssertFalse(fm.fileExists(atPath: pnpmRC.path))
        try fm.removeItem(at: pnpmDir)
        try editor.commit(editor.plan(.pnpm))
        let saved = preferences.appendingPathComponent("original")
        try fm.moveItem(at: pnpmDir, to: saved)
        try fm.createDirectory(at: pnpmDir, withIntermediateDirectories: false)
        try fm.moveItem(at: saved.appendingPathComponent("rc"), to: pnpmRC)
        try editor.commit(editor.plan(.pnpm, undo: true))
        XCTAssertTrue(fm.fileExists(atPath: pnpmDir.path))
    }

    func testPnpmRequiresRealPreferencesAndRejectsChangedParent() throws {
        let fm = FileManager.default
        let plan = try editor.plan(.pnpm)
        try fm.removeItem(at: preferences)
        XCTAssertThrowsError(try editor.plan(.pnpm))
        try fm.createSymbolicLink(at: preferences, withDestinationURL: home)
        XCTAssertThrowsError(try editor.plan(.pnpm))
        XCTAssertThrowsError(try editor.commit(plan))
        XCTAssertFalse(fm.fileExists(atPath: home.appendingPathComponent("pnpm").path))
        try fm.removeItem(at: preferences)
        try fm.createDirectory(at: preferences, withIntermediateDirectories: false)
        try fm.createSymbolicLink(at: pnpmDir, withDestinationURL: home)
        XCTAssertThrowsError(try editor.plan(.pnpm))
    }

    func testPnpmCreationRaceAndWriteFailure() throws {
        let fm = FileManager.default
        let plan = try editor.plan(.pnpm)
        try fm.createDirectory(at: pnpmDir, withIntermediateDirectories: false)
        XCTAssertThrowsError(try editor.commit(plan))
        try fm.removeItem(at: pnpmDir)
        XCTAssertThrowsError(try editor.commit(editor.plan(.pnpm), beforeReplace: { throw FixError.write }))
        XCTAssertFalse(fm.fileExists(atPath: pnpmDir.path))
        XCTAssertFalse(editor.hasUndo(.pnpm))
    }

    func testMissingAndEmptyFilesRetainUndoUntilRestored() throws {
        for (fix, path) in [(Fix.npm, npm), (.claude, claude), (.pnpm, pnpmRC)] {
            try editor.commit(editor.plan(fix))
            let saved = home.appendingPathComponent("moved")
            try FileManager.default.moveItem(at: path, to: saved)
            XCTAssertTrue(editor.availableUndos().isEmpty)
            XCTAssertTrue(editor.hasUndo(fix))
            try write("", to: path)
            XCTAssertTrue(editor.availableUndos().isEmpty)
            XCTAssertTrue(editor.hasUndo(fix))
            try FileManager.default.removeItem(at: path)
            try FileManager.default.moveItem(at: saved, to: path)
            XCTAssertEqual(editor.availableUndos(), [fix])
            try editor.commit(editor.plan(fix, undo: true))
            XCTAssertFalse(FileManager.default.fileExists(atPath: path.path))
        }
        try editor.commit(editor.plan(.npm))
        try write("other=true", to: npm)
        XCTAssertTrue(editor.availableUndos().isEmpty)
        XCTAssertFalse(editor.hasUndo(.npm))
    }

    func testBadSettingsAndWaitAreExplainedEvenWhenBothFail() async throws {
        try install()
        try installPnpm()
        try write("{", to: claude)
        try write("min-release-age=fake-secret", to: npm)
        let rows = await AgentScan.scan(files: editor.files)
        let row = try XCTUnwrap(rows.first { $0.risk == .freshPackage })
        XCTAssertEqual(row.blockedFixes[.claude], .invalid)
        XCTAssertEqual(row.blockedFixes[.npm], .invalidWait)
        XCTAssertNil(row.fixes[.claude])
        XCTAssertNil(row.fixes[.npm])
        XCTAssertFalse(String(describing: row).contains("fake-secret"))
        try write(#"{"permissions":{"ask":false}}"#, to: claude)
        let invalidRules = await AgentScan.scan(files: editor.files)
        XCTAssertEqual(invalidRules.first?.blockedFixes[.claude], .invalid)
    }

    func testInstallerBlocksAreSpecificEvenWithClaudeButton() async throws {
        try install("11.9.0")
        try installPnpm()
        try FileManager.default.createDirectory(at: pnpmDir, withIntermediateDirectories: false)
        try write("minimum-release-age=0", to: pnpmRC)
        XCTAssertEqual(chmod(pnpmRC.path, 0o400), 0)
        let rows = await AgentScan.scan(files: editor.files)
        let row = try XCTUnwrap(rows.first { $0.risk == .freshPackage })
        XCTAssertEqual(Set(row.fixes.keys), [.claude])
        XCTAssertEqual(row.blockedFixes[.npm], .version)
        XCTAssertEqual(row.blockedFixes[.pnpm], .readOnly)
        XCTAssertEqual(chmod(pnpmRC.path, 0o600), 0)
        try write("minimum-release-age=invalid", to: pnpmRC)
        XCTAssertEqual(packageRow(editor.files).blockedFixes[.pnpm], .invalidWait)
        try write("minimum-release-age=invalid", to: npm)
        XCTAssertEqual(packageRow(editor.files).blockedFixes[.pnpm], .invalidOverride)
    }

    func testConfirmationsEndWithTheFileKeyAndChange() throws {
        try write(#"{"permissions":{"defaultMode":"auto"}}"#, to: claude)
        try write("min-release-age=0\nother=fake-secret", to: npm)
        try FileManager.default.createDirectory(at: pnpmDir, withIntermediateDirectories: false)
        try write("minimum-release-age=60", to: pnpmRC)
        for (fix, key, old) in [(Fix.claude, "permissions.defaultMode", "auto"),
                                (.npm, "min-release-age", "0"), (.pnpm, "minimum-release-age", "60")] {
            for undo in [false, true] {
                let plan = try editor.plan(fix, undo: undo)
                let parts = plan.confirmation.components(separatedBy: "\n\n")
                XCTAssertEqual(parts.count, 3)
                XCTAssertTrue(parts.last?.hasPrefix(fix.file.rawValue + "\n" + key) == true)
                let change = undo ? "\(fix.value) → \(old)" : "\(old) → \(fix.value)"
                XCTAssertTrue(plan.confirmation.hasSuffix(change))
                XCTAssertFalse(plan.confirmation.contains("fake-secret"))
                try editor.commit(plan)
            }
        }
    }

    func testGitPushAskDoesNotGrantAutomaticSSHInManualMode() throws {
        try install()
        try write("{\"permissions\":{\"defaultMode\":\"auto\",\"ask\":[\"Bash(git push *)\"]}}", to: claude)
        let files = editor.files
        let ctx = AgentContext.load(.claude, files: files)
        let key = Evidence(.unprotectedKey, .user, .observed(true), source: Source(.keys))
        let limited = Evidence(.passwordlessHighImpactRule, .user, .limitedRule, source: Source(.sudo))
        var rows = [Finding(.sshLogin, ctx, facts: [key]), Finding(.administrator, ctx, facts: [limited]),
                    Finding(.freshPackage, ctx, facts: files.packageEvidence())]
        FixPreview.add(to: &rows, files: files)
        XCTAssertEqual(rows[0].state, .attention)
        XCTAssertNotNil(rows[0].fixes[.claude])
        XCTAssertNotNil(rows[2].fixes[.claude])
        let manual = ClaudePolicy(mode: "default", ask: ["Bash(git push *)"]).context(home: home.path)
        XCTAssertEqual(Finding(.sshLogin, manual, facts: [key]).state, .normal)
        XCTAssertEqual(manual.evidence.first { $0.capability == .automaticCommands }?.status, .observed(false))
        let skipped = Evidence(.passwordlessHighImpactRule, .user, .skipped, source: Source(.sudo))
        XCTAssertEqual(Finding(.administrator, manual, facts: [skipped]).state, .normal)
        XCTAssertNotNil(rows[1].fixes[.claude])
    }

    func testAutoModeBlocksRestoredGrantsButNotNarrowRules() async throws {
        try install()
        for rule in ["Bash(timeout *)", "Bash(nohup *)", "Bash(npm run *)", "Bash(make *)",
                     "Bash(docker *)", "Agent", "Agent(build)", "Monitor", "PowerShell", "Bash", "Bash(*)"] {
            try write("{\"permissions\":{\"allow\":[\"\(rule)\"]}}", to: claude)
            let rows = await AgentScan.scan(files: editor.files)
            XCTAssertFalse(rows.contains { $0.fixes[.claude] != nil }, rule)
            XCTAssertTrue(rows.contains { $0.modeGuidance != nil }, rule)
        }
        try write("{\"permissions\":{\"allow\":[\"Bash(npm test)\"]}}", to: claude)
        let rows = await AgentScan.scan(files: editor.files)
        XCTAssertTrue(rows.contains { $0.fixes[.claude] != nil })
    }

    func testBypassDoesNotLoseFixForAlreadyActiveGrants() throws {
        try install()
        for rule in ["Bash", "Bash(*)", "Bash(make *)", "Bash(python *)", "Agent", "Monitor"] {
            try write("{\"permissions\":{\"defaultMode\":\"bypassPermissions\",\"allow\":[\"\(rule)\"]}}", to: claude)
            let files = editor.files
            let context = AgentContext.load(.claude, files: files)
            let fact = Evidence(.plaintextCloudSecret, .user, .observed(true), source: Source(.aws), target: Source.Path.aws.rawValue)
            var rows = [Finding(.cloudCredential, context, facts: [fact])]
            FixPreview.add(to: &rows, files: files)
            XCTAssertNotNil(rows[0].fixes[.claude], rule)
        }
    }

    func testSandboxAutoAllowBlocksModeChangeAndRespectsVersion() throws {
        try install()
        try write("{\"permissions\":{\"defaultMode\":\"auto\"},\"sandbox\":{\"enabled\":true,\"autoAllowBashIfSandboxed\":true}}", to: claude)
        let bin = home.appendingPathComponent(".local/bin/claude")
        for patch in [344, 345] {
            try FileManager.default.removeItem(at: bin)
            try FileManager.default.createSymbolicLink(atPath: bin.path, withDestinationPath: "../versions/2.1.\(patch)")
            let files = editor.files
            let context = AgentContext.load(.claude, files: files)
            for capability in [Capability.automaticCommands, .automaticSSH, .automaticInstall] {
                XCTAssertEqual(context.evidence.first { $0.capability == capability }?.status,
                               patch < 345 ? .unsupported : .classifier)
            }
            var rows = [Finding(.cloudCredential, context, facts: [
                Evidence(.plaintextCloudSecret, .user, .observed(true), source: Source(.aws), target: Source.Path.aws.rawValue)
            ])]
            FixPreview.add(to: &rows, files: files)
            XCTAssertNil(rows[0].fixes[.claude])
            XCTAssertEqual(rows[0].modeGuidance, .sandboxGrant)
        }
        let old = ClaudePolicy(mode: "auto", sandbox: true)
        for (version, status) in [("2.1.323", SourceStatus.unsupported), ("2.1.324", .classifier), (nil, .unsupported)] {
            let context = old.context(home: home.path, version: version)
            XCTAssertEqual(context.evidence.first { $0.capability == .automaticCommands }?.status, status)
        }
    }

    @MainActor
    func testUndoSurvivesUpgradeUninstallAndManagedPolicy() async throws {
        try install()
        let original = ProcessInfo.processInfo.environment["MACWARD_TEST_HOME"]
        setenv("MACWARD_TEST_HOME", home.path, 1)
        defer {
            if let original { setenv("MACWARD_TEST_HOME", original, 1) }
            else { unsetenv("MACWARD_TEST_HOME") }
        }
        guard LocalFiles.current().home == home.path else { return XCTFail("Missing override") }
        let bin = home.appendingPathComponent(".local/bin/claude")
        let manifest = home.appendingPathComponent(".local/lib/node_modules/npm/package.json")
        let managed = home.appendingPathComponent("Library/Application Support/ClaudeCode")
        for stage in 0...2 {
            try editor.commit(editor.plan(.claude))
            try editor.commit(editor.plan(.npm))
            if stage != 2 { try FileManager.default.removeItem(at: bin) }
            if stage != 1 {
                try FileManager.default.createSymbolicLink(atPath: bin.path, withDestinationPath: stage == 0 ? "../versions/2.2.0" : "../versions/2.1.357")
            }
            if stage == 0 { try write("{\"name\":\"npm\",\"version\":\"12.0.0\"}", to: manifest) }
            if stage == 1 { try FileManager.default.removeItem(at: home.appendingPathComponent(".local/bin/npm")) }
            if stage == 2 {
                try FileManager.default.createDirectory(at: managed, withIntermediateDirectories: true)
                try write("{\"permissions\":{\"defaultMode\":\"auto\"}}", to: managed.appendingPathComponent("managed-settings.json"))
            }
            let model = Checkup(defaults: defaults)
            await model.scan().value
            XCTAssertEqual(model.undoable, [.claude, .npm])
            for fix in [Fix.claude, .npm] {
                await model.confirm(try XCTUnwrap(model.undoPlan(fix)))
                XCTAssertFalse(editor.hasUndo(fix))
                XCTAssertEqual(model.fixNotice, "Undone. The previous setting was restored in the file.")
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: claude.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: npm.path))
        }
    }

    func testModificationTimeAndAbandonedStage() throws {
        try write("min-release-age=0", to: npm)
        let tmp = home.appendingPathComponent(".com.macward.app.edit.tmp")
        try write("synthetic-leftover", to: tmp)
        let fm = FileManager.default
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 100)], ofItemAtPath: npm.path)
        let start = Date()
        try editor.commit(editor.plan(.npm))
        let modified = try XCTUnwrap(fm.attributesOfItem(atPath: npm.path)[.modificationDate] as? Date)
        XCTAssertGreaterThanOrEqual(modified, start.addingTimeInterval(-1))
        XCTAssertFalse(fm.fileExists(atPath: tmp.path))
    }

    func testRejectsLinkedOrNonRegularStage() throws {
        try write("min-release-age=0", to: npm)
        let tmp = home.appendingPathComponent(".com.macward.app.edit.tmp")
        let fm = FileManager.default
        try write("{}", to: claude)
        try fm.createSymbolicLink(at: tmp, withDestinationURL: claude)
        XCTAssertThrowsError(try editor.commit(editor.plan(.npm)))
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: tmp.path), claude.path)
        try fm.removeItem(at: tmp)
        try fm.linkItem(at: claude, to: tmp)
        XCTAssertThrowsError(try editor.commit(editor.plan(.npm)))
        XCTAssertTrue(fm.fileExists(atPath: tmp.path))
        try fm.removeItem(at: tmp)
        try fm.createDirectory(at: tmp, withIntermediateDirectories: false)
        XCTAssertThrowsError(try editor.commit(editor.plan(.npm)))
        XCTAssertEqual(try String(contentsOf: npm), "min-release-age=0")
        XCTAssertEqual(try String(contentsOf: claude), "{}")
    }

    func testMultilineInsertionAndExactUndo() throws {
        for (original, expected) in [
            ("{\n  \"x\": 1\n}\n", "{\n  \"x\": 1,\n  \"permissions\": {\n    \"defaultMode\": \"default\"\n  }\n}\n"),
            ("{\r\n\t\"permissions\": {\r\n\t\t\"deny\": []\r\n\t}\r\n}", "{\r\n\t\"permissions\": {\r\n\t\t\"deny\": [],\r\n\t\t\"defaultMode\": \"default\"\r\n\t}\r\n}"),
            ("{\n  \"permissions\": {\n  }\n}", "{\n  \"permissions\": {\n    \"defaultMode\": \"default\"\n  }\n}"),
            ("{\n}", "{\n  \"permissions\": {\n    \"defaultMode\": \"default\"\n  }\n}")
        ] {
            let edit = try ConfigEdit(.claude, input: Data(original.utf8), undo: nil)
            XCTAssertEqual(edit.output, Data(expected.utf8))
            XCTAssertEqual(try ConfigEdit(.claude, input: edit.output, undo: edit.record).output, Data(original.utf8))
        }
    }

    func testStagingSwapLeavesLinkAndOriginalUntouched() throws {
        try write("min-release-age=0", to: npm)
        try write("{}", to: claude)
        let tmp = home.appendingPathComponent(".com.macward.app.edit.tmp")
        let fm = FileManager.default
        XCTAssertThrowsError(try editor.commit(editor.plan(.npm), beforeReplace: {
            try fm.removeItem(at: tmp)
            try fm.createSymbolicLink(at: tmp, withDestinationURL: self.claude)
        }))
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: tmp.path), claude.path)
        XCTAssertEqual(try String(contentsOf: npm), "min-release-age=0")
        XCTAssertEqual(try String(contentsOf: claude), "{}")
    }

    func testConcurrentMacWardWriterCannotRemoveActiveStage() throws {
        try write("min-release-age=0", to: npm)
        let plan = try editor.plan(.npm)
        try editor.commit(plan, beforeReplace: {
            XCTAssertThrowsError(try self.editor.commit(plan))
        })
        XCTAssertEqual(try String(contentsOf: npm), "min-release-age=1")
    }

    func testModeChangeRejectedAfterPermissionChange() throws {
        try write("{}", to: claude)
        XCTAssertEqual(chmod(claude.path, 0o600), 0)
        let plan = try editor.plan(.claude)
        XCTAssertEqual(chmod(claude.path, 0o640), 0)
        XCTAssertThrowsError(try editor.commit(plan))
        XCTAssertEqual(try String(contentsOf: claude), "{}")
    }
}
