import Foundation
import CryptoKit

func displayPath(_ path: String) -> String {
    var text = ""
    for scalar in path.unicodeScalars {
        let hidden = scalar.properties.isBidiControl || scalar.properties.generalCategory == .control ||
            CharacterSet.newlines.contains(scalar)
        text.unicodeScalars.append(hidden ? " " : scalar)
    }
    return text
}

extension Scope {
    var folder: String? {
        if case .project(let path) = self { return path }
        return nil
    }

    var folderID: String? {
        folder.map { SHA256.hash(data: Data($0.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined() }
    }
}

enum ProjectChange: Int {
    case wider, mixed, verified, uncertain, stricter

    static func compare(_ current: inout Finding, to base: Finding) -> ProjectChange? {
        if base.state == .unknown && current.state == .normal { return nil }
        var wider = false, stricter = false, known = false, unknown = false
        for new in current.evidence {
            guard let old = base.evidence.first(where: {
                $0.capability == new.capability && $0.target == new.target && $0.tool == new.tool
            }) else { unknown = true; continue }
            if let n = new.source.minutes, let b = old.source.minutes {
                // A fixed "before" date is converted to elapsed time on each read.
                if new.source.field == .before && old.source.field == .before && abs(n - b) < 1.0 / 60 { continue }
                if n != b { current.deltas.append((old, new)) }
                if n < b { wider = true }
                if n > b { stricter = true }
            }
            guard new.status != old.status else { continue }
            if old.source.minutes == nil || new.source.minutes == nil { current.deltas.append((old, new)) }
            if new.status.unknown { unknown = true }
            else if new.status == .observed(true) && (old.status == .classifier || old.status == .exceptions) { wider = true }
            else if old.status.unknown { known = true }
            else if new.status == .observed(true) { wider = true }
            else { stricter = true }
        }
        if current.deltas.isEmpty && !unknown {
            if current.review != base.review {
                // The user-wide reminder may come from a different Grok project.
                if base.evidence.contains(where: { $0.source.path == .grokGrants }) { return nil }
                if current.review == .extensions || base.review == .extensions {
                    return current.state == base.state ? nil : .uncertain
                }
                return current.review == nil ? .stricter : .wider
            }
            return nil
        }
        if current.state == .unknown && base.state != .unknown { return .uncertain }
        if wider { return stricter ? .mixed : .wider }
        if stricter { return .stricter }
        if unknown { return .uncertain }
        if known && (current.state == .high || current.state == .attention) { return .verified }
        return nil
    }
}

enum ProjectNotice: Equatable {
    case trust(Agent), commands(Agent)
}

enum ProjectIssue: Error, Equatable {
    case unavailable, noTools, packages
    case settings(Agent)
}

struct ProjectRoot {
    var incomplete = false
    private(set) var repository: String?
    private var codex = false
    private var claudeLocal = false
    private var installers = Set<String>()

    mutating func inspect(_ folder: String, files: LocalFiles, pnpmReadsRC: Bool) throws {
        guard folder != "/", folder != files.home, folder == LocalFiles.normalized(folder),
              let fd = try files.descriptor(folder, directory: true) else { throw ProjectIssue.unavailable }
        defer { close(fd) }
        do {
            try probe(folder, fd, files, pnpmReadsRC)
        } catch {
            // A failed marker lookup doesn't mean the selected folder is unreadable.
            incomplete = true
        }
    }

    // Probe names only. Never open a parent's configuration file or follow a .git pointer.
    private mutating func probe(_ folder: String, _ fd: Int32, _ files: LocalFiles, _ pnpmReadsRC: Bool) throws {
        func marker(_ dir: Int32, _ name: String) throws -> Bool {
            var info = stat()
            if fstatat(dir, name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
                guard errno == ENOENT else { throw LocalFiles.Failure.blocked }
                return false
            }
            if name == ".git" && info.st_mode & S_IFMT != S_IFDIR { incomplete = true }
            return true
        }
        var git = try marker(fd, ".git")
        var package = try marker(fd, "package.json") || marker(fd, "node_modules")
        var workspace = try marker(fd, "pnpm-workspace.yaml")
        let protected = folder.lowercased().split(separator: "/").contains { ["documents", "desktop", "downloads"].contains($0) }
        if protected {
            if !git && !package && !workspace { incomplete = true }
            return
        }
        guard folder.hasPrefix(files.home + "/") else { return }
        var parent = (folder as NSString).deletingLastPathComponent
        while parent != files.home && parent != "/" && !(git && package && workspace) {
            guard let dir = try files.descriptor(parent, directory: true) else { throw LocalFiles.Failure.blocked }
            defer { close(dir) }
            if !git {
                git = try marker(dir, ".git")
                if git { repository = parent }
                let claude = try marker(dir, ".claude")
                if try marker(dir, ".codex") { codex = true }
                if git || claude || codex { incomplete = true }
                if git && claude {
                    let settings = openat(dir, ".claude", O_DIRECTORY | O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
                    if settings >= 0 {
                        defer { close(settings) }
                        claudeLocal = try marker(settings, "settings.local.json")
                    }
                }
            }
            if !package, try marker(dir, "package.json") || marker(dir, "node_modules") {
                package = true
                incomplete = true
                if try marker(dir, ".npmrc") {
                    installers.insert("npm")
                    if pnpmReadsRC && !workspace { installers.insert("pnpm") }
                }
            }
            if !workspace, try marker(dir, "pnpm-workspace.yaml") {
                workspace = true
                incomplete = true
                installers.insert("pnpm")
            }
            parent = (parent as NSString).deletingLastPathComponent
        }
    }

    func affects(_ row: Finding) -> Bool {
        if row.agent == .claude && claudeLocal { return true }
        if row.agent == .codex && codex && row.evidence.contains(where: {
            $0.tool != nil && $0.source.kind != .managed && $0.source.path != .projectCodex
        }) { return true }
        guard row.risk == .freshPackage, !installers.isEmpty else { return false }
        var affected = false
        for item in row.assessments {
            if item.evidence.contains(where: {
                $0.capability == .noWaitingPeriod && installers.contains($0.target ?? "")
            }) { affected = true }
            else if item.state == .high { return false }
        }
        return affected
    }
}

struct ProjectReview {
    let folder: String
    var root = ProjectRoot()
    var notices: [ProjectNotice] = []
    var issues: [ProjectIssue] = []
    var contexts: [AgentContext] = []
    var packages: [Evidence] = []

    init(_ folder: String, base: LocalFiles, agents: [Agent], installers: [Evidence]) {
        self.folder = folder
        let files = LocalFiles(home: base.home, isolated: base.isolated, project: folder, environment: base.environment)
        do {
            try root.inspect(folder, files: files, pnpmReadsRC: base.pnpmSupported)
        } catch {
            issues.append(error as? ProjectIssue ?? .unavailable)
            return
        }
        if agents.isEmpty { issues.append(.noTools); return }
        for agent in agents {
            do {
                let context = try files.projectContext(agent, folder, root: &root, notices: &notices)
                contexts.append(context)
            } catch {
                issues.append(error as? ProjectIssue ?? .settings(agent))
            }
        }
        packages = installers
        if !installers.isEmpty {
            let rc = (try? files.hasFile(.projectRC)) ?? true
            let yaml = (try? files.hasFile(.workspace)) ?? true
            if rc || yaml {
                packages = files.packageEvidence()
                // A bad pnpm setting must not hide a confirmed npm risk, or vice versa.
                let failures = packages.filter { item in
                    item.status.unknown && item.status != .exceptions && (rc || item.target == "pnpm") &&
                        !installers.contains { $0.target == item.target && $0.status == item.status && $0.source == item.source }
                }
                if !failures.isEmpty {
                    issues.append(.packages)
                    packages.removeAll { failures.contains($0) }
                }
            }
        }
        if !files.unchanged() {
            notices = []
            issues = [.unavailable]
            contexts = []
            packages = []
        }
    }
}

extension LocalFiles {
    func hasFile(_ source: Source.Path) throws -> Bool {
        guard let fd = try descriptor(resolve(source), directory: false) else { return false }
        close(fd)
        return true
    }

    // Check only the directory entry. Never open an MCP or hooks file.
    func exists(_ directory: String, _ name: String) throws -> Bool {
        guard let fd = try descriptor(directory, directory: true) else { return false }
        defer { close(fd) }
        var info = stat()
        if fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 { return true }
        guard errno == ENOENT else { throw Failure.blocked }
        return false
    }

    fileprivate func projectContext(_ agent: Agent, _ folder: String, root: inout ProjectRoot,
                        notices: inout [ProjectNotice]) throws -> AgentContext {
        switch agent {
        case .grok:
            let context = try GrokPolicy.load(self, nil)
            if [.projectGrok, .projectClaude, .projectLocal].contains(where: { present($0) == true }) {
                notices.append(.trust(agent))
            }
            return context
        case .agy:
            return try AgyPolicy.load(self, nil)
        case .pi:
            let policy = try PiPolicy.load(self)
            if policy.needsTrust { notices.append(.trust(agent)) }
            return policy.context(nil)
        case .gemini:
            let policy = try GeminiPolicy.load(self)
            if policy.needsTrust { notices.append(.trust(agent)) }
            let inside = Set(AgentContext.targets.filter { resolve($0).hasPrefix(folder + "/") })
            return try policy.context(nil, inside: inside)
        case .claude:
            let version = claudeVersion()
            let inside = Set(AgentContext.targets.filter { resolve($0).hasPrefix(folder + "/") })
            let policy = try ClaudePolicy.load(self)
            if try policy.projectCommands || exists(folder, ".mcp.json") { notices.append(.commands(agent)) }
            if policy.projectGrants && !claudeTrusts(root.repository ?? folder) { notices.append(.trust(agent)) }
            return policy.context(home: home, version: version, inside: inside, project: folder)
        case .codex:
            let policy = try CodexPolicy.load(self)
            let context = try policy.context(project: folder)
            guard policy.trusted != false else { return context }
            if try policy.projectCommands || exists(folder + "/.codex", "hooks.json") { notices.append(.commands(agent)) }
            if policy.customRoot && present(.projectCodex) == true { root.incomplete = true }
            if policy.trusted == nil && (policy.projectNetwork || policy.settings.values.contains { $0.source.path == .projectCodex }) {
                notices.append(.trust(agent))
            }
            return context
        }
    }

    func claudeTrusts(_ folder: String) -> Bool {
        guard let data = try? data(home + "/.claude.json"),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let projects = json["projects"] as? [String: Any],
              let entry = projects[folder] as? [String: Any],
              let accepted = entry["hasTrustDialogAccepted"] as? NSNumber,
              CFGetTypeID(accepted) == CFBooleanGetTypeID() else { return false }
        return accepted.boolValue
    }
}
