import ArgumentParser
import Darwin
import Foundation
import Synchronization
@_spi(PoolCLI) import PoolCLICore
@_spi(PoolCLI) import PoolIndexSQLite
@_spi(PoolCLI) import PoolSearch

struct SearchCommand: AsyncParsableCommand, NeedsNoPrivacyGrant {
    static let configuration = CommandConfiguration(
        commandName: "search",
        abstract: "Find photos by what they show, filtered by date, place and kind.",
        discussion: """
            Give several short wordings of one thing in one search, `pool search "a dog in snow" "a puppy in the snow"`: their \
            average finds more than one long wording. Once `pool index --read-text` has read text in any photo, a search with \
            text ranks by those words and the image together; --no-hybrid ranks by the image alone. Each match carries what the \
            index holds to check it (category, traits, keywords, whether text was read, and the text that matched with --words \
            or when words ranked), and the document says what each --place, --person, --album and --category name was taken for \
            in `resolvedFilters`.
            """,
    )

    @Argument(help: "What the photos show, e.g. \"a person skateboarding\". Give several short wordings: they are averaged, which beats one long wording. Optional when filters are given.")
    var texts: [String] = []

    @OptionGroup var filters: FilterOptions

    @Flag(help: ArgumentHelp(
        "Read dates, places and media kinds out of the one search text and say what was read, with the options that say the same. The search itself stays as typed; English first.",
        discussion: "Only English dates, places the index has photos of and media kinds come back certain; people, text in the photo, exclusions, favourites, styles, sort, auto albums and anything in German or Russian are suggestions. A flag you give wins over what was read."))
    var understand = false

    @Flag(help: "With --understand: search with the certain readings applied, as their options, instead of the text as typed.")
    var applyUnderstood = false

    @OptionGroup var model: ModelOption
    @OptionGroup var output: OutputOptions

    /// An areas file may sit in Documents or on the Desktop.
    var readsGuardedFile: Bool { filters.region.areas != nil }

    func validate() throws {
        guard understand || !applyUnderstood else { throw ValidationError("--apply-understood applies what --understand reads; add --understand.") }
    }

    func run() async throws {
        let format = output.resolved
        try await runCommand(format: format) { [self] () throws(PoolError) in
            let query = try query()
            let (store, embedding) = try makeStore(model: model.model)
            let search = Search(store: store, embedding: embedding)
            guard understand else {
                let query = try ranked(query, by: search)
                let results = try await search.results(for: query)
                return printMatches(results, rows: try search.rows(for: results, query: query), query: query, format: format)
            }
            let text = try Understanding.text(of: texts)
            let understanding = try Understanding(text, store: store, people: try People.current(store: store), literal: query, context: .current())
            let flags = understanding.applicable.flatMap { understanding.flags(for: $0) ?? [] }
            let textAt = Self.textIndex(in: Argv.typed, text: text)
            let applied = Understanding.command(typed: Argv.typed, textAt: textAt, adding: flags, searching: understanding.searchedText)
            let typed = Understanding.command(typed: Argv.typed, textAt: textAt, adding: [], searching: text)
            var effective = query
            var next = [Next]()
            if applyUnderstood {
                // The search runs the command `next` prints, parsed as typed, so a later page replays it exactly.
                let parsed: SearchCommand
                do { parsed = try Self.parse(Array(applied.dropFirst())) } catch {
                    throw .query(.invalidArgument("What was understood does not read back as options: \(applied.map(Argv.quoted).joined(separator: " "))."))
                }
                effective = try parsed.query()
                if !flags.isEmpty { next.append(Next((["pool"] + typed).map(Argv.quoted).joined(separator: " "), why: "Search the words as typed, with nothing read out of them.")) }
            } else if !flags.isEmpty {
                next.append(Next((["pool"] + applied).map(Argv.quoted).joined(separator: " "), why: "Search with what was understood applied: \(flags.joined(separator: " "))."))
            }
            effective = try ranked(effective, by: search)
            let results = try await search.results(for: effective)
            printMatches(
                results, rows: try search.rows(for: results, query: effective), query: effective, format: format,
                understood: understanding.document(applied: applyUnderstood), arguments: applyUnderstood ? applied : nil, more: next)
        }
    }

    /// Where the one search text is in `typed`, the command's words first: the word equal to it that, taken out,
    /// leaves a line the parser reads with no text. An option's value may equal the text, before or after it.
    static func textIndex(in typed: [String], text: String) -> Int? {
        typed.indices.dropFirst().first { index in
            guard typed[index] == text else { return false }
            var rest = Array(typed.dropFirst())
            rest.remove(at: index - 1)
            return (try? parse(rest))?.texts.isEmpty == true
        }
    }

    /// The query the command's text and options make, with nothing read out of the text.
    func query() throws(PoolError) -> PhotoQuery {
        var query = PhotoQuery()
        query.texts = texts.compactMap { $0.trimmingCharacters(in: .whitespaces).nilIfEmpty }
        try filters.apply(to: &query)
        return query
    }

    /// Without --hybrid or --no-hybrid, a text search ranks by words too once the index holds read text.
    func ranked(_ query: PhotoQuery, by search: Search) throws(PoolError) -> PhotoQuery {
        filters.ranking.hybrid == nil ? try search.rankedByWordsWhenRead(query) : query
    }
}

struct SimilarCommand: AsyncParsableCommand, NeedsNoPrivacyGrant {
    static let configuration = CommandConfiguration(
        commandName: "similar",
        abstract: "Find photos that look like a library photo.",
        discussion: "Scores compare photo with photo, so they run far higher than a text search's (about 0.5 to 1 against about 0 to 0.2): never carry a --min-score from one to the other.",
    )

    @Argument(help: "The id of a library photo.")
    var id: String

    @OptionGroup var filters: FilterOptions
    @OptionGroup var model: ModelOption
    @OptionGroup var output: OutputOptions

    /// An areas file may sit in Documents or on the Desktop.
    var readsGuardedFile: Bool { filters.region.areas != nil }

    func run() async throws {
        let format = output.resolved
        try await runCommand(format: format) { [id, filters, model] () throws(PoolError) in
            var query = PhotoQuery()
            query.similarTo = id
            try filters.apply(to: &query)
            let (store, embedding) = try makeStore(model: model.model)
            let search = Search(store: store, embedding: embedding)
            let results = try await search.results(for: query)
            printMatches(results, rows: try search.rows(for: results, query: query), query: query, format: format)
        }
    }
}

