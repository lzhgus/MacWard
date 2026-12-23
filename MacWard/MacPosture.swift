import Foundation

enum SystemCheck: String, CaseIterable {
    // Declaration order sets the impact ranking in Overview.
    case disk, login, sip, gate, remote, screen, files, download, install, security, store
    case wake, firewall, stealth, printing, drop, airplay, strength, forwarding, hostCheck

    enum Group: CaseIterable {
        case login, sharing, updates, protection, developer

        var checks: [SystemCheck] {
            switch self {
            case .login: [.login, .wake]
            case .sharing: [.firewall, .stealth, .printing, .remote, .screen, .files, .drop, .airplay]
            case .updates: [.download, .install, .security, .store]
            case .protection: [.disk, .sip, .gate]
            case .developer: [.strength, .forwarding, .hostCheck]
            }
        }
    }

    var updateKeys: [String] {
        switch self {
        case .download: ["AutomaticDownload"]
        case .install: ["AutomaticallyInstallMacOSUpdates"]
        case .security: ["CriticalUpdateInstall", "ConfigDataInstall"]
        case .store: ["AutoUpdate"]
        default: []
        }
    }

    static let automaticCheck = "AutomaticCheckEnabled"

    var updateReadKeys: [String] {
        self == .download ? updateKeys + [Self.automaticCheck] : updateKeys
    }

    // Equal-priority AI findings use order zero.
    var impactOrder: Int { Self.allCases.firstIndex(of: self)! + 1 }

    var servicePlist: String? {
        switch self {
        case .remote: "ssh.plist"
        case .files: "com.apple.smbd.plist"
        case .screen: "com.apple.screensharing.plist"
        default: nil
        }
    }

    var command: (path: String, arguments: [String])? {
        switch self {
        case .disk: ("/usr/bin/fdesetup", ["status"])
        case .sip: ("/usr/bin/csrutil", ["status"])
        case .gate: ("/usr/sbin/spctl", ["--status"])
        case .firewall: ("/usr/libexec/ApplicationFirewall/socketfilterfw", ["--getglobalstate"])
        case .wake: ("/usr/sbin/sysadminctl", ["-screenLock", "status"])
        case .remote: ("/bin/launchctl", ["print", "system/com.openssh.sshd"])
        case .files: ("/bin/launchctl", ["print", "system/com.apple.smbd"])
        case .screen: ("/bin/launchctl", ["print", "system/com.apple.screensharing"])
        case .stealth: ("/usr/libexec/ApplicationFirewall/socketfilterfw", ["--getstealthmode"])
        // Pin CUPS to the local socket even if client.conf specifies a remote server.
        case .printing: ("/usr/sbin/cupsctl", ["-h", "/private/var/run/cupsd"])
        default: nil
        }
    }
}

struct SystemItem: Identifiable, Equatable {
    enum Value: Equatable {
        case on, off, unavailable, symlink, changing, custom, incomplete
        case immediate, seconds(Int), everyone, contacts, remoteAccess, scoped, defaultOff, defaultAsk, acceptNew, weak, strong
    }

    let check: SystemCheck
    let value: Value
    let state: CheckState
    var failures: [String] = []
    var checkStealth: Bool { check == .firewall && state == .normal && value == .on }
    var id: String { check.rawValue }

    init(_ check: SystemCheck, _ value: Value, _ state: CheckState) {
        self.check = check
        self.value = value
        self.state = state
    }

