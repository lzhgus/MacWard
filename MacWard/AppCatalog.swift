import Foundation

struct InstalledApp {
    let file: String
    var identifier: String?
    var version: String?
    var build: String?
    var store = false

    static func read(_ files: LocalFiles) throws -> [Self] {
        let root = (files.isolated ? files.home : "") + "/Applications"
        guard let fd = try files.descriptor(root, directory: true) else { throw LocalFiles.Failure.blocked }
        guard let dir = fdopendir(fd) else { close(fd); throw LocalFiles.Failure.blocked }
        defer { closedir(dir) }
        var apps: [Self] = []
        while true {
            try Task.checkCancellation()
            errno = 0
            guard let entry = readdir(dir) else {
                if errno != 0 { throw LocalFiles.Failure.blocked }
                return apps
            }
            let file = withUnsafeBytes(of: entry.pointee.d_name) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            var info = stat()
            guard file.hasSuffix(".app"), fstatat(fd, file, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  info.st_mode & S_IFMT == S_IFDIR else { continue }
            let path = root + "/" + file + "/Contents/"
            guard let data = try? files.data(path + "Info.plist"),
                  let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                  let id = plist["CFBundleIdentifier"] as? String, !id.isEmpty else {
                apps.append(Self(file: file))
                continue
            }
            if id == "com.macward.app" { continue }
            do {
                let receipt = try files.descriptor(path + "_MASReceipt/receipt", directory: false)
                if let receipt { close(receipt) }
                apps.append(Self(file: file, identifier: id, version: plist["CFBundleShortVersionString"] as? String,
                                 build: plist["CFBundleVersion"] as? String, store: receipt != nil || id.hasPrefix("com.apple.")))
            } catch { apps.append(Self(file: file)) }
        }
    }
}

struct AppComparison: Identifiable {
    enum Status { case newer, possible, notNewer, unknown, store }
    let id: String
    let status: Status
    var installed = ""
    var listed = ""
}

struct AppCatalog: Codable {
    struct Entry: Codable {
        let version: String
        let identifiers: Set<String>
    }

    let platform: String
    let entries: [String: Entry]

    static var platform: String {
        let major = ProcessInfo.processInfo.operatingSystemVersion.majorVersion
        let name = [14: "sonoma", 15: "sequoia", 26: "tahoe", 27: "golden_gate"][major] ?? "unknown"
        #if arch(arm64)
        return "arm64_" + name
        #else
        return name
        #endif
    }

    // Decode only public fields needed for comparison. Never interpret URLs or scripts.
    private struct Cask: Decodable {
        let token: String
        let version: String
        let disabled, deprecated: Bool
        let supported_platforms: [String]
        let artifacts: [Artifact]
        let variations: [String: Variant]?
    }

    private struct Variant: Decodable {
        let version: String?
        let disabled, deprecated: Bool?
        let artifacts: [Artifact]?
    }

    private struct Artifact: Decodable {
        let file: String?
        let identifiers: Set<String>

        enum Key: CodingKey { case app, target, uninstall, zap, quit, launchctl }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Key.self)
            if fields.contains(.app) {
                var source = try fields.nestedUnkeyedContainer(forKey: .app)
                let original = try source.decode(String.self)
                let target = try fields.decodeIfPresent(String.self, forKey: .target) ?? original
                file = (target as NSString).lastPathComponent
            } else { file = nil }
            var ids = Set<String>()
            for key in [Key.uninstall, .zap] where fields.contains(key) {
                var actions = try fields.nestedUnkeyedContainer(forKey: key)
                while !actions.isAtEnd {
                    let action = try actions.nestedContainer(keyedBy: Key.self)
                    for field in [Key.quit, .launchctl] where action.contains(field) {
                        if let id = try? action.decode(String.self, forKey: field) { ids.insert(id) }
                        else { ids.formUnion(try action.decode([String].self, forKey: field)) }
                    }
                }
            }
            identifiers = ids.filter { !$0.contains(where: { "*?[]/".contains($0) }) }
        }
    }

    static func parse(_ data: Data, platform: String = platform, minimum: Int = 3000) throws -> Self {
        let rows = try JSONDecoder().decode([Cask].self, from: data)
        guard rows.count >= minimum, Set(rows.map(\.token)).count == rows.count else { throw URLError(.cannotParseResponse) }
        var entries: [String: Entry] = [:]
        for row in rows {
            try Task.checkCancellation()
            let variant = row.variations?[platform]
            let artifacts = variant?.artifacts ?? row.artifacts
            let names = artifacts.compactMap(\.file)
            let usable = names.count == 1 && row.supported_platforms.contains(platform)
                && !(variant?.disabled ?? row.disabled) && !(variant?.deprecated ?? row.deprecated)
            for name in names where name.hasSuffix(".app") {
                if usable && entries[name] == nil {
                    entries[name] = Entry(version: variant?.version ?? row.version,
                                          identifiers: Set(artifacts.flatMap(\.identifiers)))
                } else {
                    // Keep collisions ambiguous even if one candidate is no longer offered.
                    entries[name] = Entry(version: "", identifiers: [])
                }
            }
        }
        guard entries.count >= max(1, minimum / 2) else { throw URLError(.cannotParseResponse) }
        return Self(platform: platform, entries: entries)
    }

    private static func numbers(_ text: String, build: Bool = false) -> [Int]? {
        guard !text.isEmpty, text.utf8.count <= 80 else { return nil }
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0.isASCII && $0.isNumber } }) else { return nil }
        let result = parts.compactMap { Int($0) }
        guard result.count == parts.count, let first = result.first else { return nil }
        if !build && ((1900...2099).contains(first) || first >= 10000) { return nil }
        return result
    }

    private static func compare(_ lhs: [Int], _ rhs: [Int]) -> Int {
        for i in 0..<max(lhs.count, rhs.count) {
            let a = i < lhs.count ? lhs[i] : 0
            let b = i < rhs.count ? rhs[i] : 0
            if a != b { return a < b ? -1 : 1 }
        }
        return 0
    }

    func compare(_ app: InstalledApp) -> AppComparison {
        if app.store { return AppComparison(id: app.file, status: .store) }
        let unknown = AppComparison(id: app.file, status: .unknown)
        guard let entry = entries[app.file], let id = app.identifier, !id.isEmpty,
              let version = app.version, let local = Self.numbers(version) else { return unknown }
        let parts = entry.version.components(separatedBy: ",")
        guard parts.count <= 2, let listed = Self.numbers(parts[0]),
              (local[0] >= 1000) == (listed[0] >= 1000) else { return unknown }
        let order = Self.compare(local, listed)
        var installed = version, target = parts[0]
        if parts.count == 2 {
            guard let build = Self.numbers(parts[1], build: true) else { return unknown }
            if order == 0 {
                guard let text = app.build, let current = Self.numbers(text, build: true),
                      current.count == build.count, Self.compare(current, build) >= 0 else { return unknown }
                installed += " (\(text))"
                target += " (\(parts[1]))"
            }
        }
        // Some casks append the build number to the short version.
        if order < 0 && listed.starts(with: local) {
            let extra = listed.dropFirst(local.count)
            if let text = app.build, let build = Self.numbers(text, build: true),
               build == listed || build.elementsEqual(extra) {
                return AppComparison(id: app.file, status: .notNewer, installed: version, listed: target)
            }
            if extra.contains(where: { $0 >= 100 }) { return unknown }
        }
        let status: AppComparison.Status = order >= 0 ? .notNewer :
            entry.identifiers.contains(id) ? .newer : .possible
        return AppComparison(id: app.file, status: status, installed: installed, listed: target)
    }
}