struct ShowCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "show", abstract: "Print what the index knows about photos.")

    @Argument(help: ArgumentHelp("Photo ids, or `-` to read them from stdin, one a line.", valueName: "ids"))
    var ids: [String]

    @OptionGroup var output: OutputOptions

    func run() async throws {
        let format = output.resolved
        try await runCommand(format: format) { [ids] () throws(PoolError) in
            let ids = try Argv.photoIDs(ids)
            let (store, _) = try makeStore()
            let records = try fromIndex { () throws(IndexError) in try store.records(ids: ids) }
            let missing = try Self.missing(ids, found: records.map(\.id))
            if !missing.isEmpty { printError("note: \(missing.count) of \(Set(ids).count) ids are not in the index: \(Output.terminalSafe(missing.joined(separator: ", ")))\n") }
            guard format == .json else {
                let results = SearchResults(
                    matches: records.map { Match(photo: $0, score: nil, area: nil) },
                    totalCount: records.count, hasMore: false, coverage: try fromIndex { () throws(IndexError) in try store.progress() }, partial: false,
                )
                return printMatches(results, format: format)
            }
            let membership = try store.membership(ids: ids)
            struct Missing: Encodable { let missing: [String]? }
            print(Output.list(
                "pool.show/1", records.map { Details(record: $0, membership: membership[$0.id] ?? .init()) },
                extra: Missing(missing: missing.isEmpty ? nil : missing)))
        }
    }

    /// The ids the index does not hold; `not_found` only when it holds none of them, so one photo gone
    /// since the search costs only that photo.
    static func missing(_ ids: [String], found: [String]) throws(PoolError) -> [String] {
        let missing = Set(ids).subtracting(found).sorted()
        guard missing.count < Set(ids).count else { throw .notFound(missing) }
        return missing
    }

    /// A result row plus everything else the index holds about the photo.
    struct Details: Encodable {
        let record: PhotoRecord
        let membership: PhotoStore.Membership

        enum Key: String, CodingKey {
            case source, width, height, traits, creator, contentType, caption, keywords, rating, addedDate, modificationDate
            case albums, people, category, hasText, described
        }

        func encode(to encoder: any Encoder) throws {
            try MatchRow(record).encode(to: encoder)
            var container = encoder.container(keyedBy: Key.self)
            try container.encode(record.source, forKey: .source)
            try container.encode(record.pixelWidth, forKey: .width)
            try container.encode(record.pixelHeight, forKey: .height)
            try container.encode(record.traits.labels, forKey: .traits)
            try container.encodeIfPresent(record.creator, forKey: .creator)
            try container.encodeIfPresent(record.contentType, forKey: .contentType)
            try container.encodeIfPresent(record.caption, forKey: .caption)
            try container.encode(record.keywords, forKey: .keywords)
            try container.encodeIfPresent(record.rating, forKey: .rating)
            try container.encodeIfPresent(record.addedDate, forKey: .addedDate)
            try container.encodeIfPresent(record.modificationDate, forKey: .modificationDate)
            try container.encode(membership.albums, forKey: .albums)
            try container.encode(membership.people, forKey: .people)
            try container.encodeIfPresent(membership.category, forKey: .category)
            try container.encode(membership.hasText, forKey: .hasText)
            try container.encode(membership.described, forKey: .described)
        }
    }
}

struct SheetCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "sheet",
        abstract: "Render up to 48 photos into one labelled contact sheet.",
    )

    @Argument(help: ArgumentHelp("Photo ids, in the order to label them, or `-` to read them from stdin, one a line.", valueName: "ids"))
    var ids: [String]

    @Option(help: ArgumentHelp("Where to write the JPEG.", valueName: "file.jpg"))
    var out = "pool-sheet.jpg"

    @Option(help: ArgumentHelp("Cell size.", valueName: "pixels"))
    var cell = 320

    @OptionGroup var output: DocumentOptions

    func validate() throws { try requireNumber("--cell", cell, in: 64...1024, takes: "64 to 1024 pixels") }

    func run() async throws {
        let format = output.resolved
        try await runCommand(format: format) { [ids, out, cell] () throws(PoolError) in
            let ids = try Argv.photoIDs(ids)
            let (store, _) = try makeStore()
            let url = URL(filePath: (out as NSString).expandingTildeInPath)
            try await Images.contactSheet(ids: ids, store: store, to: url, cell: cell)
            struct Data: Encodable { let path: String; let photos: Int }
            if format == .table { print(url.path) } else { print(Output.envelope("pool.sheet/1", Data(path: url.path, photos: min(ids.count, Images.maximumSheetCount)))) }
        }
    }
}

struct ExportCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "export",
        abstract: "Write a JPEG of each photo (a video gives its poster frame), downloading from iCloud when needed.",
        discussion: "Each file is named for its own photo, and `data.files` lists them in the order of the ids. A photo that cannot be loaded does not stop the rest: it is listed with the reason, in `data.failed` or on stderr. With --no-icloud a photo only in iCloud is listed there as `image.not_on_this_mac` instead of downloaded. An id the index does not hold is refused before anything is written.",
    )

    @Argument(help: ArgumentHelp("Photo ids, or `-` to read them from stdin, one a line.", valueName: "ids"))
    var ids: [String]

    @Option(help: ArgumentHelp("Directory to write into.", valueName: "dir"))
    var out: String?

    // The spelling before --to came to mean a date everywhere.
    @Option(help: .hidden)
    var to: String?

    @Option(help: ArgumentHelp("Long side.", valueName: "pixels"))
    var size = 2048

    @Flag(name: .customLong("no-icloud"), help: "Export only photos already on this Mac; one only in iCloud is listed as not exported.")
    var noICloud = false

    @OptionGroup var output: DocumentOptions

    func validate() throws { try requireNumber("--size", size, in: 1..., takes: "1 pixel or more") }

    func run() async throws {
        let format = output.resolved
        try await runCommand(format: format) { [ids, out, to, size, noICloud] () throws(PoolError) in
            let ids = try Argv.photoIDs(ids)
            guard let folder = out ?? to else { throw .query(.invalidArgument("Say where to write the copies: --out <dir>.")) }
            let (store, _) = try makeStore()
            let directory = URL(filePath: (folder as NSString).expandingTildeInPath)
            let export = try await Images.export(ids: ids, store: store, to: directory, longSide: size, onThisMacOnly: noICloud) { done, total in
                Progress.line("Exporting \(done) of \(total)")
            }
            Progress.finish()
            if format == .json {
                print(Output.envelope("pool.export/1", export))
            } else {
                export.files.forEach { print($0.path) }
                for failure in export.failed {
                    printError(Output.terminalSafe("Could not load \(failure.id): \(failure.message)") + "\n")
                }
            }
        }
    }
}

