internal import CoreGraphics
import Foundation

/// The face model one pass uses, chosen once before the pass.
public struct FaceEmbedding: Sendable {
    let embedder: any FaceEmbedder

    /// `id` nil picks Apple's own vector where `embedders` has it, else what `openModel` makes; an explicit
    /// id never calls `openModel`.
    public init(model id: String? = nil, embedders: FaceEmbedders, openModel: () throws(FaceModelError) -> (any FaceEmbedder)?) throws(PoolError) {
        embedder = try embedders.resolve(id, openModel: openModel)
    }

    public var source: String { embedder.source }
    /// What the model's vectors are recorded under: a new revision reads the photos again.
    public var revision: String { embedder.revision }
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

    /// Finds the faces in each still matching `query` and stores them with their vectors. Screenshots
    /// are left out unless the query asks for them: their faces are mostly strangers. Photos a pass of
    /// the same model has read are skipped, so a stopped run picks up where it left off.
    public func readFaces(source: any AssetSource, query: PhotoQuery, embedding: FaceEmbedding) async throws(PoolError) -> PeopleSummary {
        let start = ContinuousClock.now
        let embedder = embedding.embedder
        var read = 0, faces = 0
        guard var scoped = Self.scope(query, to: source) else {
            return PeopleSummary(read: 0, faces: 0, unreadable: 0, seconds: 0, source: nil, grouping: nil)
        }
        if !scoped.kinds.contains(.screenshot) { scoped.excludeScreenshots = true }
        let scope = scoped
        let unreadable: Int
        do throws(IndexingError<PoolError>) { unreadable = try await runJob(
            // As reading text: iCloud fetches stop scaling at about 12 at once, and Vision takes its own turns.
            width: 32, batch: 32,
            page: { cursor throws(IndexError) in
                let rows = try store.pendingFaces(scope, source: embedder.source, revision: embedder.revision, after: cursor, limit: 256)
                return (rows.filter { scope.containsRegion($0.record) }.map { ($0.rowID, $0.record) }, rows.last?.rowID)
            },
            work: { (record: PhotoRecord) -> Result<[FoundFace], PoolError>? in
                guard let image = await source.jobImage(for: record, side: FaceReader.shortSide) else { return nil }
                return await FaceReader.faces(in: image, embedder: embedder).map { .success($0) }
            },
            save: { answers throws(IndexError) in
                try store.saveFaces(answers.map { ($0.rowID, $0.output) }, source: embedder.source, revision: embedder.revision)
                read += answers.count
                faces += answers.reduce(0) { $0 + $1.output.count }
                publish(.readingFaces(read: read, faces: faces))
            },
        ) } catch { throw PoolError(error) }
        return PeopleSummary(
            read: read, faces: faces, unreadable: unreadable, seconds: (ContinuousClock.now - start).seconds, source: embedder.source, grouping: nil)
    }
}

extension FaceReader {
    /// The same cap as reading text: Vision works on the caller's thread and waits on its own locks.
    private static let turns: WorkQueue<Void> = {
        let queue = WorkQueue<Void>()
        for _ in 0..<max(2, ProcessInfo.processInfo.activeProcessorCount - 4) { queue.push(()) }
        return queue
    }()

    /// The faces of at least `FaceReader`'s minimum face size, empty when there are none, nil when Vision failed.
    @concurrent
    static func faces(in image: CGImage, embedder: any FaceEmbedder) async -> [FoundFace]? {
        guard await turns.next() != nil else { return nil }
        defer { turns.push(()) }
        return read(image, embedder: embedder)
    }
}
