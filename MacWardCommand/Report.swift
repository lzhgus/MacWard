import Foundation

extension SkillRow {
    var comparable: Bool { snapshot.complete && (recordedAt != nil || assessment.added) }
}

// Only these fields cross the command-line and MCP boundaries. Never encode
// engine snapshots, records, evidence, or diff lines in a report.
struct ReportItem: Encodable, Hashable {
    struct Change: Encodable, Hashable {
        let kind: String
        let file: String
    }

    struct Signal: Encodable, Hashable {
        let code: String
        let summary: String
        let file: String
        let line: Int?
        let previous: Bool

        init(_ id: SkillSignal.ID, file: String, line: Int?, previous: Bool) {
            code = id.rawValue
            summary = id.label
            self.file = file
            self.line = line
            self.previous = previous
        }
    }

    static let baselineMessage = "No record yet. Run a check in MacWard first."

    let state: String
    let summary: String
    var agent: String?
    var risk: String?
    var scope: String?
    var sessionCount: Int?
    var concerns: [String]?
    var missing: [String]?
    var check: String?
    var value: String?
    var seconds: Int?
    var name: String?
    var path: String?
    var complete: Bool?
    var recorded: Bool?
    var needsBaseline: Bool?
    var toolRunsCommandsWithoutAsking: [String: String]?
    var changes: [Change]?
    var signals: [Signal]?
    var omittedChanges: Int?
    var omittedSignals: Int?

    static func skipped(_ name: String) -> Self {
        Self(state: "skipped", summary: "\(name) is off in MacWard.")
    }

    var untracked: Bool { needsBaseline == true && signals?.isEmpty == true }
}

struct CheckReport {
    static let states = ["high", "attention", "unknown", "normal", "allowed", "skipped", "stricter"]
    let version: String
    var skillsRecorded = false
    let checkedAt = Date.now.ISO8601Format()
    var complete = true
    var access: [ReportItem] = []
    var system: [ReportItem] = []
    var skills: [ReportItem] = []

    var items: [ReportItem] { access + system + skills }

    var counts: [String: Int] {
        var counts = Dictionary(uniqueKeysWithValues: Self.states.map { ($0, 0) })
        for item in items { counts[item.state, default: 0] += 1 }
        return counts
    }

    var status: Int32 {
        if items.contains(where: { $0.state == "attention" || $0.state == "high" }) { return 1 }
        return complete ? 0 : 3
    }

    enum Delivery { case cli, mcp, selectedSkill }

    func json(for delivery: Delivery = .cli) throws -> Data {
        struct Output: Encodable {
            let schemaVersion = 1
            let version: String
            let checkedAt: String
            let complete: Bool
            let counts: [String: Int]
            let skillsRecorded: Bool
            let access, system, skills: [ReportItem]
            let omitted: Int?
        }
        func visible(_ rows: [ReportItem]) -> [ReportItem] {
            guard delivery == .mcp else { return rows }
            return rows.filter { $0.state != "normal" && !$0.untracked }
        }
        let tools = visible(access), settings = visible(system), changes = visible(skills)
        let omitted = items.count - tools.count - settings.count - changes.count
        let output = Output(version: version, checkedAt: checkedAt, complete: complete, counts: counts,
                            skillsRecorded: skillsRecorded, access: tools, system: settings,
                            skills: changes, omitted: delivery == .cli ? nil : omitted)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(output)
    }

    mutating func addAccess(_ results: AgentScan.Results?, allowed: AllowedRisks, output: ReportText) {
        guard let results else { access = [.skipped("AI Access")]; return }
        for row in results.rows {
            let scope: String
            switch row.scope {
            case .user: scope = "user"
            case .session: scope = "session"
            case .project: scope = "project"
            }
            let state = row.difference == .stricter ? "stricter" : ReportText.state(row.state, row.reminder, allowed)
            if row.state == .unknown || row.state == .unchecked { complete = false }
            access.append(ReportItem(state: state, summary: row.commandSummary,
                                     agent: row.agent.command, risk: row.risk.rawValue, scope: scope,
                                     sessionCount: row.sessionCount, concerns: row.concerns.map(\.rawValue),
                                     missing: row.missing.map(\.rawValue), path: row.scope.folder.map(output.path)))
        }
        for project in results.projects where project.root.incomplete || !project.issues.isEmpty {
            complete = false
            access.append(ReportItem(state: "unknown", summary: "Some project settings could not be checked.",
                                     scope: "project", path: output.path(project.folder)))
        }
        if !results.uncheckedTools.isEmpty || results.claudeVersionMissing {
            complete = false
            access.append(ReportItem(state: "unknown", summary: "Some AI tools or versions could not be verified."))
        }
    }

