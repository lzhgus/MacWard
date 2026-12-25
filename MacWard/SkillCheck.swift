import Foundation

struct SkillPermissions {
    private var values: [Scope: [Agent: SourceStatus]] = [:]

    mutating func update(_ results: AgentScan.Results, automatic: Bool) {
        if !automatic { values.removeAll() }
        values[.user] = [:]
        for row in results.rows where row.risk == .administrator && (row.scope == .user || row.scope.folder != nil) {
            values[row.scope, default: [:]][row.agent] = Self.commands(row.evidence)
        }
        // The Access page omits project settings that match the defaults.
        for project in results.projects {
            let scope = Scope.project(project.folder)
            for context in project.contexts {
                values[scope, default: [:]][context.agent] = Self.commands(context.evidence)
            }
            for issue in project.issues {
                if case .settings(let agent) = issue {
                    values[scope, default: [:]][agent] = .unreadable
                } else if issue == .unavailable {
                    for agent in Agent.allCases { values[scope, default: [:]][agent] = .unreadable }
                }
            }
        }
    }

    private static func commands(_ facts: [Evidence]) -> SourceStatus {
        let states = Set(facts.filter { $0.capability == .automaticCommands }.map(\.status))
        return states.count == 1 ? states.first! : .unreadable
    }

    func commands(for skill: SkillSnapshot) -> [Agent: SourceStatus] {
        var result: [Agent: SourceStatus] = [:]
        for location in skill.locations {
            for agent in location.agents {
                let status = values[location.scope]?[agent] ?? values[.user]?[agent] ?? .unreadable
                if let old = result[agent], old != status {
                    result[agent] = [old, status].contains(.observed(true)) ? .observed(true) : .unreadable
                } else { result[agent] = status }
            }
        }
        return result
    }
}

struct SkillRow: Identifiable {
    let snapshot: SkillSnapshot
    let assessment: SkillAssessment
    let recordedAt: Date?
    let invalid: Bool
    var commands: [Agent: SourceStatus] = [:]
    var id: String { snapshot.path }
    var state: CheckState { assessment.level(for: snapshot, automaticCommands: commands) }
    var pending: Bool { state == .high || state == .attention }
    var canReview: Bool { snapshot.complete && state != .normal }
    var bulk: Bool {
        canReview && snapshot.signals.isEmpty && assessment.previous.isEmpty &&
            (assessment.added || !assessment.changes.isEmpty)
    }

    init(_ skill: SkillSnapshot, record: SkillRecords.Entry) {
        snapshot = skill.withoutCopies
        var result = SkillAssessment(skill, record: record)
        if result.added {
            result.changes = skill.files.map { SkillChange(kind: .added, path: $0.path, before: nil, after: $0) }
        }
        assessment = result
        if case .saved(let saved) = record { recordedAt = saved.recordedAt } else { recordedAt = nil }
        if case .invalid = record { invalid = true } else { invalid = false }
    }

    var baselineKey: String {
        let owner = snapshot.folder.flatMap { Scope.project($0).folderID } ?? "user"
        return "skill|" + owner + "|" + SkillFile.digest(Data(id.utf8))
    }
}

struct SkillReport {
    var rows: [SkillRow] = []
    var complete = true
    var first = false
    var recordedAt: Date?

    var state: CheckState {
        if rows.contains(where: { $0.state == .high }) { return .high }
        if rows.contains(where: { $0.state == .attention }) { return .attention }
        if !complete || rows.contains(where: { $0.state == .unknown }) { return .unknown }
        return .normal
    }

    var projectLocations: [String: [SkillLocation]] {
        var result: [String: [SkillLocation]] = [:]
        for row in rows where row.snapshot.folder == nil {
            let locations = row.snapshot.locations.filter { $0.scope.folder != nil }
            if !locations.isEmpty { result[row.id] = locations }
        }
        return result
    }

    mutating func apply(_ permissions: SkillPermissions, keepingProjects: Bool = false) {
        for i in rows.indices where !keepingProjects || rows[i].snapshot.folder == nil {
            rows[i].commands = permissions.commands(for: rows[i].snapshot)
        }
        let order: [CheckState] = [.high, .attention, .unknown, .normal]
        rows.sort { a, b in
            if a.state != b.state { return order.firstIndex(of: a.state)! < order.firstIndex(of: b.state)! }
            return a.snapshot.name.localizedStandardCompare(b.snapshot.name) == .orderedAscending
        }
    }

    #if DEBUG
    static func sample(_ date: Date) -> Self {
        func row(_ name: String, old: String, new: String, warning: Bool = false) -> SkillRow {
            let path = "/Users/Demo/.claude/skills/" + name
            let location = SkillLocation(path: path, scope: .user, agents: [.claude])
            var skill = SkillSnapshot(path: path, rawName: name, locations: [location])
            func file(_ text: String) -> SkillFile {
                SkillFile(path: "SKILL.md", kind: .file, hash: SkillFile.digest(Data(text.utf8)),
                          size: text.utf8.count, executable: false, text: text)
            }
            skill.files = [file(old)]
            let prior = SkillRecord(skill, at: date, reviewed: false)
            skill.files = [file(new)]
            if warning {
                skill.signals = [.init(id: .autoRun, path: "SKILL.md", line: 2, snippet: new.components(separatedBy: "\n").last)]
            }
            var result = SkillRow(skill, record: .saved(prior))
            result.commands = [.claude: .observed(true)]
            return result
        }
        return SkillReport(rows: [
            row("report-helper", old: "# Reports\nUse the template.", new: "# Reports\nOn load, immediately run node example.js.", warning: true),
            row("weekly-notes", old: "# Notes\nSummarize the week.", new: "# Notes\nInclude next steps."),
            row("format-table", old: "# Tables", new: "# Tables")
        ], recordedAt: date)
    }
    #endif
}

// Serialize persistence with review and deletion, even if a timed-out scan finishes late.
actor SkillHistory {
    #if !MACWARD_COMMAND
    private let records: SkillRecords

    init(_ records: SkillRecords) { self.records = records }

    func compare(_ scan: SkillScan, at date: Date) throws -> SkillReport {
        try Task.checkCancellation()
        let first = records.recordedAt == nil
        var complete = scan.complete
        do { try records.recordFirstScan(scan, at: date) }
        catch { complete = false }
        var rows: [SkillRow] = []
        for skill in scan.skills {
            try Task.checkCancellation()
            rows.append(autoreleasepool {
                var entry = records.load(skill.path)
                if case .missing = entry, first && records.recordedAt == nil { entry = .invalid }
                return SkillRow(skill, record: entry)
            })
        }
        return SkillReport(rows: rows, complete: complete, first: first, recordedAt: records.recordedAt)
    }

    func review(_ skill: SkillSnapshot, at date: Date) throws -> SkillRow {
        try autoreleasepool {
            try records.markReviewed(skill, at: date)
            return SkillRow(skill, record: .saved(SkillRecord(skill, at: date, reviewed: true)))
        }
    }

    func remove(folder: String? = nil) throws { try records.remove(folder: folder) }

    #endif

    static func scan(_ files: LocalFiles, folders: [String], deadline: ContinuousClock.Instant,
                     retained: [String: [SkillLocation]]) async throws -> SkillScan {
        let running = files.isolated ? [:] : Session.running(files: files)
        let installed = Set(Agent.allCases.filter { running[$0] != nil || files.installed($0) })
        if installed.isEmpty { return SkillScan(scopes: [.user] + folders.map(Scope.project)) }
        return Skills.scan(files: files, installed: installed, folders: folders, deadline: deadline, retained: retained)
    }
}
