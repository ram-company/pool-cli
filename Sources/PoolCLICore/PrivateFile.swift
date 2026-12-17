import Darwin
internal import Foundation

/// A file only its owner reads, replaced whole: what the keys and the usage counts are written with. The change log
/// locks and writes its own file and shares only `keepPrivate`.
enum PrivateFile {
    static let partialSuffix = ".partial"

    /// A folder can hand its own access rules down to what is made in it; a private file takes none.
    static func keepPrivate(_ file: Int32) {
        guard let none = acl_init(0) else { return }
        acl_set_fd_np(file, none, ACL_TYPE_EXTENDED)
        acl_free(UnsafeMutableRawPointer(none))
    }

    /// Whether `name` is a save of `fileName` that a crash left unfinished: the name `replace` gives one, a UUID between
    /// the file's name and `.partial`, on a regular file that `isOwn` recognises, or that is empty, as one killed before
    /// it wrote anything is. An empty file holds nothing to lose; any other content must say it is pool's.
    static func isUnfinishedSave(_ name: String, of fileName: String, at file: URL, isOwn: (URL) -> Bool) -> Bool {
        guard name.hasPrefix(fileName + "."), name.hasSuffix(partialSuffix),
              UUID(uuidString: String(name.dropFirst(fileName.count + 1).dropLast(partialSuffix.count))) != nil else { return false }
        var status = stat()
        guard lstat(file.path, &status) == 0, status.st_mode & S_IFMT == S_IFREG else { return false }
        return status.st_size == 0 || isOwn(file)
    }

    /// Writes `data` under a name nothing else has, private before it holds anything, then moves it into place whole.
    static func replace(_ file: URL, with data: Data) throws(PoolError) {
        let partial = "\(file.path).\(UUID().uuidString)\(partialSuffix)"
        let descriptor = open(partial, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw .io("Could not write \(partial): \(String(cString: strerror(errno))).") }
        keepPrivate(descriptor)
        let written = data.withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
        let synced = fsync(descriptor)
        close(descriptor)
        guard written == data.count, synced == 0, rename(partial, file.path) == 0 else {
            unlink(partial)
            throw .io("Could not write \(file.path).")
        }
    }

    /// Runs `body` holding a lock on `file`'s folder, made if it is not there. The folder itself is the
    /// lock, so no lock file is left beside what it guards.
    static func locked<Value>(beside file: URL, _ body: () throws(PoolError) -> Value) throws(PoolError) -> Value {
        let folder = file.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            throw .io("Could not write \(file.path): \(error.localizedDescription)")
        }
        let lock = open(folder.path, O_RDONLY | O_CLOEXEC)
        guard lock >= 0, flock(lock, LOCK_EX) == 0 else {
            if lock >= 0 { close(lock) }
            throw .io("Could not lock \(folder.path): \(String(cString: strerror(errno))).")
        }
        defer { close(lock) }
        return try body()
    }
}