struct AreasCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "areas",
        abstract: "The best distinct photos inside each area of a GeoJSON file, written back as GeoJSON.",
        discussion: """
            Areas are GeoJSON points (with --radius or a `radius` property in meters), polygons and \
            multipolygons, or a CSV of lat,lon[,name]. The output is the same GeoJSON with each feature's \
            `properties.pool` holding its count and matches. Give several texts to average wordings; without \
            text the newest photos come first. Near-duplicates of a match are folded and counted in `folded`; \
            `--no-distinct --per-area N` returns every photo inside instead, up to N. Run `pool index --videos --areas FILE` first to judge videos by their \
            best moment.
            """,
    )

    @Argument(help: "A GeoJSON file, or CSV with lat,lon[,name].")
    var file: String

    @Argument(help: "What the photos show. Several are averaged.")
    var texts: [String] = []

    @Option(help: ArgumentHelp("Radius for points without their own `radius` property: 100m, 1.5km.", valueName: "150m"))
    var radius = RegionOptions.defaultRadius

    @Option(help: ArgumentHelp("Matches per area.", valueName: "n"))
    var perArea = 5

    @Option(help: ArgumentHelp("With text: leave out photos scoring below this, so an area without a match shows none.", valueName: "score"))
    var minScore: Double?

    @Flag(inversion: .prefixedNo, help: "Fold near-duplicates (bursts, retakes) so an area's matches differ.")
    var distinct = true

    @Flag(help: ArgumentHelp(
        "Ask Clef whether each pick shows the first text, and keep only those it says do.",
        discussion: "A decision model answers with a probability, so one threshold (0.5) holds for every text. Photos go to the decider's provider: Clef-flash through Ollama on this Mac by default (`pool deciders` lists the others). Rejected picks make room for the next candidates.",
    ))
    var verify = false

    @Option(help: ArgumentHelp("With --verify: which decision model (`pool deciders`); `verify.decider` in the config, else clef-local.", valueName: "id"))
    var decider: String?

    @Flag(help: "Agree that a remote decider uploads the photos it judges to its provider.")
    var acceptUpload = false

    @OptionGroup(title: "Filters") var photos: PhotoFilters

    @Option(help: ArgumentHelp("Write labelled review sheets into this folder.", valueName: "dir"))
    var sheets: String?

    @OptionGroup var model: ModelOption

    enum AreasFormat: String, ExpressibleByArgument, CaseIterable { case geojson, json, ndjson, table }

    @Option(help: ArgumentHelp("Output format: the input GeoJSON with matches added (geojson), one document (json) or one hit a line (ndjson). Defaults to a table on a terminal and GeoJSON when piped.", valueName: "geojson|json|ndjson|table"))
    var format: AreasFormat?

    @Flag(help: "Same as --format json.")
    var json = false

    /// Verifying looks further down each area's ranking, so rejected picks can be replaced.
    static func candidates(_ perArea: Int, verify: Bool) -> Int {
        verify ? min(perArea, .max / 3) * 3 : perArea
    }

    func run() async throws {
        let format = json ? "json" : format?.rawValue ?? (isatty(STDOUT_FILENO) == 1 ? "table" : "geojson")
        let errorFormat: Format = format == "table" ? .table : .json
        let partial = Mutex<Output.PartialAreas?>(nil)
        try await runCommand(format: errorFormat, partial: { partial.withLock { $0 } }) { [file, texts, radius, perArea, minScore, distinct, verify, decider, acceptUpload, photos, sheets, model] () throws(PoolError) in
            guard perArea >= 0 else { throw .query(.invalidArgument("--per-area cannot be negative.")) }
            guard !verify || !texts.isEmpty else { throw .query(.invalidArgument("--verify needs text to ask about.")) }
            let meters = try Distance.meters(radius)
            let collection: AreaCollection
            do throws(QueryError) {
                collection = try AreaFile.collection(URL(filePath: (file as NSString).expandingTildeInPath), defaultRadius: meters)
            } catch {
                throw PoolError(error)
            }
            let (store, embedding) = try makeStore(model: model.model)
            var options = AreaSearch.Options()
            options.texts = texts
            options.perArea = Self.candidates(perArea, verify: verify)
            options.minimumScore = minScore
            options.distinct = distinct
            try photos.apply(to: &options.filters)
            var results = try await AreaSearch(store: store, embedding: embedding).results(collection, options: options)
            if verify {
                let client = try decisionClient(decider, acceptUpload: acceptUpload)
                let answer = await AreaSearch.verify(results, text: texts[0], perArea: perArea, store: store, verifier: ClefVerifier(client: client)) { done, total in
                    Progress.line("Asking \(client.model): \(done) of \(total) areas")
                } paused: { wait in
                    Progress.line("\(client.model) is over its rate limit: waiting \(wait.components.seconds) s")
                }
                Progress.finish()
                if let failure = answer.failure {
                    Self.keep(answer.finished, of: results, format: format, in: partial)
                    throw failure
                }
                results = answer.finished
            }
            if let sheets {
                do throws(PoolError) {
                    try await writeSheets(results, store: store, folder: sheets)
                } catch {
                    Progress.finish()
                    if verify { Self.keep(results, of: results, format: format, in: partial) }
                    throw error
                }
            }
            switch format {
            case "geojson":
                print(AreaSearch.geoJSON(collection, results: results))
            case "json":
                print(Output.list("pool.areas/1", results))
            case "ndjson":
                Self.printHits(results)
            default:
                Self.printRows(results)
                let covered = results.filter { $0.count > 0 }.count
                let matched = results.filter { !$0.matches.isEmpty }.count
                let summary = texts.isEmpty
                    ? "\(covered) of \(results.count) areas have photos inside"
                    : "\(matched) of \(results.count) areas have a match; \(covered) have photos inside"
                printError("\(summary)\n")
            }
        }
    }

    /// Prints what is paid for before the command fails: lines at once, a document as `partial` of the error's.
    private static func keep(_ finished: [AreaResult], of all: [AreaResult], format: String, in partial: borrowing Mutex<Output.PartialAreas?>) {
        guard var part = Output.PartialAreas(finished: finished, of: all) else { return }
        if format == "ndjson" {
            printHits(finished)
            part.items = nil
        } else if format == "table" {
            printRows(finished)
            let missing = part.missing.prefix(10).map { "#\($0)" }.joined(separator: ", ")
            let more = part.missing.count > 10 ? " and \(part.missing.count - 10) more" : ""
            printError("Partial: \(finished.count) of \(part.totalCount) areas finished.\(missing.isEmpty ? "" : " Missing: \(missing)\(more)")\n")
        }
        partial.withLock { [part] in $0 = part }
    }

    private static func printHits(_ results: [AreaResult]) {
        for result in results {
            for (rank, hit) in result.matches.enumerated() {
                struct Row: Encodable { let feature: Int; let name: String?; let rank: Int; let hit: AreaHit }
                print(Output.json(Row(feature: result.feature, name: result.name, rank: rank + 1, hit: hit)))
            }
        }
    }

    private static func printRows(_ results: [AreaResult]) {
        for result in results where result.count > 0 {
            let scores = result.matches.map { hit in
                (hit.score.map { String(format: "%.2f", $0) } ?? hit.kind) + (hit.moment.map { "@\(Int($0.seconds))s" } ?? "")
            }.joined(separator: " ")
            let folded = result.folded > 0 ? ", \(result.folded) folded" : ""
            print("#\(result.feature) \(Output.terminalSafe(result.name ?? ""))  \(result.count) inside\(folded)  \(scores)")
        }
    }

    private func writeSheets(_ results: [AreaResult], store: PhotoStore, folder: String) async throws(PoolError) {
        let directory = URL(filePath: (folder as NSString).expandingTildeInPath)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw .io(error.localizedDescription)
        }
        var ids = [String](), labels = [String](), moments = [String: Duration](), page = 0
        func flush() async throws(PoolError) {
            guard !ids.isEmpty else { return }
            page += 1
            let url = directory.appending(path: "areas-\(page).jpg")
            Progress.line("Rendering \(url.lastPathComponent)")
            try await Images.contactSheet(ids: ids, store: store, to: url, cell: 240, labels: labels, moments: moments)
            ids = []; labels = []; moments = [:]
        }
        for result in results where !result.matches.isEmpty {
            if ids.count + result.matches.count > Images.maximumSheetCount { try await flush() }
            for (rank, hit) in result.matches.enumerated() {
                if ids.count == Images.maximumSheetCount { try await flush() }
                ids.append(hit.id)
                labels.append("#\(result.feature).\(rank + 1) " + (hit.score.map { String(format: "%.2f", $0) } ?? ""))
                if let moment = hit.moment { moments[hit.id] = moment }
            }
        }
        try await flush()
        Progress.finish()
    }
}

