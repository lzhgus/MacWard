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

extension Finding {
    var reminder: Reminder? {
        guard difference != .stricter, state == .high || state == .attention else { return nil }
        let currentProcess: Bool
        if case .session = scope { currentProcess = true } else { currentProcess = false }
        let kind = scope.folderID.map { "project-" + $0 } ?? (currentProcess ? "session" : "user")
        var record = Reminder(subject: "\(agent.rawValue)|\(risk.rawValue)|\(kind)",
                              method: sessionFlag?.reminderMethod ?? "", warning: state == .high)
        for fact in evidence {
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

    #if !MACWARD_COMMAND
    mutating func toggle(_ current: Reminder, defaults: UserDefaults?) {
        let restore = state(current) == .allowed
        records.removeAll { $0.subject == current.subject && $0.method == current.method }
        if !restore { records.append(current) }
        if let defaults, let data = try? JSONEncoder().encode(self) {
            defaults.set(data, forKey: "allowedRisks")
        }
    }
    #endif
}
