public import CoreGraphics
public import Foundation
internal import CryptoKit
internal import ImageIO
internal import Synchronization
internal import UniformTypeIdentifiers
@_spi(PoolCLI) import PoolFaces

/// A face model the person named in the settings file (`faceModels`): a program of theirs that pool starts and
/// speaks `pool-faces/1` with over stdin and stdout. pool hands it pictures, never anything else about a photo.
/// `.docs/people.md` describes the protocol.
public struct FaceConnector: Sendable {
    public static let protocolVersion = "pool-faces/1"
    /// What pool's own grouping admits of a program's faces: its quality is on its own scale, or absent, so it is not gated.
    @_spi(PoolCLI) public static let gate = FaceGate(minimumQuality: -.greatestFiniteMagnitude)

    /// What `--face-model` calls it, and the source its vectors are kept under.
    public let id: String
    public let command: URL
    public let arguments: [String]
    /// The one folder the program keeps its model files in.
    public let directory: URL
    public var timeouts = Timeouts()

    /// Whether `other` starts the same program the same way.
    func runs(like other: FaceConnector) -> Bool {
        id == other.id && command == other.command && arguments == other.arguments && directory == other.directory
    }

    /// The command and arguments, hashed: reads are recorded under it with the program's revision, so another
    /// program or model under the same id reads every photo again instead of mixing its vectors in.
    var launch: String {
        let digest = SHA256.hash(data: Data(([command.path] + arguments).joined(separator: "\u{0}").utf8))
        return digest.prefix(6).map { String(format: "%02x", $0) }.joined()
    }

    /// How long pool waits for each answer before it ends the program.
    public struct Timeouts: Sendable {
        public var hello: Duration = .seconds(15)
        public var read: Duration = .seconds(120)
        public var group: Duration = .seconds(1800)
        public var remove: Duration = .seconds(60)
        /// An install may take as long as it reports progress at least this often.
        public var installQuiet: Duration = .seconds(120)
        /// After stdin closes, before the program is ended.
        public var exit: Duration = .seconds(5)

        public init() { }
    }

    public init(_ entry: PoolSettings.FaceModelEntry, dataDirectory: URL) {
        id = entry.id
        command = URL(filePath: entry.command)
        arguments = entry.arguments ?? []
        directory = dataDirectory.appending(path: "FaceModels/\(entry.id)")
    }

    /// The settings' face models, in their order.
    public static func configured(_ settings: PoolSettings, dataDirectory: URL) -> [FaceConnector] {
        (settings.faceModels ?? []).map { FaceConnector($0, dataDirectory: dataDirectory) }
    }

    /// What the program says about itself in its first answer.
    public struct Hello: Decodable, Sendable {
        public var `protocol`: String
        public var name: String
        public var summary: String?
        public var license: String
        public var licenseURL: String?
        /// What reads are recorded under: a new revision reads every photo again.
        public var revision: String
        /// The grouping's signature; nil when the program leaves grouping to pool.
        public var grouper: String?
        public var installed: Bool
        public var concurrency: Int?
    }

    /// Starts the program and reads its hello. The session ends the program when it is closed or let go.
    public func start() throws(PoolError) -> ConnectorSession {
        let session = try ConnectorSession(self)
        do throws(PoolError) {
            try session.greet()
        } catch {
            session.close()
            throw error
        }
        return session
    }
}

/// One run of a connector's program: requests out on stdin, answers back on stdout, matched by id.
public final class ConnectorSession: Sendable {
    public let connector: FaceConnector
    private let process: Process
    private let input: FileHandle
    private let state = Mutex(State())
    /// Pictures handed to the program, in a folder only this user opens, removed when the session ends.
    let pictures: URL

    private struct Pending {
        var request: String
        var deliver: @Sendable (Result<Data, PoolError>) -> Void
        var progress: (@Sendable (Double) -> Void)?
        var timer: (any DispatchSourceTimer)?
        var quiet: Duration?
    }

