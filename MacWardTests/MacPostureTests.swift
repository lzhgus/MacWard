import XCTest

final class MacPostureTests: XCTestCase {
    func testImmediateCommandCollectsBothStreams() async {
        let start = ContinuousClock.now
        let result = await runCheckCommand("/bin/sh", ["-c", "printf out; printf err >&2; exit 7"], timeout: 0.5)
        XCTAssertEqual(result?.exit, 7)
        XCTAssertEqual(result?.output, "outerr")
        XCTAssertLessThan(start.duration(to: .now), .seconds(1))
    }

    func testCommandTimeoutTerminatesChild() async {
        let start = ContinuousClock.now
        let result = await runCheckCommand("/bin/sleep", ["10"], timeout: 0.15)
        XCTAssertNil(result)
        XCTAssertLessThan(start.duration(to: .now), .seconds(1))
    }

    func testInheritedPipeCannotBlockCompletion() async {
        let start = ContinuousClock.now
        let result = await runCheckCommand("/bin/sh", ["-c", "printf partial; /bin/sleep 1.5 & exit 0"], timeout: 0.15)
        XCTAssertNil(result)
        XCTAssertLessThan(start.duration(to: .now), .seconds(1))
    }

    func testCancellingCommandWithInheritedPipeReturnsPromptly() async throws {
        let task = Task {
            await runCheckCommand("/bin/sh", ["-c", "/bin/sleep 1.5 & exit 0"], timeout: 5)
        }
        try await Task.sleep(for: .milliseconds(100))
        let start = ContinuousClock.now
        task.cancel()
        let result = await task.value
        XCTAssertNil(result)
        XCTAssertLessThan(start.duration(to: .now), .milliseconds(750))
    }

    func testProtectionCommandsRequireExactSuccessfulOutput() {
        let pairs: [(SystemCheck, String, String)] = [
            (.disk, "FileVault is On.", "FileVault is Off."),
            (.sip, "System Integrity Protection status: enabled.", "System Integrity Protection status: disabled."),
            (.gate, "assessments enabled", "assessments disabled"),
            (.firewall, "Firewall is enabled. (State = 1)", "Firewall is disabled. (State = 0)")
        ]
        for (check, on, off) in pairs {
            XCTAssertEqual(SystemItem.commandResult(check, exit: 0, output: on + "\n"), .init(check, .on, .normal))
            XCTAssertEqual(SystemItem.commandResult(check, exit: 0, output: off), .init(check, .off, .attention))
            XCTAssertEqual(SystemItem.commandResult(check, exit: 1, output: on).state, .unknown)
            for text in ["", "unrecognized", on + " custom", off + "\n" + on] {
                XCTAssertEqual(SystemItem.commandResult(check, exit: 0, output: text).state, .unknown)
            }
        }
        XCTAssertEqual(SystemItem.commandResult(.firewall, exit: 0, output: "Firewall is enabled. (State = 2)").state, .normal)
        for operation in ["Encryption", "Decryption"] {
            let output = "FileVault is On.\n\(operation) in progress: 42%"
            XCTAssertEqual(SystemItem.commandResult(.disk, exit: 0, output: output), .init(.disk, .changing, .unknown))
        }
        let custom = "System Integrity Protection status: unknown (Custom Configuration)."
        XCTAssertEqual(SystemItem.commandResult(.sip, exit: 0, output: custom), .init(.sip, .custom, .unknown))
    }

    func testWakeDelayBoundaryAndLogPrefix() {
        func parse(_ text: String, exit: Int32 = 0) -> SystemItem {
            .commandResult(.wake, exit: exit, output: text)
        }
        let immediate = "screenLock delay is immediate"
        XCTAssertEqual(parse("2026-12-22 18:11:14.451 sysadminctl[123:456] " + immediate), .init(.wake, .immediate, .normal))
        XCTAssertEqual(parse("screenLock delay is 60 seconds"), .init(.wake, .seconds(60), .normal))
        XCTAssertEqual(parse("screenLock delay is 61 seconds"), .init(.wake, .seconds(61), .attention))
        XCTAssertEqual(parse("screenLock is off"), .init(.wake, .off, .attention))
        XCTAssertEqual(parse(immediate, exit: 1).state, .unknown)
        for text in ["", "screenLock delay is -1 seconds", "screenLock delay is 1 minute", "error: " + immediate] {
            XCTAssertEqual(parse(text).state, .unknown)
        }
    }

