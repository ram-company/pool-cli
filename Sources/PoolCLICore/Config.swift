public import Foundation
@_spi(PoolCLI) internal import PoolSearchScan
@_spi(PoolCLI) import PoolModels
@_spi(PoolCLI) import PoolModelsCoreML
@_spi(PoolCLI) import PoolModelsSigLIP
@_spi(PoolCLI) import PoolCategoriesHead
@_spi(PoolCLI) import PoolIndexPipeline
@_spi(PoolCLI) import PoolIndexSQLite
@_spi(PoolCLI) import PoolIndex
@_spi(PoolCLI) import PoolPlaces
@_spi(PoolCLI) import PoolPlacesGeoNames
@_spi(PoolCLI) import PoolPeopleFile
@_spi(PoolCLI) import PoolSearch
@_spi(PoolCLI) import PoolPeople
@_spi(PoolCLI) import PoolTextVision
@_spi(PoolCLI) import PoolFaces

/// Where pool keeps what it makes and downloads: the index, models and place files. `POOL_DATA`
/// points at another folder (a bigger disk, a second setup, tests); `POOL_DATABASE` still names the
/// index file on its own.
public enum PoolData: Sendable {
    public static let directory: URL = {
        if let path = ProcessInfo.processInfo.environment["POOL_DATA"], !path.isEmpty {
            return URL(filePath: (path as NSString).expandingTildeInPath)
        }
        return URL.applicationSupportDirectory.appending(path: "Pool")
    }()

    /// What pool writes directly in the folder, from each writer's own constants and recognisers:
    /// `pool uninstall` removes these and nothing else, so code that writes a new one must add it here.
    public static func owned(_ name: String, _ url: URL) -> OwnedEntry? {
        if ([PhotoStore.fileName] + PhotoStore.companionSuffixes.map { PhotoStore.fileName + $0 }).contains(name) || JSONPeopleStore.writes(name) || Keys.owns(name, url) || ChangeLog.owns(name, url) || Telemetry.owns(name, url) || PhotoCategoryHead.owns(name, url) { return .file }
        return switch name {
        case SearchModel.folderName: .folder(SearchModel.owned)
        case FaceModel.folderName: .folder(FaceModel.owned)
        case Places.folderName: .folder(Places.owned)
        default: nil
        }
    }
}

extension SearchModel {
    /// The built-in model's folder and every folder an install made.
    static func owned(_ name: String, _ url: URL) -> OwnedEntry? {
        name == Models.directory.lastPathComponent || ModelFolder.isMadeByInstall(url) ? .tree : nil
    }

    static let root = root(in: PoolData.directory)
    public var directory: URL { directory(in: PoolData.directory) }
    public var isInstalled: Bool { isInstalled(in: PoolData.directory) }
    public static var added: [SearchModel] { added(in: PoolData.directory) }
    public static var all: [SearchModel] { all(in: PoolData.directory) }

    public static func named(_ id: String) throws(PoolError) -> SearchModel {
        do throws(ModelError) { return try named(id, in: PoolData.directory) } catch { throw PoolError(error) }
    }

    /// The model search and indexing use unless `--model` says otherwise: `search.model` in the
    /// config, SigLIP 2 until `pool models use`. A settings file that cannot be read, or that names
    /// a model that is gone, is an error: falling back would search with another model unnoticed.
    public static var active: SearchModel {
        get throws(PoolError) {
            guard let id = try PoolSettings.load().search?.model else { return siglip2 }
            return try named(id)
        }
    }

    public func makeActive() throws(PoolError) {
        try PoolSettings.change("search.model", to: id)
    }
}

extension Models {
    public static var directory: URL { directory(in: PoolData.directory) }
    public static var isInstalled: Bool { isInstalled(in: PoolData.directory) }

    public static func install(progress: @Sendable (Int64, Int64) -> Void = { _, _ in }) async throws(PoolError) {
        do throws(ModelError) { try await install(in: PoolData.directory, downloader: URLSessionDownloader(), progress: progress) } catch { throw PoolError(error) }
    }
}

extension EmbeddingService {
    /// Pool picks the backend that runs `model` here. Picking never fails: a model whose files are
    /// missing fails at its first embedding.
    public convenience init(model: SearchModel) {
        let backend: any EmbeddingBackend<PoolError>
        switch model.runtime {
        case .app:
            backend = PoolErrorBackend(base: SigLIPBackend(in: PoolData.directory))
        case .converted, .folder:
            backend = PoolErrorBackend(base: ConvertedBackend(loaded: Result { () throws(ModelError) in try ConvertedModel.installed(model) }))
        case .external:
            guard let spec = model.remote else { preconditionFailure("\(model.id) runs elsewhere, and pool knows only its remote models") }
            backend = RemoteBackend(model: model, embedder: RemoteEmbedder(spec: spec, destination: .installed(marker: model.directory.appending(path: ModelFolder.completeMark), model: model.id)))
        }
        self.init(model: model, backend: backend)
    }
}

