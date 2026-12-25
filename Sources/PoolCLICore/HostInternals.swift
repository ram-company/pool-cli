import Foundation
@_spi(PoolCLI) import PoolFaces
@_spi(PoolCLI) import PoolFaceGrouping
@_spi(PoolCLI) import PoolPhotoLibrary

/// What a host hands the core: the platform extras it has, which the core never names, and the
/// PoolKit config it starts from.
public struct HostInternals: Sendable {
    @_spi(PoolCLI) public let faces: FaceEmbedders
    let photoLibraryInternals: (any PhotoLibraryInternals)?
    /// Read for the command path's people store.
    package let config: PoolConfig
    /// Loads the open face model a pass falls back to: the first installed in the config's folder, in catalog order.
    public let openFaceModel: @Sendable () throws(FaceModelError) -> (any FaceEmbedder)?

    /// Either internal may be absent: the Photos source then reads through PhotoKit alone, and a face pass uses an open model.
    package init(
        photoLibrary: (any PhotoLibraryInternals)?, appleFaceEmbedder: @escaping @Sendable () -> (any FaceEmbedder)?, config: PoolConfig,
    ) {
        faces = FaceEmbedders(appleEmbedder: appleFaceEmbedder)
        let directory = config.directory
        openFaceModel = { () throws(FaceModelError) -> (any FaceEmbedder)? in try FaceModel.firstInstalled(in: directory) }
        photoLibraryInternals = photoLibrary
        self.config = config
    }

    /// The face models the settings file names, each a program of the person's.
    public func faceConnectors() throws(PoolError) -> [FaceConnector] {
        FaceConnector.configured(try PoolSettings.load(), dataDirectory: config.directory)
    }

    /// The grouper for the vectors of `source` at `revision`: a connector's own grouping when its program groups
    /// (the pass's program, or one started for this alone), else `FaceGrouping`, with the settings tuned for that
    /// model, and for a connector's faces without its quality gate. Chosen by the vectors grouped, never by the
    /// model a pass just read with. Nil for vectors another launch or revision of the program made: their groups
    /// stay as they are until the new launch's vectors take over, since no other grouping makes the same groups.
    public func grouper(for source: String, revision: String, pass: FacePass?) throws(PoolError) -> (any FaceGrouper)? {
        let session: ConnectorSession
        if let running = pass?.session, running.connector.id == source {
            session = running
        } else if let connector = try faceConnectors().first(where: { $0.id == source }) {
            // Let go with the grouper, which ends the program.
            session = try connector.start()
        } else {
            return PoolFaceGrouper.tuned(for: source)
        }
        guard session.reader.revision == revision else { return nil }
        return session.grouper ?? PoolFaceGrouper.tuned(for: source, gate: FaceConnector.gate)
    }

    /// The source id the vectors of the model `--face-model` names are stored under.
    public func faceSource(forModel id: String) -> String {
        let id = id.lowercased()
        return id == FaceEmbedders.apple ? FaceEmbedders.appleSourceID : id
    }

    /// What reads faces with the models installed: the plain pass when it has a model to pick, and each connector
    /// whose program says it is installed. With none, what installs one; a licence is the person's, so no `next`
    /// accepts it.
    public func readFacesNext(openModelInstalled: Bool, connectors: [(id: String, installed: Bool)]) -> [Next] {
        var next = [Next]()
        if faces.appleIsAvailable || openModelInstalled { next.append(Next("pool index --people", why: "Reads faces with the best model that is installed.")) }
        for connector in connectors where connector.installed {
            next.append(Next("pool index --people --face-model \(Argv.quoted(connector.id))", why: "Reads faces with the program the settings name \(connector.id)."))
        }
        guard next.isEmpty else { return next }
        for connector in connectors {
            next.append(Next("pool people models install \(Argv.quoted(connector.id))", why: "Has the program install its model; its licence is the person's to accept, so ask them first."))
        }
        return next + [Next("pool people models install sface", why: "Converts the small open face model on this Mac; takes minutes, so ask the person first.")]
    }

    public func photoLibrary(fetchesFromICloud: Bool = true) -> PhotoLibrarySource {
        PhotoLibrarySource(fetchesFromICloud: fetchesFromICloud, internals: photoLibraryInternals)
    }
}