    func testGatekeeperAcceptsOnlyExactDisabledOutputOnNonzeroExit() {
        for code: Int32 in [1, 3, 113, 255] {
            XCTAssertEqual(SystemItem.commandResult(.gate, exit: code, output: "assessments disabled\n"),
                           .init(.gate, .off, .attention))
            for text in ["assessments enabled", "assessments disabled temporarily", "error", ""] {
                XCTAssertEqual(SystemItem.commandResult(.gate, exit: code, output: text).state, .unknown)
            }
        }
    }

    func testMissingServiceRequiresInstalledDaemonToConfirmOff() {
        for check in [SystemCheck.remote, .files, .screen] {
            XCTAssertEqual(SystemItem.commandResult(check, exit: 0, output: ""), .init(check, .on, .attention))
            XCTAssertEqual(SystemItem.commandResult(check, exit: 113, output: "ignored", serviceFileExists: true),
                           .init(check, .off, .normal))
            XCTAssertEqual(SystemItem.commandResult(check, exit: 113, output: "ignored", serviceFileExists: false),
                           .init(check, .unavailable, .unknown))
            for code: Int32 in [1, 2, 9, 112, 114] {
                XCTAssertEqual(SystemItem.commandResult(check, exit: code, output: "disabled", serviceFileExists: true).state, .unknown)
            }
        }
    }

    func testUpdateSwitchesAreIndependent() {
        for check in SystemCheck.Group.updates.checks {
            let all = Dictionary(uniqueKeysWithValues: check.updateKeys.map { ($0, true as Any) })
            XCTAssertEqual(SystemItem.update(check, all), .init(check, .on, .normal))
            for key in check.updateKeys {
                var values = all
                values[key] = 0
                XCTAssertEqual(SystemItem.update(check, values).state, .attention)
                XCTAssertEqual(SystemItem.update(check, values, managed: true).state, .unknown)
                XCTAssertEqual(SystemItem.update(check, all, managed: true).state, .unknown)
                XCTAssertEqual(SystemItem.update(check, all, effective: values).state, .unknown)
                XCTAssertEqual(SystemItem.update(check, values, effective: all).state, .unknown)
                XCTAssertEqual(SystemItem.update(check, all, effective: [:]).state, .unknown)
                for invalid: Any? in [nil, "1", 2, -1] {
                    values[key] = invalid
                    XCTAssertEqual(SystemItem.update(check, values).state, .unknown)
                }
            }
        }
        XCTAssertEqual(SystemItem.update(.security, ["CriticalUpdateInstall": false]).state, .unknown)
        XCTAssertEqual(SystemItem.update(.security, ["CriticalUpdateInstall": true, "ConfigDataInstall": false]).value, .incomplete)
    }

    func testExplicitlyDisabledAutomaticChecksAffectOnlyDownloads() {
        let key = "AutomaticCheckEnabled"
        let enabled = Dictionary(uniqueKeysWithValues: SystemCheck.Group.updates.checks.flatMap(\.updateKeys).map { ($0, true) })
        var disabled = enabled
        disabled[key] = false
        let download = SystemItem.update(.download, disabled, effective: disabled)
        XCTAssertEqual(download.state, .attention)
        XCTAssertEqual(download.failures, [key])
        for check in [SystemCheck.install, .security, .store] {
            XCTAssertEqual(SystemItem.update(check, disabled).state, .normal)
        }
        XCTAssertEqual(SystemItem.update(.download, enabled, effective: enabled).state, .normal)
        XCTAssertEqual(SystemItem.update(.download, disabled, managed: true).state, .unknown)
        XCTAssertEqual(SystemItem.update(.download, enabled, effective: disabled).state, .unknown)
        XCTAssertEqual(SystemItem.update(.download, disabled, effective: enabled).state, .unknown)
        XCTAssertEqual(SystemItem.update(.download, ["AutomaticDownload": true, key: "no"]).state, .unknown)
        XCTAssertEqual(SystemItem.update(.download, ["AutomaticDownload": true, key: true]).state, .normal)
    }

