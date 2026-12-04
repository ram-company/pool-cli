import Foundation
@_spi(PoolCLI) @testable import PoolCLICore
import Testing
@_spi(PoolCLI) import PoolIndexSQLite
@_spi(PoolCLI) import PoolCategories

@Suite(.hermetic) struct SearchTests {
    let store: PhotoStore
    let search: Search

    init() throws {
        store = try PhotoStore(url: temporaryURL("search"), signature: "test")
        search = Search(store: store, embedding: EmbeddingService(model: .siglip2))
    }

    private func ids(_ configure: (inout PhotoQuery) -> Void) async throws -> [String] {
        var query = PhotoQuery()
        query.limit = 10
        query.allowPartial = true
        configure(&query)
        return try await search.results(for: query).matches.map(\.photo.id)
    }

    @Test func aSearchBeforeAnyVectorSaysWhetherAnIndexerIsAtWork() async throws {
        _ = try store.sync([record("a"), record("b")], source: "a")
        var query = PhotoQuery()
        query.texts = ["a dog"]
        let idle = await #expect(throws: PoolError.self) { try await search.results(for: query) }
        #expect(idle.map { Output.envelope($0) } == #"{"error":{"code":"model.not_indexed","hint":"Search without --model to use the active one. Indexing with siglip2 is a long job (`pool index --model siglip2`; minutes to an hour for a large library): ask the person first.","message":"No photo has been indexed with siglip2 yet, and nothing is indexing with it.","retrySafe":false},"schema":"pool.error/1","success":false}"#)
        let lock = try IndexLock(for: PhotoStore.defaultURL)
        let busy = await #expect(throws: PoolError.self) { try await search.results(for: query) }
        withExtendedLifetime(lock) { }
        #expect(busy.map { Output.envelope($0) } == #"{"error":{"code":"indexing","hint":"Run `pool index`, or pass --partial to search what is indexed.","message":"Indexed 0 of 2 photos.","progress":{"embedded":0,"failed":0,"located":0,"total":2},"retrySafe":true},"next":[{"command":"pool status","why":"Shows how far indexing has got."}],"schema":"pool.error/1","success":false}"#)
    }

    @Test func flagsOfOneGroupAreOredAndGroupsAreAnded() async throws {
        var video = record("video")
        video.kind = .video
        var screenshot = record("screenshot")
        screenshot.isScreenshot = true
        var portrait = record("portrait")
        portrait.traits = .portrait
        var portraitVideo = record("portrait video")
        portraitVideo.kind = .video
        portraitVideo.traits = .portrait
        _ = try store.sync([video, screenshot, portrait, portraitVideo, record("plain")], source: "a")

        #expect(Set(try await ids { $0.kinds = [.video, .screenshot] }) == ["video", "screenshot", "portrait video"])
        #expect(try await ids { $0.kinds = [.photo]; $0.traits = .portrait } == ["portrait"])
    }