struct StatusCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "status", abstract: "Photos access, model and index progress.")

    @OptionGroup var output: DocumentOptions

    func run() async throws {
        let format = output.resolved
        try await runCommand(format: format) { () throws(PoolError) in
            let (store, _) = try makeStore()
            let progress = try fromIndex { () throws(IndexError) in try store.progress() }
            let active = try SearchModel.active
            struct Data: Encodable {
                let access: PhotoLibrarySource.Access; let model: String; let modelInstalled: Bool; let index: IndexProgress
                let indexerPID: Int32?; let frames: PhotoStore.FrameProgress; let creators: PhotoStore.CreatorProgress
                let text: PhotoStore.TextProgress; let described: Int; let faces: PhotoStore.FaceProgress
                let database: String
            }
            let data = Data(
                access: PhotoLibrarySource.access, model: active.id, modelInstalled: active.isInstalled, index: progress,
                indexerPID: IndexLock.holder(for: PhotoStore.defaultURL), frames: try fromIndex { () throws(IndexError) in try store.frameProgress() },
                creators: try fromIndex { () throws(IndexError) in try store.creatorProgress() }, text: try fromIndex { () throws(IndexError) in try store.textProgress() }, described: try fromIndex { () throws(IndexError) in try store.descriptionCount() },
                faces: try fromIndex { () throws(IndexError) in try store.faceProgress() }, database: PhotoStore.defaultURL.path,
            )
            if format == .table {
                print("Photos access: \(data.access.rawValue)")
                print("Model: \(active.name), \(data.modelInstalled ? "installed" : "not installed")")
                print("Index: \(progress.embedded) of \(progress.total) embedded, \(progress.failed) failed, \(progress.located) with a location")
                print("Video frames: \(data.frames.indexed) of \(data.frames.videos) videos, \(data.frames.frames) frames, \(data.frames.unreadable) unreadable (pool index --videos)")
                print("Creator apps: \(data.creators.found) recorded in \(data.creators.read) photos read (pool index --creators)")
                print("Text in photos: \(data.text.withText) with text in \(data.text.read) photos read (pool index --read-text)")
                print("Descriptions: \(data.described) photos (pool index --describe)")
                print("Faces: \(data.faces.faces) in \(data.faces.photosRead) photos read, \(data.faces.grouped) in \(data.faces.groups) groups (pool index --people)")
                print("Indexer: \(data.indexerPID.map { "running (pid \($0))" } ?? "not running")")
                print("Database: \(data.database)")
            } else {
                print(Output.envelope("pool.status/1", data))
            }
        }
    }
}