extension ScreenshotLabeler {
    /// Reads the head from pool's data folder.
    public init?(model: SearchModel) {
        self.init(model: model, in: PoolData.directory)
    }

    /// `ready()`, its error reported as pool's.
    public func readyForPool() throws(PoolError) -> ScreenshotLabeler? {
        do throws(ModelError) { return try ready() } catch { throw PoolError(error) }
    }
}

/// The place names `pool places install` puts in the data folder.
struct InstalledPlaceLookup: PlaceLookupLoading {
    var isInstalled: Bool { Places.isInstalled }

    func lookup() throws(PoolError) -> any PlaceLookup {
        try Places.load()
    }
}

/// An index or lock call from the CLI, its error reported as pool's.
package func fromIndex<T>(_ body: () throws(PoolIndex.IndexError) -> T) throws(PoolError) -> T {
    do throws(PoolIndex.IndexError) { return try body() } catch { throw PoolError(error) }
}

package func fromIndex<T>(_ body: () async throws(PoolIndex.IndexError) -> T) async throws(PoolError) -> T {
    do throws(PoolIndex.IndexError) { return try await body() } catch { throw PoolError(error) }
}

/// An indexing pass or job from the CLI, its error reported as pool's.
package func fromIndexer<T>(_ body: () throws(IndexingError<PoolError>) -> T) throws(PoolError) -> T {
    do throws(IndexingError<PoolError>) { return try body() } catch { throw PoolError(error) }
}

package func fromIndexer<T>(_ body: () async throws(IndexingError<PoolError>) -> T) async throws(PoolError) -> T {
    do throws(IndexingError<PoolError>) { return try await body() } catch { throw PoolError(error) }
}

extension PhotoStore {
    /// `POOL_DATABASE` points at another index, for tests and separate libraries.
    public static var defaultURL: URL { location.url }

    /// The index in use, and the variable that put it there when one did.
    public static var location: (url: URL, variable: String?) {
        if let path = ProcessInfo.processInfo.environment["POOL_DATABASE"], !path.isEmpty {
            return (URL(filePath: (path as NSString).expandingTildeInPath), "POOL_DATABASE")
        }
        return (PoolData.directory.appending(path: fileName), nil)
    }

    /// The index with pool's own people file, place names and photo head.
    package convenience init(
        url: URL = PhotoStore.defaultURL, signature: String, people: any PeopleStore = JSONPeopleStore(), photoHead: PhotoCategoryHead? = .installed,
    ) throws(PoolIndex.IndexError) {
        try self.init(
            url: url, signature: signature, people: people, countries: Places.Countries(directory: Places.directory),
            categoryNames: photoHead?.albumCategories ?? [],
            creatorSource: PhotoLibrarySource.sourceID,
        )
    }

    public static func requireKnownVersion() throws(PoolIndex.IndexError) {
        try requireKnownVersion(at: defaultURL)
    }
}

extension Indexer {
    /// Reads text with Apple Vision and places photos with the installed place names.
    package convenience init(store: PhotoStore, embedding: EmbeddingService) {
        self.init(store: store, embedding: embedding, text: TextReader(), places: InstalledPlaceLookup())
    }
}

extension FaceModel {
    /// An install's folder, and an empty one: every session of a connector makes its folder, whether or not it ever
    /// puts anything there.
    static func owned(_ name: String, _ url: URL) -> OwnedEntry? {
        ModelFolder.isMadeByInstall(url, mark: completeMark) || isEmptyFolder(url) ? .tree : nil
    }

    private static func isEmptyFolder(_ url: URL) -> Bool {
        var status = stat()
        guard lstat(url.path, &status) == 0, status.st_mode & S_IFMT == S_IFDIR else { return false }
        return (try? FileManager.default.contentsOfDirectory(atPath: url.path))?.isEmpty == true
    }
}

extension Places {
    /// The archive's files, the install's mark, the country names, and the outline files by name.
    static func owned(_ name: String, _ url: URL) -> OwnedEntry? {
        if files.contains(name) || name.hasPrefix(markerPrefix) { return .file }
        guard name == PlaceOutlines.folderName else { return nil }
        return .folder { name, _ in PlaceOutlines.files.contains(name) ? .file : nil }
    }

