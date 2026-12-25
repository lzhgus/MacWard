import Foundation
import CryptoKit

struct SkillFile: Codable, Equatable {
    enum Kind: String, Codable { case file, link, other }

    let path: String
    let kind: Kind
    let hash: String
    let size: Int
    let executable: Bool
    var text: String?

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

struct SkillLocation: Equatable {
    let path: String
    let scope: Scope
    let agents: Set<Agent>
}

struct SkillSnapshot: Equatable {
    let path: String
    var rawName: String
    var locations: [SkillLocation]
    var files: [SkillFile] = []
    var signals: [SkillSignal] = []
    var complete = true

    var name: String { displayPath(rawName) }
    var displayName: String { SkillRules.displayName(rawName) }
    var agents: Set<Agent> { Set(locations.flatMap(\.agents)) }
    var folder: String? { locations.first?.scope.folder }

    // Keep copies only in the changes that can be expanded for a diff.
    var withoutCopies: Self {
        var value = self
        for i in value.files.indices { value.files[i].text = nil }
        return value
    }

    mutating func add(_ signal: SkillSignal) {
        if signals.filter({ $0.id == signal.id }).count < 5 { signals.append(signal) }
    }
}

struct SkillScan {
    var skills: [SkillSnapshot] = []
    var scopes: [Scope] = []
    var complete = true
}

enum Skills {
    struct Limits {
        var entries = 5_000
        var depth = 32
        var file = 64 << 20
        var skill = 256 << 20
        var total = 1 << 30
        var skills = 2_000
        var text = 256 << 10
        var copies = 4 << 20
        var rules = 2 << 20
    }

    static func scan(files: LocalFiles, installed: Set<Agent>, folders: [String],
                     deadline: ContinuousClock.Instant = .now + .seconds(10),
                     limits: Limits = Limits(), known: Set<String> = SkillRules.known,
                     retained: [String: [SkillLocation]] = [:], beforeCheck: ((String) -> Void)? = nil) -> SkillScan {
        let reader = SkillReader(files, deadline, limits, known, beforeCheck)
        return reader.scan(installed, folders, retained)
    }

    static func reread(_ skill: SkillSnapshot, files: LocalFiles, known: Set<String>) throws -> SkillSnapshot {
        let reader = SkillReader(files, .now + .seconds(10), Limits(), known, nil)
        return try reader.reread(skill)
    }
}

private final class SkillReader {
    typealias Failure = LocalFiles.Failure
    let base: LocalFiles
    let deadline: ContinuousClock.Instant
    let limits: Skills.Limits
    let known: Set<String>
    let beforeCheck: ((String) -> Void)?
    var result = SkillScan()
    var indices: [String: Int] = [:]
    var total = 0
    private var contexts: [Scope: LocalFiles] = [:]

    init(_ files: LocalFiles, _ deadline: ContinuousClock.Instant, _ limits: Skills.Limits,
         _ known: Set<String>, _ beforeCheck: ((String) -> Void)?) {
        base = files
        self.deadline = min(deadline, .now + .seconds(10))
        self.limits = limits
        self.known = known
        self.beforeCheck = beforeCheck
    }

    private func access(_ scope: Scope) -> LocalFiles {
        if scope.folder == base.project { return base }
        if let context = contexts[scope] { return context }
        let context = LocalFiles(home: base.home, isolated: base.isolated, project: scope.folder, environment: base.environment)
        contexts[scope] = context
        return context
    }

    private var expired: Bool { Task.isCancelled || .now >= deadline }