struct ServiceCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "service",
        abstract: "Keep the index current in the background, across logins and restarts.",
        subcommands: [Install.self, Uninstall.self, Status.self],
        defaultSubcommand: Status.self,
    )

    static let label = "day.pool.index"
    static var plist: URL { URL.homeDirectory.appending(path: "Library/LaunchAgents/\(label).plist") }
    static var log: URL { URL.homeDirectory.appending(path: "Library/Logs/Pool/index.log") }
    static var domain: String { "gui/\(getuid())" }

    enum State { case notLoaded, stopped, running }

    /// The watching indexer keeps its model loaded across passes, so a change of model restarts it.
    static func restartIfLoaded() {
        guard state != .notLoaded else { return }
        guard launchctl(["kickstart", "-k", "\(domain)/\(label)"], quiet: true) != 0 else { return }
        printError("warning: the background indexer could not be restarted and may still use the model it had loaded; `pool service install` starts it again\n")
    }

    static func stop() throws(PoolError) {
        guard launchctl(["bootout", "\(domain)/\(label)"], quiet: true) == 0 else { throw .io("launchctl could not stop \(label)") }
    }

    /// A loaded agent is not necessarily running: one that exited cleanly stays loaded with `state = not running`.
    static var state: State {
        let process = Process()
        process.executableURL = URL(filePath: "/bin/launchctl")
        process.arguments = ["print", "\(domain)/\(label)"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return .notLoaded }
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return .notLoaded }
        // The job's own state is the first `state =` line; nested sections list theirs after it.
        let line = output.split(separator: "\n").lazy.map { $0.trimmingCharacters(in: .whitespaces) }.first { $0.hasPrefix("state = ") }
        // The output's format is not a contract: without a recognisable line a loaded job counts as running.
        return line == nil || line == "state = running" ? .running : .stopped
    }

    struct Install: AsyncParsableCommand, Writes {
        static let configuration = CommandConfiguration(abstract: "Install and start the background indexer.")

        @Option(help: ArgumentHelp("Image encoders. 1 (the Neural Engine) leaves the GPU to the apps you are using.", valueName: "1-3"))
        var encoders = 1

        @OptionGroup var output: DocumentOptions

        /// Refused here, where a person reads it; `pool index` itself runs with 1 to 3 whatever the plist says.
        func validate() throws { try requireNumber("--encoders", encoders, in: 1...3, takes: "1, 2 or 3") }

        func run() async throws {
            let format = output.resolved
            try await runCommand(format: format) { [encoders] () throws(PoolError) in
                guard let executable = Bundle.main.executableURL?.resolvingSymlinksInPath().path else { throw .io("pool could not find its own path") }
                let plist: [String: Any] = [
                    "Label": ServiceCommand.label,
                    "ProgramArguments": [executable, "index", "--watch", "--interval", "600", "--encoders", "\(encoders)", "--format", "json"],
                    "RunAtLoad": true,
                    // Restart after a crash, never after a clean exit.
                    "KeepAlive": ["SuccessfulExit": false],
                    "ThrottleInterval": 30,
                    "ProcessType": "Standard",
                    "StandardOutPath": ServiceCommand.log.path,
                    "StandardErrorPath": ServiceCommand.log.path,
                ]
                do {
                    try FileManager.default.createDirectory(at: ServiceCommand.log.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try FileManager.default.createDirectory(at: ServiceCommand.plist.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: ServiceCommand.plist, options: .atomic)
                } catch {
                    throw .io("The service file could not be written: \(error.localizedDescription)")
                }
                launchctl(["bootout", "\(ServiceCommand.domain)/\(ServiceCommand.label)"], quiet: true)
                // launchd answers a bootout before a running job is gone, and refuses to load its label until it is.
                let deadline = ContinuousClock.now + .seconds(10)
                while ServiceCommand.state != .notLoaded, ContinuousClock.now < deadline {
                    guard (try? await Task.sleep(for: .milliseconds(100))) != nil else { throw .cancelled }
                }
                guard !Task.isCancelled else { throw .cancelled }
                guard launchctl(["bootstrap", ServiceCommand.domain, ServiceCommand.plist.path]) == 0 else {
                    throw .io("launchctl could not start \(ServiceCommand.label)")
                }
                printDone("Installed \(ServiceCommand.label); log: \(ServiceCommand.log.path)", format: format)
            }
        }
    }

    struct Uninstall: AsyncParsableCommand, Writes {
        static let configuration = CommandConfiguration(abstract: "Stop and remove the background indexer.")

        @OptionGroup var output: DocumentOptions

        func run() async throws {
            let format = output.resolved
            try await runCommand(format: format) { () throws(PoolError) in
                try Self.remove(loaded: ServiceCommand.state != .notLoaded, stop: ServiceCommand.stop, plist: ServiceCommand.plist)
                printDone("Removed \(ServiceCommand.label)", format: format)
            }
        }

        /// Stops the agent, then removes its file; a step that fails is the command's failure, never a success.
        static func remove(loaded: Bool, stop: () throws(PoolError) -> Void, plist: URL) throws(PoolError) {
            if loaded { try stop() }
            do {
                try FileManager.default.removeItem(at: plist)
            } catch CocoaError.fileNoSuchFile {
            } catch {
                throw .io("\(plist.path) could not be removed: \(error.localizedDescription)")
            }
        }
    }

    struct Status: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Whether the background indexer is installed and running.")

        @OptionGroup var output: DocumentOptions

        func run() async throws {
            let installed = FileManager.default.fileExists(atPath: ServiceCommand.plist.path)
            let state = ServiceCommand.state
            if output.resolved == .table {
                print("installed: \(installed), loaded: \(state != .notLoaded), running: \(state == .running), log: \(ServiceCommand.log.path)")
            } else {
                struct Service: Encodable { let installed: Bool; let loaded: Bool; let running: Bool; let log: String }
                print(Output.envelope("pool.service/1", Service(installed: installed, loaded: state != .notLoaded, running: state == .running, log: ServiceCommand.log.path)))
            }
        }
    }
}

@discardableResult
func launchctl(_ arguments: [String], quiet: Bool = false) -> Int32 {
    let process = Process()
    process.executableURL = URL(filePath: "/bin/launchctl")
    process.arguments = arguments
    if quiet {
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
    }
    do {
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    } catch {
        return -1
    }
}

