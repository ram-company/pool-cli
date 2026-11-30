import Foundation
@testable import PoolCLICore
import Testing

@Suite(.hermetic) struct StoreTests {
    let store: PhotoStore

    init() throws {
        store = try PhotoStore(url: temporaryURL("store"), signature: "test")
    }

    @Test func aCategoryThePhotoHeadGivesIsKnownBeforeAnyPhotoHasIt() throws {
        let head = try PhotoCategoryHead(json: photoHeadFile(labels: ["Food", "Nature", "Screenshot", "Other"]))
        let store = try PhotoStore(url: temporaryURL("store"), signature: "test", photoHead: head)
        var query = PhotoQuery()
        query.categories = ["food"]
        #expect(try store.settled(query).categories == ["food"])
        query.categories = ["Nonsense"]
        let error = #expect(throws: PoolError.self) { try fromIndex { () throws(IndexError) in try store.settled(query) } }
        #expect(error == .query(.unknownName(.category, "Nonsense", known: ["Food", "Nature"])))
    }

    @Test func aScanVisitorsOwnErrorReachesSearchAsItThrewIt() throws {
        _ = try store.sync([record("1")], source: "a")
        let index = PoolErrorSearchIndex(store: store)
        #expect(throws: PoolError.notFound(["1"])) { try index.scan(PhotoQuery(), withVectors: false) { record, _ in throw PoolError.notFound([record.id]) } }
    }

    @Test func aReadCreatorFiltersAndAMissOnTheMacIsRetriedOnlyFromICloud() async throws {
        _ = try store.sync([record("forwarded"), record("unread")], source: "a")
        let pending = try store.pendingCreators(PhotoQuery(), depth: 1, after: 0, limit: 10)
        try store.saveCreators(pending.map { ($0.rowID, $0.record.id == "forwarded" ? "ph.telegra.Telegraph" : nil) }, depth: 1)

        #expect(try store.pendingCreators(PhotoQuery(), depth: 1, after: 0, limit: 10).isEmpty)
        #expect(try store.pendingCreators(PhotoQuery(), depth: 2, after: 0, limit: 10).map(\.record.id) == ["unread"])
        #expect(try store.records(ids: ["forwarded"]).first?.creator == "ph.telegra.Telegraph")
        #expect(try store.creatorProgress() == .init(read: 1, found: 1))

        var query = PhotoQuery()
        query.creators = Creator.bundleIDs(matching: "Telegram")
        query.limit = 10
        #expect(try await Search(store: store, embedding: EmbeddingService(model: .siglip2)).results(for: query).matches.map(\.photo.id) == ["forwarded"])
    }

    @Test func albumsFilterByTitleInAnyCaseAndAnAlbumGoneAfterResyncIsAnUnknownName() async throws {
        _ = try store.sync([record("1"), record("2"), record("3")], source: "a")
        try store.syncAlbums([
            PhotoAlbum(id: "x", title: "Skate Trips", kind: .album, photoIDs: ["1", "2", "gone"]),
            PhotoAlbum(id: "y", title: "Food", kind: .album, photoIDs: ["3"]),
        ], source: "a")
        var query = PhotoQuery()
        query.albums = ["skate trips"]
        query.limit = 10
        let search = Search(store: store, embedding: EmbeddingService(model: .siglip2))
        #expect(Set(try await search.results(for: query).matches.map(\.photo.id)) == ["1", "2"])
        #expect(try store.albums().map { "\($0.title):\($0.count)" } == ["Food:1", "Skate Trips:2"])

        try store.syncAlbums([PhotoAlbum(id: "y", title: "Food", kind: .album, photoIDs: ["3"])], source: "a")
        await #expect(throws: PoolError.query(.unknownName(.album, "skate trips", known: []))) { try await search.results(for: query) }
        #expect(try store.albums().map(\.title) == ["Food"])
    }

