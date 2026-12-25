import Foundation

enum RuleReview {
    static let date = DateComponents(calendar: Calendar(identifier: .gregorian), year: 2026, month: 12, day: 23).date!
    static let claude = "2.1.357"
    static let codex = "0.180.0"
    static let pi = "1.11.0"
    static let gemini = "0.74.1"
    static let grok = "1.0.116"
    static let agy = "1.6.3"

    static func parts(_ version: String?) -> [Int]? {
        guard let parts = version?.wholeMatch(of: #/([0-9]+)\.([0-9]+)\.([0-9]+)/#),
              let major = Int(parts.1), let minor = Int(parts.2), let patch = Int(parts.3) else { return nil }
        return [major, minor, patch]
    }

    static func newerClaude(_ version: String?) -> Bool {
        newer(version, than: claude)
    }

    static func newer(_ version: String?, than reviewed: String) -> Bool {
        guard let version else { return false }
        guard let match = version.prefixMatch(of: #/v?([0-9]+)\.([0-9]+)/#),
              let major = Int(match.1), let minor = Int(match.2), let checked = parts(reviewed) else { return true }
        return checked.prefix(2).lexicographicallyPrecedes([major, minor])
    }
}

struct AgentContext {
    let agent: Agent
    let session: Session?
    var project: String?
    var requiresProjectApproval = false
    var scope: Scope { project.map(Scope.project) ?? session.map { .session($0.key) } ?? .user }
    var evidence: [Evidence] = []
    var configured: Bool?
    var versionLimit: Finding.Limitation?
    enum Review { case extensions, rules, edits, directories, classifier, provisionalRead }
    var unverified = Set<Risk>()
    var reviews: [Risk: Review] = [:]
    var invalidSettings = false
    var claudeVersionMissing = false
    var usesAuto = false
    var gitOnlySSH = false
    private(set) var uncertainSession = false

    mutating func add(_ capability: Capability, _ value: Bool?, _ source: Source, target: Source.Path? = nil) {
        evidence.append(Evidence(capability, scope, value.map(SourceStatus.observed) ?? .unsupported,
                                 source: source, tool: agent.rawValue, target: target?.rawValue))
    }

    fileprivate mutating func unresolved(_ status: SourceStatus, _ source: Source) {
        uncertainSession = source.kind == .session
        for cap in [Capability.automaticCommands, .permitsAdminTool, .automaticRead, .coversCredentialFile,
                    .automaticSSH, .permitsSSHClient, .canReadKey, .permitsConnection,
                    .automaticInstall, .writableDestination, .resolvesNewVersions] {
            evidence.append(Evidence(cap, scope, status, source: source, tool: agent.rawValue))
        }
    }

    static let targets: [Source.Path] = [.aws, .gcloud]

    static func load(_ agent: Agent, files: LocalFiles, session: Session? = nil, inside: Set<Source.Path> = []) -> AgentContext {
        var result = AgentContext(agent: agent, session: session)
        if session?.flag == .uncertain {
            result.unresolved(.unsupported, Source(.session))
            return result
        }
        let version = agent == .claude ? files.claudeVersion() : nil
        do {
            switch agent {
            case .claude:
                let policy = try ClaudePolicy.load(files)
                result = policy.context(home: files.home, version: version, session: session, inside: inside)
            case .codex:
                result = try CodexPolicy.load(files).context(session: session)
            case .pi:
                result = try PiPolicy.load(files).context(session)
            case .gemini:
                result = try GeminiPolicy.load(files).context(session, inside: inside)
            case .grok:
                result = try GrokPolicy.load(files, session)
            case .agy:
                result = try AgyPolicy.load(files, session)
            }
        } catch {
            let path = files.reading ?? agent.settings
            let managed = [Source.Path.claudeManaged, .claudeFragments, .claudeProfile, .codexProfile,
                           .codexManaged, .requirements, .geminiDefaults, .geminiSystem, .adminPolicies,
                           .grokManaged, .systemGrok, .systemGrokLock].contains(path)
            let source = Source(managed ? .managed : .configuration, path)
            let status: SourceStatus
            switch error {
            case LocalFiles.Failure.symlink: status = .symlink
            case LocalFiles.Failure.blocked: status = .unreadable
            default: status = .unsupported
            }
            result.versionLimit = RuleReview.newerClaude(version) ? .version : nil
            result.invalidSettings = agent != .claude && agent != .codex
            result.unresolved(status, source)
        }
        result.claudeVersionMissing = agent == .claude && version == nil
        result.configured = files.present(agent.settings)
        return result
    }
}

extension LocalFiles {
    func profile(_ domain: Source.Path) throws -> [String: Any] {
        var values: [String: Any] = [:]
        for sub in ["", NSUserName() + "/"] {
            let path = (isolated ? home : "") + "/Library/Managed Preferences/" + sub + domain.rawValue + ".plist"
            guard let bytes = try read(domain, at: path) else { continue }
            guard let dict = try PropertyListSerialization.propertyList(from: bytes, format: nil) as? [String: Any]
            else { throw Failure.invalid }
            values.merge(dict) { _, user in user }
        }
        return values
    }
}

struct ClaudePolicy {
    static let modes: Set<String> = ["default", "manual", "plan", "acceptEdits", "auto", "dontAsk", "bypassPermissions"]
    var managed = false
    var mode: String?
    var disabled = false
    var autoLock: Source?
    var sandbox: Bool?
    var autoSandbox: Bool?
    var blockOutside = false
    var allow: [String] = [], ask: [String] = [], deny: [String] = [], directories: [String] = []
    var origins: [Source.Field: Source.Path] = [:]

    var projectCommands = false
    var projectGrants = false

    private static func hasCommands(_ layer: [String: Any]) -> Bool {
        if let enabled = layer["enableAllProjectMcpServers"] as? NSNumber,
           CFGetTypeID(enabled) == CFBooleanGetTypeID(), enabled.boolValue { return true }
        return ["hooks", "apiKeyHelper", "awsAuthRefresh", "awsCredentialExport", "gcpAuthRefresh",
                "otelHeadersHelper", "statusLine", "fileSuggestion", "env", "enabledPlugins",
                "extraKnownMarketplaces", "enabledMcpjsonServers"].contains { key in
            switch layer[key] {
            case let text as String: !text.isEmpty
            case let list as [Any]: !list.isEmpty
            case let object as [String: Any]: !object.isEmpty
            default: false
            }
        }
    }

    static func load(_ files: LocalFiles) throws -> ClaudePolicy {
        func json(_ source: Source.Path, _ path: String? = nil) throws -> [String: Any] {
            guard let data = try files.read(source, at: path) else { return [:] }
            return try ConfigEdit.jsonSettings(data)
        }
        let user = try json(.claude)
        let mdm = try files.profile(.claudeProfile)
        var managed: [(Source.Path, [String: Any])] = []
        if mdm.isEmpty || mdm["managedSourcesBehavior"] as? String == "merge" {
            managed.append((.claudeManaged, try json(.claudeManaged)))
            for file in try files.directoryEntries(.claudeFragments) { managed.append((.claudeFragments, try json(.claudeFragments, file))) }
        }
        if !mdm.isEmpty { managed.append((.claudeProfile, mdm)) }
        let local = try (files.project == nil ? [] : [Source.Path.projectClaude, .projectLocal]).map { ($0, try json($0)) }
        // Capture only the access facts Grok can inherit, before Claude-specific overrides.
        files.claudeGrants = ([(Source.Path.claude, user)] + local + managed).map { GrokPolicy.Grant($0.0, $0.1) }
        var policy = ClaudePolicy()
        policy.managed = managed.contains { !$0.1.isEmpty }
        let managedOnly = managed.contains { $0.1["allowManagedPermissionRulesOnly"] as? Bool == true }
        files.reading = .claude
        try policy.apply(user, .claude, ignoreRules: managedOnly)
        if files.project != nil {
            for (path, raw) in local {
                files.reading = path
                var layer = raw
                if hasCommands(layer) { policy.projectCommands = true }
                if var permissions = layer["permissions"] as? [String: Any] {
                    let mode = permissions["defaultMode"] as? String
                    if mode == "auto" { permissions.removeValue(forKey: "defaultMode") }
                    if mode == "bypassPermissions" {
                        guard let ignored = policy.atLeast(files.claudeVersion(), 257) else { throw LocalFiles.Failure.invalid }
                        if ignored { permissions.removeValue(forKey: "defaultMode") }
                    }
                    layer["permissions"] = permissions
                }
                try policy.apply(layer, path, ignoreRules: managedOnly)
            }
        }
        for (path, dict) in managed {
            files.reading = path
            try policy.apply(dict, path)
        }
        return policy
    }

    mutating func apply(_ dict: [String: Any], _ path: Source.Path, ignoreRules: Bool = false) throws {
        let invalid = LocalFiles.Failure.invalid
        guard let p = (dict["permissions"] ?? [:]) as? [String: Any],
              let box = (dict["sandbox"] ?? [:]) as? [String: Any] else { throw invalid }
        if let raw = p["defaultMode"] {
            guard let value = raw as? String,
                  Self.modes.contains(value)
            else { throw invalid }
            mode = value
            origins[.mode] = path
        }
        for (value, field) in [(dict["disableAutoMode"], Source.Field.autoLock), (p["disableAutoMode"], .permissionAutoLock)] {
            if let value {
                guard value as? String == "disable" else { throw invalid }
                autoLock = Source([.claude, .projectClaude, .projectLocal].contains(path) ? .configuration : .managed, path, field: field)
            }
        }
        if let lock = p["disableBypassPermissionsMode"] {
            guard lock as? String == "disable" else { throw invalid }
            disabled = true
            origins[.mode] = path
        }
        func boolean(_ value: Any) throws -> Bool {
            guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { throw invalid }
            return number.boolValue
        }
        if let enabled = box["enabled"] {
            sandbox = try boolean(enabled)
            origins[.sandbox] = path
        }
        if let auto = box["autoAllowBashIfSandboxed"] { autoSandbox = try boolean(auto) }
        if let block = p["blockReadsOutsideWorkingDirectories"] {
            if try boolean(block) { blockOutside = true; origins[.rules] = path }
        }
        guard !ignoreRules else { return }
        for key in ["deny", "ask", "allow", "additionalDirectories"] {
            guard let raw = p[key] else { continue }
            guard let list = raw as? [String] else { throw invalid }
            if list.isEmpty { continue }
            origins[.rules] = path
            if (path == .projectClaude || path == .projectLocal) && (key == "allow" || key == "additionalDirectories") {
                projectGrants = true
            }
            switch key {
            case "allow": allow += list
            case "ask": ask += list
            case "deny": deny += list
            default: directories += list
            }
        }
    }

    private func atLeast(_ version: String?, _ patch: Int) -> Bool? {
        RuleReview.parts(version).map { !$0.lexicographicallyPrecedes([2, 1, patch]) }
    }

    func mayAutoAllow(_ version: String?) -> Bool {
        sandbox == true && (autoSandbox ?? (atLeast(version, 324) != true))
    }

    private func startingMode(version: String?, session: Session?) -> String? {
        let selected: String? = switch session?.flag {
        case .bypass: "bypassPermissions"
        case .auto: "auto"
        case .claudeMode(let explicit): explicit ?? mode
        default: mode
        }
        if autoLock != nil && (selected == nil || selected == "auto") { return "default" }
        if let selected { return selected }
        return atLeast(version, 283) == true ? "auto" : nil
    }

    func context(home: String, version: String? = nil, session: Session? = nil,
                 inside: Set<Source.Path> = [], project: String? = nil) -> AgentContext {
        var result = AgentContext(agent: .claude, session: session, project: project)
        result.versionLimit = RuleReview.newerClaude(version) ? .version : nil
        let effective = startingMode(version: version, session: session)
        result.usesAuto = effective == "auto"
        let bypass = effective == "bypassPermissions" && !disabled
        func source(_ field: Source.Field) -> Source {
            if field == .mode, let autoLock, effective == "default", mode == nil || mode == "auto" || session?.flag == .auto {
                return autoLock
            }
            if field == .mode && session != nil && session?.flag != .claudeMode(nil) && !(disabled && session?.flag == .bypass) { return Source(.session) }
            guard let path = origins[field] else { return Source(.defaults, field: field) }
            return Source([.claude, .projectClaude, .projectLocal].contains(path) ? .configuration : .managed, path, field: field)
        }
        let blocked = deny + ask
        let bashDenied = blocked.contains { ["Bash", "Bash(*)", "*"].contains($0) }
        let scoped = blocked.filter { $0.hasPrefix("Bash(") || $0.hasPrefix("*(") }
        let sudoDenied = scoped.contains { ["Bash(sudo *)", "Bash(sudo:*)", "Bash(/usr/bin/sudo *)"].contains($0) }
        let wide = allow.contains("Bash") || allow.contains("Bash(*)")
        let broadCommand = allow.contains { rule in
            guard rule.hasPrefix("Bash("), rule.hasSuffix(")"), rule != "Bash(*)" else { return false }
            let body = rule.dropFirst(5).dropLast().drop(while: \.isWhitespace)
            if body.hasPrefix("*") { return true }
            let path = body.prefix { !$0.isWhitespace && $0 != ":" }
            guard let command = path.split(separator: "/").last else { return false }
            return canRunCommands(command, arguments: body.dropFirst(path.count), allowWildcard: true)
        }
        let ambiguous = blocked.contains { rule in
            let name = rule.prefix { $0 != "(" }
            return name.contains("*") && name != "*" && fnmatch(String(name), "Bash", 0) == 0
        }
        let mayAutoAllow = mayAutoAllow(version)
        // Older sandbox approvals could skip the classifier, but only for eligible commands.
        let reviewsCommands = result.usesAuto && (!mayAutoAllow || atLeast(version, 345) == true)
        let auto: Bool?
        if bashDenied { auto = false }
        else if result.usesAuto || effective == "plan" || (!scoped.isEmpty && (wide || bypass)) || ambiguous { auto = nil }
        else if bypass || wide { auto = true }
        else if broadCommand || mayAutoAllow { auto = nil }
        else if effective == nil { auto = nil }
        else { auto = false }
        if reviewsCommands && !bashDenied {
            result.evidence.append(Evidence(.automaticCommands, result.scope, .classifier, source: source(.mode),
                                            tool: Agent.claude.rawValue))
        } else {
            result.add(.automaticCommands, auto, source(bashDenied || wide || broadCommand || !scoped.isEmpty ? .rules :
                                                           mayAutoAllow && !bypass ? .sandbox : .mode))
        }
        let permit: Bool? = bashDenied || sudoDenied ? false : sandbox == true || !scoped.isEmpty ? nil : true
        result.add(.permitsAdminTool, permit, source(bashDenied || !scoped.isEmpty ? .rules : .sandbox))

        // A restriction on another program does not restrict this command.
        func restricted(_ program: String) -> Bool {
            ambiguous || scoped.contains { rule in
                guard rule.hasPrefix("Bash("), rule.hasSuffix(")") else { return true }
                let word = rule.dropFirst(5).dropLast().prefix { !$0.isWhitespace && $0 != ":" }
                guard let name = word.split(separator: "/").last else { return true }
                return fnmatch(String(name), program, 0) == 0
            }
        }
        let grants = allow.compactMap { rule -> String? in
            guard rule.hasPrefix("Bash("), rule.hasSuffix(")") else { return nil }
            let body = rule.dropFirst(5).dropLast().drop(while: \.isWhitespace)
            let word = body.prefix { !$0.isWhitespace && $0 != ":" }
            guard let name = word.split(separator: "/").last else { return nil }
            return String(name) + body.dropFirst(word.count)
        }
        let clients = ["ssh", "scp", "sftp", "rsync"]
        func granted(_ command: String) -> Bool {
            grants.contains(command + " *") || grants.contains(command + ":*") || grants.contains(command + "*")
        }
        func action(_ capability: Capability, program: String, subcommands: [String], unrelated: [String],
                    manager: Source.Path? = nil) {
            let direct = manager == nil ? clients : []
            var matched = (result.usesAuto ? direct.filter { $0 == "ssh" } : direct).filter(granted)
            // In auto mode only specific install rules survive for package managers.
            let autoPackage = result.usesAuto && manager != nil
            let specific = subcommands.contains { sub in
                if autoPackage && (sub == "exec" || sub == "dlx") { return false }
                return granted(program + " " + sub)
            }
            if specific || (!autoPackage && granted(program)) { matched.append(program) }
            let explicit = !matched.isEmpty
            let conflict: Bool
            if manager == nil {
                if bypass || (wide && !result.usesAuto) { matched.append("ssh") }
                conflict = matched.isEmpty ? (clients + [program]).contains(where: restricted)
                    : matched.allSatisfy(restricted)
                result.add(.permitsSSHClient, bashDenied ? false : conflict ? nil : true, source(.rules))
            } else {
                conflict = restricted(program)
            }
            let partial = grants.contains { body in
                let words = body.split(whereSeparator: { $0.isWhitespace || $0 == ":" })
                guard let first = words.first else { return false }
                if direct.contains(String(first)) { return true }
                guard first == program, words.count >= 2 else { return false }
                let sub = String(words[1])
                if unrelated.contains(sub) { return false }
                return subcommands.contains(sub) || body.contains("*")
            }
            let status: SourceStatus
            if bashDenied { status = .observed(false) }
            else if conflict && (explicit || bypass || wide || result.usesAuto || effective == "plan") { status = .unsupported }
            else if explicit && effective != "plan" { status = .observed(true) }
            else if reviewsCommands || effective == "plan" { status = .classifier }
            else if result.usesAuto { status = .unsupported }
            else if bypass || wide { status = .observed(true) }
            else if broadCommand || partial || effective == nil || mayAutoAllow { status = .unsupported }
            else { status = .observed(false) }
            if capability == .automaticSSH && status == .observed(true) && !bypass && !wide {
                result.gitOnlySSH = matched == ["git"] && !grants.contains { body in
                    clients.contains(String(body.prefix { !$0.isWhitespace && $0 != ":" && $0 != "*" }))
                }
            }
            let rules = bashDenied || conflict || explicit || wide || partial || broadCommand
            let field: Source.Field = status == .classifier ? .mode : rules ? .rules : mayAutoAllow && !bypass ? .sandbox : .mode
            result.evidence.append(Evidence(capability, result.scope, status, source: source(field),
                                            tool: Agent.claude.rawValue, target: manager?.rawValue))
        }
        action(.automaticSSH, program: "git", subcommands: ["push", "pull", "fetch", "clone", "ls-remote"],
               unrelated: ["status", "log", "diff", "add", "commit", "checkout", "switch", "branch", "stash",
                           "show", "restore", "merge", "rebase", "tag", "reset"])
        for manager in [Source.Path.npm, .pnpm] {
            let commands = ["install", "add", "i", "update", "up", manager == .npm ? "exec" : "dlx"]
            let unrelated = ["run", "test", "view"] + (manager == .npm ? ["ls", "ci", "outdated", "why"] : [])
            action(.automaticInstall, program: manager.rawValue, subcommands: commands,
                   unrelated: unrelated, manager: manager)
        }
        let unrestricted: Bool? = sandbox == true ? nil : true
        result.add(.canReadKey, unrestricted, source(.sandbox))
        for cap in [Capability.permitsConnection, .writableDestination, .resolvesNewVersions] {
            result.add(cap, unrestricted, source(.sandbox))
        }
        for target in AgentContext.targets {
            let path = home + target.rawValue.dropFirst()
            let within = inside.contains(target) || directories.contains { directory in
                let root = directory == "~" ? home : directory.hasPrefix("~/") ? home + directory.dropFirst() : directory
                guard root.hasPrefix("/") else { return false }
                let dir = LocalFiles.normalized(root).lowercased()
                return dir == "/" || path.lowercased().hasPrefix(dir + "/")
            }
            let denial = match(blocked, path: path, home: home, allowing: false)
            let shellRead = (bypass || wide) && sandbox != true && !bashDenied &&
                match(deny, path: path, home: home, allowing: false) == true
            let grant = match(allow, path: path, home: home, allowing: true)
            let read: Bool?
            if denial == true || (blockOutside && !within) { read = false }
            else if denial == nil { read = nil }
            else if bypass || result.usesAuto || within || grant == true { read = true }
            else if effective == nil || effective == "plan" { read = nil }
            else if grant == nil || !directories.allSatisfy({ $0.hasPrefix("/") || $0.hasPrefix("~") }) { read = nil }
            else { read = false }
            let field: Source.Field = denial != false || blockOutside || grant != false || within ? .rules : .mode
            let broad = (bypass || allow.contains("Read")) && !blockOutside &&
                !blocked.contains { ["Read", "Read(*)", "*"].contains($0) }
            let readSource = broad ? source(bypass ? .mode : .rules) : source(field)
            result.add(.automaticRead, shellRead || broad ? true : read, shellRead ? source(bypass ? .mode : .rules) : readSource, target: target)
            result.add(.coversCredentialFile, shellRead ? nil : read, source(field), target: target)
        }
        return result
    }

    private func match(_ rules: [String], path: String, home: String, allowing: Bool) -> Bool? {
        var uncertain = false
        for rule in rules {
            if rule == "Read" || (!allowing && ["*", "Read(*)"].contains(rule)) { return true }
            if rule == "Read(*)" || rule.hasPrefix("*(") { uncertain = true; continue }
            let name = rule.prefix { $0 != "(" }
            if !allowing && name.contains("*") && fnmatch(String(name), "Read", 0) == 0 {
                uncertain = true
                continue
            }
            guard rule.hasPrefix("Read("), rule.hasSuffix(")") else { continue }
            var pattern = String(rule.dropFirst(5).dropLast())
            if pattern.hasPrefix("~/") { pattern = home + pattern.dropFirst() }
            else if pattern.hasPrefix("//") { pattern.removeFirst() }
            else { uncertain = true; continue }
            if pattern.hasSuffix("/**") && !pattern.dropLast(3).contains("*") {
                if path.hasPrefix(String(pattern.dropLast(2))) { return true }
            } else if pattern.contains("**") || pattern.contains("!") || pattern.contains("[") {
                uncertain = true
            } else {
                if !pattern.hasSuffix("/") && fnmatch(pattern, path, FNM_PATHNAME) == 0 { return true }
                if pattern.hasSuffix("/") { pattern.removeLast() }
                for slash in path.indices where path[slash] == "/" {
                    if fnmatch(pattern, String(path[..<slash]), FNM_PATHNAME) == 0 { return true }
                }
            }
        }
        return uncertain ? nil : false
    }
}

struct CodexPolicy {
    struct Entry {
        let value: String
        let source: Source
    }
    var settings: [String: Entry] = [:]
    var required: [String: [String]] = [:]
    var restrictedNetwork = false
    var projectNetwork = false

    var trusted: Bool?
    var customRoot = false
    var projectCommands = false

    static func load(_ files: LocalFiles) throws -> CodexPolicy {
        var policy = CodexPolicy()
        let mdm = try files.profile(.codexProfile)
        func decoded(_ key: String) throws -> Data? {
            guard let value = mdm[key] else { return nil }
            guard let encoded = value as? String, let bytes = Data(base64Encoded: encoded) else {
                throw LocalFiles.Failure.invalid
            }
            return bytes
        }
        for path in [Source.Path.system, .codex, .codexManaged] {
            if let bytes = try files.read(path) { try policy.apply(bytes, path, folder: files.project) }
            if path == .codex, files.project != nil, policy.trusted != false,
               let bytes = try files.read(.projectCodex) { try policy.apply(bytes, .projectCodex) }
        }
        if let bytes = try decoded("config_toml_base64") { try policy.apply(bytes, .codexProfile) }
        try policy.applyRequirements(system: files.read(.requirements), mdm: decoded("requirements_toml_base64"))
        return policy
    }

    mutating func applyRequirements(system: Data?, mdm: Data?) throws {
        if let system { try apply(system, .requirements, requirements: true) }
        if let mdm { try apply(mdm, .codexProfile, requirements: true) }
    }

    // Read dotted and quoted names up to the delimiter, never splitting inside quotes.
    static func name(_ text: inout Substring, until end: Character) throws -> [String] {
        var parts: [String] = []
        func spaces() { while text.first?.isWhitespace == true { text.removeFirst() } }
        while parts.count < 96 {
            spaces()
            let start = text.startIndex
            if let quote = text.first, quote == "'" || quote == "\"" {
                text.removeFirst()
                while let c = text.first, c != quote {
                    text.removeFirst()
                    if quote == "\"" && c == "\\" { _ = text.popFirst() }
                }
                guard text.popFirst() == quote else { throw LocalFiles.Failure.invalid }
                let raw = text.base[start..<text.startIndex]
                parts.append(quote == "'" ? String(raw.dropFirst().dropLast()) :
                    try JSONDecoder().decode(String.self, from: Data(raw.utf8)))
            } else {
                let word = text.prefix { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
                guard !word.isEmpty else { throw LocalFiles.Failure.invalid }
                parts.append(String(word))
                text = text[word.endIndex...]
            }
            spaces()
            let next = text.popFirst()
            if next == end { return parts }
            guard next == "." else { throw LocalFiles.Failure.invalid }
        }
        throw LocalFiles.Failure.invalid
    }

    struct Names {
        var values = Set<[String]>()
        var tables = Set<[String]>()
        var implicit = Set<[String]>()
        var arrays: [[String]: Int] = [:]

        mutating func register(_ name: [String], in parent: [String] = [], table: Bool = false,
                               array: Bool = false) throws -> [String] {
            let invalid = LocalFiles.Failure.invalid
            var path = parent
            for part in name.dropLast() {
                path.append(part)
                guard !values.contains(path) else { throw invalid }
                if let instance = arrays[path] { path.append(String(instance)) }
                if !table { tables.insert(path) }
                implicit.insert(path)
            }
            path.append(name.last!)
            guard !values.contains(path) else { throw invalid }
            if array {
                guard !tables.contains(path), !implicit.contains(path) else { throw invalid }
                // Each [[table]] element has its own namespace, including nested tables.
                let instance = (arrays[path] ?? 0) + 1
                arrays[path] = instance
                path.append(String(instance))
            } else {
                guard arrays[path] == nil, !tables.contains(path) else { throw invalid }
                if table { tables.insert(path) }
                else {
                    guard !implicit.contains(path) else { throw invalid }
                    values.insert(path)
                }
            }
            return path
        }
    }

    // Only track the boundaries of an unrelated value. Its contents are never settings.
    struct SkippedValue {
        var closers: [Character] = []
        var inline: [Names] = []
        var wantsKey = false
        var commandList = false
        var hasCommands = false
        var quote: Character?
        var multiline = false
        var active: Bool { !closers.isEmpty || quote != nil }

        mutating func consume(_ line: Substring) throws {
            var rest = line
            while let c = rest.first {
                if wantsKey && !c.isWhitespace && c != "#" && c != "}" {
                    let key = try CodexPolicy.name(&rest, until: "=")
                    _ = try inline[inline.count - 1].register(key)
                    wantsKey = false
                    if commandList { hasCommands = true }
                    continue
                }
                rest.removeFirst()
                if commandList && !closers.isEmpty && !c.isWhitespace && !["#", "]", "}"].contains(c) {
                    hasCommands = true
                }
                if let quote {
                    if quote == "\"" && c == "\\" {
                        _ = rest.popFirst()
                    } else if c == quote {
                        if multiline {
                            guard rest.starts(with: [c, c]) else { continue }
                            rest.removeFirst(2)
                            for _ in 0..<2 where rest.first == c { rest.removeFirst() }
                        }
                        self.quote = nil
                    }
                } else if c == "#" {
                    break
                } else if c == "\"" || c == "'" {
                    quote = c
                    multiline = rest.starts(with: [c, c])
                    if multiline { rest.removeFirst(2) }
                } else if c == "[" || c == "{" {
                    if c == "{" { inline.append(Names()); wantsKey = true }
                    closers.append(c == "[" ? "]" : "}")
                } else if c == "]" || c == "}" {
                    guard closers.popLast() == c else { throw LocalFiles.Failure.invalid }
                    if c == "}" { inline.removeLast(); wantsKey = false }
                } else if c == "," && closers.last == "}" {
                    wantsKey = true
                }
            }
            if quote != nil && !multiline { throw LocalFiles.Failure.invalid }
            if !active { commandList = false }
        }
    }

    // Only read the relevant scalar settings, network policy and managed allowlists.
    mutating func apply(_ data: Data, _ path: Source.Path, requirements: Bool = false, folder: String? = nil) throws {
        let invalid = LocalFiles.Failure.invalid
        guard let text = String(data: data, encoding: .utf8) else { throw invalid }
        let fields: [String: Source.Field] = ["approval_policy": .approval, "sandbox_mode": .isolation,
                                              "default_permissions": .profile, "approvals_reviewer": .reviewer]
        let lists = ["allowed_approval_policies", "allowed_sandbox_modes", "allowed_permission_profiles",
                     "allowed_approvals_reviewers"]
        let relevant = Array(fields.keys) + lists + ["profile", "allow_local"]
        var skipped = SkippedValue()
        var top = true, workspace = false, features = false, trustTable = false
        var names = Names()
        var section: [String] = []
        func projectProxy(_ parts: [String]) -> Bool {
            path == .projectCodex && (parts.first == "network_proxy" || parts.first?.hasPrefix("experimental_network") == true ||
                parts.starts(with: ["features", "network_proxy"]))
        }
        func commands(_ name: [String]) -> Bool {
            path == .projectCodex && (name.first == "mcp_servers" || name.first == "hooks")
        }
        func string(_ text: String) throws -> String {
            guard text.count > 2, let quote = text.first, quote == "\"" || quote == "'", text.last == quote,
                  !text.dropFirst().dropLast().contains(quote), !text.contains("\\") else { throw invalid }
            return String(text.dropFirst().dropLast())
        }
        for (index, raw) in text.components(separatedBy: "\n").enumerated() {
            if Task.isCancelled { throw invalid }
            if skipped.active {
                try skipped.consume(raw[...])
                continue
            }
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("#") { continue }
            if line.hasPrefix("[") {
                let array = line.hasPrefix("[[")
                var rest = line.dropFirst(array ? 2 : 1)
                let parts = try Self.name(&rest, until: "]")
                if array && rest.popFirst() != "]" { throw invalid }
                section = try names.register(parts, table: true, array: array)
                if projectProxy(parts) { projectNetwork = true }
                if commands(parts) && (array || parts.count > 1) { projectCommands = true }
                let table = parts.joined(separator: ".")
                trustTable = path == .codex && parts.count == 2 && parts[0] == "projects" && parts[1] == folder
                workspace = table == "sandbox_workspace_write"
                features = table == "features"
                if table.contains("network_proxy") || table.hasPrefix("experimental_network") ||
                    (table.contains("sandbox_workspace_write") && !workspace) { restrictedNetwork = true }
                if table.hasPrefix("approval_policy") || (requirements && (table.hasPrefix("permissions") ||
                    table.hasPrefix("rules") || table.hasPrefix("filesystem"))) { throw invalid }
                top = false
                continue
            }
            var rest = line[...]
            let parts = try Self.name(&rest, until: "=")
            let full = try names.register(parts, in: section)
            let key = line[..<rest.startIndex].dropLast().trimmingCharacters(in: .whitespaces)
            let value = rest.prefix { $0 != "#" }.trimmingCharacters(in: .whitespaces)
            if projectProxy(full) || (path == .projectCodex && top && key == "features" && value.contains("network_proxy")) {
                projectNetwork = true
            }
            if commands(full) {
                if full.count > 1 { projectCommands = true }
                else if value.hasPrefix("{") || value.hasPrefix("[") { skipped.commandList = true }
                else if !["", "\"\"", "''"].contains(value) { projectCommands = true }
            }
            if trustTable && key == "trust_level" {
                let level = try string(value)
                guard trusted == nil, ["trusted", "untrusted"].contains(level) else { throw invalid }
                trusted = level == "trusted"
                continue
            }
            if top && key == "project_root_markers" && path != .projectCodex { customRoot = true }
            let network = Source.Field.network.rawValue
            if (workspace && key == "network_access") || (top && key == network) {
                guard Bool(value) != nil, !requirements else { throw invalid }
                let kind: Source.Kind = path == .codex || path == .system || path == .projectCodex ? .configuration : .managed
                settings[network] = Entry(value: value, source: Source(kind, path, line: index + 1, field: .network))
                continue
            }
            if (workspace && key.contains("network_access")) || (top && key.contains("sandbox_workspace_write")) ||
                ((features || top) && key.contains("network_proxy") && value != "false") ||
                (top && key == "features" && value.contains("network_proxy")) { restrictedNetwork = true }
            if !top || !relevant.contains(key) || (path == .projectCodex && key == "profile") {
                if value.hasPrefix("{") || value.hasPrefix("[") || value.hasPrefix("\"\"\"") || value.hasPrefix("'''") {
                    try skipped.consume(rest)
                }
                guard top && !commands(full) else { continue }
                if value.hasPrefix("{") && (rest.contains("\"\"\"") || rest.contains("'''") ||
                    relevant.contains(where: value.contains)) { throw invalid }
                if relevant.contains(where: { key == "\"" + $0 + "\"" || key == "'" + $0 + "'" ||
                    key.hasPrefix($0 + ".") }) || key.contains("\\") { throw invalid }
                continue
            }
            guard !value.hasPrefix("\"\"\""), !value.hasPrefix("'''"),
                  !value.hasPrefix("[") || value.hasSuffix("]") else { throw invalid }
            if key == "profile" || key == "allow_local" && value != "true" { throw invalid }
            if requirements && lists.contains(key) {
                guard value.hasPrefix("["), value.hasSuffix("]") else { throw invalid }
                required[key] = try value.dropFirst().dropLast().split(separator: ",").map {
                    try string($0.trimmingCharacters(in: .whitespaces))
                }
            } else if let field = fields[key] {
                guard !requirements || key == "default_permissions" else { throw invalid }
                let managed = path != .codex && path != .system && path != .projectCodex
                let source = Source(managed ? .managed : .configuration, path, line: index + 1, field: field)
                let parsed = try string(value)
                if field == .reviewer && !["user", "auto_review"].contains(parsed) { throw invalid }
                settings[key] = Entry(value: parsed, source: source)
            }
        }
        if skipped.active { throw invalid }
        if skipped.hasCommands { projectCommands = true }
    }

    func context(session: Session? = nil, project: String? = nil) throws -> AgentContext {
        var result = AgentContext(agent: .codex, session: session, project: project)
        var sandboxOverride: String?, approvalOverride: String?, reviewerOverride: String?
        switch session?.flag {
        case .bypass:
            sandboxOverride = "danger-full-access"
            approvalOverride = "never"
        case .codex(let sandbox, let approval, let reviewer):
            sandboxOverride = sandbox
            approvalOverride = approval
            reviewerOverride = reviewer
        case nil: break
        default: throw LocalFiles.Failure.invalid
        }
        // Managed defaults override -c. Dedicated CLI switches have no documented tie-breaker.
        for (key, field, value) in [("sandbox_mode", Source.Field.isolation, sandboxOverride),
                                    ("approval_policy", .approval, approvalOverride)] {
            if let value, let entry = settings[key], entry.source.kind == .managed, entry.value != value,
               session?.flag == .bypass || session?.direct.contains(field) == true {
                result.unresolved(.unsupported, Source(.session, field: field))
                return result
            }
        }
        func effective(_ key: String, _ field: Source.Field, _ fallback: String, _ override: String?) -> Entry {
            if let entry = settings[key], entry.source.kind == .managed { return entry }
            if let override { return Entry(value: override, source: Source(.session)) }
            return settings[key] ?? Entry(value: fallback, source: Source(.defaults, field: field))
        }
        let approval = effective("approval_policy", .approval, "on-request", approvalOverride)
        let sandbox = effective("sandbox_mode", .isolation, "workspace-write", sandboxOverride)
        let profile = settings["default_permissions"]
        let useProfile = profile != nil && sandbox.source.kind == .defaults
        let mode = useProfile ? (profile ?? sandbox) : sandbox
        let untrusted = trusted == false && settings["approval_policy"] == nil
        let defaultReview = !untrusted && ["workspace-write", ":workspace"].contains(mode.value) &&
            approval.value == "on-request" &&
            required["allowed_approvals_reviewers"]?.contains("auto_review") != false
        let reviewer = effective("approvals_reviewer", .reviewer, defaultReview ? "auto_review" : "user", reviewerOverride)
        guard ["on-request", "never"].contains(approval.value),
              (useProfile ? [":workspace", ":read-only", ":danger-full-access"] :
                            ["workspace-write", "read-only", "danger-full-access"]).contains(mode.value),
              required["allowed_approvals_reviewers"]?.contains(reviewer.value) != false,
              required["allowed_approval_policies"]?.contains(approval.value) != false,
              required["allowed_sandbox_modes"]?.contains(mode.value) != false,
              required["allowed_permission_profiles"]?.contains(mode.value) != false else {
            throw LocalFiles.Failure.invalid
        }
        let full = ["danger-full-access", ":danger-full-access"].contains(mode.value)
        result.requiresProjectApproval = untrusted
        if untrusted && full {
            result.add(.automaticCommands, nil, Source(.configuration, .codex))
        } else if full {
            result.add(.automaticCommands, true, mode.source)
        } else if approval.value == "on-request" && reviewer.value == "auto_review" {
            result.evidence.append(Evidence(.automaticCommands, result.scope, .classifier,
                                            source: reviewer.source, tool: Agent.codex.rawValue))
        } else {
            result.add(.automaticCommands, false, approval.source)
        }
        result.add(.permitsAdminTool, full ? true : nil, mode.source)
        let readOnly = ["read-only", ":read-only"].contains(mode.value)
        let net = effective(Source.Field.network.rawValue, .network, "false", session?.network.map { String($0) })
        let review = !full && approval.value == "on-request" && reviewer.value == "auto_review"
        let online = full || (!readOnly && !useProfile && net.value == "true")
        let network: SourceStatus
        let profileNetworkUnknown = !full && !readOnly && session?.profile == true && session?.network == nil
        if profileNetworkUnknown || !full && (restrictedNetwork || session?.proxy == true || (useProfile && net.value == "true")) {
            network = .unsupported
        } else if !online && review { network = .classifier }
        else { network = .observed(online) }
        result.add(.automaticSSH, untrusted ? nil : true, mode.source)
        result.add(.permitsSSHClient, true, mode.source)
        result.add(.canReadKey, true, mode.source)
        result.add(.automaticInstall, (readOnly && review || !readOnly && untrusted) ? nil : !readOnly, mode.source)
        result.add(.writableDestination, readOnly && review ? nil : !readOnly, mode.source)
        for cap in [Capability.permitsConnection, .resolvesNewVersions] {
            let source = profileNetworkUnknown ? Source(.session, field: .network) :
                network == .classifier ? reviewer.source : full || readOnly ? mode.source : net.source
            result.evidence.append(Evidence(cap, result.scope, network, source: source, tool: Agent.codex.rawValue))
        }
        for target in AgentContext.targets {
            result.add(.automaticRead, true, mode.source, target: target)
            result.add(.coversCredentialFile, true, mode.source, target: target)
        }
        return result
    }
}

struct Finding {
    let agent: Agent
    let scope: Scope
    let risk: Risk
    let assessments: [Assessment]
    #if !MACWARD_COMMAND
    var fixes: [Fix: FixPlan] = [:]
    var blockedFixes: [Fix: FixError] = [:]
    var modeGuidance: FixError?
    #endif
    var dependsOnRoot = false
    var difference: ProjectChange?
    var baseline: CheckState?
    var deltas: [(Evidence, Evidence)] = []
    let configured: Bool?
    let usesAuto: Bool
    let gitOnlySSH: Bool

    enum Limitation { case version, missingVersion, options, settings, unverified }
    let review: AgentContext.Review?
    private let piWithBash: Bool
    private(set) var limitation: Limitation?
    let uncertainSession: Bool
    let sessionFlag: Session.Flag?
    let sessionCount: Int?
    private let extraPermissions: Bool

    var showsExtraOptionsNote: Bool {
        extraPermissions && (state == .high || state == .attention)
    }

    var state: CheckState {
        if uncertainSession || dependsOnRoot || limitation != nil { return .unknown }
        let states = assessments.map(\.state)
        if states.contains(.high) { return review == .extensions || review == .provisionalRead ? .attention : .high }
        // A short wait is a local finding even if a Pi extension could block installation.
        if risk == .freshPackage && states.contains(.attention) { return .attention }
        if review == .extensions && piWithBash {
            return assessments.isEmpty || assessments.contains { $0.conclusion == .unknown } ? .unknown : .normal
        }
        if review != nil { return .attention }
        if states.contains(.attention) { return .attention }
        return states.isEmpty || states.contains(.unknown) ? .unknown : .normal
    }

    var missing: [Capability] {
        if risk == .freshPackage && assessments.isEmpty { return [.noWaitingPeriod] }
        return risk.requirements.filter { cap in assessments.contains { $0.missing.contains(cap) } }
    }

    var concerns: [Capability] {
        risk.requirements.filter { cap in assessments.contains { $0.concerns.contains(cap) } }
    }

    var evidence: [Evidence] {
        var seen = Set<Evidence>()
        return assessments.flatMap(\.evidence).filter { seen.insert($0).inserted }
    }

    init(_ risk: Risk, _ context: AgentContext, facts: [Evidence]) {
        self.risk = risk
        review = context.reviews[risk]
        piWithBash = context.agent == .pi && context.evidence.contains { $0.capability == .automaticCommands && $0.status == .observed(true) }
        configured = context.configured
        usesAuto = context.usesAuto
        gitOnlySSH = risk == .sshLogin && context.gitOnlySSH
        uncertainSession = context.uncertainSession
        sessionFlag = context.session?.flag
        sessionCount = context.session?.instanceCount
        extraPermissions = context.session?.extraPermissions == true
        agent = context.agent
        scope = context.scope
        let targets: [String?]
        switch risk {
        case .cloudCredential: targets = AgentContext.targets.map(\.rawValue)
        case .freshPackage:
            // A version-manager directory alone leaves the installer and its waiting period unknown.
            let installed = facts.compactMap(\.target)
            targets = installed.isEmpty && !facts.isEmpty ? ["npm", "pnpm"] : installed
        default: targets = [nil]
        }
        assessments = targets.map {
            Assessment(risk, in: context.scope, tool: context.agent.rawValue, target: $0,
                       evidence: context.evidence + facts)
        }
        if context.unverified.contains(risk) || (review == .provisionalRead && !concerns.contains(.plaintextCloudSecret)) {
            limitation = .unverified
        } else if context.invalidSettings {
            limitation = .settings
        } else if state == .normal {
            limitation = context.versionLimit ?? (extraPermissions ? .options : nil)
        } else {
            limitation = nil
        }
    }
}

enum AgentScan {
    static func scan(files: LocalFiles = .current()) async -> [Finding] {
        await review(files: files, folders: []).rows
    }

    struct Results {
        var rows: [Finding] = []
        var projects: [ProjectReview] = []
        var uncheckedTools: [String] = []
        var claudeVersionMissing = false
    }

    static func review(files: LocalFiles, folders: [String], running: [Agent: [String: Session.Group]]? = nil) async -> Results {
        let sessions = running ?? (files.isolated ? [:] : Session.running(files: files))
        var contexts: [AgentContext] = []
        for agent in Agent.allCases where sessions[agent] != nil || files.installed(agent) {
            contexts.append(.load(agent, files: files))
            for (_, (session, inside)) in (sessions[agent] ?? [:]).sorted(by: { $0.key < $1.key }) {
                contexts.append(.load(agent, files: files, session: session, inside: inside))
            }
        }
        guard !Task.isCancelled else { return Results() }
        let managers = contexts.isEmpty ? [] : files.packageEvidence()
        let agents = contexts.filter { $0.scope == .user }.map(\.agent)
        var projects: [ProjectReview] = []
        for folder in folders {
            if Task.isCancelled { return Results() }
            projects.append(ProjectReview(folder, base: files, agents: agents, installers: managers))
        }
        guard !contexts.isEmpty else { return Results(projects: projects, uncheckedTools: files.uncheckedTools) }
        var credentials = AgentContext.targets.flatMap { Credentials.read($0, files: files) }
        let needsRule = (contexts + projects.flatMap(\.contexts)).contains { context in
            context.evidence.first { $0.capability == .automaticCommands }?.status != .observed(false)
        }
        async let rule: SourceStatus = needsRule && !files.isolated ? SudoRule.read() : .skipped
        let key = files.keyEvidence()
        let sudo = Evidence(.passwordlessHighImpactRule, .user, await rule, source: Source(.sudo))
        guard !Task.isCancelled else { return Results() }
        let stable = files.unchanged()
        func invalidate(_ evidence: Evidence) -> Evidence {
            var source = evidence.source
            source.keyCount = nil
            source.minutes = nil
            return Evidence(evidence.capability, evidence.scope, .changed, source: source,
                            tool: evidence.tool, target: evidence.target)
        }
        if !stable { credentials = credentials.map(invalidate) }
        func findings(_ original: AgentContext, managers: [Evidence]) -> [Finding] {
            var context = original
            if !stable { context.evidence = context.evidence.map(invalidate) }
            var items = [Finding(.administrator, context, facts: [sudo]),
                         Finding(.cloudCredential, context, facts: credentials),
                         Finding(.sshLogin, context, facts: [stable ? key : invalidate(key)])]
            // Pi extensions may add installers. Keep a baseline for project-only extensions too.
            if !managers.isEmpty || context.agent == .pi {
                items.append(Finding(.freshPackage, context, facts: stable ? managers : managers.map(invalidate)))
            }
            return items
        }
        let order: [CheckState] = [.high, .attention, .unknown, .normal, .unchecked]
        var results: [Finding] = []
        for context in contexts {
            let rows = findings(context, managers: managers)
            if case .gemini(let options) = context.session?.flag, options.sandboxOnly,
               rows.allSatisfy({ row in
                   results.contains { $0.agent == .gemini && $0.scope == .user && $0.risk == row.risk && $0.state == row.state }
               }) { continue }
            results += rows
        }
        results.sort { lhs, rhs in
            return order.firstIndex(of: lhs.state)! < order.firstIndex(of: rhs.state)!
        }
        #if !MACWARD_COMMAND
        if stable { FixPreview.add(to: &results, files: files) }
        #endif
        let defaults = results.filter { $0.scope == .user }
        var changes: [Finding] = []
        for index in projects.indices {
            if !stable { projects[index].issues = [.unavailable]; continue }
            for context in projects[index].contexts {
                // Untrusted Codex skips .codex. Hold its approval rule constant when comparing package settings.
                let reference = context.requiresProjectApproval ? findings(context, managers: managers) : defaults
                for var row in findings(context, managers: projects[index].packages) {
                    guard let base = reference.first(where: { $0.risk == row.risk && $0.agent == row.agent }),
                          let difference = ProjectChange.compare(&row, to: base) else { continue }
                    let root = projects[index].root
                    row.dependsOnRoot = root.incomplete && (difference == .stricter || root.affects(row))
                    if row.dependsOnRoot { row.difference = .uncertain }
                    else if root.incomplete && difference == .mixed { row.difference = .wider }
                    else { row.difference = difference }
                    row.baseline = base.state
                    changes.append(row)
                }
            }
        }
        changes.sort {
            if $0.state != $1.state { return order.firstIndex(of: $0.state)! < order.firstIndex(of: $1.state)! }
            return ($0.difference?.rawValue ?? 0) < ($1.difference?.rawValue ?? 0)
        }
        if managers.isEmpty { results.removeAll { $0.risk == .freshPackage && $0.state != .attention } }
        let unchecked = files.uncheckedTools.filter { name in !agents.contains { $0.rawValue == name } }
        return Results(rows: results + changes, projects: projects, uncheckedTools: unchecked,
                       claudeVersionMissing: contexts.contains { $0.claudeVersionMissing })
    }
}
