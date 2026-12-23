import XCTest

private typealias Reply = CatalogRequest.Response

private func cask(_ token: String = "demo", version: String = "2", name: String = "Example.app",
                  ids: [String] = ["example.editor"]) -> [String: Any] {
    ["token": token, "version": version, "disabled": false, "deprecated": false, "auto_updates": true,
     "supported_platforms": [AppCatalog.platform],
     "artifacts": [["app": ["Source.app"], "target": "/Applications/" + name], ["uninstall": [["quit": ids]]]]]
}

private func data(_ rows: [[String: Any]]) throws -> Data {
    try JSONSerialization.data(withJSONObject: rows)
}

private actor Server {
    var calls: [URLRequest] = []
    var replies: [Result<Reply, URLError>]
    init(_ replies: [Result<Reply, URLError>]) { self.replies = replies }

    func fetch(_ request: URLRequest) throws -> Reply {
        calls.append(request)
        guard !replies.isEmpty else { XCTFail("Unexpected request"); throw URLError(.badServerResponse) }
        return try replies.removeFirst().get()
    }
}

@MainActor
final class AppUpdateTests: XCTestCase {
    private let app = InstalledApp(file: "Example.app", identifier: "example.editor", version: "1.0", build: "8")

    private func fixture(_ test: (UserDefaults, URL) async throws -> Void) async throws {
        let domain = "/private/tmp/macward-test-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: domain)!
        let home = URL(fileURLWithPath: domain)
        defer {
            removeTestPreferences(defaults, domain)
            try? FileManager.default.removeItem(at: home)
        }
        try FileManager.default.createDirectory(at: home.appendingPathComponent("Library/Caches"),
                                                withIntermediateDirectories: true)
        try await test(defaults, home)
    }

    private func status(_ rows: [[String: Any]], _ local: InstalledApp? = nil) throws -> AppComparison.Status {
        try AppCatalog.parse(data(rows), minimum: 1).compare(local ?? app).status
    }

    func testRequiresUniqueFilenameAndExactCorroboration() throws {
        XCTAssertEqual(try status([cask()]), .newer)
        XCTAssertEqual(try status([cask(name: "Unrelated.app")]), .unknown)
        XCTAssertEqual(try status([cask(), cask("second")]), .unknown)
        XCTAssertEqual(try status([cask(ids: ["example.editor.helper", "example.*"])]), .possible)
        XCTAssertEqual(try status([cask(ids: [])]), .possible)
        var row = cask(ids: [])
        row["artifacts"] = [["app": ["Example.app"]], ["zap": [["launchctl": "example.editor"]]]]
        XCTAssertEqual(try status([row]), .newer)
        row["artifacts"] = [["app": ["Example.app"]], ["uninstall": [["quit": "example.editor"]]]]
        XCTAssertEqual(try status([row]), .newer)
        row["artifacts"] = [["app": ["Example.app"]], ["app": ["Another.app"]]]
        XCTAssertEqual(try status([row]), .unknown)
    }

    func testCurrentPlatformVariationAndUnavailableCasks() throws {
        for flag in ["disabled", "deprecated"] {
            var row = cask()
            row[flag] = true
            XCTAssertEqual(try status([row]), .unknown)
        }
        var row = cask()
        row["supported_platforms"] = ["other_arch", "other_os"]
        XCTAssertEqual(try status([row]), .unknown)
        row = cask()
        row["variations"] = [AppCatalog.platform: ["version": "0.9"]]
        XCTAssertEqual(try status([row]), .notNewer)
        row["variations"] = [AppCatalog.platform: ["disabled": true]]
        XCTAssertEqual(try status([row]), .unknown)
    }