    @Test func eventsGroupByDateAndFilterSearch() async throws {
        _ = try store.sync([
            record("morning", date: Date(timeIntervalSince1970: 1_000)),
            record("noon", date: Date(timeIntervalSince1970: 1_000 + 3600)),
            record("next day", date: Date(timeIntervalSince1970: 1_000 + 86_400)),
        ], source: "a")
        try store.rebuildEvents()
        let events = try store.events(PhotoQuery(), limit: 10).events
        #expect(events.map(\.count) == [1, 2])
        var query = PhotoQuery()
        query.events = [events[1].id]
        query.limit = 10
        let ids = try await Search(store: store, embedding: EmbeddingService(model: .siglip2)).results(for: query).matches.map(\.photo.id)
        #expect(Set(ids) == ["morning", "noon"])
    }

    @Test func eventsCountOnlyPhotosInsideTheCircleNotItsBox() throws {
        var centre = record("centre"), corner = record("corner")
        centre.location = Coordinate(latitude: 0, longitude: 0)
        // Inside the circle's bounding box, about 189 m from its centre.
        corner.location = Coordinate(latitude: 0.0012, longitude: 0.0012)
        _ = try store.sync([centre, corner], source: "a")
        try store.rebuildEvents()
        var query = PhotoQuery()
        query.areas = [Area(shape: .circle(center: Coordinate(latitude: 0, longitude: 0), radius: 150))]
        #expect(try store.events(query, limit: 10).events.map(\.count) == [1])
    }

    @Test func eventsCountOnlyPhotosInsideABoxAsSearchDoes() async throws {
        var inside = record("inside"), outside = record("a hair outside")
        inside.location = Coordinate(latitude: 39.5, longitude: 0)
        // The location index keeps single precision, where this latitude is 40.
        outside.location = Coordinate(latitude: 40.000001, longitude: 0)
        _ = try store.sync([inside, outside], source: "a")
        try store.rebuildEvents()
        var query = PhotoQuery()
        query.limit = 10
        query.boxes = [try BoundingBox(parsing: "39,-1,40,1")]
        #expect(try store.events(query, limit: 10).events.map(\.count) == [1])
        let search = Search(store: store, embedding: EmbeddingService(model: .siglip2))
        #expect(try await search.results(for: query).matches.map(\.photo.id) == ["inside"])
    }

    @Test func placesMatchAnyOfTheirNamesAndResetWhenTheLocationChanges() async throws {
        var here = record("here")
        here.location = Coordinate(latitude: 41.7151, longitude: 44.8271)
        _ = try store.sync([here], source: "a")
        let tbilisi = PlacesTests.place(1, "Tbilisi", population: 1_049_498, 41.6941, 44.8337, names: ["Тбилиси", "თბილისი"])
        try store.savePlaces(try store.unplacedPhotos().map { ($0.rowID, tbilisi) })

        let search = Search(store: store, embedding: EmbeddingService(model: .siglip2))
        for name in ["тбилиси", "Georgia", "ge"] {
            var query = PhotoQuery()
            query.places = [name]
            query.limit = 5
            #expect(try await search.results(for: query).matches.map(\.photo.place) == ["Tbilisi, Georgia"])
        }
        #expect(try store.unplacedPhotos().isEmpty)
        here.location = Coordinate(latitude: 41.0, longitude: 29.0)
        here.contentSignature = "2"
        _ = try store.sync([here], source: "a")
        #expect(try store.unplacedPhotos().count == 1)
    }

