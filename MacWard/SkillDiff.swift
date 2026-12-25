import Foundation

struct SkillDiff {
    struct Line: Equatable {
        enum Kind: Equatable { case removed, added, context, folded(Int) }
        let kind: Kind
        var text = ""
        var command = false
        var hosts: [String] = []
    }

    let before: Int?
    let after: Int?
    let newExecutable: Bool
    var lines: [Line]?

    // Consume one /name/ segment per match. \G resumes exactly where the
    // preceding segment ended, without growing ICU's backtracking stack.
    private static let command = try! NSRegularExpression(pattern: #"(?i)(?:^|[\s`;$|&>]|\G)(?:(/[\w.-]+/)|(?:node|python[0-9.]*|bash|sh|zsh|npx|npm|pnpm|bun|deno|curl|wget|sudo|osascript|git|chmod|exec|eval|pip3?)\b)|^[\s]*\./[\S]+"#)
    private static let url = try! NSRegularExpression(pattern: #"(?i)\bhttps?://(?:[^/\s@]+@)?(\[[0-9a-f:]+\]|[\w.-]+)"#)

    private static func hasCommand(_ text: String, range: NSRange) -> Bool {
        var found = false
        command.enumerateMatches(in: text, range: range) { match, _, stop in
            guard let match, match.range(at: 1).location == NSNotFound else { return }
            found = true
            stop.pointee = true
        }
        return found
    }

    private static func added(_ text: String) -> Line {
        let range = NSRange(text.startIndex..., in: text)
        let hosts = url.matches(in: text, range: range).compactMap { match -> String? in
            guard let part = Range(match.range(at: 1), in: text) else { return nil }
            return SkillRules.visible(String(text[part]))
        }
        return Line(kind: .added, text: SkillRules.visible(text),
                    command: hasCommand(text, range: range), hosts: hosts)
    }

    // Split on the LF byte so that CR survives, including on the last line.
    private static func split(_ file: SkillFile?) -> [Data]? {
        guard let file else { return [] }
        guard let text = file.text else { return nil }
        if text.isEmpty { return [] }
        let rows = Data(text.utf8).split(separator: 10, maxSplits: 4001, omittingEmptySubsequences: false)
        guard rows.count <= 4000 || (rows.count == 4001 && rows.last?.isEmpty == true) else { return nil }
        return rows
    }

    nonisolated static func compute(_ change: SkillChange) async throws -> SkillDiff {
        try Task.checkCancellation()
        let wasExecutable = change.before?.kind == .file && change.before?.executable == true
        let executable = change.after?.kind == .file && change.after?.executable == true && !wasExecutable
        var diff = SkillDiff(before: change.before?.size, after: change.after?.size, newExecutable: executable)
        guard let old = split(change.before), let new = split(change.after) else { return diff }
        let edits = new.difference(from: old)
        try Task.checkCancellation()
        var removed = Set<Int>(), inserted = Set<Int>()
        for edit in edits {
            switch edit {
            case .remove(let i, _, _): removed.insert(i)
            case .insert(let i, _, _): inserted.insert(i)
            }
        }
        var i = 0, j = 0
        var lines: [Line] = []
        while i < old.count || j < new.count {
            try Task.checkCancellation()
            if removed.contains(i) {
                lines.append(.init(kind: .removed, text: SkillRules.visible(String(decoding: old[i], as: UTF8.self))))
                i += 1
            } else if inserted.contains(j) {
                lines.append(added(String(decoding: new[j], as: UTF8.self)))
                j += 1
            } else {
                let start = i
                while i < old.count && j < new.count && !removed.contains(i) && !inserted.contains(j) {
                    i += 1
                    j += 1
                }
                let left = lines.isEmpty ? start : min(i, start + 2)
                let right = i == old.count && j == new.count ? i : max(left, i - 2)
                for index in start..<left {
                    lines.append(.init(kind: .context, text: SkillRules.visible(String(decoding: old[index], as: UTF8.self))))
                }
                if right > left { lines.append(.init(kind: .folded(right - left))) }
                for index in right..<i {
                    lines.append(.init(kind: .context, text: SkillRules.visible(String(decoding: old[index], as: UTF8.self))))
                }
            }
        }
        diff.lines = lines
        return diff
    }
}
