import XCTest
import SwiftUI

final class SystemInfoTests: XCTestCase {
    func testFirewallFormatsAndScripts() {
        let old = "ALF: total number of apps = 2\n2 : /Applications/Example App.app\n ( Allow incoming connections )\n1 : /bin/sh\n ( Block incoming connections )"
        let apps = SystemInfo.firewall((0, old))
        XCTAssertEqual(apps?.apps, ["Example App"])
        XCTAssertNil(apps?.detail)
        for name in ["python3.12", "Node", "ruby", "perl", "php", "java", "osascript", "zsh", "bash", "sh"] {
            let text = "Total number of apps = 1\n0 : /usr/bin/\(name) (Allow incoming connections)"
            XCTAssertNotNil(SystemInfo.firewall((0, text))?.detail)
        }
        XCTAssertEqual(SystemInfo.firewall((0, "Total number of apps = 0"))?.apps, [])
        XCTAssertNil(SystemInfo.firewall(nil))
        XCTAssertNil(SystemInfo.firewall((1, old)))
        for text in ["", "Total number of apps = 1", old + "\ntrailing",
                     old.replacingOccurrences(of: "Block", with: "Other"),
                     old.replacingOccurrences(of: "2 :", with: "1 :")] {
            XCTAssertNil(SystemInfo.firewall((0, text)))
        }
    }

    func testGuestTerminalAndLockdownRequireExplicitValues() {
        for id in [SystemInfo.Kind.guest, .terminal, .lockdown] {
            XCTAssertEqual(SystemInfo.toggle(id, true)?.value, String(localized: "On"))
            XCTAssertEqual(SystemInfo.toggle(id, 0)?.value, String(localized: "Off"))
            XCTAssertNil(SystemInfo.toggle(id, nil))
            XCTAssertNil(SystemInfo.toggle(id, "0"))
            XCTAssertNil(SystemInfo.toggle(id, 2))
        }
    }

    func testMediaDoesNotInferOtherSwitch() {
        let home = "home-sharing-enabled", guests = "public-sharing-enabled"
        XCTAssertNil(SystemInfo.media([:]))
        XCTAssertNil(SystemInfo.media([home: "1", guests: 2]))
        XCTAssertNotNil(SystemInfo.media([home: true]))
        XCTAssertNotNil(SystemInfo.media([guests: false]))
        XCTAssertEqual(SystemInfo.media([guests: 1, home: "bad"])?.value, SystemInfo.media([guests: 1])?.value)
        XCTAssertNotEqual(SystemInfo.media([home: 0, guests: 1])?.value, SystemInfo.media([home: 1, guests: 0])?.value)
    }

    func testMembershipRequiresSuccessfulNumericGroups() {
        XCTAssertEqual(SystemInfo.account((0, "20 80 200\n"))?.value, String(localized: "Administrator"))
        XCTAssertEqual(SystemInfo.account((0, "20 180"))?.value, String(localized: "Not an administrator"))
        XCTAssertNil(SystemInfo.account(nil))
        XCTAssertNil(SystemInfo.account((1, "80")))
        XCTAssertNil(SystemInfo.account((0, " ")))
        XCTAssertNil(SystemInfo.account((0, "80 invalid")))
    }

    func testBackupDestinationOnly() {
        let configured = "Name : Synthetic\nKind : Local\nID : \(UUID().uuidString)"
        let none = "tmutil: No destinations configured.\n"
        XCTAssertEqual(SystemInfo.backup((0, configured))?.value, String(localized: "Destination set"))
        XCTAssertEqual(SystemInfo.backup((0, none))?.value, String(localized: "No destination set"))
        XCTAssertNil(SystemInfo.backup(nil))
        XCTAssertNil(SystemInfo.backup((1, none)))
        XCTAssertNil(SystemInfo.backup((0, "ID : malformed")))
        XCTAssertNil(SystemInfo.backup((0, "Name : Example")))
    }

    func testCachedUpdatesRequireDateAndValidEntries() {
        let date = "LastSuccessfulDate", list = "RecommendedUpdates"
        let now = Date.now, rows = [["Identifier": "example"]]
        XCTAssertNotNil(SystemInfo.updates([date: now, list: rows]))
        XCTAssertNotNil(SystemInfo.updates([date: now, list: []]))
        XCTAssertNil(SystemInfo.updates([list: rows]))
        XCTAssertNil(SystemInfo.updates([date: now]))
        XCTAssertNil(SystemInfo.updates([date: "today", list: rows]))
        XCTAssertNil(SystemInfo.updates([date: now, list: [["Identifier": ""]]]))
        XCTAssertNil(SystemInfo.updates([date: now.addingTimeInterval(3600), list: rows], now: now))
    }

    func testBootTimeRejectsInvalidOrFutureValues() {
        let t = Int(Date.now.timeIntervalSince1970)
        XCTAssertNotNil(SystemInfo.restart(timeval(tv_sec: t - 1000, tv_usec: 0)))
        XCTAssertNil(SystemInfo.restart(nil))
        XCTAssertNil(SystemInfo.restart(timeval()))
        XCTAssertNil(SystemInfo.restart(timeval(tv_sec: t + 86400, tv_usec: 0)))
        XCTAssertNil(SystemInfo.restart(timeval(tv_sec: t, tv_usec: 1_000_000)))
    }