    func scan(_ installed: Set<Agent>, _ folders: [String], _ retained: [String: [SkillLocation]]) -> SkillScan {
        let shared: [(String, Set<Agent>)] = [
            (".claude/skills", [.claude, .grok]), (".agents/skills", [.codex, .pi, .gemini, .grok, .agy]),
            (".gemini/skills", [.gemini]), (".grok/skills", [.grok]), (".cursor/skills", [.grok])
        ]
        let user: [(String, Set<Agent>)] = [
            (".codex/skills", [.codex]), (".pi/agent/skills", [.pi]), (".gemini/config/skills", [.agy]),
            (".gemini/antigravity-cli/skills", [.agy])
        ]
        for scope in [.user] + folders.map(Scope.project) {
            guard !expired, result.skills.count < limits.skills else { result.complete = false; break }
            let files = access(scope)
            let root = scope.folder ?? base.home
            guard root != "/", root == LocalFiles.normalized(root), files.allowed(root),
                  scope == .user || root != base.home,
                  let fd = try? files.descriptor(root, directory: true) else { result.complete = false; continue }
            close(fd)
            result.scopes.append(scope)
            for (suffix, tools) in shared + (scope == .user ? user : [(".pi/skills", [.pi])]) {
                let agents = tools.intersection(installed)
                if agents.isEmpty { continue }
                let location = SkillLocation(path: root + "/" + suffix, scope: scope, agents: agents)
                discover(location, files, depth: 0)
            }
        }
        for i in result.skills.indices where result.skills[i].complete {
            if expired || total >= limits.total {
                result.skills[i].complete = false
                result.complete = false
                continue
            }
            var skill = result.skills[i]
            // A shared skill can also have a project-only loader. Reuse its last known
            // location without traversing the project during an automatic check.
            if skill.folder == nil, let locations = retained[skill.path] { skill.locations += locations }
            result.skills[i] = read(skill, access(skill.locations[0].scope))
        }
        if result.skills.contains(where: { !$0.complete }) { result.complete = false }
        return result
    }

    func reread(_ skill: SkillSnapshot) throws -> SkillSnapshot {
        guard let first = skill.locations.first, skill.complete else { throw Failure.changed }
        for location in skill.locations {
            guard try resolve(location.path, access(location.scope), shared: first.scope == .user ? skill.path : nil) == skill.path
            else { throw Failure.changed }
        }
        let fresh = SkillSnapshot(path: skill.path, rawName: (skill.path as NSString).lastPathComponent,
                                  locations: skill.locations)
        return read(fresh, access(first.scope))
    }

    // realpath would traverse the destination before we could check its components.
    private func resolve(_ path: String, _ files: LocalFiles, shared: String? = nil) throws -> String? {
        var parent = files.project ?? files.home
        guard path.hasPrefix(parent + "/") else { throw Failure.blocked }
        var pending = Array(path.dropFirst(parent.count).split(separator: "/").reversed())
        var hops = 0
        while let part = pending.popLast() {
            guard !expired else { throw Failure.blocked }
            if part == "." { continue }
            if part == ".." {
                parent = (parent as NSString).deletingLastPathComponent
                continue
            }
            let next = (parent == "/" ? "" : parent) + "/" + part
            if let project = files.project, !next.hasPrefix(project + "/") && next != project {
                // A project can also reference a skill already found at user scope. Never open outside it here.
                let target = ([next] + pending.reversed().map(String.init)).joined(separator: "/")
                if target == shared || indices[target].map({ result.skills[$0].folder == nil }) == true { return target }
                throw Failure.blocked
            }
            guard files.allowed(next) else { throw Failure.blocked }
            do {
                guard let fd = try files.descriptor(next, directory: true) else { return nil }
                defer { close(fd) }
                parent = next
                if pending.isEmpty {
                    var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
                    guard fcntl(fd, F_GETPATH, &buffer) == 0 else { throw Failure.blocked }
                    parent = String(cString: buffer)
                }
            } catch Failure.symlink {
                guard hops < 32, let raw = files.linkTarget(next, raw: true) else { throw Failure.blocked }
                hops += 1
                var target = raw[...]
                if raw.hasPrefix("/") {
                    let anchor = files.project ?? files.home
                    parent = raw.hasPrefix(anchor + "/") || raw == anchor ? anchor : "/"
                    target = raw.dropFirst(parent.count)
                }
                pending.append(contentsOf: target.split(separator: "/").reversed())
            } catch Failure.blocked where hops > 0 {
                // O_DIRECTORY also fails for a link to an ordinary file. Confirm its
                // type without opening the target or following another link.
                guard !expired, let fd = try files.descriptor(parent, directory: true) else { throw Failure.blocked }
                defer { close(fd) }
                var info = stat()
                guard fstatat(fd, String(part), &info, AT_SYMLINK_NOFOLLOW) == 0,
                      info.st_mode & S_IFMT == S_IFREG else { throw Failure.blocked }
                return nil
            }
        }
        guard files.allowed(parent), files.project.map({ parent.hasPrefix($0 + "/") }) ?? true else { throw Failure.blocked }
        return parent
    }

