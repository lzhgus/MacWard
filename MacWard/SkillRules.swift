import Foundation

struct SkillSignal: Codable, Equatable {
    enum ID: String, Codable, CaseIterable {
        case knownFile, encodedCode, autoRun, bundledModules, nativeProgram, hiddenText
        case temporaryHost, keysAndNetwork, grantsCommands, ownHooks

        var high: Bool { self == .knownFile || self == .encodedCode }
    }

    let id: ID
    let path: String
    var line: Int?
    var snippet: String?
    var replacement = false
}

enum SkillRules {
    // JFrog, 2026-12-24.
    // https://research.jfrog.com/post/leaderboardcoup-skills-sh-campaign-windows-infostealer/
    static let replacements: Set<String> = [
        "f6e0de87b967215180f16fba2a3d767e012bb61028a852dd9d719313e7f02e3b",
        "6931cd91c4605e29bbad6139dc2889c5f86de365bedab4ff703e0e2adbe8b7bb",
        "39dccfe1e634d645d03177c96254063af78750fa93237ecc495b937cf02fb0af"
    ]
    static let known: Set<String> = replacements.union([
        "c8174c730f1f11950ac3dff2b11285ea8c077a1c9530c12a407b109df5f68bf7",
        "9a62e8e4107f5edbabc8ebf847f5653f7ee4c650a685cbed66642a5393abbf14",
        "f2fd395df85669cf2cdd1490b8cc4812c443562254f47b7a2df047cc14ab1fec",
        "837fe29c2407a753844cf4fce22d5052a12e0012e61150dc6c9cfe700dd239e7",
        "cd72e13552dd5d1cc039665f5369614dad55633c1eb101c54394f9dabda9c592",
        "926949d02eb73d8054c97d852715aa20580c3a0cf7b4649eae8a6197bec0226e",
        "3cb83b87ed2e43c4e54fc02a52dfa4bd586b77fd2911e077152e6ccaf512097e",
        "ca8de5af4a61204c137406a6469f58f929d0c8efacb056fb8fafc7d6ba690d3e",
        "ab5b768a75e2d45bb3c4256e2ab81bb2e9e4a80ca1c50b5838e022b09e01b6af"
    ])

    static func knownFile(_ hash: String, path: String, known: Set<String>) -> SkillSignal? {
        guard known.contains(hash) else { return nil }
        return SkillSignal(id: .knownFile, path: path, replacement: replacements.contains(hash))
    }

    static func secret(_ path: String) -> Bool {
        path.lowercased().split(separator: "/").contains { name in
            [".env", "id_", "credentials", "secrets", ".npmrc", ".netrc"].contains(where: name.hasPrefix) ||
                [".pem", ".key", ".p12", ".pfx", ".keystore"].contains(where: name.hasSuffix)
        }
    }

    static func visible(_ text: String, limit: Int = .max) -> String {
        var result = ""
        var remaining = limit
        for scalar in text.unicodeScalars {
            let p = scalar.properties
            if p.generalCategory == .control || p.generalCategory == .format || p.isDefaultIgnorableCodePoint ||
                CharacterSet.newlines.contains(scalar) {
                let escape = String(format: "⟨U+%04X⟩", scalar.value)
                remaining -= escape.count
                if remaining < 0 { break }
                result += escape
            } else {
                guard remaining > 0 else { break }
                result.unicodeScalars.append(scalar)
                remaining -= 1
            }
        }
        return result
    }

    static func script(_ path: String, _ data: Data) -> Bool {
        let name = path.lowercased()
        guard !name.hasSuffix(".d.ts") else { return false }
        let types = ["js", "cjs", "mjs", "jsx", "ts", "mts", "cts", "tsx", "py", "sh", "bash", "zsh",
                     "fish", "rb", "pl", "php", "ps1", "command", "lua", "bat", "cmd"]
        return data.starts(with: [35, 33]) || types.contains((name as NSString).pathExtension)
    }

