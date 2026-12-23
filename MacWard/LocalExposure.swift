import Foundation

extension LocalFiles {
    // Only retain counts. An unreadable entry cannot erase a confirmed unprotected key.
    func keyEvidence() -> Evidence {
        let path = resolve(.ssh)
        var count = 0, incomplete = false
        func result() -> Evidence {
            var source = Source(.keys, .ssh)
            source.keyCount = count
            source.partial = incomplete
            return Evidence(.unprotectedKey, .user, incomplete && count == 0 ? .unreadable : .observed(count > 0),
                            source: source)
        }
        do {
            guard let fd = try descriptor(path, directory: true) else {
                remember(path, stat())
                return result()
            }
            guard let dir = fdopendir(fd) else { close(fd); throw Failure.blocked }
            defer { closedir(dir) }
            var info = stat()
            guard fstat(fd, &info) == 0 else { throw Failure.blocked }
            remember(path, info)
            var entries = 0
            while true {
                errno = 0
                guard let entry = readdir(dir) else {
                    if errno != 0 { incomplete = true }
                    break
                }
                let name = withUnsafeBytes(of: entry.pointee.d_name) { String(bytes: $0.prefix { $0 != 0 }, encoding: .utf8) }
                guard let name else { incomplete = true; continue }
                if name == "." || name == ".." { continue }
                entries += 1
                guard entries <= 128, !Task.isCancelled else { throw Failure.blocked }
                if name.hasSuffix(".pub") || ["config", "authorized_keys", "authorized_keys2", "known_hosts", "known_hosts.old"].contains(name) { continue }
                let file = path + "/" + name
                guard allowed(file), fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { incomplete = true; continue }
                if info.st_mode & S_IFMT == S_IFLNK { incomplete = true; continue }
                guard info.st_mode & S_IFMT == S_IFREG else { continue }
                do {
                    guard let key = try descriptor(file, directory: false) else { throw Failure.changed }
                    defer { close(key) }
                    var opened = stat()
                    guard fstat(key, &opened) == 0, opened.st_dev == info.st_dev, opened.st_ino == info.st_ino
                    else { throw Failure.changed }
                    remember(file, opened)
                    if try Self.unprotected(key) { count += 1 }
                } catch { incomplete = true }
            }
        } catch { incomplete = true }
        return result()
    }

