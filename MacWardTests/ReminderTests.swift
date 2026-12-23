import XCTest

func removeTestPreferences(_ defaults: UserDefaults, _ domain: String) {
    guard domain.hasPrefix("/private/tmp/macward-test-") else { return XCTFail("Unexpected test suite") }
    defaults.removePersistentDomain(forName: domain)
    XCTAssertTrue(defaults.synchronize())
    let path = domain + ".plist"
    if unlink(path) != 0 && errno != ENOENT { XCTFail("Could not remove test preferences") }
    XCTAssertFalse(FileManager.default.fileExists(atPath: path))
}

@MainActor
final class ReminderTests: XCTestCase {
    private func isolated(_ test: (UserDefaults) throws -> Void) rethrows {
        let domain = "/private/tmp/macward-test-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: domain)!
        defer { removeTestPreferences(defaults, domain) }
        try test(defaults)
    }

    private func login(_ count: Int, agent: Agent = .claude, mode: Session.Flag? = .bypass) throws -> Tool {
        let session = mode.map { Session(agent: agent, flag: $0) }
        let context = agent == .claude
            ? ClaudePolicy(mode: "auto").context(home: "/private/test-home", session: session)
            : try CodexPolicy().context(session: session)
        var source = Source(.keys, .ssh)
        source.keyCount = count
        let key = Evidence(.unprotectedKey, .user, .observed(count > 0), source: source)
        return Tool.real(Finding(.sshLogin, context, facts: [key]))
    }

    func testAllowRestoreAndCountsAcrossLaunches() throws {
        try isolated { defaults in
            let warning = try login(5)
            let system = SystemItem(.firewall, .off, .attention)
            @MainActor func checked() -> Checkup {
                let model = Checkup(defaults: defaults)
                model.checkedAt = .now
                model.tools = [warning]
                model.settings = [system, SystemItem(.disk, .on, .normal)]
                return model
            }
            let first = checked()
            XCTAssertEqual(first.pending, 2)
            first.toggleReminder(try XCTUnwrap(warning.reminder))
            XCTAssertEqual(first.pending, 1)
            XCTAssertEqual(first.count(.access), 0)
            XCTAssertEqual(first.count(.system), 1)
            XCTAssertEqual(Priority.topThree(first.priorities).map(\.id), [system.id])
            first.toggleReminder(try XCTUnwrap(system.reminder))
            let next = checked()
            XCTAssertEqual(next.pending, 0)
            XCTAssertEqual(next.allowedCount, 2)
            XCTAssertEqual(next.normal, 1)
            XCTAssertEqual(next.count(.system), 0)
            XCTAssertTrue(Priority.topThree(next.priorities).isEmpty)
            next.toggleReminder(try XCTUnwrap(system.reminder))
            next.toggleReminder(try XCTUnwrap(warning.reminder))
            XCTAssertEqual(checked().pending, 2)
            XCTAssertEqual(checked().allowedCount, 0)
        }
    }

    func testMutedStealthStaysExpandedInPlaceButDoesNotCount() throws {
        try isolated { defaults in
            let model = Checkup(defaults: defaults)
            let stealth = SystemItem(.stealth, .off, .attention)
            let reminder = try XCTUnwrap(stealth.reminder)
            model.checkedAt = .now
            model.settings = [SystemItem(.printing, .unavailable, .unknown), stealth,
                              SystemItem(.firewall, .on, .normal), SystemItem(.login, .off, .normal)]
            model.locate(stealth.id, on: .system)
            let before = model.systemRows(in: .sharing)
            XCTAssertEqual(before.indices, [2, 1, 0])
            XCTAssertEqual(before.summary.pending, 1)
            XCTAssertEqual(model.selectedSettingID, stealth.id)

            model.toggleReminder(reminder)
            let after = model.systemRows(in: .sharing)
            XCTAssertEqual(after.indices, before.indices)
            XCTAssertEqual(model.selectedSettingID, stealth.id)
            XCTAssertEqual(model.reminderState(reminder), .allowed)
            XCTAssertEqual([after.summary.pending, after.summary.normal, after.summary.unknown], [0, 1, 1])
            let top = model.systemRows().summary
            XCTAssertEqual([top.pending, top.normal, top.unknown], [0, 2, 1])
            XCTAssertEqual([model.pending, model.normal, model.unknown], [0, 2, 1])
            XCTAssertEqual(model.count(.system), 0)
            XCTAssertTrue(Priority.topThree(model.priorities).isEmpty)
            XCTAssertEqual(model.menuItems(.system).map(\.id), [SystemCheck.printing.rawValue])

            model.toggleReminder(reminder)
            XCTAssertEqual(model.systemRows(in: .sharing).indices, before.indices)
            XCTAssertEqual(model.selectedSettingID, stealth.id)
            XCTAssertEqual(model.systemRows(in: .sharing).summary.pending, 1)
            XCTAssertEqual(model.count(.system), 1)
            XCTAssertEqual(model.menuItems(.system).first?.id, stealth.id)
        }
    }

