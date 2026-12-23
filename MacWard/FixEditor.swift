import Foundation
import CryptoKit

struct FixPlan: Equatable {
    let fix: Fix
    let undo: Bool
    let record: FixRecord
    fileprivate let stamp: Stamp
    var createsFolder: Bool { stamp.needsFolder }
}

struct DirectoryID: Codable, Equatable {
    let device: dev_t
    let inode: ino_t

    init(_ info: stat) {
        device = info.st_dev
        inode = info.st_ino
    }
}

fileprivate struct Stamp: Equatable {
    let parent: DirectoryID
    let needsFolder: Bool
    var inode: ino_t?
    var changed: Int?
    var fraction: Int?
    var digest: SHA256.Digest?
}

struct FixEditor {
    let files: LocalFiles
    let defaults: UserDefaults

    static func safe(_ info: stat) -> Bool {
        info.st_mode & S_IFMT == S_IFREG && info.st_uid == getuid() && info.st_nlink == 1 &&
        info.st_mode & 0o7200 == 0o200 && info.st_flags & UInt32(UF_IMMUTABLE | UF_APPEND | SF_IMMUTABLE | SF_APPEND) == 0 &&
        info.st_size >= 0 && info.st_size <= LocalFiles.limit
    }

    private func backup(_ fix: Fix) -> FixRecord? {
        guard let data = defaults.data(forKey: fix.key) else { return nil }
        return try? JSONDecoder().decode(FixRecord.self, from: data)
    }

    func hasUndo(_ fix: Fix) -> Bool { backup(fix) != nil }

    func availableUndos() -> [Fix] {
        Fix.allCases.filter { fix in
            guard hasUndo(fix) else { return false }
            do {
                _ = try plan(fix, undo: true)
                return true
            } catch FixError.replaced {
                defaults.removeObject(forKey: fix.key)
                return false
            } catch {
                // A temporarily inaccessible file is not evidence of a changed value.
                return false
            }
        }
    }

    static func preview(_ fix: Fix, files: LocalFiles) throws -> FixPlan {
        try SettingsFile(files, fix).preview(nil)
    }

    func plan(_ fix: Fix, undo: Bool = false) throws -> FixPlan {
        let record = undo ? backup(fix) : nil
        if undo && record == nil { throw FixError.replaced }
        return try SettingsFile(files, fix).preview(record)
    }

    func commit(_ plan: FixPlan, beforeReplace: () throws -> Void = {}) throws {
        let base = try SettingsFile(files, plan.fix)
        // Serialize MacWard writers sharing this directory and its fixed staging name.
        guard flock(base.dir, LOCK_EX | LOCK_NB) == 0 else { throw FixError.write }
        defer { flock(base.dir, LOCK_UN) }
        guard try base.preview(plan.undo ? backup(plan.fix) : nil) == plan else { throw FixError.changed }
        var record = plan.record
        var finished = false
        defer {
            if plan.fix == .pnpm, let id = record.createdDirectory,
               (plan.undo && finished) || (plan.createsFolder && !finished) {
                removeEmptyFolder(id)
            }
        }
        let file: SettingsFile
        if plan.createsFolder {
            guard !plan.undo, mkdirat(base.dir, "pnpm", 0o700) == 0 else { throw FixError.changed }
            var folder = stat()
            guard fstatat(base.dir, "pnpm", &folder, AT_SYMLINK_NOFOLLOW) == 0,
                  folder.st_mode & S_IFMT == S_IFDIR, folder.st_uid == getuid() else { throw FixError.unsafe }
            record.createdDirectory = DirectoryID(folder)
            guard folder.st_mode & 0o7777 == 0o700 else { throw FixError.unsafe }
            file = try SettingsFile(files, plan.fix)
            guard file.stamp.parent == record.createdDirectory, !file.stamp.needsFolder, file.input == nil,
                  flock(file.dir, LOCK_EX | LOCK_NB) == 0 else { throw FixError.changed }
        } else {
            file = base
        }
        let key = plan.fix.key
        let prior = defaults.data(forKey: key)
        if !plan.undo {
            defaults.set(try JSONEncoder().encode(record), forKey: key)
            guard defaults.synchronize(), backup(plan.fix) == record else {
                defaults.set(prior, forKey: key)
                throw FixError.write
            }
        }
        do {
            try file.replace(plan, beforeReplace)
        } catch {
            if !plan.undo { defaults.set(prior, forKey: key) }
            throw error
        }
        finished = true
        if plan.undo { defaults.removeObject(forKey: key) }
    }

