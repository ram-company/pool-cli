public import CoreGraphics
@_spi(PoolCLI) import PoolIndex
@_spi(PoolCLI) public import PoolIndexPipeline
@_spi(PoolCLI) import PoolModels

/// PoolKit's indexing pipeline with pool's own error: what the backend, the place names and a job's work throw.
package typealias Indexer = PoolIndexPipeline.Indexer<PoolError>

/// A provider's embedding model: every photo and every search text goes to it.
struct RemoteBackend: EmbeddingBackend {
    let model: SearchModel
    let embedder: RemoteEmbedder

    var imageSide: CGFloat { CGFloat(embedder.spec.imageSide) }

    func imageEncoders(count: Int) async throws(PoolError) -> [any ImageEncoding<PoolError>] {
        guard model.isInstalled else { throw .model(.notInstalled(model.id)) }
        // Requests in flight, not compute units: the provider's rate limit sets the pace.
        return (0..<4).map { _ in RemoteImageEncoder(embedder: embedder) }
    }

    func imageEncoder(_ units: ComputeUnits) async throws(PoolError) -> any ImageEncoding<PoolError> {
        throw .query(.invalidArgument("A remote model has no compute units to choose."))
    }

    func embed(text: String) async throws(PoolError) -> [Float] {
        guard model.isInstalled else { throw .model(.notInstalled(model.id)) }
        return try await embedder.embed(text: text)
    }
}

/// A backend whose model errors are reported as pool's own.
struct PoolErrorBackend<Base: EmbeddingBackend<ModelError>>: EmbeddingBackend {
    let base: Base

    var imageSide: CGFloat { base.imageSide }
    var encoderOrder: [ComputeUnits] { base.encoderOrder }

    func imageEncoders(count: Int) async throws(PoolError) -> [any ImageEncoding<PoolError>] {
        do throws(ModelError) { return try await base.imageEncoders(count: count).map(PoolErrorEncoder.init) } catch { throw PoolError(error) }
    }

    func imageEncoder(_ units: ComputeUnits) async throws(PoolError) -> any ImageEncoding<PoolError> {
        do throws(ModelError) { return PoolErrorEncoder(base: try await base.imageEncoder(units)) } catch { throw PoolError(error) }
    }

    func embed(text: String) async throws(PoolError) -> [Float] {
        do throws(ModelError) { return try await base.embed(text: text) } catch { throw PoolError(error) }
    }
}

struct PoolErrorEncoder: ImageEncoding {
    let base: any ImageEncoding<ModelError>

    var batchSize: Int { base.batchSize }

    func embed(_ images: [CGImage]) async throws(PoolError) -> [[Float]?] {
        do throws(ModelError) { return try await base.embed(images) } catch { throw PoolError(error) }
    }

    func settle() async { await base.settle() }
    func unload() async { await base.unload() }
}

package final class EmbeddingService: EmbeddingBackend {
    public let model: SearchModel
    private let backend: any EmbeddingBackend<PoolError>

    /// Opening never fails: commands that only read the index work while a model's files are missing.
    init(model: SearchModel, backend: any EmbeddingBackend<PoolError>) {
        self.model = model
        self.backend = backend
    }

    public var signature: String { model.signature }
    public var imageSide: CGFloat { backend.imageSide }
    public var encoderOrder: [ComputeUnits] { backend.encoderOrder }

    /// The first encoder takes the Neural Engine, a second the GPU (unless the model's install
    /// measured another order on this Mac), a third the CPU.
    package func imageEncoders(count: Int) async throws(PoolError) -> [any ImageEncoding<PoolError>] {
        try await backend.imageEncoders(count: count)
    }

    package func imageEncoder(_ units: ComputeUnits) async throws(PoolError) -> any ImageEncoding<PoolError> {
        try await backend.imageEncoder(units)
    }

    public func embed(text: String) async throws(PoolError) -> [Float] {
        try await backend.embed(text: text)
    }
}

extension IndexOptions {
    /// The options of the video pass that follows a pass over the stills with these, for the videos `scope` leaves in.
    /// `limit` counts the photos that pass embeds and `retryFailures` it has acted on, so neither goes along: the
    /// limit would leave videos in scope unsampled, and a second retry would forget the photos that just failed again.
    package func sampling(_ scope: PhotoQuery) -> IndexOptions {
        var options = self
        options.job = .videoFrames(scope)
        options.limit = nil
        options.retryFailures = false
        // iCloud serves whole video renditions, slower and larger than thumbnails.
        options.remoteWorkers = min(remoteWorkers, 24)
        return options
    }
}

// PoolSources keeps the same check for PoolKit; its package access does not reach pool.
extension Duration {
    /// A number of seconds from outside, such as a flag or an HTTP header, as a duration; nil when it is not
    /// a number, infinite, negative, or too long for a duration's whole seconds.
    public init?(seconds: Double) {
        guard seconds.isFinite, seconds >= 0, seconds < 0x1p63 else { return nil }
        self = .seconds(seconds)
    }

    public var seconds: Double {
        let (seconds, attoseconds) = components
        return Double(seconds) + Double(attoseconds) / 1e18
    }
}