    static func commandResult(_ check: SystemCheck, exit: Int32, output: String,
                              serviceFileExists: Bool = false) -> SystemItem {
        let unknown = SystemItem(check, .unavailable, .unknown)
        if check.servicePlist != nil {
            switch exit {
            case 0: return SystemItem(check, .on, .attention)
            case 113 where serviceFileExists: return SystemItem(check, .off, .normal)
            default: return unknown
            }
        }
        let text = output.trimmingCharacters(in: .whitespacesAndNewlines)
        if check == .gate && text == "assessments disabled" { return SystemItem(check, .off, .attention) }
        guard exit == 0 else { return unknown }
        switch check {
        case .disk:
            if text.contains("Encryption in progress") || text.contains("Decryption in progress") {
                return SystemItem(check, .changing, .unknown)
            }
            if text == "FileVault is On." { return SystemItem(check, .on, .normal) }
            if text == "FileVault is Off." { return SystemItem(check, .off, .attention) }
        case .sip:
            if text == "System Integrity Protection status: enabled." { return SystemItem(check, .on, .normal) }
            if text == "System Integrity Protection status: disabled." { return SystemItem(check, .off, .attention) }
            if text.localizedCaseInsensitiveContains("custom configuration") {
                return SystemItem(check, .custom, .unknown)
            }
        case .gate:
            if text == "assessments enabled" { return SystemItem(check, .on, .normal) }
        case .firewall:
            switch text {
            case "Firewall is enabled. (State = 1)", "Firewall is enabled. (State = 2)",
                 "Firewall is set to block all non-essential incoming connections. (State = 2)":
                return SystemItem(check, .on, .normal)
            case "Firewall is disabled. (State = 0)": return SystemItem(check, .off, .attention)
            default: break
            }
        case .stealth:
            if let match = text.lowercased().wholeMatch(of: #/(?:firewall )?stealth mode (?:is )?(enabled|disabled|on|off)\.?/#) {
                let enabled = match.1 == "enabled" || match.1 == "on"
                return SystemItem(check, enabled ? .on : .off, enabled ? .normal : .attention)
            }
        case .printing:
            let keys = ["_share_printers", "_remote_admin", "_remote_any"]
            var switches: [String: Bool] = [:]
            for line in text.split(whereSeparator: \.isNewline) {
                let pair = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                guard pair.count == 2, !pair[0].isEmpty else { return unknown }
                let key = String(pair[0])
                guard keys.contains(key) else { continue }
                guard switches[key] == nil, pair[1] == "0" || pair[1] == "1" else { return unknown }
                switches[key] = pair[1] == "1"
            }
            guard switches.count == keys.count else { return unknown }
            let enabled = keys.filter { switches[$0] == true }
            guard !enabled.isEmpty else { return SystemItem(check, .off, .normal) }
            var item = SystemItem(check, enabled == ["_share_printers"] ? .on : .remoteAccess, .attention)
            item.failures = enabled
            return item
        case .wake:
            let status = text.replacingOccurrences(
                of: #"^\d{4}-\d\d-\d\d \d\d:\d\d:\d\d\.\d+ sysadminctl\[\d+:\d+\] "#,
                with: "", options: .regularExpression)
            if status == "screenLock delay is immediate" { return SystemItem(check, .immediate, .normal) }
            if status == "screenLock is off" { return SystemItem(check, .off, .attention) }
            if let match = status.wholeMatch(of: #/screenLock delay is ([0-9]+) seconds?/#),
               let seconds = Int(match.1) {
                return SystemItem(check, .seconds(seconds), seconds <= 60 ? .normal : .attention)
            }
        default: break
        }
        return unknown
    }

    static func flag(_ raw: Any?) -> Bool? {
        guard let number = raw as? NSNumber else { return nil }
        if number == 0 { return false }
        if number == 1 { return true }
        return nil
    }

    static func update(_ check: SystemCheck, _ values: [String: Any], managed: Bool = false,
                       effective: [String: Any]? = nil) -> SystemItem {
        let keys = check.updateReadKeys
        guard !managed, !keys.isEmpty, keys.allSatisfy({ key in
            if key == SystemCheck.automaticCheck && values[key] == nil { return effective?[key] == nil }
            guard let stored = flag(values[key]) else { return false }
            return effective == nil || flag(effective?[key]) == stored
        }) else {
            return SystemItem(check, .unavailable, .unknown)
        }
        let disabled = keys.filter { flag(values[$0]) == false }
        if disabled.isEmpty { return SystemItem(check, .on, .normal) }
        let off = check.updateKeys.allSatisfy(disabled.contains)
        var item = SystemItem(check, off ? .off : .incomplete, .attention)
        item.failures = disabled
        return item
    }

    static func login(domainReadable: Bool, user: Any?) -> SystemItem {
        guard domainReadable else { return SystemItem(.login, .unavailable, .unknown) }
        guard let user else { return SystemItem(.login, .off, .normal) }
        guard let name = user as? String, !name.isEmpty else { return SystemItem(.login, .unavailable, .unknown) }
        return SystemItem(.login, .on, .attention)
    }

    static func airDrop(_ raw: Any?) -> SystemItem {
        switch raw as? String {
        case "Everyone": SystemItem(.drop, .everyone, .attention)
        case "Contacts Only": SystemItem(.drop, .contacts, .normal)
        case "Off": SystemItem(.drop, .off, .normal)
        default: SystemItem(.drop, .unavailable, .unknown)
        }
    }

    static func airPlay(_ raw: Any?) -> SystemItem {
        switch flag(raw) {
        case true: SystemItem(.airplay, .on, .unknown)
        case false: SystemItem(.airplay, .off, .normal)
        case nil: SystemItem(.airplay, .unavailable, .unknown)
        }
    }
}

enum MacPosture {
    static func scan(enabled: Set<SystemCheck> = Set(SystemCheck.allCases),
                     reader: @escaping @Sendable (SystemCheck) async -> SystemItem = { await read($0) },
                     information: @escaping @Sendable () async -> [SystemInfo] = { await SystemInfo.read() }) async -> ([SystemItem], [SystemInfo]) {
        guard !enabled.isEmpty else { return ([], []) }
        async let reference = information()
        let items = await withTaskGroup(of: [SystemItem].self) { group in
            if !enabled.isDisjoint(with: SystemCheck.Group.developer.checks) {
                group.addTask { LocalFiles.current().sshChecks(enabled: enabled) }
            }
            group.addTask { readUpdates(enabled) }
            for check in enabled where check.updateKeys.isEmpty &&
                !SystemCheck.Group.developer.checks.contains(check) && check != .stealth {
                group.addTask {
                    let item = await reader(check)
                    if item.checkStealth && enabled.contains(.stealth) { return [item, await reader(.stealth)] }
                    return [item]
                }
            }
            var items: [SystemItem] = []
            for await batch in group { items += batch }
            return items.sorted { $0.check.impactOrder < $1.check.impactOrder }
        }
        var extra: [SystemInfo] = []
        if items.contains(where: \.checkStealth),
           let result = await runCheckCommand("/usr/libexec/ApplicationFirewall/socketfilterfw", ["--listapps"], timeout: 2),
           let apps = SystemInfo.firewall(result) {
            extra.append(apps)
        }
        return (items, extra + (await reference))
    }

