import Foundation

private typealias Settings = [String: Any]
private let invalid = LocalFiles.Failure.invalid

private func boolean(_ value: Any) throws -> Bool {
    guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { throw invalid }
    return number.boolValue
}

private extension LocalFiles {
    func settings(_ path: Source.Path) throws -> Settings {
        guard let bytes = try read(path) else { return [:] }
        return try ConfigEdit.jsonSettings(bytes)
    }
}

private extension AgentContext {
    mutating func commands(_ allowed: Bool?, source: Source, sandbox: Source? = nil, classifier: Bool = false) {
        for cap in [Capability.automaticCommands, .automaticSSH, .automaticInstall] {
            if classifier {
                evidence.append(Evidence(cap, scope, .classifier, source: source, tool: agent.rawValue))
            } else { add(cap, allowed, source) }
        }
        for cap in [Capability.permitsAdminTool, .permitsSSHClient, .canReadKey, .permitsConnection,
                    .writableDestination, .resolvesNewVersions] {
            add(cap, sandbox == nil ? true : nil, sandbox ?? source)
        }
    }
}

struct PiPolicy {
    private static let builtins: Set<String> = ["read", "bash", "edit", "write", "grep", "find", "ls",
                                                "powershell", "codemode", "tool_search"]
    private var tools: Set<String> = ["read", "bash", "edit", "write"]
    private var source = Source(.defaults, field: .tools)
    private var extensions = false
    private var mcp = false

    private static func builtinMCP(_ settings: Settings, project: Bool = false) -> Bool? {
        guard let entries = settings["extensions"] as? [String] else { return nil }
        // User overrides have fixed priority. In a trusted project the last match wins.
        var enabled: Bool?
        for entry in entries {
            if entry == "-builtin:mcp" {
                if !project { return false }
                enabled = false
            } else if entry == "+builtin:mcp" {
                enabled = true
            } else if entry.first == "!", project || enabled == nil {
                let pattern = String(entry.dropFirst())
                if pattern.allSatisfy({ $0.isLetter || ":*?".contains($0) }),
                   fnmatch(pattern, "builtin:mcp", 0) == 0 { enabled = false }
            }
        }
        return enabled
    }
    private var project: String?
    private var version: String?
    private(set) var needsTrust = false

    struct Selection: Hashable {
        var replace = false
        var extensionFlag = false
        var noMCP = false
        var add = Set<String>()
        var remove = Set<String>()

        var key: String {
            (replace ? "only:" : "add:") + add.sorted().joined(separator: ",") + "-" + remove.sorted().joined(separator: ",")
                + (extensionFlag ? "/extension" : "") + (noMCP ? "/no-mcp" : "")
        }

        func apply(_ tools: Set<String>) -> Set<String> {
            (replace ? add : tools.union(add)).subtracting(remove)
        }

        mutating func select(_ names: [String], patterns: Bool) throws {
            let relative = names.first.map { $0.hasPrefix("+") || $0.hasPrefix("-") } ?? false
            replace = !relative
            for name in names {
                if !relative {
                    add.formUnion(try expand(name, patterns: patterns))
                } else {
                    let tool = String(name.dropFirst())
                    guard builtins.contains(tool) else { throw invalid }
                    switch name.first {
                    case "+": add.insert(tool); remove.remove(tool)
                    case "-": remove.insert(tool); add.remove(tool)
                    default: throw invalid
                    }
                }
            }
        }

        func expand(_ pattern: String, patterns: Bool = true) throws -> Set<String> {
            if builtins.contains(pattern) { return [pattern] }
            guard patterns, pattern.contains("*"), pattern.utf8.count <= 64,
                  pattern.allSatisfy({ $0.isLetter || $0 == "_" || $0 == "*" }) else { throw invalid }
            let matches = builtins.filter { fnmatch(pattern, $0, 0) == 0 }
            guard !matches.isEmpty else { throw invalid }
            return matches
        }
    }