    func testFullyMutedSystemGroupKeepsRowsWithoutNormalSubtotal() throws {
        try isolated { defaults in
            let model = Checkup(defaults: defaults)
            let item = SystemItem(.forwarding, .on, .attention)
            model.settings = [item]
            model.toggleReminder(try XCTUnwrap(item.reminder))
            let group = model.systemRows(in: .developer)
            XCTAssertEqual(group.indices, [0])
            XCTAssertEqual([group.summary.pending, group.summary.unknown, group.summary.normal], [0, 0, 0])
            XCTAssertNotEqual(group.summary.state, .normal)
        }
    }

    func testBypassReminderSurvivesExtraOptions() throws {
        try isolated { defaults in
            let old = try login(5)
            let record = try XCTUnwrap(old.reminder)
            XCTAssertEqual(record.method, "skip")
            Checkup(defaults: defaults).toggleReminder(record)
            let session = try XCTUnwrap(Session.match(.claude, ["--dangerously-skip-permissions", "--add-dir", "X"]))
            let context = ClaudePolicy(mode: "auto").context(home: "/private/test-home", session: session)
            let keys = try XCTUnwrap(old.finding).evidence.filter { $0.capability == .unprotectedKey }
            let current = Tool.real(Finding(.sshLogin, context, facts: keys))
            XCTAssertFalse(try XCTUnwrap(old.finding).showsExtraOptionsNote)
            XCTAssertTrue(try XCTUnwrap(current.finding).showsExtraOptionsNote)
            XCTAssertEqual(current.id, old.id)
            XCTAssertEqual(current.state, .high)
            XCTAssertEqual(Checkup(defaults: defaults).reminderState(current.reminder), .allowed)
        }
    }

    func testSameSessionTypeKeyCountsAndIsolation() throws {
        try isolated { defaults in
            let model = Checkup(defaults: defaults)
            model.toggleReminder(try XCTUnwrap(login(5).reminder))
            XCTAssertEqual(model.reminderState(try login(5).reminder), .allowed)
            XCTAssertEqual(model.reminderState(try login(4).reminder), .allowed)
            XCTAssertEqual(model.reminderState(try login(6).reminder), .changed)
            XCTAssertEqual(model.reminderState(try login(5, agent: .codex).reminder), .active)
            XCTAssertEqual(model.reminderState(try login(5, mode: nil).reminder), .active)
            XCTAssertEqual(model.reminderState(try login(5, mode: .auto).reminder), .active)
            XCTAssertNil(try login(0).reminder)
        }
    }

    func testUnknownNotHiddenAndWarningOverridesReview() throws {
        try isolated { defaults in
            let model = Checkup(defaults: defaults)
            model.checkedAt = .now
            let review = try login(5, mode: nil)
            model.toggleReminder(try XCTUnwrap(review.reminder))
            let unknown = Tool.real(Finding(.sshLogin, ClaudePolicy(mode: "auto").context(home: "/home"), facts: []))
            model.tools = [unknown]
            XCTAssertNil(unknown.reminder)
            XCTAssertEqual(model.unknown, 1)
            XCTAssertEqual(model.allowedCount, 0)
            let higher = ClaudePolicy(mode: "bypassPermissions").context(home: "/home")
            let warning = Tool.real(Finding(.sshLogin, higher, facts: review.finding!.evidence.filter { $0.capability == .unprotectedKey }))
            model.tools = [warning]
            XCTAssertEqual(model.reminderState(warning.reminder), .changed)
            XCTAssertEqual(model.pending, 1)
        }
    }

