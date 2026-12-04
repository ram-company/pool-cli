public import Foundation
internal import SearchEngineKit
internal import Synchronization
internal import Tokenizers
@_spi(PoolCLI) import PoolModels
@_spi(PoolCLI) import PoolModelsCoreML
@_spi(PoolCLI) import PoolIndexSQLite

/// Pool's remote models, which upload every photo and every search text to a provider, and the
/// models found among the files in the data folder.
extension SearchModel {
    static let remoteCatalog: [(model: SearchModel, remote: RemoteModel)] = [
        remote(
            id: "gemini-embedding-2", name: "Gemini Embedding 2 (Google, remote)",
            summary: "Google's multimodal embeddings: uploads every photo; search needs the network.",
            license: "Gemini API terms; paid-tier data is not used for training",
            licenseURL: URL(string: "https://ai.google.dev/gemini-api/terms"),
            source: URL(string: "https://ai.google.dev/gemini-api/docs/embeddings"),
            RemoteModel(
                api: .gemini, provider: "gemini", model: "gemini-embedding-2", dimension: 768,
                imageSide: 768, batchSize: 16, dollarsPerImage: 0.00012,
            ),
        ),
        remote(
            id: "voyage-multimodal-3.5", name: "Voyage multimodal 3.5 (Voyage AI, remote)",
            summary: "Multimodal embeddings with a large free allowance: uploads every photo; search needs the network.",
            license: "Voyage AI terms of service", licenseURL: URL(string: "https://www.voyageai.com/terms-of-service"),
            source: URL(string: "https://docs.voyageai.com/docs/multimodal-embeddings"),
            RemoteModel(
                api: .voyage, provider: "voyage", model: "voyage-multimodal-3.5", dimension: 1024,
                imageSide: 768, batchSize: 32, dollarsPerImage: 0.00045,
            ),
        ),
    ]

    private static func remote(
        id: String, name: String, summary: String, license: String, licenseURL: URL?, source: URL?, _ remote: RemoteModel, revision: Int = 1,
    ) -> (model: SearchModel, remote: RemoteModel) {
        let runtime = Runtime.external(signature: "\(id)|remote|\(remote.dimension)|r\(revision)")
        return (SearchModel(id: id, name: name, summary: summary, license: license, licenseURL: licenseURL, source: source, runtime: runtime, revision: revision), remote)
    }

    /// Pool's own models: the catalog, then the remote ones.
    static let own = catalog + remoteCatalog.map(\.model)

    public var remote: RemoteModel? {
        guard case .external = runtime else { return nil }
        return Self.remoteCatalog.first { $0.model == self }?.remote
    }

    /// Models added from a folder, read from the manifests among the models in the data folder `data`.
    public static func added(in data: URL) -> [SearchModel] {
        ConvertedModel.models(in: data).filter { model in !own.contains { $0.id == model.id } }.map(\.printable)
    }

    public static func all(in data: URL) -> [SearchModel] { own + added(in: data) }

    public static func named(_ id: String, in data: URL) throws(ModelError) -> SearchModel {
        // Pool's own models first: only an id they do not have reads the models folder.
        guard let model = own.first(where: { $0.id == id.lowercased() }) ?? added(in: data).first(where: { $0.id == id.lowercased() }) else {
            throw .unknown(id)
        }
        return model
    }

    /// The model's files among the models in the data folder `data`.
    public func directory(in data: URL) -> URL { isBuiltIn ? Models.directory(in: data) : Self.root(in: data).appending(path: id) }

    public func isInstalled(in data: URL) -> Bool {
        isBuiltIn ? Models.isInstalled(in: data) : FileManager.default.fileExists(atPath: directory(in: data).appending(path: ModelFolder.completeMark).path)
    }