    static func match(_ args: ArraySlice<String>, _ env: [String: String]) throws -> Session.Flag? {
        guard env["PI_CODING_AGENT_DIR"] == nil else { throw invalid }
        var selection = Selection(), excluded = Set<String>()
        var supplied = false
        for (i, arg) in args.enumerated() {
            let pair = arg.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let value = pair.count == 2 ? String(pair[1]) : args.dropFirst(i + 1).first ?? ""
            switch pair[0] {
            case "--agent-dir": throw invalid
            case "-e", "--extension": selection.extensionFlag = true
            case "--no-mcp":
                guard pair.count == 1 else { throw invalid }
                selection.noMCP = true
            case "-nt", "--no-tools", "-nbt", "--no-builtin-tools":
                guard pair.count == 1, !supplied else { throw invalid }
                supplied = true
                selection.replace = true
            case "-t", "--tools":
                guard !supplied else { throw invalid }
                supplied = true
                try selection.select(value.components(separatedBy: ","), patterns: true)
            case "-xt", "--exclude-tools":
                for name in value.components(separatedBy: ",") { excluded.formUnion(try selection.expand(name)) }
            default: break // -a and --approve affect project trust only.
            }
        }
        selection.remove.formUnion(excluded)
        return selection == Selection() ? nil : .pi(selection)
    }

    private static func hasExtensions(_ settings: Settings) throws -> Bool {
        for key in ["extensions", "packages"] {
            guard let entries = settings[key] else { continue }
            guard let list = entries as? [Any] else { throw invalid }
            for item in list {
                if let name = item as? String {
                    if name.hasPrefix("+builtin:") || name.hasPrefix("-builtin:") || (key == "extensions" && name.hasPrefix("!")) { continue }
                } else if key != "packages" || (item as? Settings)?["source"] as? String == nil {
                    throw invalid
                }
                return true
            }
        }
        return false
    }

    static func load(_ files: LocalFiles) throws -> PiPolicy {
        files.reading = .pi
        guard files.environment["PI_CODING_AGENT_DIR"] == nil else { throw invalid }
        var policy = PiPolicy()
        policy.project = files.project
        policy.version = files.packageVersion(.pi)
        let user = try files.settings(.pi)
        var layer: Source.Path = .pi
        var names = user["defaultTools"]
        guard let fallback = (user["defaultProjectTrust"] ?? "ask") as? String,
              ["always", "never", "ask"].contains(fallback) else { throw invalid }
        policy.extensions = try hasExtensions(user) || !files.directoryEntries(.piExtensions).isEmpty
        var mcpEnabled = builtinMCP(user) ?? true
        policy.mcp = try files.exists(files.home + "/.pi/agent", "mcp.json")
        if let folder = files.project {
            let trust = try files.settings(.piTrust)
            var trusted = fallback == "always"
            for path in trust.keys.sorted(by: { $0.count > $1.count }) {
                guard let value = trust[path], !(value is NSNull),
                      path == folder || path == "/" || folder.hasPrefix(path + "/") else { continue }
                trusted = try boolean(value)
                break
            }
            let extensions = try !files.directoryEntries(.projectExtensions).isEmpty
            let mcp = try files.exists(folder + "/.pi", "mcp.json")
            if trusted {
                let local = try files.settings(.projectPi)
                if let list = local["defaultTools"] { layer = .projectPi; names = list }
                policy.extensions = try hasExtensions(local) || extensions || policy.extensions
                mcpEnabled = builtinMCP(local, project: true) ?? mcpEnabled
                policy.mcp = mcp || policy.mcp
            } else {
                policy.needsTrust = try extensions || mcp || files.hasFile(.projectPi)
            }
        }
        policy.mcp = policy.mcp && mcpEnabled
        if let names {
            files.reading = layer
            guard let list = names as? [String] else { throw invalid }
            var selection = Selection()
            try selection.select(list, patterns: false)
            policy.tools = selection.apply(policy.tools)
            policy.source = Source(.configuration, layer, field: .tools)
        }
        return policy
    }

    func context(_ session: Session?) -> AgentContext {
        var result = AgentContext(agent: .pi, session: session, project: project)
        let version = session?.packageVersion ?? version
        result.versionLimit = version == nil ? .missingVersion : RuleReview.newer(version, than: RuleReview.pi) ? .version : nil
        var active = tools, origin = source
        var extraTools = extensions || mcp
        if case .pi(let selection) = session?.flag {
            extraTools = extensions || selection.extensionFlag || (mcp && !selection.noMCP)
            active = selection.apply(active)
            if selection.replace || !selection.add.isEmpty || !selection.remove.isEmpty { origin = Source(.session) }
        }
        let commands = active.contains("bash")
        let reads = commands || active.contains("read") || active.contains("grep")
        result.commands(commands, source: origin)
        result.add(.automaticRead, reads, origin)
        result.add(.coversCredentialFile, reads, origin)
        if extraTools {
            for risk in Risk.allCases { result.reviews[risk] = .extensions }
        }
        return result
    }
}