    private func register(_ path: String, _ location: SkillLocation, complete: Bool) {
        if let i = indices[path] {
            result.skills[i].locations.append(location)
            if !complete { result.skills[i].complete = false }
        } else {
            indices[path] = result.skills.count
            let name = (path as NSString).lastPathComponent
            result.skills.append(.init(path: path, rawName: name, locations: [location], complete: complete))
        }
    }

    private func discover(_ location: SkillLocation, _ files: LocalFiles, depth: Int) {
        guard !expired, result.skills.count < limits.skills else { result.complete = false; return }
        do {
            guard let path = try resolve(location.path, files) else { return }
            if indices[path] != nil { register(path, location, complete: true); return }
            guard let fd = try files.descriptor(path, directory: true) else { throw Failure.changed }
            defer { close(fd) }
            var info = stat()
            if fstatat(fd, "SKILL.md", &info, AT_SYMLINK_NOFOLLOW) == 0 {
                register(path, location, complete: true)
                return
            }
            guard errno == ENOENT else { throw Failure.blocked }
            if depth == 4 { return }
            let entries = try names(fd, limit: 20_000)
            if entries.truncated { result.complete = false }
            for name in entries.names {
                if expired || result.skills.count >= limits.skills { result.complete = false; break }
                if name.hasPrefix(".") || name == "synced" { continue }
                let child = SkillLocation(path: location.path + "/" + name, scope: location.scope, agents: location.agents)
                guard files.allowed(path + "/" + name), fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                    register(child.path, child, complete: false)
                    continue
                }
                if [S_IFDIR, S_IFLNK].contains(info.st_mode & S_IFMT) { discover(child, files, depth: depth + 1) }
            }
        } catch { register(location.path, location, complete: false) }
    }

    private func names(_ fd: Int32, limit: Int) throws -> (names: [String], truncated: Bool) {
        let copy = dup(fd)
        guard copy >= 0 else { throw Failure.blocked }
        guard let dir = fdopendir(copy) else { close(copy); throw Failure.blocked }
        defer { closedir(dir) }
        var names: [String] = []
        while !expired {
            errno = 0
            guard let entry = readdir(dir) else { return (names.sorted(), errno != 0) }
            let raw = withUnsafeBytes(of: entry.pointee.d_name) { String(bytes: $0.prefix { $0 != 0 }, encoding: .utf8) }
            guard let name = raw else { throw Failure.invalid }
            if [".", "..", ".git", "__pycache__", ".DS_Store"].contains(name) { continue }
            if names.count >= limit { break }
            names.append(name)
        }
        return (names.sorted(), true)
    }

    private struct Budget {
        var entries = 0
        var bytes = 0
        var copied = 0
    }

    private func read(_ snapshot: SkillSnapshot, _ files: LocalFiles) -> SkillSnapshot {
        var skill = snapshot
        var budget = Budget()
        do {
            guard let fd = try files.descriptor(skill.path, directory: true) else { throw Failure.changed }
            defer { close(fd) }
            try walk(fd, "", files, &skill, &budget, depth: 0)
            if !skill.files.contains(where: { $0.path == "SKILL.md" && $0.kind == .file }) { skill.complete = false }
        } catch { skill.complete = false }
        return skill
    }

    private func matches(_ before: stat, _ after: stat) -> Bool {
        before.st_dev == after.st_dev && before.st_ino == after.st_ino &&
            before.st_size == after.st_size && before.st_mode == after.st_mode &&
            before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec && before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec &&
            before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec && before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec
    }