    /// Runs this model's converter with `uv` (it fetches its own Python and packages), then compiles
    /// the Core ML models. `progress` gets the converter's step lines.
    ///
    /// A remote model installs only with `uploadingTo`: the provider the person agreed to send photos
    /// to, resolved once by the caller, so the key check, the trial request and the record all name it.
    public func install(
        converter script: URL?,
        uploadingTo provider: Provider? = nil,
        freshQuery: @Sendable (ComputeUnits, URL) async throws(PoolError) -> Double,
        progress: @escaping @Sendable (String) -> Void,
    ) async throws(PoolError) {
        switch runtime {
        case .app: return try await Models.install()
        case .external:
            guard let model = remote, let provider, provider.id == model.provider else { throw .model(.uploadNotAccepted(id, host: nil)) }
            return try await installRemote(model, at: provider, progress: progress)
        case .folder: return
        case .converted: break
        }
        guard let script else { throw .io("The converter \(converter ?? "") is missing from this install.") }
        guard let uv = Self.uv() else { throw .model(.converterMissing) }
        try await Self.place(id: id, freshQuery: freshQuery, progress: progress) { partial throws(PoolError) in
            try await Self.run(uv, ["run", "--quiet", "--script", script.path, "--model", id, "--out", partial.path], progress: progress)
        }
    }

    /// Adds a model from a folder in the layout the converters write: `pool-model.json`, `image` and
    /// `text` as `.mlpackage` or `.mlmodelc`, and the tokenizer files the manifest names. The folder
    /// is copied; `id` renames it. It is checked against `parity.json` when the folder has one. An id
    /// already installed is refused unless `replace`: its vectors in the index at `index` belong to the
    /// old files, so they are dropped with the swap.
    @_spi(PoolCLI) public static func add(
        folder: URL, id: String?, replace: Bool = false, index: URL = PhotoStore.defaultURL,
        freshQuery: @Sendable (ComputeUnits, URL) async throws(PoolError) -> Double,
        progress: @escaping @Sendable (String) -> Void,
    ) async throws(PoolError) -> SearchModel {
        let addition: ConvertedModel.Addition
        do throws(ModelError) { addition = try ConvertedModel.Addition(folder: folder, id: id) } catch { throw PoolError(error) }
        // `<id>.partial-<attempt>` is where an install stages its files.
        guard addition.id.wholeMatch(of: /[a-z0-9][a-z0-9._-]{0,63}/) != nil, !addition.id.contains(".partial") else {
            throw .query(.invalidArgument("A model id is lowercase letters, digits, dots and dashes, without .partial: \(addition.id)"))
        }
        guard !own.contains(where: { $0.id == addition.id }) else {
            throw .query(.invalidArgument("\(addition.id) is one of pool's own models; pass --id to name yours."))
        }
        guard replace || !FileManager.default.fileExists(atPath: root.appending(path: addition.id).path) else {
            throw .query(.invalidArgument("\(addition.id) is already installed; pass --replace to swap its files and index again, or --id to add this one under another name."))
        }
        let dropped = replace ? addition.replacedSignatures(in: PoolData.directory) : []
        try await place(id: addition.id, droppingVectorsOf: dropped, index: index, freshQuery: freshQuery, progress: progress) { partial throws(PoolError) in
            do throws(ModelError) { try addition.copy(to: partial) } catch { throw PoolError(error) }
        }
        return addition.model.printable
    }

    /// Fills a folder of this attempt's own with `fill`, compiles and checks it, measures this Mac's
    /// engines, and only then moves it into place.
    private static func place(
        id: String, droppingVectorsOf signatures: [String] = [], index: URL = PhotoStore.defaultURL,
        freshQuery: @Sendable (ComputeUnits, URL) async throws(PoolError) -> Double,
        progress: @escaping @Sendable (String) -> Void,
        fill: (URL) async throws(PoolError) -> Void,
    ) async throws(PoolError) {
        let fileManager = FileManager.default
        let partial = ModelFolder.attempt(for: id, in: root)
        // A failed or cancelled install leaves nothing half-made behind; a published one is already moved.
        defer { try? fileManager.removeItem(at: partial) }
        do {
            try fileManager.createDirectory(at: partial, withIntermediateDirectories: true)
        } catch {
            throw .io(error.localizedDescription)
        }
        try await fill(partial)
        do throws(ModelError) {
            try await ConvertedModel.prepare(partial, tokenizers: PoolTokenizers(), progress: progress)
        } catch {
            throw PoolError(error)
        }
        _ = try await ConvertedModel.atFolder(partial).calibrate(
            device: Benchmark.device, freshQuery: { units throws(PoolError) in try await freshQuery(units, partial) }, progress: progress, failure: PoolError.init)
        try await publish(partial, as: id, droppingVectorsOf: signatures, index: index) { pid in
            progress("waiting for the indexer (pid \(pid)) to finish its pass")
        }
    }