struct GeminiPolicy {
    private static let modes = ["default", "auto_edit", "plan"]
    private var mode = "default"
    private var origin = Source(.defaults, field: .geminiMode)
    private var sandbox: Bool?
    private var environmentOverride: Bool?
    private var sandboxSource = Source(.defaults, field: .geminiSandbox)
    private var allowed: Source?
    private var trustedServers: [String: Source] = [:]
    private var directories: Source?
    private var disableYolo = false
    private var secure = false
    private var folderTrust = true
    private var project: String?
    private var version: String?
    private(set) var needsTrust = false

    struct Options: Hashable {
        var mode: String?
        var sandbox: Bool?
        var environmentOverride: Bool?
        var rules = false
        var directories = false
        var skipTrust = false

        var sandboxOnly: Bool { environmentOverride != nil && self == Options(environmentOverride: environmentOverride) }

        var key: String {
            [mode ?? "default", (environmentOverride ?? sandbox).map(String.init) ?? "inherit", rules ? "rules" : "", directories ? "extra" : ""]
                .joined(separator: "/")
        }
    }

    private static func checkPaths(_ env: [String: String]) throws {
        if env.keys.contains(where: { $0 == "GEMINI_CLI_HOME" || ($0.hasPrefix("GEMINI_CLI_") && $0.hasSuffix("_PATH")) }) {
            throw invalid
        }
    }

    private static func environmentSandbox(_ env: [String: String]) throws -> Bool? {
        guard let value = env["GEMINI_SANDBOX"]?.lowercased().trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else { return nil }
        if value == "0" || value == "1" { return value == "1" }
        return try sandboxEnabled(value)
    }

    private static func sandboxEnabled(_ value: Any) throws -> Bool {
        if let object = value as? Settings {
            guard let enabled = object["enabled"] else { throw invalid }
            return try sandboxEnabled(enabled)
        }
        if let text = value as? String {
            switch text {
            case "docker", "podman", "sandbox-exec", "true": return true
            case "false": return false
            default: throw invalid
            }
        }
        return try boolean(value)
    }

    static func match(_ args: ArraySlice<String>, _ env: [String: String]) throws -> Session.Flag? {
        try checkPaths(env)
        var options = Options()
        func approval(_ mode: String) throws {
            guard modes.contains(mode) || mode == "yolo", options.mode == nil || options.mode == mode else { throw invalid }
            options.mode = mode
        }
        func sandbox(_ enabled: Bool) throws {
            guard options.sandbox == nil || options.sandbox == enabled else { throw invalid }
            options.sandbox = enabled
        }
        for (i, arg) in args.enumerated() {
            let pair = arg.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let value = pair.count == 2 ? String(pair[1]) : args.dropFirst(i + 1).first ?? ""
            if arg.hasPrefix("-"), !arg.hasPrefix("--") {
                // A value-taking option ends a short group. Never parse prompt text as switches.
                let flags = pair[0].dropFirst()
                for index in flags.indices {
                    let last = flags.index(after: index) == flags.endIndex
                    let flag = flags[index]
                    if "pimwero".contains(flag) { break }
                    if last && pair.count == 2 && Bool(value) == nil { throw invalid }
                    switch flag {
                    case "y": if !last || value != "false" { try approval("yolo") }
                    case "s": try sandbox(!last || value != "false")
                    case "d", "l": break
                    default: if flags.contains("y") || flags.contains("s") { throw invalid }
                    }
                }
                continue
            }
            switch pair[0] {
            case "--approval-mode", "--approvalMode": try approval(value)
            case "--yolo":
                guard pair.count == 1 || Bool(value) != nil else { throw invalid }
                if value != "false" { try approval("yolo") }
            case "--sandbox":
                guard pair.count == 1 || Bool(value) != nil else { throw invalid }
                try sandbox(value != "false")
            case "--no-sandbox":
                guard pair.count == 1 else { throw invalid }
                try sandbox(false)
            case "--allowed-tools", "--allowedTools", "--policy", "--admin-policy", "--adminPolicy": options.rules = true
            case "--include-directories", "--includeDirectories": options.directories = true
            case "--skip-trust", "--skipTrust": options.skipTrust = value != "false"
            default: break
            }
        }
        options.environmentOverride = try environmentSandbox(env)
        return options == Options() ? nil : .gemini(options)
    }

