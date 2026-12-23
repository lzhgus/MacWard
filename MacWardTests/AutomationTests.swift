import XCTest
import AppKit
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
            time.addTimeInterval(180)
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
            XCTAssertEqual(model.manualTimeout, .seconds(60))
            XCTAssertEqual(model.automaticTimeout, .seconds(15))
            for automatic in [false, true] {
                model.manualTimeout = automatic ? .seconds(60) : .milliseconds(30)
                model.automaticTimeout = automatic ? .milliseconds(30) : .seconds(15)
                let job = model.scan(automatic: automatic) { await withCheckedContinuation { signal.yield($0) } }
                let blocked = await iterator.next()
                for _ in 0..<100 where model.isChecking { try? await Task.sleep(for: .milliseconds(5)) }
                XCTAssertTrue(model.timedOut)
                XCTAssertFalse(model.isChecking)
                XCTAssertEqual(model.checkedAt, date)
                blocked?.resume(returning: [.init(.login, .on, .attention)])
                await job.value
                XCTAssertEqual(model.settings, old)
                XCTAssertEqual(model.checkedAt, date)
            }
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

    @objc private func unexpectedTick(_ timer: Timer) { XCTFail("Test timers must not be scheduled") }

    func testStartupTimerIsSeparateFromMinutePolling() async {
        await isolated { defaults in
            let time = Date()
            let model = Checkup(defaults: defaults, now: { time })
            let tick = #selector(unexpectedTick(_:))
            let timers = model.checkTimers(target: self, selector: tick)
            defer { timers.forEach { $0.invalidate() } }
            XCTAssertEqual(timers.count, 1)
            XCTAssertEqual(timers.last?.timeInterval, 60)
            XCTAssertEqual(timers.last?.fireDate, time.addingTimeInterval(60))
            XCTAssertEqual(timers.last?.tolerance, 10)
            defaults.set(true, forKey: "manualCheckCompleted")
            let next = Checkup(defaults: defaults, now: { time }).checkTimers(target: self, selector: tick)
            defer { next.forEach { $0.invalidate() } }
            XCTAssertEqual(next.count, 2)
            XCTAssertEqual(next.first?.timeInterval, 0)
            XCTAssertEqual(next.first?.fireDate, time.addingTimeInterval(180))
        }
    }

    func testNotificationClickTargetsOverviewOnlyForDefaultAction() {
        XCTAssertEqual(Page.notificationTarget(for: UNNotificationDefaultActionIdentifier), .overview)
        XCTAssertNil(Page.notificationTarget(for: UNNotificationDismissActionIdentifier))
    }

    func testBadgedIconRetainsOriginalAndAddsSeparatedTemplateDot() throws {
        let icon = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { bounds in
            NSColor.black.setFill()
            bounds.insetBy(dx: 3, dy: 3).fill()
            return true
        }
        let marked = icon.addingIssueDot()
        XCTAssertTrue(marked.isTemplate)
        XCTAssertEqual(marked.size, icon.size)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(marked.tiffRepresentation)))
        func alpha(_ x: Int) -> CGFloat? {
            bitmap.colorAt(x: x * bitmap.pixelsWide / 18, y: (17 - x) * bitmap.pixelsHigh / 18)?.alphaComponent
        }
        XCTAssertEqual(alpha(8), 1)
        XCTAssertLessThan(try XCTUnwrap(alpha(13)), 0.4)
        XCTAssertEqual(alpha(16), 1)
    }

    func testManualCheckUpdatesBaselineSilently() async {
        await isolated { defaults in
            var messages: [Int] = []
            let controls = SystemControls(loginStatus: { .notRegistered }, setLogin: { _ in XCTFail() },
                                          authorization: { .authorized }, request: { XCTFail(); return false },
                                          send: { messages.append($0) })
            let model = Checkup(defaults: defaults, controls: controls)
            model.setEnabled(false, checks: SystemCheck.allCases)
            await model.setNotifications(true)
            model.readAccess = { _, _ in .init() }
            await model.scan().value
            model.readAccess = { _, _ in .init(rows: [Tool.credentialSample.finding!]) }
            await model.scan().value
            XCTAssertFalse(model.newIssues)
            XCTAssertTrue(messages.isEmpty)
            await model.scan(automatic: true).value
            XCTAssertFalse(model.newIssues)
            XCTAssertTrue(messages.isEmpty)

            var frontmost = true
            model.mainWindowIsFrontmost = { frontmost }
            model.readAccess = { _, _ in .init(rows: [Tool.samples[0].finding!]) }
            await model.scan(automatic: true).value
            XCTAssertFalse(model.newIssues)
            XCTAssertTrue(messages.isEmpty)
            frontmost = false
            await model.scan(automatic: true).value
            XCTAssertFalse(model.newIssues)
            XCTAssertTrue(messages.isEmpty)
        }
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
            await model.scan(automatic: true).value
            XCTAssertFalse(model.newIssues)
            model.readAccess = { _, _ in .init(rows: [warning.finding!, review.finding!]) }
            await model.scan(automatic: true).value
            XCTAssertTrue(model.newIssues)
            XCTAssertEqual(messages, [1])
            model.clearBadge()
            let reopened = Checkup(defaults: defaults, controls: controls, now: { time })
            reopened.readAccess = model.readAccess
            await reopened.scan(automatic: true).value
            XCTAssertFalse(reopened.newIssues)
            model.pause(hours: 1)
            model.toggleReminder(review.reminder!)
            let normal = Tool.cloudSample(.observed(false))
            model.readAccess = { _, _ in .init(rows: [normal.finding!]) }
            await model.scan(automatic: true).value
            model.readAccess = { _, _ in .init(rows: [review.finding!]) }
            await model.scan(automatic: true).value
            time.addTimeInterval(3601)
            await model.scan(automatic: true).value
            XCTAssertFalse(model.newIssues)
            XCTAssertEqual(messages, [1])
        }
    }

    func testHighestSessionLevelWinsOnceInBothOrders() {
        let none = AllowedRisks(version: 1, records: [])
        func row(_ extra: Bool) -> Tool {
            var session = Session(agent: .claude, flag: .bypass)
            session.extraPermissions = extra
            let context = ClaudePolicy().context(home: "/private/tmp/demo", session: session)
            let key = Evidence(.unprotectedKey, .user, .observed(extra), source: Source(.keys, .ssh))
            return Tool.real(Finding(.sshLogin, context, facts: [key]))
        }
        let warning = row(true)
        let normal = row(false)
        XCTAssertEqual(normal.state, .normal)
        XCTAssertEqual(warning.state, .high)
        for pair in [[warning, normal], [normal, warning]] {
            var baseline = IssueBaseline([:])
            for round in 1...3 {
                XCTAssertEqual(baseline.compare(tools: pair, settings: [], allowed: none, sessionsChecked: true),
                               round == 1 ? 1 : 0)
                XCTAssertEqual(Array(baseline.levels!.values), [2])
            }
            XCTAssertEqual(baseline.compare(tools: [warning, warning], settings: [], allowed: none), 0)
        }
    }

    // Exercise the AppKit contract without ordering a window on screen.
    func testClosingHiddenPanelPostsWillClose() async {
        _ = NSApplication.shared
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 10, height: 10),
                            styleMask: [.nonactivatingPanel], backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        let closed = expectation(forNotification: NSWindow.willCloseNotification, object: panel)
        XCTAssertFalse(panel.isVisible)
        panel.close()
        await fulfillment(of: [closed], timeout: 1)
        XCTAssertFalse(panel.isVisible)
    }

    func testPackageBuffersClearedOnSuccessAndDecodingFailure() {
        let text = "npmMinimalAgeGate: 1d\nnpmAuthToken: synthetic"
        var bytes = Data(text.utf8)
        XCTAssertEqual(SystemInfo.decodePackageConfig(clearing: &bytes), text)
        XCTAssertEqual(bytes, Data(count: text.utf8.count))
        bytes = Data([255, 1, 2])
        XCTAssertNil(SystemInfo.decodePackageConfig(clearing: &bytes))
        XCTAssertEqual(bytes, Data(count: 3))
    }

    func testSleepCancelsAutomaticButNotManualAppUpdate() async throws {
        try await isolated { defaults in
            defaults.set(true, forKey: "appUpdates")
            let model = Checkup(defaults: defaults)
            model.updates = AppUpdates(defaults: defaults, home: "/private/tmp/macward-test-" + UUID().uuidString,
                                       installed: { XCTFail(); return [] }, fetch: { _ in throw URLError(.cancelled) })
            let job = try XCTUnwrap(model.updates.refresh(automatic: true))
            model.willSleep()
            XCTAssertTrue(job.isCancelled)
            await job.value
            XCTAssertFalse(model.updates.busy)
            XCTAssertFalse(model.updates.failed)
            model.didWake()
            let manual = try XCTUnwrap(model.updates.refresh())
            model.willSleep()
            XCTAssertFalse(manual.isCancelled)
            await manual.value
        }
    }

    func testTimedOutAutomaticCheckRetriesOnlyOnceBeforeNormalInterval() async {
        await isolated { defaults in
            var time = Date()
            defaults.set(true, forKey: "manualCheckCompleted")
            let model = Checkup(defaults: defaults, now: { time })
            model.frequency = .sixHours
            model.setEnabled(false, checks: SystemCheck.allCases)
            model.automaticTimeout = .milliseconds(25)
            model.readAccess = { _, _ in
                try? await Task.sleep(for: .seconds(1))
                return .init()
            }
            for delay in [900, 21600, 900] {
                time = model.nextCheck!
                await model.checkIfDue()?.value
                XCTAssertTrue(model.timedOut)
                XCTAssertEqual(model.nextCheck, time.addingTimeInterval(TimeInterval(delay)))
            }
            time = model.nextCheck!
            model.readAccess = { _, _ in .init() }
            await model.checkIfDue()?.value
            XCTAssertFalse(model.timedOut)
            XCTAssertEqual(model.nextCheck, time.addingTimeInterval(21600))
        }
    }

    func testSleepCancelsOnlyAutomaticCheckAndWakeMakesUpOnce() async throws {
        try await isolated { defaults in
            var time = Date()
            defaults.set(true, forKey: "manualCheckCompleted")
            let model = Checkup(defaults: defaults, now: { time })
            model.setEnabled(false, checks: SystemCheck.allCases)
            let (stream, signal) = AsyncStream<CheckedContinuation<AgentScan.Results, Never>>.makeStream()
            var iterator = stream.makeAsyncIterator()
            model.readAccess = { _, _ in await withCheckedContinuation { signal.yield($0) } }
            time = model.nextCheck!
            let task = try XCTUnwrap(model.checkIfDue())
            let pending = await iterator.next()
            model.willSleep()
            XCTAssertTrue(task.isCancelled)
            XCTAssertFalse(model.isChecking)
            XCTAssertFalse(model.timedOut)
            signal.finish()
            pending?.resume(returning: .init())
            await task.value
            XCTAssertNil(model.checkedAt)
            model.didWake()
            model.readAccess = { _, _ in .init() }
            time.addTimeInterval(179)
            XCTAssertNil(model.checkIfDue())
            time.addTimeInterval(1)
            let makeup = model.checkIfDue()
            XCTAssertNotNil(makeup)
            await makeup?.value
            XCTAssertNil(model.checkIfDue())
            XCTAssertFalse(model.timedOut)
            let manual = model.scan()
            model.willSleep()
            XCTAssertFalse(manual.isCancelled)
            await manual.value
        }
    }

    func testRemovingProjectClearsOnlyItsBaseline() async throws {
        try await isolated { defaults in
            let a = "/private/tmp/project-a", b = "/private/tmp/project-b"
            let first = try XCTUnwrap(Scope.project(a).folderID)
            let second = try XCTUnwrap(Scope.project(b).folderID)
            defaults.set([a, b], forKey: "projectFolders")
            defaults.set([first + "|one": 1, first + "|two": 2, second + "|one": 2, "disk": 1], forKey: "issueBaseline")
            let model = Checkup(defaults: defaults)
            model.setEnabled(false, checks: SystemCheck.allCases)
            model.readAccess = { _, _ in .init() }
            await model.changeProjects(removing: a).value
            XCTAssertEqual(defaults.dictionary(forKey: "issueBaseline") as? [String: Int], [second + "|one": 2, "disk": 1])
        }
    }

    func testConfirmDuringCheckShowsNoticeAndDoesNotWrite() async throws {
        try await isolated { defaults in
            let root = URL(fileURLWithPath: "/private/tmp/macward-test-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let plan = try FixEditor.preview(.npm, files: LocalFiles(home: root.path, isolated: true))
            let model = Checkup(defaults: defaults)
            let job = model.scan { [] }
            await model.confirm(plan)
            XCTAssertEqual(model.fixNotice, "A check is in progress. Please try again shortly.")
            await job.value
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(".npmrc").path))
        }
    }
}