    private static func forced(_ domain: String, _ keys: [String]) -> Bool {
        keys.contains { CFPreferencesAppValueIsForced($0 as CFString, domain as CFString) }
    }

    private static func readUpdates(_ enabled: Set<SystemCheck>) -> [SystemItem] {
        func readDomain(_ name: String, _ checks: [SystemCheck]) -> [SystemItem] {
            let checks = checks.filter(enabled.contains)
            guard !checks.isEmpty else { return [] }
            let domain = name as CFString
            let keys = checks.flatMap(\.updateReadKeys)
            guard CFPreferencesSynchronize(domain, kCFPreferencesAnyUser, kCFPreferencesAnyHost),
                  let values = CFPreferencesCopyMultiple(keys as CFArray, domain, kCFPreferencesAnyUser,
                                                         kCFPreferencesAnyHost) as? [String: Any] else {
                return checks.map { SystemItem($0, .unavailable, .unknown) }
            }
            return checks.map { check in
                let managed = forced(name, check.updateReadKeys) || (check != .store &&
                    forced("com.apple.configuration.softwareupdate.settings", ["AutomaticActions"]))
                var effective: [String: Any] = [:]
                for key in check.updateReadKeys { effective[key] = CFPreferencesCopyAppValue(key as CFString, domain) }
                return .update(check, values, managed: managed, effective: effective)
            }
        }
        return readDomain("com.apple.SoftwareUpdate", [.download, .install, .security])
            + readDomain("com.apple.commerce", [.store])
    }