    @Test func aPlaceNameTakenForAnotherSpellingOrSeveralPlacesIsReported() throws {
        var photos = [record("capital"), record("village"), record("abroad")]
        photos[0].location = Coordinate(latitude: 41.7151, longitude: 44.8271)
        photos[1].location = Coordinate(latitude: 39.8, longitude: -89.6)
        photos[2].location = Coordinate(latitude: 37.2, longitude: -93.3)
        _ = try store.sync(photos, source: "a")
        let rows = try store.photoRows(ids: photos.map(\.id))
        try store.savePlaces([
            (try #require(rows["capital"]), PlacesTests.place(1, "Tbilisi", population: 1_049_498, 41.6941, 44.8337, names: ["Тбилиси", "Tiflis"])),
            (try #require(rows["village"]), PlacesTests.place(2, "Springfield", population: 114_000, 39.8, -89.6, names: [])),
            (try #require(rows["abroad"]), PlacesTests.place(3, "Springfield", population: 169_000, 37.2, -93.3, names: [])),
        ])
        func resolved(_ names: Set<String>) throws -> [ResolvedPlace] {
            var query = PhotoQuery()
            query.places = names
            return try store.resolved(query).resolvedPlaces
        }
        // The name as the list prints it is what was asked: nothing to say.
        #expect(try resolved(["Tbilisi"]).isEmpty && resolved(["tbilisi"]).isEmpty)
        // Another spelling or language says which place it was taken for.
        let other = try resolved(["Tiflis", "Тбилиси"])
        #expect(other.map(\.asked) == ["Tiflis", "Тбилиси"])
        #expect(other.allSatisfy { $0.places.count == 1 && $0.places[0].hasPrefix("Tbilisi") })
        // A name two places go by lists both, the larger first.
        let two = try #require(try resolved(["Springfield"]).first)
        #expect(two.places.count == 2 && two.places.allSatisfy { $0.hasPrefix("Springfield") })
        #expect(document(try resolved(["Tiflis"])) == #"[{"asked":"Tiflis","filter":"--place","places":["Tbilisi, Tbilisi, Georgia"]}]"#)
    }

    /// What `data.resolved` holds in a search's or a listing's document.
    private func document(_ places: [ResolvedPlace]) -> String {
        Output.json(places.map(ResolvedPlaceRow.init))
    }

    /// What `data.filterCoverage` holds in a search's or a listing's document.
    private func document(_ coverage: [FilterCoverage]) -> String {
        Output.json(coverage.map(FilterCoverageRow.init))
    }

    @Test func filtersWaitingOnTheirJobKeepTheirCoverageDocument() throws {
        _ = try store.sync([record("a", source: PhotoLibrarySource.sourceID), record("b", source: PhotoLibrarySource.sourceID)], source: PhotoLibrarySource.sourceID)
        var query = PhotoQuery()
        query.texts = ["exit"]
        query.words = ["exit"]
        query.creators = ["ph.telegra.telegraph"]
        query.hybrid = true
        #expect(document(try store.filterCoverage(for: query)) == #"[{"covered":0,"filter":"--words","job":"pool index --read-text","of":2},{"covered":0,"filter":"--creator","job":"pool index --creators","of":2},{"covered":0,"filter":"--hybrid","job":"pool index --read-text","of":2}]"#)
        try store.rebuildEvents()
        // A listing counts among its own photos: both are in an event, neither has a place.
        let events = document(try store.filterCoverage(for: query, listing: .events))
        #expect(events == #"[{"covered":0,"filter":"--words","job":"pool index --read-text","of":2},{"covered":0,"filter":"--creator","job":"pool index --creators","of":2},{"covered":0,"filter":"--hybrid","job":"pool index --read-text","of":2}]"#)
        #expect(try store.filterCoverage(for: query, listing: .places).isEmpty)
    }

    @Test func aSourceTheIndexDoesNotHaveIsAnErrorNotAnEmptyResult() throws {
        _ = try store.sync([record("1")], source: "a")
        try store.addSource("folder:/pictures")
        var query = PhotoQuery()
        query.sources = ["a", "folder:/pictures"]
        #expect(try store.resolved(query).sources == ["a", "folder:/pictures"])
        query.sources = ["folder:/elsewhere"]
        let error = #expect(throws: PoolError.self) { _ = try store.resolved(query) }
        #expect(error?.code == "query.unknown_source" && error?.exitCode == 64)
        #expect(error?.suggestions == ["a", "folder:/pictures"])
        // A folder's id is made from its path whether or not the folder is there.
        #expect(FolderSource.id(forPath: "/pictures/../pictures/trip") == "folder:/pictures/trip")
    }

    @Test func filtersThatCanOnlyCancelEachOtherAreRefused() async throws {
        var query = PhotoQuery()
        query.kinds = [.screenshot, .photo]
        query.excludeScreenshots = true
        #expect(throws: QueryError.conflict(.screenshotsExcluded)) { try query.requireNoConflicts() }
        query = PhotoQuery()
        query.minimumDuration = 10
        query.maximumDuration = 5
        #expect(throws: QueryError.conflict(.durationsCrossed)) { try query.requireNoConflicts() }
        // A search checks them too, whatever built the query.
        let search = Search(store: store, embedding: EmbeddingService(model: .siglip2))
        await #expect(throws: PoolError.self) { try await search.results(for: query) }
        query.maximumDuration = 10
        query.kinds = [.video]
        query.excludeScreenshots = true
        try query.requireNoConflicts()
    }

    @Test func aPlaceNameMeansItsOutlineOnlyWhenTheOutlineHoldsMostPhotosFiledUnderIt() throws {
        var photos = [record("in 1"), record("in 2"), record("out")]
        photos[0].location = Coordinate(latitude: 41.05, longitude: 44.05)
        photos[1].location = Coordinate(latitude: 41.06, longitude: 44.06)
        photos[2].location = Coordinate(latitude: 41.50, longitude: 44.50)
        _ = try store.sync(photos, source: "a")
        let town = PlacesTests.place(7, "Town", population: 50_000, 41.05, 44.05, names: [])
        try store.savePlaces(try store.unplacedPhotos().map { ($0.rowID, town) })
        func square(around latitude: Double) -> [Area] {
            [Area(shape: .polygon([
                Coordinate(latitude: latitude - 0.1, longitude: 43.95), Coordinate(latitude: latitude - 0.1, longitude: 44.15),
                Coordinate(latitude: latitude + 0.1, longitude: 44.15), Coordinate(latitude: latitude + 0.1, longitude: 43.95),
            ]))]
        }

        var query = PhotoQuery()
        query.placeCandidates = ["Town": [square(around: 41.05)]]
        var settled = try store.resolved(query)
        #expect(settled.placeAreas.count == 1 && settled.places.isEmpty && settled.placeCandidates.isEmpty)

        // The same name's outline somewhere else holds one of the three: the name is what the list means.
        query.placeCandidates = ["Town": [square(around: 41.50)]]
        settled = try store.resolved(query)
        #expect(settled.placeAreas.isEmpty && settled.places == ["Town"])

        // Nothing is filed under a district's name, so only its outline can answer.
        query.placeCandidates = ["Old District": [square(around: 41.05)]]
        settled = try store.resolved(query)
        #expect(settled.placeAreas.count == 1 && settled.places.isEmpty)
    }

    @Test func aNameTakenForItsOutlineReportsOnlyThePlacesInsideIt() throws {
        var photos = [record("in 1"), record("in 2"), record("namesake")]
        photos[0].location = Coordinate(latitude: 41.05, longitude: 44.05)
        photos[1].location = Coordinate(latitude: 41.06, longitude: 44.06)
        photos[2].location = Coordinate(latitude: 39.8, longitude: -89.6)
        _ = try store.sync(photos, source: "a")
        let rows = try store.photoRows(ids: photos.map(\.id))
        let here = PlacesTests.place(1, "Springfield", population: 50_000, 41.05, 44.05)
        var there = PlacesTests.place(2, "Springfield", population: 114_000, 39.8, -89.6)
        there.region = "Illinois"
        there.country = "United States"
        try store.savePlaces([
            (try #require(rows["in 1"]), here), (try #require(rows["in 2"]), here), (try #require(rows["namesake"]), there),
        ])
        var query = PhotoQuery()
        query.placeCandidates = ["Springfield": [[Area(shape: .polygon([
            Coordinate(latitude: 40.95, longitude: 43.95), Coordinate(latitude: 40.95, longitude: 44.15),
            Coordinate(latitude: 41.15, longitude: 44.15), Coordinate(latitude: 41.15, longitude: 43.95),
        ]))]]]
        let settled = try store.resolved(query)
        #expect(settled.placeAreas.count == 1)
        #expect(settled.resolvedFilters == [ResolvedFilter(filter: .place, asked: "Springfield", means: ["Springfield, Tbilisi, Georgia"])])
    }

    @Test func aNamedPlaceAndAnOutlinedOneAreAlternatives() async throws {
        var photos = [record("in the outline"), record("filed under the name"), record("elsewhere")]
        photos[0].location = Coordinate(latitude: 41.05, longitude: 44.05)
        photos[1].location = Coordinate(latitude: 41.70, longitude: 44.80)
        photos[2].location = Coordinate(latitude: 10, longitude: 10)
        _ = try store.sync(photos, source: "a")
        let tbilisi = PlacesTests.place(1, "Tbilisi", population: 1_049_498, 41.6941, 44.8337)
        try store.savePlaces(try store.unplacedPhotos().map { ($0.rowID, $0.location.latitude > 41.5 ? tbilisi : nil) })
        var query = PhotoQuery()
        query.limit = 10
        query.places = ["Tbilisi"]
        query.placeCandidates = ["Old District": [[Area(shape: .polygon([
            Coordinate(latitude: 40.95, longitude: 43.95), Coordinate(latitude: 40.95, longitude: 44.15),
            Coordinate(latitude: 41.15, longitude: 44.15), Coordinate(latitude: 41.15, longitude: 43.95),
        ]))]]]
        let search = Search(store: store, embedding: EmbeddingService(model: .siglip2))
        #expect(Set(try await search.results(for: query).matches.map(\.photo.id)) == ["in the outline", "filed under the name"])

        // Still an AND with a region of its own.
        query.boxes = [try BoundingBox(parsing: "41.6,44.7,41.8,44.9")]
        #expect(try await search.results(for: query).matches.map(\.photo.id) == ["filed under the name"])
    }

    @Test func areasKeepOnlyPhotosInsideANamedPlacesOutline() async throws {
        var inside = record("inside"), outside = record("outside")
        inside.location = Coordinate(latitude: 0.0001, longitude: 0)
        outside.location = Coordinate(latitude: -0.0001, longitude: 0)
        _ = try store.sync([inside, outside], source: "a")
        try store.saveEmbeddings(try store.pendingEmbeddings(after: nil, limit: 10).map { ($0.rowID, $0.record.id == "inside" ? [1, 0] : [0, 1]) }, failures: [])
        var options = AreaSearch.Options()
        options.filters.placeCandidates = ["North": [[Area(shape: .polygon([
            Coordinate(latitude: 0, longitude: -1), Coordinate(latitude: 0, longitude: 1),
            Coordinate(latitude: 1, longitude: 1), Coordinate(latitude: 1, longitude: -1),
        ]))]]]
        let json = #"{"type":"FeatureCollection","features":[{"type":"Feature","properties":{},"geometry":{"type":"Point","coordinates":[0,0]}}]}"#
        let collection = try AreaFile.geoJSONCollection(Data(json.utf8), radius: 50)
        let results = try await AreaSearch(store: store, embedding: EmbeddingService(model: .siglip2)).results(collection, options: options)
        #expect(results.map(\.count) == [1])
        #expect(results[0].matches.map(\.id) == ["inside"])
    }

    @Test func areasFoldNearDuplicatesUnlessAskedForEveryPhoto() async throws {
        let photos = (1...3).map { index in
            var photo = record("\(index)", date: Date(timeIntervalSince1970: Double(index)))
            photo.location = Coordinate(latitude: 0, longitude: 0)
            return photo
        }
        _ = try store.sync(photos, source: "a")
        // 2 and 3 are the same shot; 1 differs.
        try store.saveEmbeddings(try store.pendingEmbeddings(after: nil, limit: 10).map { ($0.rowID, $0.record.id == "1" ? [0, 1] : [1, 0]) }, failures: [])
        let json = #"{"type":"FeatureCollection","features":[{"type":"Feature","properties":{},"geometry":{"type":"Point","coordinates":[0,0]}}]}"#
        let collection = try AreaFile.geoJSONCollection(Data(json.utf8), radius: 50)
        let search = AreaSearch(store: store, embedding: EmbeddingService(model: .siglip2))

        let distinct = try await search.results(collection)
        #expect(distinct[0].count == 3)
        #expect(distinct[0].matches.map(\.id) == ["3", "1"])
        #expect(distinct[0].folded == 1)

        var options = AreaSearch.Options()
        options.perArea = 1
        let one = try await search.results(collection, options: options)
        #expect(one[0].matches.map(\.id) == ["3"])
        #expect(one[0].folded == 1)

        options.perArea = 5
        options.distinct = false
        let every = try await search.results(collection, options: options)
        #expect(every[0].matches.map(\.id) == ["3", "2", "1"])
        #expect(every[0].folded == 0)

        options.perArea = -1
        #expect(try await search.results(collection, options: options)[0].matches.isEmpty)
    }

    @Test func albumsAndPeopleMatchInAnyCaseInAnyScript() async throws {
        _ = try store.sync([record("1"), record("2")], source: "a")
        try store.syncAlbums([
            PhotoAlbum(id: "x", title: "Путешествия", kind: .album, photoIDs: ["1"]),
            PhotoAlbum(id: "p", title: "Наташа", kind: .person, photoIDs: ["2"]),
        ], source: "a")
        let search = Search(store: store, embedding: EmbeddingService(model: .siglip2))
        var query = PhotoQuery()
        query.limit = 10
        query.albums = ["путешествия"]
        #expect(try await search.results(for: query).matches.map(\.photo.id) == ["1"])
        query.albums = []
        query.people = ["НАТАША"]
        #expect(try await search.results(for: query).matches.map(\.photo.id) == ["2"])
    }

    @Test(arguments: [("Caf\u{E9}", "cafe\u{301}"), ("Cafe\u{301}", "CAF\u{C9}")])
    func anAlbumTitleMatchesHoweverItsAccentsAreTyped(stored: String, typed: String) async throws {
        _ = try store.sync([record("1"), record("2")], source: "a")
        try store.syncAlbums([PhotoAlbum(id: "x", title: stored, kind: .album, photoIDs: ["1"])], source: "a")
        var query = PhotoQuery()
        query.limit = 10
        query.albums = [typed]
        let search = Search(store: store, embedding: EmbeddingService(model: .siglip2))
        #expect(try await search.results(for: query).matches.map(\.photo.id) == ["1"])
        // An id is not a name: it matches as written only.
        query.albums = ["X"]
        await #expect(throws: PoolError.self) { try await search.results(for: query) }
    }

    @Test func fromIsInclusiveAndToIsExclusive() async throws {
        let from = 1_000_000.0, to = from + 86_400
        _ = try store.sync([
            record("before", date: Date(timeIntervalSince1970: from - 1)), record("first", date: Date(timeIntervalSince1970: from)),
            record("last", date: Date(timeIntervalSince1970: to - 1)), record("after", date: Date(timeIntervalSince1970: to)),
        ], source: "a")
        var query = PhotoQuery()
        query.from = Date(timeIntervalSince1970: from)
        query.to = Date(timeIntervalSince1970: to)
        query.sort = .newest
        let matches = try await Search(store: store, embedding: EmbeddingService(model: .siglip2)).results(for: query).matches
        #expect(matches.map(\.photo.id) == ["last", "first"])
    }

    @Test func aPlaceWithItsCountryNeedsOnePlaceGoingByBoth() async throws {
        var here = record("here")
        here.location = Coordinate(latitude: 41.7151, longitude: 44.8271)
        _ = try store.sync([here], source: "a")
        let tbilisi = PlacesTests.place(1, "Tbilisi", population: 1_049_498, 41.6941, 44.8337, names: ["Тбилиси"])
        try store.savePlaces(try store.unplacedPhotos().map { ($0.rowID, tbilisi) })
        let search = Search(store: store, embedding: EmbeddingService(model: .siglip2))
        var query = PhotoQuery()
        query.limit = 5
        query.places = ["Tbilisi, Georgia"]
        #expect(try await search.results(for: query).matches.count == 1)
        query.places = ["Tbilisi, France"]
        await #expect(throws: PoolError.query(.unknownName(.place, "Tbilisi, France", known: ["Tbilisi"]))) { try await search.results(for: query) }
    }

    @Test func wordsMatchReadTextLiterallyAndAnEditReadsItAgain() async throws {
        _ = try store.sync([record("ticket"), record("menu")], source: "a")
        let pending = try store.pendingText(PhotoQuery(), after: 0, limit: 10)
        try store.saveText(pending.map { ($0.rowID, $0.record.id == "ticket" ? "Booking code: X7Q9\nTbilisi — Батуми" : "") })
        let search = Search(store: store, embedding: EmbeddingService(model: .siglip2))
        for words in ["booking code", "батуми", "x7q9", "code\" OR \"menu"] {
            var query = PhotoQuery()
            query.words = [words]
            query.limit = 5
            let ids = try await search.results(for: query).matches.map(\.photo.id)
            #expect(ids == (words.contains("OR") ? [] : ["ticket"]), "\(words)")
        }
        #expect(try store.pendingText(PhotoQuery(), after: 0, limit: 10).isEmpty)
        var edited = record("ticket")
        edited.contentSignature = "2"
        _ = try store.sync([edited, record("menu")], source: "a")
        #expect(try store.pendingText(PhotoQuery(), after: 0, limit: 10).map(\.record.id) == ["ticket"])
    }

    @Test(arguments: [
        (PhotoQuery.albums(["Trips"]), PhotoQuery.albums(["Nowhere"]), "query.unknown_album"),
        (PhotoQuery.people(["Max"]), PhotoQuery.people(["Nobody"]), "query.unknown_person"),
        (PhotoQuery.categories(["twitter post"]), PhotoQuery.categories(["Not A Category"]), "query.unknown_category"),
    ])
    func aNameTheIndexHasPassesAndATypoIsAnUnknownName(known: PhotoQuery, typo: PhotoQuery, code: String) throws {
        _ = try store.sync([record("1")], source: "a")
        try store.syncAlbums([
            PhotoAlbum(id: "t", title: "Trips", kind: .album, photoIDs: ["1"]),
            PhotoAlbum(id: "m", title: "Max", kind: .person, photoIDs: ["1"]),
        ], source: "a")
        let label = PhotoStore.CategoryLabel(category: "twitter_post", inPool: true, confidence: 0.9, margin: 0.5, zeroShotCategory: nil)
        try store.saveCategories([(try #require(try store.rowIDs()["1"]), label)], version: "v1")

        _ = try store.resolved(known)
        let error = #expect(throws: PoolError.self) { _ = try store.resolved(typo) }
        #expect(error?.code == code)
    }

    @Test func anEventIdTheIndexDoesNotHaveIsAnUnknownName() throws {
        _ = try store.sync([record("1")], source: "a")
        try store.rebuildEvents()
        let event = try #require(try store.events(PhotoQuery(), limit: 1).events.first).id
        var query = PhotoQuery()
        query.events = [event]
        _ = try store.resolved(query)
        query.events = [event + 1]
        #expect(throws: PoolError.query(.unknownName(.event, "\(event + 1)", known: []))) { _ = try store.resolved(query) }
    }

    @Test func similarPhotosRankByVectorLeaveTheSourceOutAndRespectTheMinimumScore() async throws {
        _ = try store.sync([record("a"), record("near"), record("far"), record("unembedded")], source: "a")
        let rows = Dictionary(uniqueKeysWithValues: try store.pendingEmbeddings(after: nil, limit: 10).map { ($0.record.id, $0.rowID) })
        try store.saveEmbeddings([
            (try #require(rows["a"]), [1, 0]), (try #require(rows["near"]), [0.8, 0.6]), (try #require(rows["far"]), [0, 1]),
        ], failures: [])
        let search = Search(store: store, embedding: EmbeddingService(model: .siglip2))
        var query = PhotoQuery()
        query.similarTo = "a"
        query.allowPartial = true
        let all = try await search.results(for: query)
        #expect(all.matches.map(\.photo.id) == ["near", "far"])
        #expect(all.totalCount == 2)
        #expect(abs((all.matches.first?.score ?? 0) - 0.8) < 0.001)
        query.minimumScore = 0.5
        #expect(try await search.results(for: query).matches.map(\.photo.id) == ["near"])
    }

    @Test func offsetPagesNeverRepeatTiedPhotos() async throws {
        _ = try store.sync((0..<30).map { record("p\($0)") }, source: "a")
        let search = Search(store: store, embedding: EmbeddingService(model: .siglip2))
        var query = PhotoQuery()
        query.kinds = [.photo]
        query.sort = .newest
        query.limit = 3
        let first = try await search.results(for: query).matches.map(\.photo.id)
        query.offset = 3
        let second = try await search.results(for: query).matches.map(\.photo.id)
        #expect(Set(first).isDisjoint(with: second))
        #expect(first.count == 3 && second.count == 3)
    }

    @Test func aNegativeOffsetIsATypedError() async {
        var query = PhotoQuery()
        query.kinds = [.photo]
        query.offset = -1
        let search = Search(store: store, embedding: EmbeddingService(model: .siglip2))
        await #expect(throws: PoolError.query(.invalidArgument("--offset must be between 0 and 100000"))) {
            try await search.results(for: query)
        }
    }

    @Test func framesCommitWithTheirMarkAndEnterSearchAsTheBestMoment() async throws {
        var video = record("v", date: Date(timeIntervalSince1970: 2_000))
        video.kind = .video
        _ = try store.sync([video, record("p")], source: "a")
        var query = PhotoQuery()
        let pending = try store.pendingFrames(query, after: nil, limit: 10)
        #expect(pending.map(\.record.id) == ["v"])
        let rowID = try #require(pending.first?.rowID)
        try store.saveFrames([(rowID, [(time: 3.5, vector: [1, 0]), (time: 7, vector: [0, 1])])])
        #expect(try store.pendingFrames(query, after: nil, limit: 10).isEmpty)
        #expect(try store.frameProgress() == PhotoStore.FrameProgress(videos: 1, indexed: 1, unreadable: 0, frames: 2))
        var best = [String: Double]()
        try store.scanFrames { id, time, vector in
            if vector[1] > 0.5 { best[id] = time }
        }
        #expect(best == ["v": 7])
        query.kinds = [.photo]
        #expect(try store.pendingFrames(query, after: nil, limit: 10).isEmpty)
    }

    @Test func areasComeBackAsTheInputGeoJSONWithMatchesInProperties() async throws {
        func located(_ id: String, _ lat: Double, _ lon: Double, _ day: Double) -> PhotoRecord {
            var photo = record(id, date: Date(timeIntervalSince1970: day * 86_400))
            photo.location = Coordinate(latitude: lat, longitude: lon)
            return photo
        }
        _ = try store.sync([located("a", 0, 0, 1), located("b", 0.0001, 0, 2), located("far", 5, 5, 3), located("m", 10, 10, 4)], source: "a")
        let rows = try store.pendingEmbeddings(after: nil, limit: 10)
        // Distinct vectors so near-duplicate folding keeps every photo.
        let vectors: [String: [Float]] = ["a": [1, 0, 0], "b": [0, 1, 0], "far": [0, 0, 1], "m": [1, 1, 0]]
        try store.saveEmbeddings(rows.map { ($0.rowID, vectors[$0.record.id] ?? [0, 0, 0]) }, failures: [])
        let json = """
        {"type":"FeatureCollection","features":[
          {"type":"Feature","properties":{"name":"Plaza","note":"keep me"},"geometry":{"type":"Point","coordinates":[0,0]}},
          {"type":"Feature","properties":{"name":"Two spots"},"geometry":{"type":"MultiPoint","coordinates":[[10,10],[20,20]]}},
          {"type":"Feature","properties":{"name":"Empty"},"geometry":{"type":"Point","coordinates":[-40,-40]}}
        ]}
        """
        let collection = try AreaFile.geoJSONCollection(Data(json.utf8), radius: 50)
        let results = try await AreaSearch(store: store, embedding: EmbeddingService(model: .siglip2)).results(collection)
        #expect(results.map(\.count) == [2, 1, 0])
        #expect(results[0].matches.map(\.id) == ["b", "a"])
        let output = try JSONSerialization.jsonObject(with: Data(AreaSearch.geoJSON(collection, results: results).utf8)) as? [String: Any]
        let features = try #require(output?["features"] as? [[String: Any]])
        let first = try #require(features.first?["properties"] as? [String: Any])
        #expect(first["note"] as? String == "keep me")
        #expect((first["pool"] as? [String: Any])?["photos"] as? Int == 2)
        #expect(features.count == 3)
    }
}

extension PhotoQuery {
    fileprivate static func albums(_ names: Set<String>) -> PhotoQuery {
        var query = PhotoQuery()
        query.albums = names
        return query
    }

    fileprivate static func people(_ names: Set<String>) -> PhotoQuery {
        var query = PhotoQuery()
        query.people = names
        return query
    }

    fileprivate static func categories(_ names: Set<String>) -> PhotoQuery {
        var query = PhotoQuery()
        query.categories = names
        return query
    }
}
