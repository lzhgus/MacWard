import SwiftUI
import WebKit

// Informational rows have no check state, priority or reminder.
struct SystemInfo: Identifiable {
    enum Kind { case firewall, guest, media, account, backup, updates, restart, terminal, lockdown, packages, editors }
    let id: Kind
    let title: LocalizedStringKey
    let value: String
    var detail: LocalizedStringKey?
    var apps: [String] = []

    static func read() async -> [SystemInfo] {
        async let destinations = runCheckCommand("/usr/bin/tmutil", ["destinationinfo"], timeout: 2)
        async let groups = runCheckCommand("/usr/bin/id", ["-G"], timeout: 2)
        async let mode = lockdownMode()
        func preferences(_ name: String, _ keys: [String], system: Bool = false) -> [String: Any] {
            let domain = name as CFString
            let user = system ? kCFPreferencesAnyUser : kCFPreferencesCurrentUser
            guard CFPreferencesSynchronize(domain, user, kCFPreferencesAnyHost) else { return [:] }
            return CFPreferencesCopyMultiple(keys as CFArray, domain, user, kCFPreferencesAnyHost) as? [String: Any] ?? [:]
        }
        let guest = preferences("com.apple.loginwindow", ["GuestEnabled"], system: true)
        let sharing = preferences("com.apple.amp.mediasharingd", ["home-sharing-enabled", "public-sharing-enabled"])
        let cache = preferences("com.apple.SoftwareUpdate", ["RecommendedUpdates", "LastSuccessfulDate"], system: true)
        let terminal = preferences("com.apple.Terminal", ["SecureKeyboardEntry"])
        var boot = timeval()
        var length = MemoryLayout<timeval>.size
        let ok = sysctlbyname("kern.boottime", &boot, &length, nil, 0) == 0 && length == MemoryLayout<timeval>.size
        let files = LocalFiles.current()
        let packages = packageDelays(files)
        let editors = editorDelays(files)
        return [
            toggle(.guest, guest["GuestEnabled"]), media(sharing), account(await groups),
            backup(await destinations), updates(cache), restart(ok ? boot : nil),
            toggle(.terminal, terminal["SecureKeyboardEntry"]), toggle(.lockdown, await mode),
            packages, editors
        ].compactMap { $0 }
    }

    @MainActor private static func lockdownMode() -> Bool {
        WKWebpagePreferences().isLockdownModeEnabled
    }

    static func toggle(_ kind: Kind, _ raw: Any?) -> SystemInfo? {
        guard let enabled = SystemItem.flag(raw) else { return nil }
        let value = enabled ? String(localized: "On") : String(localized: "Off")
        switch kind {
        case .guest: return Self(id: kind, title: "Guest Login", value: value)
        case .terminal: return Self(id: kind, title: "Terminal Secure Keyboard Entry", value: value)
        case .lockdown:
            return Self(id: kind, title: "Lockdown Mode", value: value,
                        detail: "Apple designed Lockdown Mode for the small number of people at risk of highly targeted attacks.")
        default: return nil
        }
    }

    static func media(_ values: [String: Any]) -> SystemInfo? {
        let home = SystemItem.flag(values["home-sharing-enabled"])
        let guests = SystemItem.flag(values["public-sharing-enabled"])
        guard home != nil || guests != nil else { return nil }
        var parts: [String] = []
        if let home { parts.append(home ? String(localized: "Home Sharing on") : String(localized: "Home Sharing off")) }
        if let guests { parts.append(guests ? String(localized: "Guest sharing on") : String(localized: "Guest sharing off")) }
        return Self(id: .media, title: "Media Sharing", value: parts.joined(separator: " · "))
    }

    typealias Output = (exit: Int32, output: String)