    // Decode only the envelope through the public algorithm name, never the private section.
    private static func unprotected(_ fd: Int32) throws -> Bool {
        let bytes = UnsafeMutableBufferPointer<UInt8>.allocate(capacity: 1024)
        defer {
            _ = memset_s(bytes.baseAddress!, bytes.count, 0, bytes.count)
            bytes.deallocate()
        }
        // Scan for a PEM marker without retaining a preamble. EOF before a marker is not a key.
        let marker = "-----BEGIN".utf8
        var used = 0, readCount = 0
        while readCount < 1024 {
            let n = Darwin.read(fd, bytes.baseAddress!.advanced(by: used), 1)
            if n == 0 { return false }
            guard n == 1 else { throw Failure.invalid }
            readCount += 1
            used += 1
            if bytes.prefix(used).suffix(marker.count).elementsEqual(marker) { break }
        }
        guard bytes.prefix(used).suffix(marker.count).elementsEqual(marker) else { return false }
        used = marker.count
        for (index, byte) in marker.enumerated() { bytes[index] = byte }
        func next() throws -> UInt8 {
            var byte: UInt8 = 0
            readCount += 1
            guard readCount <= 1024, Darwin.read(fd, &byte, 1) == 1 else { throw Failure.invalid }
            return byte
        }
        while used < 64 {
            let byte = try next()
            if byte == 10 { break }
            if byte != 13 { bytes[used] = byte; used += 1 }
        }
        let header = bytes.prefix(used)
        if header.elementsEqual("-----BEGIN PUBLIC KEY-----".utf8) || header.elementsEqual("-----BEGIN RSA PUBLIC KEY-----".utf8) { return false }
        if header.elementsEqual("-----BEGIN ENCRYPTED PRIVATE KEY-----".utf8) { return false }
        if ["RSA ", "DSA ", "EC ", ""].contains(where: { header.elementsEqual(("-----BEGIN " + $0 + "PRIVATE KEY-----").utf8) }) {
            let first = try next()
            // A DER SEQUENCE starts with 0x30. Its second Base64 character varies with length.
            if first == 77, (65...80).contains(try next()) { return true }
            guard first == 80 else { throw Failure.invalid }
            for byte in "roc-Type: 4,ENCRYPTED".utf8 where try next() != byte { throw Failure.invalid }
            return false
        }
        guard header.elementsEqual("-----BEGIN OPENSSH PRIVATE KEY-----".utf8) else { throw Failure.invalid }
        used = 0
        var offset = 0, bits = 0, buffer: UInt16 = 0
        func take(_ n: Int) throws -> Slice<UnsafeMutableBufferPointer<UInt8>> {
            guard n <= bytes.count - offset else { throw Failure.invalid }
            while used < offset + n {
                let c = try next()
                let digit: UInt8
                switch c {
                case 65...90: digit = c - 65
                case 97...122: digit = c - 71
                case 48...57: digit = c + 4
                case 43: digit = 62
                case 47: digit = 63
                case 10, 13: continue
                default: throw Failure.invalid
                }
                buffer = buffer << 6 | UInt16(digit)
                bits += 6
                if bits >= 8 {
                    bits -= 8
                    bytes[used] = UInt8(truncatingIfNeeded: buffer >> bits)
                    used += 1
                }
            }
            defer { offset += n }
            return bytes[offset..<(offset + n)]
        }
        func length() throws -> Int { try take(4).reduce(0) { $0 * 256 + Int($1) } }
        guard try take(15).elementsEqual("openssh-key-v1\0".utf8) else { throw Failure.invalid }
        let cipher = try take(length())
        if !cipher.elementsEqual("none".utf8) {
            guard ["aes128-ctr", "aes192-ctr", "aes256-ctr", "aes128-cbc", "aes192-cbc", "aes256-cbc",
                   "aes128-gcm@openssh.com", "aes256-gcm@openssh.com", "chacha20-poly1305@openssh.com"]
                .contains(where: { cipher.elementsEqual($0.utf8) }) else { throw Failure.invalid }
            return false
        }
        guard try take(length()).elementsEqual("none".utf8), try length() == 0, try length() == 1 else { throw Failure.invalid }
        let publicSize = try length(), size = try length()
        guard size > 0, publicSize > 4 + size else { throw Failure.invalid }
        let algorithm = try take(size)
        if algorithm.starts(with: "sk-".utf8) { return false }
        guard ["ssh-ed25519", "ssh-rsa", "ssh-dss", "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521"]
            .contains(where: { algorithm.elementsEqual($0.utf8) }) else { throw Failure.invalid }
        return true
    }
}

