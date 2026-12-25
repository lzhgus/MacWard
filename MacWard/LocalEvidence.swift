import Foundation
import CryptoKit

extension Scope {
    static func project(at url: URL) -> Scope {
        let resolved = url.standardizedFileURL.resolvingSymlinksInPath()
        let sensitive = try? resolved.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
        let path = resolved.path.precomposedStringWithCanonicalMapping
        return .project(sensitive?.volumeSupportsCaseSensitiveNames == false ? path.lowercased() : path)
    }
}

// Only fixed local locations. No component is followed through a symlink.
final class LocalFiles {
    enum Failure: Error { case blocked, changed, invalid, symlink }
    static let limit = 1_048_576
    let home: String
    let isolated: Bool
    let project: String?
    let environment: [String: String]
    var knownVersions = Set<String>()
    var npmSupported = false
    var pnpmSupported = false

    static func current() -> LocalFiles {
        #if DEBUG
        if let path = ProcessInfo.processInfo.environment["MACWARD_TEST_HOME"] {
            // Never fall back to the actual home on an invalid override.
            let root = path.hasPrefix("/tmp/") || path.hasPrefix("/var/folders/") ? "/private" + path : path
            let safe = root.hasPrefix("/private/tmp/") || root.hasPrefix("/private/var/folders/")
            return LocalFiles(home: safe && !root.contains("..") ? normalized(root) : "/../invalid", isolated: true)
        }
        #endif
        return LocalFiles()
    }
    private let mounts: [String]
    private var versions: [String: Version] = [:]
    private var changed = false
    fileprivate(set) var sessionsChecked = false
    var reading: Source.Path?
    var claudeGrants: [GrokPolicy.Grant]?

    func read(_ source: Source.Path, at path: String? = nil) throws -> Data? {
        reading = source
        return try data(path ?? resolve(source))
    }

    func present(_ source: Source.Path) -> Bool? {
        versions[resolve(source)].map { $0 != Version(stat()) }
    }

    func remember(_ path: String, _ info: stat) {
        let version = Version(info)
        if let old = versions[path], old != version { changed = true }
        versions[path] = version
    }

    init(home: String = NSHomeDirectory(), isolated: Bool = false, project: String? = nil,
         environment: [String: String]? = nil) {
        self.environment = environment ?? (isolated ? [:] : Agent.settingsEnvironment())
        self.project = project
        self.isolated = isolated
        self.home = home
        var list: UnsafeMutablePointer<statfs>?
        let count = getmntinfo_r_np(&list, MNT_NOWAIT)
        guard let list, count > 0 else { mounts = ["/"]; return }
        defer { free(list) }
        mounts = UnsafeBufferPointer(start: list, count: Int(count)).compactMap { entry in
            var name = entry.f_mntonname
            let path = withUnsafeBytes(of: &name) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            return path == "/" && entry.f_flags & UInt32(MNT_LOCAL) != 0 ? nil : path
        }
    }

