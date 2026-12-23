import XCTest

final class ProjectTests: XCTestCase {

    @MainActor func testUntrustedClaudeGrantsWithIdenticalEvidence() async throws {
        try write(".claude/settings.json", #"{"permissions":{"defaultMode":"default","allow":["Bash(python3 *)"]}}"#)
        try trust(false)
        let model = await scan()
        for rule in ["Bash(node *)", "Edit", "WebFetch", "mcp__x"] {
            try write("selected/.claude/settings.json", #"{"permissions":{"allow":["\#(rule)"]}}"#)
            await model.scan().value
            XCTAssertEqual(model.projectNotices[folder], [.trust(.claude)], rule)
            XCTAssertFalse(model.tools.contains { $0.scope.folder == folder })
        }
        try trust(true)
        await model.scan().value
        XCTAssertEqual(model.projectNotices[folder], [])
    }

    @MainActor func testLocalClaudeGrantsAndManagedOnlyRules() async throws {
        try claude()
        let path = "selected/.claude/settings.local.json"
        try write(path, #"{"permissions":{"allow":[],"additionalDirectories":[],"ask":["Edit"]}}"#)
        let model = await scan()
        XCTAssertEqual(model.projectNotices[folder], [])
        for key in ["allow", "additionalDirectories"] {
            let value = key == "allow" ? "Edit" : "./docs"
            try write(path, #"{"permissions":{"\#(key)":["\#(value)"]}}"#)
            await model.scan().value
            XCTAssertEqual(model.projectNotices[folder], [.trust(.claude)])
        }
        try write("Library/Application Support/ClaudeCode/managed-settings.json", #"{"allowManagedPermissionRulesOnly":true}"#)
        try write("selected/.claude/settings.json", #"{"permissions":{"allow":["Bash"]}}"#)
        await model.scan().value
        XCTAssertEqual(model.projectNotices[folder], [])
        XCTAssertFalse(model.tools.contains { $0.scope.folder == folder })
    }

    @MainActor func testCodexTrustNoticeUsesProjectPermissionsNotStatusChanges() async throws {
        try write(".codex/config.toml", "")
        let path = "selected/.codex/config.toml"
        let model = await scan()
        for config in ["approval_policy='never'", "approvals_reviewer='user'", "default_permissions=':workspace'",
                       "[sandbox_workspace_write]\nnetwork_access=false", "sandbox_mode='workspace-write'"] {
            try write(path, config)
            await model.scan().value
            XCTAssertEqual(model.projectNotices[folder], [.trust(.codex)])
            XCTAssertFalse(model.tools.contains { $0.scope.folder == folder })
        }
        for config in ["[features]\nnetwork_proxy=false", "[features.network_proxy]\nenabled=true"] {
            try write(path, config)
            await model.scan().value
            XCTAssertEqual(model.projectNotices[folder], [.trust(.codex)])
        }
        for level in ["trusted", "untrusted"] {
            try codex(level)
            await model.scan().value
            XCTAssertEqual(model.projectNotices[folder], [])
        }
        try write(".codex/config.toml", "")
        try write(path, "[mcp_servers.network_proxy]")
        await model.scan().value
        XCTAssertEqual(model.projectNotices[folder], [.commands(.codex)])
        try write(path, "model='example'\nnotify=['ignored']\nprofile='ignored'")
        await model.scan().value
        XCTAssertEqual(model.projectNotices[folder], [])
    }

    private let home = "/private/tmp/macward-test-" + UUID().uuidString
    private var defaults: UserDefaults!
    private var prior: String?
    private var folder: String { home + "/selected" }

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        prior = ProcessInfo.processInfo.environment["MACWARD_TEST_HOME"]
        setenv("MACWARD_TEST_HOME", home, 1)
        defaults = UserDefaults(suiteName: home + "/prefs")!
        defaults.set([folder], forKey: "projectFolders")
    }

    override func tearDownWithError() throws {
        if let prior { setenv("MACWARD_TEST_HOME", prior, 1) } else { unsetenv("MACWARD_TEST_HOME") }
        removeTestPreferences(defaults, home + "/prefs")
        try FileManager.default.removeItem(atPath: home)
    }

    private func write(_ path: String, _ value: String) throws {
        let url = URL(fileURLWithPath: home + "/" + path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(value.utf8).write(to: url)
    }

    @MainActor private func scan() async -> Checkup {
        let model = Checkup(defaults: defaults)
        await model.scan().value
        return model
    }

    @MainActor func testTrustedProjectIsSeparateAndReadOnly() async throws {
        try write(".claude/settings.json", #"{"permissions":{"defaultMode":"default"}}"#)
        try write(".claude.json", #"{"projects":{"\#(folder)":{"hasTrustDialogAccepted":true}}}"#)
        try write("selected/.claude/settings.json", #"{"permissions":{"allow":["Bash(*)"]}}"#)
        let model = await scan()
        let row = try XCTUnwrap(model.tools.first { $0.scope == .project(folder) && $0.risk == .administrator })
        XCTAssertEqual(row.state, .attention)
        XCTAssertTrue(row.finding?.fixes.isEmpty == true)
    }

    @MainActor func testMissingProjectCannotPass() async throws {
        try FileManager.default.removeItem(atPath: folder)
        let model = await scan()
        XCTAssertEqual(model.unknown, 1)
    }

    @MainActor func testUnknownInstallerVersionIsNotUnsupported() async throws {
        try write(".claude/settings.json", #"{"permissions":{"defaultMode":"bypassPermissions"}}"#)
        for bin in ["npm", "pnpm"] { try write(".local/share/mise/shims/" + bin, "") }
        let model = await scan()
        let item = try XCTUnwrap(model.tools.first { $0.risk == .freshPackage }?.finding)
        for fix in [Fix.npm, .pnpm] {
            XCTAssertNotNil(item.blockedFixes[fix])
            XCTAssertNotEqual(item.blockedFixes[fix], .version)
        }
    }

    private func installer(_ name: String, _ version: String) throws {
        try write(".local/lib/node_modules/\(name)/package.json", #"{"name":"\#(name)","version":"\#(version)"}"#)
        try FileManager.default.createDirectory(atPath: home + "/.local/bin", withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: home + "/.local/bin/" + name,
                                                  withDestinationPath: "../lib/node_modules/\(name)/bin/cli.js")
    }

    private func claude(_ mode: String = "default") throws {
        try write(".claude/settings.json", #"{"permissions":{"defaultMode":"\#(mode)"}}"#)
    }

    private func trust(_ accepted: Bool) throws {
        try write(".claude.json", #"{"projects":{"\#(folder)":{"hasTrustDialogAccepted":\#(accepted)}}}"#)
    }

    private func codex(_ trust: String) throws {
        try write(".codex/config.toml", "[projects.\"\(folder)\"]\ntrust_level = \"\(trust)\"")
    }

    @MainActor func testEmptyFolderAndEqualValuesHaveNoRiskRows() async throws {
        try claude()
        try write(".codex/config.toml", "")
        var model = await scan()
        XCTAssertFalse(model.tools.contains { $0.scope.folder != nil })
        try write("selected/.claude/settings.json", #"{"permissions":{"defaultMode":"default"}}"#)
        try write("selected/.codex/config.toml", #"sandbox_mode="workspace-write""#)
        model = await scan()
        XCTAssertFalse(model.tools.contains { $0.scope.folder != nil })
    }

    @MainActor func testMissingTrustAndExplicitlyUntrustedClaude() async throws {
        try claude()
        try write("selected/.claude/settings.json", #"{"permissions":{"allow":["Bash(*)"]}}"#)
        var model = await scan()
        XCTAssertTrue(model.projectNotices[folder, default: []].contains(.trust(.claude)))
        try trust(false)
        model = await scan()
        XCTAssertTrue(model.projectNotices[folder, default: []].contains(.trust(.claude)))
        try write("selected/.claude/settings.local.json", #"{"permissions":{"allow":["Bash(ssh *)"]}}"#)
        model = await scan()
        XCTAssertTrue(model.projectNotices[folder, default: []].contains(.trust(.claude)))
    }

    @MainActor func testLocalOverridesSharedAndMergesPermissionLists() async throws {
        try claude()
        try trust(true)
        try write("selected/.claude/settings.json", #"{"permissions":{"defaultMode":"plan","allow":["Bash(ssh *)"]}}"#)
        try write("selected/.claude/settings.local.json", #"{"permissions":{"defaultMode":"default","allow":["Bash(npm install *)"]}}"#)
        try write(".ssh/key", "-----BEGIN RSA PRIVATE KEY-----\nMIIB" + String(repeating: "A", count: 100))
        try installer("npm", "11.21.3")
        let model = await scan()
        let warnings = model.tools.filter { $0.scope.folder != nil && $0.state == .high }
        XCTAssertEqual(Set(warnings.map(\.risk)), [.sshLogin, .freshPackage])
        XCTAssertTrue(warnings.allSatisfy { $0.finding?.difference == .wider && $0.finding?.fixes.isEmpty == true })
        try write("Library/Application Support/ClaudeCode/managed-settings.json", #"{"allowManagedPermissionRulesOnly":true}"#)
        await model.scan().value
        XCTAssertFalse(model.tools.contains { $0.scope.folder != nil })
    }

    @MainActor func testVersionNoticeOnlyWhenClaudeIsPresentWithoutVersion() async throws {
        let model = await scan()
        XCTAssertFalse(model.claudeVersionMissing)
        try claude()
        await model.scan().value
        XCTAssertTrue(model.claudeVersionMissing)
        let bin = home + "/opt/homebrew/bin"
        try FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: bin + "/claude", withDestinationPath: "../Caskroom/claude-code/2.2/claude")
        await model.scan().value
        XCTAssertFalse(model.claudeVersionMissing)
        XCTAssertTrue(model.tools.contains { $0.finding?.limitation == .version })
    }

    @MainActor func testProjectModesRespectClaudeVersion() async throws {
        try claude()
        try write("selected/.claude/settings.json", #"{"permissions":{"defaultMode":"auto"}}"#)
        let model = await scan()
        XCTAssertFalse(model.tools.contains { $0.scope.folder != nil })
        try write("selected/.claude/settings.json", #"{"permissions":{"defaultMode":"bypassPermissions"}}"#)
        await model.scan().value
        XCTAssertTrue(model.tools.contains { $0.issues.contains(.settings(.claude)) })
        try FileManager.default.createDirectory(atPath: home + "/.local/bin", withIntermediateDirectories: true)
        for patch in [256, 257] {
            let path = home + "/.local/bin/claude"
            try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: "../versions/2.1.\(patch)")
            await model.scan().value
            XCTAssertEqual(model.tools.contains { $0.scope.folder != nil }, patch == 256)
            try FileManager.default.removeItem(atPath: path)
        }
    }

    @MainActor func testCodexTrustCannotComeFromProjectOrPromptText() async throws {
        try write(".codex/config.toml", "x = '''\n[projects.\"\(folder)\"]\ntrust_level='trusted'\n'''")
        try write("selected/.codex/config.toml", "sandbox_mode='danger-full-access'\n[projects.\"\(folder)\"]\ntrust_level='trusted'")
        let model = await scan()
        XCTAssertTrue(model.projectNotices[folder, default: []].contains(.trust(.codex)))
        try codex("untrusted")
        await model.scan().value
        XCTAssertFalse(model.tools.contains { $0.scope.folder != nil && $0.state == .attention })
        try codex("trusted")
        await model.scan().value
        XCTAssertTrue(model.tools.contains { $0.scope.folder != nil && $0.state == .attention && $0.risk == .administrator })
        try write("etc/codex/managed_config.toml", "sandbox_mode='read-only'")
        await model.scan().value
        XCTAssertFalse(model.tools.contains { $0.scope.folder != nil })
    }

    @MainActor func testWaitOverridesMixedChangesAndStricterCounts() async throws {
        try claude("bypassPermissions")
        try installer("npm", "11.21.3")
        try installer("pnpm", "10.32.1")
        try write(".npmrc", "min-release-age=0.5\nminimum-release-age=600")
        try write("selected/.npmrc", "min-release-age=0.25\nminimum-release-age=20\n//example/:_authToken=fake-secret")
        try write("selected/pnpm-workspace.yaml", "minimumReleaseAge: 900")
        let model = await scan()
        let row = try XCTUnwrap(model.tools.first { $0.scope.folder != nil && $0.risk == .freshPackage })
        XCTAssertEqual(row.finding?.difference, .mixed)
        XCTAssertEqual(row.state, .attention)
        XCTAssertEqual(row.finding?.package(.pnpm)?.evidence.first { $0.capability == .noWaitingPeriod }?.source.minutes, 900)
        XCTAssertFalse(String(describing: model.tools).contains("fake-secret"))
        let count = model.pending
        try write("selected/.npmrc", "min-release-age=0.75")
        await model.scan().value
        let stricter = try XCTUnwrap(model.tools.first { $0.scope.folder != nil })
        XCTAssertEqual(stricter.finding?.difference, .stricter)
        XCTAssertNil(stricter.reminder)
        XCTAssertEqual(model.pending, count - 1)
        XCTAssertEqual(model.count(.access), model.pending)
        XCTAssertEqual(model.allowedCount, 0)
    }

    @MainActor func testPnpm11UsesOnlyYamlAndUnknownToNormalStaysHidden() async throws {
        try claude("bypassPermissions")
        try installer("pnpm", "11.1.0")
        try write("selected/.npmrc", "minimum-release-age=0")
        try write("selected/pnpm-workspace.yaml", "minimumReleaseAge: 1440")
        let model = await scan()
        XCTAssertFalse(model.tools.contains { $0.scope.folder != nil })
        try write("selected/pnpm-workspace.yaml", "minimumReleaseAge: 0")
        await model.scan().value
        XCTAssertTrue(model.tools.contains { $0.finding?.difference == .verified && $0.state == .high })
    }

    @MainActor func testTwoProjectsDoNotCombineConditionsOrShareReminders() async throws {
        try claude()
        try installer("npm", "11.21.3")
        try write(".npmrc", "min-release-age=1")
        let second = home + "/second"
        try write(".claude.json", #"{"projects":{"\#(folder)":{"hasTrustDialogAccepted":true},"\#(second)":{"hasTrustDialogAccepted":true}}}"#)
        let grant = #"{"permissions":{"allow":["Bash(npm install *)"]}}"#
        try write("selected/.claude/settings.json", grant)
        try write("second/.npmrc", "min-release-age=0")
        let model = await scan()
        await model.changeProjects(adding: [folder, second, second]).value
        XCTAssertEqual(model.projectFolders, [folder, second])
        XCTAssertFalse(model.tools.contains { $0.state == .high })
        try write("selected/.npmrc", "min-release-age=0")
        try write("second/.claude/settings.json", grant)
        await model.scan().value
        let warnings = model.tools.filter { $0.state == .high }
        XCTAssertEqual(warnings.count, 2)
        let reminder = try XCTUnwrap(warnings.first?.reminder)
        model.toggleReminder(reminder)
        XCTAssertEqual(model.pending, 1)
        XCTAssertEqual(model.count(.access), 1)
        XCTAssertEqual(model.allowedCount, 1)
        let stored = String(decoding: try XCTUnwrap(defaults.data(forKey: "allowedRisks")), as: UTF8.self)
        XCTAssertFalse(stored.contains("selected") || stored.contains("second") || stored.contains(home))
        let again = await scan()
        XCTAssertEqual(again.allowedCount, 1)
        XCTAssertEqual(again.pending, 1)
        await again.changeProjects(removing: second).value
        XCTAssertEqual(Checkup(defaults: defaults).projectFolders, [folder])
        XCTAssertFalse(again.tools.contains { $0.scope.folder == second })
        XCTAssertTrue(FileManager.default.fileExists(atPath: second))
    }

    @MainActor func testDirectoriesLinksAndProtectedBoundary() async throws {
        try claude()
        try write("parent/.claude/settings.json", "not json")
        try write("parent/child/file", "")
        try write("Documents/.claude/settings.json", "not json")
        try write("Documents/project/file", "")
        try write("Desktop/project/.git/HEAD", "")
        let link = home + "/link"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: folder)
        try FileManager.default.createSymbolicLink(atPath: folder + "/.claude", withDestinationPath: home + "/.claude")
        defaults.set([folder, link, home + "/parent/child", home + "/Documents/project", home + "/Desktop/project"], forKey: "projectFolders")
        let model = await scan()
        func issues(_ path: String) -> [ProjectIssue] {
            model.tools.first { $0.scope.folder == path }?.issues ?? []
        }
        XCTAssertEqual(model.incompleteRoots, [home + "/parent/child", home + "/Documents/project"])
        XCTAssertTrue(issues(home + "/parent/child").isEmpty)
        XCTAssertTrue(issues(home + "/Documents/project").isEmpty)
        XCTAssertTrue(issues(home + "/Desktop/project").isEmpty)
        XCTAssertEqual(issues(link), [.unavailable])
        XCTAssertEqual(issues(folder), [.settings(.claude)])
    }

    @MainActor func testUncertainAllowDoesNotHideOtherProjectRestrictions() async throws {
        try write(".claude/settings.json", #"{"permissions":{"defaultMode":"default","allow":["Read"]}}"#)
        try write("selected/.claude/settings.json", #"{"permissions":{"allow":["Bash(ssh *)"],"deny":["Read"]}}"#)
        let model = await scan()
        XCTAssertTrue(model.projectNotices[folder, default: []].contains(.trust(.claude)))
        XCTAssertTrue(model.tools.contains { $0.risk == .cloudCredential && $0.finding?.difference == .stricter })
        XCTAssertFalse(model.tools.contains { $0.scope.folder != nil && $0.state == .attention })
        // A wildcard could also read files through the shell, so Read alone is no longer conclusive.
        try write("selected/.claude/settings.json", #"{"permissions":{"allow":["Bash(*)"],"deny":["Read"]}}"#)
        await model.scan().value
        XCTAssertFalse(model.tools.contains { $0.risk == .cloudCredential && $0.finding?.difference == .stricter })
    }

    @MainActor func testUnknownTrustCannotOverrideManagedPolicy() async throws {
        try claude()
        try write(".codex/config.toml", "")
        try write("etc/codex/managed_config.toml", "sandbox_mode='read-only'")
        try write("selected/.codex/config.toml", "sandbox_mode='danger-full-access'")
        try write("selected/.claude/settings.json", #"{"permissions":{"allow":["Bash(ssh *)"]}}"#)
        try write(".claude/settings.json", #"{"permissions":{"defaultMode":"default","allow":["Bash(ssh *)"]}}"#)
        let model = await scan()
        XCTAssertTrue(model.tools.allSatisfy { $0.scope.folder == nil })
    }

    @MainActor func testUnreadableProjectConfigsDoNotCountAsEqual() async throws {
        try claude("bypassPermissions")
        try installer("npm", "11.21.3")
        try write("selected/.npmrc", "min-release-age=bad")
        try write("selected/.claude/settings.json", "{")
        let model = await scan()
        let note = try XCTUnwrap(model.tools.first { $0.scope.folder != nil })
        XCTAssertTrue(note.issues.contains(.settings(.claude)))
        XCTAssertTrue(note.issues.contains(.packages))
        XCTAssertEqual(note.state, .unknown)
        try write("selected/.claude/settings.json", "{}")
        try write("selected/.npmrc", String(repeating: "X", count: LocalFiles.limit + 1))
        await model.scan().value
        XCTAssertTrue(model.tools.contains { $0.issues.contains(.packages) })
    }

    @MainActor func testCodexWorkspaceNetworkAndProjectPackageOverride() async throws {
        try codex("trusted")
        try installer("npm", "11.21.3")
        try write(".npmrc", "min-release-age=1")
        try write("selected/.npmrc", "min-release-age=0")
        try write("selected/.codex/config.toml", "profile='personal'\n[sandbox_workspace_write]\nnetwork_access=true")
        let model = await scan()
        let row = try XCTUnwrap(model.tools.first { $0.scope.folder != nil && $0.risk == .freshPackage })
        XCTAssertEqual(row.state, .high)
        XCTAssertTrue(row.finding?.fixes.isEmpty == true)
        XCTAssertTrue(row.finding?.evidence.allSatisfy { $0.scope == .project(folder) } == true)
    }

    @MainActor func testUnreadablePnpmDoesNotHideNpmWarning() async throws {
        try claude("bypassPermissions")
        try installer("npm", "11.21.3")
        try installer("pnpm", "10.32.1")
        try write(".npmrc", "min-release-age=1\nminimum-release-age=1440")
        try write("selected/.npmrc", "min-release-age=0")
        try write("selected/pnpm-workspace.yaml", "minimumReleaseAge: invalid")
        let model = await scan()
        XCTAssertTrue(model.tools.contains { $0.issues.contains(.packages) })
        XCTAssertTrue(model.tools.contains { $0.scope.folder == folder && $0.state == .high })
    }

    @MainActor func testEmptyProjectWithFutureInstallerDoesNotGetSpuriousWarning() async throws {
        try claude()
        try installer("npm", "15.0.0")
        let model = await scan()
        XCTAssertFalse(model.tools.contains { $0.scope.folder != nil })
    }

    @MainActor func testProjectReminderChangesWhenDelayShrinksAndCountsMatch() async throws {
        try claude("bypassPermissions")
        try installer("npm", "11.21.3")
        try write(".npmrc", "min-release-age=1")
        try write("selected/.npmrc", "min-release-age=0.75")
        let model = await scan()
        let first = try XCTUnwrap(model.tools.first { $0.scope.folder == folder }?.reminder)
        model.toggleReminder(first)
        try write("selected/.npmrc", "min-release-age=0.25")
        await model.scan().value
        let next = try XCTUnwrap(model.tools.first { $0.scope.folder == folder })
        XCTAssertEqual(model.reminderState(next.reminder), .changed)
        model.settings = [SystemItem(.disk, .off, .attention)]
        XCTAssertEqual(model.pending, (model.count(.access) ?? 0) + (model.count(.system) ?? 0))
        XCTAssertTrue(Priority.topThree(model.priorities).contains { $0.id == next.id })
        XCTAssertFalse(next.id.contains(folder))
    }

    @MainActor func testUntrustedProjectCannotTrustItselfAndMalformedTomlCannotPass() async throws {
        try codex("untrusted")
        try write("selected/.codex/config.toml", "sandbox_mode='danger-full-access'\n[projects.\"\(folder)\"]\ntrust_level='trusted'")
        let model = await scan()
        XCTAssertFalse(model.tools.contains { $0.state == .high || $0.state == .attention })
        try codex("trusted")
        try write("selected/.codex/config.toml", "sandbox_mode='danger-full-access'\nsandbox_mode='read-only'")
        await model.scan().value
        XCTAssertTrue(model.tools.contains { $0.issues.contains(.settings(.codex)) })
    }

    private func projectNetwork(_ path: String, explicitSandbox: Bool = false) throws {
        let mode = explicitSandbox ? "sandbox_mode='workspace-write'\n" : ""
        try write(path + "/.codex/config.toml", mode + "[sandbox_workspace_write]\nnetwork_access=true")
        try write(".codex/config.toml", "[projects.\"\(home)/\(path)\"]\ntrust_level='trusted'")
        defaults.set([home + "/" + path], forKey: "projectFolders")
    }

    @MainActor func testWiderSettingsSurviveUncertainRoots() async throws {
        try installer("npm", "11.21.3")
        try write("worktree/.git", "gitdir: not-followed")
        try write("repo/.git/HEAD", "")
        for name in ["Documents/no-marker", "worktree", "repo/sub"] {
            try projectNetwork(name)
            let model = await scan()
            XCTAssertTrue(model.incompleteRoots.contains(home + "/" + name))
            let rows = model.tools.filter { $0.scope.folder == home + "/" + name }
            XCTAssertTrue(rows.contains { $0.risk == .freshPackage && $0.state == .high && $0.finding?.difference == .wider })
            XCTAssertTrue(rows.allSatisfy { $0.issues.isEmpty })
            XCTAssertEqual(model.pending, 1)
        }
    }

    @MainActor func testRootHintAloneDoesNotCountAsAResult() async throws {
        try claude()
        try write("Documents/empty/file", "")
        defaults.set([home + "/Documents/empty"], forKey: "projectFolders")
        let model = await scan()
        XCTAssertFalse(model.tools.contains { $0.scope.folder != nil })
        XCTAssertTrue(model.incompleteRoots.contains(home + "/Documents/empty"))
        XCTAssertEqual(model.unknown, model.tools.filter { $0.scope == .user && $0.state == .unknown }.count)
    }

    @MainActor func testParentCodexOnlyAffectsInheritedConditions() async throws {
        try installer("npm", "11.21.3")
        try write("repo/.git/HEAD", "")
        try write("repo/.codex/config.toml", "invalid parent must not be parsed")
        try projectNetwork("repo/sub")
        let model = await scan()
        func installation() -> Tool? {
            model.tools.first { $0.scope.folder != nil && $0.risk == .freshPackage }
        }
        XCTAssertEqual(installation()?.state, .unknown)
        XCTAssertEqual(installation()?.finding?.difference, .uncertain)
        try projectNetwork("repo/sub", explicitSandbox: true)
        await model.scan().value
        XCTAssertEqual(installation()?.state, .high)
        XCTAssertEqual(model.pending, 1)
    }

    @MainActor func testUncertainRootCannotClaimStricterAccess() async throws {
        try claude("bypassPermissions")
        try installer("npm", "11.21.3")
        try write("Documents/sub/.npmrc", "min-release-age=1")
        defaults.set([home + "/Documents/sub"], forKey: "projectFolders")
        let model = await scan()
        let row = model.tools.first { $0.scope.folder != nil && $0.risk == .freshPackage }
        XCTAssertEqual(row?.state, .unknown)
        XCTAssertEqual(row?.finding?.difference, .uncertain)
    }

    @MainActor func testLargeClaudeTrustFileOnly() async throws {
        try claude()
        try write("selected/.claude/settings.json", #"{"permissions":{"allow":["Bash(*)"]}}"#)
        let trust = #"{"projects":{"\#(folder)":{"hasTrustDialogAccepted":true}}}"#
        try write(".claude.json", trust + String(repeating: " ", count: LocalFiles.limit))
        let model = await scan()
        XCTAssertTrue(model.tools.contains { $0.scope.folder == folder && $0.state == .attention })
        try write(".claude.json", trust + String(repeating: " ", count: 16 * LocalFiles.limit))
        await model.scan().value
        XCTAssertTrue(model.projectNotices[folder, default: []].contains(.trust(.claude)))
        try write("selected/.claude/settings.json", "{}" + String(repeating: " ", count: LocalFiles.limit))
        await model.scan().value
        XCTAssertTrue(model.tools.contains { $0.issues.contains(.settings(.claude)) })
    }

    @MainActor func testOnlyGitRootLocalClaudeSettingsCanAffectChild() async throws {
        try claude()
        try installer("npm", "11.21.3")
        try write("repo/.git/HEAD", "")
        try write("repo/.claude/settings.json", "not read")
        try write("repo/sub/.claude/settings.json", #"{"permissions":{"allow":["Bash(npm install *)"]}}"#)
        let path = home + "/repo/sub"
        try write(".claude.json", #"{"projects":{"\#(home)/repo":{"hasTrustDialogAccepted":true}}}"#)
        defaults.set([path], forKey: "projectFolders")
        let model = await scan()
        func state() -> CheckState? {
            model.tools.first { $0.scope.folder == path && $0.risk == .freshPackage }?.state
        }
        XCTAssertEqual(state(), .high)
        try write("repo/.claude/settings.local.json", "not read either")
        await model.scan().value
        XCTAssertEqual(state(), .unknown)
    }

    @MainActor func testParentWorkspaceAffectsPnpmButNotChildNpmPackage() async throws {
        try installer("pnpm", "10.32.1")
        try write("repo/package.json", "{}")
        try write("repo/.npmrc", "not read")
        try write("repo/pnpm-workspace.yaml", "not read")
        try write("repo/sub/package.json", "{}")
        try projectNetwork("repo/sub")
        let model = await scan()
        func state() -> CheckState? {
            model.tools.first { $0.scope.folder != nil && $0.risk == .freshPackage }?.state
        }
        XCTAssertEqual(state(), .unknown)
        try installer("npm", "11.21.3")
        await model.scan().value
        XCTAssertEqual(state(), .high)
        try FileManager.default.removeItem(atPath: home + "/repo/sub/package.json")
        await model.scan().value
        XCTAssertEqual(state(), .unknown)
    }

    @MainActor func testPnpmYamlIgnoresParentNpmrc() async throws {
        try installer("pnpm", "11.1.0")
        try write("Library/Preferences/pnpm/config.yaml", "minimumReleaseAge: 0")
        try write("repo/package.json", "{}")
        try write("repo/.npmrc", "minimum-release-age=1440")
        try projectNetwork("repo/sub")
        let model = await scan()
        XCTAssertTrue(model.tools.contains { $0.scope.folder != nil && $0.risk == .freshPackage && $0.state == .high })
    }

    @MainActor func testClaudeShowsGrantsBeforeTrust() async throws {
        try claude()
        try write("selected/.claude/settings.json", #"{"permissions":{"allow":["Bash"],"additionalDirectories":["~"]}}"#)
        for accepted in [nil, false, true] as [Bool?] {
            if let accepted { try trust(accepted) }
            let model = await scan()
            let rows = model.tools.filter { $0.scope.folder == folder }
            XCTAssertEqual(model.projectNotices[folder, default: []].contains(.trust(.claude)), accepted != true)
            XCTAssertTrue(rows.contains { $0.risk == .administrator && $0.state == .attention })
            XCTAssertTrue(rows.contains { $0.risk == .cloudCredential && $0.finding?.difference == .wider })
        }
    }

    @MainActor func testCodexShowsPotentialChangesUntilExplicitlyUntrusted() async throws {
        try write(".codex/config.toml", "")
        try write("selected/.codex/config.toml", "sandbox_mode='danger-full-access'")
        let model = await scan()
        XCTAssertTrue(model.tools.contains { $0.scope.folder == folder && $0.state == .attention })
        try codex("untrusted")
        await model.scan().value
        XCTAssertFalse(model.tools.contains { $0.scope.folder == folder })
    }

    func testDuplicateClaudeKeysAcrossAllLayers() throws {
        let files = LocalFiles(home: home, isolated: true, project: folder)
        for path in [Source.Path.claude, .projectClaude, .projectLocal, .claudeManaged] {
            let file = files.resolve(path)
            for json in [#"{"permissions":{"allow":[],"allow":["Bash"]}}"#,
                         #"{"permissions":{},"permissions":{"allow":["Bash"]}}"#,
                         #"{"permissions":{"allow":[],"\u0061llow":["Bash"]}}"#,
                         #"{"other":[{"x":0,"x":1}]}"#] {
                try write(String(file.dropFirst(home.count + 1)), json)
                XCTAssertThrowsError(try ClaudePolicy.load(files))
            }
            try FileManager.default.removeItem(atPath: file)
        }
    }

    func testCodexDuplicateKeysAndTables() throws {
        for source in [Source.Path.codex, .projectCodex, .codexManaged] {
            for config in ["sandbox_mode='read-only'\nsandbox_mode='danger-full-access'",
                           "[sandbox_workspace_write]\nnetwork_access=true\n[sandbox_workspace_write]",
                           "[features]\nx=true\n'x'=false", "[a.b]\n[a.'b']",
                           "sandbox_workspace_write.network_access=true\n[sandbox_workspace_write]",
                           "x={a=1,a=2}"] {
                var policy = CodexPolicy()
                XCTAssertThrowsError(try policy.apply(Data(config.utf8), source))
            }
            var valid = CodexPolicy()
            try valid.apply(Data("[[items]]\nx=1\n[[items]]\nx=2\n[a]\nx=1\n[b]\nx=2".utf8), source)
        }
    }

    @MainActor func testProjectClassifierAndExceptionsBecomeWider() async throws {
        try claude("auto")
        try trust(true)
        try installer("npm", "11.21.3")
        try write("selected/.claude/settings.json", #"{"permissions":{"allow":["Bash(npm install *)"]}}"#)
        let model = await scan()
        func change() -> ProjectChange? {
            model.tools.first { $0.scope.folder != nil && $0.risk == .freshPackage }?.finding?.difference
        }
        XCTAssertEqual(change(), .wider)
        try claude("bypassPermissions")
        try write(".npmrc", "min-release-age=1\nmin-release-age-exclude[]=x")
        try write("selected/.npmrc", "min-release-age=0")
        await model.scan().value
        XCTAssertEqual(change(), .wider)
    }

    @MainActor func testProjectWarningBeforeWiderReview() async throws {
        try claude()
        try trust(true)
        try installer("pnpm", "11.1.0")
        try write("selected/.claude/settings.json", #"{"permissions":{"allow":["Bash"]}}"#)
        try write("selected/pnpm-workspace.yaml", "minimumReleaseAge: 0")
        let model = await scan()
        let rows = model.tools.filter { $0.scope.folder != nil }
        XCTAssertEqual(rows.first?.state, .high)
        XCTAssertTrue(rows.contains { $0.state == .attention })
    }

    @MainActor func testPnpm11InheritedUnknownIsNotAProjectFailure() async throws {
        try claude("bypassPermissions")
        try installer("pnpm", "11.1.0")
        try write("selected/.npmrc", "minimum-release-age=1")
        try write("selected/pnpm-workspace.yaml", "packages: []")
        let model = await scan()
        XCTAssertFalse(model.tools.contains { $0.scope.folder != nil })
        try write("selected/pnpm-workspace.yaml", "minimumReleaseAge: invalid")
        await model.scan().value
        XCTAssertTrue(model.tools.contains { $0.issues.contains(.packages) })
        try write("selected/pnpm-workspace.yaml", String(repeating: " ", count: LocalFiles.limit + 1))
        await model.scan().value
        XCTAssertTrue(model.tools.contains { $0.issues.contains(.packages) })
    }

    func testPnpmAncillaryKeysLeaveMinutesUnchanged() throws {
        try installer("pnpm", "11.1.0")
        try write("Library/Preferences/pnpm/config.yaml", "minimumReleaseAge: 123\nminimumReleaseAgeIgnoreMissingTime: true\nminimumReleaseAgeExcludePrune: false")
        let files = LocalFiles(home: home, isolated: true)
        XCTAssertEqual(files.packageEvidence().first?.source.minutes, 123)
    }

    @MainActor func testFolderNameCannotInsertStatusLines() async throws {
        let name = "repo\nA\r\nB\u{202E}C\u{2069}D\u{2028}E\u{85}F\tG"
        try write(name + "/.claude/settings.json", "{")
        try claude()
        defaults.set([home + "/" + name], forKey: "projectFolders")
        let model = await scan()
        let row = try XCTUnwrap(model.tools.first { $0.scope.folder != nil })
        XCTAssertEqual(row.folderName, "repo A  B C D E F G")
        XCTAssertEqual(row.scope.folder, home + "/" + name)
    }

    @MainActor func testClaudeCommandNoticesAreInformationalOnly() async throws {
        try claude()
        try trust(true)
        let model = await scan()
        let counts = [model.pending, model.unknown, model.allowedCount]
        for path in ["selected/.claude/settings.json", "selected/.claude/settings.local.json"] {
            for json in [#"{"hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"synthetic-test-marker"}]}]}}"#,
                         #"{"enableAllProjectMcpServers":true}"#, #"{"enabledMcpjsonServers":["x"]}"#,
                         #"{"env":{"x":"synthetic-test-marker"}}"#] {
                try write(path, json)
                await model.scan().value
                XCTAssertEqual(model.projectNotices[folder], [.commands(.claude)])
                XCTAssertFalse(model.tools.contains { $0.scope.folder != nil })
                XCTAssertEqual(counts, [model.pending, model.unknown, model.allowedCount])
                XCTAssertFalse(String(describing: model.tools).contains("synthetic-test-marker"))
            }
            try write(path, #"{"hooks":{},"enabledPlugins":{},"enabledMcpjsonServers":[],"enableAllProjectMcpServers":false,"statusLine":null,"env":{}}"#)
            await model.scan().value
            XCTAssertTrue(model.projectNotices[folder, default: []].isEmpty)
        }
        try write("selected/.mcp.json", String(repeating: "x", count: LocalFiles.limit + 1))
        await model.scan().value
        XCTAssertEqual(model.projectNotices[folder], [.commands(.claude)])
        XCTAssertFalse(model.tools.contains { $0.scope.folder != nil })
    }

    @MainActor func testAllClaudeCommandKeysAndNestedFolderBoundary() async throws {
        try claude()
        try write("selected/sub/.mcp.json", "{}")
        try write("selected/sub/.claude/settings.json", #"{"apiKeyHelper":"ignored"}"#)
        let model = await scan()
        XCTAssertTrue(model.projectNotices[folder, default: []].isEmpty)
        for key in ["apiKeyHelper", "awsAuthRefresh", "awsCredentialExport", "gcpAuthRefresh", "otelHeadersHelper",
                    "statusLine", "fileSuggestion", "enabledPlugins", "extraKnownMarketplaces"] {
            try write("selected/.claude/settings.json", #"{"\#(key)":"synthetic-test-marker"}"#)
            await model.scan().value
            XCTAssertEqual(model.projectNotices[folder], [.commands(.claude)])
        }
    }

    @MainActor func testCodexProjectHooksMCPAndIgnoredNotify() async throws {
        try codex("trusted")
        let path = "selected/.codex/config.toml"
        let model = await scan()
        for config in ["notify=['synthetic-test-marker']", "[hooks]", "hooks = {}", "hooks = [\n # comment\n]",
                       "mcp_servers = {}", "x='''\n[mcp_servers.x]\n'''"] {
            try write(path, config)
            await model.scan().value
            XCTAssertTrue(model.projectNotices[folder, default: []].isEmpty)
        }
        for config in ["[mcp_servers.x]", "[hooks]\nSessionStart=[{}]", "[[hooks.SessionStart]]",
                       "mcp_servers.x.command='synthetic-test-marker'", "hooks={SessionStart=[{}]}"] {
            try write(path, config)
            await model.scan().value
            XCTAssertEqual(model.projectNotices[folder], [.commands(.codex)])
            XCTAssertFalse(model.tools.contains { $0.scope.folder != nil })
        }
        try FileManager.default.removeItem(atPath: home + "/" + path)
        try write("selected/.codex/hooks.json", "invalid")
        await model.scan().value
        XCTAssertEqual(model.projectNotices[folder], [.commands(.codex)])
        try codex("untrusted")
        try write(path, "[mcp_servers.x]")
        await model.scan().value
        XCTAssertTrue(model.projectNotices[folder, default: []].isEmpty)
    }

    @MainActor func testUntrustedCodexStillRequiresApprovalForProjectInstalls() async throws {
        try installer("npm", "11.21.3")
        try write(".npmrc", "min-release-age=1")
        try write("selected/.npmrc", "min-release-age=0")
        try write("selected/.codex/config.toml", "approval_policy='on-request'")
        let settings = "sandbox_mode='danger-full-access'\n[projects.\"\(folder)\"]\ntrust_level='untrusted'"
        try write(".codex/config.toml", settings)
        let model = await scan()
        func installation() -> Tool? {
            model.tools.first { $0.scope.folder == folder && $0.risk == .freshPackage }
        }
        XCTAssertEqual(installation()?.state, .unknown)
        try write(".codex/config.toml", "approval_policy='on-request'\n" + settings)
        await model.scan().value
        XCTAssertEqual(installation()?.state, .high)
    }

    @MainActor func testRepeatedConfigurationKeysAreReportedAsUnverified() async throws {
        let duplicate = #"{"permissions":{"allow":[],"allow":["Bash"]}}"#
        try write(".claude/settings.json", duplicate)
        try write(".codex/config.toml", "[features]\n[features]")
        let model = await scan()
        let defaults = model.tools.filter { $0.scope == .user && $0.risk == .administrator }
        XCTAssertEqual(defaults.count, 2)
        XCTAssertTrue(defaults.allSatisfy { $0.state == .unknown })
        try claude()
        try codex("trusted")
        try write("selected/.claude/settings.json", duplicate)
        try write("selected/.codex/config.toml", "[features]\n[features]")
        await model.scan().value
        let issues = model.tools.flatMap(\.issues)
        XCTAssertTrue(issues.contains(.settings(.claude)))
        XCTAssertTrue(issues.contains(.settings(.codex)))
    }

    func testDisplayPathKeepsOrdinaryTextAndReplacesAllBidiControls() {
        let controls = "\u{061c}\u{200e}\u{200f}\u{202a}\u{202b}\u{202c}\u{202d}\u{202e}\u{2066}\u{2067}\u{2068}\u{2069}"
        XCTAssertEqual(displayPath("/项目/\(controls)/x\u{2029}y"), "/项目/" + String(repeating: " ", count: 12) + "/x y")
    }
}
