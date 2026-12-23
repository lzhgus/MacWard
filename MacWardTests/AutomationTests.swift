import XCTest
import ServiceManagement
import UserNotifications

@MainActor
final class AutomationTests: XCTestCase {
    private func isolated(_ test: (UserDefaults) async throws -> Void) async rethrows {
        let domain = "/private/tmp/macward-test-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: domain)!
        defer { removeTestPreferences(defaults, domain) }
        try await test(defaults)
    }

    func testWakeExplanationDistinguishesImmediateFromShortDelays() {
        func wake(_ delay: String) -> SystemItem {
            .commandResult(.wake, exit: 0, output: "screenLock delay is " + delay)
        }
        XCTAssertEqual(wake("immediate").wakeReason, "A password is required immediately after waking.")
        for delay in ["1 second", "60 seconds"] {
            XCTAssertEqual(wake(delay).wakeReason, "A password is required within one minute of waking.")
        }
    }

    func testDisabledReadersAndCounts() async {
        await isolated { defaults in
            let model = Checkup(defaults: defaults)
            model.setEnabled(false)
            model.setEnabled(false, checks: SystemCheck.allCases)
            model.readAccess = { _, _ in XCTFail("Disabled AI"); return .init() }
            await model.scan().value
            XCTAssertEqual(model.settings.count, 20)
            XCTAssertTrue(model.settings.allSatisfy { $0.state == .unchecked })
            XCTAssertEqual(model.state, .unchecked)
            XCTAssertEqual(model.normal + model.pending + model.unknown, 0)
            XCTAssertFalse(model.accessChecked)
            let empty = await MacPosture.scan(enabled: [], reader: { check in
                XCTFail("Unexpected read"); return .init(check, .off, .normal)
            }, information: { XCTFail("Unexpected info"); return [] })
            XCTAssertTrue(empty.0.isEmpty)
            let reopened = Checkup(defaults: defaults)
            XCTAssertFalse(reopened.accessEnabled)
            reopened.setEnabled(true, checks: [.disk])
            let result = await MacPosture.scan(enabled: reopened.enabledChecks, reader: { check in
                XCTAssertEqual(check, .disk)
                return .init(check, .off, .attention)
            }, information: { [] })
            await reopened.scan { result.0 }.value
            XCTAssertEqual(reopened.pending, 1)
            XCTAssertEqual(reopened.normal, 0)
            XCTAssertEqual(reopened.count(.system), 1)
            XCTAssertEqual(reopened.menuItems(.system).map(\.id), ["disk"])
            reopened.toggleReminder(result.0[0].reminder!)
            reopened.setEnabled(false, checks: [.disk])
            reopened.setEnabled(true, checks: [.disk])
            await reopened.scan { result.0 }.value
            XCTAssertEqual(reopened.allowedCount, 1)
            XCTAssertTrue(reopened.menuItems(.system).isEmpty)
        }
    }

    func testMenuIncludesOnlyActiveResultsAndLocatesByID() async {
        await isolated { defaults in
            let model = Checkup(defaults: defaults)
            model.checkedAt = .now
            model.tools = [Tool.credentialSample, Tool.loginSample(.unreadable), Tool.samples[0]]
            model.settings = SystemItem.samples
            XCTAssertEqual(model.menuItems(.access).map(\.state), [.high, .attention, .unknown])
            XCTAssertEqual(model.menuItems(.system).map(\.state), [.attention, .unknown])
            model.locate(model.tools[2].id, on: .access)
            XCTAssertEqual(model.tool, 2)
            model.locate("stealth", on: .system)
            XCTAssertEqual(model.settings[model.setting!].check, .stealth)
            model.toggleReminder(model.tools[2].reminder!)
            XCTAssertEqual(model.menuItems(.access).map(\.state), [.attention, .unknown])
            model.locate("missing", on: .access)
            XCTAssertEqual(model.page, .access)
            XCTAssertEqual(model.count(.access), 1)
        }
    }

    func testPauseAndFrequencyPersist() async {
        await isolated { defaults in
            var time = Date()
            let model = Checkup(defaults: defaults, now: { time })
            XCTAssertEqual(model.frequency, .daily)
            XCTAssertFalse(model.notifications)
            model.frequency = .sixHours
            model.pause(hours: 24)
            let other = Checkup(defaults: defaults, now: { time })
            XCTAssertTrue(other.pauseActive)
            XCTAssertEqual(other.frequency, .sixHours)
            time.addTimeInterval(86400)
            XCTAssertFalse(other.pauseActive)
            other.pause(hours: 168)
            other.pause(hours: 0)
            XCTAssertFalse(other.pauseActive)
        }
    }