    static let directory = PoolData.directory.appending(path: folderName)
    public static var isInstalled: Bool { isInstalled(in: directory) }

    /// `POOL_PLACES_URL` points at another copy of the archive: a file on this Mac is trusted as it
    /// is; one fetched over the network needs its hash in `POOL_PLACES_SHA256`.
    public static func install() async throws(PoolError) {
        let environment = ProcessInfo.processInfo.environment
        do throws(PlacesError) {
            try await install(in: directory, archive: environment["POOL_PLACES_URL"].flatMap(URL.init(string:)), sha256: environment["POOL_PLACES_SHA256"], downloader: URLSessionDownloader())
        } catch {
            throw PoolError(error)
        }
    }

    static func load() throws(PoolError) -> Gazetteer {
        do throws(PlacesError) { return try load(from: directory) } catch { throw PoolError(error) }
    }
}

extension PlaceOutlines {
    /// `POOL_PLACE_OUTLINES` for another folder, else the outlines among the place files. Nil when not installed.
    public static func load() -> PlaceOutlines? {
        let environment = ProcessInfo.processInfo.environment["POOL_PLACE_OUTLINES"].map { URL(filePath: ($0 as NSString).expandingTildeInPath) }
        return load(from: [environment, folder(inPlaces: Places.directory)].compactMap { $0 })
    }

    public static func apply(_ names: [String], to query: inout PhotoQuery, outlines: PlaceOutlines?) {
        apply(names, to: &query, outlines: outlines, places: Places.directory)
    }
}

extension JSONPeopleStore {
    public static var defaultURL: URL { fileURL(in: PoolData.directory) }

    public init() {
        self.init(url: Self.defaultURL)
    }
}

/// The store as search reads it, beside the people code, with the index's errors reported as pool's. It scans by row,
/// so a search asks no photo its id until it is among the best.
struct PoolErrorSearchIndex: SearchIndex, RowScanning {
    let store: PhotoStore

    func settled(_ query: PhotoQuery) throws(PoolError) -> PhotoQuery { try fromIndex { () throws(PoolIndex.IndexError) in try store.settled(query) } }
    func progress() throws(PoolError) -> IndexProgress { try fromIndex { () throws(PoolIndex.IndexError) in try store.progress() } }
    func vector(for id: String) throws(PoolError) -> [Float]? { try fromIndex { () throws(PoolIndex.IndexError) in try store.vector(for: id) } }
    func records(ids: [String]) throws(PoolError) -> [PhotoRecord] { try fromIndex { () throws(PoolIndex.IndexError) in try store.records(ids: ids) } }

    func wordRanks(for texts: [String], limit: Int) throws(PoolError) -> [String: Int] {
        try fromIndex { () throws(PoolIndex.IndexError) in try store.wordRanks(for: texts, limit: limit) }
    }

    func withWords(among ids: [String]) throws(PoolError) -> Set<String> { try fromIndex { () throws(PoolIndex.IndexError) in try store.withWords(among: ids) } }
    func holdsReadText() throws(PoolError) -> Bool { try fromIndex { () throws(PoolIndex.IndexError) in try store.holdsReadText() } }
    func categories(of ids: [String]) throws(PoolError) -> [String: String] { try fromIndex { () throws(PoolIndex.IndexError) in try store.categories(of: ids) } }

    func wordsFound(of texts: [String], in ids: [String]) throws(PoolError) -> [String: [String]] {
        try fromIndex { () throws(PoolIndex.IndexError) in try store.wordsFound(of: texts, in: ids) }
    }
    func text(of id: String) throws(PoolError) -> String? { try fromIndex { () throws(PoolIndex.IndexError) in try store.text(of: id) } }

    func scanningRows<Result>(_ query: PhotoQuery, _ body: (RowScan) throws -> Result) throws(PoolError) -> Result? {
        try fromIndex { () throws(PoolIndex.IndexError) in try store.scanningRows(query, body) }
    }

    func scanFrames(_ visit: (String, Double, UnsafeBufferPointer<Float16>) throws -> Void) throws(PoolError) {
        var thrown: (any Error)?
        do throws(PoolIndex.IndexError) {
            try store.scanFrames { id, time, vector in
                do { try visit(id, time, vector) } catch { thrown = error; throw error }
            }
        } catch { throw Self.reported(error, visitor: thrown) }
    }