    private mutating func apply(_ data: Settings, _ path: Source.Path) throws {
        let kind: Source.Kind = path == .geminiSystem || path == .geminiDefaults ? .managed : .configuration
        func field(_ name: String) throws -> Any? {
            var value: Any = data
            for key in name.components(separatedBy: ".") {
                guard let object = value as? Settings else { throw invalid }
                guard let next = object[key] else { return nil }
                value = next
            }
            return value
        }
        if let value = try field("general.defaultApprovalMode") {
            guard let name = value as? String, Self.modes.contains(name) else { throw invalid }
            mode = name
            origin = Source(kind, path, field: .geminiMode)
        }
        if let value = try field("tools.sandbox") {
            sandbox = try Self.sandboxEnabled(value)
            sandboxSource = Source(kind, path, field: .geminiSandbox)
        }
        if let value = try field("tools.allowed") {
            guard let list = value as? [String] else { throw invalid }
            allowed = list.isEmpty ? nil : Source(kind, path, field: .allowedTools)
        }
        if let value = data["mcpServers"] {
            guard let servers = value as? Settings else { throw invalid }
            for (name, entry) in servers {
                guard let server = entry as? Settings else { throw invalid }
                if let trust = server["trust"] {
                    trustedServers[name] = try boolean(trust) ? Source(kind, path, field: .mcpTrust) : nil
                }
            }
        }
        if let value = try field("context.includeDirectories") {
            guard let list = value as? [String] else { throw invalid }
            if !list.isEmpty { directories = Source(kind, path, field: .includeDirectories) }
        }
        if let value = try field("security.disableYoloMode") { disableYolo = try boolean(value) }
        if let value = try field("admin.secureModeEnabled") { secure = try boolean(value) }
        if let value = try field("security.folderTrust.enabled") { folderTrust = try boolean(value) }
    }

    private func trusted(_ folder: String, _ files: LocalFiles) throws -> Bool {
        if let override = files.environment["GEMINI_CLI_TRUST_WORKSPACE"] {
            guard let value = Bool(override) else { throw invalid }
            return value
        }
        if !folderTrust { return true }
        let trust = try files.settings(.geminiTrust)
        for path in trust.keys.sorted(by: { $0.count > $1.count }) {
            guard let rule = trust[path] as? String,
                  ["TRUST_FOLDER", "TRUST_PARENT", "DO_NOT_TRUST"].contains(rule) else { throw invalid }
            let base = rule == "TRUST_PARENT" ? (path as NSString).deletingLastPathComponent : path
            if folder == base || base == "/" || folder.hasPrefix(base + "/") { return rule != "DO_NOT_TRUST" }
        }
        return false
    }

    static func load(_ files: LocalFiles) throws -> GeminiPolicy {
        files.reading = .gemini
        try checkPaths(files.environment)
        var policy = GeminiPolicy()
        policy.project = files.project
        policy.version = files.packageVersion(.gemini)
        for path in [Source.Path.geminiDefaults, .gemini] {
            try policy.apply(files.settings(path), path)
        }
        let system = try files.settings(.geminiSystem)
        var trusted = true
        if let folder = files.project {
            var base = policy
            try base.apply(system, .geminiSystem)
            trusted = try base.trusted(folder, files)
            if trusted {
                try policy.apply(files.settings(.projectGemini), .projectGemini)
            } else {
                policy.needsTrust = try files.hasFile(.projectGemini)
            }
        }
        files.reading = .geminiSystem
        try policy.apply(system, .geminiSystem)
        policy.environmentOverride = try environmentSandbox(files.environment)
        if trusted {
            if policy.allowed == nil { policy.allowed = policy.trustedServers.values.first }
            if try !files.directoryEntries(.policies).isEmpty { policy.allowed = Source(.configuration, .policies) }
            if try !files.directoryEntries(.adminPolicies).isEmpty { policy.allowed = Source(.managed, .adminPolicies) }
        } else {
            policy.mode = "default"
            policy.origin = Source(.configuration, .geminiTrust)
            policy.allowed = nil
        }
        return policy
    }