    func testVersionBoundariesAndBuildNumbers() throws {
        var local = app
        local.version = "1.8"
        for target in ["1.8.0", "1.7.999", "1.8,8", "1.8,7"] {
            XCTAssertEqual(try status([cask(version: target)], local), .notNewer)
        }
        for target in ["1.10", "1.8.1"] {
            XCTAssertEqual(try status([cask(version: target)], local), .newer)
        }
        for target in ["1.8,10", "1.8.0,8.1", "latest", "2026.12.23", "20261223", "1.9-beta", "1..9", "2,alpha", "1.8,9,0",
                       "2.", "v2", "1053", "100000000000000000000", ""] {
            XCTAssertEqual(try status([cask(version: target)], local), .unknown)
        }
        local.build = nil
        XCTAssertEqual(try status([cask(version: "1.8,9")], local), .unknown)
        local.version = "1.9b"
        XCTAssertEqual(try status([cask()], local), .unknown)
        local.version = nil
        XCTAssertEqual(try status([cask()], local), .unknown)
    }

    func testEqualShortVersionsNeverSuggestAnUpdate() throws {
        var local = app
        local.version = "2.43.0"
        for ids in [["example.editor"], []] {
            for (build, listed, expected) in [
                ("2.43.0", "5263520628080640", AppComparison.Status.unknown),
                ("89", "90", .unknown), ("2.43.0", "1", .unknown),
                ("90", "90", .notNewer), ("8.10", "8.9", .notNewer)
            ] {
                local.build = build
                XCTAssertEqual(try status([cask(version: "2.43.0," + listed, ids: ids)], local), expected)
            }
        }
    }

    func testCatalogMayAppendBuildComponentsToShortVersion() throws {
        var local = app
        local.version = "6.7.1"
        for build in ["80000", "6.7.1.80000"] {
            local.build = build
            XCTAssertEqual(try status([cask(version: "6.7.1.80000")], local), .notNewer)
        }
        local.version = "2.0"
        local.build = "3.42"
        XCTAssertEqual(try status([cask(version: "2.0.3.42")], local), .notNewer)
        XCTAssertEqual(try status([cask(version: "2.0.0")], local), .notNewer)
        XCTAssertEqual(try status([cask(version: "2.0.1")], local), .newer)
        XCTAssertEqual(try status([cask(version: "2.0.99", ids: [])], local), .possible)
        XCTAssertEqual(try status([cask(version: "2.0.100")], local), .unknown)
        XCTAssertEqual(try status([cask(version: "2.0.1.100", ids: [])], local), .unknown)
        XCTAssertEqual(try status([cask(version: "2.1.80000")], local), .newer)
    }

    func testInventoryIgnoresLinksNestedAppsSelfAndStoreVersions() async throws {
        try await fixture { _, home in
            let fm = FileManager.default
            let root = home.appendingPathComponent("Applications")
            func bundle(_ name: String, _ id: String, receipt: Bool = false) throws {
                let contents = root.appendingPathComponent(name + ".app/Contents")
                try fm.createDirectory(at: contents.appendingPathComponent("_MASReceipt"), withIntermediateDirectories: true)
                let values = ["CFBundleIdentifier": id, "CFBundleShortVersionString": "1", "CFBundleVersion": "2"]
                try PropertyListSerialization.data(fromPropertyList: values, format: .binary, options: 0)
                    .write(to: contents.appendingPathComponent("Info.plist"))
                if receipt { try Data().write(to: contents.appendingPathComponent("_MASReceipt/receipt")) }
            }
            try bundle("Example", "example.editor")
            try bundle("Sub/Other", "nested")
            try bundle("This", "com.macward.app")
            try bundle("Store", "example.shop", receipt: true)
            try bundle("System", "com.apple.example")
            try fm.createSymbolicLink(at: root.appendingPathComponent("Link.app"), withDestinationURL: root.appendingPathComponent("Example.app"))
            try fm.createDirectory(at: root.appendingPathComponent("Bad.app"), withIntermediateDirectories: true)
            try fm.createSymbolicLink(at: root.appendingPathComponent("Bad.app/Contents"), withDestinationURL: root.appendingPathComponent("Example.app/Contents"))
            let apps = try InstalledApp.read(LocalFiles(home: home.path, isolated: true))
            XCTAssertEqual(apps.count, 4)
            XCTAssertEqual(apps.filter(\.store).count, 2)
            XCTAssertEqual(apps.first { $0.file == "Example.app" }?.build, "2")
            XCTAssertNil(apps.first { $0.file == "Bad.app" }?.identifier)
        }
    }

