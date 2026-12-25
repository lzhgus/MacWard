import Foundation

enum SectionID: String, CaseIterable {
    case access, system, skills
}

enum Command: Equatable {
    case help, version, mcp
    case check(Set<SectionID>, projects: [String], json: Bool, all: Bool = false)
    case diff(String)

    static let usage = """
    macward check [--only access,system,skills] [--project PATH]... [--all | --json]
    macward skills [--project PATH]... [--all | --json]
    macward skills diff NAME_OR_PATH
    macward mcp
    macward help | --help | --version

    Read only. Review skills in the MacWard app.
    Exit codes: 0 nothing to review, 1 review needed, 2 error, 3 incomplete.
    """

    init?(_ arguments: [String]) {
        switch arguments {
        case ["help"], ["--help"]: self = .help
        case ["--version"]: self = .version
        case ["mcp"]: self = .mcp
        default:
            guard let first = arguments.first, first == "check" || first == "skills" else { return nil }
            if arguments.starts(with: ["skills", "diff"]) {
                guard arguments.count == 3, !arguments[2].isEmpty, !arguments[2].hasPrefix("--") else { return nil }
                self = .diff(arguments[2])
                return
            }
            var only: Set<SectionID>? = first == "skills" ? [.skills] : nil
            var projects: [String] = []
            var json = false, all = false
            var args = arguments.dropFirst().makeIterator()
            while let option = args.next() {
                switch option {
                case "--only" where only == nil:
                    guard let value = args.next() else { return nil }
                    let names = value.components(separatedBy: ",")
                    let sections = Set(names.compactMap(SectionID.init(rawValue:)))
                    guard sections.count == names.count else { return nil }
                    only = sections
                case "--project":
                    guard let path = args.next(), !path.isEmpty, !path.hasPrefix("--") else { return nil }
                    projects.append(path)
                case "--json" where !json && !all: json = true
                case "--all" where !json && !all: all = true
                default: return nil
                }
            }
            self = .check(only ?? Set(SectionID.allCases), projects: projects, json: json, all: all)
        }
    }
}

struct CommandFailure: Error {
    let message: String
    init(_ message: String) { self.message = message }
}

struct Inspector {
    let files: LocalFiles
    let defaults: UserDefaults
    let version: String

    var timeout: Duration = .seconds(60)

    // A task group would wait for an unresponsive file read even after cancellation.
    func timed<T>(_ operation: @escaping () async throws -> T) async throws -> T {
        let (stream, sink) = AsyncStream<Result<T, Error>>.makeStream()
        let deadline = ContinuousClock.now + timeout
        let failure = CommandFailure("The check timed out.")
        guard timeout > .zero else { throw failure }
        let worker = Task.detached {
            do {
                let result = try await operation()
                sink.yield(.success(result))
            } catch { sink.yield(.failure(error)) }
        }
        let timer = Task.detached {
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            sink.yield(.failure(failure))
        }
        defer { sink.finish(); worker.cancel(); timer.cancel() }
        var iterator = stream.makeAsyncIterator()
        guard let result = await iterator.next() else { throw CancellationError() }
        guard ContinuousClock.now < deadline else { throw failure }
        return try result.get()
    }

    private var disabled: Set<String> { Set(defaults.stringArray(forKey: "disabledChecks") ?? []) }
    private var folders: [String] { defaults.stringArray(forKey: "projectFolders") ?? [] }

    func path(_ input: String) -> String {
        if input.hasPrefix("~/") { return files.home + input.dropFirst() }
        let absolute = input.hasPrefix("/") ? input : FileManager.default.currentDirectoryPath + "/" + input
        let local = absolute.hasPrefix("/tmp/") || absolute.hasPrefix("/var/folders/") ? "/private" + absolute : absolute
        return LocalFiles.normalized(local)
    }

    private func access(_ projects: [String]) async -> AgentScan.Results {
        let source = LocalFiles(home: files.home, isolated: files.isolated, environment: files.environment)
        return await AgentScan.review(files: source, folders: projects)
    }

    private func skills(_ projects: [String], access: AgentScan.Results) async throws -> SkillReport {
        let source = LocalFiles(home: files.home, isolated: files.isolated, environment: files.environment)
        let scan = try await SkillHistory.scan(source, folders: projects, deadline: .now + .seconds(10), retained: [:])
        let records = SkillRecords(files: source, defaults: defaults)
        var report = SkillReport(complete: scan.complete, recordedAt: records.recordedAt)
        for skill in scan.skills {
            try Task.checkCancellation()
            let row = autoreleasepool {
                let entry = records.load(skill.path)
                // Until the app establishes a baseline, absence is not evidence of an addition.
                if case .missing = entry, !records.hasBaseline(skill.locations.first?.scope ?? .user) {
                    return SkillRow(skill, record: .unrecorded)
                }
                return SkillRow(skill, record: entry)
            }
            if !row.comparable { report.complete = false }
            report.rows.append(row)
        }
        var permissions = SkillPermissions()
        permissions.update(access, automatic: false)
        report.apply(permissions)
        return report
    }