    private func walk(_ fd: Int32, _ prefix: String, _ files: LocalFiles,
                      _ skill: inout SkillSnapshot, _ budget: inout Budget, depth: Int) throws {
        var start = stat(), info = stat()
        guard fstat(fd, &start) == 0 else { throw Failure.blocked }
        let entries = try names(fd, limit: limits.entries - budget.entries)
        if entries.truncated { skill.complete = false }
        for name in entries.names {
            guard !expired, budget.entries < limits.entries else { throw Failure.blocked }
            budget.entries += 1
            let path = prefix + name
            let absolute = skill.path + "/" + path
            guard absolute.utf8.count < PATH_MAX, files.allowed(absolute),
                  fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { skill.complete = false; continue }
            do {
                let mode = info.st_mode & S_IFMT
                if path == ".claude-plugin/plugin.json", mode == S_IFREG || mode == S_IFLNK, skill.agents.contains(.claude) {
                    skill.add(.init(id: .ownHooks, path: path))
                }
                if mode == S_IFDIR {
                    if name == "node_modules" { skill.add(.init(id: .bundledModules, path: path)) }
                    guard depth < limits.depth else { skill.complete = false; continue }
                    let directory = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                    guard directory >= 0 else { throw Failure.blocked }
                    defer { close(directory) }
                    var opened = stat()
                    guard fstat(directory, &opened) == 0, matches(info, opened) else { throw Failure.changed }
                    try walk(directory, path + "/", files, &skill, &budget, depth: depth + 1)
                } else {
                    try autoreleasepool { try entry(fd, name, path, info, &skill, &budget) }
                }
            } catch { skill.complete = false }
        }
        guard !expired, fstat(fd, &info) == 0, matches(start, info) else { throw Failure.changed }
    }

    private func entry(_ fd: Int32, _ name: String, _ path: String, _ info: stat,
                       _ skill: inout SkillSnapshot, _ budget: inout Budget) throws {
        let mode = info.st_mode & S_IFMT
        let executable = info.st_mode & 0o111 != 0
        guard mode == S_IFREG || mode == S_IFLNK else {
            skill.files.append(.init(path: path, kind: .other, hash: "", size: 0, executable: executable))
            return
        }
        let size = Int(info.st_size)
        guard size >= 0, size <= limits.file, size <= limits.skill - budget.bytes,
              size <= limits.total - total else { throw Failure.blocked }
        budget.bytes += size
        total += size
        var data = Data()
        var after = stat()
        if mode == S_IFLNK {
            var bytes = [UInt8](repeating: 0, count: Int(PATH_MAX))
            let count = readlinkat(fd, name, &bytes, bytes.count)
            guard count > 0, count < bytes.count, fstatat(fd, name, &after, AT_SYMLINK_NOFOLLOW) == 0,
                  matches(info, after) else { throw Failure.changed }
            data = Data(bytes.prefix(count))
        } else {
            let file = openat(fd, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
            guard file >= 0 else { throw Failure.blocked }
            defer { close(file) }
            guard fstat(file, &after) == 0, matches(info, after) else { throw Failure.changed }
            let handle = FileHandle(fileDescriptor: file, closeOnDealloc: false)
            while data.count < size {
                guard !expired, let chunk = try handle.read(upToCount: min(size - data.count, 1 << 20)),
                      !chunk.isEmpty else { throw Failure.changed }
                data.append(chunk)
            }
            beforeCheck?(path)
            guard fstat(file, &after) == 0, matches(info, after) else { throw Failure.changed }
        }
        let hash = SkillFile.digest(data)
        var item = SkillFile(path: path, kind: mode == S_IFREG ? .file : .link, hash: hash,
                             size: data.count, executable: executable)
        // Preserve a UTF-8 BOM in the copy so its bytes still match the recorded digest.
        var text = data.count <= max(limits.rules, limits.text) ? String(data: data, encoding: .utf8) : nil
        if data.starts(with: [0xef, 0xbb, 0xbf]), let decoded = text, decoded.utf8.count < data.count {
            text = "\u{FEFF}" + decoded
        }
        if let text, !SkillRules.secret(path), data.count <= limits.text, data.count <= limits.copies - budget.copied {
            item.text = text
            budget.copied += data.count
        }
        skill.files.append(item)
        if mode == S_IFLNK { return }
        if let signal = SkillRules.knownFile(hash, path: path, known: known) { skill.add(signal) }
        if SkillRules.native(data) { skill.add(.init(id: .nativeProgram, path: path)) }
        let script = SkillRules.script(path, data)
        guard let text, data.count <= limits.rules else {
            if script || path == "SKILL.md" { skill.complete = false }
            return
        }
        var signals: [SkillSignal] = []
        if let name = SkillRules.inspect(text, path: path, script: script, claude: skill.agents.contains(.claude),
                                         deadline: deadline, signals: &signals) { skill.rawName = name }
        for signal in signals { skill.add(signal) }
        if expired { skill.complete = false }
    }
}