    func testRefusesRedirectsAndStreamingOverflow() async throws {
        let config = CatalogRequest.configuration()
        XCTAssertNil(config.httpCookieStorage)
        XCTAssertNil(config.urlCredentialStorage)
        XCTAssertNil(config.urlCache)
        XCTAssertFalse(config.httpShouldSetCookies)
        XCTAssertEqual(config.timeoutIntervalForResource, 30)
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let url = CatalogRequest.url
        let redirect = HTTPURLResponse(url: url, statusCode: 302, httpVersion: nil, headerFields: nil)!
        let request = URLRequest(url: URL(string: "https://example.invalid/")!)
        let refused = expectation(description: "Reject redirect")
        CatalogRequest().urlSession(session, task: session.dataTask(with: url), willPerformHTTPRedirection: redirect,
                                    newRequest: request) { next in
            XCTAssertNil(next)
            refused.fulfill()
        }
        await fulfillment(of: [refused], timeout: 1)
        XCTAssertEqual(CatalogRequest.limit, 48 * 1024 * 1024)
        let bytes = AsyncStream<UInt8> { writer in
            for i in 0..<5 { writer.yield(UInt8(i)) }
            writer.finish()
        }
        do {
            _ = try await CatalogRequest.read(bytes, limit: 4)
            XCTFail("Stream exceeded the limit")
        } catch { XCTAssertEqual((error as? URLError)?.code, .dataLengthExceedsMaximum) }
    }