struct BenchCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "bench",
        abstract: "Measure thumbnail loading and the encoder on each compute unit.",
        shouldDisplay: false,
    )

    @Option(help: "How many indexed photos to use.")
    var count = 512

    @Flag(help: "Probe where pending photos' thumbnails come from instead: local or iCloud, and how iCloud scales.")
    var lanes = false

    @Flag(help: "Probe videos instead: how many are on this Mac, and what sampling frames costs.")
    var videos = false

    @Option(help: "Compare ways of fetching photos that are only in iCloud: `strategy:short side:at once`, comma-separated, e.g. image:1024:16,resource:1024:16. Each entry downloads --count photos.")
    var icloud: String?

    @Option(help: "Compare face models instead, on a folder with one subfolder of photos per person; only photos with one face count.")
    var faces: String?

    @Option(help: "With --faces: a converted open face model's folder to include, timed on every compute unit. Repeatable.")
    var faceModelFolder: [String] = []

    @Option(help: "Measure background wakes instead: budgets in seconds, comma-separated, 0 for a pass that runs to the end, e.g. 1,2,4,8,0. Indexes --count generated photos into a temp folder with an iPhone's settings.")
    var background: String?

    @OptionGroup var model: ModelOption

    @OptionGroup var output: OutputOptions

    func validate() throws { try requireNumber("--count", count, in: 1..., takes: "1 photo or more") }

    func run() async throws {
        let format = output.resolved
        try await runCommand(format: format) { [count, lanes, videos, icloud, faces, faceModelFolder, background, model] () throws(PoolError) in
            if let background {
                let budgets = try background.split(separator: ",").map { entry throws(PoolError) -> Double in
                    guard let seconds = Double(entry), seconds.isFinite, (0...3600).contains(seconds) else {
                        throw .query(.invalidArgument("--background takes seconds from 0 to 3600, comma-separated; got `\(entry)`."))
                    }
                    return seconds
                }
                guard (1...100_000).contains(count) else { throw .query(.invalidArgument("--count takes 1 to 100000 photos with --background; got \(count).")) }
                let report = try await Benchmark.background(
                    photos: count, budgets: budgets, models: PoolData.directory,
                    scratch: FileManager.default.temporaryDirectory.appending(path: TemporaryFolders.backgroundBench)) { Progress.line($0) }
                Progress.finish()
                print(Output.envelope("pool.bench.background/1", report))
                return
            }
            if let faces {
                let report = try await Benchmark.faces(
                    photos: URL(filePath: (faces as NSString).expandingTildeInPath),
                    modelFolders: faceModelFolder.map { URL(filePath: ($0 as NSString).expandingTildeInPath) }, embedders: macInternals.faces) { Progress.line($0) }
                Progress.finish()
                print(Output.envelope("pool.bench.faces/1", report))
                return
            }
            let (store, embedding) = try makeStore(model: model.model)
            if videos {
                let report = try await Benchmark.videos(count: min(count, 120), store: store, library: macInternals.photoLibrary()) { Progress.line($0) }
                Progress.finish()
                print(Output.json(report))
                return
            }
            if let icloud {
                let plans = try icloud.split(separator: ",").map { entry throws(PoolError) -> Benchmark.ICloudPlan in
                    let parts = entry.split(separator: ":")
                    guard parts.count == 3, let strategy = PhotoLibrarySource.FetchStrategy(rawValue: String(parts[0])),
                        let side = Int(parts[1]), let atOnce = Int(parts[2]), side > 0, atOnce > 0 else {
                        let known = PhotoLibrarySource.FetchStrategy.allCases.map(\.rawValue).joined(separator: ", ")
                        throw .query(.invalidArgument("--icloud takes `strategy:short side:at once` entries (strategies: \(known)); got `\(entry)`."))
                    }
                    return Benchmark.ICloudPlan(strategy: strategy, shortSide: side, atOnce: atOnce)
                }
                let rows = try await Benchmark.iCloud(plans: plans, count: min(count, 256), store: store, library: macInternals.photoLibrary()) { Progress.line($0) }
                Progress.finish()
                print(Output.json(rows))
                return
            }
            if lanes {
                let report = try await Benchmark.lanes(count: min(count, 200), store: store, library: macInternals.photoLibrary()) { Progress.line($0) }
                Progress.finish()
                print(Output.json(report))
                return
            }
            let report = try await Benchmark.run(count: count, store: store, embedding: embedding, library: macInternals.photoLibrary()) { Progress.line($0) }
            Progress.finish()
            if format == .table {
                print("\(report.model) on \(report.device): \(report.images) thumbnails at \(report.imageSide) px")
                print(String(format: "text: first query %.2f s, then %.0f ms each", report.text.firstQuerySeconds, report.text.laterQueryMilliseconds))
                for row in report.imageLoads + report.encoders {
                    let load = row.loadSeconds > 0 ? String(format: "  load %.1f s", row.loadSeconds) : ""
                    print(row.name.padding(toLength: 48, withPad: " ", startingAt: 0) + String(format: "%7.1f photos/s", row.photosPerSecond) + load + "  peak \(row.peakFootprintMB) MB")
                }
            } else {
                print(Output.envelope("pool.bench/1", report))
            }
        }
    }
}

