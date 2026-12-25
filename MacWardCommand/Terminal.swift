import Foundation

extension CheckReport {
    func text(color: Bool, all: Bool = false) -> String {
        let counts = counts
        var blocks: [String] = []
        let groups = [
            ("high", "Warnings", 31), ("attention", "To review", 33), ("unknown", "Not verified", 0),
            ("normal", "Normal", 0), ("allowed", "Allowed", 0), ("skipped", "Skipped", 0),
            ("stricter", "More restrictive project settings", 0)
        ]
        let rows = ReportItem.groupSessions(items.filter { item in
            all || (["high", "attention", "unknown"].contains(item.state) && !item.untracked)
        })
        for (state, title, code) in groups {
            let group = rows.filter { $0.state == state }
            guard !group.isEmpty else { continue }
            let heading = color && code != 0 ? "\u{1b}[\(code)m\(title)\u{1b}[0m" : title
            blocks.append(([heading] + group.map { $0.description() }).joined(separator: "\n"))
        }

        let unrecorded = skills.filter { $0.needsBaseline == true }.count
        if unrecorded > 0 {
            let noun = unrecorded == 1 ? "skill" : "skills"
            let found = skills.count == unrecorded ? "\(unrecorded) \(noun) found. No record yet."
                : "\(unrecorded) \(noun) without a record."
            blocks.append(wrapped(found + " Run a check in MacWard to track changes."))
        }
        var totals: [String] = []
        if !complete { totals.append("Check incomplete.") }
        if !all {
            var other = ["normal", "skipped", "allowed"].map { "\(counts[$0, default: 0]) \($0)" }
            if let stricter = counts["stricter"], stricter > 0 { other.append("\(stricter) more restrictive") }
            totals.append(other.joined(separator: ", ") + ".")
        }
        let high = counts["high", default: 0]
        let warning = high == 1 ? "1 warning" : "\(high) warnings"
        totals.append("\(warning), \(counts["attention", default: 0]) to review, \(counts["unknown", default: 0]) not verified. Open MacWard for details.")
        blocks.append(totals.joined(separator: "\n"))
        return blocks.joined(separator: "\n\n")
    }
}

extension ReportItem {
    // The scanner already groups sessions with identical options. Different
    // options can still lead to identical findings for an individual risk.
    static func groupSessions(_ items: [Self]) -> [Self] {
        var indices: [Self: Int] = [:]
        var result: [Self] = []
        for item in items {
            if item.scope == "session" {
                var key = item
                key.sessionCount = nil
                if let index = indices[key] {
                    result[index].sessionCount = (result[index].sessionCount ?? 1) + (item.sessionCount ?? 1)
                    continue
                }
                indices[key] = result.count
            }
            result.append(item)
        }
        return result
    }

    func description(includeChanges: Bool = true) -> String {
        func product(_ code: String) -> String {
            Agent.allCases.first { $0.command == code }?.rawValue ?? "AI tool"
        }
        var labels: [String] = []
        if let agent { labels.append(product(agent)) }
        if let risk, let label = Risk(rawValue: risk)?.label { labels.append(label) }
        switch scope {
        case "session":
            let count = sessionCount ?? 1
            labels.append(count == 1 ? "running session" : "\(count) running sessions")
        case "user": labels.append("default settings")
        case "project": labels.append(path ?? "project folder")
        default: break
        }
        if let name, let path { labels += ["Skill \(name)", path] }
        var lines: [String] = []
        if !labels.isEmpty { lines.append(wrapped(labels.joined(separator: " · "), indent: 2)) }
        if needsBaseline != true {
            lines.append(wrapped(summary, indent: labels.isEmpty ? 2 : 4))
        }
        let gaps = (missing ?? []).compactMap { Capability(rawValue: $0)?.label }
        if !gaps.isEmpty { lines.append(wrapped("Could not verify " + gaps.joined(separator: ", ") + ".", indent: 4)) }
        for signal in signals ?? [] {
            let location = signal.file + (signal.line.map { ":\($0)" } ?? "")
            lines.append(wrapped("\(signal.previous ? "Previously flagged · " : "")\(signal.summary) · \(location)", indent: 4))
        }
        if needsBaseline == true && !includeChanges {
            lines.append(wrapped(Self.baselineMessage, indent: 4))
        }
        for (code, value) in (toolRunsCommandsWithoutAsking ?? [:]).sorted(by: { $0.key < $1.key }) {
            let tool = product(code)
            let message = value == "unknown" ? "Could not verify command approval in \(tool) settings."
                : "Tool settings · \(tool) \(value == "yes" ? "can" : "can’t") run commands without asking."
            lines.append(wrapped(message, indent: 4))
        }
        if includeChanges {
            for change in changes ?? [] {
                let label = SkillChange.Kind(rawValue: change.kind)?.label ?? "Changed"
                lines.append(wrapped("\(label) \(change.file)", indent: 4))
            }
        }
        return lines.joined(separator: "\n")
    }
}

// Wrap at word boundaries and split long paths only when necessary.
// Use two columns for wide characters even in a non-UTF-8 terminal locale.
private func wrapped(_ text: String, indent: Int = 0) -> String {
    let padding = String(repeating: " ", count: indent)
    let width = 80 - indent
    var lines: [String] = []
    var line = ""
    var used = 0
    for word in text.split(separator: " ", omittingEmptySubsequences: false) {
        if !line.isEmpty {
            if used + 1 + word.reduce(0, { $0 + columns($1) }) > width {
                lines.append(padding + line)
                line = ""
                used = 0
            } else {
                line += " "
                used += 1
            }
        }
        for character in word {
            let size = columns(character)
            if used + size > width {
                lines.append(padding + line)
                line = ""
                used = 0
            }
            line.append(character)
            used += size
        }
    }
    lines.append(padding + line)
    return lines.joined(separator: "\n")
}

private func columns(_ character: Character) -> Int {
    guard let first = character.unicodeScalars.first else { return 0 }
    switch first.value {
    case 0x1100...0x115f, 0x2e80...0xa4cf, 0xac00...0xd7a3, 0xf900...0xfaff,
         0xfe10...0xfe6f, 0xff01...0xff60, 0x1f300...0x1faff, 0x20000...0x3fffd: return 2
    default: return 1
    }
}
