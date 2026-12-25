import Foundation

struct SkillRecord: Codable {
    let version: Int
    let path: String
    let folder: String?
    let recordedAt: Date
    let files: [SkillFile]
    let signals: [SkillSignal]
    let acknowledged: Set<SkillSignal.ID>

    init(_ skill: SkillSnapshot, at date: Date, reviewed: Bool) {
        version = 1
        path = skill.path
        folder = skill.folder
        recordedAt = date
        files = skill.files
        signals = skill.signals
        acknowledged = reviewed ? Set(signals.map(\.id)) : []
    }

    var valid: Bool {
        guard version == 1, files.count <= Skills.Limits().entries,
              Set(files.map(\.path)).count == files.count,
              files.contains(where: { $0.path == "SKILL.md" && $0.kind == .file }),
              acknowledged.isSubset(of: Set(signals.map(\.id))) else { return false }
        for file in files {
            guard file.size >= 0, file.size <= Skills.Limits().file else { return false }
            if file.kind != .other && file.hash.utf8.count != 64 { return false }
            if let text = file.text {
                guard !SkillRules.secret(file.path), text.utf8.count == file.size,
                      SkillFile.digest(Data(text.utf8)) == file.hash else { return false }
            }
        }
        return true
    }
}

struct SkillRecords {
    enum Entry {
        case missing, unrecorded, invalid, saved(SkillRecord)
    }

    let files: LocalFiles
    let defaults: UserDefaults
    var known = SkillRules.known
    private let key = "skillsRecordedAt"
    private let projects = "skillFoldersRecordedAt"
    private let limit = 64 << 20
    private typealias Failure = LocalFiles.Failure

    var recordedAt: Date? { defaults.object(forKey: key) as? Date }

    private var dates: [String: Date] {
        defaults.dictionary(forKey: projects) as? [String: Date] ?? [:]
    }

    func load(_ path: String) -> Entry {
        do {
            guard let fd = try directory(create: false) else { return .missing }
            defer { close(fd) }
            guard let record = try read(Self.name(path), at: fd) else { return .missing }
            return record.path == path ? .saved(record) : .invalid
        } catch { return .invalid }
    }

    func hasBaseline(_ scope: Scope) -> Bool {
        if let id = scope.folderID { return dates[id] != nil }
        return recordedAt != nil
    }

    #if !MACWARD_COMMAND
    func recordFirstScan(_ scan: SkillScan, at date: Date = .now) throws {
        var folders = dates
        let first = Set(scan.scopes.filter { scope in
            if let id = scope.folderID { return folders[id] == nil }
            return recordedAt == nil
        })
        guard !first.isEmpty else { return }
        for skill in scan.skills where skill.complete {
            guard let owner = skill.locations.first, first.contains(owner.scope),
                  case .missing = load(skill.path) else { continue }
            try autoreleasepool { try save(SkillRecord(skill, at: date, reviewed: false), replace: false) }
        }
        try Task.checkCancellation()
        for scope in first {
            if let id = scope.folderID { folders[id] = date }
            else { defaults.set(date, forKey: key) }
        }
        defaults.set(folders, forKey: projects)
    }

    func markReviewed(_ skill: SkillSnapshot, at date: Date = .now) throws {
        guard skill.complete, let fresh = try? Skills.reread(skill, files: files, known: known),
              fresh.withoutCopies == skill.withoutCopies else { throw Failure.changed }
        try save(SkillRecord(fresh, at: date, reviewed: true), replace: true)
    }

    #endif

    private static func name(_ path: String) -> String {
        String(SkillFile.digest(Data(path.utf8)).prefix(32)) + ".json"
    }

    private func directory(create: Bool) throws -> Int32? {
        #if MACWARD_TESTS
        guard files.isolated, files.home.hasPrefix("/private/tmp/macward-test-") else { throw Failure.blocked }
        #endif
        guard var fd = try files.descriptor(files.home, directory: true) else { throw Failure.blocked }
        var path = files.home
        for name in ["Library", "Application Support", "com.macward.app", "Skills"] {
            let parent = fd
            defer { close(parent) }
            path += "/" + name
            guard files.allowed(path) else { throw Failure.blocked }
            if create && mkdirat(fd, name, 0o700) != 0 && errno != EEXIST { throw Failure.blocked }
            let next = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard next >= 0 else {
                if !create && errno == ENOENT { return nil }
                throw Failure.blocked
            }
            fd = next
        }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == getuid(),
              info.st_mode & 0o7777 == 0o700 || (create && fchmod(fd, 0o700) == 0) else {
            close(fd)
            throw Failure.blocked
        }
        return fd
    }

    private func read(_ name: String, at dir: Int32) throws -> SkillRecord? {
        var info = stat()
        guard fstatat(dir, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return nil }
            throw Failure.blocked
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(), info.st_nlink == 1,
              info.st_size > 0 && info.st_size <= limit else { throw Failure.invalid }
        let fd = openat(dir, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.blocked }
        defer { close(fd) }
        var opened = stat()
        guard fstat(fd, &opened) == 0, info.st_dev == opened.st_dev, info.st_ino == opened.st_ino else { throw Failure.changed }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        guard let data = try file.read(upToCount: Int(info.st_size)), data.count == info.st_size else { throw Failure.invalid }
        let record = try JSONDecoder().decode(SkillRecord.self, from: data)
        guard Self.name(record.path) == name, record.valid else { throw Failure.invalid }
        return record
    }