    private struct State {
        var nextID = 1
        var pending = [Int: Pending]()
        var stdout = Data()
        var lastError = ""
        var stderr = Data()
        /// Set once stderr ends, so an exit is reported with the last line the program wrote there.
        var stderrEnded = false
        var exitStatus: Int32?
        var failure: PoolError?
        var closing = false
        var hello: FaceConnector.Hello?
        var onFailure = [@Sendable (PoolError) -> Void]()
    }

    private static let queue = DispatchQueue(label: "day.pool.connector")

    fileprivate init(_ connector: FaceConnector) throws(PoolError) {
        self.connector = connector
        let manager = FileManager.default
        guard manager.isExecutableFile(atPath: connector.command.path) else {
            throw .people(.connectorMissing(connector.id, command: connector.command.path))
        }
        TemporaryFolders.removeLeftovers(TemporaryFolders.connectorPictures)
        let folder = manager.temporaryDirectory.appending(path: "\(TemporaryFolders.connectorPictures)\(getpid())-\(UUID().uuidString)")
        do {
            try manager.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try manager.createDirectory(at: connector.directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            throw .io(error.localizedDescription)
        }
        pictures = folder
        process = Process()
        process.executableURL = connector.command
        process.arguments = connector.arguments
        let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr
        input = stdin.fileHandleForWriting
        // A write after the program exits is an error to report, not a signal that ends pool.
        _ = fcntl(input.fileDescriptor, F_SETNOSIGPIPE, 1)
        stdout.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            guard let self else { return }
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                // A program that exits closes its output first: give its exit status the moment to arrive and name it.
                Self.queue.asyncAfter(deadline: .now() + .milliseconds(250)) { [weak self] in self?.ended(reason: "it closed its output") }
            } else {
                self.received(chunk)
            }
        }
        stderr.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            guard let self else { return }
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                let status = self.state.withLock { state in
                    state.stderrEnded = true
                    let line = String(decoding: state.stderr, as: UTF8.self)
                    if !line.trimmingCharacters(in: .whitespaces).isEmpty { state.lastError = line }
                    return state.exitStatus
                }
                if let status { self.ended(reason: "it exited with status \(status)") }
                return
            }
            self.state.withLock { state in
                state.stderr.append(chunk)
                while let newline = state.stderr.firstIndex(of: UInt8(ascii: "\n")) {
                    let line = String(decoding: state.stderr[state.stderr.startIndex..<newline], as: UTF8.self)
                    if !line.trimmingCharacters(in: .whitespaces).isEmpty { state.lastError = line }
                    state.stderr.removeSubrange(state.stderr.startIndex...newline)
                }
                if state.stderr.count > 4096 { state.stderr.removeAll() }
            }
        }
        process.terminationHandler = { [weak self] process in
            guard let self else { return }
            let status = process.terminationStatus
            let heard = state.withLock { state in
                state.exitStatus = status
                return state.stderrEnded
            }
            // A child of the program may hold stderr open: the exit is reported without its last line after a second.
            if heard { ended(reason: "it exited with status \(status)") } else {
                Self.queue.asyncAfter(deadline: .now() + 1) { [weak self] in self?.ended(reason: "it exited with status \(status)") }
            }
        }
        do {
            try process.run()
        } catch {
            try? manager.removeItem(at: folder)
            throw .people(.connectorMissing(connector.id, command: connector.command.path))
        }
    }

    deinit { close() }

    /// What the program said about itself.
    public var hello: FaceConnector.Hello {
        guard let hello = state.withLock(\.hello) else { preconditionFailure("a session is handed out only after its hello") }
        return hello
    }

    /// Why the program stopped, once it has.
    public var failure: PoolError? { state.withLock(\.failure) }

    /// Called once, with the failure, when the program stops before it is closed.
    public func onFailure(_ handler: @escaping @Sendable (PoolError) -> Void) {
        let failed: PoolError? = state.withLock { state in
            if state.failure == nil { state.onFailure.append(handler) }
            return state.failure
        }
        if let failed { handler(failed) }
    }

    fileprivate func greet() throws(PoolError) {
        struct Greeting: Encodable { let `protocol` = FaceConnector.protocolVersion; let directory: String }
        let data = try requestNow("hello", Greeting(directory: connector.directory.path), timeout: connector.timeouts.hello)
        let hello: FaceConnector.Hello
        do { hello = try JSONDecoder().decode(FaceConnector.Hello.self, from: data) } catch {
            throw fail(.people(.connectorFailed(connector.id, reason: "its hello is not pool-faces/1 (\(Self.decodingReason(error))).")))
        }
        guard hello.protocol == FaceConnector.protocolVersion else {
            let spoken = Output.terminalSafe(String(hello.protocol.prefix(40)))
            throw fail(.people(.connectorFailed(connector.id, reason: "it speaks \(spoken), and this pool speaks \(FaceConnector.protocolVersion).")))
        }
        state.withLock { $0.hello = hello }
    }

    /// Asks and waits on this thread: for callers that cannot suspend, such as a grouper.
    func requestNow(_ method: String, _ parameters: some Encodable & Sendable, timeout: Duration?) throws(PoolError) -> Data {
        let answer = Mutex<Result<Data, PoolError>?>(nil)
        let done = DispatchSemaphore(value: 0)
        send(method, parameters, timeout: timeout, progress: nil) { result in
            answer.withLock { $0 = result }
            done.signal()
        }
        // A thread that cannot suspend still ends the program when its task is cancelled, as Ctrl-C does.
        while done.wait(timeout: .now() + .milliseconds(100)) == .timedOut {
            if Task.isCancelled { fail(.cancelled) }
        }
        return try answer.withLock { $0! }.get()
    }

    func request(
        _ method: String, _ parameters: some Encodable & Sendable, timeout: Duration?, progress: (@Sendable (Double) -> Void)? = nil,
    ) async throws(PoolError) -> Data {
        let result = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Result<Data, PoolError>, Never>) in
                send(method, parameters, timeout: timeout, progress: progress) { continuation.resume(returning: $0) }
            }
        } onCancel: {
            fail(.cancelled)
        }
        return try result.get()
    }

    /// Sends one request; `deliver` gets the answer's `result` or why there is none, exactly once.
    private func send(
        _ method: String, _ parameters: some Encodable & Sendable, timeout: Duration?, progress: (@Sendable (Double) -> Void)?,
        deliver: @escaping @Sendable (Result<Data, PoolError>) -> Void,
    ) {
        let quiet = progress == nil ? nil : timeout
        let id: Int? = state.withLock { state in
            guard state.failure == nil, !state.closing else { return nil }
            let id = state.nextID
            state.nextID += 1
            state.pending[id] = Pending(request: method, deliver: deliver, progress: progress, quiet: quiet)
            return id
        }
        guard let id else { return deliver(.failure(failure ?? .people(.connectorFailed(connector.id, reason: "it was already ended.")))) }
        if let timeout { arm(id, after: timeout) }
        var line: Data
        do { line = try JSONEncoder().encode(ConnectorRequest(id: id, method: method, parameters: parameters)) } catch {
            return finish(id, with: .failure(.io("A request to the face model \(connector.id) could not be written: \(error.localizedDescription)")))
        }
        line.append(UInt8(ascii: "\n"))
        do {
            try input.write(contentsOf: line)
        } catch {
            _ = fail(exitReason(default: "it stopped reading its input"))
        }
    }

    private func arm(_ id: Int, after timeout: Duration) {
        let timer = DispatchSource.makeTimerSource(queue: Self.queue)
        let (seconds, attoseconds) = timeout.components
        timer.schedule(deadline: .now() + .nanoseconds(Int(seconds) * 1_000_000_000 + Int(attoseconds / 1_000_000_000)))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let request = self.state.withLock { $0.pending[id]?.request }
            guard let request else { return }
            _ = self.fail(.people(.connectorTimedOut(self.connector.id, request: request, seconds: Int(seconds))))
        }
        let replaced = state.withLock { state -> (any DispatchSourceTimer)? in
            guard state.pending[id] != nil else { return nil }
            let old = state.pending[id]?.timer
            state.pending[id]?.timer = timer
            return old
        }
        replaced?.cancel()
        timer.resume()
        if state.withLock({ $0.pending[id] == nil }) { timer.cancel() }
    }

    private func finish(_ id: Int, with result: Result<Data, PoolError>) {
        guard let pending = state.withLock({ $0.pending.removeValue(forKey: id) }) else { return }
        pending.timer?.cancel()
        pending.deliver(result)
    }

    private func received(_ chunk: Data) {
        let lines: [Data] = state.withLock { state in
            state.stdout.append(chunk)
            var lines = [Data]()
            while let newline = state.stdout.firstIndex(of: UInt8(ascii: "\n")) {
                lines.append(Data(state.stdout[state.stdout.startIndex..<newline]))
                state.stdout.removeSubrange(state.stdout.startIndex...newline)
            }
            return lines
        }
        for line in lines where !line.allSatisfy({ $0 == 0x20 || $0 == 0x0D || $0 == 0x09 }) { handle(line) }
    }

    private func handle(_ line: Data) {
        func notProtocol() {
            let shown = Output.terminalSafe(String(decoding: line.prefix(80), as: UTF8.self))
            _ = fail(.people(.connectorFailed(connector.id, reason: "it printed something that is not pool-faces/1: \(Argv.quoted(shown))")))
        }
        guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any], let id = object["id"] as? Int else { return notProtocol() }
        guard let pending = state.withLock({ $0.pending[id] }) else {
            _ = fail(.people(.connectorFailed(connector.id, reason: "it answered request \(id), which pool never sent or had its answer to.")))
            return
        }
        if let progress = object["progress"] as? Double, object["result"] == nil, object["error"] == nil {
            pending.progress?(min(max(progress, 0), 1))
            if let quiet = pending.quiet { arm(id, after: quiet) }
            return
        }
        if let error = object["error"] as? [String: Any] {
            let message = Output.terminalSafe(String((error["message"] as? String ?? "no reason given").prefix(200)))
            return finish(id, with: .failure(.people(.connectorFailed(connector.id, reason: "it refused \(pending.request): \(message)"))))
        }
        guard let result = object["result"], JSONSerialization.isValidJSONObject(result), let data = try? JSONSerialization.data(withJSONObject: result) else {
            return notProtocol()
        }
        finish(id, with: .success(data))
    }

    private func ended(reason: String) {
        guard !state.withLock(\.closing) else { return }
        _ = fail(exitReason(default: reason))
    }

    private func exitReason(default reason: String) -> PoolError {
        let last = state.withLock(\.lastError)
        let said = last.isEmpty ? "" : " Its last line on stderr: \(Argv.quoted(Output.terminalSafe(String(last.prefix(200)))))"
        return .people(.connectorFailed(connector.id, reason: "\(reason).\(said)"))
    }

    /// Records the first failure, ends the program, and answers every waiting request with it.
    @discardableResult
    func fail(_ error: PoolError) -> PoolError {
        let (first, pending, handlers): (PoolError?, [Pending], [@Sendable (PoolError) -> Void]) = state.withLock { state in
            if let failure = state.failure { return (failure, [], []) }
            state.failure = error
            let pending = Array(state.pending.values)
            state.pending.removeAll()
            let handlers = state.onFailure
            state.onFailure.removeAll()
            return (nil, pending, handlers)
        }
        if let first { return first }
        if process.isRunning { process.terminate() }
        for request in pending {
            request.timer?.cancel()
            request.deliver(.failure(error))
        }
        for handler in handlers { handler(error) }
        return error
    }

    /// Closes stdin and lets the program exit; one still running after `timeouts.exit` is ended.
    public func close() {
        let already = state.withLock { state in
            defer { state.closing = true }
            return state.closing
        }
        guard !already else { return }
        try? input.close()
        let process = process, pictures = pictures, grace = connector.timeouts.exit
        if process.isRunning {
            Self.queue.asyncAfter(deadline: .now() + .milliseconds(Int(grace.components.seconds * 1000))) {
                guard process.isRunning else { return }
                process.terminate()
                let pid = process.processIdentifier
                Self.queue.asyncAfter(deadline: .now() + 2) { if process.isRunning { kill(pid, SIGKILL) } }
            }
        }
        try? FileManager.default.removeItem(at: pictures)
    }

    private static func decodingReason(_ error: any Error) -> String {
        guard let error = error as? DecodingError else { return error.localizedDescription }
        switch error {
        case .keyNotFound(let key, _): return "\(key.stringValue) is missing"
        case .typeMismatch(_, let context), .valueNotFound(_, let context), .dataCorrupted(let context):
            return "\(context.codingPath.map(\.stringValue).joined(separator: ".")) is not what pool-faces/1 says"
        @unknown default: return error.localizedDescription
        }
    }
}