extension LocalFiles {
    func packageEvidence(bins: [String]? = nil) -> [Evidence] {
        knownVersions.removeAll()
        npmSupported = false
        pnpmSupported = false
        let dirs = bins ?? ["/opt/homebrew/bin", "/usr/local/bin", home + "/.local/bin",
                            home + "/.npm-global/bin", home + "/Library/pnpm", home + "/.local/share/mise/shims"]
        let found: [Evidence] = [Source.Path.npm, .pnpm].compactMap { manager in
            let name = manager.rawValue
            for bin in dirs where allowed(bin) {
                let entry = bin + "/" + name
                var file = entry
                for _ in 0..<8 {
                    guard let target = linkTarget(file) else { break }
                    file = target
                }
                if entry == file {
                    guard let fd = try? descriptor(entry, directory: false) else { continue }
                    close(fd)
                }
                var source = Source(.configuration, manager)
                func fact(_ status: SourceStatus) -> Evidence {
                    Evidence(.noWaitingPeriod, project.map(Scope.project) ?? .user, status, source: source, target: name)
                }
                do {
                    let marker = "/node_modules/" + name + "/"
                    guard let range = file.range(of: marker, options: .backwards),
                          file.hasPrefix(home + "/") || file.hasPrefix("/opt/homebrew/") || file.hasPrefix("/usr/local/"),
                          let bytes = try data(String(file[..<range.upperBound]) + "package.json"),
                          let json = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
                          json["name"] as? String == name, let version = json["version"] as? String,
                          let parts = version.wholeMatch(of: #/([0-9]+)\.([0-9]+)\.[0-9]+/#),
                          let major = Int(parts.1), let minor = Int(parts.2) else { return fact(.unsupported) }
                    knownVersions.insert(name)
                    var paths: [Source.Path]
                    let legacy: Bool
                    if manager == .npm && major <= 11 {
                        paths = [.npmrc]
                        legacy = major < 11 || minor < 10
                        npmSupported = !legacy
                    } else if manager == .pnpm && major <= 12 {
                        paths = major >= 11 ? [.pnpmYAML] : [.npmrc, .pnpmrc]
                        legacy = major < 10 || (major == 10 && minor < 16)
                        pnpmSupported = major == 10 && !legacy
                    } else { return fact(.unsupported) }
                    if project != nil {
                        if manager == .npm { paths.insert(.projectRC, at: 0) }
                        else if !legacy { paths = (major >= 11 ? [.workspace] : [.workspace, .projectRC]) + paths }
                    }
                    do {
                        source = try waitingPeriod(manager, paths, legacy: legacy, excludes: manager == .pnpm || minor >= 17)
                    } catch {
                        if reading == .workspace || reading == .projectRC { source = Source(.configuration, reading) }
                        throw error
                    }
                    if source.partial { return fact(.exceptions) }
                    guard let minutes = source.minutes else { return fact(.unsupported) }
                    return fact(.observed(minutes == 0))
                } catch Failure.symlink { return fact(.symlink) }
                catch Failure.blocked { return fact(.unreadable) }
                catch { return fact(.unsupported) }
            }
            return nil
        }
        if !found.isEmpty { return found }
        for dir in ["/.nvm", "/.volta", "/.fnm", "/.local/share/fnm", "/Library/Application Support/fnm"] {
            if let fd = try? descriptor(home + dir, directory: true) {
                close(fd)
                return [Evidence(.noWaitingPeriod, .user, .unsupported, source: Source(.configuration))]
            }
        }
        return []
    }

    private func waitingPeriod(_ manager: Source.Path, _ paths: [Source.Path], legacy: Bool, excludes: Bool) throws -> Source {
        let npm = manager == .npm
        let modern = paths.contains(.pnpmYAML)
        var source = Source(.defaults, field: npm ? .npmAge : .pnpmAge)
        if legacy && !npm { source.minutes = 0; return source }
        var minutes: Double?, before: Date?, excluded = false, strict: Bool?
        for path in paths {
            let yaml = path == .workspace || path == .pnpmYAML
            let age = npm ? "min-release-age" : yaml ? "minimumReleaseAge" : "minimum-release-age"
            let exclude = age + (yaml ? "Exclude" : "-exclude")
            let hasAge = minutes != nil, hasBefore = before != nil, hasStrict = strict != nil
            guard var data = try read(path) else { continue }
            defer { data.resetBytes(in: data.indices) }
            for raw in data.split(separator: 10) {
                guard !Task.isCancelled else { throw Failure.blocked }
                let pair = raw.split(separator: yaml ? 58 : 61, maxSplits: 1, omittingEmptySubsequences: false)
                let key = String(decoding: pair[0], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                if key.isEmpty || key.hasPrefix("#") || key.hasPrefix(";") { continue }
                if yaml && (key.contains("<<") || key.hasPrefix("{") || key.hasPrefix("&")) { throw Failure.invalid }
                // Highest priority first. A lower layer cannot replace a scalar already read.
                if (hasAge && key == age) || (hasBefore && key == "before") { continue }
                if yaml && key.contains(age) && ![age, exclude, "minimumReleaseAgeStrict",
                    "minimumReleaseAgeIgnoreMissingTime", "minimumReleaseAgeExcludePrune"].contains(key) {
                    throw Failure.invalid
                }
                let strictKey = modern && yaml && key == "minimumReleaseAgeStrict"
                if strictKey && hasStrict { continue }
                let ageKey = !legacy && (key == age || key == exclude || (!yaml && key == exclude + "[]"))
                guard ageKey || strictKey || (npm && key == "before") else { continue }
                guard pair.count == 2, !yaml || (raw.first != 32 && raw.first != 9) else { throw Failure.invalid }
                var value = String(decoding: pair[1].prefix { $0 != 35 && (yaml || $0 != 59) }, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !yaml, let quote = value.first, quote == "\"" || quote == "'", value.count >= 2, value.last == quote {
                    value = String(value.dropFirst().dropLast())
                }
                if strictKey {
                    guard strict == nil, let enabled = Bool(value) else { throw Failure.invalid }
                    strict = enabled
                } else if key == "before" {
                    let iso = ISO8601DateFormatter()
                    let date = iso.date(from: value)
                    iso.formatOptions = [.withFullDate]
                    guard before == nil, let parsed = date ?? iso.date(from: value) else { throw Failure.invalid }
                    before = parsed
                    source = Source(.configuration, path, field: .before)
                } else if key == age {
                    guard let n = Double(value), n.isFinite, n >= 0, n <= 1_000_000,
                          minutes == nil || minutes == n * (npm ? 1440 : 1) else { throw Failure.invalid }
                    minutes = n * (npm ? 1440 : 1)
                    if before == nil { source = Source(.configuration, path, field: npm ? .npmAge : .pnpmAge) }
                } else if excludes && value != "[]" {
                    excluded = true
                }
            }
        }
        // A non-strict minimum can fall back to a release inside the waiting period.
        if modern && minutes != 0 && !(strict ?? (minutes != nil)) { return source }
        source.minutes = before.map { max(0, -$0.timeIntervalSinceNow / 60) } ?? minutes ?? (modern ? 1440 : 0)
        if excluded && source.minutes != 0 { source.minutes = nil; source.partial = true }
        return source
    }
}

extension LocalFiles {
    // Inspect public keys only. A private key name is evidence of use, not of its strength.
    func sshChecks(enabled: Set<SystemCheck> = Set(SystemCheck.Group.developer.checks)) -> [SystemItem] {
        let path = resolve(.ssh)
        let unknown = SystemCheck.Group.developer.checks.filter(enabled.contains).map { SystemItem($0, .unavailable, .unknown) }
        do {
            guard let fd = try descriptor(path, directory: true) else { return [] }
            guard let dir = fdopendir(fd) else { close(fd); throw Failure.blocked }
            defer { closedir(dir) }
            var info = stat()
            guard fstat(fd, &info) == 0 else { throw Failure.blocked }
            remember(path, info)
            var used = false, hasPrivate = false, entries = 0, weak = 0, strong = 0
            var incomplete = false, linked = false
            while true {
                errno = 0
                guard let entry = readdir(dir) else {
                    if errno != 0 { throw Failure.blocked }
                    break
                }
                let name = withUnsafeBytes(of: entry.pointee.d_name) { String(bytes: $0.prefix { $0 != 0 }, encoding: .utf8) }
                guard let name else { throw Failure.invalid }
                if name == "." || name == ".." { continue }
                entries += 1
                guard !Task.isCancelled else { throw Failure.blocked }
                if entries > 128 { break }
                if name.hasSuffix("-cert.pub") { continue }
                if ["config", "known_hosts", "authorized_keys"].contains(name) { used = true }
                if name.hasPrefix("id_"), !name.hasSuffix(".pub"),
                   fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_mode & S_IFMT == S_IFREG {
                    hasPrivate = true
                }
                guard name.hasSuffix(".pub") else { continue }
                used = true
                guard enabled.contains(.strength) else { continue }
                do {
                    guard let bytes = try data(path + "/" + name), let weakKey = Self.weakPublicKey(bytes)
                    else { throw Failure.invalid }
                    if weakKey { weak += 1 } else { strong += 1 }
                } catch Failure.symlink { linked = true }
                catch { incomplete = true }
            }
            let overLimit = entries > 128
            guard used || hasPrivate || overLimit else { return [] }
            var items: [SystemItem] = []
            if overLimit { items.append(.init(.strength, .unavailable, .unknown)) }
            else if weak > 0 { items.append(.init(.strength, .weak, .attention)) }
            else if linked { items.append(.init(.strength, .symlink, .unknown)) }
            else if incomplete || (hasPrivate && strong == 0) { items.append(.init(.strength, .unavailable, .unknown)) }
            else if strong > 0 { items.append(.init(.strength, .strong, .normal)) }
            if enabled.contains(.forwarding) || enabled.contains(.hostCheck) {
                var settings = SSHSettings(self)
                items += settings.checks()
            }
            items.removeAll { !enabled.contains($0.check) }
            return unchanged() ? items : items.map { .init($0.check, .unavailable, .unknown) }
        } catch Failure.symlink {
            return unknown.map { .init($0.check, .symlink, .unknown) }
        } catch { return unknown }
    }

    // OpenSSH public fields have unsigned, big-endian 32-bit lengths.
    private static func weakPublicKey(_ bytes: Data) -> Bool? {
        guard let line = String(data: bytes, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !line.contains(where: \.isNewline) else { return nil }
        let parts = line.split(maxSplits: 2, whereSeparator: \.isWhitespace)
        guard parts.count >= 2, var blob = Data(base64Encoded: String(parts[1])) else { return nil }
        func field() -> Data? {
            guard blob.count >= 4 else { return nil }
            let length = blob.prefix(4).reduce(0) { $0 * 256 + Int($1) }
            blob = blob.dropFirst(4)
            guard length > 0, length <= blob.count else { return nil }
            defer { blob = blob.dropFirst(length) }
            return blob.prefix(length)
        }
        guard field() == Data(parts[0].utf8) else { return nil }
        switch parts[0] {
        case "ssh-dss":
            for _ in 0..<4 where field() == nil { return nil }
            return blob.isEmpty ? true : nil
        case "ssh-rsa":
            guard field() != nil, let modulus = field(), blob.isEmpty else { return nil }
            let magnitude = modulus.drop(while: { $0 == 0 })
            guard let first = magnitude.first else { return nil }
            return magnitude.count * 8 - first.leadingZeroBitCount < 2048
        case "ssh-ed25519", "sk-ssh-ed25519@openssh.com":
            guard field()?.count == 32 else { return nil }
            if parts[0].hasPrefix("sk-") && field() == nil { return nil }
            return blob.isEmpty ? false : nil
        case "sk-ecdsa-sha2-nistp256@openssh.com":
            guard field() == Data("nistp256".utf8), let point = field(), point.count == 65,
                  point.first == 4, field() != nil, blob.isEmpty else { return nil }
            return false
        case "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521":
            guard field() == Data(parts[0].dropFirst("ecdsa-sha2-".count).utf8),
                  let bits = Int(parts[0].suffix(3)), let point = field(), point.first == 4,
                  point.count == 1 + 2 * ((bits + 7) / 8), blob.isEmpty else { return nil }
            return false
        default: return nil
        }
    }
}

// Parse only the two client options. Match commands and substitutions never run.
private struct SSHSettings {
    let files: LocalFiles
    private var forwarding = Option(.forwarding)
    private var hostCheck = Option(.hostCheck)
    private var remaining = 64
    private var entries = 4096

    init(_ files: LocalFiles) { self.files = files }

    private var system: String { files.isolated ? files.home + "/etc/ssh" : "/private/etc/ssh" }

    mutating func checks() -> [SystemItem] {
        let user = files.resolve(.ssh)
        do {
            try read(user + "/config", base: user)
            try read(system + "/ssh_config", base: system)
            return [forwarding.item, hostCheck.item]
        } catch {
            let value: SystemItem.Value = (error as? LocalFiles.Failure) == .symlink ? .symlink : .unavailable
            return [.init(.forwarding, value, .unknown), .init(.hostCheck, value, .unknown)]
        }
    }

    private enum Scope { case global, specific, conditional, ignored }

    private struct Option {
        let check: SystemCheck
        var global: SystemItem.Value?
        var conditional = false
        var specific = false
        var invalid = false

        init(_ check: SystemCheck) { self.check = check }

        mutating func record(_ words: [String], in scope: Scope) {
            // An earlier global assignment wins for every remaining host.
            guard global == nil, scope != .ignored else { return }
            guard words.count == 1 else { invalid = true; return }
            let value: SystemItem.Value
            switch (check, words[0].lowercased()) {
            case (.forwarding, "no"), (.forwarding, "false"): value = .off
            case (.forwarding, _): value = .on
            case (.hostCheck, "no"), (.hostCheck, "off"), (.hostCheck, "false"): value = .off
            case (.hostCheck, "ask"), (.hostCheck, "yes"), (.hostCheck, "true"): value = .on
            case (.hostCheck, "accept-new"): value = .acceptNew
            default: invalid = true; return
            }
            if scope == .global { global = value }
            else if value == risky {
                if scope == .conditional { conditional = true }
                else { specific = true }
            }
        }

        var risky: SystemItem.Value { check == .forwarding ? .on : .off }

        var item: SystemItem {
            if invalid { return SystemItem(check, .unavailable, .unknown) }
            if global == risky { return SystemItem(check, risky, .attention) }
            if conditional { return SystemItem(check, .unavailable, .unknown) }
            if specific { return SystemItem(check, .scoped, .normal) }
            let fallback: SystemItem.Value = check == .forwarding ? .defaultOff : .defaultAsk
            return SystemItem(check, global ?? fallback, .normal)
        }
    }

    // macOS includes a symlink to its crypto policy. Only the final component may be a link.
    private func systemLink(_ path: String) throws -> Data {
        let owner: uid_t = files.isolated ? getuid() : 0
        let url = URL(fileURLWithPath: path, isDirectory: false)
        let directory = url.deletingLastPathComponent().path
        guard path.hasPrefix(system + "/"), let dir = try files.descriptor(directory, directory: true)
        else { throw LocalFiles.Failure.blocked }
        defer { close(dir) }
        var link = stat(), after = stat()
        guard fstatat(dir, url.lastPathComponent, &link, AT_SYMLINK_NOFOLLOW) == 0,
              link.st_mode & S_IFMT == S_IFLNK, link.st_uid == owner,
              let raw = files.linkTarget(path, raw: true),
              fstatat(dir, url.lastPathComponent, &after, AT_SYMLINK_NOFOLLOW) == 0,
              link.st_ino == after.st_ino, link.st_dev == after.st_dev, after.st_uid == owner
        else { throw LocalFiles.Failure.blocked }
        let target = absolute(raw, base: directory)
        guard target.hasPrefix(system + "/"), let fd = try files.descriptor(target, directory: false)
        else { throw LocalFiles.Failure.blocked }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == owner, info.st_mode & 0o022 == 0,
              info.st_size >= 0, info.st_size <= LocalFiles.limit else { throw LocalFiles.Failure.blocked }
        files.remember(target, info)
        let bytes = try FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: Int(info.st_size)) ?? Data()
        guard bytes.count == info.st_size else { throw LocalFiles.Failure.changed }
        return bytes
    }

    private mutating func read(_ path: String, base: String, within parent: Scope = .global, depth: Int = 0) throws {
        guard depth <= 8, remaining > 0 else { throw LocalFiles.Failure.blocked }
        let data: Data
        do {
            guard let bytes = try files.data(path) else { return }
            data = bytes
        } catch LocalFiles.Failure.symlink where base == system {
            guard let bytes = try? systemLink(path) else { throw LocalFiles.Failure.symlink }
            data = bytes
        }
        remaining -= 1
        guard let text = String(data: data, encoding: .utf8), !text.contains("\0")
        else { throw LocalFiles.Failure.invalid }
        var scope = parent
        for line in text.split(whereSeparator: \.isNewline) {
            let trimmed = line.drop(while: \.isWhitespace)
            let key = trimmed.prefix { !$0.isWhitespace && $0 != "=" }
            let directive = key.lowercased()
            guard ["host", "match", "include", "forwardagent", "stricthostkeychecking"].contains(directive) else { continue }
            var tail = trimmed.dropFirst(key.count).drop(while: \.isWhitespace)
            if tail.first == "=" { tail = tail.dropFirst().drop(while: \.isWhitespace) }
            guard tail.first != "=" else { throw LocalFiles.Failure.invalid }
            let words = try Self.arguments(tail)
            switch directive {
            case "host":
                let hosts = words.filter { !$0.hasPrefix("!") }
                let universal = hosts.contains { pattern in
                    pattern.contains("*") && pattern.allSatisfy { $0 == "*" || $0 == "?" }
                }
                if hosts.isEmpty { scope = .ignored }
                else if universal || parent != .global { scope = parent }
                else { scope = .specific }
            case "match":
                scope = words.map { $0.lowercased() } == ["all"] ? parent : .conditional
            case "include" where scope != .ignored:
                for word in words {
                    for file in try expand(word, base: base) {
                        try read(file, base: base, within: scope, depth: depth + 1)
                    }
                }
            case "forwardagent": forwarding.record(words, in: scope)
            case "stricthostkeychecking": hostCheck.record(words, in: scope)
            default: break
            }
        }
    }

    private static func arguments(_ text: Substring) throws -> [String] {
        var words: [String] = [], word = ""
        var quote: Character?
        for c in text {
            if c == "\\" { throw LocalFiles.Failure.invalid }
            if let delimiter = quote {
                if c == delimiter { quote = nil } else { word.append(c) }
            } else if c == "\"" || c == "'" {
                quote = c
            } else if c == "#" {
                break
            } else if c.isWhitespace {
                if !word.isEmpty { words.append(word); word = "" }
            } else {
                word.append(c)
            }
        }
        if !word.isEmpty { words.append(word) }
        guard quote == nil, !words.isEmpty else { throw LocalFiles.Failure.invalid }
        return words
    }

    private func absolute(_ path: String, base: String) -> String {
        if path.hasPrefix("/etc/ssh/") { return system + path.dropFirst("/etc/ssh".count) }
        return path.hasPrefix("/") ? path : base + "/" + path
    }

    // Walk wildcard components through the same no-follow descriptors as literal paths.
    private mutating func expand(_ word: String, base: String) throws -> [String] {
        guard !word.contains("$"), !word.contains("%"), !word.hasPrefix("~") || word.hasPrefix("~/")
        else { throw LocalFiles.Failure.invalid }
        let path = word.hasPrefix("~/") ? files.home + word.dropFirst() : absolute(word, base: base)
        entries -= 1
        guard entries >= 0, path.utf8.count < PATH_MAX, files.allowed(path) else { throw LocalFiles.Failure.blocked }
        var paths = [""]
        for part in path.split(separator: "/") {
            if !part.contains(where: { "*?[".contains($0) }) {
                paths = paths.map { $0 + "/" + part }
                continue
            }
            var matches: [String] = []
            for directory in paths {
                guard let fd = try files.descriptor(directory, directory: true) else { continue }
                guard let dir = fdopendir(fd) else { close(fd); throw LocalFiles.Failure.blocked }
                defer { closedir(dir) }
                while true {
                    errno = 0
                    guard let entry = readdir(dir) else {
                        if errno != 0 { throw LocalFiles.Failure.blocked }
                        break
                    }
                    entries -= 1
                    guard entries >= 0, !Task.isCancelled else { throw LocalFiles.Failure.blocked }
                    let name = withUnsafeBytes(of: entry.pointee.d_name) { String(bytes: $0.prefix { $0 != 0 }, encoding: .utf8) }
                    guard let name else { throw LocalFiles.Failure.invalid }
                    if name != ".", name != "..", fnmatch(String(part), name, FNM_PERIOD) == 0 {
                        matches.append(directory + "/" + name)
                        guard matches.count <= 64 else { throw LocalFiles.Failure.blocked }
                    }
                }
            }
            paths = matches.sorted()
        }
        return paths
    }
}