    func testTwoInventoriesSendIdenticalRequestsAndOnlyPublicDataIsCached() async throws {
        let server = Server(Array(repeating: .success(Reply(status: 200, body: try data([cask()]))), count: 2))
        for name in ["SyntheticOne.app", "SyntheticTwo.app"] {
            try await fixture { defaults, home in
                let updates = AppUpdates(defaults: defaults, home: home.path, minimum: 1,
                                         installed: { [.init(file: name, identifier: "local.secret")] },
                                         fetch: { try await server.fetch($0) })
                await updates.setEnabled(true)?.value
                XCTAssertFalse(updates.failed)
                let cache = home.appendingPathComponent("Library/Caches/com.macward.app/versions.json")
                let stored = try String(contentsOf: cache, encoding: .utf8)
                XCTAssertFalse(stored.contains(name))
                XCTAssertFalse(stored.contains("local.secret"))
                XCTAssertFalse(stored.contains("artifacts"))
                updates.setEnabled(false)
                XCTAssertFalse(FileManager.default.fileExists(atPath: cache.path))
            }
        }
        let requests = await server.calls
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests.first?.allHTTPHeaderFields, requests.last?.allHTTPHeaderFields)
        for request in requests {
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.url?.absoluteString, "https://formulae.brew.sh/api/cask.json")
            XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), "PublicCatalog/1")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Accept-Language"), "en")
            XCTAssertNil(request.httpBody)
        }
    }

    func testFreshCacheRecomparesAndDailyRefreshUsesValidators() async throws {
        try await fixture { defaults, home in
            var time = Date()
            let server = Server([.success(Reply(status: 200, body: try data([cask()]), etag: "\"list\"", modified: "date")),
                                 .success(Reply(status: 304))])
            let initial = AppUpdates(defaults: defaults, home: home.path, now: { time }, minimum: 1,
                                     installed: { [self.app] }, fetch: { try await server.fetch($0) })
            await initial.setEnabled(true)?.value
            XCTAssertEqual(initial.count, 1)
            let next = AppUpdates(defaults: defaults, home: home.path, now: { time }, minimum: 1,
                                  installed: { [] }, fetch: { try await server.fetch($0) })
            time.addTimeInterval(86399)
            await next.refresh()?.value
            XCTAssertEqual(next.count, 0)
            let calls = await server.calls
            XCTAssertEqual(calls.count, 1)
            time.addTimeInterval(1)
            initial.markExpired()
            XCTAssertEqual(initial.count, 1)
            XCTAssertFalse(initial.failed)
            XCTAssertEqual(initial.rows.first?.status, .newer)
            XCTAssertNotNil(initial.validatedAt)
            await next.refresh(automatic: true)?.value
            let refreshed = await server.calls
            XCTAssertEqual(refreshed.count, 2)
            XCTAssertEqual(refreshed.last?.value(forHTTPHeaderField: "If-None-Match"), "\"list\"")
            XCTAssertEqual(refreshed.last?.value(forHTTPHeaderField: "If-Modified-Since"), "date")
            XCTAssertEqual(next.validatedAt, time)
            XCTAssertFalse(next.failed)
        }
    }

    func testSlowDownloadUsesRequestTimeAndIsDueExactlyADayLater() async throws {
        try await fixture { defaults, home in
            let start = Date()
            var time = start
            let server = Server([.success(Reply(status: 200, body: try data([cask()]), etag: "list")),
                                 .success(Reply(status: 304))])
            let (stream, signal) = AsyncStream<Void>.makeStream()
            let sent = expectation(description: "First request started")
            let updates = AppUpdates(defaults: defaults, home: home.path, now: { time }, minimum: 1,
                                     installed: { [self.app] }, fetch: { request in
                if request.value(forHTTPHeaderField: "If-None-Match") == nil {
                    sent.fulfill()
                    for await _ in stream { break }
                }
                return try await server.fetch(request)
            })
            let job = updates.setEnabled(true)
            await fulfillment(of: [sent], timeout: 2)
            time.addTimeInterval(5)
            signal.finish()
            await job?.value
            XCTAssertEqual(updates.validatedAt, defaults.object(forKey: "catalogAttempt") as? Date)
            time = start.addingTimeInterval(86400)
            await updates.refresh(automatic: true)?.value
            let calls = await server.calls
            XCTAssertEqual(calls.count, 2)
            XCTAssertEqual(updates.validatedAt, time)
        }
    }

    func testTwoDayExpiryWithoutDownloadFailure() async throws {
        try await fixture { defaults, home in
            var time = Date()
            let server = Server([.success(Reply(status: 200, body: try data([cask()])))])
            let updates = AppUpdates(defaults: defaults, home: home.path, now: { time }, minimum: 1,
                                     installed: { [self.app] }, fetch: { try await server.fetch($0) })
            await updates.setEnabled(true)?.value
            time.addTimeInterval(172799)
            updates.markExpired()
            XCTAssertEqual(updates.count, 1)
            time.addTimeInterval(1)
            updates.markExpired()
            XCTAssertNil(updates.count)
            XCTAssertFalse(updates.failed)
            await updates.refresh(cacheOnly: true)?.value
            XCTAssertFalse(updates.failed)
            XCTAssertNil(updates.count)
            XCTAssertNil(updates.retryAt)
            XCTAssertEqual(updates.rows.first?.status, .newer)
        }
    }

    func testFailureCooldownAndDailySuccessLimit() async throws {
        try await fixture { defaults, home in
            var time = Date()
            let server = Server([.failure(URLError(.timedOut)), .failure(URLError(.notConnectedToInternet)),
                                 .success(Reply(status: 200, body: try data([cask()])))])
            let updates = AppUpdates(defaults: defaults, home: home.path, now: { time }, minimum: 1,
                                     installed: { [self.app] }, fetch: { try await server.fetch($0) })
            await updates.setEnabled(true)?.value
            time.addTimeInterval(299)
            await updates.refresh()?.value
            var calls = await server.calls
            XCTAssertEqual(calls.count, 1)
            time.addTimeInterval(1)
            await updates.refresh()?.value
            time.addTimeInterval(3599)
            await updates.refresh(automatic: true)?.value
            calls = await server.calls
            XCTAssertEqual(calls.count, 2)
            time.addTimeInterval(1)
            await updates.refresh(automatic: true)?.value
            XCTAssertEqual(updates.count, 1)
            time.addTimeInterval(86399)
            await updates.refresh(automatic: true)?.value
            await updates.refresh()?.value
            calls = await server.calls
            XCTAssertEqual(calls.count, 3)
            XCTAssertEqual(updates.validatedAt, time.addingTimeInterval(-86399))
        }
    }

    func testSleepClearsOnlyInFlightAttemptAndWakeRetries() async throws {
        try await fixture { defaults, home in
            var time = Date()
            defaults.set(true, forKey: "appUpdates")
            defaults.set(true, forKey: "manualCheckCompleted")
            let model = Checkup(defaults: defaults, now: { time })
            model.setEnabled(false)
            model.setEnabled(false, checks: SystemCheck.allCases)
            let (stream, signal) = AsyncStream<CheckedContinuation<Void, Never>>.makeStream()
            var iterator = stream.makeAsyncIterator()
            let success = Reply(status: 200, body: try data([cask()]))
            let server = Server([.success(success), .success(success)])
            model.updates = AppUpdates(defaults: defaults, home: home.path, now: { time }, minimum: 1,
                                       installed: { [self.app] }, fetch: { request in
                let response = try await server.fetch(request)
                if await server.calls.count == 1 {
                    await withCheckedContinuation { signal.yield($0) }
                }
                return response
            })
            time.addTimeInterval(180)
            let old = try XCTUnwrap(model.checkIfDue())
            let pending = await iterator.next()
            XCTAssertEqual(defaults.object(forKey: "catalogAttempt") as? Date, time)
            model.willSleep()
            XCTAssertNil(defaults.object(forKey: "catalogAttempt"))
            model.didWake()
            time.addTimeInterval(180)
            await model.checkIfDue()?.value
            pending?.resume()
            await old.value
            let calls = await server.calls
            XCTAssertEqual(calls.count, 2)
            XCTAssertEqual(model.updates.validatedAt, time)
            XCTAssertEqual(defaults.object(forKey: "catalogAttempt") as? Date, time)
        }
    }

    func testBadOrOfflineRefreshKeepsDatedPreviousResultsAndCoolsDown() async throws {
        try await fixture { defaults, home in
            var time = Date()
            let good = try data([cask(), cask("other", name: "Second.app")])
            let server = Server([.success(Reply(status: 200, body: good)), .failure(URLError(.timedOut)),
                                 .failure(URLError(.notConnectedToInternet)), .success(Reply(status: 500)),
                                 .success(Reply(status: 200, body: Data("{".utf8))),
                                 .success(Reply(status: 200, body: try data([cask()])))])
            let updates = AppUpdates(defaults: defaults, home: home.path, now: { time }, minimum: 2,
                                     installed: { [self.app] }, fetch: { try await server.fetch($0) })
            await updates.setEnabled(true)?.value
            let date = updates.validatedAt
            time.addTimeInterval(86400)
            for _ in 0..<5 {
                await updates.refresh()?.value
                XCTAssertTrue(updates.failed)
                XCTAssertNil(updates.count)
                XCTAssertEqual(updates.validatedAt, date)
                XCTAssertEqual(updates.rows.first?.status, .newer)
                await updates.refresh()?.value
                XCTAssertTrue(updates.failed)
                XCTAssertNil(updates.count)
                time.addTimeInterval(301)
                await updates.refresh(automatic: true)?.value
            }
            let calls = await server.calls
            XCTAssertEqual(calls.count, 6)
        }
    }

    func testDamagedCacheCannotBeRenewedBy304() async throws {
        try await fixture { defaults, home in
            var time = Date()
            let server = Server([.success(Reply(status: 200, body: try data([cask()]), etag: "test")), .success(Reply(status: 304))])
            let updates = AppUpdates(defaults: defaults, home: home.path, now: { time }, minimum: 1,
                                     installed: { [] }, fetch: { try await server.fetch($0) })
            await updates.setEnabled(true)?.value
            try Data("broken".utf8).write(to: home.appendingPathComponent("Library/Caches/com.macward.app/versions.json"))
            time.addTimeInterval(86400)
            await updates.refresh()?.value
            XCTAssertTrue(updates.failed)
            XCTAssertNil(updates.validatedAt)
            let calls = await server.calls
            XCTAssertNil(calls.last?.value(forHTTPHeaderField: "If-None-Match"))
        }
    }

    func testConcurrentRefreshesJoinAndDisableDiscardsLateResponse() async throws {
        try await fixture { defaults, home in
            let (stream, signal) = AsyncStream<CheckedContinuation<CatalogRequest.Response, Never>>.makeStream()
            var iterator = stream.makeAsyncIterator()
            let updates = AppUpdates(defaults: defaults, home: home.path, minimum: 1, installed: { XCTFail(); return [] },
                                     fetch: { _ in await withCheckedContinuation { signal.yield($0) } })
            let job = updates.setEnabled(true)
            let pending = await iterator.next()
            XCTAssertEqual(job, updates.refresh(automatic: true))
            XCTAssertEqual(job, updates.refresh())
            updates.setEnabled(false)
            XCTAssertTrue(job!.isCancelled)
            XCTAssertFalse(updates.busy)
            pending?.resume(returning: Reply(status: 200, body: try data([cask()])))
            await job?.value
            XCTAssertTrue(updates.rows.isEmpty)
            XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent("Library/Caches/com.macward.app/versions.json").path))
        }
    }

    func testDisabledOnLaunchMenuManualScheduleAndWakeNeverFetchOrReadApps() async throws {
        try await fixture { defaults, home in
            var time = Date()
            let server = Server([])
            let model = Checkup(defaults: defaults, now: { time })
            model.setEnabled(false, checks: SystemCheck.allCases)
            model.readAccess = { _, _ in .init() }
            model.updates = AppUpdates(defaults: defaults, home: home.path, now: { time },
                                       installed: { XCTFail("Disabled inventory"); return [] },
                                       fetch: { try await server.fetch($0) })
            XCTAssertFalse(model.updates.enabled)
            XCTAssertNil(model.updates.refresh(cacheOnly: true))
            XCTAssertEqual(Page.allCases.last, .updates)
            XCTAssertNil(model.count(.updates))
            XCTAssertTrue(model.menuItems(.updates).isEmpty)
            await model.scan().value
            time.addTimeInterval(86400)
            await model.checkIfDue()?.value
            model.willSleep()
            time.addTimeInterval(86400)
            model.didWake()
            time.addTimeInterval(180)
            await model.checkIfDue()?.value
            let calls = await server.calls
            XCTAssertTrue(calls.isEmpty)
            XCTAssertFalse(model.updates.busy)
        }
    }

    func testOnlyConfirmedUpdatesCountSeparatelyAndLocalCheckDoesNotWait() async throws {
        try await fixture { defaults, home in
            var time = Date()
            let model = Checkup(defaults: defaults, now: { time })
            model.setEnabled(false, checks: SystemCheck.allCases)
            model.readAccess = { _, _ in .init() }
            let initial = try data([cask(), cask("possible", name: "Other.app")])
            let server = Server([.success(Reply(status: 200, body: initial, etag: "v1")), .success(Reply(status: 304))])
            let (stream, signal) = AsyncStream<Void>.makeStream()
            let app = self.app
            model.updates = AppUpdates(defaults: defaults, home: home.path, now: { time }, minimum: 1,
                                       installed: { [app, .init(file: "Other.app", identifier: "other", version: "1")] },
                                       fetch: { request in
                if request.value(forHTTPHeaderField: "If-None-Match") != nil {
                    for await _ in stream { break }
                }
                return try await server.fetch(request)
            })
            await model.updates.setEnabled(true)?.value
            XCTAssertEqual(model.count(.updates), 1)
            XCTAssertEqual(Set(model.updates.rows.map(\.status)), [.newer, .possible])
            await model.scan().value
            let state = model.state
            time.addTimeInterval(86400)
            await model.checkIfDue()?.value
            XCTAssertFalse(model.isChecking)
            XCTAssertTrue(model.updates.busy)
            signal.yield(())
            await model.updates.refresh()?.value
            let calls = await server.calls
            XCTAssertEqual(calls.count, 2)
            XCTAssertEqual(model.state, state)
            XCTAssertEqual(model.pending + model.normal + model.unknown, 0)
            XCTAssertFalse(model.newIssues)
            XCTAssertEqual(model.count(.updates), 1)
            model.updates.setEnabled(false)
            XCTAssertNil(model.count(.updates))
        }
    }

    func testIsolatedCacheCanBeEnabledAndRemoved() async throws {
        try await fixture { defaults, home in
            let prior = ProcessInfo.processInfo.environment["MACWARD_TEST_HOME"]
            setenv("MACWARD_TEST_HOME", home.path, 1)
            defer {
                if let prior { setenv("MACWARD_TEST_HOME", prior, 1) }
                else { unsetenv("MACWARD_TEST_HOME") }
            }
            let files = LocalFiles.current()
            guard files.isolated, files.home == home.path else { return XCTFail("Expected isolated home") }
            let server = Server([.success(Reply(status: 200, body: try data([cask()])))])
            let updates = AppUpdates(defaults: defaults, home: files.home, minimum: 1,
                                     installed: { [] }, fetch: { try await server.fetch($0) })
            let cache = home.appendingPathComponent("Library/Caches/com.macward.app/versions.json")
            await updates.setEnabled(true)?.value
            XCTAssertTrue(FileManager.default.fileExists(atPath: cache.path))
            updates.setEnabled(false)
            XCTAssertFalse(updates.enabled)
            XCTAssertFalse(FileManager.default.fileExists(atPath: cache.path))
        }
    }

    func testSampleShowsCommandEvidenceAndOneBlockedSignInCondition() throws {
        let admin = try XCTUnwrap(Tool.samples.first { $0.risk == .administrator }?.finding)
        XCTAssertTrue(admin.evidence.contains { $0.capability == .automaticCommands && $0.status == .observed(true) })
        let ssh = try XCTUnwrap(Tool.samples.first { $0.risk == .sshLogin }?.finding)
        XCTAssertEqual(Set(ssh.evidence.map(\.capability)), Set(Risk.sshLogin.requirements))
        XCTAssertEqual(ssh.evidence.filter { $0.status == .observed(false) }.count, 1)
        XCTAssertEqual(ssh.evidence.filter { $0.status == .observed(true) }.count, 4)
        XCTAssertTrue(ssh.evidence.allSatisfy { $0.source.path == nil && $0.target == nil })
        for check in [SystemCheck.firewall, .install] {
            XCTAssertEqual(SystemItem.samples.first { $0.check == check }?.value, .on)
        }
    }

    func testSampleOnlyUsesFictionalData() async throws {
        try await fixture { defaults, home in
            let updates = AppUpdates(defaults: defaults, home: home.path, sample: true,
                                     installed: { XCTFail(); return [] }, fetch: { _ in XCTFail(); return Reply(status: 500) })
            XCTAssertNil(updates.refresh())
            XCTAssertEqual(updates.count, 2)
            XCTAssertEqual(Set(updates.rows.map(\.status)), [.newer, .possible, .notNewer, .unknown, .store])
            XCTAssertNil(defaults.object(forKey: "appUpdates"))
        }
    }
}