    static func account(_ result: Output?) -> SystemInfo? {
        guard let result, result.exit == 0 else { return nil }
        let ids = result.output.split(whereSeparator: \.isWhitespace)
        guard !ids.isEmpty, ids.allSatisfy({ UInt32($0) != nil }) else { return nil }
        return Self(id: .account, title: "Current Account",
                    value: ids.contains("80") ? String(localized: "Administrator") : String(localized: "Not an administrator"),
                    detail: "Administrator accounts are common on Macs. You may still need a password to make changes.")
    }

    static func backup(_ result: Output?) -> SystemInfo? {
        guard let result, result.exit == 0 else { return nil }
        let text = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        let none = text == "tmutil: No destinations configured." || text == "No destinations configured."
        let found = text.split(whereSeparator: \.isNewline).contains { line in
            let pair = line.split(separator: ":", maxSplits: 1)
            return pair.count == 2 && pair[0].trimmingCharacters(in: .whitespaces) == "ID" &&
                UUID(uuidString: pair[1].trimmingCharacters(in: .whitespaces)) != nil
        }
        guard none || found else { return nil }
        return Self(id: .backup, title: "Time Machine",
                    value: none ? String(localized: "No destination set") : String(localized: "Destination set"),
                    detail: "This shows whether a backup destination is set. It doesn’t tell you whether backups succeeded.")
    }

    static func updates(_ cache: [String: Any], now: Date = .now) -> SystemInfo? {
        guard let date = cache["LastSuccessfulDate"] as? Date, date.timeIntervalSince1970 > 0, date <= now,
              let records = cache["RecommendedUpdates"] as? [[String: Any]],
              records.allSatisfy({ ($0["Identifier"] as? String)?.isEmpty == false }) else { return nil }
        let time = date.formatted(date: .abbreviated, time: .shortened)
        return Self(id: .updates, title: "Last macOS Update Check",
                    value: String(localized: "\(time) · \(records.count) recorded"),
                    detail: "These results may be out of date. MacWard only reads the last check saved by macOS.")
    }

    static func restart(_ boot: timeval?, now: Date = .now) -> SystemInfo? {
        guard let boot, boot.tv_sec > 0, (0..<1_000_000).contains(boot.tv_usec) else { return nil }
        let date = Date(timeIntervalSince1970: Double(boot.tv_sec) + Double(boot.tv_usec) / 1_000_000)
        guard date <= now else { return nil }
        return Self(id: .restart, title: "Last Restart", value: date.formatted(.relative(presentation: .numeric)))
    }