extension ConnectorSession {
    /// Downloads the model's files into the connector's folder, reporting progress from 0 to 1.
    public func install(progress: @escaping @Sendable (Double) -> Void) async throws(PoolError) {
        struct None: Encodable { }
        _ = try await request("install", None(), timeout: connector.timeouts.installQuiet, progress: progress)
    }

    /// Deletes what `install` downloaded.
    public func remove() async throws(PoolError) {
        struct None: Encodable { }
        _ = try await request("remove", None(), timeout: connector.timeouts.remove)
    }

    /// Reads the faces of each picture it is handed, at most `hello.concurrency` at once.
    public var reader: any FaceReading { ConnectorReader(session: self, turns: Turns(Swift.min(Swift.max(hello.concurrency ?? 1, 1), 16))) }

    /// The program's own grouping, or nil when it leaves grouping to pool.
    public var grouper: (any FaceGrouper)? { hello.grouper.map { ConnectorGrouper(session: self, signature: $0) } }
}

/// A request's line: its id and method beside the method's own fields.
private struct ConnectorRequest<Parameters: Encodable>: Encodable {
    let id: Int, method: String, parameters: Parameters
    private enum Keys: String, CodingKey { case id, method }
    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Keys.self)
        try container.encode(id, forKey: .id)
        try container.encode(method, forKey: .method)
        try parameters.encode(to: encoder)
    }
}