    #if !MACWARD_COMMAND
    private func save(_ record: SkillRecord, replace: Bool) throws {
        let data = try JSONEncoder().encode(record)
        guard data.count <= limit, let dir = try directory(create: true) else { throw Failure.blocked }
        defer { close(dir) }
        let name = Self.name(record.path)
        let temp = "." + UUID().uuidString
        let fd = openat(dir, temp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Failure.blocked }
        defer { close(fd); unlinkat(dir, temp, 0) }
        guard fchmod(fd, 0o600) == 0 else { throw Failure.blocked }
        try FileHandle(fileDescriptor: fd, closeOnDealloc: false).write(contentsOf: data)
        let flags = replace ? 0 : UInt32(RENAME_EXCL)
        guard !Task.isCancelled, renameatx_np(dir, temp, dir, name, flags) == 0 else { throw Failure.changed }
    }

    func remove(folder: String? = nil) throws {
        if let fd = try directory(create: false) {
            guard let dir = fdopendir(fd) else { close(fd); throw Failure.blocked }
            defer { closedir(dir) }
            while true {
                errno = 0
                guard let entry = readdir(dir) else {
                    guard errno == 0 else { throw Failure.blocked }
                    break
                }
                let name = withUnsafeBytes(of: entry.pointee.d_name) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
                // A crash before rename can leave a private copy under its temporary name.
                let temporary = folder == nil && name.hasPrefix(".") && name.utf8.count == 37 &&
                    UUID(uuidString: String(name.dropFirst()))?.uuidString == String(name.dropFirst())
                guard temporary || name.wholeMatch(of: #/[0-9a-f]{32}\.json/#) != nil else { continue }
                var info = stat()
                guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                      info.st_mode & S_IFMT != S_IFDIR else { continue }
                if temporary && (info.st_mode & S_IFMT != S_IFREG || info.st_uid != getuid()) { continue }
                if let folder, (try? read(name, at: fd))?.folder != folder { continue }
                guard unlinkat(fd, name, 0) == 0 || errno == ENOENT else { throw Failure.blocked }
            }
        }
        if let folder, let id = Scope.project(folder).folderID {
            var remaining = dates
            remaining[id] = nil
            defaults.set(remaining, forKey: projects)
        } else {
            defaults.removeObject(forKey: key)
            defaults.removeObject(forKey: projects)
        }
    }
    #endif
}

struct SkillChange {
    enum Kind: String { case added, removed, modified, permission, link }
    let kind: Kind
    let path: String
    let before: SkillFile?
    let after: SkillFile?

    static func compare(_ skill: SkillSnapshot, with record: SkillRecord) -> [SkillChange] {
        var prior: [String: SkillFile] = [:]
        for file in record.files { prior[file.path] = file }
        var changes: [SkillChange] = []
        for file in skill.files {
            let old = prior.removeValue(forKey: file.path)
            let kind: Kind
            if let old {
                if old.kind != file.kind || old.hash != file.hash || old.size != file.size {
                    kind = old.kind == .link || file.kind == .link ? .link : .modified
                } else if old.executable != file.executable { kind = .permission }
                else { continue }
            } else { kind = .added }
            changes.append(.init(kind: kind, path: file.path, before: old, after: file))
        }
        if skill.complete {
            for file in prior.values { changes.append(.init(kind: .removed, path: file.path, before: file, after: nil)) }
        }
        return changes.sorted { $0.path < $1.path }
    }
}

struct SkillAssessment {
    var state: CheckState
    var added = false
    var changes: [SkillChange] = []
    var signals: [SkillSignal]
    var previous: [SkillSignal] = []

    init(_ skill: SkillSnapshot, record: SkillRecords.Entry, automaticCommands: [Agent: SourceStatus] = [:]) {
        signals = skill.signals
        state = skill.complete ? .normal : .unknown
        switch record {
        case .invalid, .unrecorded: state = .unknown
        case .missing: added = skill.complete
        case .saved(let prior):
            changes = SkillChange.compare(skill, with: prior)
            let changed = Set(changes.map(\.path))
            signals.removeAll { prior.acknowledged.contains($0.id) && !changed.contains($0.path) }
            previous = prior.signals.filter { old in
                old.id.high && !skill.signals.contains { $0.id == old.id && $0.path == old.path && $0.replacement == old.replacement }
            }
        }
        if !signals.isEmpty || added || !changes.isEmpty { state = .attention }
        if !previous.isEmpty || signals.contains(where: { $0.id.high }) { state = .high }
        state = level(for: skill, automaticCommands: automaticCommands)
    }

    func level(for skill: SkillSnapshot, automaticCommands: [Agent: SourceStatus]) -> CheckState {
        let granted = skill.signals.contains { $0.id == .grantsCommands }
        let automatic = skill.agents.contains { automaticCommands[$0] == .observed(true) }
        let requested = skill.signals.contains { $0.id == .autoRun }
        let escalated = requested && signals.contains {
            $0.id == .grantsCommands || ($0.id == .autoRun && (automatic || granted))
        }
        return escalated ? .high : state
    }
}