    func scanVectors(_ query: PhotoQuery, _ visit: (_ id: String, _ location: Coordinate?, _ vector: UnsafeBufferPointer<Float16>) throws -> Void) throws(PoolError) {
        var thrown: (any Error)?
        do throws(PoolIndex.IndexError) {
            try store.scanVectors(query) { id, location, vector in
                do { try visit(id, location, vector) } catch { thrown = error; throw error }
            }
        } catch { throw Self.reported(error, visitor: thrown) }
    }

    func scan(_ query: PhotoQuery, withVectors: Bool, _ visit: (PhotoRecord, UnsafeBufferPointer<Float16>?) throws -> Void) throws(PoolError) {
        var thrown: (any Error)?
        do throws(PoolIndex.IndexError) {
            try store.scan(query, withVectors: withVectors) { record, vector in
                do { try visit(record, vector) } catch { thrown = error; throw error }
            }
        } catch { throw Self.reported(error, visitor: thrown) }
    }

    func scanOldestFirst(_ query: PhotoQuery, _ visit: (PhotoRecord, UnsafeBufferPointer<Float16>) throws -> Void) throws(PoolError) {
        var thrown: (any Error)?
        do throws(PoolIndex.IndexError) {
            try store.scanOldestFirst(query) { record, vector in
                do { try visit(record, vector) } catch { thrown = error; throw error }
            }
        } catch { throw Self.reported(error, visitor: thrown) }
    }

    /// A scan whose visitor threw reports the visitor's own error, not the store's storage error.
    private static func reported(_ error: PoolIndex.IndexError, visitor: (any Error)?) -> PoolError {
        visitor.map(PoolError.wrap) ?? PoolError(error)
    }

    func filterCoverage(for query: PhotoQuery) throws(PoolError) -> [FilterCoverage] {
        try fromIndex { () throws(PoolIndex.IndexError) in try store.filterCoverage(for: query) }
    }
}

/// PoolKit's search over `store`, resolving `--person` with the people code, with its errors as pool prints them.
public struct Search: Sendable {
    let base: PoolSearchScan.Search<PoolError>
    let store: PhotoStore

    /// An indexer counts when it holds the lock of the index in use (`POOL_DATABASE` or the data folder's).
    package init(store: PhotoStore, embedding: EmbeddingService) {
        self.store = store
        base = .init(index: PoolErrorSearchIndex(store: store), people: CurrentPeople(store: store), model: embedding.model, backend: embedding) {
            IndexLock.holder(for: PhotoStore.defaultURL) != nil
        }
    }

    public func results(for query: PhotoQuery) async throws(PoolError) -> SearchResults {
        do throws(PoolSearch.SearchError<PoolError>) { return try await base.results(for: query) } catch { throw PoolError(error) }
    }

    /// `query` as a plain `pool search` runs it: ranked by words too once the index holds read text.
    public func rankedByWordsWhenRead(_ query: PhotoQuery) throws(PoolError) -> PhotoQuery {
        do throws(PoolSearch.SearchError<PoolError>) { return try base.rankedByWordsWhenRead(query) } catch { throw PoolError(error) }
    }

    /// The page's results as printed, each with what the index holds to judge it: its category,
    /// traits, keywords, whether text was read in it, and the piece of that text the words of
    /// `--words` or `--hybrid` found. One indexed read per page, no model.
    public func rows(for results: SearchResults, query: PhotoQuery) throws(PoolError) -> [MatchRow] {
        let words = query.words.sorted() + (query.hybrid ? query.texts : [])
        let evidence = try fromIndex { () throws(PoolIndex.IndexError) in try store.evidence(ids: results.matches.map(\.photo.id), words: words) }
        return results.matches.map { MatchRow($0, evidence: evidence[$0.photo.id] ?? PhotoEvidence()) }
    }

    package static func normalized(_ vector: [Float]) -> [Float] {
        PoolSearchScan.Search<PoolError>.normalized(vector)
    }
}

/// PoolKit's area search over `store`, resolving `--person` with the people code.
public struct AreaSearch: Sendable {
    @_spi(PoolCLI) public typealias Options = AreaSearchOptions

    let base: PoolSearchScan.AreaSearch<PoolError>

    package init(store: PhotoStore, embedding: EmbeddingService) {
        base = .init(index: PoolErrorSearchIndex(store: store), people: CurrentPeople(store: store), backend: embedding)
    }

    @_spi(PoolCLI) public func results(_ collection: AreaCollection, options: Options = Options()) async throws(PoolError) -> [AreaResult] {
        try await base.results(collection, options: options)
    }
}

