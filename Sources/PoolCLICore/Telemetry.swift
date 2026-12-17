import Darwin
public import Foundation

/// Anonymous usage counts for the command-line tool: one event per command, kept with a random
/// install id in one small file in the data folder and sent in batches to pool's own collector.
/// Nothing here is handed a photo, a path, a search text or a name, so none can be sent.
public struct Telemetry: Sendable {
    /// What one command leaves behind. Every field is listed in `.docs/telemetry.md`; the collector
    /// refuses a field it does not know.
    public struct Event: Sendable, Hashable, Codable {
        /// Random, so the collector can drop a batch it was sent twice.
        public var id: String
        public var time: Date
        /// The command by its words, without `pool`: `search`, `albums add`.
        public var command: String
        /// The options used, by name and never with a value: `--limit`, `--person`.
        public var options: [String]
        /// `ok`, or the stable code of the error the command ended with.
        public var outcome: String
        public var exitCode: Int32
        /// At most a day, the most the collector takes: a watcher runs for days, and one event out of range loses its whole batch.
        public var milliseconds: Int
        /// Whether the output went to a terminal: a person, as opposed to a pipe or an agent.
        public var interactive: Bool
        public var version: String
        /// The macOS version, `27.2`.
        public var system: String
        public var architecture: String

        public init(
            id: String = UUID().uuidString, time: Date = Date(), command: String, options: [String], outcome: String, exitCode: Int32,
            milliseconds: Int, interactive: Bool, version: String, system: String = Telemetry.system, architecture: String = Telemetry.architecture,
        ) {
            self.id = id
            self.time = time
            self.command = command
            self.options = options
            self.outcome = outcome
            self.exitCode = exitCode
            self.milliseconds = Self.bounded(milliseconds)
            self.interactive = interactive
            self.version = version
            self.system = system
            self.architecture = architecture
        }

        static let longest = 86_400_000
        static func bounded(_ milliseconds: Int) -> Int { min(max(milliseconds, 0), longest) }
    }

    /// Why nothing is recorded, in the order checked: the person's word first.
    public enum Off: String, Sendable, Hashable, Codable, CaseIterable {
        /// `DO_NOT_TRACK` is set to anything but `0` or `false`, the convention tools share.
        case doNotTrack = "DO_NOT_TRACK"
        /// `POOL_TELEMETRY` is `0`, `off` or `false`.
        case variable = "POOL_TELEMETRY"
        /// `pool telemetry disable`, kept as `telemetry.enabled` in the settings.
        case settings
        /// A CI run: `CI` is set.
        case ci = "CI"
        /// A build run from where it was built, never installed: a developer's or a test's.
        case notInstalled = "not_installed"

        public var sentence: String {
            switch self {
            case .doNotTrack: "DO_NOT_TRACK is set"
            case .variable: "POOL_TELEMETRY turns it off"
            case .settings: "turned off with `pool telemetry disable`"
            case .ci: "this is a CI run"
            case .notInstalled: "this pool was not installed, so it is a development build"
            }
        }
    }

    public struct Status: Sendable, Hashable, Codable {
        public var enabled: Bool
        public var off: Off?
        public var endpoint: String
        /// Nil until the first event is recorded, and again after `pool telemetry disable`.
        public var installID: String?
        /// What is waiting to be sent, exactly as it will be sent.
        public var queued: [Event]
    }

    struct Stored: Codable, Equatable {
        var format = Telemetry.format
        var id: String
        /// The last time a send was started, so a burst of commands starts one.
        var attempted: Date?
        /// Whether `notice` was shown for this install id; nil in a file from before there was one.
        var noticed: Bool?
        var events: [Event] = []
    }

    /// Shown on stderr once, before the first event is kept.
    public static let notice = "pool records anonymous usage counts: the command, its options by name and how it ended, never a search text, a path or a name. `pool telemetry` shows what is sent; `pool telemetry disable` or DO_NOT_TRACK=1 turns it off. This notice is shown once."

    /// The status a send ended with; nil when the collector was not reached.
    public typealias Send = @Sendable (URLRequest) async -> Int?

