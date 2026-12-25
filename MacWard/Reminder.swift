import Foundation

enum ReminderState { case active, allowed, changed }

// Only closed categories and numeric summaries are persisted, never display text or source locations.
struct Reminder: Codable {
    enum Condition: Int, Codable { case absent, unknown, present }

    let subject: String
    let method: String
    let warning: Bool
    var conditions: [String: Condition] = [:]
    var keys: [String: Int] = [:]
    var minutes: [String: Double] = [:]
    var wakeSeconds = 0

    func covers(_ current: Reminder) -> Bool {
        guard subject == current.subject, method == current.method, warning || !current.warning,
              wakeSeconds >= current.wakeSeconds else { return false }
        for (target, count) in current.keys where count > (keys[target] ?? 0) { return false }
        for (key, value) in current.conditions {
            guard let saved = conditions[key], saved.rawValue >= value.rawValue else { return false }
        }
        for (key, wait) in current.minutes {
            guard let saved = minutes[key], wait >= saved else { return false }
        }
        return true
    }
}

extension Session.Flag {
    var reminderMethod: String {
        switch self {
        case .pi, .gemini, .grok, .agy: return key
        case .bypass: return "skip"
        case .auto: return "review"
        case .claudeMode(let mode): return mode ?? "settings"
        case .uncertain: return "unknown"
        case .codex(let sandbox, let approval, let reviewer):
            let access = sandbox == "danger-full-access" ? "full" : sandbox == "workspace-write" ? "write" :
                sandbox == "read-only" ? "read" : "default"
            let request = approval == "never" ? "none" : approval == "on-request" ? "ask" : "default"
            let review = reviewer == "auto_review" ? "ai" : reviewer == "user" ? "person" : "default"
            return [access, request, review].joined(separator: "-")
        }
    }
}

extension Tool {
    var reminder: Reminder? {
        guard finding?.difference != .stricter, state == .high || state == .attention else { return nil }
        let agent = finding?.agent.rawValue ?? "sample"
        let kind = scope.folderID.map { "project-" + $0 } ?? (currentProcess ? "session" : "user")
        var record = Reminder(subject: "\(agent)|\(risk.rawValue)|\(kind)",
                              method: finding?.sessionFlag?.reminderMethod ?? "", warning: state == .high)
        for fact in finding?.evidence ?? [] {
            let target: String
            switch fact.target {
            case Source.Path.aws.rawValue: target = "aws"
            case Source.Path.gcloud.rawValue: target = "gcloud"
            case "npm": target = "npm"
            case "pnpm": target = "pnpm"
            default: target = ""
            }
            let id = target + "|" + fact.capability.rawValue
            let value: Reminder.Condition = fact.status == .observed(true) ? .present :
                fact.status == .observed(false) ? .absent : .unknown
            if let old = record.conditions[id], old != value { record.conditions[id] = .unknown }
            else { record.conditions[id] = value }
            if let count = fact.source.keyCount { record.keys["ssh"] = count }
            if fact.capability == .plaintextCloudSecret && fact.status == .observed(true) {
                record.keys[target, default: 0] += 1
            }
            if let wait = fact.source.minutes { record.minutes[target] = wait }
            if fact.source.partial { record.conditions[id + "|partial"] = .unknown }
        }
        return record
    }
}

extension SystemItem {
    var reminder: Reminder? {
        guard state == .attention || state == .high else { return nil }
        var record = Reminder(subject: "system|\(id)|user", method: "", warning: state == .high)
        if check == .wake {
            if case .seconds(let seconds) = value { record.wakeSeconds = seconds }
            else if value == .off { record.wakeSeconds = Int.max }
        }
        for key in failures { record.conditions[key] = .present }
        return record
    }
}

struct AllowedRisks: Codable {
    let version: Int
    var records: [Reminder]

    static func load(_ defaults: UserDefaults) -> AllowedRisks {
        guard let data = defaults.data(forKey: "allowedRisks"),
              let saved = try? JSONDecoder().decode(Self.self, from: data), saved.version == 1 else {
            return Self(version: 1, records: [])
        }
        var migrated = saved
        // v1 order: download, install, critical, system files, automatic checks.
        // Automatic checks share the download row. App Store updates were never covered.
        migrated.records = saved.records.flatMap { record -> [Reminder] in
            guard record.subject == "system|updates|user" else { return [record] }
            var result: [Reminder] = []
            var index = 0
            for check in [SystemCheck.download, .install, .security] {
                var reminder = Reminder(subject: "system|\(check.rawValue)|user", method: "", warning: false)
                for key in check.updateKeys {
                    if record.conditions["update\(index)"] == .present { reminder.conditions[key] = .present }
                    index += 1
                }
                if check == .download, record.conditions["update4"] == .present {
                    reminder.conditions[SystemCheck.automaticCheck] = .present
                }
                if !reminder.conditions.isEmpty { result.append(reminder) }
            }
            return result
        }
        return migrated
    }

