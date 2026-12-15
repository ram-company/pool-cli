import CoreGraphics
import Foundation
@_spi(PoolCLI) @testable import PoolCLICore
import Testing
@_spi(PoolCLI) import PoolIndexSQLite

@Suite(.hermetic) struct HTTPTests {
    @Test func aRateLimitIsRetriedAfterTheTimeTheProviderAsks() async throws {
        HTTPStub.answer(host: "retry.http.test") { index, _ in
            index == 0 ? .init(status: 429, headers: ["Retry-After": "0"], ["error": "slow down"]) : .init(["ok": true])
        }
        let answer = try await HTTP.post(URL(string: "https://retry.http.test/v1")!, headers: [:], json: [:])
        #expect(answer["ok"] as? Bool == true)
        #expect(HTTPStub.bodies(host: "retry.http.test").count == 2)
    }

    // Gemini answers a bad key with 400 and a reason, which must not read as one refused photo.
    @Test(arguments: [(400, "no", "model.remote_rejected"), (401, "no", "model.key_rejected"), (400, "API_KEY_INVALID", "model.key_rejected")])
    func aRefusalIsFinalAndSaysWhoseFaultItIs(status: Int, reason: String, code: String) async throws {
        let host = "refused-\(status)-\(reason.count).http.test"
        HTTPStub.answer(host: host) { _, _ in .init(status: status, ["error": reason]) }
        let error = await #expect(throws: PoolError.self) {
            try await HTTP.post(URL(string: "https://\(host)/v1")!, headers: [:], json: [:])
        }
        #expect(error?.code == code)
        #expect(HTTPStub.bodies(host: host).count == 1)
    }
}

extension HTTPTests {
    @Test func aServerThatKeepsFailingIsAskedFiveTimesAndIsSafeToRetry() async throws {
        HTTPStub.answer(host: "down.http.test") { _, _ in .init(status: 503, headers: ["Retry-After": "0"], ["error": "down"]) }
        let error = await #expect(throws: PoolError.self) {
            try await HTTP.post(URL(string: "https://down.http.test/v1")!, headers: [:], json: [:])
        }
        #expect(error?.code == "model.remote_failed")
        #expect(error?.isRetrySafe == true)
        #expect(HTTPStub.bodies(host: "down.http.test").count == 5)
    }

    /// Nothing listens (an Ollama that is not running): asking again in 15 s would find the same, so the fix is said now.
    @Test func aHostThatRefusesTheConnectionFailsAtOnce() async throws {
        HTTPStub.answer(host: "refusing.http.test") { _, _ in .init(failing: .cannotConnectToHost) }
        let error = await #expect(throws: PoolError.self) {
            try await HTTP.post(URL(string: "https://refusing.http.test/v1")!, headers: [:], json: [:])
        }
        #expect(error?.code == "model.remote_failed")
        #expect(HTTPStub.bodies(host: "refusing.http.test").count == 1)
    }

    @Test func aDroppedConnectionIsAskedAgain() async throws {
        HTTPStub.answer(host: "dropped.http.test") { index, _ in index == 0 ? .init(failing: .networkConnectionLost) : .init(["ok": true]) }
        let answer = try await HTTP.post(URL(string: "https://dropped.http.test/v1")!, headers: [:], json: [:])
        #expect(answer["ok"] as? Bool == true)
        #expect(HTTPStub.bodies(host: "dropped.http.test").count == 2)
    }
}

@Suite(.hermetic) struct UploadConsentTests {
    private func marker(_ contents: Data?) throws -> URL {
        let url = temporaryURL("consent")
        try contents?.write(to: url)
        return url
    }

    @Test func anInstallWithNoRecordAgreedToTheProvidersOwnAddressOnly() throws {
        var config = PoolSettings()
        let empty = try marker(Data())
        try UploadConsent.require(at: empty, for: try Provider.named("gemini", config: config), model: "gemini-embedding-2")

        try config.set("providers.gemini.baseURL", to: "https://elsewhere.example.com/v1beta")
        let moved = try Provider.named("gemini", config: config)
        let error = #expect(throws: PoolError.self) { try UploadConsent.require(at: empty, for: moved, model: "gemini-embedding-2") }
        #expect(error == .model(.uploadNotAccepted("gemini-embedding-2", host: "elsewhere.example.com")))
        #expect(error?.message.contains("elsewhere.example.com") == true)
    }