    public static let fileName = "telemetry.json"
    static let format = "pool-telemetry/1"
    /// pool's collector, or the one `POOL_TELEMETRY_URL` names: a test's, or a company's own.
    public static var endpoint: URL {
        ProcessInfo.processInfo.environment["POOL_TELEMETRY_URL"].flatMap { $0.isEmpty ? nil : URL(string: $0) }
            ?? URL(string: "https://telemetry.pool.day/v1/events")!
    }
    /// Commands in a burst share one send.
    static let pause: TimeInterval = 60
    /// The longest one send may take, well inside `pause`.
    static let sendLimit = 20
    /// More than this waiting means the collector has not been reached for long; the oldest go.
    static let room = 200

    public var file: URL
    public var endpoint: URL
    var send: Send

    public init(file: URL = PoolData.directory.appending(path: Telemetry.fileName), endpoint: URL = Telemetry.endpoint, send: @escaping Send = Telemetry.post) {
        self.file = file
        self.endpoint = endpoint
        self.send = send
    }

    // MARK: - Whether to record

    /// Nil when events may be recorded. `settings` is nil when the file could not be read: then the
    /// person's choice is unknown, which counts as off.
    public static func off(environment: [String: String], settings: PoolSettings?, installed: Bool) -> Off? {
        func set(_ name: String) -> String? { environment[name].map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.flatMap { $0.isEmpty ? nil : $0 } }
        if let value = set("DO_NOT_TRACK"), !["0", "false"].contains(value) { return .doNotTrack }
        if let value = set("POOL_TELEMETRY"), ["0", "false", "off", "no"].contains(value) { return .variable }
        guard let settings, settings.telemetry?.enabled != false else { return .settings }
        if let value = set("CI"), !["0", "false"].contains(value) { return .ci }
        return installed ? nil : .notInstalled
    }

    /// The options a command line names, without their values: the words before a `--` that are
    /// options the command has. `known` is the command's own list, so a value that only looks like
    /// an option (some options take any next word as their value) is never taken for one.
    public static func optionNames(in arguments: [String], known: Set<String>) -> [String] {
        Set(arguments.prefix(while: { $0 != "--" }).map { String($0.prefix { $0 != "=" }) }).intersection(known).sorted()
    }

    /// Every `--option` a command takes, hidden ones included: the long names in ArgumentParser's description of
    /// the command (`_dumpHelp`), the list `optionNames` reads a line against. Only the names are decoded.
    public static func options(inDescription description: String) -> Set<String> {
        struct Name: Decodable { let kind: String; let name: String }
        struct Argument: Decodable { let names: [Name]? }
        struct Command: Decodable { let arguments: [Argument]? }
        struct Tool: Decodable { let command: Command }
        guard let tool = try? JSONDecoder().decode(Tool.self, from: Data(description.utf8)) else { return [] }
        return Set((tool.command.arguments ?? []).flatMap { $0.names ?? [] }.filter { $0.kind == "long" }.map { "--" + $0.name })
    }

    public static var system: String {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return "\(version.majorVersion).\(version.minorVersion)"
    }

    public static var architecture: String {
        #if arch(arm64)
        "arm64"
        #else
        "x86_64"
        #endif
    }

    // MARK: - The file

    /// Whether the entry is the telemetry file, or a save of it a crash left unfinished, by its own
    /// word and not by its name alone: `pool uninstall` removes only these.
    static func owns(_ name: String, _ file: URL) -> Bool {
        let isOwn = { (file: URL) in (try? load(from: file)) != nil }
        return name == fileName ? isOwn(file) : PrivateFile.isUnfinishedSave(name, of: fileName, at: file, isOwn: isOwn)
    }

    /// Nil when there is no file; a file that is not pool's is an error, never overwritten.
    private static func load(from file: URL) throws(PoolError) -> Stored? {
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let data = FileManager.default.contents(atPath: file.path), var stored = try? decoder.decode(Stored.self, from: data),
              stored.format == format else {
            throw .io("The file at \(file.path) is not pool's telemetry file, so pool leaves it as it is.")
        }
        // Events an older pool kept without the bound.
        for index in stored.events.indices { stored.events[index].milliseconds = Event.bounded(stored.events[index].milliseconds) }
        return stored
    }

