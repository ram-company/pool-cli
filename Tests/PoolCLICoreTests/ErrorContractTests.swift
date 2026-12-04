import Foundation
@_spi(PoolCLI) @testable import PoolCLICore
import PoolDownloadsTesting
import Testing

@Suite(.hermetic) struct ErrorContractTests {
    /// Scripts and agents branch on these; a renamed code or a changed exit code breaks them.
    @Test func everyCodeKeepsItsExitCodeAndRetrySafety() {
        let expected: [String: (exit: Int32, retrySafe: Bool)] = [
            "access.not_determined": (3, false), "access.denied": (3, false), "access.restricted": (3, false), "access.limited": (3, false),
            "indexing": (4, true),
            "query.empty": (64, false), "query.invalid_region": (64, false), "query.invalid_date": (64, false),
            "query.invalid_areas": (64, false), "query.limit_out_of_range": (64, false), "query.offset_out_of_range": (64, false), "query.invalid_argument": (64, false),
            "query.unknown_place": (64, false), "query.unknown_category": (64, false), "query.unknown_album": (64, false),
            "query.unknown_person": (64, false), "query.unknown_event": (64, false), "query.unknown_source": (64, false),
            "query.unknown_group": (64, false),
            "people.no_face_model": (1, false), "people.face_model_not_installed": (1, false), "people.not_indexed": (1, false),
            "people.name_taken": (64, false), "people.changed": (1, true), "people.nothing_to_undo": (1, false),
            "people.unknown_face": (64, false), "people.store_unreadable": (1, false), "people.no_terminal": (64, false),
            "people.connector_missing": (1, false), "people.connector_failed": (1, false), "people.connector_timed_out": (1, true),
            "people.license_not_accepted": (64, false),
            "model.not_installed": (1, false), "model.not_indexed": (1, false), "model.unknown": (64, false),
            "model.license_not_accepted": (64, false), "model.converter_missing": (1, false), "model.conversion_failed": (1, true),
            "model.key_missing": (1, false), "model.key_rejected": (1, false), "model.upload_not_accepted": (64, false),
            "model.remote_failed": (1, true), "model.remote_rejected": (1, false), "model.download_failed": (1, true),
            "model.checksum_mismatch": (1, false), "model.load_failed": (1, false),
            "not_found": (1, false), "indexing.busy": (4, false), "storage": (1, false), "storage.newer_version": (1, false), "io": (1, false), "verify.failed": (1, true),
            "places.not_installed": (1, false), "places.download_failed": (1, true), "config.invalid": (64, false), "uninstall.incomplete": (1, true), "cancelled": (130, true),
            "change.unsupported": (64, false), "change.refused": (1, false), "change.ambiguous_album": (64, false),
            "change.declined": (1, false), "change.unanswered": (1, false), "change.pending": (1, false), "change.failed": (1, false),
            "source.not_answering": (1, false),
        ]
        #expect(Set(PoolError.catalog.map(\.code)).count == PoolError.catalog.count)
        #expect(Set(PoolError.catalog.map(\.code)) == Set(expected.keys))
        for error in PoolError.catalog {
            let contract = expected[error.code]
            #expect(contract?.exit == error.exitCode, "\(error.code)")
            #expect(contract?.retrySafe == error.isRetrySafe, "\(error.code)")
        }
    }

    /// `pool commands` and the docs' error page print each catalog entry's hint, so a sample that carries
    /// nothing where the hint lists something would print a list with nothing in it.
    @Test func noCatalogHintListsNothing() {
        for error in PoolError.catalog {
            #expect(error.hint?.contains(": .") != true, "\(error.code)")
        }
    }