    @Test func theRecordedHostAndAuthAreWhatWasAgreedTo() throws {
        var config = PoolSettings()
        try config.set("providers.gemini.baseURL", to: "https://proxy.example.com/v1beta")
        let proxy = try Provider.named("gemini", config: config)
        let recorded = try marker(try JSONEncoder().encode(UploadConsent(proxy)))
        try UploadConsent.require(at: recorded, for: proxy, model: "m")

        #expect(throws: PoolError.self) { try UploadConsent.require(at: recorded, for: try Provider.named("gemini", config: PoolSettings()), model: "m") }
        try config.set("providers.gemini.auth", to: "none")
        #expect(throws: PoolError.self) { try UploadConsent.require(at: recorded, for: try Provider.named("gemini", config: config), model: "m") }
    }

    @Test func aMarkerThatIsGoneOrNotARecordIsNoAgreement() throws {
        let gemini = try Provider.named("gemini", config: PoolSettings())
        let refused = PoolError.model(.uploadNotAccepted("m", host: gemini.baseURL.host()))
        // Removed with the model while a pass was running.
        #expect(throws: refused) { try UploadConsent.require(at: try marker(nil), for: gemini, model: "m") }
        // Cut short, or something else's file.
        let record = try JSONEncoder().encode(UploadConsent(gemini))
        for contents in [Data(record.dropLast(4)), Data("{}".utf8), Data(" ".utf8)] {
            #expect(throws: refused) { try UploadConsent.require(at: try marker(contents), for: gemini, model: "m") }
        }
        // A folder where the marker should be cannot be read.
        let folder = temporaryURL("consent-folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        #expect(throws: refused) { try UploadConsent.require(at: folder, for: gemini, model: "m") }
    }
}

/// Gemini's host is fixed for the built-in provider, so these share it one at a time.
@Suite(.serialized, .hermetic) struct RemoteEmbeddingTests {
    static let host = "generativelanguage.googleapis.com"
    let embedder: RemoteEmbedder