    private func chinese(_ key: String) throws -> String? {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("MacWard/Localizable.xcstrings")
        let catalog = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        let strings = catalog?["strings"] as? [String: [String: Any]]
        let translations = strings?[key]?["localizations"] as? [String: [String: [String: String]]]
        return translations?["zh-Hans"]?["stringUnit"]?["value"]
    }

    func testMissingSwitchExplanationIncludesBothReasons() throws {
        XCTAssertEqual(try chinese("macOS has no record of this setting, or your organization manages it."),
                       "系统没有记录这个开关，或者它由组织管理。")
    }

    func testChineseCheckedDateOrder() throws {
        XCTAssertEqual(try chinese("Checked %@"), "检查于 %@")
    }

    func testFiveGroupsAndConditionalStealth() {
        let checks = SystemCheck.Group.allCases.flatMap(\.checks)
        XCTAssertEqual(checks.count, 20)
        XCTAssertEqual(Set(checks), Set(SystemCheck.allCases))
        XCTAssertEqual(SystemCheck.Group.allCases.map { $0.checks.count }, [2, 8, 4, 3, 3])
        XCTAssertTrue(SystemItem(.firewall, .on, .normal).checkStealth)
        XCTAssertFalse(SystemItem(.firewall, .off, .attention).checkStealth)
        XCTAssertFalse(SystemItem(.firewall, .unavailable, .unknown).checkStealth)
    }

    func testStealthOutput() {
        func parse(_ text: String, exit: Int32 = 0) -> CheckState {
            SystemItem.commandResult(.stealth, exit: exit, output: text).state
        }
        XCTAssertEqual(parse("Firewall stealth mode is enabled"), .normal)
        XCTAssertEqual(parse("Stealth mode enabled."), .normal)
        XCTAssertEqual(parse("Stealth mode is off"), .attention)
        XCTAssertEqual(parse("Firewall stealth mode is disabled"), .attention)
        XCTAssertEqual(parse("Stealth mode enabled", exit: 1), .unknown)
        for invalid in ["", "not enabled", "Stealth mode yes", "Stealth mode on\nStealth mode off"] {
            XCTAssertEqual(parse(invalid), .unknown)
        }
    }

    func testPrintingRequiresAllThreeSwitches() {
        func parse(_ text: String, exit: Int32 = 0) -> SystemItem {
            .commandResult(.printing, exit: exit, output: text)
        }
        let keys = ["_share_printers", "_remote_admin", "_remote_any"]
        let off = keys.map { $0 + "=0" }.joined(separator: "\n")
        XCTAssertEqual(parse(off + "\n_debug_logging=0\nOtherSetting=").state, .normal)
        XCTAssertEqual(parse(off, exit: 1).state, .unknown)
        for key in keys {
            let on = off.replacingOccurrences(of: key + "=0", with: key + "=1")
            XCTAssertEqual(parse(on).state, .attention)
            XCTAssertNotEqual(parse(on).value, .off)
            XCTAssertEqual(parse(on + "\n" + key + "=0").state, .unknown)
            for invalid in ["", key + "=", key + "=maybe", key + "=2"] {
                XCTAssertEqual(parse(off.replacingOccurrences(of: key + "=0", with: invalid)).state, .unknown)
            }
        }
    }