    func testDeniedNotificationsAndLoginUseSystemState() async {
        await isolated { defaults in
            var status = UNAuthorizationStatus.notDetermined
            var requests = 0
            var login = SMAppService.Status.notRegistered
            let controls = SystemControls(loginStatus: { login }, setLogin: { login = $0 ? .requiresApproval : .notRegistered },
                                          authorization: { status }, request: {
                requests += 1
                status = .denied
                return false
            })
            let model = Checkup(defaults: defaults, controls: controls)
            await model.refreshControls()
            XCTAssertEqual(requests, 0)
            await model.setNotifications(true)
            await model.setNotifications(true)
            XCTAssertEqual(requests, 1)
            XCTAssertTrue(model.denied)
            XCTAssertFalse(model.notifications)
            model.setLogin(true)
            XCTAssertEqual(model.login, .requiresApproval)
            login = .enabled
            await model.refreshControls()
            XCTAssertEqual(model.login, .enabled)
            model.setLogin(false)
            XCTAssertEqual(model.login, .notRegistered)
        }
    }

    func testFirstManualCheckStartsClockAndWakeOnlyCatchesUpOnce() async {
        await isolated { defaults in
            var time = Date()
            let clock = { time }
            let first = Checkup(defaults: defaults, now: clock)
            first.setEnabled(false, checks: SystemCheck.allCases)
            first.readAccess = { _, _ in .init() }
            time.addTimeInterval(86400)
            XCTAssertNil(first.checkIfDue())
            await first.scan().value
            XCTAssertEqual(first.nextCheck, time.addingTimeInterval(86400))
            let second = Checkup(defaults: defaults, now: clock)
            second.readAccess = { _, folders in
                XCTAssertTrue(folders.isEmpty)
                return .init()
            }
            XCTAssertNil(second.checkIfDue())
            time.addTimeInterval(15)
            let startup = second.checkIfDue()
            XCTAssertNotNil(startup)
            XCTAssertNil(second.checkIfDue())
            await startup?.value
            second.frequency = .sixHours
            time.addTimeInterval(21600)
            second.previewing = true
            XCTAssertNil(second.checkIfDue())
            second.previewing = false
            let scheduled = second.checkIfDue()
            XCTAssertNotNil(scheduled)
            await scheduled?.value
            second.willSleep()
            time.addTimeInterval(86400)
            XCTAssertNil(second.checkIfDue())
            second.didWake()
            second.didWake()
            time.addTimeInterval(179)
            XCTAssertNil(second.checkIfDue())
            time.addTimeInterval(1)
            let wake = second.checkIfDue()
            XCTAssertNotNil(wake)
            await wake?.value
            XCTAssertNil(second.checkIfDue())
            second.frequency = .manual
            time.addTimeInterval(86400)
            XCTAssertNil(second.checkIfDue())
            XCTAssertNil(Checkup(defaults: defaults, now: clock).nextCheck)
        }
    }

    func testTimeoutReleasesUIWithoutPublishingLateResults() async {
        await isolated { defaults in
            let model = Checkup(defaults: defaults)
            let old = [SystemItem(.login, .off, .normal)]
            await model.scan { old }.value
            let date = model.checkedAt
            let (stream, signal) = AsyncStream<CheckedContinuation<[SystemItem], Never>>.makeStream()
            var iterator = stream.makeAsyncIterator()
            model.timeout = .milliseconds(30)
            let job = model.scan { await withCheckedContinuation { signal.yield($0) } }
            let blocked = await iterator.next()
            for _ in 0..<100 where model.isChecking { try? await Task.sleep(for: .milliseconds(5)) }
            XCTAssertTrue(model.timedOut)
            XCTAssertFalse(model.isChecking)
            XCTAssertEqual(model.checkedAt, date)
            blocked?.resume(returning: [.init(.login, .on, .attention)])
            await job.value
            XCTAssertEqual(model.settings, old)
            XCTAssertEqual(model.checkedAt, date)
            await model.scan { old }.value
            XCTAssertFalse(model.timedOut)
        }
    }

    func testAutomaticRefreshKeepsProjectSelectionAndTimestamp() async {
        await isolated { defaults in
            var time = Date()
            let model = Checkup(defaults: defaults, now: { time })
            model.setEnabled(false, checks: SystemCheck.allCases)
            let folder = "/private/tmp/test-scope"
            let context = AgentContext(agent: .claude, session: nil, project: folder)
            let change = Finding(.administrator, context, facts: [])
            let sample = Tool.credentialSample.finding!
            model.readAccess = { _, paths in
                XCTAssertEqual(paths, [folder])
                return .init(rows: [change])
            }
            await model.changeProjects(adding: [folder]).value
            let old = model.projectCheckedAt
            let id = model.tools[0].id
            model.fixNotice = "Done"
            model.readAccess = { _, paths in
                XCTAssertTrue(paths.isEmpty)
                return .init(rows: [sample])
            }
            time.addTimeInterval(86400)
            await model.checkIfDue()?.value
            XCTAssertEqual(model.tool, 1)
            XCTAssertEqual(model.tools[model.tool].id, id)
            XCTAssertEqual(model.projectCheckedAt, old)
            XCTAssertEqual(model.checkedAt, time)
            XCTAssertNotNil(model.fixNotice)
            XCTAssertTrue(model.lastWasAutomatic)
            XCTAssertNil(Checkup(defaults: defaults).projectCheckedAt)
        }
    }

