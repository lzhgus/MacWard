import Foundation

struct SkillDiff {
    struct Line: Equatable {
        enum Kind: Equatable { case removed, added, context, folded(Int) }
        let kind: Kind
        var text = ""
        var command = false
        var hosts: [String] = []
        var oldNumber: Int?
        var newNumber: Int?
        var highlights: [Range<String.Index>] = []
        var folded: [Line] = []
        var missingNewline = false
    }

    let before: Int?
    let after: Int?
    let newExecutable: Bool
    var lines: [Line]?
    var counts: Counts?

    struct Counts: Equatable {
        let additions: Int
        let removals: Int
    }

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

    // The terminal prints LF-separated fields, including a trailing empty field.
    // In the viewer the LF belongs to the preceding line, including for comparison.
    private static func split(_ file: SkillFile?, display: Bool) -> [Data]? {
        guard let file else { return [] }
        guard let text = file.text else { return nil }
        if text.isEmpty { return [] }
        let data = Data(text.utf8)
        var rows = data.split(separator: 10, maxSplits: 4001, omittingEmptySubsequences: false)
        guard rows.count <= 4000 || (rows.count == 4001 && rows.last?.isEmpty == true) else { return nil }
        if display {
            if rows.last?.isEmpty == true { rows.removeLast() }
            for i in rows.indices where rows[i].endIndex < data.endIndex {
                rows[i] = data[rows[i].startIndex...rows[i].endIndex]
            }
        }
        return rows
    }

    // One queue per selection bounds work even when many file headers appear at once.
    actor Viewer {
        func preferred(in changes: [SkillChange]) throws -> String? {
            for change in changes where change.kind != .permission {
                try Task.checkCancellation()
                if let old = split(change.before, display: true), let new = split(change.after, display: true),
                   !old.isEmpty || !new.isEmpty {
                    return change.path
                }
            }
            return nil
        }

        func diff(_ change: SkillChange, expanded: Bool) throws -> SkillDiff {
            try build(change, mode: expanded ? .detail : .counts)
        }
    }

    nonisolated static func compute(_ change: SkillChange) async throws -> SkillDiff {
        try build(change, mode: .terminal)
    }

    private enum Mode { case terminal, counts, detail }

    private static func build(_ change: SkillChange, mode: Mode) throws -> SkillDiff {
        try Task.checkCancellation()
        let wasExecutable = change.before?.kind == .file && change.before?.executable == true
        let executable = change.after?.kind == .file && change.after?.executable == true && !wasExecutable
        var diff = SkillDiff(before: change.before?.size, after: change.after?.size, newExecutable: executable)
        guard mode == .terminal || change.kind != .permission,
              let old = split(change.before, display: mode != .terminal),
              let new = split(change.after, display: mode != .terminal) else { return diff }

        var removed = Set<Int>(), inserted = Set<Int>()
        if mode != .terminal && Set(old).isDisjoint(with: new) {
            // A complete rewrite needs no edit search.
            removed = Set(old.indices)
            inserted = Set(new.indices)
        } else {
            for edit in new.difference(from: old) {
                switch edit {
                case .remove(let i, _, _): removed.insert(i)
                case .insert(let i, _, _): inserted.insert(i)
                }
            }
        }
        try Task.checkCancellation()
        if !inserted.isEmpty || !removed.isEmpty {
            diff.counts = Counts(additions: inserted.count, removals: removed.count)
        }
        guard mode != .counts else { return diff }

        func text(_ row: Data) -> String {
            String(decoding: row.last == 10 ? row.dropLast() : row, as: UTF8.self)
        }
        let endingChanged = mode == .detail && !old.isEmpty && !new.isEmpty &&
            (old.last?.last == 10) != (new.last?.last == 10)
        var i = 0, j = 0
        var lines: [Line] = []
        while i < old.count || j < new.count {
            try Task.checkCancellation()
            if removed.contains(i) || inserted.contains(j) {
                var pair = lines.count
                while removed.contains(i) {
                    try Task.checkCancellation()
                    lines.append(Line(kind: .removed, text: SkillRules.visible(text(old[i])), oldNumber: i + 1,
                                      missingNewline: endingChanged && old[i].last != 10))
                    i += 1
                }
                let end = lines.count
                while inserted.contains(j) {
                    try Task.checkCancellation()
                    var line = added(text(new[j]))
                    line.newNumber = j + 1
                    line.missingNewline = endingChanged && new[j].last != 10
                    if mode == .detail && pair < end {
                        highlight(&lines[pair], &line)
                        pair += 1
                    }
                    lines.append(line)
                    j += 1
                }
            } else {
                let start = i
                while i < old.count && j < new.count && !removed.contains(i) && !inserted.contains(j) {
                    i += 1
                    j += 1
                }
                func context(_ index: Int) throws -> Line {
                    try Task.checkCancellation()
                    return Line(kind: .context, text: SkillRules.visible(text(old[index])),
                                oldNumber: index + 1, newNumber: index + 1 + j - i)
                }
                let left = lines.isEmpty ? start : min(i, start + 2)
                let right = i == old.count && j == new.count ? i : max(left, i - 2)
                lines += try (start..<left).map(context)
                if right > left {
                    var fold = Line(kind: .folded(right - left))
                    if mode == .detail { fold.folded = try (left..<right).map(context) }
                    lines.append(fold)
                }
                lines += try (right..<i).map(context)
            }
        }
        diff.lines = lines
        return diff
    }

    // Keep visible escapes and grapheme clusters intact. Unspaced scripts such as
    // Han fall through to one grapheme per token.
    private static let token = try! NSRegularExpression(pattern: #"⟨U\+[0-9A-F]{4,6}⟩|[\p{Latin}\p{M}\p{N}_]+|\s+|\X"#)

    private static func words(_ text: String) -> [Substring]? {
        guard text.utf8.count <= 1024 else { return nil }
        let matches = token.matches(in: text, range: NSRange(text.startIndex..., in: text))
        guard matches.count <= 128 else { return nil }
        return matches.compactMap { match in
            Range(match.range, in: text).map { text[$0] }
        }
    }

    private static func highlight(_ old: inout Line, _ new: inout Line) {
        guard let a = words(old.text), let b = words(new.text) else { return }
        let edits = b.difference(from: a)
        // Spaces and punctuation alone must not make two unrelated lines look similar.
        func significant(_ word: Substring) -> Bool {
            word.first.map { !$0.isWhitespace && !$0.isPunctuation } ?? false
        }
        let total = a.filter(significant).count + b.filter(significant).count
        var changed = 0
        for edit in edits {
            switch edit {
            case .remove(_, let word, _), .insert(_, let word, _):
                if significant(word) { changed += 1 }
            }
        }
        guard total > 0, changed * 2 <= total else { return }
        for edit in edits {
            switch edit {
            case .remove(let i, _, _): old.highlights.append(a[i].startIndex..<a[i].endIndex)
            case .insert(let i, _, _): new.highlights.append(b[i].startIndex..<b[i].endIndex)
            }
        }
        old.highlights.reverse()
    }
}