    /// Swaps a built install in for `id`, after dropping `signatures`' vectors from the index at `index`:
    /// a swap that then fails leaves the model only not indexed yet, whereas old vectors under new
    /// files would rank photos by what those files did not make. The store needs no model's files.
    static func publish(
        _ partial: URL, as id: String, droppingVectorsOf signatures: [String], index: URL, onWait: (Int32) -> Void = { _ in },
    ) async throws(PoolError) {
        // A pass running between the delete and the swap would write the old files' vectors back.
        let lock = signatures.isEmpty ? nil : try await fromIndex { () async throws(PoolIndex.IndexError) in try await IndexLock.acquire(for: index, waiting: true, onWait: onWait) }
        if let first = signatures.first {
            let store = try fromIndex { () throws(PoolIndex.IndexError) in try PhotoStore(url: index, signature: first) }
            try fromIndex { () throws(PoolIndex.IndexError) in try store.deleteVectors(signatures: signatures) }
        }
        do {
            try ModelFolder.publish(partial, to: root.appending(path: id))
        } catch {
            throw .io(error.localizedDescription)
        }
        withExtendedLifetime(lock) { }
    }

    /// A remote model installs as a check that its key works, recorded with the provider's host so
    /// search and indexing know the person chose to upload there. The settings may change while the
    /// check is in flight; what is recorded is the provider that answered it.
    private func installRemote(_ model: RemoteModel, at provider: Provider, progress: @Sendable (String) -> Void) async throws(PoolError) {
        progress("checking the \(model.provider) key with one text embedding")
        let vector = try await RemoteEmbedder(spec: model, destination: .agreeing(provider)).embed(text: "a photo")
        guard vector.count == model.dimension else {
            throw .model(.remoteFailed("expected \(model.dimension) dimensions, got \(vector.count)"))
        }
        let agreed = UploadConsent(provider)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try JSONEncoder().encode(agreed).write(to: directory.appending(path: ModelFolder.completeMark), options: .atomic)
        } catch {
            throw .io(error.localizedDescription)
        }
    }

    /// Re-runs the install's check of tokenizer and preprocessing against the original model.
    package func selfCheck() async throws(PoolError) -> ConvertedModel.SelfCheck {
        guard runsFromFiles else { throw .query(.invalidArgument("Only models converted on this Mac have a check.")) }
        do throws(ModelError) { return try await ConvertedModel.installed(self).selfCheck() } catch { throw PoolError(error) }
    }

    /// Measures this Mac's engines for the model again, for example after a macOS update.
    package func calibrate(
        freshQuery: @Sendable (ComputeUnits) async throws(PoolError) -> Double, progress: @Sendable (String) -> Void,
    ) async throws(PoolError) -> ConvertedModel.Engines {
        guard runsFromFiles else { throw .query(.invalidArgument("Only models converted on this Mac are calibrated.")) }
        let model: ConvertedModel
        do throws(ModelError) { model = try ConvertedModel.installed(self) } catch { throw PoolError(error) }
        return try await model.calibrate(device: Benchmark.device, freshQuery: freshQuery, progress: progress, failure: PoolError.init)
    }

    /// Seconds to load this model's text side on `units` and answer one query, measured from inside
    /// a process that has done nothing else.
    public func timeTextQuery(on units: ComputeUnits) async throws(PoolError) -> Double {
        do throws(ModelError) { return try await ConvertedModel.installed(self).timeTextQuery(on: units) } catch { throw PoolError(error) }
    }

    /// The same for an install still in progress in `folder`, which no id names yet.
    public static func timeTextQuery(on units: ComputeUnits, folder: URL) async throws(PoolError) -> Double {
        let model = try ConvertedModel.atFolder(folder)
        do throws(ModelError) { return try await model.timeTextQuery(on: units) } catch { throw PoolError(error) }
    }

    /// Deletes the model's vectors in the index at `index`, then its files: files left behind by a
    /// failed delete are a model not indexed yet, vectors left behind would outlive their files.
    /// Waits out a running index pass, which would otherwise write vectors back between the two.
    @_spi(PoolCLI) public func uninstall(index: URL = PhotoStore.defaultURL, onWait: (Int32) -> Void = { _ in }) async throws(PoolError) {
        guard !isBuiltIn else { throw .query(.invalidArgument("The default model can't be removed.")) }
        let lock = try await fromIndex { () async throws(PoolIndex.IndexError) in try await IndexLock.acquire(for: index, waiting: true, onWait: onWait) }
        let store = try fromIndex { () throws(PoolIndex.IndexError) in try PhotoStore(url: index, signature: signature) }
        try fromIndex { () throws(PoolIndex.IndexError) in try store.deleteVectors(signatures: [signature]) }
        do {
            if FileManager.default.fileExists(atPath: directory.path) { try FileManager.default.removeItem(at: directory) }
        } catch {
            throw .io(error.localizedDescription)
        }
        withExtendedLifetime(lock) { }
    }

    static func uv() -> URL? {
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        let candidates = path.split(separator: ":").map { "\($0)/uv" } + ["/opt/homebrew/bin/uv", "/usr/local/bin/uv", "\(NSHomeDirectory())/.local/bin/uv"]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }.map { URL(filePath: $0) }
    }

    static func run(_ executable: URL, _ arguments: [String], progress: @escaping @Sendable (String) -> Void) async throws(PoolError) {
        let lastLine = Mutex<String?>(nil)
        let result = try await Subprocess.run(executable, arguments) { line in
            lastLine.withLock { $0 = line }
            progress(line)
        }
        guard result.status == 0 else {
            throw .model(.conversionFailed(lastLine.withLock { $0 } ?? "the converter exited with status \(result.status)"))
        }
    }
}