/// How many reads may be with the program at once.
private actor Turns {
    private var free: Int
    private var waiting = [CheckedContinuation<Void, Never>]()

    init(_ count: Int) { free = count }

    func take() async {
        if free > 0 { free -= 1; return }
        await withCheckedContinuation { waiting.append($0) }
    }

    func give() {
        if waiting.isEmpty { free += 1 } else { waiting.removeFirst().resume() }
    }
}

struct ConnectorReader: FaceReading {
    let session: ConnectorSession
    fileprivate let turns: Turns

    var source: String { session.connector.id }
    var revision: String { "\(session.hello.revision)+\(session.connector.launch)" }

    private struct Answer: Decodable {
        struct Face: Decodable {
            var box: FaceBox
            var confidence: Double
            var quality: Double?
            var roll: Double?
            var yaw: Double?
            var pitch: Double?
            var sharpness: Double?
            var eyeOpenness: Double?
            var vector: [Float]?
        }
        var faces: [Face]
    }

    func faces(in image: CGImage) async throws(FaceModelError) -> [FoundFace] {
        await turns.take()
        let result = await read(image)
        await turns.give()
        return try result.get()
    }

    private func read(_ image: CGImage) async -> Result<[FoundFace], FaceModelError> {
        do throws(FaceModelError) { return .success(try await faces(read: image)) } catch { return .failure(error) }
    }