    func context(_ session: Session?, inside: Set<Source.Path>) throws -> AgentContext {
        var result = AgentContext(agent: .gemini, session: session, project: project)
        let version = session?.packageVersion ?? version
        result.versionLimit = version == nil ? .missingVersion : RuleReview.newer(version, than: RuleReview.gemini) ? .version : nil
        var options = Options()
        if case .gemini(let flags) = session?.flag { options = flags }
        let effective = options.mode ?? mode
        let yolo = effective == "yolo"
        if yolo && (disableYolo || secure) { throw invalid }
        let rules = options.rules ? Source(.session) : allowed
        let extra = options.directories ? Source(.session) : directories
        let source = options.mode == nil ? origin : Source(.session)
        // Only explicit, unsandboxed YOLO establishes unrestricted command access.
        let override = options.environmentOverride ?? environmentOverride
        let bounded = override ?? options.sandbox ?? sandbox ?? false
        let boundary: Source
        if options.environmentOverride != nil { boundary = Source(.session) }
        else if environmentOverride != nil { boundary = Source(.configuration, field: .geminiSandbox) }
        else { boundary = options.sandbox == nil ? sandboxSource : Source(.session) }
        result.commands(yolo ? true : rules == nil ? false : nil, source: yolo ? source : rules ?? source,
                        sandbox: bounded ? boundary : nil)
        if rules != nil { result.reviews[.administrator] = .rules }
        else if effective == "auto_edit" { result.reviews[.administrator] = .edits }
        if extra != nil { result.reviews[.cloudCredential] = .directories }
        for path in AgentContext.targets {
            let outside: Bool? = inside.contains(path) || (yolo && !bounded) ? true : extra != nil || yolo ? nil : false
            result.add(.automaticRead, true, source, target: path)
            result.add(.coversCredentialFile, outside, extra ?? (yolo && bounded ? boundary : source), target: path)
        }
        return result
    }
}

struct GrokPolicy {
    struct Grant {
        let path: Source.Path
        let mode: String?
        let rules: Bool
        let restrictsRead: Bool
        let valid: Bool

        init(_ path: Source.Path, _ settings: [String: Any]) {
            self.path = path
            let permissions = (settings["permissions"] ?? [:]) as? Settings
            let raw = permissions?["defaultMode"] ?? settings["defaultMode"]
            mode = raw as? String
            rules = (permissions?["allow"] as? [String])?.isEmpty == false
            restrictsRead = ["deny", "ask"].contains { key in
                (permissions?[key] as? [String])?.contains { $0.hasPrefix("Read") } == true
            }
            valid = permissions != nil && (raw == nil || ClaudePolicy.modes.contains(mode ?? "")) &&
                ["allow", "deny", "ask"].allSatisfy { permissions?[$0] == nil || permissions?[$0] is [String] }
        }
    }

    struct Options: Hashable {
        var mode: String?
        var sandbox: Bool?
        var headless = false
        var allow = false
        var restrictsRead = false
        var key: String {
            [mode ?? "inherit", sandbox.map(String.init) ?? "inherit", headless ? "script" : "",
             allow ? "rules" : "", restrictsRead ? "restricted" : ""].joined(separator: "/")
        }
    }

    private static let redirects = ["GROK_HOME", "GROK_CONFIG", "GROK_CONFIG_PATH"]

    private static func mode(_ raw: String) throws -> String {
        switch raw {
        case "always-approve", "bypassPermissions": return "always-approve"
        case "ask", "default": return "ask"
        case "plan", "auto", "dontAsk", "acceptEdits": return raw
        default: throw invalid
        }
    }

    static func match(_ args: ArraySlice<String>, _ env: [String: String]) throws -> Session.Flag? {
        if redirects.contains(where: { env[$0] != nil }) { return .uncertain }
        var options = Options()
        var agent = false, server = false
        var iterator = args.makeIterator()
        while let arg = iterator.next() {
            let parts = arg.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            func value() -> String { parts.count == 2 ? String(parts[1]) : iterator.next() ?? "" }
            switch parts[0] {
            case "--always-approve", "--yolo", "--permission-mode":
                let next = try mode(parts[0] == "--permission-mode" ? value() : "always-approve")
                if let old = options.mode, old != next { return .uncertain }
                options.mode = next
            case "--allow", "--allowedTools", "--allowed-tools": options.allow = true
            case "--deny", "--disallowedTools", "--ask":
                let rule = value().lowercased()
                if rule.contains("read") || rule == "*" { options.restrictsRead = true }
            case "--sandbox": options.sandbox = !["off", "disabled"].contains(value())
            case "-p", "--print": options.headless = true
            case "agent": agent = true; options.headless = true
            case "stdio", "serve", "headless": if agent { server = true }
            default: break
            }
        }
        if server && options.mode != "always-approve" { return .uncertain }
        if options.sandbox == nil { options.sandbox = env["GROK_SANDBOX"].map { $0 != "off" } }
        return options == Options() ? nil : .grok(options)
    }