/// Encoded as before the model left the CLI: a remote model's runtime is written out in full.
extension SearchModel: @retroactive Encodable {
    private enum CodingKeys: String, CodingKey { case id, name, summary, license, licenseURL, source, runtime, revision }

    private enum EncodedRuntime: Encodable {
        case app
        case converted(String)
        case folder
        case remote(RemoteModel)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(summary, forKey: .summary)
        try container.encode(license, forKey: .license)
        try container.encodeIfPresent(licenseURL, forKey: .licenseURL)
        try container.encodeIfPresent(source, forKey: .source)
        let runtime: EncodedRuntime
        switch self.runtime {
        case .app: runtime = .app
        case .converted(let script): runtime = .converted(script)
        case .folder: runtime = .folder
        case .external(let signature):
            guard let remote else {
                throw EncodingError.invalidValue(signature, .init(codingPath: encoder.codingPath, debugDescription: "No remote model is signed \(signature)."))
            }
            runtime = .remote(remote)
        }
        try container.encode(runtime, forKey: .runtime)
        try container.encode(revision, forKey: .revision)
    }
}

extension SearchModel {
    /// A model a folder describes, with what its manifest says made safe to print.
    fileprivate var printable: SearchModel {
        SearchModel(
            id: id, name: Output.terminalSafe(name), summary: Output.terminalSafe(summary), license: Output.terminalSafe(license),
            licenseURL: licenseURL, source: source, runtime: runtime, revision: revision,
        )
    }
}

extension ConvertedModel {
    /// The files of `model`, one of the models converted or added on this Mac.
    static func installed(_ model: SearchModel) throws(ModelError) -> ConvertedModel {
        guard model.isInstalled else { throw .notInstalled(model.id) }
        return try ConvertedModel(folder: model.directory, tokenizers: PoolTokenizers())
    }

    static func atFolder(_ folder: URL) throws(PoolError) -> ConvertedModel {
        do throws(ModelError) { return try ConvertedModel(folder: folder, tokenizers: PoolTokenizers()) } catch { throw PoolError(error) }
    }
}

/// The tokenizers a converted model may bring that PoolKit does not read: SentencePiece through the
/// engine, and anything else through swift-transformers.
struct PoolTokenizers: TokenizerLoading {
    private struct Pieces: TextTokenizer {
        let processor: SentencePieceProcessor
        func encode(_ text: String) throws -> [Int] { try processor.encode(text) }
    }

    private struct Transformers: TextTokenizer {
        let tokenizer: any Tokenizer
        func encode(_ text: String) throws -> [Int] { tokenizer.encode(text: text) }
    }

    func sentencePiece(at file: URL) throws -> any TextTokenizer {
        Pieces(processor: try SentencePieceProcessor(modelPath: file.path))
    }

    func tokenizer(in folder: URL) async throws -> any TextTokenizer {
        Transformers(tokenizer: try await AutoTokenizer.from(modelFolder: folder, strict: false))
    }
}