struct LabelCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "label",
        abstract: "Ask a decision model which of your labels fits each photo; one JSON line per photo.",
        discussion: """
            The labels file is JSON, each label with a sentence saying what belongs under it: \
            {"food": "Food or drink is the subject", "pet": "An animal kept at home"}. Each line of output has the photo's id, \
            the chosen label, every label's probability and the tokens billed. Nothing is stored in the index. \
            A remote decider uploads each photo at 640 px, so it needs --accept-upload; scope it with the filters and --limit.
            """,
    )

    @Option(help: ArgumentHelp("The labels: a JSON file of name to description.", valueName: "file.json"))
    var labels: String

    @Option(help: ArgumentHelp("The question put to the model.", valueName: "text"))
    var instructions = "Which label fits the photo best?"

    @Option(help: ArgumentHelp("Which decision model (`pool deciders`); `verify.decider` in the config, else clef-local.", valueName: "id"))
    var decider: String?

    @Flag(help: "Agree that a remote decider uploads the photos it labels to its provider.")
    var acceptUpload = false

    @Option(help: ArgumentHelp("Photos asked about at once.", valueName: "n"))
    var concurrency = 4

    @OptionGroup(title: "Filters") var filters: PhotoFilters
    @OptionGroup var region: RegionOptions
    @OptionGroup var page: PageOptions

    enum Order: String, ExpressibleByArgument, CaseIterable { case newest, oldest }

    @Option(help: ArgumentHelp("Which photos come first.", valueName: "newest|oldest"))
    var sort: Order?

    @Flag(help: "Fold near-duplicates (bursts, retakes) so every photo asked about differs.")
    var distinct = false

    enum LabelFormat: String, ExpressibleByArgument, CaseIterable { case ndjson, json }

    @Option(help: ArgumentHelp("Output format: one photo a line as each is answered (ndjson), or one document at the end (json).", valueName: "ndjson|json"))
    var format = LabelFormat.ndjson

    @Flag(help: "Same as --format json.")
    var json = false

    func run() async throws {
        let asDocument = json || format == .json
        try await runCommand(format: .json) { [labels, instructions, decider, acceptUpload, concurrency, filters, region, page, sort, distinct] () throws(PoolError) in
            let choices: [DecisionClient.Label]
            do {
                let file = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: URL(filePath: (labels as NSString).expandingTildeInPath)))
                choices = file.sorted { $0.key < $1.key }.map { DecisionClient.Label($0.key, $0.value) }
            } catch {
                throw .query(.invalidArgument("The labels file must be JSON of name to description: \(error.localizedDescription)"))
            }
            guard choices.count >= 2 else { throw .query(.invalidArgument("Give at least two labels.")) }
            let client = try decisionClient(decider, acceptUpload: acceptUpload)
            var query = try ListingOptions.query(filters, region, page)
            if let sort { query.sort = sort == .oldest ? .oldest : .newest }
            query.distinct = distinct
            query.allowPartial = true
            let (store, embedding) = try makeStore()
            let photos = try await Search(store: store, embedding: embedding).results(for: query).matches.map(\.photo)
            struct Line: Encodable { let id: String; let label: String?; let probabilities: [String: Double]; let inputTokens: Int?; let error: String? }
            var done = 0, document = [Line]()
            for start in stride(from: 0, to: photos.count, by: 32) {
                if Task.isCancelled { throw .cancelled }
                let page = Array(photos[start..<min(start + 32, photos.count)])
                let images = try await Images.loadAll(page, longSide: DecisionClient.longSide, moments: [:])
                let answers = await withTaskGroup(of: (line: Line, outcome: Outcome).self) { group in
                    var pending = page.makeIterator()
                    func addNext() {
                        guard let photo = pending.next() else { return }
                        let image = images[photo.id]
                        group.addTask {
                            guard let image else { return (Line(id: photo.id, label: nil, probabilities: [:], inputTokens: nil, error: "the photo could not be loaded"), .notLoaded) }
                            do {
                                let reply = try await client.ask(
                                    state: "A photo from a person's own photo library.", photo: image,
                                    questions: ["label": .choice(instructions: instructions, labels: choices)])
                                let answer = reply.answers["label"]
                                return (Line(id: photo.id, label: answer?.choice, probabilities: answer?.probabilities ?? [:], inputTokens: reply.inputTokens, error: nil), .answered)
                            } catch {
                                let failure = PoolError.wrap(error)
                                return (Line(id: photo.id, label: nil, probabilities: [:], inputTokens: nil, error: failure.message), .failed(failure))
                            }
                        }
                    }
                    for _ in 0..<max(1, concurrency) { addNext() }
                    var answers = [(line: Line, outcome: Outcome)]()
                    for await answer in group {
                        answers.append(answer)
                        addNext()
                    }
                    return answers
                }
                // A stop turns the page's requests into failures; none of them is an answer.
                if Task.isCancelled { throw .cancelled }
                if let failure = Self.sharedFailure(answers.map(\.outcome)) { throw failure }
                let lines = answers.map(\.line)
                // With the reader gone no further page is sent to the decider: `pool label … | head` asks for no more.
                if asDocument { document += lines } else if try !printStreamed(lines.map { Output.json($0) + "\n" }.joined()) { break }
                done += page.count
                Progress.line("Labelled \(done) of \(photos.count) photos with \(client.model)")
            }
            Progress.finish()
            if asDocument { print(Output.list("pool.label/1", document)) }
        }
    }

    /// What became of one photo of a page.
    enum Outcome: Equatable {
        case answered, notLoaded, failed(PoolError)
    }

    /// The failure of a decider that failed every photo it was asked about the same way (not running, a key refused),
    /// which would fail the rest too. Photos that could not be loaded were never asked.
    static func sharedFailure(_ outcomes: [Outcome]) -> PoolError? {
        let asked = outcomes.filter { $0 != .notLoaded }
        guard case .failed(let failure) = asked.first, asked.allSatisfy({ $0 == .failed(failure) }) else { return nil }
        return failure
    }
}

struct CategoriesCommand: AsyncParsableCommand, NeedsNoPrivacyGrant {
    static let configuration = CommandConfiguration(
        commandName: "categories",
        abstract: "Auto albums: photos sorted into food, people, nature, documents, and screenshots into music, posts, receipts and more.",
        discussion: "Filled by `pool index` with the default model: screenshots by the screenshot classifier, other photos by the photo classifier. A category shows once it holds five photos its classifier is sure about; search one with --category.",
    )

    @OptionGroup var list: ListWord
    @OptionGroup var page: PageOptions
    @OptionGroup var output: OutputOptions

    func run() async throws {
        let format = output.resolved
        try await runCommand(format: format) { [list, page] () throws(PoolError) in
            try list.check("pool categories")
            let (store, _) = try makeStore(model: SearchModel.siglip2.id)
            let all = try fromIndex { () throws(IndexError) in try store.categories() }
            let (categories, more) = try page.page(of: all, "auto albums")
            let next = categories.prefix(1).map { Next("pool search --category \($0.category) --limit 30", why: "The newest photos in that auto album.") }
            printList("pool.categories/1", categories, totalCount: all.count, next: next, more: more, format: format, id: \.category) {
                for item in categories { print("\(item.category.padding(toLength: 16, withPad: " ", startingAt: 0)) \(item.count)") }
            }
        }
    }
}

