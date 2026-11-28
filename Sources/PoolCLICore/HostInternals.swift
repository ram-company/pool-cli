import Foundation

/// What a host hands the core: the platform extras it has, which the core never names, and the
/// PoolKit config it starts from.
public struct HostInternals: Sendable {
    public let faces: FaceEmbedders
    let photoLibraryInternals: (any PhotoLibraryInternals)?
    /// Read for two pieces only: the command path's people store and the open face model a pass falls back to.
    package let config: PoolConfig

    /// Either internal may be absent: the Photos source then reads through PhotoKit alone, and a face pass uses an open model.
    package init(photoLibrary: (any PhotoLibraryInternals)?, appleFaceEmbedder: @escaping @Sendable () -> (any FaceEmbedder)?, config: PoolConfig) {
        faces = FaceEmbedders(appleEmbedder: appleFaceEmbedder)
        photoLibraryInternals = photoLibrary
        self.config = config
    }

    public func photoLibrary(fetchesFromICloud: Bool = true) -> PhotoLibrarySource {
        PhotoLibrarySource(fetchesFromICloud: fetchesFromICloud, internals: photoLibraryInternals)
    }
}
