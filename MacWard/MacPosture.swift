import Foundation

enum SystemCheck: String, CaseIterable {
    // Declaration order sets the impact ranking in Overview and System Security.
    case disk, login, sip, gate, remote, screen, files, updates, wake, firewall, drop, airplay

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
        case .updates, .login, .drop, .airplay: nil
        }
    }
}

struct SystemItem: Identifiable, Equatable {
    enum Value: Equatable {
        case on, off, unavailable, changing, custom, incomplete
        case immediate, seconds(Int), everyone, contacts
    }

    let check: SystemCheck
    let value: Value
    let state: CheckState
    var updateFlags: [Bool?] = []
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

    private static func flag(_ raw: Any?) -> Bool? {
        guard let number = raw as? NSNumber else { return nil }
        if number == 0 { return false }
        if number == 1 { return true }
        return nil
    }

    static let updateKeys = ["AutomaticDownload", "AutomaticallyInstallMacOSUpdates",
                             "CriticalUpdateInstall", "ConfigDataInstall"]

    static func updates(_ values: [String: Any]) -> SystemItem {
        var flags = updateKeys.map { flag(values[$0]) }
        if let check = values["AutomaticCheckEnabled"] { flags.append(flag(check)) }
        if flags.contains(false) {
            var item = SystemItem(.updates, .incomplete, .attention)
            item.updateFlags = flags
            return item
        }
        if flags.contains(nil) { return SystemItem(.updates, .unavailable, .unknown) }
        return SystemItem(.updates, .on, .normal)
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
    static func scan() async -> [SystemItem] {
        await withTaskGroup(of: SystemItem.self) { group in
            for check in SystemCheck.allCases {
                group.addTask { await read(check) }
            }
            var items: [SystemCheck: SystemItem] = [:]
            for await item in group { items[item.check] = item }
            return SystemCheck.allCases.compactMap { items[$0] }
        }
    }

    private static func read(_ check: SystemCheck) async -> SystemItem {
        switch check {
        case .updates:
            let domain = "com.apple.SoftwareUpdate" as CFString
            guard CFPreferencesSynchronize(domain, kCFPreferencesAnyUser, kCFPreferencesAnyHost) else {
                return SystemItem(check, .unavailable, .unknown)
            }
            let keys = SystemItem.updateKeys + ["AutomaticCheckEnabled"]
            let values = CFPreferencesCopyMultiple(keys as CFArray, domain, kCFPreferencesAnyUser, kCFPreferencesAnyHost)
            return .updates(values as? [String: Any] ?? [:])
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
        SystemItem(.firewall, .off, .attention), SystemItem(.screen, .unavailable, .unknown),
        SystemItem(.disk, .on, .normal), SystemItem(.updates, .on, .normal),
        SystemItem(.login, .off, .normal), SystemItem(.wake, .immediate, .normal),
        SystemItem(.remote, .off, .normal), SystemItem(.files, .off, .normal),
        SystemItem(.drop, .contacts, .normal), SystemItem(.airplay, .off, .normal),
        SystemItem(.gate, .on, .normal), SystemItem(.sip, .on, .normal)
    ].sorted { $0.check.impactOrder < $1.check.impactOrder }
    static let normalSamples = samples.map { item in
        switch item.check {
        case .firewall: return SystemItem(.firewall, .on, .normal)
        case .screen: return SystemItem(.screen, .off, .normal)
        default: return item
        }
    }
}
#endif