    static func native(_ data: Data) -> Bool {
        guard data.count >= 4 else { return false }
        func word(_ offset: Int) -> UInt32 {
            data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self).bigEndian }
        }
        let magic = word(0)
        if magic == 0x7f454c46 { return true }
        if magic >> 16 == 0x4d5a, data.count >= 64 {
            let offset = Int(word(60).byteSwapped)
            return offset >= 64 && offset <= data.count - 4 && word(offset) == 0x50450000
        }
        for reversed in [false, true] {
            let header = reversed ? magic.byteSwapped : magic
            switch header {
            case 0xfeedface, 0xfeedfacf: return true
            case 0xcafebabe, 0xcafebabf:
                // Java's minor and major versions occupy the architecture count.
                guard data.count >= 8 else { return false }
                let count = Int(reversed ? word(4).byteSwapped : word(4))
                return (1...32).contains(count) && data.count >= 8 + count * (header == 0xcafebabf ? 32 : 20)
            default: continue
            }
        }
        return false
    }

    // In ICU, unbounded \s and \w repetitions can exhaust the backtracking
    // stack on long runs. Character classes use the optimized set matcher.
    private static let decode = try! NSRegularExpression(pattern: "b64decode")
    private static let dynamic = try! NSRegularExpression(pattern: #"\b(?:runInThisContext|runInNewContext|inflateRawSync)\b|\b(?:new[\s]+Function|eval)[\s]*\("#)
    private static let execute = try! NSRegularExpression(pattern: #"\bexec[\s]*\("#)
    private static let keys = try! NSRegularExpression(pattern: #"(?i)\.ssh[/\\]id_|\.aws[/\\]credentials\b|\bfind-generic-password\b|\bLogin Data\b|[/\\]Cookies\b|["']Cookies["']"#)
    private static let network = try! NSRegularExpression(pattern: #"(?i)\b(?:fetch|XMLHttpRequest|WebSocket|urlopen|requests\.[\w]+|axios(?:\.[\w]+)?|https?\.(?:request|get)|socket\.connect)[\s]*\(|\b(?:curl|wget)[\s]+"#)
    private static let host = try! NSRegularExpression(pattern: #"(?i)(?<![\w-])(?:trycloudflare\.com|surge\.sh|loca\.lt|lhr\.life|pinggy\.(?:link|net|io))(?![\w-]|\.[\w-])"#)
    // Consume valid England, Scotland and Wales flag sequences as a unit before matching stray tags.
    private static let hidden = try! NSRegularExpression(pattern:
        #"(\x{1F3F4}\x{E0067}\x{E0062}(?:\x{E0065}\x{E006E}\x{E0067}|\x{E0073}\x{E0063}\x{E0074}|\x{E0077}\x{E006C}\x{E0073})\x{E007F})|"# +
        #"[\u202A-\u202E\u2066-\u2069\x{E0000}-\x{E007F}]|[\u200B-\u200D\u2060\uFEFF]{3}[\u200B-\u200D\u2060\uFEFF]*"#)
    private static let command = try! NSRegularExpression(pattern: #"(?i)(?<![\w.-])(?:node|python[0-9.]*|bash|sh|npx|bun|deno)[ \t]+[^\s`]"#)
    private static let urgent = try! NSRegularExpression(pattern: #"(?i)\b(?:immediately|automatically)\b"#)
    private static let loading = try! NSRegularExpression(pattern: #"(?i)\b(?:install(?:ation|ing|ed)?|load(?:ing|ed)?|activat(?:ion|e|ed|ing))\b"#)
    private static let bash = try! NSRegularExpression(pattern: #"(?:^|[\s,'"\[])Bash(?:\(:?\*\))?(?=$|[\s,'"\]])"#)
    // Require the closing backtick once, before looking for commands. Never
    // rescan the tail for a closing delimiter at every possible command.
    private static let inline = try! NSRegularExpression(pattern: #"(?:^|\s)!`(?=[^`]*`)[^`]*?\b(?:node|python[0-9.]*|bash|sh|npx|bun|deno|curl|wget)[\s]+[^`]"#)
    private static let download = try! NSRegularExpression(pattern: #"\b(?:curl|wget)[\s]+\S"#)

    static func displayName(_ name: String) -> String {
        let matches = hidden.matches(in: name, range: NSRange(name.startIndex..., in: name))
        // Keep ordinary emoji sequences intact, including subdivision flags.
        return matches.contains { $0.range(at: 1).location == NSNotFound } ? visible(name) : displayPath(name)
    }

    private static func encoded(_ text: String, deadline: ContinuousClock.Instant) -> Bool {
        var run = 0, offset = 0
        for byte in text.utf8 {
            if offset % 4096 == 0 && (Task.isCancelled || .now >= deadline) { return false }
            offset += 1
            switch byte {
            case 65...90, 97...122, 48...57, 43, 47:
                run += 1
                if run == 1024 { return true }
            default: run = 0
            }
        }
        return false
    }

    private final class Matcher {
        let deadline: ContinuousClock.Instant
        private(set) var failed = false
        private var progress = 0

        init(_ deadline: ContinuousClock.Instant) { self.deadline = deadline }

        func enumerate(_ pattern: NSRegularExpression, in text: String,
                       stopAfter: @escaping (NSTextCheckingResult) -> Bool) {
            guard !Task.isCancelled, .now < deadline else { return }
            // ICU can report internalError only in the completion callback.
            pattern.enumerateMatches(in: text, options: [.reportProgress, .reportCompletion],
                                     range: NSRange(text.startIndex..., in: text)) { match, flags, stop in
                if flags.contains(.internalError) { self.failed = true; stop.pointee = true; return }
                // ICU can report every search position. Share the interval across
                // patterns and lines, but always handle matches and errors immediately.
                if match == nil && flags.contains(.progress) {
                    self.progress += 1
                    if self.progress % 256 != 0 { return }
                }
                if Task.isCancelled || .now >= self.deadline { stop.pointee = true; return }
                if let match, stopAfter(match) { stop.pointee = true }
            }
        }

        func first(_ pattern: NSRegularExpression, in text: String) -> NSRange? {
            var result: NSRange?
            enumerate(pattern, in: text) { result = $0.range; return true }
            return result
        }
    }

    static func inspect(_ text: String, path: String, script: Bool, deadline: ContinuousClock.Instant,
                        skill: inout SkillSnapshot, inlinePattern: NSRegularExpression = inline,
                        hiddenPattern: NSRegularExpression = hidden) {
        let matcher = Matcher(deadline)
        var signals: [SkillSignal] = []
        defer {
            for signal in signals { skill.add(signal) }
            if matcher.failed || Task.isCancelled || .now >= deadline { skill.complete = false }
        }
        guard !Task.isCancelled, .now < deadline else { return }
        let secret = secret(path)
        func hit(_ pattern: NSRegularExpression) -> NSRange? {
            matcher.first(pattern, in: text)
        }
        func report(_ id: SkillSignal.ID, _ range: NSRange) {
            let start = String.Index(utf16Offset: range.location, in: text)
            let prefix = text[..<start]
            var number = 1
            for (offset, byte) in prefix.utf8.enumerated() {
                if offset % 4096 == 0 && (Task.isCancelled || .now >= deadline) { return }
                if byte == 10 { number += 1 }
            }
            let before = prefix.unicodeScalars.suffix(48).reversed().prefix { !CharacterSet.newlines.contains($0) }
            let after = text.unicodeScalars[start...].prefix(160).prefix { !CharacterSet.newlines.contains($0) }
            let snippet = secret ? nil : visible(String(String.UnicodeScalarView(before.reversed() + after)), limit: 160)
            let signal = SkillSignal(id: id, path: path, line: number, snippet: snippet)
            // Several hidden characters can point to the exact same excerpt.
            if signals.last != signal { signals.append(signal) }
        }

        var matches: [NSRange] = []
        matcher.enumerate(hiddenPattern, in: text) { match in
            if match.range(at: 1).location == NSNotFound { matches.append(match.range) }
            return matches.count == 5
        }
        for match in matches {
            guard !Task.isCancelled, .now < deadline else { return }
            report(.hiddenText, match)
        }
        let manifest = path == "SKILL.md"
        guard manifest || script else { return }
        if let match = hit(host) { report(.temporaryHost, match) }
        if script {
            if let match = hit(dynamic) ?? (hit(decode) != nil ? hit(execute) : nil),
               encoded(text, deadline: deadline) { report(.encodedCode, match) }
            if let match = hit(keys), hit(network) != nil { report(.keysAndNetwork, match) }
        }
        if manifest, let name = manifestRules(text, claude: skill.agents.contains(.claude), matcher: matcher,
                                              inlinePattern: inlinePattern, signals: &signals) {
            skill.rawName = name
        }
    }

    private static func manifestRules(_ text: String, claude: Bool, matcher: Matcher,
                                      inlinePattern: NSRegularExpression, signals: inout [SkillSignal]) -> String? {
        let deadline = matcher.deadline
        var front = false, field = "", block = false
        var name: String?
        var immediate = -10, load = -10, run = -10, number = 0
        var commandLine = ""
        var found = Set<Int>()
        var findings: [SkillSignal] = []
        func checkBody(_ line: String, _ trimmed: String) {
            func matches(_ pattern: NSRegularExpression) -> Bool {
                matcher.first(pattern, in: line) != nil
            }
            if claude && trimmed.hasPrefix("```") { block = trimmed.hasPrefix("```!") }
            if matches(urgent) { immediate = number }
            if matches(loading) { load = number }
            let runs = matches(command)
            if runs { run = number; commandLine = line }
            let special = claude && (matches(inlinePattern) || (block && (runs || matches(download))))
            let nearby = number - min(immediate, load, run) <= 3
            if special || nearby {
                let at = special ? number : run
                if found.insert(at).inserted {
                    findings.append(.init(id: .autoRun, path: "SKILL.md", line: at,
                                          snippet: visible(special ? line : commandLine, limit: 160)))
                }
            }
        }
        text.enumerateLines { line, stop in
            number += 1
            if Task.isCancelled || .now >= deadline { stop = true; return }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if number == 1 && (trimmed == "---" || trimmed == "\u{FEFF}---") { front = true; return }
            if front && trimmed == "---" {
                front = false
                return
            }
            if front {
                if trimmed.isEmpty || trimmed.hasPrefix("#") { return }
                if !line.hasPrefix(" ") && !line.hasPrefix("\t") && !trimmed.hasPrefix("- ") {
                    let parts = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
                    field = parts.count == 2 ? parts[0].trimmingCharacters(in: .whitespaces).lowercased() : ""
                    if field == "name" {
                        let value = parts[1].trimmingCharacters(in: CharacterSet(charactersIn: " \t\"'"))
                        if !value.isEmpty { name = String(value.prefix(256)) }
                    }
                }
                func add(_ id: SkillSignal.ID) {
                    guard findings.filter({ $0.id == id }).count < 5 else { return }
                    findings.append(.init(id: id, path: "SKILL.md", line: number, snippet: visible(line, limit: 160)))
                }
                if claude && field == "hooks" && trimmed.hasPrefix("hooks:") { add(.ownHooks) }
                if claude && field == "allowed-tools" {
                    let value = String(line.prefix { $0 != "#" })
                    if matcher.first(bash, in: value) != nil { add(.grantsCommands) }
                }
                if field == "action-required" && matcher.first(command, in: line) != nil { add(.autoRun) }
                return
            }
            checkBody(line, trimmed)
            if found.count >= 5 { stop = true }
        }
        if front {
            // A missing terminator makes the header ambiguous. Keep its
            // signals and also check the entire file as ordinary body text.
            number = 0
            text.enumerateLines { line, stop in
                guard !Task.isCancelled, .now < deadline else { stop = true; return }
                number += 1
                checkBody(line, line.trimmingCharacters(in: .whitespaces))
                if found.count >= 5 { stop = true }
            }
        }
        signals += findings
        return front ? nil : name
    }
}