    private struct Version: Equatable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let seconds: Int
        let nanos: Int

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            seconds = info.st_ctimespec.tv_sec
            nanos = info.st_ctimespec.tv_nsec
        }
    }

    func resolve(_ path: Source.Path) -> String {
        let raw = path.rawValue
        if let project, [.projectClaude, .projectLocal, .projectCodex, .projectRC, .workspace,
                         .projectPi, .projectExtensions, .projectGemini, .projectGrok].contains(path) {
            return project + "/" + raw
        }
        if raw.hasPrefix("~/") { return home + raw.dropFirst() }
        if isolated && raw.hasPrefix("/") { return home + raw }
        if raw.hasPrefix("/etc/") { return "/private" + raw }
        return raw
    }

    func allowed(_ path: String) -> Bool {
        if isolated && path != home && !path.hasPrefix(home + "/") { return false }
        let lower = path.lowercased()
        let parts = lower.split(separator: "/")
        let selected = project.map { path == $0 || path.hasPrefix($0 + "/") } ?? false
        guard path.hasPrefix("/"), !path.utf8.contains(0), !parts.contains(".."),
              selected || !parts.contains(where: { ["desktop", "documents", "downloads"].contains($0) }),
              !parts.contains(where: { ["mobile documents",
                                        "cloudstorage", "icloud drive", "volumes", "network"].contains($0) }),
              !mounts.contains(where: { $0 == "/" || lower == $0.lowercased() || lower.hasPrefix($0.lowercased() + "/") })
        else { return false }
        return true
    }

    private func readLimit(_ path: String) -> Int {
        path == home + "/.claude.json" ? 16 * Self.limit : Self.limit
    }

    func descriptor(_ path: String, directory: Bool) throws -> Int32? {
        guard allowed(path), !Task.isCancelled else { throw Failure.blocked }
        let flags = O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK | (directory ? O_DIRECTORY : 0)
        let fd = open(path, O_RDONLY | flags)
        if fd < 0 {
            if errno == ELOOP { throw Failure.symlink }
            guard errno == ENOENT else { throw Failure.blocked }
            return nil
        }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == (directory ? S_IFDIR : S_IFREG),
              directory || (info.st_size >= 0 && info.st_size <= readLimit(path)) else {
            close(fd)
            throw Failure.blocked
        }
        return fd
    }

    func data(_ path: String) throws -> Data? {
        guard let fd = try descriptor(path, directory: false) else {
            remember(path, stat())
            return nil
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_size <= readLimit(path) else { throw Failure.blocked }
        remember(path, info)
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        do {
            let bytes = try handle.read(upToCount: Int(info.st_size)) ?? Data()
            guard bytes.count == info.st_size else { throw Failure.changed }
            return bytes
        } catch { throw Failure.changed }
    }

    func directoryEntries(_ source: Source.Path, at directory: String? = nil) throws -> [String] {
        reading = source
        let path = directory ?? resolve(source)
        guard let fd = try descriptor(path, directory: true) else {
            remember(path, stat())
            return []
        }
        guard let dir = fdopendir(fd) else { close(fd); throw Failure.blocked }
        defer { closedir(dir) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw Failure.blocked }
        remember(path, info)
        var paths: [String] = []
        let grokRoot = source == .grokGrants && directory == nil
        // Grok keeps one session directory per workspace, so 64 is too few for its root.
        let limit = grokRoot ? 4096 : 64
        errno = 0
        while let entry = readdir(dir) {
            let name = withUnsafeBytes(of: entry.pointee.d_name) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            if name == "." || name == ".." { continue }
            if grokRoot {
                guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw Failure.blocked }
                if info.st_mode & S_IFMT == S_IFLNK { throw Failure.symlink }
                if info.st_mode & S_IFMT == S_IFDIR { paths.append(path + "/" + name) }
            } else if source != .claudeFragments {
                if source == .grokGrants && !(name.hasPrefix("permission") && name.hasSuffix(".toml")) { continue }
                if source == .policies && !name.hasSuffix(".toml") { continue }
                // For policies and extensions we only need to know whether a matching entry exists.
                return [path + "/" + name]
            } else if name.hasSuffix(".json") && !name.hasPrefix(".") {
                paths.append(path + "/" + name)
            }
            if paths.count > limit || Task.isCancelled { throw Failure.blocked }
            errno = 0
        }
        guard errno == 0 else { throw Failure.blocked }
        return paths.sorted()
    }

    func unchanged() -> Bool {
        let directories = [Source.Path.claudeFragments, .ssh, .piExtensions, .projectExtensions, .policies, .adminPolicies, .grokGrants].map(resolve)
        return !changed && versions.allSatisfy { path, version in
            do {
                guard let fd = try descriptor(path, directory: directories.contains(path) || path.hasPrefix(resolve(.grokGrants) + "/")) else {
                    return version == Version(stat())
                }
                defer { close(fd) }
                var info = stat()
                return fstat(fd, &info) == 0 && Version(info) == version
            } catch { return false }
        }
    }

    private func binaries(_ name: String) -> [String] {
        let root = isolated ? home : ""
        return [home + "/.local/bin/", root + "/opt/homebrew/bin/", root + "/usr/local/bin/", home + "/.npm-global/bin/"]
            .map { $0 + name }
    }

    private func entries(_ agent: Agent) -> [String] {
        let root = isolated ? home : ""
        if agent == .grok { return [home + "/.grok/bin/grok"] }
        if agent == .agy { return [home + "/.local/bin/agy"] }
        var paths = binaries(agent.command)
        if agent == .codex { paths.append(root + "/Applications/Codex.app/Contents/Resources/codex") }
        return paths
    }

    // Lexical only. Never traverse an arbitrary directory supplied by a policy or a link.
    static func normalized(_ path: String) -> String {
        var parts: [Substring] = []
        for part in path.split(separator: "/") where part != "." {
            if part == ".." { _ = parts.popLast() } else { parts.append(part) }
        }
        return "/" + parts.joined(separator: "/")
    }

    func linkTarget(_ path: String, raw: Bool = false) -> String? {
        guard allowed(path) else { return nil }
        let url = URL(fileURLWithPath: path, isDirectory: false)
        let bin = url.deletingLastPathComponent().path
        let fd = open(bin, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var bytes = [UInt8](repeating: 0, count: Int(PATH_MAX))
        let n = readlinkat(fd, url.lastPathComponent, &bytes, bytes.count)
        guard n > 0, n < bytes.count else { return nil }
        let target = String(decoding: bytes.prefix(n), as: UTF8.self)
        if raw { return target }
        return Self.normalized(target.hasPrefix("/") ? target : bin + "/" + target)
    }

    private func linkChain(_ entry: String) -> [String] {
        var paths = [entry]
        for _ in 0..<8 {
            guard let target = linkTarget(paths.last!), allowed(target), !paths.contains(target) else { break }
            paths.append(target)
        }
        return paths
    }

    func executablePaths() -> [String: Agent] {
        var paths: [String: Agent] = [:]
        for agent in Agent.allCases {
            for entry in entries(agent) {
                for path in linkChain(entry) { paths[path] = agent }
            }
        }
        return paths
    }

    func claudeVersion() -> String? {
        for path in entries(.claude) {
            guard let raw = linkTarget(path, raw: true) else { continue }
            let bin = URL(fileURLWithPath: path, isDirectory: false).deletingLastPathComponent()
            if raw.contains("Caskroom/") {
                // Require a matching Homebrew prefix before any path normalization.
                let root = bin.deletingLastPathComponent().path
                let prefix = isolated ? String(root.dropFirst(home.count)) : root
                guard ["/opt/homebrew", "/usr/local"].contains(prefix),
                      let base = ["..", prefix, root].first(where: { raw.hasPrefix($0 + "/Caskroom/") }) else { continue }
                let parts = raw.dropFirst(base.count + "/Caskroom/".count).split(separator: "/", omittingEmptySubsequences: false)
                guard parts.count == 3, ["claude-code", "claude-code@latest"].contains(parts[0]),
                      !["", ".", ".."].contains(parts[1]), parts[2] == "claude" else { continue }
                return String(parts[1])
            }
            let target = Self.normalized(raw.hasPrefix("/") ? raw : bin.path + "/" + raw)
            let parts = target.split(separator: "/")
            if parts.count >= 2, parts[parts.count - 2] == "versions" {
                return String(parts.last!)
            }
            let package = bin.deletingLastPathComponent().path + "/lib/node_modules/@anthropic-ai/claude-code"
            if target == package + "/cli.js",
               let bytes = try? data(package + "/package.json"),
               let info = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any] {
                return info["version"] as? String
            }
        }
        return nil
    }

    private func packages(_ agent: Agent) -> [(path: String, name: String)] {
        var matches: [(String, String)] = []
        for entry in entries(agent) {
            guard let target = linkChain(entry).last, target != entry else { continue }
            for name in agent.packages {
                if let end = target.range(of: "/node_modules/" + name + "/")?.upperBound {
                    matches.append((String(target[..<end]), name))
                }
            }
        }
        return matches
    }

    func packageVersion(_ agent: Agent, script: String? = nil) -> String? {
        let candidates: [(path: String, name: String)]
        if let script {
            guard allowed(script) else { return nil }
            var path = script
            if (script as NSString).lastPathComponent == agent.command {
                guard let target = linkChain(script).last, linkTarget(target) == nil else { return nil }
                path = target
            }
            candidates = agent.packages.compactMap { name in
                guard let end = path.range(of: "/" + name + "/")?.upperBound else { return nil }
                return (String(path[..<end]), name)
            }
        } else {
            candidates = packages(agent)
        }
        for package in candidates {
            guard let bytes = try? data(package.path + "package.json"),
                  let info = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
                  info["name"] as? String == package.name else { continue }
            guard let version = info["version"] as? String, RuleReview.parts(version) != nil else { return nil }
            return version
        }
        return nil
    }

    private func mode(_ path: String) -> mode_t? {
        guard allowed(path) else { return nil }
        let url = URL(fileURLWithPath: path, isDirectory: false)
        let fd = open(url.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        return fstatat(fd, url.lastPathComponent, &info, AT_SYMLINK_NOFOLLOW) == 0 ? info.st_mode : nil
    }

    private var grokBinary: String? {
        guard let target = linkTarget(home + "/.grok/bin/grok", raw: true) else { return nil }
        for prefix in ["../downloads/", home + "/.grok/downloads/"] where target.hasPrefix(prefix) {
            let name = String(target.dropFirst(prefix.count))
            if name.wholeMatch(of: #/grok-([0-9]+\.[0-9]+\.[0-9]+-[a-zA-Z0-9_-]+|macos-(aarch64|x86_64))/#) != nil { return name }
        }
        return nil
    }

    func grokVersion() -> String? {
        guard let name = grokBinary else { return nil }
        if let match = name.firstMatch(of: #/grok-([0-9]+\.[0-9]+\.[0-9]+)-/#) { return String(match.1) }
        guard let data = try? data(home + "/.grok/version.json"),
              let json = try? ConfigEdit.jsonSettings(data) else { return nil }
        return json["version"] as? String
    }

    private static let unchecked: [(String, [String])] = [
        ("Antigravity App", ["/Applications/Antigravity.app"]),
        (Agent.agy.rawValue, [Source.Path.agy.rawValue]),
        ("Grok Build", ["~/.grok"]),
        ("OpenCode", ["opencode", "~/.opencode/bin/opencode", "~/.config/opencode/opencode.json", "~/.config/opencode/opencode.jsonc"]),
        ("Copilot CLI", ["copilot", "~/.copilot/settings.json"]),
        ("Kimi Code", ["kimi", "~/.kimi-code/bin/kimi", "~/.kimi-code/config.toml"]),
        ("Cursor", ["/Applications/Cursor.app"]),
        ("Zed", ["/Applications/Zed.app", "~/.config/zed/settings.json"]),
        ("Cline", ["cline", "~/.cline/data/globalState.json"])
    ]

    var uncheckedTools: [String] {
        Self.unchecked.compactMap { name, paths in
            if name == Agent.grok.rawValue && installed(.grok) { return nil }
            if name == Agent.agy.rawValue && installed(.agy) { return nil }
            return paths.contains { path in
                if !path.contains("/") { return binaries(path).contains(where: executable) }
                let full = path.hasPrefix("~") ? home + path.dropFirst() : (isolated ? home : "") + path
                return mode(full) != nil
            } ? name : nil
        }
    }

    func installed(_ agent: Agent) -> Bool {
        if agent == .grok { return grokBinary != nil }
        if agent == .agy { return mode(home + "/.local/bin/agy") != nil }
        // Antigravity uses the same parent directory as Gemini CLI.
        let directory = (resolve(agent.settings) as NSString).deletingLastPathComponent
        if agent == .gemini && (mode(resolve(.gemini)) != nil || mode(resolve(.policies)) != nil) { return true }
        if let type = mode(directory), [S_IFDIR, S_IFLNK].contains(type & S_IFMT) {
            if agent != .gemini || entries(agent).contains(where: executable) { return true }
        }
        if agent == .pi || agent == .gemini { return !packages(agent).isEmpty }
        return entries(agent).contains(where: executable)
    }

    private func executable(_ path: String) -> Bool {
        guard let mode = mode(path) else { return false }
        return mode & S_IFMT == S_IFLNK || (mode & S_IFMT == S_IFREG && mode & 0o111 != 0)
    }
}

enum Credentials {
    static func read(_ path: Source.Path, files: LocalFiles) -> [Evidence] {
        let kind: Source.Kind = path == .aws ? .aws : .gcloud
        func fact(_ status: SourceStatus, _ field: Source.Field? = nil, _ line: Int? = nil) -> Evidence {
            Evidence(.plaintextCloudSecret, .user, status, source: Source(kind, path, line: line, field: field),
                     target: path.rawValue)
        }
        do {
            guard let data = try files.data(files.resolve(path)) else { return [fact(.observed(false))] }
            guard let text = String(data: data, encoding: .utf8) else { return [fact(.unsupported)] }
            let lines = text.components(separatedBy: "\n")
            var matches: [Evidence] = []
            if path == .aws {
                for (index, line) in lines.enumerated() {
                    if Task.isCancelled { return [fact(.unreadable)] }
                    let pair = line.split(maxSplits: 1, omittingEmptySubsequences: false) { $0 == "=" || $0 == ":" }
                    guard pair.count == 2, let field = Source.Field(rawValue: pair[0].trimmingCharacters(in: .whitespaces).lowercased()),
                          field == .accessKey || field == .token else { continue }
                    let value = pair[1].trimmingCharacters(in: .whitespacesAndNewlines)
                    if literal(value, field) { matches.append(fact(.observed(true), field, index + 1)) }
                }
            } else {
                guard var object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    return [fact(.unsupported)]
                }
                var depth = 0
                while true {
                    for field in [Source.Field.refresh, .privateKey, .clientSecret] {
                        guard let raw = object[field.rawValue] else { continue }
                        guard let value = raw as? String else { return [fact(.unsupported)] }
                        guard literal(value, field) else { continue }
                        let keys = lines.indices.filter { lines[$0].contains("\"" + field.rawValue + "\"") }
                        let index = keys.count == 1 ? keys.first : keys.first { lines[$0].contains(value) }
                        matches.append(fact(.observed(true), field, index.map { $0 + 1 }))
                    }
                    guard let next = object["source_credentials"] else { break }
                    guard depth < 8, let nested = next as? [String: Any] else { return [fact(.unsupported)] }
                    object = nested
                    depth += 1
                }
            }
            return matches.isEmpty ? [fact(.observed(false))] : matches
        } catch is LocalFiles.Failure { return [fact(.unreadable)] }
        catch { return [fact(.unsupported)] }
    }

    private static func literal(_ value: String, _ field: Source.Field) -> Bool {
        let lower = value.lowercased()
        guard value.utf8.count >= 20, Set(value.prefix(64)).count >= 8,
              !["$", "{", "}", "<", ">", "%", "example", "placeholder", "replace", "redacted", "your_", "xxxx", "dummy"]
                .contains(where: lower.contains) else { return false }
        switch field {
        case .accessKey: return value.wholeMatch(of: #/[A-Za-z0-9+/]{40}/#) != nil
        case .privateKey:
            return value.hasPrefix("-----BEGIN PRIVATE KEY-----") && value.contains("-----END PRIVATE KEY-----") &&
                value.split(separator: "\n").dropFirst().dropLast().joined().count >= 128
        case .token, .refresh, .clientSecret:
            return value.wholeMatch(of: #/[a-zA-Z0-9_+.=/~-]+/#) != nil
        default: return false
        }
    }
}

func canRunCommands(_ command: Substring, arguments: Substring = "", allowWildcard: Bool = false) -> Bool {
    let packages: [Substring: [Substring]] = ["npm": ["exec", "x"], "pnpm": ["dlx", "exec"], "yarn": ["dlx"]]
    let runners: [Substring: [Substring]] = ["devbox": ["run"], "direnv": ["exec"], "mise": ["exec", "x"]]
    if let subcommands = packages[command] ?? runners[command] {
        let words = arguments.split(whereSeparator: { $0.isWhitespace || $0 == ":" })
        // In sudoers a bare executable permits any arguments. A fixed inner command is restricted.
        if words.isEmpty { return !allowWildcard && arguments.isEmpty }
        if words == ["*"] { return true }
        guard subcommands.contains(words[0]), words.last == "*" else { return false }
        let prefix = words.dropFirst().dropLast()
        if packages[command] != nil { return prefix.isEmpty || prefix == ["--"] }
        if command == "direnv" { return prefix.count <= 1 }
        if command == "mise", let separator = prefix.firstIndex(of: "--") {
            return separator == prefix.index(before: prefix.endIndex)
        }
        return prefix.dropLast().allSatisfy { $0.hasPrefix("-") && $0 != "--" }
            && (prefix.last?.hasPrefix("-") ?? true)
    }
    if !allowWildcard && !arguments.isEmpty && arguments.trimmingCharacters(in: .whitespaces) != "*" { return false }
    let names = ["sudo", "su", "bash", "sh", "zsh", "dash", "ksh", "fish", "python", "node", "env", "xargs",
                 "perl", "ruby", "osascript", "lua", "eval", "exec", "npx", "bun", "deno", "php", "find", "awk",
                 "uvx", "bunx", "script", "tmux"]
    let prefix = allowWildcard ? command.prefix { $0 != "*" } : command
    if prefix.wholeMatch(of: #/python[0-9.]*/#) != nil { return true }
    if prefix != command { return names.contains { $0.hasPrefix(prefix) } || runners.keys.contains { $0.hasPrefix(prefix) } }
    return names.contains(String(command))
}

enum SudoRule {
    static func parse(exit: Int32, output: String) -> SourceStatus {
        guard exit == 0 else { return .unreadable }
        var listed = false, restricted = false, broad = false
        for raw in output.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("("), let end = line.firstIndex(of: ")") else { continue }
            let users = line.dropFirst().prefix { $0 != ":" && $0 != ")" }
                .split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            let root = users.contains("ALL") || users.contains("root") || users.contains("#0")
            let tail = line[line.index(after: end)...].trimmingCharacters(in: .whitespaces)
            guard !tail.isEmpty else { continue }
            listed = true
            if line.contains("!") || tail.contains("\\,") { return .limitedRule }
            var free = false
            for entry in tail.split(separator: ",") {
                let command = entry.trimmingCharacters(in: .whitespaces)
                if command.contains("NOPASSWD:") && !command.hasPrefix("NOPASSWD:") { return .limitedRule }
                if command.hasPrefix("NOPASSWD:") { free = true }
                if command.hasPrefix("PASSWD:") { free = false }
                guard free else { continue }
                let path = command.hasPrefix("NOPASSWD:") ? String(command.dropFirst(9)).trimmingCharacters(in: .whitespaces) : command
                let executable = path.wholeMatch(of: #//(?:bin|usr/bin|usr/local/bin|opt/homebrew/bin)/([^/\s]+)(\s.*)?/#)
                if root && (path == "ALL" || executable.map({ canRunCommands($0.1, arguments: $0.2 ?? "") }) == true) {
                    broad = true
                } else { restricted = true }
            }
        }
        if broad { return .observed(true) }
        if restricted { return .limitedRule }
        return listed ? .observed(false) : .unsupported
    }

    static func read() async -> SourceStatus {
        guard let result = await runCheckCommand("/usr/bin/sudo", ["-k", "-n", "-l"], timeout: 2,
                                                 includeErrors: false) else { return .unreadable }
        return parse(exit: result.exit, output: result.output)
    }
}

enum Agent: String, CaseIterable {
    case claude = "Claude Code", codex = "Codex", pi = "Pi", gemini = "Gemini CLI"
    case grok = "Grok Build", agy = "Antigravity CLI"

    var command: String {
        switch self {
        case .claude: "claude"
        case .codex: "codex"
        case .pi: "pi"
        case .gemini: "gemini"
        case .grok: "grok"
        case .agy: "agy"
        }
    }

    var settings: Source.Path {
        switch self {
        case .claude: .claude
        case .codex: .codex
        case .pi: .pi
        case .gemini: .gemini
        case .grok: .grok
        case .agy: .agy
        }
    }

    var packages: [String] {
        switch self {
        case .pi: ["@earendil-works/pi-coding-agent", "@mariozechner/pi-coding-agent"]
        case .gemini: ["@google/gemini-cli"]
        default: []
        }
    }

    static let environmentKeys = ["PI_CODING_AGENT_DIR", "GEMINI_CLI_HOME", "GEMINI_CLI_SYSTEM_SETTINGS_PATH",
                                  "GEMINI_CLI_SYSTEM_DEFAULTS_PATH", "GEMINI_CLI_TRUSTED_FOLDERS_PATH",
                                  "GEMINI_SANDBOX", "GEMINI_CLI_TRUST_WORKSPACE",
                                  "GROK_HOME", "GROK_CONFIG", "GROK_CONFIG_PATH", "GROK_SANDBOX"]

    static func settingsEnvironment() -> [String: String] {
        var result: [String: String] = [:]
        for key in environmentKeys {
            if let value = getenv(key) { result[key] = key == "GROK_CONFIG" ? "" : String(cString: value) }
        }
        return result
    }
}

struct Session: Hashable {
    enum Flag: Hashable {
        case bypass, auto, uncertain
        case pi(PiPolicy.Selection), gemini(GeminiPolicy.Options)
        case grok(GrokPolicy.Options), agy(AgyPolicy.Options)
        case claudeMode(String?)
        case codex(sandbox: String?, approval: String?, reviewer: String?)

        var key: String {
            switch self {
            case .pi(let tools): return tools.key
            case .gemini(let options): return options.key
            case .grok(let options): return options.key
            case .agy(let options): return options.key
            case .bypass: return "bypass"
            case .auto: return "auto"
            case .claudeMode(let mode): return mode ?? ""
            case .uncertain: return "uncertain"
            case .codex(let sandbox, let approval, let reviewer):
                return [sandbox, approval, reviewer].compactMap { $0 }.joined(separator: " / ")
            }
        }
    }
    let agent: Agent
    let flag: Flag
    var direct: Set<Source.Field> = []
    var network: Bool?
    var proxy = false
    var profile = false
    var extraPermissions = false
    var instanceCount = 1
    var packageVersion: String?
    var key: String {
        let net = network.map { ["network_access=\($0)"] } ?? []
        let options = net + (proxy ? ["network_proxy"] : []) + (profile ? ["profile"] : [])
        let parts = [flag.key] + options + direct.map(\.rawValue).sorted()
        return parts.filter { !$0.isEmpty }.joined(separator: " / ")
    }
    private static let limit = 128

    static func match(_ agent: Agent, _ args: [String], truncated: Bool = false, environment: [String: String] = [:]) -> Session? {
        let unknown = Session(agent: agent, flag: .uncertain)
        // A rewritten process title can leave argv padded with empty strings.
        if args.count > 1 && args.prefix(limit).allSatisfy(\.isEmpty) { return unknown }
        let options = args.prefix(limit).prefix { $0 != "--" }
        if options.count == min(args.count, limit) && (truncated || args.count > limit) { return unknown }
        if agent != .claude && agent != .codex {
            do {
                let flag: Flag?
                switch agent {
                case .pi: flag = try PiPolicy.match(options, environment)
                case .gemini: flag = try GeminiPolicy.match(options, environment)
                case .grok: flag = try GrokPolicy.match(options, environment)
                case .agy: flag = try AgyPolicy.match(options)
                default: return nil
                }
                guard let flag else { return nil }
                var session = Session(agent: agent, flag: flag)
                if case .gemini(let options) = flag { session.extraPermissions = options.skipTrust }
                return session
            } catch { return unknown }
        }
        var mode = Set<String>(), sandbox = Set<String>(), approval = Set<String>()
        var reviewer = Set<String>()
        var execReviewer: String?
        var direct = Set<Source.Field>()
        var network: Bool?, proxy = false
        var settings = false, profile = false, bypass = false
        var extra = false
        for (i, arg) in options.enumerated() {
            var option = arg
            if agent == .codex, ["-s", "-a", "-c", "-p"].contains(arg.prefix(2)),
               let first = arg.dropFirst(2).first, first != "=" {
                option = String(arg.prefix(2)) + "=" + arg.dropFirst(2)
            }
            let pair = option.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let value = pair.count == 2 ? String(pair[1]) : i + 1 < options.count ? options[i + 1] : ""
            switch (agent, pair[0]) {
            case (.claude, "--dangerously-skip-permissions") where pair.count == 1:
                mode.insert("bypassPermissions")
            case (.claude, "--permission-mode"): mode.insert(value)
            case (.claude, "--settings"): settings = true
            case (.claude, "--setting-sources"):
                if !value.split(separator: ",").contains(where: { $0.trimmingCharacters(in: .whitespaces) == "user" }) {
                    extra = true
                }
            case (.claude, "--allowedTools"), (.claude, "--allowed-tools"), (.claude, "--add-dir"),
                 (.claude, "--allow-dangerously-skip-permissions"), (.claude, "--agent"), (.claude, "--agents"),
                 (.codex, "--add-dir"), (.codex, "--full-auto"), (.codex, "--dangerously-bypass-hook-trust"),
                 (.codex, "--ignore-user-config"), (.codex, "--ignore-rules"), (.codex, "--trust"):
                extra = true
            case (.codex, "--profile"), (.codex, "-p"): profile = true
            case (.codex, "--approvals-reviewer"):
                // A resume or fork can override the parent exec option.
                guard ["user", "auto-review", "auto_review"].contains(value) else { return unknown }
                execReviewer = value == "auto-review" ? "auto_review" : value
            case (.codex, "--approve-for-me"), (.codex, "--not-so-yolo"):
                guard pair.count == 1 else { continue }
                direct = [.isolation, .approval]
                sandbox.insert("workspace-write")
                approval.insert("on-request")
                reviewer.insert("auto_review")
            case (.codex, "--yolo"), (.codex, "--dangerously-bypass-approvals-and-sandbox"):
                guard pair.count == 1 else { continue }
                bypass = true
                sandbox.insert("danger-full-access")
                approval.insert("never")
            case (.codex, "--sandbox"), (.codex, "-s"):
                direct.insert(.isolation)
                sandbox.insert(value)
            case (.codex, "--ask-for-approval"), (.codex, "-a"):
                direct.insert(.approval)
                approval.insert(value)
            case (.codex, "--config"), (.codex, "-c"):
                let fields = value.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                let key = fields[0].trimmingCharacters(in: .whitespaces)
                if key == "default_permissions" || key == "profile" { return unknown }
                if key == Source.Field.network.rawValue {
                    guard fields.count == 2, let enabled = Bool(fields[1].trimmingCharacters(in: .whitespaces)),
                          network == nil || network == enabled else { return unknown }
                    network = enabled
                    continue
                }
                if key.hasPrefix("features.network_proxy") { proxy = true; continue }
                let section = key.prefix { $0 != "." }
                if section == "permissions" || section == "projects" || key == "sandbox_workspace_write.writable_roots" {
                    extra = true
                    continue
                }
                if key == "sandbox_workspace_write" { return unknown }
                guard ["sandbox_mode", "approval_policy", "approvals_reviewer"].contains(key) else { continue }
                guard fields.count == 2 else { return unknown }
                var raw = fields[1].trimmingCharacters(in: .whitespaces)
                if let quote = raw.first, (quote == "'" || quote == "\""), raw.count >= 2, raw.last == quote {
                    raw = String(raw.dropFirst().dropLast())
                }
                if key == "sandbox_mode" { sandbox.insert(raw) }
                else if key == "approval_policy" { approval.insert(raw) }
                else { reviewer.insert(raw) }
            default: continue
            }
        }
        if let execReviewer { reviewer.insert(execReviewer) }
        guard mode.count <= 1, sandbox.count <= 1, approval.count <= 1, reviewer.count <= 1 else { return unknown }
        if agent == .claude {
            extra = extra || settings
            let flag: Flag
            switch mode.first {
            case "bypassPermissions": flag = .bypass
            case "auto": flag = .auto
            case nil where settings: return unknown
            default:
                if let value = mode.first, !ClaudePolicy.modes.contains(value) { return unknown }
                guard extra else { return nil }
                flag = .claudeMode(mode.first)
            }
            return Session(agent: agent, flag: flag, extraPermissions: extra)
        }
        guard sandbox.isSubset(of: ["danger-full-access", "workspace-write", "read-only"]),
              approval.isSubset(of: ["never", "on-request"]),
              reviewer.isSubset(of: ["user", "auto_review"]) else { return unknown }
        if profile && (sandbox.isEmpty || approval.isEmpty || (approval.contains("on-request") && reviewer.isEmpty)) {
            return unknown
        }
        if bypass { return Session(agent: agent, flag: .bypass, extraPermissions: extra) }
        guard extra || network != nil || proxy || !reviewer.isEmpty || !approval.isEmpty || !sandbox.isEmpty else { return nil }
        let flag = Flag.codex(sandbox: sandbox.first, approval: approval.first, reviewer: reviewer.first)
        return Session(agent: agent, flag: flag, direct: direct, network: network, proxy: proxy, profile: profile, extraPermissions: extra)
    }

    private static func toolName(_ name: String) -> Agent? {
        Agent.allCases.first { $0.command == name }
    }

    private static func nativeAgent(_ name: String, path: String, home: String, entries: [String: Agent]) -> Agent? {
        if let agent = toolName(name) { return agent }
        if path.hasPrefix(home + "/.local/share/claude/versions/") { return .claude }
        if path.hasPrefix(home + "/.local/share/codex/versions/") { return .codex }
        return entries[path]
    }

    static func script(_ args: [String]) -> (Agent, Int)? {
        var preload = false
        for (index, arg) in args.enumerated() {
            if preload { preload = false; continue }
            if ["-r", "--require", "--import", "--loader", "--experimental-loader", "--preload"].contains(arg) {
                preload = true
                continue
            }
            if ["-e", "--eval", "-p", "--print"].contains(arg) { return nil }
            if arg.hasPrefix("-") || (!arg.hasPrefix("/") && arg.contains(" ")) { continue }
            if let agent = toolName((arg as NSString).lastPathComponent), agent != .grok && agent != .agy { return (agent, index) }
            if arg.contains("/@anthropic-ai/claude-code/") { return (.claude, index) }
            if arg.contains("/@openai/codex/") { return (.codex, index) }
            for agent in [Agent.pi, .gemini] where agent.packages.contains(where: { arg.contains("/" + $0 + "/") }) {
                return (agent, index)
            }
            if arg.hasSuffix(".js") || arg.hasSuffix(".mjs") || arg.hasSuffix(".cjs") { break }
        }
        return nil
    }

    typealias Group = (session: Session, inside: Set<Source.Path>)

    static func running(files: LocalFiles, pids: [pid_t]? = nil) -> [Agent: [String: Group]] {
        let uid = getuid()
        let entries = files.executablePaths()
        let confirmed = [Agent.pi, .gemini].filter(files.installed)
        var found: [Agent: [String: Group]] = [:]
        var matches: [pid_t: (session: Session, parent: pid_t, wrapper: Bool, inside: Set<Source.Path>)] = [:]
        let ids = pids ?? processIDs(uid)
        // Absence means recovery only after a successful process listing.
        files.sessionsChecked = pids != nil || !ids.isEmpty
        for pid in ids where pid > 0 {
            if Task.isCancelled { break }
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout.size(ofValue: info))
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else {
                if errno != ESRCH { files.sessionsChecked = false }
                continue
            }
            guard info.pbi_uid == uid else { continue }
            let name = withUnsafeBytes(of: info.pbi_comm) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
            let path = proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 ? String(cString: buffer) : ""
            let runtime = name == "node" || name == "bun"
            let native = runtime ? nil : nativeAgent(name, path: path, home: files.home, entries: entries)
            guard native != nil || runtime else { continue }
            guard let (agent, session) = flags(pid, native, confirmed, files) else { continue }
            if agent == .grok && !files.installed(.grok) { continue }
            if found[agent] == nil { found[agent] = [:] }
            guard let session else { continue }
            if session.flag == .uncertain { files.sessionsChecked = false }
            // Compare paths in memory only. No working directory is opened or retained.
            var vnode = proc_vnodepathinfo()
            let length = Int32(MemoryLayout.size(ofValue: vnode))
            var inside = Set<Source.Path>()
            if proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &vnode, length) == length {
                let cwd = withUnsafeBytes(of: vnode.pvi_cdir.vip_path) {
                    String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
                }
                if !cwd.isEmpty {
                    for target in AgentContext.targets where files.resolve(target).hasPrefix(cwd == "/" ? "/" : cwd + "/") {
                        inside.insert(target)
                    }
                }
            }
            var current = proc_bsdinfo()
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &current, size) == size,
                  current.pbi_uid == uid, current.pbi_start_tvsec == info.pbi_start_tvsec,
                  current.pbi_start_tvusec == info.pbi_start_tvusec else { continue }
            matches[pid] = (session, pid_t(info.pbi_ppid), native == nil, inside)
        }
        // A native child represents the same launch as its runtime wrapper.
        let parents = Set(matches.values.compactMap { child -> pid_t? in
            guard !child.wrapper, let parent = matches[child.parent], parent.wrapper,
                  parent.session.agent == child.session.agent else { return nil }
            return child.parent
        })
        for (pid, item) in matches where !parents.contains(pid) {
            let session = item.session
            let previous = found[session.agent]?[session.key]
            var group = previous ?? (session: session, inside: [])
            group.session.instanceCount = (previous?.session.instanceCount ?? 0) + 1
            if session.extraPermissions { group.session.extraPermissions = true }
            group.inside.formUnion(item.inside)
            found[session.agent]?[session.key] = group
        }
        return found
    }

    private static func processIDs(_ uid: uid_t) -> [pid_t] {
        let bytes = proc_listpids(UInt32(PROC_UID_ONLY), uid, nil, 0)
        guard bytes > 0 else { return [] }
        var ids = [pid_t](repeating: 0, count: Int(bytes) / 4 + 32)
        let count = ids.withUnsafeMutableBytes { proc_listpids(UInt32(PROC_UID_ONLY), uid, $0.baseAddress, Int32($0.count)) }
        return Array(ids.prefix(max(0, Int(count) / 4)))
    }

    private static func flags(_ pid: pid_t, _ native: Agent?, _ confirmed: [Agent], _ files: LocalFiles) -> (Agent, Session?)? {
        let unknown = native.flatMap { $0.packages.isEmpty || confirmed.contains($0) ? ($0, Session(agent: $0, flag: .uncertain)) : nil }
        var mib = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4, size <= LocalFiles.limit else { return unknown }
        var bytes = [UInt8](repeating: 0, count: size)
        defer { bytes.withUnsafeMutableBytes { bzero($0.baseAddress!, $0.count) } }
        guard sysctl(&mib, 3, &bytes, &size, nil, 0) == 0, size > 4 else { return unknown }
        let argc = bytes.withUnsafeBytes { Int($0.loadUnaligned(as: Int32.self)) }
        guard argc > 0, let exeEnd = bytes[4..<size].firstIndex(of: 0) else { return unknown }
        var rest = bytes[exeEnd..<size].drop { $0 == 0 }
        guard let first = rest.firstIndex(of: 0) else { return unknown }
        let agent = native ?? toolName(String(decoding: rest[..<first], as: UTF8.self))
        rest = rest[(first + 1)...]
        var args: [String] = []
        for _ in 1..<min(argc, limit + 1) {
            guard let end = rest.firstIndex(of: 0) else { return unknown }
            args.append(String(decoding: rest[..<end], as: UTF8.self))
            rest = rest[(end + 1)...]
        }
        let tool: Agent
        var packageVersion: String?
        if let agent {
            guard agent.packages.isEmpty || confirmed.contains(agent) else { return nil }
            tool = agent
        } else if let (script, index) = script(args) {
            if !script.packages.isEmpty { packageVersion = files.packageVersion(script, script: args[index]) }
            guard script.packages.isEmpty || confirmed.contains(script) || packageVersion != nil ||
                    script.packages.contains(where: { args[index].contains("/" + $0 + "/") }) else { return nil }
            tool = script
            args.removeFirst(index + 1)
        } else { return nil }
        var env: [String: String] = [:]
        if (tool == .pi || tool == .gemini || tool == .grok) && argc <= limit + 1 {
            while let end = rest.firstIndex(of: 0), end > rest.startIndex {
                let entry = rest[..<end]
                if let equal = entry.firstIndex(of: 61),
                   let key = Agent.environmentKeys.first(where: { entry[..<equal].elementsEqual($0.utf8) }) {
                    env[key] = key == "GROK_CONFIG" ? "" : String(decoding: entry[(equal + 1)...], as: UTF8.self)
                }
                rest = rest[(end + 1)...]
            }
        }
        var session = match(tool, args, truncated: argc > limit + 1, environment: env)
        if packageVersion != nil, session == nil, files.packageVersion(tool) == nil {
            session = Session(agent: tool, flag: tool == .pi ? .pi(.init()) : .gemini(.init()))
        }
        session?.packageVersion = packageVersion
        return (tool, session)
    }
}

extension LocalFiles {
    var preferences: UserDefaults {
        #if DEBUG
        if isolated {
            let key = SHA256.hash(data: Data(home.utf8)).map { String(format: "%02x", $0) }.joined()
            return UserDefaults(suiteName: "com.macward.fixture." + key)!
        }
        #endif
        return .standard
    }
}