    @Test func distinctKeepsTheBestOfNearDuplicates() async throws {
        _ = try store.sync([record("source"), record("close"), record("closer"), record("far")], source: "a")
        let rows = try store.rowIDs()
        // closer·close is about 0.99, far·closer about 0.31.
        let vectors: [String: [Float]] = ["source": [1, 0], "closer": [0.95, 0.312], "close": [0.9, 0.436], "far": [0, 1]]
        try store.saveEmbeddings(try vectors.map { (try #require(rows[$0.key]), $0.value) }, failures: [])

        #expect(try await ids { $0.similarTo = "source" } == ["closer", "close", "far"])
        #expect(try await ids { $0.similarTo = "source"; $0.distinct = true } == ["closer", "far"])
    }

    @Test func distinctKeepsAPhotoThatHasNoVectorYet() async throws {
        _ = try store.sync([record("a"), record("b"), record("c")], source: "a")
        let rows = try store.rowIDs()
        try store.saveEmbeddings([(try #require(rows["a"]), [1, 0]), (try #require(rows["b"]), [0.99, 0.14])], failures: [])
        #expect(try await ids { $0.kinds = [.photo]; $0.distinct = true } == ["a", "c"])
    }

    @Test func distinctLooksPastABurstToFillThePage() async throws {
        let burst = (1...8).map { "burst \($0)" }
        _ = try store.sync((["source", "other"] + burst).map { record($0) }, source: "a")
        let rows = try store.rowIDs()
        var vectors: [String: [Float]] = ["source": [1, 0], "other": [0.5, 0.866]]
        for (index, id) in burst.enumerated() { vectors[id] = [1, 0.02 * Float(index + 1)] }
        try store.saveEmbeddings(try vectors.map { (try #require(rows[$0.key]), $0.value) }, failures: [])

        // Four times the page is the whole burst: the second distinct photo lies past it.
        #expect(try await ids { $0.similarTo = "source"; $0.distinct = true; $0.limit = 2 } == ["burst 1", "other"])
        #expect(try await ids { $0.similarTo = "source"; $0.distinct = true; $0.limit = 1; $0.offset = 1 } == ["other"])
    }

    @Test func aNextPageIsOfferedOnlyWhenItHoldsADistinctPhoto() async throws {
        let burst = (1...10).map { "burst \($0)" }
        _ = try store.sync((["source"] + burst).map { record($0) }, source: "a")
        var vectors: [String: [Float]] = ["source": [1, 0]]
        for (index, id) in burst.enumerated() { vectors[id] = [1, 0.02 * Float(index + 1)] }
        /// Gives every photo that has no vector yet its own.
        func save() throws {
            try store.saveEmbeddings(try store.rowIDs().map { ($0.value, try #require(vectors[$0.key])) }, failures: [])
        }
        try save()
        var query = PhotoQuery()
        query.similarTo = "source"
        query.allowPartial = true
        query.limit = 5
        // Ten photos, five shown: there is a second page.
        #expect(try await search.results(for: query).hasMore)

        // Folded, the ten are one result, and nothing is left for a second page; the count stays the ten.
        query.distinct = true
        let folded = try await search.results(for: query)
        #expect(folded.matches.map(\.photo.id) == ["burst 1"])
        #expect(folded.totalCount == 10)
        #expect(!folded.hasMore)

        // A different photo past the page brings the next page back.
        _ = try store.sync((["source", "other"] + burst).map { record($0) }, source: "a")
        vectors["other"] = [0.5, 0.866]
        try save()
        query.limit = 1
        let first = try await search.results(for: query)
        #expect(first.matches.map(\.photo.id) == ["burst 1"])
        #expect(first.hasMore)
        query.offset = 1
        let second = try await search.results(for: query)
        #expect(second.matches.map(\.photo.id) == ["other"])
        #expect(!second.hasMore)
    }

    @Test func aQueryWithOnlyAnOrderIsTheNewestPhotosAndOneWithNothingIsEmpty() async throws {
        _ = try store.sync([record("old", date: Date(timeIntervalSince1970: 1)), record("new", date: Date(timeIntervalSince1970: 2))], source: "a")
        #expect(try await ids { $0.sort = .newest } == ["new", "old"])
        #expect(try await ids { $0.sort = .oldest } == ["old", "new"])
        await #expect(throws: PoolError.query(.emptyQuery)) { try await ids { _ in } }
    }

    @Test func optionsThatWouldDoNothingAreRefused() async throws {
        func code(_ configure: @escaping (inout PhotoQuery) -> Void) async -> String? {
            let error = await #expect(throws: PoolError.self) { try await ids(configure) }
            return error?.code
        }
        #expect(await code { $0.kinds = [.photo]; $0.hybrid = true } == "query.invalid_argument")
        #expect(await code { $0.texts = ["a dog"]; $0.hybrid = true; $0.sort = .newest } == "query.invalid_argument")
        #expect(await code { $0.kinds = [.photo]; $0.words = ["\n"] } == "query.invalid_argument")
        #expect(await code { $0.words = [" "] } == "query.invalid_argument")
        let day = Date(timeIntervalSince1970: 86_400)
        #expect(await code { $0.from = day; $0.to = day } == "query.invalid_date")
    }

    @Test func captionTreatsPercentAndUnderscoreLiterally() async throws {
        var sure = record("sure")
        sure.caption = "100% sure"
        _ = try store.sync([sure, record("plain")], source: "a")
        #expect(try await ids { $0.caption = "100%" } == ["sure"])
        #expect(try await ids { $0.caption = "10_%" }.isEmpty)
    }

    @Test func aMatchCarriesWhatTheIndexHoldsToJudgeItWithoutPoolShow() async throws {
        var ticket = record("ticket")
        ticket.keywords = ["travel"]
        ticket.traits = .edited
        _ = try store.sync([ticket, record("plain")], source: "a")
        let rows = try store.rowIDs()
        try store.saveText([(try #require(rows["ticket"]), "Booking code X7Q9"), (try #require(rows["plain"]), "")])
        try store.saveCategories([
            (try #require(rows["ticket"]), PhotoStore.CategoryLabel(category: "Receipt", inPool: true, confidence: 0.9, margin: 0.5, zeroShotCategory: nil)),
        ], version: "v1")
        var query = PhotoQuery()
        query.words = ["booking"]
        query.allowPartial = true
        let results = try await search.results(for: query)
        let document = Output.json(try search.rows(for: results, query: query))
        #expect(document.contains(#""category":"Receipt","#) && document.contains(#""keywords":["travel"]"#) && document.contains(#""traits":["edited"]"#))
        #expect(document.contains(#""hasText":true"#) && document.contains(#""textMatch":"Booking code X7Q9""#))
        // Read and holding no text, nothing in an auto album, no traits: only what is known.
        query.words = []
        query.sort = .oldest
        let plain = try #require(try search.rows(for: try await search.results(for: query), query: query).first { $0.id == "plain" })
        #expect(Output.json(plain).contains(#""hasText":false"#) && plain.category == nil && plain.traits == nil && plain.textMatch == nil)
    }

    @Test func aNameIsReportedWithWhatItWasTakenForEvenWhenNothingMatches() async throws {
        var photo = record("capital")
        photo.location = Coordinate(latitude: 41.7151, longitude: 44.8271)
        _ = try store.sync([photo], source: "a")
        try store.savePlaces([(try #require(try store.photoRows(ids: ["capital"])["capital"]), PlacesTests.place(1, "Tbilisi", population: 1_049_498, 41.6941, 44.8337))])
        var query = PhotoQuery()
        query.places = ["Tbilisi"]
        query.kinds = [.video]
        query.allowPartial = true
        let results = try await search.results(for: query)
        #expect(results.matches.isEmpty && results.resolved.isEmpty)
        let document = Output.json(SearchDocument(results, rows: []))
        #expect(document.contains(#""resolvedFilters":[{"asked":"Tbilisi","filter":"--place","means":["Tbilisi, Georgia"]}]"#))
    }

    @Test func aCategoryMatchesOnlyPhotosInItsAlbum() async throws {
        _ = try store.sync([record("in album"), record("unsure")], source: "a")
        let rows = try store.rowIDs()
        func label(inPool: Bool) -> PhotoStore.CategoryLabel {
            PhotoStore.CategoryLabel(category: "twitter_post", inPool: inPool, confidence: 0.9, margin: 0.5, zeroShotCategory: nil)
        }
        try store.saveCategories([
            (try #require(rows["in album"]), label(inPool: true)), (try #require(rows["unsure"]), label(inPool: false)),
        ], version: "v1")
        #expect(try await ids { $0.categories = ["Twitter Post"] } == ["in album"])
    }
}