    private var configured: (String, Source)?
    private var sandbox: Source?
    private var locked = false
    private var imported = false
    private var rules: Source?
    private var restrictsRead = false

    private mutating func apply(_ data: Data, _ path: Source.Path) throws {
        guard let text = String(data: data, encoding: .utf8) else { throw invalid }
        let lock = path == .grokLock || path == .systemGrokLock
        let project = path == .projectGrok
        let kind: Source.Kind = project || path == .grok ? .configuration : .managed
        var names = CodexPolicy.Names(), skip = CodexPolicy.SkippedValue()
        var section: [String] = []
        var explicit: (String, Source)?
        var yolo: Bool?
        var list = ""
        var readRule = false, restrictive = false
        for (index, raw) in text.components(separatedBy: "\n").enumerated() {
            if Task.isCancelled { throw invalid }
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("#") { continue }
            func source(_ field: Source.Field) -> Source { Source(kind, path, line: index + 1, field: field) }
            if !skip.active {
                if line.hasPrefix("[") {
                    let array = line.hasPrefix("[[")
                    var rest = line.dropFirst(array ? 2 : 1)
                    let parts = try CodexPolicy.name(&rest, until: "]")
                    if array && rest.popFirst() != "]" { throw invalid }
                    guard rest.first(where: { !$0.isWhitespace }).map({ $0 == "#" }) ?? true else { throw invalid }
                    section = try names.register(parts, table: true, array: array)
                    if !lock && parts == ["permission", "rules"] && array { rules = source(.grokRules) }
                    continue
                }
                var rest = line[...]
                let parts = try names.register(CodexPolicy.name(&rest, until: "="), in: section)
                let value = rest.prefix { $0 != "#" }.trimmingCharacters(in: .whitespaces)
                guard !value.isEmpty else { throw invalid }
                func bool() throws -> Bool {
                    guard let result = Bool(value) else { throw invalid }
                    return result
                }
                func string() throws -> String {
                    guard value.count > 2, value.first == value.last, value.first == "'" || value.first == "\"" else { throw invalid }
                    return String(value.dropFirst().dropLast())
                }
                list = ""
                if lock {
                    if parts == ["ui", "disable_bypass_permissions_mode"], try bool() { locked = true }
                    if parts == ["ui", "yolo"], try !bool() { locked = true }
                    if parts == ["ui"] { throw invalid }
                } else if parts.count == 2 && parts[0] == "permission" && ["allow", "rules", "ask", "deny"].contains(parts[1]) {
                    guard value.hasPrefix("[") else { throw invalid }
                    list = parts[1]
                    readRule = false
                    restrictive = list == "ask" || list == "deny"
                    skip.commandList = true
                    skip.hasCommands = false
                } else if parts == ["permission"] {
                    throw invalid
                } else if !project {
                    switch parts {
                    case ["ui", "permission_mode"], ["ui", "approval_mode"]:
                        let next = try Self.mode(string())
                        if let explicit, explicit.0 != next { throw invalid }
                        explicit = (next, source(parts[1] == "permission_mode" ? .grokMode : .grokApproval))
                    case ["ui", "yolo"]: yolo = try bool()
                    case ["claude_compat", "imported"]: imported = try bool()
                    case ["sandbox", "profile"]: sandbox = try string() == "off" ? nil : source(.grokSandbox)
                    case ["ui"], ["sandbox"], ["claude_compat"]: throw invalid
                    default: break
                    }
                }
                try skip.consume(rest)
            } else {
                try skip.consume(raw[...])
            }
            if !list.isEmpty && skip.hasCommands {
                if list == "allow" || list == "rules" { rules = source(.grokRules) }
                if !project && list != "allow" {
                    let lower = line.lowercased()
                    if lower.contains("read") { readRule = true }
                    if lower.contains("deny") || lower.contains("ask") { restrictive = true }
                    if restrictive && readRule { restrictsRead = true }
                }
            }
        }
        guard !skip.active else { throw invalid }
        if let explicit {
            if let yolo, yolo != (explicit.0 == "always-approve") { throw invalid }
            configured = explicit
        } else if let yolo {
            configured = (yolo ? "always-approve" : "ask", Source(kind, path, field: .yolo))
        }
    }