    func testReleaseAgeUnitsAndScopes() {
        let age = SystemInfo.age
        XCTAssertEqual(age("Yarn", "npmMinimalAgeGate: 1440"), 86400)
        XCTAssertEqual(age("Yarn", "npmMinimalAgeGate: \"2d\" # note"), 172800)
        XCTAssertEqual(age("Yarn", "npmMinimalAgeGate: 0"), 0)
        XCTAssertNil(age("Yarn", "npmScopes:\n  npmMinimalAgeGate: 3d"))
        XCTAssertEqual(age("Bun", "[install]\nminimumReleaseAge = 3600"), 3600)
        XCTAssertEqual(age("Bun", "install.minimumReleaseAge = '12 hours'"), 43200)
        XCTAssertNil(age("Bun", "[other]\nminimumReleaseAge=100"))
        XCTAssertEqual(age("uv", "exclude-newer = \"PT36H\""), 129600)
        XCTAssertEqual(age("uv", "exclude-newer = '1 week'"), 604800)
        XCTAssertNil(age("uv", "exclude-newer = '2026-10-01'"))
        XCTAssertEqual(age("pip", "[global]\nuploaded-prior-to = P3D"), 259200)
        XCTAssertEqual(age("pip", "[install]\nuploaded-prior-to=P0D"), 0)
        XCTAssertNil(age("pip", "[global]\nuploaded-prior-to=3d"))
        for (tool, bad) in [("Yarn", "npmMinimalAgeGate: -1d"), ("Bun", "[install]\nminimumReleaseAge=no"),
                            ("uv", "exclude-newer='invalid'"), ("pip", "[global]\nuploaded-prior-to=P-2D")] {
            XCTAssertNil(age(tool, ""))
            XCTAssertNil(age(tool, bad))
        }
    }

    func testEditorJSONCExplicitHoursOnly() {
        for cursor in [true, false] {
            let key = cursor ? "extensions.installCooldownHours" : "extensions.autoUpdateDelay"
            func hours(_ text: String) -> Double? { SystemInfo.delay(Data(text.utf8), cursor: cursor) }
            XCTAssertEqual(hours("{// note\n\"\(key)\": 12, /* trailing comma */}"), 12)
            XCTAssertEqual(hours("{\"\(key)\":0}"), 0)
            XCTAssertNil(hours("{\"profile\":{\"" + key + "\":12}}"))
            XCTAssertNil(hours("{/* \"\(key)\":12 */}"))
            for invalid in ["", "{}", "{", "{\"\(key)\":true}", "{\"\(key)\":-1}", "{\"\(key)\":\"24\"}"] {
                XCTAssertNil(hours(invalid))
            }
        }
    }

    func testOnlyExplicitUserSettingsAreShown() throws {
        let root = URL(fileURLWithPath: "/private/tmp/macward-test-" + UUID().uuidString)
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        func put(_ path: String, _ text: String) throws {
            let file = root.appendingPathComponent(path)
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: file)
        }
        let files = LocalFiles(home: root.path, isolated: true)
        XCTAssertNil(SystemInfo.packageDelays(files))
        XCTAssertNil(SystemInfo.editorDelays(files))
        try put(".yarnrc.yml", "npmMinimalAgeGate: 1d")
        try put(".bunfig.toml", "[install]\nminimumReleaseAge=7200")
        try put(".config/uv/uv.toml", "exclude-newer='PT24H'")
        try put("Library/Application Support/pip/pip.conf", "[install]\nuploaded-prior-to=P2D")
        let packages = try XCTUnwrap(SystemInfo.packageDelays(files))
        for name in ["Yarn", "Bun", "uv", "pip"] { XCTAssertTrue(packages.value.contains(name)) }
        let path = "Library/Application Support/Code/User/settings.json"
        try put(path, #"{"extensions.autoUpdate":false,"extensions.autoUpdateDelay":4}"#)
        XCTAssertNil(SystemInfo.editorDelays(files))
        try put(path, #"{"extensions.autoUpdate":"on","extensions.autoUpdateDelay":0}"#)
        try put("Library/Application Support/Cursor/User/settings.json", #"{"extensions.installCooldownHours":48,}"#)
        let editors = try XCTUnwrap(SystemInfo.editorDelays(files))
        XCTAssertTrue(editors.value.contains("VS Code"))
        XCTAssertTrue(editors.value.contains("Cursor"))
    }

    @MainActor
    func testInformationNeverCountsOrCreatesReminders() throws {
        let domain = "/private/tmp/macward-test-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { removeTestPreferences(defaults, domain) }
        let model = Checkup(defaults: defaults)
        model.checkedAt = .now
        model.settings = [.init(.disk, .on, .normal)]
        let state = model.state
        model.information = [try XCTUnwrap(SystemInfo.toggle(.guest, true)), try XCTUnwrap(SystemInfo.account((0, "80")))]
        XCTAssertEqual(model.priorities.map(\.id), ["disk"])
        XCTAssertEqual(model.count(.system), 0)
        XCTAssertEqual(model.state, state)
        XCTAssertEqual(model.pending, 0)
        XCTAssertEqual(model.unknown, 0)
        XCTAssertEqual(model.normal, 1)
        XCTAssertEqual(model.allowedCount, 0)
        XCTAssertTrue(AllowedRisks.load(defaults).records.isEmpty)
    }
}