    /// The sources, the people record, face models, queries, place files and search models throw errors
    /// of their own; each reaches scripts and agents as the `PoolError` the same failure was before they had them.
    @Test func everyCoreErrorReportsWhatItDidBefore() {
        struct Row {
            let label: String, mapped: PoolError, was: PoolError, code: String, exit: Int32, hint: String?
        }
        // A case a switch leaves out is labelled "unknown", which is in no list; a label missing from its list or from the rows fails.
        let sourceLabels = [
            "source.access.notDetermined", "source.access.denied", "source.access.restricted", "source.access.limited",
            "source.unreadable", "source.notAnswering", "source.unknownSource",
        ]
        func label(_ error: SourceError) -> String {
            switch error {
            case .access(let failure): "source.access.\(failure)"
            case .unreadable: "source.unreadable"
            case .notAnswering: "source.notAnswering"
            case .unknownSource: "source.unknownSource"
            @unknown default: "unknown"
            }
        }
        let peopleLabels = [
            "people.nameTaken", "people.nameInUse", "people.changed", "people.nothingToUndo", "people.unknownPerson",
            "people.invalid", "people.storeUnreadable", "people.unwritable", "people.locked",
        ]
        func label(_ error: PeopleError) -> String {
            switch error {
            case .nameTaken: "people.nameTaken"
            case .nameInUse: "people.nameInUse"
            case .changed: "people.changed"
            case .nothingToUndo: "people.nothingToUndo"
            case .unknownPerson: "people.unknownPerson"
            case .invalid: "people.invalid"
            case .storeUnreadable: "people.storeUnreadable"
            case .unwritable: "people.unwritable"
            case .locked: "people.locked"
            @unknown default: "unknown"
            }
        }
        let faceModelLabels = ["faceModel.unreadable", "faceModel.readFailed"]
        func label(_ error: FaceModelError) -> String {
            switch error {
            case .unreadable: "faceModel.unreadable"
            case .readFailed: "faceModel.readFailed"
            @unknown default: "unknown"
            }
        }
        let queryLabels = [
            "query.empty", "query.conflict.screenshotsExcluded", "query.conflict.durationsCrossed", "query.conflict.aloneWithoutPeople",
            "query.limitOutOfRange", "query.offsetOutOfRange", "query.fromNotBeforeTo", "query.blankWord", "query.hybridWithoutRankedText",
            "query.invalidRegion", "query.invalidAreas",
        ]
        func label(_ error: QueryError) -> String {
            switch error {
            case .empty: "query.empty"
            case .conflict(let conflict): "query.conflict.\(conflict)"
            case .limitOutOfRange: "query.limitOutOfRange"
            case .offsetOutOfRange: "query.offsetOutOfRange"
            case .fromNotBeforeTo: "query.fromNotBeforeTo"
            case .blankWord: "query.blankWord"
            case .hybridWithoutRankedText: "query.hybridWithoutRankedText"
            case .invalidRegion: "query.invalidRegion"
            case .invalidAreas: "query.invalidAreas"
            @unknown default: "unknown"
            }
        }
        let placesLabels = ["places.downloadFailed", "places.unverifiedArchive", "places.failed", "places.cancelled"]
        func label(_ error: PlacesError) -> String {
            switch error {
            case .downloadFailed: "places.downloadFailed"
            case .unverifiedArchive: "places.unverifiedArchive"
            case .failed: "places.failed"
            case .cancelled: "places.cancelled"
            @unknown default: "unknown"
            }
        }
        let modelLabels = ["model.unknown", "model.notInstalled", "model.downloadFailed", "model.checksumMismatch", "model.unwritable", "model.loadFailed", "model.conversionFailed", "model.invalidArgument", "model.cancelled"]
        func label(_ error: ModelError) -> String {
            switch error {
            case .unknown: "model.unknown"
            case .notInstalled: "model.notInstalled"
            case .downloadFailed: "model.downloadFailed"
            case .checksumMismatch: "model.checksumMismatch"
            case .unwritable: "model.unwritable"
            case .loadFailed: "model.loadFailed"
            case .conversionFailed: "model.conversionFailed"
            case .invalidArgument: "model.invalidArgument"
            case .cancelled: "model.cancelled"
            @unknown default: "unknown"
            }
        }
        func row(_ error: QueryError, was: PoolError, _ code: String, _ exit: Int32, hint: String? = nil) -> Row {
            #expect(PoolError.wrap(error) == PoolError(error))
            #expect(PoolError.loadFailure(error) == PoolError(error))
            return Row(label: label(error), mapped: PoolError(error), was: was, code: code, exit: exit, hint: hint)
        }
        func row(_ error: PlacesError, was: PoolError, _ code: String, _ exit: Int32, hint: String? = nil) -> Row {
            #expect(PoolError.wrap(error) == PoolError(error))
            #expect(PoolError.loadFailure(error) == PoolError(error))
            return Row(label: label(error), mapped: PoolError(error), was: was, code: code, exit: exit, hint: hint)
        }
        func row(_ error: ModelError, was: PoolError, _ code: String, _ exit: Int32, hint: String? = nil) -> Row {
            #expect(PoolError.wrap(error) == PoolError(error))
            #expect(PoolError.loadFailure(error) == PoolError(error))
            return Row(label: label(error), mapped: PoolError(error), was: was, code: code, exit: exit, hint: hint)
        }
        func row(_ error: FaceModelError, was: PoolError, _ code: String, _ exit: Int32, hint: String? = nil) -> Row {
            #expect(PoolError.wrap(error) == PoolError(error))
            #expect(PoolError.loadFailure(error) == PoolError(error))
            return Row(label: label(error), mapped: PoolError(error), was: was, code: code, exit: exit, hint: hint)
        }
        func row(_ error: SourceError, was: PoolError, _ code: String, _ exit: Int32, hint: String? = nil) -> Row {
            #expect(PoolError.wrap(error) == PoolError(error))
            #expect(PoolError.loadFailure(error) == PoolError(error))
            return Row(label: label(error), mapped: PoolError(error), was: was, code: code, exit: exit, hint: hint)
        }
        func row(_ error: PeopleError, was: PoolError, _ code: String, _ exit: Int32, hint: String? = nil) -> Row {
            #expect(PoolError.wrap(error) == PoolError(error))
            #expect(PoolError.loadFailure(error) == PoolError(error))
            return Row(label: label(error), mapped: PoolError(error), was: was, code: code, exit: exit, hint: hint)
        }
        let allow = "In System Settings > Privacy & Security > Photos, turn on full access for Pool CLI; the person at the Mac must do it."
        let usage = "`pool <command> --help` lists a command's options; `pool commands --summary` lists every command."
        let paging = "--limit takes 1 to 10000 and --offset 0 to 100000; the `--offset` in `next` is the next page."
        let coreRows: [Row] = [
            row(.access(.notDetermined), was: .access(.notDetermined), "access.not_determined", 3, hint: "Run `pool permissions request` in Terminal."),
            row(.access(.denied), was: .access(.denied), "access.denied", 3, hint: allow),
            row(.access(.restricted), was: .access(.restricted), "access.restricted", 3, hint: "A device management profile blocks Photos access."),
            row(.access(.limited), was: .access(.limited), "access.limited", 3, hint: allow),
            row(SourceError.unreadable("/tmp/a.txt is not a folder"), was: .io("/tmp/a.txt is not a folder"), "io", 1),
            row(.unknownSource("cloud:x"), was: .io("Unknown source cloud:x"), "io", 1),
            row(
                .notAnswering(path: "/Users/me/Documents/Areas"), was: .notAnswering("/Users/me/Documents/Areas"), "source.not_answering", 1,
                hint: "Ask the person at the Mac to answer the question macOS shows about this folder (a disk that is asleep or a network share answers on its own), then run the command again."),
            row(.nameTaken("Anna"), was: .people(.nameTaken("Anna")), "people.name_taken", 64, hint: "Add --merge to say these faces are Anna too, or pick another name."),
            row(
                .nameInUse("Bob Ray", renaming: "Ann's"),
                was: .query(.invalidArgument("Someone else is already called Bob Ray: pick another name, or say they are one person with `pool people merge 'Ann'\\''s' --into 'Bob Ray'`.")),
                "query.invalid_argument", 64, hint: usage),
            row(.changed, was: .people(.changed), "people.changed", 1, hint: "Run the command again."),
            row(.nothingToUndo, was: .people(.nothingToUndo), "people.nothing_to_undo", 1),
            row(
                .unknownPerson("p9", known: ["Anna"]), was: .query(.unknownName(.person, "p9", known: ["Anna"])), "query.unknown_person", 64,
                hint: "`pool people` lists the names the index knows; spelling counts, case does not."),
            row(.invalid("A name is 1 to 120 characters."), was: .query(.invalidArgument("A name is 1 to 120 characters.")), "query.invalid_argument", 64, hint: usage),
            row(
                .storeUnreadable("people.json: bad"), was: .people(.storeUnreadable("people.json: bad")), "people.store_unreadable", 1,
                hint: "Names and merges live in people.json in pool's data folder. Move the broken file aside to start empty; nothing in the index is lost."),
            row(PeopleError.unwritable("Could not lock people.json"), was: .io("Could not lock people.json"), "io", 1),
            row(PeopleError.locked("people.json is locked by another pool that is not finishing; try again"), was: .io("people.json is locked by another pool that is not finishing; try again"), "io", 1),
            row(FaceModelError.unreadable("pool-face-model.json has no sizes"), was: .model(.loadFailed("pool-face-model.json has no sizes")), "model.load_failed", 1),
            row(FaceModelError.readFailed("Vision could not run"), was: .io("Vision could not run"), "io", 1),
        ]
        let queryRows: [Row] = [
            row(QueryError.empty, was: .query(.emptyQuery), "query.empty", 64, hint: "Pass search text or at least one filter; `pool similar <id>` finds photos like one."),
            row(QueryError.conflict(.screenshotsExcluded), was: .query(.invalidArgument("--screenshot and --no-screenshots exclude each other")), "query.invalid_argument", 64, hint: usage),
            row(
                QueryError.conflict(.durationsCrossed), was: .query(.invalidArgument("--min-duration is above --max-duration, so no video can match")),
                "query.invalid_argument", 64, hint: usage),
            row(
                QueryError.conflict(.aloneWithoutPeople),
                was: .query(.invalidArgument("--alone needs --person: it leaves out photos that show anyone but the people named")), "query.invalid_argument", 64, hint: usage),
            row(QueryError.limitOutOfRange(0), was: .query(.limitOutOfRange(0)), "query.limit_out_of_range", 64, hint: paging),
            row(QueryError.offsetOutOfRange(-1), was: .query(.offsetOutOfRange(-1)), "query.offset_out_of_range", 64, hint: paging),
            row(
                QueryError.fromNotBeforeTo, was: .query(.invalidDate("--from must be before --to: --to is the first day left out.")), "query.invalid_date", 64,
                hint: "Dates are YYYY-MM-DD, in this Mac's time zone; --from is included, --to is not, so --from must be before --to."),
            row(QueryError.blankWord, was: .query(.invalidArgument("--words needs at least one word")), "query.invalid_argument", 64, hint: usage),
            row(QueryError.hybridWithoutRankedText, was: .query(.invalidArgument("--hybrid needs search text and relevance order")), "query.invalid_argument", 64, hint: usage),
            row(
                QueryError.invalidRegion("expected lat,lon, got x"), was: .query(.invalidRegion("expected lat,lon, got x")), "query.invalid_region", 64,
                hint: "A point is lat,lon (41.69,44.80); a box is south,west,north,east; a radius is 150m or 1.5km."),
            row(
                QueryError.invalidAreas("expected a GeoJSON object"), was: .query(.invalidAreas("expected a GeoJSON object")), "query.invalid_areas", 64,
                hint: "Areas are GeoJSON (points, polygons, multipolygons) or CSV lines of lat,lon[,name]."),
        ]
        let fileRows: [Row] = [
            row(PlacesError.downloadFailed("HTTP 404"), was: .places(.downloadFailed("HTTP 404")), "places.download_failed", 1, hint: "Run `pool places install` again."),
            row(
                PlacesError.unverifiedArchive, was: .places(.downloadFailed("POOL_PLACES_URL is not a file, so set POOL_PLACES_SHA256 to the archive's SHA-256")),
                "places.download_failed", 1, hint: "Run `pool places install` again."),
            row(PlacesError.failed("Could not read the place names in /p: gone"), was: .io("Could not read the place names in /p: gone"), "io", 1),
            row(PlacesError.cancelled, was: .cancelled, "cancelled", 130),
            row(ModelError.unknown("nope"), was: .model(.unknown("nope")), "model.unknown", 64, hint: "`pool models` lists them."),
            row(ModelError.notInstalled("siglip2"), was: .model(.notInstalled("siglip2")), "model.not_installed", 1, hint: "Run `pool models install siglip2`, or `pool models use siglip2`."),
            row(ModelError.downloadFailed("offline"), was: .model(.downloadFailed("offline")), "model.download_failed", 1, hint: "Run `pool models install`."),
            row(ModelError.checksumMismatch("image.mlmodelc/weights.bin"), was: .model(.checksumMismatch("image.mlmodelc/weights.bin")), "model.checksum_mismatch", 1, hint: "Run `pool models install`."),
            row(ModelError.unwritable("Could not write /m/.complete-2"), was: .io("Could not write /m/.complete-2"), "io", 1),
            row(ModelError.loadFailed("no text vector"), was: .model(.loadFailed("no text vector")), "model.load_failed", 1),
            row(
                ModelError.conversionFailed("there is no image.mlpackage or image.mlmodelc"), was: .model(.conversionFailed("there is no image.mlpackage or image.mlmodelc")),
                "model.conversion_failed", 1, hint: "Run it again; downloads resume. The converter needs about 10 GB free while it works."),
            row(
                ModelError.invalidArgument("weights in the model folder is a link or a special file; a model folder holds plain files only."),
                was: .query(.invalidArgument("weights in the model folder is a link or a special file; a model folder holds plain files only.")), "query.invalid_argument", 64,
                hint: "`pool <command> --help` lists a command's options; `pool commands --summary` lists every command."),
            row(ModelError.cancelled, was: .cancelled, "cancelled", 130),
        ]
        let rows = coreRows + queryRows + fileRows
        #expect(Set(rows.map(\.label)) == Set(sourceLabels + peopleLabels + faceModelLabels + queryLabels + placesLabels + modelLabels))
        #expect(rows.count == sourceLabels.count + peopleLabels.count + faceModelLabels.count + queryLabels.count + placesLabels.count + modelLabels.count)
        #expect(PoolError(FaceModelError.unreadable("x")).next.map(\.command) == ["pool doctor"])
        // Denied access is fixed in one list in System Settings: the command opens it.
        #expect(PoolError.access(.denied).next.map(\.command) == [#"open "x-apple.systempreferences:com.apple.preference.security?Privacy_Photos""#])
        #expect(PoolError.access(.limited).next == PoolError.access(.denied).next)
        for row in rows {
            // Equal values also give equal message, next and retry safety; code and exit code are spelled out, and a hint where a row names one.
            #expect(row.mapped == row.was, "\(row.label)")
            #expect(row.mapped.code == row.code, "\(row.label)")
            #expect(row.mapped.exitCode == row.exit, "\(row.label)")
            if let hint = row.hint { #expect(row.mapped.hint == hint, "\(row.label)") }
        }
    }

    /// The index, its lock and a pass throw errors of their own; each reaches scripts and agents as the
    /// `PoolError` the same failure was before they had them.
    @Test func everyIndexErrorReportsWhatItDidBefore() {
        // A case a switch leaves out is labelled "unknown", which is in no row; a label missing from the rows fails.
        func label(_ error: IndexError) -> String {
            switch error {
            case .storage: "storage"
            case .newerIndex: "newerIndex"
            case .indexerRunning: "indexerRunning"
            case .io: "io"
            case .cancelled: "cancelled"
            case .unknownName(let name, _, _): "unknownName.\(name)"
            case .ambiguousAlbum: "ambiguousAlbum"
            @unknown default: "unknown"
            }
        }
        let rows: [(error: IndexError, was: PoolError, code: String, exit: Int32)] = [
            (.storage("disk I/O error"), .storage("disk I/O error"), "storage", 1),
            (.newerIndex, .newerIndex, "storage.newer_version", 1),
            (.indexerRunning(pid: 42), .indexerRunning(pid: 42), "indexing.busy", 4),
            (.io("Cannot open /i.sqlite.lock"), .io("Cannot open /i.sqlite.lock"), "io", 1),
            (.cancelled, .cancelled, "cancelled", 130),
            (.unknownName(.place, "Tiflis", known: ["Tbilisi"]), .query(.unknownName(.place, "Tiflis", known: ["Tbilisi"])), "query.unknown_place", 64),
            (.unknownName(.category, "Fod", known: ["Food"]), .query(.unknownName(.category, "Fod", known: ["Food"])), "query.unknown_category", 64),
            (.unknownName(.album, "Trps", known: []), .query(.unknownName(.album, "Trps", known: [])), "query.unknown_album", 64),
            (.unknownName(.event, "7", known: []), .query(.unknownName(.event, "7", known: [])), "query.unknown_event", 64),
            (.unknownName(.source, "x", known: ["photos"]), .query(.unknownName(.source, "x", known: ["photos"])), "query.unknown_source", 64),
            (.ambiguousAlbum("Trips", ids: ["a", "b"]), .change(.ambiguousAlbum("Trips", ids: ["a", "b"])), "change.ambiguous_album", 64),
        ]
        let labels = ["storage", "newerIndex", "indexerRunning", "io", "cancelled", "ambiguousAlbum"] + IndexError.Name.allCases.map { "unknownName.\($0)" }
        #expect(Set(rows.map { label($0.error) }) == Set(labels))
        for row in rows {
            let mapped = PoolError(row.error)
            #expect(mapped == row.was, "\(label(row.error))")
            #expect(PoolError.wrap(row.error) == mapped)
            #expect(PoolError.loadFailure(row.error) == mapped)
            #expect(mapped.code == row.code, "\(label(row.error))")
            #expect(mapped.exitCode == row.exit, "\(label(row.error))")
        }
        let passRows: [(error: IndexingError<PoolError>, was: PoolError)] = [
            (.index(.newerIndex), .newerIndex),
            (.source(.unreadable("/p is not a folder")), .io("/p is not a folder")),
            (.photoLabeler(.unreadable("gone")), .io("gone")),
            (.screenshotLabeler(.unreadable("no head")), .model(.loadFailed("no head"))),
            (.failed(.model(.notInstalled("siglip2"))), .model(.notInstalled("siglip2"))),
            (.cancelled, .cancelled),
        ]
        for row in passRows { #expect(PoolError(row.error) == row.was) }
    }

    /// A refused query, an areas file that cannot be read, an unknown or missing model and unreadable
    /// place files reach scripts and agents as these `PoolError`s, through the boundary every command uses.
    @Test func queriesPlacesAndModelsReportWhatTheyDid() throws {
        func reported(_ body: () throws -> Void) -> PoolError? {
            do { try body(); return nil } catch { return PoolError.wrap(error) }
        }
        func query(_ change: (inout PhotoQuery) -> Void) -> PhotoQuery {
            var query = PhotoQuery()
            query.texts = ["a dog"]
            change(&query)
            return query
        }
        #expect(reported { try query { $0.kinds = [.screenshot]; $0.excludeScreenshots = true }.requireNoConflicts() }
            == .query(.invalidArgument("--screenshot and --no-screenshots exclude each other")))
        #expect(reported { try query { $0.minimumDuration = .seconds(10); $0.maximumDuration = .seconds(5) }.requireNoConflicts() }
            == .query(.invalidArgument("--min-duration is above --max-duration, so no video can match")))
        #expect(reported { try query { $0.alone = true }.requireNoConflicts() }
            == .query(.invalidArgument("--alone needs --person: it leaves out photos that show anyone but the people named")))
        #expect(reported { _ = try query { $0.limit = 0 }.validated() } == .query(.limitOutOfRange(0)))
        #expect(reported { _ = try query { $0.offset = 100_001 }.validated() } == .query(.offsetOutOfRange(100_001)))
        #expect(reported { _ = try query { $0.from = .distantPast; $0.to = .distantPast }.validated() }
            == .query(.invalidDate("--from must be before --to: --to is the first day left out.")))
        #expect(reported { _ = try query { $0.words = [" "] }.validated() } == .query(.invalidArgument("--words needs at least one word")))
        #expect(reported { _ = try query { $0.texts = []; $0.hybrid = true }.validated() }
            == .query(.invalidArgument("--hybrid needs search text and relevance order")))
        #expect(reported { _ = try query { $0.texts = [] }.validated() } == .query(.emptyQuery))

        #expect(reported { _ = try Coordinate(parsing: "x") } == .query(.invalidRegion("expected lat,lon, got x")))
        #expect(reported { _ = try Coordinate(parsing: "91,0") } == .query(.invalidRegion("91.0,0.0 is not on Earth")))
        #expect(reported { _ = try BoundingBox(parsing: "1,2,3") } == .query(.invalidRegion("expected south,west,north,east, got 1,2,3")))
        #expect(reported { _ = try BoundingBox(parsing: "3,0,1,1") } == .query(.invalidRegion("south must be below north and west left of east")))
        #expect(reported { _ = try AreaFile.csv("lat,lon\nx,y\n", radius: 10) } == .query(.invalidAreas("line 2 is not lat,lon[,name]")))
        #expect(reported { _ = try AreaFile.csv("1,2\n91,0\n", radius: 10) } == .query(.invalidRegion("91.0,0.0 is not on Earth")))
        #expect(reported { _ = try AreaFile.geoJSON(Data("[1]".utf8), radius: 10) } == .query(.invalidAreas("expected a GeoJSON object")))
        #expect(reported { _ = try AreaFile.geoJSON(Data("{".utf8), radius: 10) }?.code == "query.invalid_areas")
        #expect(reported { _ = try AreaFile.geoJSON(Data(#"{"type":"Point","coordinates":[1]}"#.utf8), radius: 10) }
            == .query(.invalidAreas("a position is not [lon, lat]")))
        #expect(reported { _ = try AreaFile.geoJSON(Data(#"{"type":"Polygon","coordinates":[[[0,0],[1,1]]]}"#.utf8), radius: 10) }
            == .query(.invalidAreas("a polygon needs at least three points")))
        let folder = FileManager.default.temporaryDirectory.appending(path: "pool-areas-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let empty = folder.appending(path: "empty.csv")
        try Data().write(to: empty)
        #expect(reported { _ = try AreaFile.collection(empty, defaultRadius: 10) } == .query(.invalidAreas("no points or polygons in empty.csv")))
        let missing = reported { _ = try AreaFile.collection(folder.appending(path: "gone.csv"), defaultRadius: 10) }
        #expect(missing?.code == "query.invalid_areas" && missing?.message.hasPrefix("Invalid areas file: cannot read \(folder.path)/gone.csv: ") == true)

        #expect(reported { _ = try SearchModel.named("nope") } == .model(.unknown("nope")))
        #expect(reported { try Models.activate() } == .model(.notInstalled("siglip2")))
        let places = reported { _ = try Places.load() }
        #expect(places?.code == "io" && places?.message.hasPrefix("Could not read the place names in \(Places.directory.path): ") == true)
    }

    /// Another place archive comes in as parameters: one on the network needs its hash, and a file
    /// that fails the hash it was given is refused before anything is unpacked.
    @Test func anotherPlaceArchiveIsCheckedBeforeItIsUnpacked() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "pool-places-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let places = folder.appending(path: "Places"), downloader = CannedDownloader()
        await #expect(throws: PlacesError.unverifiedArchive) {
            try await Places.install(in: places, archive: URL(string: "https://places.test/pool-places.tar.xz"), downloader: downloader)
        }
        let archive = folder.appending(path: "pool-places.tar.xz")
        try Data("not an archive".utf8).write(to: archive)
        await #expect(throws: PlacesError.downloadFailed("the archive failed verification")) {
            try await Places.install(in: places, archive: archive, sha256: "00", downloader: downloader)
        }
        #expect(!Places.isInstalled(in: places) && downloader.requests.isEmpty)
    }

    /// The guide promises `{code, message, hint, retrySafe}`: an agent reads the hint for the fix.
    @Test func everyCodeCarriesAHint() {
        for error in PoolError.catalog {
            #expect(error.hint?.isEmpty == false, "\(error.code) has no hint")
        }
    }

    @Test func aLimitAndAnOffsetOutOfRangeSayTheirBoundsAndTheNumberGiven() {
        #expect(PoolError.query(.limitOutOfRange(-5)).message == "--limit must be 1 to 10000; got -5.")
        #expect(PoolError.query(.offsetOutOfRange(999_999)).message == "--offset must be 0 to 100000; got 999999.")
        #expect(throws: PoolError.query(.offsetOutOfRange(-1))) { try Paging.check(limit: 50, offset: -1) }
        #expect(throws: PoolError.query(.limitOutOfRange(10_001))) { try Paging.check(limit: 10_001, offset: 0) }
    }

    @Test func anIndexingErrorCarriesItsProgressAndNextCommand() throws {
        let envelope = try decode(Output.envelope(.indexing(IndexProgress(total: 10, embedded: 4, failed: 1, located: 2))))
        #expect(envelope["schema"] as? String == "pool.error/1")
        #expect(envelope["success"] as? Bool == false)
        let error = try #require(envelope["error"] as? [String: Any])
        #expect(error["code"] as? String == "indexing")
        #expect(error["retrySafe"] as? Bool == true)
        #expect((error["progress"] as? [String: Any])?["embedded"] as? Int == 4)
        #expect((envelope["next"] as? [[String: Any]])?.compactMap { $0["command"] as? String } == ["pool status"])
    }

    @Test func anUnknownNameSaysWhichListToRead() throws {
        let envelope = try decode(Output.envelope(.query(.unknownName(.place, "X", known: ["Y"]))))
        #expect(envelope["schema"] as? String == "pool.error/1")
        #expect(envelope["success"] as? Bool == false)
        let error = try #require(envelope["error"] as? [String: Any])
        #expect(error["code"] as? String == "query.unknown_place")
        #expect(error["retrySafe"] as? Bool == false)
        #expect(error["progress"] == nil)
        // The close names are a field as well as prose: nobody should have to parse the sentence.
        #expect(error["suggestions"] as? [String] == ["Y"])
        #expect((error["message"] as? String)?.contains("Close: Y") == true)
        #expect((envelope["next"] as? [[String: Any]])?.compactMap { $0["command"] as? String } == ["pool places"])
    }

    @Test func aCommandThatNeedsATerminalPointsAnAgentAtThePlainCommands() throws {
        let envelope = try decode(Output.envelope(.people(.noTerminal)))
        #expect((envelope["error"] as? [String: Any])?["code"] as? String == "people.no_terminal")
        let next = try #require((envelope["next"] as? [[String: Any]])?.compactMap { $0["command"] as? String })
        // The sheet goes to the temporary folder: a `faces.jpg` of the person's in the working folder stays.
        let sheet = URL.temporaryDirectory.appending(path: "pool-faces.jpg").path
        // No placeholder to fill in: naming waits on the person, so the last step is how to do it.
        #expect(next == ["pool people groups --unnamed", "pool people sheet g1 --out \(sheet)", "pool people name --help"])
    }

    @Test func aFolderThatDoesNotAnswerSaysMacOSMayBeAskingAtTheMac() throws {
        let envelope = try decode(Output.envelope(.notAnswering("/Users/me/Documents/Areas")))
        let error = try #require(envelope["error"] as? [String: Any])
        #expect(error["code"] as? String == "source.not_answering")
        #expect(error["message"] as? String == "The folder /Users/me/Documents/Areas did not open within 10 s: most likely macOS is asking at the Mac whether pool may read it, and nobody has answered.")
    }

    @Test func aPassSaysWhichFolderItLeftAsItWasAndWhatThePersonCanDo() throws {
        var summary = IndexSummary(
            sync: [:], embedded: 0, failed: 0, unavailable: 0, fromLocal: 0, fromRemote: 0, encoders: 0, duration: .zero, embeddingDuration: .zero,
            progress: IndexProgress(total: 0, embedded: 0, failed: 0, located: 0),
        )
        #expect(summary.problems.isEmpty && summary.problemNext(retry: "pool index").isEmpty)
        summary.notAnswering = ["folder:/Users/me/Documents/Areas"]
        let problem = try #require(summary.problems.first)
        #expect(summary.problems.count == 1)
        #expect(problem.source == "folder:/Users/me/Documents/Areas")
        #expect(problem.code == "source.not_answering")
        #expect(problem.message == PoolError.notAnswering("/Users/me/Documents/Areas").message)
        #expect(problem.hint == PoolError.notAnswering("/Users/me/Documents/Areas").hint)
        #expect(summary.problemNext(retry: "pool index --read-text").map(\.command) == ["pool index --read-text", "pool sources remove folder:/Users/me/Documents/Areas"])
        // Run without the agreement, a remote describer's job would be refused: the pass alone, as it was set up, is what runs.
        let pass: [String: Bool] = ["--no-icloud": false, "--model": true, "--folder": true, "--json": false]
        let typed = ["index", "--no-icloud", "--describe", "--describer", "gemini", "--screenshot", "--model=metaclip2-b16", "--folder", "~/My Photos", "--accept-upload", "--json"]
        #expect(Argv.rerun(keeping: pass, in: typed) == "pool index --no-icloud --model=metaclip2-b16 --folder '~/My Photos' --json")
        let data = try Output.encoder(writing: ["pool index", "pool sources remove"]).encode(summary.problemNext(retry: "pool index --read-text"))
        let marks = try #require(try JSONSerialization.jsonObject(with: data) as? [[String: Any]]).map { $0["writes"] as? Bool }
        #expect(marks == [true, true])
    }

    @Test func aRefusedLineCarriesWhatWasMeantAndPointsAtTheCommandsOwnHelp() throws {
        let refusal = PoolError.query(.usage("`pool` has no command 'serach'. Did you mean `search`?", suggestions: ["search"]))
        #expect(refusal.code == "query.invalid_argument" && refusal.exitCode == 64)
        // The caller knows which command was typed, so the help it points at is its to add.
        #expect(refusal.next.isEmpty && PoolError.query(.invalidArgument("x")).next.isEmpty)
        let help = Usage.read(["serach"], in: CommandNode("pool", children: [CommandNode("search")])).help
        let envelope = try decode(Output.envelope(refusal, next: [help]))
        #expect((envelope["error"] as? [String: Any])?["suggestions"] as? [String] == ["search"])
        #expect((envelope["next"] as? [[String: Any]])?.compactMap { $0["command"] as? String } == ["pool --help"])
        // An error with nothing close leaves the field out.
        #expect((try decode(Output.envelope(.query(.invalidArgument("x"))))["error"] as? [String: Any])?["suggestions"] == nil)
    }

    private func decode(_ json: String) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    }
}