extension PhotoCategoryHead {
    /// The head in the data folder, or nil until an install has fetched it.
    public static var installed: PhotoCategoryHead? { installed(in: PoolData.directory) }
    public static var isInstalled: Bool { isInstalled(in: PoolData.directory) }

    public static func install() async throws(CategoryError) {
        try await install(in: PoolData.directory, downloader: URLSessionDownloader())
    }

    /// Only a file that reads as a head is pool's, whichever revision put it there.
    static func owns(_ name: String, _ file: URL) -> Bool {
        name == fileName && (try? Data(contentsOf: file)).flatMap { try? PhotoCategoryHead(json: $0) } != nil
    }
}

/// The person's choices, in one JSON file: `POOL_CONFIG`, else `$XDG_CONFIG_HOME/pool/config.json`,
/// else `~/.config/pool/config.json`. It never holds a secret (those stay in the keys file) and never
/// holds data (the index, models and place files stay in Application Support).
public struct PoolSettings: Codable, Sendable, Equatable {
    public struct Search: Codable, Sendable, Equatable {
        public var model: String?
        public var encoders: Int?
    }

    public struct Describe: Codable, Sendable, Equatable {
        public var describer: String?
    }

    /// A describer of the person's own: a vision model on one of the providers.
    public struct DescriberEntry: Codable, Sendable, Equatable {
        public var id: String
        public var provider: String
        public var model: String
        public var name: String?
    }

    public struct Verify: Codable, Sendable, Equatable {
        public var decider: String?
    }

    /// A face model of the person's own: a program pool runs and speaks `pool-faces/1` with (`.docs/people.md`).
    public struct FaceModelEntry: Codable, Sendable, Equatable {
        public var id: String
        /// An absolute path, never looked up on `PATH`, so what runs is the file the settings name.
        public var command: String
        public var arguments: [String]?

        public init(id: String, command: String, arguments: [String]? = nil) {
            self.id = id
            self.command = command
            self.arguments = arguments
        }

        private enum CodingKeys: String, CodingKey { case id, command, arguments }
        private struct AnyKey: CodingKey {
            var stringValue: String
            var intValue: Int? { nil }
            init(stringValue: String) { self.stringValue = stringValue }
            init?(intValue: Int) { nil }
        }

        /// A misspelt key would run the program some other way than the person meant, so it is refused.
        public init(from decoder: any Decoder) throws {
            let all = try decoder.container(keyedBy: AnyKey.self)
            if let unknown = all.allKeys.first(where: { CodingKeys(stringValue: $0.stringValue) == nil }) {
                throw DecodingError.dataCorruptedError(forKey: unknown, in: all, debugDescription: "a face model takes id, command and arguments only")
            }
            let container = try decoder.container(keyedBy: CodingKeys.self)
            id = try container.decode(String.self, forKey: .id)
            command = try container.decode(String.self, forKey: .command)
            arguments = try container.decodeIfPresent([String].self, forKey: .arguments)
        }
    }

    /// How the background service treats power: PoolKit's presets by name; unset is `pause-on-low-power`.
    public struct Service: Codable, Sendable, Equatable {
        public var power: String?

        public static let powerNames = ["pause-on-low-power", "only-while-charging", "always"]

        /// The PoolKit preset the setting names.
        public var policy: PowerPolicy {
            switch power {
            case "only-while-charging": .onlyWhileCharging
            case "always": .unrestricted
            default: .pauseOnLowPower
            }
        }
    }

    /// Whether the command-line tool records anonymous usage counts; unset means it does.
    public struct TelemetryChoice: Codable, Sendable, Equatable {
        public var enabled: Bool?
    }

    /// Changes to a built-in provider (a proxy's `baseURL`, an `accountID`), or a new one with a `kind`.
    public struct ProviderEntry: Codable, Sendable, Equatable {
        public var id: String
        public var kind: Provider.Kind?
        public var baseURL: URL?
        public var auth: Provider.Auth?
        public var accountID: String?
        public var environment: [String]?
    }

    public var version = 1
    public var search: Search?
    public var describe: Describe?
    public var verify: Verify?
    public var telemetry: TelemetryChoice?
    public var providers: [ProviderEntry]?
    public var deciders: [Decider]?
    public var describers: [DescriberEntry]?
    public var faceModels: [FaceModelEntry]?
    public var service: Service?

    public init() { }