    static func load(_ files: LocalFiles, _ session: Session?) throws -> AgentContext {
        if session == nil && redirects.contains(where: { files.environment[$0] != nil }) { throw invalid }
        var policy = GrokPolicy()
        for path in [Source.Path.systemGrok, .grokManaged, .grok, .systemGrokLock, .grokLock] {
            if let data = try files.read(path) { try policy.apply(data, path) }
        }
        if let folder = files.project {
            if let data = try files.read(.projectGrok) { try policy.apply(data, .projectGrok) }
            // Only inspect directory entries for the selected project. Never open session files.
            for chars in [CharacterSet.alphanumerics, .alphanumerics.union(CharacterSet(charactersIn: "-._~"))] {
                guard let name = folder.addingPercentEncoding(withAllowedCharacters: chars) else { throw invalid }
                let directory = files.resolve(.grokGrants) + "/" + name
                if try !files.directoryEntries(.grokGrants, at: directory).isEmpty {
                    policy.rules = Source(.configuration, .grokGrants)
                    break
                }
            }
        }

        if files.claudeGrants == nil { _ = try? ClaudePolicy.load(files) }
        guard var grants = files.claudeGrants else { throw invalid }
        if !policy.imported { grants.append(Grant(.claudeLocal, try files.settings(.claudeLocal))) }
        var options = Options()
        if case .grok(let flags) = session?.flag { options = flags }
        if options.allow { policy.rules = Source(.session) }
        if let enabled = options.sandbox { policy.sandbox = enabled ? Source(.session) : nil }
        else if session == nil, let value = files.environment["GROK_SANDBOX"] {
            policy.sandbox = value == "off" ? nil : Source(.configuration, field: .grokSandbox)
        }
        if let mode = options.mode { policy.configured = (mode, Source(.session)) }

        var inherited: Source?
        for grant in grants {
            let project = grant.path == .projectClaude || grant.path == .projectLocal
            let managed = !project && grant.path != .claude && grant.path != .claudeLocal
            if policy.imported && !managed { continue }
            guard grant.valid else { files.reading = grant.path; throw invalid }
            let kind: Source.Kind = managed ? .managed : .configuration
            let bypass = grant.mode == "bypassPermissions"
            if !project && bypass { inherited = Source(kind, grant.path, field: .mode) }
            if grant.rules || bypass || (!project && grant.mode != nil && policy.configured == nil) {
                policy.rules = Source(kind, grant.path, field: grant.rules ? .rules : .mode)
            }
            if !project && grant.restrictsRead { policy.restrictsRead = true }
        }
        if let inherited, policy.configured == nil && !options.headless {
            policy.configured = ("always-approve", inherited)
        }
        let (mode, source) = policy.configured ?? (options.headless ? "ask" : "auto", Source(.defaults, field: .grokMode))
        let bypass = mode == "always-approve"
        let version = files.grokVersion()
        var result = AgentContext(agent: .grok, session: session, project: files.project)
        result.versionLimit = version == nil ? .missingVersion : RuleReview.newer(version, than: RuleReview.grok) ? .version : nil
        if bypass && policy.locked {
            result.commands(nil, source: source)
            result.unverified = Set(Risk.allCases)
            return result
        }
        var grantsUnavailable = false
        if files.project == nil && !bypass {
            do {
                for directory in try files.directoryEntries(.grokGrants) {
                    if try !files.directoryEntries(.grokGrants, at: directory).isEmpty {
                        policy.rules = Source(.configuration, .grokGrants)
                        break
                    }
                }
            } catch { grantsUnavailable = true }
        }
        let interactiveAsk = mode == "ask" && !options.headless && (source.field == .grokMode || source.kind == .session)
        let asks = interactiveAsk && policy.rules == nil && !grantsUnavailable
        result.commands(bypass ? true : asks ? false : nil, source: bypass ? source : policy.rules ?? source,
                        sandbox: policy.sandbox, classifier: mode == "auto")
        if bypass && policy.sandbox != nil {
            result.unverified = Set(Risk.allCases)
        } else if !bypass && !asks {
            if grantsUnavailable { result.unverified.insert(.administrator) }
            else if policy.rules != nil { result.reviews[.administrator] = .rules }
            else if mode == "auto" { result.reviews[.administrator] = .classifier }
            else if mode == "acceptEdits" { result.reviews[.administrator] = .edits }
            else { result.unverified.insert(.administrator) }
            if mode != "auto" { result.unverified.formUnion([.sshLogin, .freshPackage]) }
        }
        if policy.restrictsRead || options.restrictsRead || policy.sandbox != nil {
            result.unverified.insert(.cloudCredential)
        } else {
            result.add(.automaticRead, true, source)
            result.add(.coversCredentialFile, true, source)
            if !bypass && !interactiveAsk && !(mode == "auto" && !options.headless) {
                result.reviews[.cloudCredential] = .provisionalRead
            }
        }
        return result
    }
}