    static func read(_ check: SystemCheck) async -> SystemItem {
        switch check {
        case .firewall, .stealth:
            let stealth = check == .stealth
            if forced("com.apple.security.firewall", [stealth ? "EnableStealthMode" : "EnableFirewall"]) ||
                forced("com.apple.alf", [stealth ? "stealthenabled" : "globalstate"]) {
                return SystemItem(check, .unavailable, .unknown)
            }
            return await run(check)
        case .printing:
            if forced("com.apple.applicationaccess", ["allowPrinterSharingModification"]) {
                return SystemItem(check, .unavailable, .unknown)
            }
            return await run(check)
        case .login:
            let domain = "com.apple.loginwindow" as CFString
            guard CFPreferencesSynchronize(domain, kCFPreferencesAnyUser, kCFPreferencesAnyHost) else {
                return SystemItem(check, .unavailable, .unknown)
            }
            let keys = CFPreferencesCopyKeyList(domain, kCFPreferencesAnyUser, kCFPreferencesAnyHost) as? [String]
            guard FileManager.default.isReadableFile(atPath: "/Library/Preferences/com.apple.loginwindow.plist"),
                  let keys else { return .login(domainReadable: false, user: nil) }
            if !keys.contains("autoLoginUser") { return .login(domainReadable: true, user: nil) }
            let user = CFPreferencesCopyValue("autoLoginUser" as CFString, domain, kCFPreferencesAnyUser, kCFPreferencesAnyHost)
            return .login(domainReadable: user != nil, user: user)
        case .drop:
            let domain = "com.apple.sharingd" as CFString
            guard CFPreferencesSynchronize(domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) else {
                return SystemItem(check, .unavailable, .unknown)
            }
            return .airDrop(CFPreferencesCopyValue("DiscoverableMode" as CFString, domain,
                                                  kCFPreferencesCurrentUser, kCFPreferencesAnyHost))
        case .airplay:
            let domain = "com.apple.controlcenter" as CFString
            guard CFPreferencesSynchronize(domain, kCFPreferencesCurrentUser, kCFPreferencesCurrentHost) else {
                return SystemItem(check, .unavailable, .unknown)
            }
            return .airPlay(CFPreferencesCopyValue("AirplayRecieverEnabled" as CFString, domain,
                                                  kCFPreferencesCurrentUser, kCFPreferencesCurrentHost))
        default:
            return await run(check)
        }
    }

