import Foundation

enum Fix: String, CaseIterable {
    case claude, npm, pnpm
    var file: Source.Path { self == .claude ? .claude : self == .npm ? .npmrc : .pnpmrc }
    var value: String { self == .claude ? "default" : self == .npm ? "1" : "1440" }
    var ageKey: String { self == .pnpm ? "minimum-release-age" : "min-release-age" }
    var otherInstaller: Fix { self == .pnpm ? .npm : .pnpm }
    var key: String { "undo.v1." + rawValue }
}

enum FixError: Error {
    case broadGrant, sandboxGrant, bothGrants, npmrcOverride, invalidOverride, invalidNpmrc, invalidWait, unknownVersion, version, readOnly
    case invalid, unsafe, metadata, changed, replaced, write, overridden
}

struct DirectoryID: Codable, Equatable {
    let device: dev_t
    let inode: ino_t

    init(_ info: stat) {
        device = info.st_dev
        inode = info.st_ino
    }
}

// Never retain a document or an arbitrary string in the undo record.
struct FixRecord: Codable, Equatable {
    let previous: String?
    let created: Bool
    let addedObject: Bool
    var createdDirectory: DirectoryID?
}

struct ConfigEdit {
    let record: FixRecord
    let output: Data?

    static func jsonSettings(_ data: Data) throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw FixError.invalid }
        var document = Document()
        try document.scanJSON(data, editing: false)
        return object
    }

    init(_ fix: Fix, input: Data?, undo: FixRecord?) throws {
        let bytes = input ?? Data(fix == .claude ? "{}".utf8 : "".utf8)
        guard String(data: bytes, encoding: .utf8) != nil, !bytes.contains(0) else { throw FixError.invalid }
        if undo != nil && (input == nil || bytes.allSatisfy({ [9, 10, 13, 32].contains($0) })) {
            throw FixError.changed
        }
        let document = try Document(fix, bytes)
        let old = document.value
        if let undo {
            guard old == fix.value else { throw FixError.replaced }
            record = undo
        } else {
            record = FixRecord(previous: old, created: input == nil, addedObject: document.addObject)
        }
        let replacement = undo == nil ? fix.value : record.previous
        var result = bytes
        if let replacement {
            if fix == .claude {
                guard ClaudePolicy.modes.contains(replacement)
                else { throw FixError.invalid }
            } else {
                guard replacement.wholeMatch(of: #/[0-9]{1,7}(?:\.[0-9]{1,8})?/#) != nil else { throw FixError.invalid }
            }
            var text = replacement
            if old == nil {
                if fix == .claude {
                    let line = document.line
                    let colon = line.isEmpty ? ":" : ": "
                    text = "\"defaultMode\"\(colon)\"\(text)\""
                    if document.addObject {
                        let inner = line.isEmpty ? "" : line + document.indent
                        text = "\"permissions\"\(colon){\(inner)\(text)\(line)}"
                    }
                    text = (document.needsComma ? "," : "") + line + text
                } else {
                    text = fix.ageKey + "=" + text + (bytes.range(of: Data([13, 10])) == nil ? "\n" : "\r\n")
                }
            }
            result.replaceSubrange(document.slot, with: text.utf8)
        } else {
            guard let removal = document.remove else { throw FixError.invalid }
            result.removeSubrange(record.addedObject ? document.removeObject ?? removal : removal)
        }
        guard result.count <= LocalFiles.limit else { throw FixError.invalid }
        let checked = try Document(fix, result)
        guard checked.value == replacement, checked.other == document.other else { throw FixError.invalid }
        output = undo?.created == true && checked.empty ? nil : result
    }
}

private struct Document {
    var value: String?
    var slot = 0..<0
    var remove: Range<Int>?
    var removeObject: Range<Int>?
    var needsComma = false
    var line = ""
    var indent = "  "
    var addObject = false
    var other = NSDictionary()
    var empty = false

    init() {}

    init(_ fix: Fix, _ data: Data) throws {
        if fix != .claude { try rc(fix, data); return }
        guard var object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              var permissions = (object["permissions"] ?? [:]) as? [String: Any] else { throw FixError.invalid }
        empty = object.isEmpty
        addObject = object["permissions"] == nil
        if let mode = permissions.removeValue(forKey: "defaultMode") {
            guard let mode = mode as? String, ClaudePolicy.modes.contains(mode)
            else { throw FixError.invalid }
            value = mode
        }
        if permissions.isEmpty { object.removeValue(forKey: "permissions") }
        else { object["permissions"] = permissions }
        other = object as NSDictionary
        try scanJSON(data, editing: true)
    }