    /// A file written by hand need not say its version.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decodeIfPresent(Int.self, forKey: .version) ?? 1
        search = try container.decodeIfPresent(Search.self, forKey: .search)
        describe = try container.decodeIfPresent(Describe.self, forKey: .describe)
        verify = try container.decodeIfPresent(Verify.self, forKey: .verify)
        telemetry = try container.decodeIfPresent(TelemetryChoice.self, forKey: .telemetry)
        providers = try container.decodeIfPresent([ProviderEntry].self, forKey: .providers)
        deciders = try container.decodeIfPresent([Decider].self, forKey: .deciders)
        describers = try container.decodeIfPresent([DescriberEntry].self, forKey: .describers)
        faceModels = try container.decodeIfPresent([FaceModelEntry].self, forKey: .faceModels)
        service = try container.decodeIfPresent(Service.self, forKey: .service)
        if let power = service?.power, !Service.powerNames.contains(power) {
            throw DecodingError.dataCorruptedError(forKey: .service, in: container, debugDescription: "service.power is \(Service.powerNames.joined(separator: ", ")).")
        }
    }

    public static var url: URL { location.url }

    /// The settings file, and the variable that named the file itself when one did. Under
    /// `XDG_CONFIG_HOME` the file still has pool's own name in pool's own folder.
    public static var location: (url: URL, variable: String?) {
        let environment = ProcessInfo.processInfo.environment
        if let path = environment["POOL_CONFIG"], !path.isEmpty { return (URL(filePath: (path as NSString).expandingTildeInPath), "POOL_CONFIG") }
        let base = environment["XDG_CONFIG_HOME"].flatMap { $0.isEmpty ? nil : URL(filePath: $0) }
            ?? URL.homeDirectory.appending(path: ".config")
        return (base.appending(path: "pool/config.json"), nil)
    }

    /// Whether `url` reads as pool's settings: a JSON object of only pool's keys that loads and checks.
    static func isPoolSettings(at url: URL) -> Bool {
        guard let data = try? Data(contentsOf: url),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], !object.isEmpty,
              object.keys.allSatisfy({ CodingKeys(stringValue: $0) != nil }) else { return false }
        return (try? load(from: url)) != nil
    }

    /// A missing or blank file is the defaults; one that cannot be read or parsed is an error and is
    /// never overwritten.
    public static func load() throws(PoolError) -> PoolSettings {
        try load(from: url) ?? PoolSettings()
    }

    /// Nil for a missing or blank file.
    static func load(from url: URL) throws(PoolError) -> PoolSettings? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw .config("\(url.path) could not be read: \(error.localizedDescription)")
        }
        guard !data.allSatisfy({ $0 == 0x20 || $0 == 0x0A || $0 == 0x09 || $0 == 0x0D }) else { return nil }
        do {
            let config = try JSONDecoder().decode(PoolSettings.self, from: data)
            try config.check(file: url)
            return config
        } catch let error as PoolError {
            throw error
        } catch let error as DecodingError {
            throw .config("\(url.path) is not valid: \(Self.reason(error))")
        } catch {
            throw .config("\(url.path) is not valid: \(error.localizedDescription)")
        }
    }

    /// Which entry is wrong, by its path in the file.
    private static func reason(_ error: DecodingError) -> String {
        func path(_ context: DecodingError.Context, _ key: (any CodingKey)? = nil) -> String {
            (context.codingPath + [key].compactMap { $0 }).map { $0.intValue.map { "[\($0)]" } ?? $0.stringValue }.joined(separator: ".")
        }
        switch error {
        case .keyNotFound(let key, let context): return "\(path(context, key)) is missing"
        case .typeMismatch(_, let context), .valueNotFound(_, let context): return "\(path(context)): \(context.debugDescription)"
        case .dataCorrupted(let context): return ([path(context)].filter { !$0.isEmpty } + [context.debugDescription]).joined(separator: ": ")
        @unknown default: return error.localizedDescription
        }
    }

    /// An id is a plain name: it is printed, and pasted into the commands `next` suggests.
    static func isPlainID(_ id: String, dots: Bool = false) -> Bool {
        let first = "abcdefghijklmnopqrstuvwxyz0123456789", rest = first + "_-" + (dots ? "." : "")
        guard let head = id.first, first.contains(head), id.count <= 64 else { return false }
        return id.dropFirst().allSatisfy { rest.contains($0) }
    }

    /// The key variables a provider of the file's own may not name: they hold another provider's key.
    static let reservedKeyVariables = Set(Provider.builtIn.flatMap(\.environment) + ["GOOGLE_API_KEY"])

    /// What a hand-written file can get wrong beyond its shape.
    private func check(file: URL) throws(PoolError) {
        if let encoders = search?.encoders, !(1...3).contains(encoders) {
            throw .config("\(file.path) is not valid: search.encoders is 1, 2 or 3.")
        }
        for entry in providers ?? [] {
            guard Self.isPlainID(entry.id) else { throw Self.badID("providers", entry.id, file) }
            let isBuiltIn = Provider.builtIn.contains { $0.id == entry.id }
            if !isBuiltIn, let taken = entry.environment?.first(where: Self.reservedKeyVariables.contains) {
                throw .config("\(file.path) is not valid: the provider \(entry.id) may not read \(taken), which holds a built-in provider's key; store its own with `pool keys set \(entry.id)`.")
            }
        }
        // A describer or decider of the file's own may stand in for a built-in one, and those have dots.
        for id in (describers ?? []).map(\.id) where !Self.isPlainID(id, dots: true) { throw Self.badID("describers", id, file) }
        for id in (deciders ?? []).map(\.id) where !Self.isPlainID(id, dots: true) { throw Self.badID("deciders", id, file) }
        var faceIDs = Set<String>()
        for entry in faceModels ?? [] {
            let id = Argv.quoted(Output.terminalSafe(entry.id))
            guard Self.isPlainID(entry.id) else { throw Self.badID("faceModels", entry.id, file) }
            guard !FaceEmbedders.builtInSources.contains(entry.id), entry.id != FaceEmbedders.apple else {
                throw .config("\(file.path) is not valid: the faceModels id \(id) is a face model pool has; give the program another id.")
            }
            guard faceIDs.insert(entry.id).inserted else { throw .config("\(file.path) is not valid: the faceModels id \(id) is used twice.") }
            guard entry.command.hasPrefix("/") else {
                throw .config("\(file.path) is not valid: the command of the face model \(id) must be an absolute path, such as /usr/local/bin/\(entry.id).")
            }
        }
    }

    private static func badID(_ list: String, _ id: String, _ file: URL) -> PoolError {
        .config("\(file.path) is not valid: the \(list) id \(Argv.quoted(Output.terminalSafe(id))) must be lowercase letters, digits, - or _, starting with a letter or digit, at most 64 long.")
    }

    public func save(to url: URL = url) throws(PoolError) {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        } catch {
            throw .io("Could not write \(url.path): \(error.localizedDescription)")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(self) else { throw .io("The settings could not be encoded.") }
        try PrivateFile.replace(url, with: data)
    }

    /// Sets one setting in the file at `url` and saves it, checked first. Turning usage counts off also forgets
    /// the install id and what waited, as `pool telemetry disable` does.
    @discardableResult
    public static func change(_ key: String, to value: String?, at url: URL = url, telemetry: Telemetry = Telemetry()) throws(PoolError) -> PoolSettings {
        var settings = try load(from: url) ?? PoolSettings()
        try settings.set(key, to: value)
        try settings.save(to: url)
        if key == "telemetry.enabled", settings.telemetry?.enabled == false { try telemetry.erase() }
        return settings
    }

    /// The plain settings, each with the value pool uses while the file leaves it out.
    public static let defaults: [(key: String, value: String)] = [
        ("search.model", SearchModel.siglip2.id), ("search.encoders", "3"), ("describe.describer", Describer.apple.id),
        ("verify.decider", Deciders.defaultID), ("telemetry.enabled", "true"), ("service.power", Service.powerNames[0]),
    ]

    /// One line of `pool config show`.
    public struct Shown: Sendable, Encodable, Equatable {
        public let key: String
        public let value: String
        /// `default` or `config`.
        public let origin: String
    }

    /// Every setting in effect and where it comes from: the plain ones, then what the file sets for each provider.
    public func shown() throws(PoolError) -> [Shown] {
        var all = [Shown]()
        for (key, fallback) in Self.defaults {
            let set = try value(for: key)
            all.append(Shown(key: key, value: set ?? fallback, origin: set == nil ? "default" : "config"))
        }
        for entry in providers ?? [] {
            for field in ["kind", "baseURL", "auth", "accountID"] {
                let key = "providers.\(entry.id).\(field)"
                if let value = try value(for: key) { all.append(Shown(key: key, value: value, origin: "config")) }
            }
        }
        return all
    }

    /// Every setting `pool config get` and `set` know, with its current value.
    public static let keys = defaults.map(\.key) + [
        "providers.<id>.baseURL", "providers.<id>.accountID", "providers.<id>.kind", "providers.<id>.auth",
    ]

    public func value(for key: String) throws(PoolError) -> String? {
        let parts = key.split(separator: ".").map(String.init)
        switch parts.count == 3 && parts[0] == "providers" ? "providers" : key {
        case "search.model": return search?.model
        case "search.encoders": return search?.encoders.map(String.init)
        case "describe.describer": return describe?.describer
        case "verify.decider": return verify?.decider
        case "telemetry.enabled": return telemetry?.enabled.map { $0 ? "true" : "false" }
        case "service.power": return service?.power
        case "providers":
            let entry = providers?.first { $0.id == parts[1] }
            switch parts[2] {
            case "baseURL": return entry?.baseURL?.absoluteString
            case "accountID": return entry?.accountID
            case "kind": return entry?.kind?.rawValue
            case "auth": return entry?.auth?.rawValue
            default: throw Self.unknown(key)
            }
        default: throw Self.unknown(key)
        }
    }

    /// Sets `key`, or clears it with nil. Values are checked here, so the file never holds one pool cannot use.
    public mutating func set(_ key: String, to value: String?) throws(PoolError) {
        let parts = key.split(separator: ".").map(String.init)
        switch parts.count == 3 && parts[0] == "providers" ? "providers" : key {
        case "search.model":
            // The built-in model installs itself on the next `pool index`; any other is used only once installed.
            if let value {
                let model = try SearchModel.named(value)
                guard model.isBuiltIn || model.isInstalled else { throw PoolError.model(.notInstalled(model.id)) }
            }
            search = Search(model: value, encoders: search?.encoders)
        case "search.encoders":
            let count = try value.map { text throws(PoolError) in
                guard let count = Int(text), (1...3).contains(count) else { throw PoolError.config("search.encoders is 1, 2 or 3.") }
                return count
            }
            search = Search(model: search?.model, encoders: count)
        case "describe.describer":
            if let value { _ = try Describer.named(value, config: self) }
            describe = Describe(describer: value)
        case "verify.decider":
            if let value { _ = try Deciders.named(value, config: self) }
            verify = Verify(decider: value)
        case "telemetry.enabled":
            guard value == nil || value == "true" || value == "false" else { throw PoolError.config("telemetry.enabled is true or false.") }
            telemetry = value.map { TelemetryChoice(enabled: $0 == "true") }
        case "service.power":
            guard value.map(Service.powerNames.contains) ?? true else {
                throw PoolError.config("service.power is \(Service.powerNames.joined(separator: ", ")).")
            }
            service = value.map { Service(power: $0) }
        case "providers":
            guard Self.isPlainID(parts[1]) else {
                throw .config("A provider's id is lowercase letters, digits, - or _, starting with a letter or digit, at most 64 long.")
            }
            var entries = providers ?? []
            var entry = entries.first { $0.id == parts[1] } ?? ProviderEntry(id: parts[1])
            switch parts[2] {
            case "baseURL":
                if let url = value.flatMap(URL.init(string:)), let host = url.host() {
                    let local = ["localhost", "127.0.0.1", "::1"].contains(host)
                    guard url.scheme == "https" || (url.scheme == "http" && local) else {
                        throw .config("providers.\(parts[1]).baseURL must be https; plain http is only for a server on this Mac.")
                    }
                } else if value != nil {
                    throw .config("providers.\(parts[1]).baseURL must be an https URL.")
                }
                entry.baseURL = value.flatMap(URL.init(string:))
            case "accountID": entry.accountID = value
            case "kind":
                guard value == nil || value.flatMap(Provider.Kind.init(rawValue:)) != nil else {
                    throw .config("kind is one of \(Provider.Kind.allCases.map(\.rawValue).joined(separator: ", ")).")
                }
                entry.kind = value.flatMap(Provider.Kind.init(rawValue:))
            case "auth":
                guard value == nil || value.flatMap(Provider.Auth.init(rawValue:)) != nil else {
                    throw .config("auth is one of \(Provider.Auth.allCases.map(\.rawValue).joined(separator: ", ")).")
                }
                entry.auth = value.flatMap(Provider.Auth.init(rawValue:))
            default: throw Self.unknown(key)
            }
            entries.removeAll { $0.id == entry.id }
            if entry != ProviderEntry(id: entry.id) { entries.append(entry) }
            providers = entries.isEmpty ? nil : entries.sorted { $0.id < $1.id }
        default: throw Self.unknown(key)
        }
    }

    private static func unknown(_ key: String) -> PoolError {
        .config("There is no setting called \(key). Settings: \(keys.joined(separator: ", ")).")
    }
}