    private static func run(_ check: SystemCheck) async -> SystemItem {
        guard let command = check.command,
              let result = await runCheckCommand(command.path, command.arguments, timeout: 5,
                                                 captureOutput: command.path != "/bin/launchctl") else {
            return SystemItem(check, .unavailable, .unknown)
        }
        let exists = result.exit == 113 && (check.servicePlist.map {
            FileManager.default.fileExists(atPath: "/System/Library/LaunchDaemons/" + $0)
        } ?? false)
        return .commandResult(check, exit: result.exit, output: result.output, serviceFileExists: exists)
    }
}

// The caller waits for one result. Neither process launch nor a pipe inherited by a
// descendant can hold up cancellation or the final deadline.
func runCheckCommand(_ path: String, _ arguments: [String], timeout: TimeInterval,
                     captureOutput: Bool = true, includeErrors: Bool = true) async -> (exit: Int32, output: String)? {
    guard !Task.isCancelled else { return nil }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = arguments
    process.environment = ["LC_ALL": "C"]
    process.standardInput = FileHandle.nullDevice
    let pipe = captureOutput ? Pipe() : nil
    process.standardOutput = pipe?.fileHandleForWriting ?? FileHandle.nullDevice
    process.standardError = includeErrors ? process.standardOutput : FileHandle.nullDevice

    let exited = DispatchSemaphore(value: 0)
    process.terminationHandler = { _ in exited.signal() }
    let queue = DispatchQueue.global(qos: .userInitiated)
    let killAt = DispatchTime.now() + timeout
    let deadline = killAt + .milliseconds(250)
    let result = AsyncStream.makeStream(of: (Int32, String).self)
    let expire = DispatchWorkItem { result.continuation.finish() }
    @Sendable func stop() {
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
    }
    let timer = DispatchWorkItem { stop() }
    queue.asyncAfter(deadline: killAt, execute: timer)
    queue.asyncAfter(deadline: deadline, execute: expire)
    let worker = DispatchWorkItem {
        defer { result.continuation.finish() }
        guard !expire.isCancelled, DispatchTime.now() < killAt else { return }
        do { try process.run() } catch { return }
        pipe?.fileHandleForWriting.closeFile()
        defer { if expire.isCancelled || DispatchTime.now() >= killAt { stop() } }

        var data = Data()
        if let handle = pipe?.fileHandleForReading {
            defer { handle.closeFile() }
            let fd = handle.fileDescriptor
            guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { stop(); return }
            var event = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            var bytes = [UInt8](repeating: 0, count: 8192)
            while true {
                guard !expire.isCancelled, DispatchTime.now() < deadline else { return }
                let count = read(fd, &bytes, bytes.count)
                if count == 0 { break }
                if count > 0 {
                    data.append(bytes, count: count)
                } else if errno == EAGAIN {
                    _ = poll(&event, 1, 25)
                } else if errno != EINTR { stop(); return }
            }
        }
        guard exited.wait(timeout: deadline) == .success, !expire.isCancelled,
              process.terminationReason == .exit, let text = String(data: data, encoding: .utf8) else { return }
        result.continuation.yield((process.terminationStatus, text))
    }

    queue.async(execute: worker)
    var iterator = result.stream.makeAsyncIterator()
    let value = await iterator.next()
    timer.cancel()
    expire.cancel()
    if Task.isCancelled {
        exited.signal()
        queue.async { stop() }
        return nil
    }
    return value
}

#if DEBUG
extension SystemItem {
    static let samples = [
        SystemItem(.firewall, .on, .normal), SystemItem(.stealth, .off, .attention), SystemItem(.screen, .unavailable, .unknown),
        SystemItem(.disk, .on, .normal), SystemItem(.printing, .off, .normal),
        SystemItem(.download, .on, .normal), SystemItem(.install, .on, .normal),
        SystemItem(.security, .on, .normal), SystemItem(.store, .on, .normal),
        SystemItem(.strength, .strong, .normal), SystemItem(.forwarding, .off, .normal),
        SystemItem(.hostCheck, .on, .normal),
        SystemItem(.login, .off, .normal), SystemItem(.wake, .immediate, .normal),
        SystemItem(.remote, .off, .normal), SystemItem(.files, .off, .normal),
        SystemItem(.drop, .contacts, .normal), SystemItem(.airplay, .off, .normal),
        SystemItem(.gate, .on, .normal), SystemItem(.sip, .on, .normal)
    ].sorted { $0.check.impactOrder < $1.check.impactOrder }
    static let normalSamples: [SystemItem] = samples.map { item in
        switch item.check {
        case .stealth: return SystemItem(.stealth, .on, .normal)
        case .screen: return SystemItem(.screen, .off, .normal)
        default: return item
        }
    }
}
#endif