    init() throws {
        embedder = RemoteEmbedder(
            spec: try #require(SearchModel.named("gemini-embedding-2").remote), destination: .agreeing(try Provider.named("gemini", config: PoolSettings())))
    }

    @Test func anInstallAsksAndRecordsOnlyTheProviderThePersonAgreedTo() async throws {
        let model = try SearchModel.named("gemini-embedding-2")
        let marker = model.directory.appending(path: ".complete")
        defer { try? FileManager.default.removeItem(at: marker) }
        func install(uploadingTo provider: Provider?) async throws {
            try await model.install(converter: nil, uploadingTo: provider, freshQuery: { _, _ in 0 }, progress: { _ in })
        }
        // Without the provider agreed to, nothing is asked and nothing recorded.
        let refused = await #expect(throws: PoolError.self) { try await install(uploadingTo: nil) }
        #expect(refused?.code == "model.upload_not_accepted")
        #expect(!model.isInstalled)

        // The settings still name Gemini's own address; the person agreed to a server of their own.
        var agreed = try Provider.named("gemini", config: PoolSettings())
        agreed.baseURL = try #require(URL(string: "https://install.http.test/v1beta"))
        agreed.auth = .none
        let dimension = try #require(model.remote).dimension
        HTTPStub.answer(host: "install.http.test") { _, _ in .init(["embedding": ["values": [Double](repeating: 0.5, count: dimension)]]) }
        HTTPStub.answer(host: Self.host) { _, _ in .init(status: 500, ["error": "the trial request went to the settings' provider"]) }
        try await install(uploadingTo: agreed)

        #expect(HTTPStub.bodies(host: "install.http.test").count == 1)
        #expect(HTTPStub.bodies(host: Self.host).isEmpty)
        try UploadConsent.require(at: marker, for: agreed, model: model.id)
        #expect(throws: PoolError.self) { try UploadConsent.require(at: marker, for: try Provider.named("gemini", config: PoolSettings()), model: model.id) }
    }

    /// A batch request answers `[3, 4]` per image unless `refuses` says otherwise; a query answers `[1, 0]`.
    private func answer(refuses: @escaping @Sendable (_ index: Int, _ batchSize: Int) -> Bool = { _, _ in false }) {
        HTTPStub.answer(host: Self.host) { index, body in
            guard let requests = body["requests"] as? [Any] else { return .init(["embedding": ["values": [1.0, 0.0]]]) }
            if refuses(index, requests.count) { return .init(status: 400, ["error": ["message": "Unable to process input image."]]) }
            return .init(["embeddings": requests.map { _ in ["values": [3.0, 4.0]] }])
        }
    }

    @Test func geminiGetsQueriesAsSearchTasksAndImagesInOneBatchAsUnitVectors() async throws {
        answer()
        #expect(try await embedder.embed(text: "a dog") == [1, 0])
        let image = try blankImage()
        let vectors = try await embedder.embed(images: [image, image])
        #expect(vectors.map { $0 ?? [] } == [[0.6, 0.8], [0.6, 0.8]])

        let bodies = HTTPStub.bodies(host: Self.host)
        let query = try #require(((bodies.first?["content"] as? [String: Any])?["parts"] as? [[String: Any]])?.first?["text"] as? String)
        #expect(query == "task: search result | query: a dog")
        #expect((bodies.last?["requests"] as? [Any])?.count == 2)
    }

    @Test func aRefusedBatchIsAskedImageByImageAndSkipsOnlyTheRefusedOne() async throws {
        // Request 0 is the batch; 1 to 3 are the images alone, and the second image is refused.
        answer { index, batchSize in batchSize > 1 || index == 2 }
        let image = try blankImage()
        let vectors = try await embedder.embed(images: [image, image, image])
        #expect(vectors == [[0.6, 0.8], nil, [0.6, 0.8]])
        #expect(HTTPStub.bodies(host: Self.host).count == 4)
    }

    @Test func aBatchWhoseImagesAreAllRefusedAloneIsAFailedRequest() async throws {
        answer { _, _ in true }
        let image = try blankImage()
        let error = await #expect(throws: PoolError.self) { try await embedder.embed(images: [image, image]) }
        #expect(error?.code == "model.remote_failed")
        #expect(HTTPStub.bodies(host: Self.host).count == 3)
    }

    /// A store searched with the stubbed Gemini model: a query embeds as `[1, 0]`.
    private func hybridSearch(_ name: String) throws -> (store: PhotoStore, search: Search, cleanup: @Sendable () -> Void) {
        answer()
        let model = try SearchModel.named("gemini-embedding-2")
        try FileManager.default.createDirectory(at: model.directory, withIntermediateDirectories: true)
        let marker = model.directory.appending(path: ".complete")
        try Data().write(to: marker)
        let store = try PhotoStore(url: temporaryURL(name), signature: "test")
        return (store, Search(store: store, embedding: EmbeddingService(model: model)), { try? FileManager.default.removeItem(at: marker) })
    }

    @Test func hybridLiftsAPhotoItsWordsFindAndKeepsTheFilters() async throws {
        let (store, search, cleanup) = try hybridSearch("hybrid")
        defer { cleanup() }
        var shot = record("shot")
        shot.isScreenshot = true
        _ = try store.sync([record("img"), record("receipt"), record("ticket"), record("menu"), shot], source: "a")
        let rows = Dictionary(uniqueKeysWithValues: try store.pendingText(PhotoQuery(), after: 0, limit: 10).map { ($0.record.id, $0.rowID) })
        let vectors: [String: [Float]] = ["img": [1, 0], "receipt": [0.8, 0.6], "ticket": [0.6, 0.8], "menu": [0, 1], "shot": [0.9, 0.436]]
        try store.saveEmbeddings(try vectors.map { (try #require(rows[$0.key]), $0.value) }, failures: [])
        let texts = ["receipt": "lunch receipt", "ticket": "booking code x7q9", "menu": "khachapuri menu", "shot": "x7q9 booking"]
        try store.saveText(try texts.map { (try #require(rows[$0.key]), $0.value) })

        var query = PhotoQuery()
        query.texts = ["x7q9 booking"]
        query.hybrid = true
        query.excludeScreenshots = true
        query.allowPartial = true
        query.limit = 10
        #expect(try await search.results(for: query).matches.map(\.photo.id) == ["img", "ticket", "receipt", "menu"])
    }

    @Test func aPlainSearchRanksByWordsOnlyOnceTextWasReadInAPhoto() async throws {
        let (store, search, cleanup) = try hybridSearch("plain")
        defer { cleanup() }
        _ = try store.sync([record("img"), record("receipt"), record("ticket")], source: "a")
        let rows = Dictionary(uniqueKeysWithValues: try store.pendingText(PhotoQuery(), after: 0, limit: 10).map { ($0.record.id, $0.rowID) })
        let vectors: [String: [Float]] = ["img": [1, 0], "receipt": [0.8, 0.6], "ticket": [0.6, 0.8]]
        try store.saveEmbeddings(try vectors.map { (try #require(rows[$0.key]), $0.value) }, failures: [])
        var query = PhotoQuery()
        query.texts = ["x7q9 booking"]
        query.allowPartial = true
        query.limit = 10
        #expect(try !search.rankedByWordsWhenRead(query).hybrid)

        try store.saveText([(try #require(rows["receipt"]), "lunch receipt"), (try #require(rows["ticket"]), "booking code x7q9")])
        let plain = try search.rankedByWordsWhenRead(query)
        #expect(plain.hybrid)
        #expect(try await search.results(for: plain).matches.map(\.photo.id) == ["img", "ticket", "receipt"])
        #expect(try await search.results(for: query).matches.map(\.photo.id) == ["img", "receipt", "ticket"])
        // Nothing to rank by words: a date order, or no search text.
        query.sort = .newest
        #expect(try !search.rankedByWordsWhenRead(query).hybrid)
        var listing = PhotoQuery()
        listing.kinds = [.photo]
        #expect(try !search.rankedByWordsWhenRead(listing).hybrid)
    }

    @Test func hybridPagesNeitherRepeatNorSkipAPhotoPastTheFusionPool() async throws {
        let (store, search, cleanup) = try hybridSearch("hybrid-pages")
        defer { cleanup() }
        // 999 photos the image ranking puts first, then three with words just past the fusion pool.
        let ids = (0..<999).map { String(format: "plain %04d", $0) } + ["b", "c", "a"]
        _ = try store.sync(ids.map { record($0) }, source: "a")
        let rows = Dictionary(uniqueKeysWithValues: try store.pendingText(PhotoQuery(), after: 0, limit: 2_000).map { ($0.record.id, $0.rowID) })
        try store.saveEmbeddings(try ids.enumerated().map { index, id in
            let score = 0.95 - 0.0008 * Float(index)
            return (try #require(rows[id]), [score, (1 - score * score).squareRoot()])
        }, failures: [])
        let texts = ["a": "x7q9 booking", "b": "x7q9 booking code", "c": "lunch", "plain 0000": "lunch menu"]
        try store.saveText(try texts.map { (try #require(rows[$0.key]), $0.value) })

        func page(limit: Int, offset: Int = 0) async throws -> [String] {
            var query = PhotoQuery()
            query.texts = ["x7q9 booking"]
            query.hybrid = true
            query.allowPartial = true
            query.limit = limit
            query.offset = offset
            return try await search.results(for: query).matches.map(\.photo.id)
        }
        let whole = try await page(limit: 1_010)
        #expect(Set(whole).count == 1_002)
        #expect(try await page(limit: 1_000) + page(limit: 10, offset: 1_000) == whole)
    }
}