struct AgyPolicy {
    struct Options: Hashable {
        var mode: String?
        var skip = false
        var directories = false
        var key: String {
            [mode ?? "inherit", skip ? "skip" : "", directories ? "extra" : ""].joined(separator: "/")
        }
    }

    static func match(_ args: ArraySlice<String>) throws -> Session.Flag? {
        var options = Options()
        var iterator = args.makeIterator()
        while let arg = iterator.next() {
            let parts = arg.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            switch parts[0] {
            case "--settings", "--remote-agent", "--server": return .uncertain
            case "--dangerously-skip-permissions": options.skip = true
            case "--add-dir": options.directories = true
            case "--mode":
                let value = parts.count == 2 ? String(parts[1]) : iterator.next()
                guard let value, ["default", "plan", "auto", "accept-edits"].contains(value),
                      options.mode == nil || options.mode == value else { return .uncertain }
                options.mode = value
            default: break
            }
        }
        return options == Options() ? nil : .agy(options)
    }

    static func load(_ files: LocalFiles, _ session: Session?) throws -> AgentContext {
        let settings = try files.settings(.agy)
        var flags = Options()
        if case .agy(let options) = session?.flag { flags = options }
        guard let permission = (settings["toolPermission"] ?? "request-review") as? String,
              ["always-proceed", "strict", "proceed-in-sandbox", "request-review"].contains(permission),
              let stored = (settings["agentMode"] ?? "auto") as? String,
              ["", "plan", "accept-edits", "auto"].contains(stored),
              let permissions = (settings["permissions"] ?? [:]) as? Settings,
              let allow = (permissions["allow"] ?? []) as? [String] else { throw invalid }
        let extra = try settings["allowNonWorkspaceAccess"].map(boolean) ?? false
        let mode = flags.mode ?? stored
        var result = AgentContext(agent: .agy, session: session, project: files.project)
        result.versionLimit = .missingVersion
        let source = flags.skip ? Source(.session) : Source(.configuration, .agy, field: .toolPermission)
        // Confirmed for an empty mode only. Reading outside the project wasn't tested.
        let asks = mode.isEmpty && allow.isEmpty && ["strict", "request-review"].contains(permission)
        if flags.skip || permission == "always-proceed" {
            result.commands(true, source: source)
            result.add(.automaticRead, true, source)
            result.add(.coversCredentialFile, true, source)
        } else if permission == "strict" || permission == "proceed-in-sandbox" {
            let sandboxed = permission == "proceed-in-sandbox"
            result.commands(sandboxed ? true : asks ? false : nil, source: source, sandbox: sandboxed ? source : nil)
            result.unverified = asks ? [.cloudCredential] : Set(Risk.allCases)
        } else {
            let origin = flags.mode != nil ? Source(.session) : settings["agentMode"] == nil
                ? Source(.defaults, field: .agentMode) : Source(.configuration, .agy, field: .agentMode)
            result.commands(asks ? false : nil, source: allow.isEmpty ? origin : Source(.configuration, .agy, field: .rules),
                            classifier: mode == "auto")
            if !allow.isEmpty { result.reviews[.administrator] = .rules }
            else if mode == "auto" { result.reviews[.administrator] = .classifier }
            else if mode == "accept-edits" { result.reviews[.administrator] = .edits }
            else if !asks { result.unverified.insert(.administrator) }
            if mode != "auto" && !asks { result.unverified.formUnion([.sshLogin, .freshPackage]) }
            if extra || flags.directories {
                let explicitAuto = mode == "auto" && origin.kind != .defaults
                if explicitAuto { result.add(.automaticRead, true, origin) }
                result.add(.coversCredentialFile, explicitAuto ? true : nil,
                           flags.directories ? Source(.session) : Source(.configuration, .agy, field: .outside))
                result.reviews[.cloudCredential] = .directories
            } else if mode == "auto" {
                result.add(.automaticRead, true, origin)
                result.add(.coversCredentialFile, true, origin)
                if origin.kind == .defaults { result.reviews[.cloudCredential] = .provisionalRead }
            } else { result.unverified.insert(.cloudCredential) }
        }
        return result
    }
}