    func testLoginRequiresReadableDomain() {
        XCTAssertEqual(SystemItem.login(domainReadable: true, user: nil), .init(.login, .off, .normal))
        XCTAssertEqual(SystemItem.login(domainReadable: true, user: "fixture"), .init(.login, .on, .attention))
        XCTAssertEqual(SystemItem.login(domainReadable: false, user: nil).state, .unknown)
        XCTAssertEqual(SystemItem.login(domainReadable: true, user: 1).state, .unknown)
        XCTAssertEqual(SystemItem.login(domainReadable: true, user: "").state, .unknown)
    }

    func testAirDropAndAirPlay() {
        XCTAssertEqual(SystemItem.airDrop("Everyone"), .init(.drop, .everyone, .attention))
        XCTAssertEqual(SystemItem.airDrop("Contacts Only"), .init(.drop, .contacts, .normal))
        XCTAssertEqual(SystemItem.airDrop("Off"), .init(.drop, .off, .normal))
        XCTAssertEqual(SystemItem.airDrop("EveryoneElse").state, .unknown)
        XCTAssertEqual(SystemItem.airDrop(nil).state, .unknown)
        XCTAssertEqual(SystemItem.airPlay(true), .init(.airplay, .on, .unknown))
        XCTAssertEqual(SystemItem.airPlay(false), .init(.airplay, .off, .normal))
        XCTAssertEqual(SystemItem.airPlay(nil), .init(.airplay, .unavailable, .unknown))
        XCTAssertEqual(SystemItem.airPlay("false").state, .unknown)
    }

    @MainActor
    func testSystemPrioritiesFollowImpactRegardlessOfInputOrder() {
        let model = Checkup()
        let issues = [SystemItem(.disk, .off, .attention), SystemItem(.drop, .everyone, .attention),
                      SystemItem(.files, .on, .attention), SystemItem(.firewall, .off, .attention),
                      SystemItem(.sip, .off, .attention)]
        for items in [issues, Array(issues.reversed()), [issues[3], issues[1], issues[4], issues[2], issues[0]]] {
            model.settings = items
            XCTAssertEqual(Priority.topThree(model.priorities).map(\.id), ["disk", "sip", "files"])
        }
        let mixed = model.priorities + [Priority("zed", .attention)]
        XCTAssertEqual(Priority.topThree(mixed).map(\.id), ["zed", "disk", "sip"])
    }

    @MainActor
    func testCancelledScanCannotOverwriteNewerResult() async {
        let model = Checkup()
        let (stream, started) = AsyncStream<CheckedContinuation<[SystemItem], Never>>.makeStream()
        var iterator = stream.makeAsyncIterator()
        let old = model.scan {
            await withCheckedContinuation { continuation in
                started.yield(continuation)
            }
        }
        let blocked = await iterator.next()
        XCTAssertTrue(model.isChecking)
        XCTAssertNil(model.checkedAt)
        let latest = [SystemItem(.disk, .on, .normal)]
        await model.scan { latest }.value
        let date = model.checkedAt
        XCTAssertNotNil(date)
        blocked?.resume(returning: [.init(.disk, .off, .attention)])
        await old.value
        XCTAssertTrue(old.isCancelled)
        XCTAssertEqual(model.settings, latest)
        XCTAssertEqual(model.checkedAt, date)
        XCTAssertFalse(model.isChecking)
    }

    @MainActor
    func testRefreshKeepsPreviousResultsUntilComplete() async {
        let model = Checkup()
        let before = [SystemItem(.screen, .off, .normal)]
        await model.scan { before }.value
        let date = model.checkedAt
        let (stream, resume) = AsyncStream<[SystemItem]>.makeStream()
        let refresh = model.scan {
            for await items in stream { return items }
            return []
        }
        XCTAssertTrue(model.isChecking)
        XCTAssertEqual(model.checkedAt, date)
        XCTAssertEqual(model.settings, before)
        let after = [SystemItem(.screen, .on, .attention)]
        resume.yield(after)
        resume.finish()
        await refresh.value
        XCTAssertEqual(model.settings, after)
        XCTAssertFalse(model.isChecking)
    }
}