struct AlbumsCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "albums",
        abstract: "Albums: list the ones `--album` can filter by, and make, rename, fill and delete albums in Photos.",
        subcommands: [List.self, Create.self, Rename.self, Add.self, Remove.self, Move.self, Delete.self],
        defaultSubcommand: List.self,
    )

    struct List: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "The albums `--album` can filter by, with how many indexed photos each holds.")

        @OptionGroup var page: PageOptions
        @OptionGroup var output: OutputOptions

        func run() async throws { try await AlbumsCommand.list(page: page, format: output.resolved) }
    }

    static func list(page: PageOptions, format: Format) async throws {
        try await runCommand(format: format) { () throws(PoolError) in
            let (store, _) = try makeStore()
            let all = try fromIndex { () throws(IndexError) in try store.albums() }.filter { !$0.kind.isPerson }
            let (collections, more) = try page.page(of: all, "albums")
            let next = Next.albumSearch(in: collections).map { [$0] } ?? []
            printList("pool.albums/1", collections, totalCount: all.count, next: next, more: more, format: format, id: \.id) {
                for collection in collections {
                    let count = String(collection.count).padding(toLength: 6, withPad: " ", startingAt: 0)
                    let kind = collection.kind.rawValue.padding(toLength: 8, withPad: " ", startingAt: 0)
                    print("\(count)\(kind)\(Output.terminalSafe(collection.title))")
                }
            }
        }
    }
}

struct SourcesCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "sources",
        abstract: "List, add or remove the sources the index reads.",
        subcommands: [List.self, Add.self, Remove.self],
        defaultSubcommand: List.self,
    )

    struct List: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Print every source id.")

        @OptionGroup var page: PageOptions
        @OptionGroup var output: OutputOptions

        func run() async throws {
            let format = output.resolved
            try await runCommand(format: format) { [page] () throws(PoolError) in
                let (store, _) = try makeStore()
                struct Source: Encodable { let id: String }
                let all = try fromIndex { () throws(IndexError) in try store.sources() }.map(Source.init)
                let (sources, more) = try page.page(of: all, "sources")
                printList("pool.sources/1", sources, totalCount: all.count, more: more, format: format, id: \.id) {
                    for source in sources { print(Output.terminalSafe(source.id)) }
                }
            }
        }
    }

    struct Add: AsyncParsableCommand, Writes {
        static let configuration = CommandConfiguration(
            abstract: "Add a folder of images and videos as a source; the next `pool index` reads it.",
            discussion: """
                `pool index` adds the Photos library as a source only when the index has no source yet: once a folder is added first, the index reads that folder alone. `pool index --folder <dir>` adds a folder and indexes in one go. \
                A folder in Documents, Desktop or Downloads may bring up macOS's question whether pool may read it: a folder that does not \
                open within \(FolderSource.answerLimit.components.seconds) s is refused with source.not_answering and not added.
                """,
        )

        @Argument(help: ArgumentHelp("The folder.", valueName: "folder"))
        var folder: String

        @OptionGroup var output: DocumentOptions

        func run() async throws {
            let format = output.resolved
            try await runCommand(format: format) { [folder] () async throws(PoolError) in
                let source: FolderSource
                do throws(SourceError) {
                    source = try FolderSource(root: URL(filePath: (folder as NSString).expandingTildeInPath))
                    // Before the source is kept: a folder macOS holds must not leave every later pass waiting on it.
                    try await source.requireAnswer()
                } catch {
                    throw Task.isCancelled ? .cancelled : PoolError(error)
                }
                // Ctrl-C while macOS asked: the open goes on, so the answer may still come in time.
                guard !Task.isCancelled else { throw .cancelled }
                let (store, _) = try makeStore()
                let isNew = try !fromIndex { () throws(IndexError) in try store.sources() }.contains(source.id)
                try fromIndex { () throws(IndexError) in try store.addSource(source.id) }
                printDone(isNew ? "Added \(source.id); nothing of it is indexed yet." : "\(source.id) is a source already.", format: format, next: [
                    Next("pool index", why: "Reads the folder and embeds its photos; safe to stop and run again."),
                ])
            }
        }
    }

    struct Remove: AsyncParsableCommand, Writes {
        static let configuration = CommandConfiguration(abstract: "Forget a source and every photo from it.")

        @Argument(help: "A source id from `pool sources`.")
        var id: String

        @OptionGroup var output: DocumentOptions

        func run() async throws {
            let format = output.resolved
            try await runCommand(format: format) { [id] () throws(PoolError) in
                let (store, _) = try makeStore()
                let sources = try fromIndex { () throws(IndexError) in try store.sources() }
                guard sources.contains(id) else { throw .query(.unknownName(.source, id, known: sources)) }
                // An indexer mid-pass would go on saving photos of the source that is going away.
                let lock = try fromIndex { () throws(IndexError) in try IndexLock(for: PhotoStore.defaultURL) }
                let removed = try fromIndex { () throws(IndexError) in try store.removeSource(id) }
                withExtendedLifetime(lock) { }
                if format == .table {
                    print("Removed \(removed) photos from \(Output.terminalSafe(id))")
                } else {
                    struct Removed: Encodable { let source: String; let photos: Int }
                    print(Output.envelope("pool.sources.remove/1", Removed(source: id, photos: removed)))
                }
            }
        }
    }
}

struct PermissionsCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "permissions",
        abstract: "Check or request Photos access.",
        subcommands: [Status.self, Request.self],
        defaultSubcommand: Status.self,
    )

    struct Status: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Print the Photos access state.")

        @OptionGroup var output: DocumentOptions

        func run() async throws {
            let access = PhotoLibrarySource.access.rawValue
            if output.resolved == .table {
                print(access)
            } else {
                struct Permissions: Encodable { let access: String }
                print(Output.envelope("pool.permissions/1", Permissions(access: access)))
            }
        }
    }

    struct Request: AsyncParsableCommand, Writes {
        static let configuration = CommandConfiguration(abstract: "Show the system Photos prompt when access was never decided.")

        @OptionGroup var output: DocumentOptions

        func run() async throws {
            let format = output.resolved
            try await runCommand(format: format) { () throws(PoolError) in
                let access = await PhotoLibrarySource.requestAccess()
                guard access == .authorized else {
                    do throws(SourceError) { return try PhotoLibrarySource().requireAccess() } catch { throw PoolError(error) }
                }
                if format == .table {
                    print(access.rawValue)
                } else {
                    struct Permissions: Encodable { let access: String }
                    print(Output.envelope("pool.permissions/1", Permissions(access: access.rawValue)))
                }
            }
        }
    }
}

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