    func testWaitDecreaseNewManagerAndNewCondition() throws {
        try isolated { defaults in
            let model = Checkup(defaults: defaults)
            func packages(_ minutes: Double, extra: Bool = false) -> Tool {
                let context = ClaudePolicy(mode: "bypassPermissions").context(home: "/home")
                var source = Source(.configuration, .npmrc)
                source.minutes = minutes
                let facts = (extra ? ["npm", "pnpm"] : ["npm"]).map {
                    Evidence(.noWaitingPeriod, .user, .observed(minutes == 0), source: source, target: $0)
                }
                return Tool.real(Finding(.freshPackage, context, facts: facts))
            }
            model.toggleReminder(try XCTUnwrap(packages(60).reminder))
            XCTAssertEqual(model.reminderState(packages(90).reminder), .allowed)
            XCTAssertEqual(model.reminderState(packages(10).reminder), .changed)
            XCTAssertEqual(model.reminderState(packages(0).reminder), .changed)
            XCTAssertEqual(model.reminderState(packages(60, extra: true).reminder), .changed)
            let ctx = ClaudePolicy(mode: "bypassPermissions").context(home: "/home")
            func admin(_ status: SourceStatus) -> Reminder? {
                let rule = Evidence(.passwordlessHighImpactRule, .user, status, source: Source(.sudo))
                return Tool.real(Finding(.administrator, ctx, facts: [rule])).reminder
            }
            model.toggleReminder(try XCTUnwrap(admin(.observed(false))))
            XCTAssertEqual(model.reminderState(admin(.unreadable)), .changed)
        }
    }

    func testSystemRiskChangesAndUnknown() throws {
        try isolated { defaults in
            let model = Checkup(defaults: defaults)
            let wake = SystemItem(.wake, .seconds(180), .attention)
            model.toggleReminder(try XCTUnwrap(wake.reminder))
            XCTAssertEqual(model.reminderState(SystemItem(.wake, .seconds(120), .attention).reminder), .allowed)
            XCTAssertEqual(model.reminderState(SystemItem(.wake, .off, .attention).reminder), .changed)
            XCTAssertNil(SystemItem(.wake, .unavailable, .unknown).reminder)
            XCTAssertNil(SystemItem(.wake, .immediate, .normal).reminder)
        }
    }

    func testLegacyUpdateReminderCoversOnlyKnownFailures() throws {
        try isolated { defaults in
            var old = Reminder(subject: "system|updates|user", method: "", warning: false)
            old.conditions = ["update0": .present, "update1": .unknown, "update2": .absent,
                              "update3": .present, "update4": .present]
            defaults.set(try JSONEncoder().encode(AllowedRisks(version: 1, records: [old])), forKey: "allowedRisks")
            let model = Checkup(defaults: defaults)
            func failed(_ check: SystemCheck, _ key: String) throws -> Reminder {
                let values = Dictionary(uniqueKeysWithValues: check.updateKeys.map { ($0, $0 != key) })
                return try XCTUnwrap(SystemItem.update(check, values).reminder)
            }
            let download = try failed(.download, "AutomaticDownload")
            XCTAssertEqual(model.reminderState(download), .allowed)
            XCTAssertEqual(model.reminderState(try failed(.install, "AutomaticallyInstallMacOSUpdates")), .active)
            XCTAssertEqual(model.reminderState(try failed(.security, "ConfigDataInstall")), .allowed)
            XCTAssertEqual(model.reminderState(try failed(.security, "CriticalUpdateInstall")), .changed)
            XCTAssertEqual(model.reminderState(try failed(.store, "AutoUpdate")), .active)
            let both = SystemItem.update(.security, ["CriticalUpdateInstall": false, "ConfigDataInstall": false])
            XCTAssertEqual(model.reminderState(both.reminder), .changed)
            model.settings = [.update(.download, ["AutomaticDownload": false]), both,
                              .update(.store, ["AutoUpdate": false]), .update(.install, [:])]
            model.checkedAt = .now
            XCTAssertEqual(model.count(.system), 2)
            XCTAssertEqual(model.pending, 2)
            XCTAssertEqual(model.allowedCount, 1)
            XCTAssertEqual(model.unknown, 1)
            model.toggleReminder(download)
            XCTAssertEqual(Checkup(defaults: defaults).reminderState(download), .active)
        }
    }

