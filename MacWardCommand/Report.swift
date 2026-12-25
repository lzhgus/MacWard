import Foundation

extension SkillRow {
    var comparable: Bool { snapshot.complete && (recordedAt != nil || assessment.added) }
}

// Only these fields cross the command-line and MCP boundaries. Never encode
// engine snapshots, records, evidence, or diff lines in a report.
struct ReportItem: Encodable {
    struct Change: Encodable {
        let kind: String
        let file: String
    }

    struct Signal: Encodable {
        let code: String
        let file: String
        let line: Int?
        let previous: Bool
    }

    let state: String
    let summary: String
    var agent: String?
    var risk: String?
    var scope: String?
    var missing: [String]?
    var check: String?
    var name: String?
    var path: String?
    var complete: Bool?
    var recorded: Bool?
    var automaticCommands: [String: String]?
    var changes: [Change]?
    var signals: [Signal]?

    static let skipped = Self(state: "skipped", summary: "This check is off in MacWard.")

    var text: String {
        let fields = [agent, scope, risk, check, name, path, summary].compactMap { $0 }
        var lines = ["[\(state)] " + fields.joined(separator: " · ")]
        if let missing, !missing.isEmpty { lines.append("  Unknown: " + missing.joined(separator: ", ")) }
        if let automaticCommands {
            for (tool, value) in automaticCommands.sorted(by: { $0.key < $1.key }) {
                lines.append("  \(tool) can run commands without asking: \(value)")
            }
        }
        for signal in signals ?? [] {
            let location = signal.file + (signal.line.map { ":\($0)" } ?? "")
            lines.append("  \(signal.previous ? "Previous " : "")\(signal.code) · \(location)")
        }
        for change in changes ?? [] { lines.append("  \(change.kind) \(change.file)") }
        return lines.joined(separator: "\n")
    }
}

struct CheckReport: Encodable {
    let schemaVersion = 1
    let version: String
    let checkedAt = Date.now.ISO8601Format()
    var complete = true
    var access: [ReportItem] = []
    var system: [ReportItem] = []
    var skills: [ReportItem] = []

    var status: Int32 {
        if (access + system + skills).contains(where: { $0.state == "attention" || $0.state == "high" }) { return 1 }
        return complete ? 0 : 3
    }

    func json() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    func text(color: Bool) -> String {
        var lines: [String] = []
        for (heading, items) in [("AI access", access), ("System", system), ("Skills", skills)] where !items.isEmpty {
            lines.append(heading)
            for item in items {
                let code = item.state == "high" ? 31 : item.state == "attention" ? 33 : 0
                lines.append(color && code != 0 ? "\u{1b}[\(code)m\(item.text)\u{1b}[0m" : item.text)
            }
        }
        if lines.isEmpty && complete { lines.append("Nothing to review.") }
        if !complete { lines.append("Check incomplete.") }
        return lines.joined(separator: "\n")
    }

    mutating func addAccess(_ results: AgentScan.Results?, allowed: AllowedRisks, output: ReportText) {
        guard let results else { access = [.skipped]; return }
        for row in results.rows {
            let scope: String
            switch row.scope {
            case .user: scope = "user"
            case .session: scope = "session"
            case .project: scope = "project"
            }
            let state = row.difference == .stricter ? "stricter" : output.state(row.state, row.reminder, allowed)
            if row.state == .unknown || row.state == .unchecked { complete = false }
            access.append(ReportItem(state: state, summary: output.summary(state, subject: output.risk(row.risk)),
                                     agent: row.agent.command, risk: row.risk.rawValue, scope: scope,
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
        let output = ReportText(home: "")
        for check in SystemCheck.allCases {
            let item = items.first { $0.check == check }
            let skip = !enabled.contains(check) || (check == .stealth && item == nil)
            let state = skip ? "skipped" : output.state(item?.state ?? .unknown, item?.reminder, allowed)
            if state == "unknown" || state == "unchecked" { complete = false }
            system.append(ReportItem(state: state, summary: output.summary(state, subject: output.setting(check)),
                                     check: check.rawValue))
        }
    }
}

struct ReportText {
    let home: String
    var limit = Int.max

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
            .init(code: value.id.rawValue, file: path(value.path), line: value.line, previous: previous)
        }
        let commands = row.commands.map { agent, status in
            (agent.command, status == .observed(true) ? "yes" : status == .observed(false) ? "no" : "unknown")
        }
        let summary: String
        if row.invalid { summary = "The saved record could not be read." }
        else if !row.snapshot.complete { summary = "Some skill files could not be checked." }
        else if assessment.added { summary = "New skill since the last recording." }
        else if row.recordedAt == nil { summary = "No record yet. Run a check in MacWard first." }
        else if !assessment.changes.isEmpty { summary = "Files changed since the last recording." }
        else if row.pending { summary = "Review the flagged items in MacWard." }
        else { summary = "No changes to review." }
        return ReportItem(state: row.state.rawValue, summary: summary,
                          name: name(row), path: path(row.id),
                          complete: row.comparable, recorded: row.recordedAt != nil,
                          automaticCommands: Dictionary(uniqueKeysWithValues: commands),
                          changes: assessment.changes.map { .init(kind: $0.kind.rawValue, file: path($0.path)) },
                          signals: assessment.signals.map { signal($0, previous: false) } +
                              assessment.previous.map { signal($0, previous: true) })
    }

    func state(_ state: CheckState, _ reminder: Reminder?, _ allowed: AllowedRisks) -> String {
        allowed.state(reminder) == .allowed ? "allowed" : state.rawValue
    }

    func summary(_ state: String, subject: String) -> String {
        switch state {
        case "high": "Warning for \(subject)."
        case "attention": "Review \(subject)."
        case "allowed": "You allowed this risk for \(subject)."
        case "stricter": "The project restricts \(subject)."
        case "normal": "No issue found with \(subject)."
        case "skipped": "Skipped \(subject)."
        default: "Could not verify \(subject)."
        }
    }

    func risk(_ risk: Risk) -> String {
        switch risk {
        case .administrator: "administrator access"
        case .freshPackage: "newly published packages"
        case .cloudCredential: "cloud account keys"
        case .sshLogin: "SSH access"
        }
    }

    func setting(_ check: SystemCheck) -> String {
        switch check {
        case .disk: "FileVault"
        case .login: "automatic login"
        case .sip: "System Integrity Protection"
        case .gate: "Gatekeeper"
        case .remote: "Remote Login"
        case .screen: "Screen Sharing"
        case .files: "File Sharing"
        case .download: "update downloads"
        case .install: "macOS update installation"
        case .security: "security updates"
        case .store: "App Store updates"
        case .wake: "the password delay after sleep"
        case .firewall: "the firewall"
        case .stealth: "stealth mode"
        case .printing: "printer sharing"
        case .drop: "AirDrop"
        case .airplay: "AirPlay Receiver"
        case .strength: "SSH key strength"
        case .forwarding: "SSH agent forwarding"
        case .hostCheck: "SSH host verification"
        }
    }
}