    private func faces(read image: CGImage) async throws(FaceModelError) -> [FoundFace] {
        let file = session.pictures.appending(path: "\(UUID().uuidString).png")
        guard Self.write(image, to: file) else { throw .readFailed("The picture could not be written for the face model \(source).") }
        defer { try? FileManager.default.removeItem(at: file) }
        struct Read: Encodable { let image: String }
        let data: Data
        do throws(PoolError) {
            data = try await session.request("read", Read(image: file.path), timeout: session.connector.timeouts.read)
        } catch {
            throw .readFailed(error.message)
        }
        let answer: Answer
        do { answer = try JSONDecoder().decode(Answer.self, from: data) } catch {
            let failure = session.fail(.people(.connectorFailed(source, reason: "its answer to read is not pool-faces/1.")))
            throw .readFailed(failure.message)
        }
        return answer.faces.compactMap { face in
            let box = face.box
            guard box.width > 0, box.height > 0, box.x >= -0.01, box.y >= -0.01, box.x + box.width <= 1.01, box.y + box.height <= 1.01 else { return nil }
            let pixels = Int(min(box.width * Double(image.width), box.height * Double(image.height)).rounded())
            let vector = face.vector.flatMap { $0.isEmpty ? nil : FaceVector(source: source, revision: revision, confidence: face.confidence, values: $0) }
            return FoundFace(
                box: box, pixels: pixels, quality: face.quality, roll: face.roll, yaw: face.yaw, pitch: face.pitch, sharpness: face.sharpness,
                eyeOpenness: face.eyeOpenness, vector: vector)
        }
    }