    static func firewall(_ result: Output?) -> SystemInfo? {
        guard let result, result.exit == 0 else { return nil }
        let text = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        var lines = text.split(whereSeparator: \.isNewline)[...]
        guard let header = lines.popFirst()?.lowercased().wholeMatch(of: #/(?:alf: *)?total number of apps\s*=\s*([0-9]+)/#),
              let total = Int(header.1), total <= 4096 else { return nil }
        var seen = Set<Int>(), names: [String] = []
        while let line = lines.popFirst() {
            var entry = String(line)
            if !entry.trimmingCharacters(in: .whitespaces).hasSuffix(")"), let next = lines.popFirst() {
                entry += " " + next
            }
            guard let match = entry.wholeMatch(of: #/\s*([0-9]+)\s*:\s*(/.+?)\s+\(\s*(Allow|Block) incoming connections\s*\)\s*/#),
                  let index = Int(match.1), seen.insert(index).inserted else { return nil }
            guard match.3 == "Allow" else { continue }
            var name = (String(match.2) as NSString).lastPathComponent
            if name.hasSuffix(".app") { name.removeLast(4) }
            guard !name.isEmpty else { return nil }
            names.append(displayPath(name))
        }
        guard seen.count == total else { return nil }
        let scripts = names.filter {
            $0.lowercased().wholeMatch(of: #/(?:python|node|ruby|perl|php|java|osascript|sh|bash|zsh|ksh|csh|tcsh|dash|fish)(?:[0-9]+(?:\.[0-9]+)*)?/#) != nil
        }
        return Self(id: .firewall, title: "Apps Allowed by the Firewall",
                    value: String(localized: "\(names.count) allowed"),
                    detail: scripts.isEmpty ? nil : "Allowing \(scripts.joined(separator: ", ")) through the firewall also allows every script it runs.",
                    apps: names)
    }

    private static func duration(_ seconds: Double) -> String {
        if seconds == 0 { return Duration.zero.formatted(.units(allowed: [.hours], width: .wide)) }
        let length = Duration.seconds(seconds)
        return length.formatted(.units(allowed: [.days, .hours, .minutes, .seconds, .milliseconds],
                                       width: .wide, maximumUnitCount: 2))
    }

    static func decodePackageConfig(clearing bytes: inout Data) -> String? {
        defer { bytes.resetBytes(in: bytes.indices) }
        return String(data: bytes, encoding: .utf8)
    }

    static func packageDelays(_ files: LocalFiles) -> SystemInfo? {
        let home = files.home
        let env = files.isolated ? [:] : ProcessInfo.processInfo.environment
        let config = env["XDG_CONFIG_HOME"].flatMap { $0.hasPrefix("/") ? $0 : nil }
        let data = env["XDG_DATA_HOME"].flatMap { $0.hasPrefix("/") ? $0 : nil }
        let pip = (data ?? home + "/Library/Application Support") + "/pip"
        var parts: [String] = []
        func add(_ name: String, _ paths: [String]) {
            var text = ""
            do {
                for path in paths {
                    guard path.hasPrefix(home + "/") else { return }
                    if var bytes = try files.data(path) {
                        guard let content = decodePackageConfig(clearing: &bytes) else { return }
                        text += "\n" + content
                    }
                }
            } catch { return }
            if let seconds = age(name, text) { parts.append(name + " " + duration(seconds)) }
        }
        add("Yarn", [home + "/.yarnrc.yml"])
        add("Bun", [(config ?? home) + "/.bunfig.toml"])
        add("uv", [(config ?? home + "/.config") + "/uv/uv.toml"])
        if pip.hasPrefix(home + "/") {
            do {
                let directory = try files.descriptor(pip, directory: true)
                if let directory { close(directory) }
                let path = directory == nil ? home + "/.config/pip" : pip
                add("pip", [home + "/.pip/pip.conf", path + "/pip.conf"])
            } catch { /* An unreadable directory leaves pip's configuration uncertain. */ }
        }
        guard !parts.isEmpty else { return nil }
        return Self(id: .packages, title: "Package Release Delays", value: parts.joined(separator: " · "),
                    detail: "These are user settings. Projects and individual packages can have different rules.")
    }

    // Only simple, explicit user-level durations. A fixed cutoff date isn't a waiting period.
    static func age(_ tool: String, _ text: String) -> Double? {
        guard !text.contains("\0"), !text.contains("\"\"\""), !text.contains("'''") else { return nil }
        var section = "", value: String?
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.prefix { $0 != "#" }.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if line.hasPrefix("[") {
                guard line.hasSuffix("]") else { return nil }
                section = String(line.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
                continue
            }
            let fields = line.split(separator: tool == "Yarn" ? ":" : "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard fields.count == 2 else { continue }
            let key = fields[0].trimmingCharacters(in: .whitespaces)
            switch (tool, section, key) {
            case ("Yarn", "", "npmMinimalAgeGate") where raw.first?.isWhitespace == false,
                 ("Bun", "install", "minimumReleaseAge"), ("Bun", "", "install.minimumReleaseAge"),
                 ("uv", "", "exclude-newer"), ("pip", "global", "uploaded-prior-to"),
                 ("pip", "install", "uploaded-prior-to"): break
            default: continue
            }
            guard value == nil else { return nil }
            var token = fields[1].trimmingCharacters(in: .whitespaces)
            if tool != "pip", let quote = token.first, quote == "'" || quote == "\"" {
                guard token.count > 1, token.last == quote else { return nil }
                token = String(token.dropFirst().dropLast())
            } else if tool == "uv" || (tool == "Bun" && Int(token) == nil) { return nil }
            value = token
        }
        guard let value else { return nil }
        func seconds(_ amount: Substring, _ factor: Double) -> Double? {
            guard let n = Double(amount), n * factor <= 315_576_000 else { return nil }
            return n * factor
        }
        if tool == "pip" || tool == "uv" {
            if let match = value.wholeMatch(of: #/P([0-9]+)D/#) { return seconds(match.1, 86400) }
            if tool == "pip" { return nil }
            if let match = value.wholeMatch(of: #/PT([0-9]+)H/#) { return seconds(match.1, 3600) }
        }
        guard let match = value.wholeMatch(of: #/([0-9]+)\s*([a-z]*)/#) else { return nil }
        let unit = match.2
        if tool == "Yarn" && unit.count > 1 && unit != "ms" { return nil }
        switch unit {
        case "" where tool == "Yarn": return seconds(match.1, 60)
        case "" where tool == "Bun": return seconds(match.1, 1)
        case "ms" where tool == "Yarn": return seconds(match.1, 0.001)
        case "s", "second", "seconds": return seconds(match.1, 1)
        case "m", "minute", "minutes": return seconds(match.1, 60)
        case "h", "hour", "hours": return seconds(match.1, 3600)
        case "d", "day", "days": return seconds(match.1, 86400)
        case "w", "week", "weeks": return seconds(match.1, 604800)
        default: return nil
        }
    }

    static func editorDelays(_ files: LocalFiles) -> SystemInfo? {
        var parts: [String] = []
        for (folder, name) in [("Code", "VS Code"), ("Cursor", "Cursor")] {
            let path = files.home + "/Library/Application Support/" + folder + "/User/settings.json"
            guard let data = try? files.data(path), let hours = delay(data, cursor: folder == "Cursor") else { continue }
            parts.append(name + " " + duration(hours * 3600))
        }
        guard !parts.isEmpty else { return nil }
        return Self(id: .editors, title: "Extension Update Delays", value: parts.joined(separator: " · "),
                    detail: "VS Code uses this delay for automatic updates. Cursor also applies it to installs, and team rules can override it.")
    }

    static func delay(_ data: Data, cursor: Bool) -> Double? {
        // Both editors allow comments and trailing commas.
        guard let settings = try? JSONSerialization.jsonObject(with: data, options: .json5Allowed) as? [String: Any]
        else { return nil }
        if !cursor, let mode = settings["extensions.autoUpdate"],
           (mode as? String) != "on" && (mode as? Bool) != true { return nil }
        let key = cursor ? "extensions.installCooldownHours" : "extensions.autoUpdateDelay"
        guard let hours = settings[key] as? NSNumber, CFGetTypeID(hours) != CFBooleanGetTypeID(),
              (0...87660).contains(hours.doubleValue) else { return nil }
        return hours.doubleValue
    }
}

extension MacPosture {
    static func scan(enabled: Set<SystemCheck> = Set(SystemCheck.allCases),
                     reader: @escaping @Sendable (SystemCheck) async -> SystemItem = { await read($0) },
                     information: @escaping @Sendable () async -> [SystemInfo] = { await SystemInfo.read() }) async -> ([SystemItem], [SystemInfo]) {
        guard !enabled.isEmpty else { return ([], []) }
        async let reference = information()
        let items = await checks(enabled: enabled, reader: reader)
        var extra: [SystemInfo] = []
        if items.contains(where: \.checkStealth),
           let result = await runCheckCommand("/usr/libexec/ApplicationFirewall/socketfilterfw", ["--listapps"], timeout: 2),
           let apps = SystemInfo.firewall(result) {
            extra.append(apps)
        }
        return (items, extra + (await reference))
    }
}
