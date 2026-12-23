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