    mutating func addSystem(_ items: [SystemItem], enabled: Set<SystemCheck>, allowed: AllowedRisks) {
        for check in SystemCheck.allCases {
            let item = items.first { $0.check == check }
            if !enabled.contains(check) || (check == .stealth && item == nil) {
                system.append(ReportItem(state: "skipped", summary: "Skipped \(check.label).",
                                         check: check.rawValue, value: "skipped"))
                continue
            }
            let result = item ?? SystemItem(check, .unavailable, .unknown)
            let state = ReportText.state(result.state, result.reminder, allowed)
            if state == "unknown" { complete = false }
            let seconds: Int? = if case .seconds(let delay) = result.value { delay } else { nil }
            system.append(ReportItem(state: state, summary: result.commandSummary, check: check.rawValue,
                                     value: result.value.code, seconds: seconds))
        }
    }
}

struct ReportText {
    static let detailLimit = 50
    let home: String
    var mcp = false
    private var limit: Int { mcp ? 200 : .max }

    func path(_ value: String) -> String {
        let local = value == home || value.hasPrefix(home + "/") ? "~" + value.dropFirst(home.count) : value
        return SkillRules.visible(local, limit: limit)
    }

    func name(_ row: SkillRow) -> String {
        SkillRules.visible(row.snapshot.name, limit: limit)
    }

    func skill(_ row: SkillRow) -> ReportItem {
        let assessment = row.assessment
        func signal(_ value: SkillSignal, previous: Bool) -> ReportItem.Signal {
            .init(value.id, file: path(value.path), line: value.line, previous: previous)
        }
        let limit = mcp ? Self.detailLimit : Int.max
        let changes = assessment.changes.prefix(limit)
        // Previous signals are always warnings. Reserve their slots before
        // formatting paths, even when the current signals fill the list.
        let previous = assessment.previous.prefix(limit)
        let remaining = limit - previous.count
        var current = assessment.signals
        if current.count > remaining {
            let high = row.state == .high
            func priority(_ id: SkillSignal.ID) -> Int {
                if id.high { return 2 }
                return high && (id == .autoRun || id == .grantsCommands) ? 1 : 0
            }
            current = current.enumerated().sorted { lhs, rhs in
                let left = priority(lhs.element.id), right = priority(rhs.element.id)
                return left == right ? lhs.offset < rhs.offset : left > right
            }.map(\.element)
        }
        let signals = current.prefix(remaining).map { signal($0, previous: false) } +
            previous.map { signal($0, previous: true) }
        let signalCount = current.count + assessment.previous.count
        let commands = row.commands.map { agent, status in
            (agent.command, status == .observed(true) ? "yes" : status == .observed(false) ? "no" : "unknown")
        }
        let needsBaseline = row.snapshot.complete && !row.invalid && row.recordedAt == nil && !assessment.added
        let summary: String
        if row.invalid { summary = "The saved record could not be read." }
        else if !row.snapshot.complete { summary = "Some skill files could not be checked." }
        else if assessment.added { summary = "New skill since the last recording." }
        else if needsBaseline {
            var seen = Set<String>()
            let findings = signals.filter { seen.insert($0.code).inserted }.map { $0.summary + "." }
            summary = (findings + [ReportItem.baselineMessage]).joined(separator: " ")
        }
        else if !assessment.changes.isEmpty { summary = "Files changed since the last recording." }
        else if row.pending { summary = "Review the flagged items in MacWard." }
        else { summary = "No changes to review." }
        return ReportItem(state: row.state.rawValue, summary: summary,
                          name: name(row), path: path(row.id),
                          complete: row.comparable, recorded: row.recordedAt != nil,
                          needsBaseline: needsBaseline, toolRunsCommandsWithoutAsking: Dictionary(uniqueKeysWithValues: commands),
                          changes: changes.map { .init(kind: $0.kind.rawValue, file: path($0.path)) },
                          signals: signals,
                          omittedChanges: mcp ? assessment.changes.count - changes.count : nil,
                          omittedSignals: mcp ? signalCount - signals.count : nil)
    }

    static func state(_ state: CheckState, _ reminder: Reminder?, _ allowed: AllowedRisks) -> String {
        if allowed.state(reminder) == .allowed { return "allowed" }
        return state == .unchecked ? "unknown" : state.rawValue
    }
}
