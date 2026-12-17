import Darwin
public import Foundation

/// What pool did to a library, one JSON line per change, beside the index. A record to read, never
/// replayed: the way back from a change is the `undo` its line holds, run by a person or an agent.
/// A change the system asks the person about is written before it is asked, and its line is
/// replaced by what came of it: a line of the same `id` further down wins.
public struct ChangeLog: Sendable {
    public enum State: String, Sendable, Hashable, Codable {
        case applied, declined
        /// The system was asked and no answer is recorded; the question may still be on the screen.
        case unanswered
        /// The change was asked for and could not be made.
        case failed
    }

    public struct Entry: Sendable, Hashable, Codable {
        public var id: String
        public var date: Date
        public var source: String
        /// The kind of change: `delete`, `album.add`.
        public var change: String
        public var state: State
        /// Whether the system asks the person about a change of this kind: the latest such change
        /// of a source is the one a later command checks before it asks again.
        public var asked: Bool
        /// How many photos the command named, and how many the change took effect on.
        public var photos: Int
        public var changed: Int?
        public var album: ChangeOutcome.Album?
        /// The commands that take the change back; for an unanswered one, those that would if it went through.
        public var undo: [String]
        public var message: String
        /// For an unanswered change, what it named: a later command reads the index to tell whether it went through.
        public var waiting: Waiting?
    }

    public struct Waiting: Sendable, Hashable, Codable {
        public var photos: [String]
        public var album: String?
    }

    public static let fileName = "changes.jsonl"
    static let partialSuffix = PrivateFile.partialSuffix
    /// The file's first line, by which pool knows the log as its own: the data folder may be one
    /// the person named, with a file of this name already in it.
    static let formatLine = Data(#"{"format":"pool-changes/1"}"#.utf8) + [newline]
    /// Above this the older half of the changes goes; an undo that names thousands of photos is a long line.
    static let roomInBytes = 4 << 20
    private static let newline = UInt8(ascii: "\n")

    public var url: URL
    var room: Int

    public init(url: URL = PoolData.directory.appending(path: ChangeLog.fileName)) {
        self.url = url
        room = Self.roomInBytes
    }

    /// Whether the entry is the log, or a rewrite of it a crash left unfinished, by its own first
    /// line and not by its name alone: `pool uninstall` removes only these.
    static func owns(_ name: String, _ file: URL) -> Bool {
        let isOwn = { (file: URL) in
            guard let handle = try? FileHandle(forReadingFrom: file) else { return false }
            defer { try? handle.close() }
            return (try? handle.read(upToCount: formatLine.count)) == formatLine
        }
        return name == fileName ? isOwn(file) : PrivateFile.isUnfinishedSave(name, of: fileName, at: file, isOwn: isOwn)
    }

    /// The changes, oldest first by when each was first written. A line that cannot be read is
    /// skipped: the log is a record, not what pool acts on alone.
    public func entries() throws(PoolError) -> [Entry] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        guard let data = FileManager.default.contents(atPath: url.path) else { throw .io("The change log at \(url.path) could not be read.") }
        guard data.isEmpty || data.starts(with: Self.formatLine) else { throw notPools }
        return Self.entries(in: data)
    }

    private static func entries(in data: Data) -> [Entry] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var order = [String]()
        var latest = [String: Entry]()
        for line in data.split(separator: newline).dropFirst() {
            guard let entry = try? decoder.decode(Entry.self, from: line) else { continue }
            if latest.updateValue(entry, forKey: entry.id) == nil { order.append(entry.id) }
        }
        return order.compactMap { latest[$0] }
    }

    /// The change of `source` a command checks before the system is asked again: the latest one it asked about.
    public func latestAsked(in source: String) throws(PoolError) -> Entry? {
        try entries().last { $0.source == source && $0.asked }
    }

    private static func line(_ entry: Entry) throws(PoolError) -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let line = try? encoder.encode(entry) else { throw .io("The change could not be written to the log.") }
        return line + [newline]
    }

    private var notPools: PoolError {
        .io("The file at \(url.path) is not pool's change log, so pool leaves it as it is. Move it, or point POOL_DATA at another folder.")
    }

    /// Adds one line, readable by its owner only. Two pools writing at once take turns.
    public func append(_ entry: Entry) throws(PoolError) {
        let line = try Self.line(entry)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        while true {
            let file = open(url.path, O_RDWR | O_CREAT | O_APPEND | O_CLOEXEC | O_NOFOLLOW, 0o600)
            guard file >= 0 else { throw .io("The change log at \(url.path) could not be opened.") }
            defer { close(file) }
            guard flock(file, LOCK_EX) == 0 else { throw .io("The change log at \(url.path) could not be locked.") }
            defer { flock(file, LOCK_UN) }
            // A rewrite put a new file under the name while this waited for the lock on the old one.
            var held = stat(), named = stat()
            guard fstat(file, &held) == 0, lstat(url.path, &named) == 0, held.st_ino == named.st_ino, held.st_dev == named.st_dev else { continue }

            var head = [UInt8](repeating: 0, count: Self.formatLine.count)
            let size = lseek(file, 0, SEEK_END)
            guard size == 0 || (pread(file, &head, head.count, 0) == head.count && Data(head) == Self.formatLine) else { throw notPools }
            var text = line
            if size == 0 {
                PrivateFile.keepPrivate(file)
                text = Self.formatLine + line
            } else {
                // A write that stopped halfway left a line without its end: this one must not be read as its rest.
                var last: UInt8 = 0
                if pread(file, &last, 1, size - 1) != 1 || last != Self.newline { text = [Self.newline] + line }
            }
            guard text.withUnsafeBytes({ write(file, $0.baseAddress, $0.count) }) == text.count else {
                ftruncate(file, size)
                throw .io("The change log at \(url.path) could not be written.")
            }
            if Int(size) + text.count > room { rewrite() }
            return
        }
    }

    /// Keeps the newer half of the changes once the file outgrows its room, and with them the one
    /// older change per source a later command still checks: its latest asked one, when unanswered.
    /// Under the writer's lock, as a whole new file put in place by a rename: a rewrite that stops
    /// halfway leaves the log as it was.
    private func rewrite() {
        guard let data = FileManager.default.contents(atPath: url.path) else { return }
        let entries = Self.entries(in: data)
        let recent = max(entries.count / 2, 1)
        var latestAsked = [String: Entry]()
        for entry in entries where entry.asked { latestAsked[entry.source] = entry }
        let checked = Set(latestAsked.values.filter { $0.state == .unanswered }.map(\.id))
        let kept = entries.dropLast(recent).filter { checked.contains($0.id) } + entries.suffix(recent)
        var text = Self.formatLine
        for entry in kept {
            guard let line = try? Self.line(entry) else { return }
            text.append(line)
        }
        let partial = url.path + "." + UUID().uuidString + Self.partialSuffix
        let file = open(partial, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard file >= 0 else { return }
        PrivateFile.keepPrivate(file)
        let written = text.withUnsafeBytes { write(file, $0.baseAddress, $0.count) } == text.count && fsync(file) == 0
        close(file)
        guard written, rename(partial, url.path) == 0 else {
            unlink(partial)
            return
        }
    }
}