    func state(_ current: Reminder?) -> ReminderState {
        guard let current else { return .active }
        if records.contains(where: { $0.covers(current) }) { return .allowed }
        return records.contains { $0.subject == current.subject && $0.method == current.method } ? .changed : .active
    }

    mutating func toggle(_ current: Reminder, defaults: UserDefaults?) {
        let restore = state(current) == .allowed
        records.removeAll { $0.subject == current.subject && $0.method == current.method }
        if !restore { records.append(current) }
        if let defaults, let data = try? JSONEncoder().encode(self) {
            defaults.set(data, forKey: "allowedRisks")
        }
    }
}

// Only the risk category, scope and severity survive a restart. An unreadable
// result cannot establish recovery. Muted and paused results still advance the baseline.
struct IssueBaseline {
    private(set) var levels: [String: Int]?
    init(_ saved: [String: Int]? = nil) {
        if let saved, saved.values.allSatisfy({ $0 == 1 || $0 == 2 }) { levels = saved }
    }

    mutating func removeProject(_ folder: String) {
        guard let id = Scope.project(folder).folderID else { return }
        levels = levels?.filter { !$0.key.hasPrefix(id + "|") && !$0.key.hasPrefix("skill|" + id + "|") }
    }

    mutating func clearSkills(_ row: SkillRow? = nil) {
        if let row { levels?[row.baselineKey] = nil }
        else { levels = levels?.filter { !$0.key.hasPrefix("skill|") } }
    }

    mutating func compare(tools: [Tool], settings: [SystemItem], allowed: AllowedRisks,
                          checkedProjects: Set<String> = [], sessionsChecked: Bool = false,
                          skills: SkillReport? = nil, automatic: Bool = false) -> Int {
        let previous = levels
        var next = previous ?? [:]
        // Several sessions can share a key. Only the highest level participates,
        // with an active reminder winning a tie over a muted one.
        var current: [String: (level: Int, notify: Bool)] = [:]
        func record(_ key: String, _ state: CheckState, _ reminder: Reminder?) {
            let unresolved = state == .unknown || state == .unchecked
            let level = reminder.map { $0.warning ? 2 : 1 } ?? (unresolved ? previous?[key] ?? 0 : 0)
            let notify = reminder != nil && allowed.state(reminder) != .allowed
            if let old = current[key], old.level > level || (old.level == level && old.notify) { return }
            current[key] = (level, notify)
        }
        // Project scans only return differences. A complete scan with no
        // difference clears an earlier finding for that folder.
        if sessionsChecked { next = next.filter { !$0.key.hasPrefix("session|") } }
        for folder in checkedProjects {
            next = next.filter { !$0.key.hasPrefix(folder + "|") }
        }
        for tool in tools where tool.finding != nil {
            let agent = switch tool.finding?.agent {
            case .claude: "1"
            case .codex, nil: "2"
            case .pi: "3"
            case .gemini: "4"
            case .grok: "5"
            case .agy: "6"
            }
            let scope = tool.scope.folderID ?? (tool.currentProcess ? "session" : "user")
            let method = tool.finding?.sessionFlag?.reminderMethod ?? ""
            record("\(scope)|\(agent)|\(tool.risk.rawValue)|\(method)", tool.state, tool.reminder)
        }
        for item in settings {
            record(item.id, item.state, item.reminder)
        }
        var count = 0
        for (key, result) in current {
            if let previous, result.notify, result.level > previous[key, default: 0] { count += 1 }
            next[key] = result.level == 0 ? nil : result.level
        }
        if let skills {
            if skills.complete {
                next = next.filter { !$0.key.hasPrefix(automatic ? "skill|user|" : "skill|") }
            }
            var fresh = false
            for row in skills.rows where !automatic || row.snapshot.folder == nil {
                let key = row.baselineKey
                if row.state == .unknown { next[key] = previous?[key]; continue }
                let level = row.state == .high ? 2 : row.state == .attention ? 1 : 0
                if let previous, level > previous[key, default: 0] { fresh = true }
                next[key] = level == 0 ? nil : level
            }
            if fresh && !skills.first { count += 1 }
        }
        levels = next
        return count
    }
}