    func check(_ sections: Set<SectionID>, projects: [String] = [], mcp: Bool = false,
               skill: String? = nil) async throws -> CheckReport {
        try await timed {
            try await self.inspect(sections, projects: projects, mcp: mcp, skill: skill)
        }
    }

    private func inspect(_ sections: Set<SectionID>, projects: [String], mcp: Bool,
                         skill: String?) async throws -> CheckReport {
        let selected = projects.isEmpty ? folders : projects.map(path)
        var unique = Set<String>()
        let roots = selected.filter { unique.insert($0).inserted }
        let off = disabled
        let allowed = AllowedRisks.load(defaults)
        let inspectSkills = sections.contains(.skills) && !off.contains("skills")
        let inspectAccess = (sections.contains(.access) || inspectSkills) && !off.contains("access")
        let results = inspectAccess ? await access(roots) : .init()
        try Task.checkCancellation()
        let recorded = SkillRecords(files: files, defaults: defaults).recordedAt != nil
        var report = CheckReport(version: version, skillsRecorded: recorded)
        let output = ReportText(home: files.home, limit: mcp ? 200 : .max)
        if sections.contains(.access) {
            report.addAccess(inspectAccess ? results : nil, allowed: allowed, output: output)
        }
        if sections.contains(.system) {
            let enabled = Set(SystemCheck.allCases.filter { !off.contains($0.rawValue) })
            let items = files.isolated ? [] : await MacPosture.checks(enabled: enabled)
            report.addSystem(items, enabled: enabled, allowed: allowed)
        }
        try Task.checkCancellation()
        if inspectSkills {
            let review = try await skills(roots, access: results)
            report.complete = report.complete && review.complete
            report.skills = review.rows.filter { row in
                guard let skill else { return true }
                return output.name(row) == skill || output.path(row.id) == skill
            }.map(output.skill)
            if skill != nil && report.skills.isEmpty {
                throw CommandFailure(review.complete ? "Skill not found." : "Skill not found. The check was incomplete.")
            }
        } else if sections.contains(.skills) {
            if skill != nil { throw CommandFailure("Skill checks are off in MacWard.") }
            report.skills = [.skipped("Skill tracking")]
        }
        return report
    }

    func diff(_ name: String) async throws -> (String, Int32) {
        try await timed { try await self.compare(name) }
    }

    private func compare(_ name: String) async throws -> (String, Int32) {
        guard !disabled.contains("skills") else { return ("[skipped] Skill checks are off.", 0) }
        let results = disabled.contains("access") ? AgentScan.Results() : await access(folders)
        let review = try await skills(folders, access: results)
        let match = path(name)
        let output = ReportText(home: files.home)
        let rows = review.rows.filter { row in
            row.snapshot.name == name || output.name(row) == name || (row.id as NSString).lastPathComponent == name ||
                row.id == match || output.path(row.id) == name || row.snapshot.locations.contains { $0.path == match }
        }
        guard !rows.isEmpty else {
            throw CommandFailure(review.complete ? "Skill not found." : "Skill not found. The check was incomplete.")
        }
        guard rows.count == 1, let row = rows.first else {
            throw CommandFailure("More than one skill matches. Choose a path:\n" + rows.map { output.path($0.id) }.joined(separator: "\n"))
        }
        var lines = [output.skill(row).description(includeChanges: false)]
        for change in row.assessment.changes {
            let diff = try await SkillDiff.compute(change)
            lines.append("\(change.kind.label) \(output.path(change.path))")
            if diff.newExecutable { lines.append("Now executable.") }
            if let content = diff.lines {
                for line in content {
                    switch line.kind {
                    case .added: lines.append("+ " + line.text)
                    case .removed: lines.append("- " + line.text)
                    case .context: lines.append("  " + line.text)
                    case .folded(let count): lines.append("… \(count) unchanged lines")
                    }
                }
            } else {
                lines.append("No text diff available (\(diff.before ?? 0) → \(diff.after ?? 0) bytes).")
            }
        }
        return (lines.joined(separator: "\n"), row.pending ? 1 : (row.comparable ? 0 : 3))
    }
}
