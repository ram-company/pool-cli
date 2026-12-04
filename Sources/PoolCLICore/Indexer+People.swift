import Foundation

internal import Synchronization
@_spi(PoolCLI) import PoolIndexPipeline
@_spi(PoolCLI) import PoolFaces

/// The face model a run of `pool index --people` uses, chosen once before the run: an embedder Vision's faces go
/// to, or a connector whose program reads faces itself and runs for one pass at a time.
public final class FaceEmbedding: Sendable {
    private enum Model { case vision(any FaceReading), connector(FaceConnector) }
    private let model: Model
    /// The session started to check the connector before the lock, handed to the first pass.
    private let started: Mutex<ConnectorSession?>

    /// `id` nil picks Apple's own vector where `embedders` has it, else what `openModel` makes; an explicit
    /// id never calls `openModel`. An id of one of `connectors` starts its program, which must say it is installed.
    @_spi(PoolCLI) public init(
        model id: String? = nil, embedders: FaceEmbedders, connectors: [FaceConnector] = [],
        openModel: () throws(FaceModelError) -> (any FaceEmbedder)?,
    ) throws(PoolError) {
        if let id, let connector = connectors.first(where: { $0.id == id.lowercased() }) {
            model = .connector(connector)
            started = Mutex(try Self.start(connector))
        } else {
            model = .vision(VisionFaceReader(embedder: try embedders.resolve(id, openModel: openModel)))
            started = Mutex(nil)
        }
    }

    /// The source the model's vectors are kept under.
    public var source: String {
        switch model {
        case .vision(let reader): reader.source
        case .connector(let connector): connector.id
        }
    }

    /// The reader for one pass, with the connectors the settings name now: one they no longer name gets no more
    /// photos, and one they changed starts as they say. The program checked before the lock serves the first pass.
    public func pass(connectors: [FaceConnector]) throws(PoolError) -> FacePass {
        switch model {
        case .vision(let reader): return FacePass(reader: reader, session: nil)
        case .connector(let chosen):
            let waiting = started.withLock { started in
                defer { started = nil }
                return started
            }
            guard let current = connectors.first(where: { $0.id == chosen.id }) else {
                waiting?.close()
                throw .config("pool's settings file no longer names the face model \(chosen.id), so it gets no more photos.")
            }
            if let waiting, waiting.connector.runs(like: current) { return FacePass(reader: waiting.reader, session: waiting) }
            waiting?.close()
            let session = try Self.start(current)
            return FacePass(reader: session.reader, session: session)
        }
    }

    private static func start(_ connector: FaceConnector) throws(PoolError) -> ConnectorSession {
        let session = try connector.start()
        guard session.hello.installed else {
            session.close()
            throw .people(.faceModelNotInstalled(connector.id))
        }
        return session
    }
}

/// One pass's reader, and the connector program it runs, which `end()` lets go.
public struct FacePass: Sendable {
    public let reader: any FaceReading
    let session: ConnectorSession?

    public var source: String { reader.source }
    /// What the model's vectors are recorded under: a new revision reads the photos again.
    public var revision: String { reader.revision }

    public func end() { session?.close() }
}

extension Indexer {
    public struct PeopleSummary: Sendable, Hashable, Codable {
        /// Photos read for faces in this run.
        public var read: Int
        public var faces: Int
        /// Photos whose image could not be loaded; the next run tries them again.
        public var unreadable: Int
        public var seconds: Double
        /// Which model made the vectors.
        public var source: String?
        public var grouping: People.GroupingSummary?

        /// The same job over another source, added up.
        public static func + (one: PeopleSummary, other: PeopleSummary) -> PeopleSummary {
            PeopleSummary(
                read: one.read + other.read, faces: one.faces + other.faces, unreadable: one.unreadable + other.unreadable,
                seconds: one.seconds + other.seconds, source: other.source ?? one.source, grouping: other.grouping ?? one.grouping)
        }
    }

    /// Finds the faces in each still matching `query` and stores them with their vectors (PoolKit's
    /// `Indexer.readFaces` at `FaceReader.shortSide`). A connector's program that fails stops the pass at once, with its error.
    public func readFaces(source: any AssetSource, query: PhotoQuery, pass: FacePass) async throws(PoolError) -> PeopleSummary {
        let reader = pass.reader
        let work = Task { () async -> Result<FaceSummary, IndexingError<PoolError>> in
            do throws(IndexingError<PoolError>) {
                return .success(try await readFaces(source: source, query: query, reader: reader, side: FaceReader.shortSide))
            } catch {
                return .failure(error)
            }
        }
        pass.session?.onFailure { _ in work.cancel() }
        let result = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
        // A program that failed says why; a cancelled read only means the pass was stopping, for its own reason.
        if let failure = pass.session?.failure, failure != .cancelled { throw failure }
        let summary: FaceSummary
        switch result {
        case .success(let value): summary = value
        case .failure(let error): throw PoolError(error)
        }
        return PeopleSummary(
            read: summary.read, faces: summary.faces, unreadable: summary.unreadable, seconds: summary.duration.seconds, source: summary.source, grouping: nil)
    }
}