    func testLegacyAutomaticCheckReminderDoesNotMuteDownloadFailure() throws {
        try isolated { defaults in
            var old = Reminder(subject: "system|updates|user", method: "", warning: false)
            old.conditions = ["update4": .present]
            defaults.set(try JSONEncoder().encode(AllowedRisks(version: 1, records: [old])), forKey: "allowedRisks")
            let model = Checkup(defaults: defaults)
            let checks = SystemItem.update(.download, ["AutomaticDownload": true, "AutomaticCheckEnabled": false])
            XCTAssertEqual(model.reminderState(checks.reminder), .allowed)
            let both = SystemItem.update(.download, ["AutomaticDownload": false, "AutomaticCheckEnabled": false])
            XCTAssertEqual(model.reminderState(both.reminder), .changed)
            XCTAssertEqual(model.reminderState(SystemItem.update(.download, ["AutomaticDownload": false]).reminder), .changed)
        }
    }

    func testOnlySanitizedSummaryIsSavedAndInvalidRecordsAreIgnored() throws {
        try isolated { defaults in
            let model = Checkup(defaults: defaults)
            let original = try login(5)
            let item = Tool(name: "SYNTHETIC_SECRET", state: .high, title: original.title, summary: original.summary,
                            impact: original.impact, steps: [], sources: "/private/customer/secret",
                            risk: .sshLogin, scope: .session("SYNTHETIC_SECRET --untrusted-argument"),
                            currentProcess: true, finding: original.finding)
            let reminder = try XCTUnwrap(item.reminder)
            model.toggleReminder(reminder)
            let data = try XCTUnwrap(defaults.data(forKey: "allowedRisks"))
            let raw = String(decoding: data, as: UTF8.self)
            for value in ["SYNTHETIC_SECRET", "customer", "/", "ssh/", "--", "bypassPermissions", ".ssh"] {
                XCTAssertFalse(raw.contains(value))
            }
            var json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            json["version"] = 999
            defaults.set(try JSONSerialization.data(withJSONObject: json), forKey: "allowedRisks")
            XCTAssertEqual(Checkup(defaults: defaults).reminderState(reminder), .active)
            defaults.set(Data("broken".utf8), forKey: "allowedRisks")
            XCTAssertEqual(Checkup(defaults: defaults).reminderState(reminder), .active)
        }
    }

    func testMoreCloudKeysReopenWithoutSavingLocations() throws {
        try isolated { defaults in
            let model = Checkup(defaults: defaults)
            func cloud(_ count: Int) -> Tool {
                let context = ClaudePolicy(mode: "bypassPermissions").context(home: "/home")
                let keys = (1...count).map {
                    Evidence(.plaintextCloudSecret, .user, .observed(true),
                             source: Source(.aws, .aws, line: $0, field: .accessKey), target: Source.Path.aws.rawValue)
                }
                return Tool.real(Finding(.cloudCredential, context, facts: keys))
            }
            model.toggleReminder(try XCTUnwrap(cloud(2).reminder))
            XCTAssertEqual(model.reminderState(cloud(1).reminder), .allowed)
            XCTAssertEqual(model.reminderState(cloud(3).reminder), .changed)
            let saved = String(decoding: try XCTUnwrap(defaults.data(forKey: "allowedRisks")), as: UTF8.self)
            XCTAssertFalse(saved.contains("credentials"))
            XCTAssertFalse(saved.contains("aws_secret_access_key"))
        }
    }

    func testUnclearSessionCannotBeAllowed() throws {
        try isolated { defaults in
            let model = Checkup(defaults: defaults)
            model.toggleReminder(try XCTUnwrap(login(5).reminder))
            let context = AgentContext.load(.claude, files: LocalFiles(home: "/home"),
                                            session: Session(agent: .claude, flag: .uncertain))
            let key = Evidence(.unprotectedKey, .user, .observed(true), source: Source(.keys))
            let item = Tool.real(Finding(.sshLogin, context, facts: [key]))
            XCTAssertEqual(item.state, .unknown)
            XCTAssertNil(item.reminder)
            XCTAssertEqual(model.reminderState(item.reminder), .active)
        }
    }

    func testMutedSelectionStaysVisible() throws {
        try isolated { defaults in
            let model = Checkup(defaults: defaults)
            model.tools = [try login(2), try login(2, mode: nil)]
            model.toggleReminder(try XCTUnwrap(model.tools[0].reminder))
            XCTAssertTrue(model.showMuted)
            XCTAssertEqual(model.tool, 0)
            let reopened = Checkup(defaults: defaults)
            reopened.tools = model.tools
            reopened.reconcileSelection()
            XCTAssertEqual(reopened.tool, 1)
            reopened.tools.removeLast()
            reopened.reconcileSelection()
            XCTAssertTrue(reopened.showMuted)
            XCTAssertEqual(reopened.tool, 0)
        }
    }
}