    mutating func scanJSON(_ data: Data, editing: Bool) throws {
        // Foundation validates the JSON. Walk the original UTF-8 to locate edits and reject duplicate keys.
        var i = 0
        func space() { while i < data.count && [9, 10, 13, 32].contains(data[i]) { i += 1 } }
        func stringEnd() throws {
            guard i < data.count, data[i] == 34 else { throw FixError.invalid }
            i += 1
            while i < data.count {
                if data[i] == 34 { i += 1; return }
                i += data[i] == 92 ? 2 : 1
            }
            throw FixError.invalid
        }
        func walk(_ depth: Int, permissions: Bool = false) throws {
            guard depth < 96, i < data.count else { throw FixError.invalid }
            if data[i] == 34 { try stringEnd(); return }
            let dict = data[i] == 123
            if !dict && data[i] != 91 {
                while i < data.count && ![44, 93, 125, 9, 10, 13, 32].contains(data[i]) { i += 1 }
                return
            }
            let end: UInt8 = dict ? 125 : 93
            i += 1
            let opening = i
            space()
            let leading = data[opening..<i]
            let multiline = leading.contains(10)
            if depth == 0, let lf = leading.lastIndex(of: 10), i > lf + 1 {
                indent = String(decoding: leading[(lf + 1)...], as: UTF8.self)
            }
            var lastValue = opening
            var keys = Set<String>()
            var comma: Int?
            while i < data.count && data[i] != end {
                let start = i
                var key = ""
                if dict {
                    try stringEnd()
                    guard let decoded = try? JSONDecoder().decode(String.self, from: data[start..<i]),
                          keys.insert(decoded).inserted else { throw FixError.invalid }
                    key = decoded
                    space()
                    guard i < data.count && data[i] == 58 else { throw FixError.invalid }
                    i += 1
                    space()
                }
                let offset = i
                let inner = depth == 0 && key == "permissions"
                try walk(depth + 1, permissions: inner)
                let finish = i
                lastValue = finish
                space()
                guard i < data.count else { throw FixError.invalid }
                let next = data[i] == 44
                let soleMultiline = comma == nil && !next && data[finish..<i].contains(10)
                let range = (comma ?? (soleMultiline ? opening : start))..<(comma == nil && next ? i + 1 : finish)
                if inner && self.value != nil && self.other["permissions"] == nil { removeObject = range }
                if editing && permissions && key == "defaultMode" {
                    guard let value, finish >= offset + 2, data[(offset + 1)..<(finish - 1)].elementsEqual(value.utf8)
                    else { throw FixError.invalid }
                    slot = (offset + 1)..<(finish - 1)
                    remove = range
                }
                if !next { break }
                comma = i
                i += 1
                space()
                guard i < data.count, data[i] != end else { throw FixError.invalid }
            }
            guard i < data.count, data[i] == end else { throw FixError.invalid }
            if editing && value == nil && (permissions || (depth == 0 && addObject)) {
                slot = lastValue..<lastValue
                needsComma = !keys.isEmpty
                if multiline, let lf = leading.lastIndex(of: 10) {
                    line = leading.contains(13) ? "\r\n" : "\n"
                    line += String(decoding: leading[(lf + 1)...], as: UTF8.self)
                    if keys.isEmpty { line += indent }
                }
            }
            i += 1
        }
        space()
        try walk(0)
        space()
        guard i == data.count else { throw FixError.invalid }
    }

    private mutating func rc(_ fix: Fix, _ data: Data) throws {
        for i in data.indices where data[i] == 13 {
            guard i + 1 < data.count, data[i + 1] == 10 else { throw FixError.invalid }
        }
        var rest = [String: Data]()
        for line in data.split(separator: 10) {
            let body = line.drop(while: { $0 == 32 || $0 == 9 })
            guard let first = body.first, ![13, 35, 59].contains(first) else { continue }
            guard let equal = body.firstIndex(of: 61) else { throw FixError.invalid }
            let key = String(decoding: body[..<equal], as: UTF8.self).trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty, !key.hasPrefix("["), !key.contains("\""), !key.contains("'"),
                  !key.contains("\\"), !key.contains("$"), !key.contains("#"), !key.contains(";"),
                  rest.updateValue(Data(line), forKey: key) == nil else { throw FixError.invalid }
            if (fix == .npm && key == "before") || key.hasPrefix(fix.ageKey + "-exclude") { throw FixError.overridden }
            guard key == fix.ageKey else {
                if key.hasPrefix(fix.ageKey + "[") { throw FixError.invalid }
                continue
            }
            let raw = line[(equal + 1)...].prefix { $0 != 59 && $0 != 35 && $0 != 13 }
            var start = raw.startIndex, end = raw.endIndex
            while start < end && [9, 32].contains(raw[start]) { start += 1 }
            while start < end && [9, 32].contains(raw[end - 1]) { end -= 1 }
            if end - start >= 2 && [34, 39].contains(raw[start]) && raw[start] == raw[end - 1] {
                start += 1
                end -= 1
            }
            let number = String(decoding: raw[start..<end], as: UTF8.self)
            guard number.wholeMatch(of: #/[0-9]{1,7}(?:\.[0-9]{1,8})?/#) != nil else { throw FixError.invalidWait }
            value = number
            slot = start..<end
            let tail = line[end...].drop(while: { [9, 32, 34, 39, 13].contains($0) })
            remove = line.startIndex..<(tail.isEmpty ? min(line.endIndex + 1, data.count) : tail.startIndex)
        }
        rest.removeValue(forKey: fix.ageKey)
        other = rest as NSDictionary
        empty = data.allSatisfy { [9, 10, 13, 32].contains($0) }
    }
}