    static func write(_ image: CGImage, to url: URL) -> Bool {
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return false }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination)
    }
}

struct ConnectorGrouper: FaceGrouper {
    let session: ConnectorSession
    let signature: String

    init(session: ConnectorSession, signature: String) {
        self.session = session
        self.signature = "connector\u{1F}\(session.connector.id)\u{1F}\(signature)"
    }

    struct Request: Encodable {
        struct Face: Encodable {
            let id: Int64, photo: Int64, confidence: Double?, quality: Double?, vector: [Float]
        }
        struct Said: Encodable {
            let labels: [String: [String]], people: [String], different: [[String]]
        }
        let faces: [Face]
        let said: Said
    }

    private struct Answer: Decodable { var groups: [[Int64]] }

    func groups(of faces: FacesToGroup, respecting said: FaceLabels) throws(FaceModelError) -> [[Int64]] {
        let request = Request(faces: faces.faces.enumerated().map { index, face in
            .init(id: face.id, photo: face.photoRow, confidence: face.confidence, quality: face.quality, vector: Array(faces.vector(index)))
        }, said: Self.opaque(said))
        let data: Data
        do throws(PoolError) {
            data = try session.requestNow("group", request, timeout: session.connector.timeouts.group)
        } catch {
            // A refused group ends the pass, so the session keeps why for the caller.
            throw .unreadable(session.fail(error).message)
        }
        let sent = Set(faces.faces.map(\.id))
        guard let answer = try? JSONDecoder().decode(Answer.self, from: data) else {
            throw .unreadable(session.fail(.people(.connectorFailed(session.connector.id, reason: "its answer to group is not pool-faces/1."))).message)
        }
        var seen = Set<Int64>()
        for id in answer.groups.joined() where !sent.contains(id) || !seen.insert(id).inserted {
            throw .unreadable(session.fail(.people(.connectorFailed(session.connector.id, reason: "its groups name face \(id) twice, or one pool never sent."))).message)
        }
        return answer.groups.filter { !$0.isEmpty }.map { $0.sorted() }.sorted { $0[0] < $1[0] }
    }

    /// What the person said, with every label a token of this request alone: no person's id or name leaves pool.
    static func opaque(_ said: FaceLabels) -> Request.Said {
        let all = Set(said.labels.values.joined()).union(said.people).union(said.different.joined()).sorted()
        let token = Dictionary(uniqueKeysWithValues: all.enumerated().map { ($1, "l\($0 + 1)") })
        return Request.Said(
            labels: Dictionary(uniqueKeysWithValues: said.labels.map { ("\($0.key)", $0.value.compactMap { token[$0] }.sorted()) }),
            people: said.people.compactMap { token[$0] }.sorted(),
            different: said.different.map { $0.compactMap { token[$0] } }.sorted { $0.lexicographicallyPrecedes($1) })
    }
}