    /// One change at a time, read under the lock it is saved under.
    private func change<Value>(_ body: (inout Stored?) -> Value) throws(PoolError) -> Value {
        try PrivateFile.locked(beside: file) { () throws(PoolError) in
            let stored = try Self.load(from: file)
            var changed = stored
            let value = body(&changed)
            guard changed != stored else { return value }
            guard let changed else {
                guard unlink(file.path) == 0 || errno == ENOENT else { throw .io("Could not remove \(file.path).") }
                return value
            }
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            guard let data = try? encoder.encode(changed) else { throw .io("The telemetry file could not be encoded.") }
            try PrivateFile.replace(file, with: data)
            return value
        }
    }

    // MARK: - Recording and sending

    /// Keeps `event` for the next send, making the install id on the first one. `notice` runs first,
    /// under the file's lock, when this install has not shown it yet. True when a send should start
    /// now: none was started in the last minute.
    @discardableResult
    public func record(_ event: Event, now: Date = Date(), notice: () -> Void) throws(PoolError) -> Bool {
        try change { stored in
            var kept = stored ?? Stored(id: UUID().uuidString)
            if kept.noticed != true {
                notice()
                kept.noticed = true
            }
            kept.events = Array((kept.events + [event]).suffix(Self.room))
            stored = kept
            return kept.attempted.map { now.timeIntervalSince($0) >= Self.pause } ?? true
        }
    }

    /// Sends what is waiting, unless another send started within the last minute. The file is not
    /// locked while the collector is asked, so no command waits on the network.
    public func flush(now: Date = Date()) async throws(PoolError) {
        let batch: Stored? = try change { stored in
            guard var kept = stored, !kept.events.isEmpty, kept.attempted.map({ now.timeIntervalSince($0) >= Self.pause }) ?? true else { return nil }
            kept.attempted = now
            stored = kept
            return kept
        }
        guard let batch else { return }
        struct Body: Encodable {
            let installID: String
            let events: [Event]
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var request = URLRequest(url: endpoint, timeoutInterval: 10)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // Set here so the system does not fill them in: its own would name this Mac's languages and system build.
        request.setValue("pool", forHTTPHeaderField: "User-Agent")
        request.setValue("en", forHTTPHeaderField: "Accept-Language")
        request.httpBody = try? encoder.encode(Body(installID: batch.id, events: batch.events))
        // A batch the collector will never take (4xx) is dropped with one it took, so it cannot block the next.
        // Anything else, a redirect included, is no answer about the batch: it waits.
        guard let status = await send(request),
              (200..<300).contains(status) || ((400..<500).contains(status) && status != 408 && status != 429) else { return }
        let sent = Set(batch.events.map(\.id))
        try change { stored in stored?.events.removeAll { sent.contains($0.id) } }
    }

    /// Whether events are recorded, and exactly what is waiting to be sent.
    public func status(off: Off?) throws(PoolError) -> Status {
        let stored = try Self.load(from: file)
        return Status(enabled: off == nil, off: off, endpoint: endpoint.absoluteString, installID: stored?.id, queued: stored?.events ?? [])
    }

    /// Forgets the install id and whatever was waiting: turning telemetry off leaves nothing behind.
    public func erase() throws(PoolError) {
        try change { $0 = nil }
    }

    /// A redirect is followed only within the host asked, as every other request of pool's is: a
    /// batch is for pool's collector and goes nowhere else. One that is refused comes back as its 3xx.
    public static let post: Send = { request in
        var request = request
        request.httpShouldHandleCookies = false
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        let sending = request
        // A request's own timeout counts silence, not the whole exchange: a slow answer is cut off here,
        // so a sender never outlives the pause before the next one.
        return await withTaskGroup(of: Int?.self) { group in
            group.addTask { ((try? await URLSession.shared.data(for: sending, delegate: SameOriginRedirects()))?.1 as? HTTPURLResponse)?.statusCode }
            group.addTask {
                try? await Task.sleep(for: .seconds(sendLimit))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }
}
