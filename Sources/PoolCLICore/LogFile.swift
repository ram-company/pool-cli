import Darwin
public import Foundation

/// The background indexer's log: launchd opens it for the service and never trims it.
public enum LogFile: Sendable {
    /// Past this the log starts again, and what it held stays beside it as `previous`.
    public static let limit: off_t = 10_000_000

    /// The one older log kept beside `url`.
    public static func previous(_ url: URL) -> URL { url.appendingPathExtension("1") }

    /// When `descriptors` write to the file at `url` and it holds more than `limit`: keeps it as `previous`,
    /// empties it and starts each of them at its beginning. A descriptor that writes anywhere else, such as a
    /// file the person redirected to, is never touched.
    public static func rotate(_ url: URL, writtenBy descriptors: [Int32] = [STDOUT_FILENO, STDERR_FILENO], limit: off_t = limit) {
        var log = stat()
        guard lstat(url.path, &log) == 0, log.st_mode & S_IFMT == S_IFREG, log.st_size > limit else { return }
        let writers = descriptors.filter { descriptor in
            var status = stat()
            return fstat(descriptor, &status) == 0 && status.st_dev == log.st_dev && status.st_ino == log.st_ino
        }
        guard let writer = writers.first else { return }
        let older = previous(url)
        unlink(older.path)
        guard copyfile(url.path, older.path, nil, copyfile_flags_t(COPYFILE_CLONE)) == 0, ftruncate(writer, 0) == 0 else { return }
        // One opened without O_APPEND would go on writing where it was, past a hole.
        for descriptor in writers { lseek(descriptor, 0, SEEK_SET) }
    }
}