    func testBaselineNewWorseBetterUnknownRecoveryMutedAndScoped() {
        let off = SystemItem(.firewall, .off, .attention)
        let missing = SystemItem(.firewall, .unavailable, .unknown)
        let on = SystemItem(.firewall, .on, .normal)
        let none = AllowedRisks(version: 1, records: [])
        var base = IssueBaseline()
        XCTAssertEqual(base.compare(tools: [], settings: [off], allowed: none), 0)
        XCTAssertEqual(base.compare(tools: [], settings: [missing], allowed: none), 0)
        XCTAssertEqual(base.compare(tools: [], settings: [off], allowed: none), 0)
        XCTAssertEqual(base.compare(tools: [], settings: [on], allowed: none), 0)
        XCTAssertEqual(base.compare(tools: [], settings: [off], allowed: none), 1)
        let muted = AllowedRisks(version: 1, records: [off.reminder!])
        XCTAssertEqual(base.compare(tools: [], settings: [on], allowed: muted), 0)
        XCTAssertEqual(base.compare(tools: [], settings: [off], allowed: muted), 0)
        let key = Evidence(.unprotectedKey, .user, .observed(true), source: Source(.keys, .ssh))
        func login(_ mode: String, _ folder: String) -> Tool {
            var context = ClaudePolicy(mode: mode).context(home: "/private/test")
            context.project = folder
            context.evidence = context.evidence.map {
                Evidence($0.capability, context.scope, $0.status, source: $0.source)
            }
            return Tool.real(Finding(.sshLogin, context, facts: [key]))
        }
        let folder = "/private/tmp/private-label"
        let review = login("auto", folder), warning = login("bypassPermissions", folder)
        XCTAssertEqual(review.state, .attention)
        XCTAssertEqual(warning.state, .high)
        XCTAssertEqual(base.compare(tools: [review], settings: [], allowed: none), 1)
        XCTAssertEqual(base.compare(tools: [warning], settings: [], allowed: none), 1)
        XCTAssertEqual(base.compare(tools: [review], settings: [], allowed: none), 0)
        XCTAssertEqual(base.compare(tools: [login("auto", folder + "2")], settings: [], allowed: none), 1)
        XCTAssertFalse(base.levels!.keys.contains { $0.contains("private-label") || $0.lowercased().contains("claude") })
        XCTAssertEqual(base.compare(tools: [], settings: [], allowed: none, checkedProjects: [review.scope.folderID!]), 0)
        XCTAssertEqual(base.compare(tools: [review], settings: [], allowed: none), 1)
    }

    func testSessionCanReturnAfterExitButNotAfterAFailedListing() {
        let warning = Tool.samples[0]
        let none = AllowedRisks(version: 1, records: [])
        var baseline = IssueBaseline()
        func scan(_ tools: [Tool], complete: Bool = true) -> Int {
            baseline.compare(tools: tools, settings: [], allowed: none, sessionsChecked: complete)
        }
        XCTAssertEqual(scan([warning]), 0)
        XCTAssertEqual(scan([], complete: false), 0)
        XCTAssertEqual(scan([warning]), 0)
        XCTAssertEqual(scan([]), 0)
        XCTAssertEqual(scan([warning]), 1)
    }

    func testOnlyFreshUnmutedIssuesNotifyAndPauseDoesNotReplay() async {
        await isolated { defaults in
            var time = Date()
            var messages: [Int] = []
            let controls = SystemControls(loginStatus: { .notRegistered }, setLogin: { _ in XCTFail() },
                                          authorization: { .authorized }, request: { XCTFail(); return false },
                                          send: { messages.append($0) })
            let model = Checkup(defaults: defaults, controls: controls, now: { time })
            model.setEnabled(false, checks: SystemCheck.allCases)
            await model.setNotifications(true)
            let warning = Tool.samples[0], review = Tool.credentialSample
            model.readAccess = { _, _ in .init() }
            await model.scan().value
            model.toggleReminder(review.reminder!)
            model.readAccess = { _, _ in .init(rows: [review.finding!]) }
            await model.scan().value
            XCTAssertFalse(model.newIssues)
            model.readAccess = { _, _ in .init(rows: [warning.finding!, review.finding!]) }
            await model.scan().value
            XCTAssertTrue(model.newIssues)
            XCTAssertEqual(messages, [1])
            model.clearBadge()
            let reopened = Checkup(defaults: defaults, controls: controls, now: { time })
            reopened.readAccess = model.readAccess
            await reopened.scan().value
            XCTAssertFalse(reopened.newIssues)
            model.pause(hours: 1)
            model.toggleReminder(review.reminder!)
            let normal = Tool.cloudSample(.observed(false))
            model.readAccess = { _, _ in .init(rows: [normal.finding!]) }
            await model.scan().value
            model.readAccess = { _, _ in .init(rows: [review.finding!]) }
            await model.scan().value
            time.addTimeInterval(3601)
            await model.scan().value
            XCTAssertFalse(model.newIssues)
            XCTAssertEqual(messages, [1])
        }
    }
}