    private func removeEmptyFolder(_ id: DirectoryID) {
        let parent = open(files.home + "/Library/Preferences", O_DIRECTORY | O_NOFOLLOW_ANY | O_RDONLY | O_CLOEXEC)
        guard parent >= 0 else { return }
        defer { close(parent) }
        var folder = stat()
        guard fstatat(parent, "pnpm", &folder, AT_SYMLINK_NOFOLLOW) == 0,
              folder.st_mode & S_IFMT == S_IFDIR, folder.st_uid == getuid(), DirectoryID(folder) == id else { return }
        // AT_REMOVEDIR leaves even a single unrelated entry untouched.
        unlinkat(parent, "pnpm", AT_REMOVEDIR)
    }
}

private final class SettingsFile {
    let files: LocalFiles
    let fix: Fix
    let dir: Int32
    let name: String
    let fd: Int32
    let stamp: Stamp
    let input: Data?

    init(_ files: LocalFiles, _ fix: Fix) throws {
        self.files = files
        self.fix = fix
        #if MACWARD_TESTS
        guard files.isolated, files.home.hasPrefix("/private/tmp/macward-test-") else { throw FixError.unsafe }
        #endif
        let path = files.resolve(fix.file)
        guard files.allowed(path) else { throw FixError.unsafe }
        let parent = (path as NSString).deletingLastPathComponent
        name = (path as NSString).lastPathComponent
        let flags = O_DIRECTORY | O_NOFOLLOW_ANY | O_RDONLY | O_CLOEXEC
        var directory = open(parent, flags)
        let missing = directory < 0 && errno == ENOENT && fix == .pnpm
        if missing { directory = open((parent as NSString).deletingLastPathComponent, flags) }
        guard directory >= 0 else { throw FixError.unsafe }
        var original: Int32 = -1
        var opened = false
        defer {
            if !opened {
                close(directory)
                if original >= 0 { close(original) }
            }
        }
        var info = stat()
        guard fstat(directory, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o200 != 0,
              faccessat(directory, ".", W_OK | X_OK, 0) == 0 else { throw FixError.unsafe }
        var id = Stamp(parent: DirectoryID(info), needsFolder: missing)
        if !missing && fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0 {
            if info.st_mode & S_IFMT == S_IFREG && info.st_mode & 0o200 == 0 { throw FixError.readOnly }
            guard FixEditor.safe(info), faccessat(directory, name, W_OK, AT_SYMLINK_NOFOLLOW) == 0 else { throw FixError.unsafe }
            let inode = info.st_ino
            original = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            guard original >= 0, fstat(original, &info) == 0, FixEditor.safe(info), info.st_ino == inode,
                  info.st_dev == id.parent.device else { throw FixError.unsafe }
            let bytes = try Self.read(original, count: Int(info.st_size))
            input = bytes
            id.inode = inode
            id.changed = info.st_ctimespec.tv_sec
            id.fraction = info.st_ctimespec.tv_nsec
            id.digest = SHA256.hash(data: bytes)
        } else {
            guard missing || errno == ENOENT else { throw FixError.unsafe }
            input = nil
        }
        dir = directory
        fd = original
        stamp = id
        opened = true
    }

    deinit {
        if fd >= 0 { close(fd) }
        close(dir)
    }

    private static func read(_ fd: Int32, count: Int) throws -> Data {
        var bytes = Data(count: count)
        if count > 0 {
            let n = bytes.withUnsafeMutableBytes { pread(fd, $0.baseAddress, count, 0) }
            guard n == count else { throw FixError.changed }
        }
        return bytes
    }

    func preview(_ undo: FixRecord?) throws -> FixPlan {
        let edit = try ConfigEdit(fix, input: input, undo: undo)
        return FixPlan(fix: fix, undo: undo != nil, record: edit.record, stamp: stamp)
    }

    func replace(_ plan: FixPlan, _ beforeReplace: () throws -> Void) throws {
        let edit = try ConfigEdit(fix, input: input, undo: plan.undo ? plan.record : nil)
        func recheck() throws {
            try beforeReplace()
            let current = try SettingsFile(files, fix)
            guard current.stamp == stamp, current.input == input else { throw FixError.changed }
        }
        let tmp = ".com.macward.app.edit.tmp"
        func clearStage(matching fd: Int32? = nil) throws {
            var entry = stat()
            guard fstatat(dir, tmp, &entry, AT_SYMLINK_NOFOLLOW) == 0 else {
                if errno == ENOENT { return }
                throw FixError.unsafe
            }
            guard entry.st_mode & S_IFMT == S_IFREG, entry.st_uid == getuid(), entry.st_nlink == 1 else {
                throw FixError.unsafe
            }
            if let fd {
                var own = stat()
                guard fstat(fd, &own) == 0, own.st_dev == entry.st_dev, own.st_ino == entry.st_ino else {
                    throw FixError.changed
                }
            }
            guard unlinkat(dir, tmp, 0) == 0 else { throw FixError.write }
        }
        try clearStage()
        guard let output = edit.output else {
            try recheck()
            guard unlinkat(dir, name, 0) == 0 else { throw FixError.write }
            return
        }
        let out = openat(dir, tmp, O_CREAT | O_EXCL | O_NOFOLLOW | O_RDWR | O_CLOEXEC, 0o600)
        guard out >= 0 else { throw FixError.write }
        var published = false
        defer {
            if !published { try? clearStage(matching: out) }
            close(out)
        }
        if !output.isEmpty {
            let n = output.withUnsafeBytes { Darwin.write(out, $0.baseAddress, output.count) }
            guard n == output.count else { throw FixError.write }
        }
        if fd >= 0 {
            guard fcopyfile(fd, out, nil, copyfile_flags_t(COPYFILE_METADATA)) == 0 else { throw FixError.metadata }
            var times = [timespec(tv_sec: 0, tv_nsec: Int(UTIME_OMIT)), timespec(tv_sec: 0, tv_nsec: Int(UTIME_NOW))]
            guard futimens(out, &times) == 0 else { throw FixError.metadata }
        } else if fchmod(out, 0o600) != 0 { throw FixError.metadata }
        guard fsync(out) == 0 else { throw FixError.write }
        var a = stat(), b = stat()
        guard fstat(out, &b) == 0, FixEditor.safe(b), fstatat(dir, tmp, &a, AT_SYMLINK_NOFOLLOW) == 0,
              a.st_ino == b.st_ino, a.st_dev == b.st_dev, b.st_size == output.count,
              try Self.read(out, count: output.count) == output else { throw FixError.write }
        if fd >= 0 {
            guard fstat(fd, &a) == 0, a.st_mode == b.st_mode, a.st_gid == b.st_gid, a.st_uid == b.st_uid,
                  a.st_flags == b.st_flags, try Self.acl(fd) == Self.acl(out),
                  try Self.attributes(fd) == Self.attributes(out) else { throw FixError.metadata }
        } else {
            guard b.st_mode & 0o777 == 0o600, try Self.acl(out) == nil else { throw FixError.metadata }
        }
        try recheck()
        guard fstatat(dir, tmp, &a, AT_SYMLINK_NOFOLLOW) == 0, a.st_ino == b.st_ino, a.st_dev == b.st_dev,
              a.st_nlink == 1, a.st_ctimespec.tv_sec == b.st_ctimespec.tv_sec,
              a.st_ctimespec.tv_nsec == b.st_ctimespec.tv_nsec else { throw FixError.changed }
        guard renameatx_np(dir, tmp, dir, name, fd < 0 ? UInt32(RENAME_EXCL) : 0) == 0 else { throw FixError.write }
        published = true
    }

    private static func acl(_ fd: Int32) throws -> Data? {
        guard let list = acl_get_fd(fd) else {
            if errno == ENOENT { return nil }
            throw FixError.metadata
        }
        defer { acl_free(UnsafeMutableRawPointer(list)) }
        var n = 0
        guard let text = acl_to_text(list, &n) else { throw FixError.metadata }
        defer { acl_free(text) }
        return Data(bytes: text, count: n)
    }

    private static func attributes(_ fd: Int32) throws -> [String: Data] {
        let size = flistxattr(fd, nil, 0, 0)
        guard size >= 0, size <= LocalFiles.limit else { throw FixError.metadata }
        var names = [CChar](repeating: 0, count: size)
        guard flistxattr(fd, &names, size, 0) == size else { throw FixError.metadata }
        var values = [String: Data]()
        var remaining = LocalFiles.limit
        for bytes in names.split(separator: 0) {
            guard let name = String(bytes: bytes.map({ UInt8(bitPattern: $0) }), encoding: .utf8),
                  values[name] == nil else { throw FixError.metadata }
            if name == "com.apple.provenance" { continue }
            let n = fgetxattr(fd, name, nil, 0, 0, 0)
            guard n >= 0, n <= remaining else { throw FixError.metadata }
            remaining -= n
            var data = Data(count: n)
            let copied = data.withUnsafeMutableBytes { fgetxattr(fd, name, $0.baseAddress, n, 0, 0) }
            guard copied == n else { throw FixError.metadata }
            values[name] = data
        }
        return values
    }
}

extension LocalFiles {
    var preferences: UserDefaults {
        #if DEBUG
        if isolated {
            let key = SHA256.hash(data: Data(home.utf8)).map { String(format: "%02x", $0) }.joined()
            return UserDefaults(suiteName: "com.macward.fixture." + key)!
        }
        #endif
        return .standard
    }
}
