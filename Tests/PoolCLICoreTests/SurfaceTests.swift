import ArgumentParser
import Foundation
@_spi(PoolCLI) @testable import pool
@_spi(PoolCLI) @testable import PoolCLICore
import Testing

@Suite(.hermetic) struct UsageTests {
    @Test func theCommandIsTheWordsThatNameOneAndSearchTextIsNeverATypo() {
        #expect(Usage.read(["search", "serach", "--limit", "3"]) == Usage.Reading(path: ["pool", "search"], stray: nil, suggestions: []))
        #expect(Usage.read(["people", "models", "install", "sface"]).command == "pool people models install")
        #expect(Usage.read(["--version"]).path == ["pool"])
        #expect(Usage.read(["people", "--json"]).help.command == "pool people --help")
    }

    @Test func aMistypedCommandIsNamedWithTheCommandsItIsCloseTo() {
        let root = Usage.read(["serach", "a dog"])
        #expect(root.stray == "serach" && root.suggestions == ["search"] && root.command == "pool")
        let nested = Usage.read(["people", "lst"])
        #expect(nested.stray == "lst" && nested.suggestions == ["list"] && nested.help.command == "pool people --help")
        // Nothing close is nothing offered, and a hidden command is never offered.
        #expect(Usage.read(["people", "Anna"]).suggestions.isEmpty)
        #expect(Usage.read(["bnch"]).suggestions.isEmpty)
        #expect(Usage.read(["bench"]).stray == nil)
    }

    /// The walk is over the commands as registered, so it names every one the parser takes.
    @Test func everyRegisteredCommandReadsAsItself() {
        func walk(_ command: any ParsableCommand.Type, path: [String]) {
            #expect(Usage.read(Array(path.dropFirst())) == Usage.Reading(path: path, stray: nil, suggestions: []))
            for child in command.configuration.subcommands { walk(child, path: path + [child._commandName]) }
        }
        walk(Pool.self, path: ["pool"])
    }

    /// A refused line is answered in the format it asked for, read by the parser with every other word left aside.
    @Test func aRefusedLineIsAnsweredInTheFormatItAskedFor() {
        #expect(OutputOptions.wantsText(["search", "--format", "ids", "--limt", "3"]))
        #expect(OutputOptions.wantsText(["serach", "--format=table", "a dog"]))
        #expect(!OutputOptions.wantsText(["search", "--format", "table", "--json", "--bogus"]))
        #expect(!OutputOptions.wantsText(["search", "--format", "json", "--bogus"]))
        #expect(OutputOptions.wantsText(["search", "--format", "table", "--bogus", "--", "--json"]))
        #expect(OutputOptions.wantsText(["search", "x", "--format", "ids", "--bogus", "--format"]))
        #expect(OutputOptions.wantsText(["search", "x", "--format", "ids", "--json=1", "--bogus"]))
    }

    @Test func closeMeansAnEditOrTwoOrTheStartOfTheWord() {
        let names = ["search", "similar", "show", "sheet", "sources", "categories", "permissions"]
        #expect(Usage.nearest("serach", among: names) == ["search"])
        #expect(Usage.nearest("simlar", among: names) == ["similar"])
        #expect(Usage.nearest("cat", among: names) == ["categories"])
        #expect(Usage.nearest("perm", among: names) == ["permissions"])
        #expect(Usage.nearest("bogus", among: names).isEmpty)
        #expect(Usage.nearest("", among: names).isEmpty)
        #expect(Usage.distance("limt", "limit") == 1 && Usage.distance("serach", "search") == 1 && Usage.distance("json", "from") == 3)
    }

    @Test func anOptionTheParserOffersIsKeptOnlyWhenItIsClose() {
        let close = Usage.option(in: "Unknown option '--limt'. Did you mean '--limit'?")
        #expect(close.message == "Unknown option '--limt'. Did you mean '--limit'?" && close.suggestions == ["--limit"])
        let far = Usage.option(in: "Unknown option '--bogus'. Did you mean '--words'?")
        #expect(far.message == "Unknown option '--bogus'." && far.suggestions.isEmpty)
        let other = Usage.option(in: "Missing expected argument '<ids> ...'")
        #expect(other.message == "Missing expected argument '<ids> ...'" && other.suggestions.isEmpty)
    }
}

@Suite(.hermetic) struct CatalogTests {
    /// The parser's description of a small tool, in the shape `--experimental-dump-help` gives.
    private func tool() throws -> JSONValue {
        func option(_ name: String, value: String? = nil, section: String? = nil, shown: Bool = true) -> String {
            let kind = value == nil ? "flag" : "option"
            let title = section.map { #","sectionTitle":"\#($0)""# } ?? ""
            return #"{"kind":"\#(kind)","preferredName":{"kind":"long","name":"\#(name)"},"shouldDisplay":\#(shown),"valueName":"\#(value ?? name)"\#(title)}"#
        }
        let filters = [option("from", value: "YYYY-MM-DD", section: "Filters"), option("photo", section: "Filters")].joined(separator: ",")
        let json = """
            {"commandName":"pool","abstract":"Root","shouldDisplay":true,"arguments":[\(option("version")),\(option("help"))],"subcommands":[
              {"commandName":"search","abstract":"Find","shouldDisplay":true,"arguments":[
                {"kind":"positional","shouldDisplay":true,"valueName":"texts"},\(filters),\(option("limit", value: "n")),\(option("help"))]},
              {"commandName":"events","abstract":"Events","shouldDisplay":true,"arguments":[\(filters),\(option("sort", value: "order", shown: false)),\(option("limit", value: "n"))]},
              {"commandName":"index","abstract":"Index","shouldDisplay":true,"arguments":[\(filters),\(option("people")),\(option("accept-upload"))]},
              {"commandName":"bench","abstract":"Measure","shouldDisplay":false,"arguments":[]},
              {"commandName":"sources","abstract":"Sources","shouldDisplay":true,"arguments":[],"subcommands":[
                {"commandName":"list","abstract":"List","shouldDisplay":true,"arguments":[\(option("json"))]},
                {"commandName":"remove","abstract":"Remove","shouldDisplay":true,"arguments":[{"kind":"positional","shouldDisplay":true,"valueName":"id"}]}]}
            ]}
            """
        return try JSONDecoder().decode(JSONValue.self, from: Data(json.utf8))
    }

    @Test func everyCommandIsOneLineAndTheSharedFiltersAreListedOnce() throws {
        let summary = CommandCatalog.summary(of: try tool(), writing: ["pool index", "pool sources remove"])
        #expect(summary.commands.map(\.command) == ["pool search", "pool events", "pool index", "pool sources", "pool sources list", "pool sources remove"])
        #expect(summary.filters == ["--from <YYYY-MM-DD>", "--photo"])
        let lines = Dictionary(uniqueKeysWithValues: summary.commands.map { ($0.command, $0) })
        // An option the command hides (it refuses it) is not advertised; help and version never are.
        #expect(lines["pool search"]?.options == ["<texts>", "--limit <n>"] && lines["pool search"]?.filters == true)
        #expect(lines["pool events"]?.options == ["--limit <n>"] && lines["pool events"]?.filters == true)
        #expect(lines["pool sources list"]?.options == ["--json"] && lines["pool sources list"]?.filters == nil)
        #expect(lines["pool sources remove"]?.options == ["<id>"])
    }

    @Test func aLineSaysWhenItsCommandWritesOrCanUpload() throws {
        let summary = CommandCatalog.summary(of: try tool(), writing: ["pool index", "pool sources remove"])
        let lines = Dictionary(uniqueKeysWithValues: summary.commands.map { ($0.command, $0) })
        #expect(lines["pool index"]?.writes == true && lines["pool index"]?.uploads == true)
        #expect(lines["pool sources remove"]?.writes == true && lines["pool sources remove"]?.uploads == nil)
        #expect(lines["pool search"]?.writes == nil && lines["pool search"]?.uploads == nil)
        // Left out rather than false: most commands only read, and the summary is read by the kilobyte.
        let search = try #require(lines["pool search"])
        let json = try #require(try JSONSerialization.jsonObject(with: Data(Output.json(search).utf8)) as? [String: Any])
        #expect(json["writes"] == nil && json["filters"] as? Bool == true)
    }

    @Test func theDocumentTellsAnAgentNotToRunAMarkedNextUnasked() throws {
        let summary = CommandCatalog.summary(of: try tool(), writing: [])
        #expect(summary.rules == CommandCatalog.rules)
        #expect(CommandCatalog.rules.contains { $0.contains("`writes: true`") && $0.contains("ask the person") })
    }

    @Test func theHelpSendsAgentsToTheSummaryFirst() throws {
        // `pool --help` lists this abstract: the full document is more than ten times the summary.
        let abstract = CommandCatalog.abstract
        let summary = try #require(abstract.range(of: "--summary")), full = try #require(abstract.range(of: CommandCatalog.fullSize))
        #expect(summary.lowerBound < full.lowerBound && abstract.contains(CommandCatalog.summarySize))
    }

    @Test func everyErrorCodeComesWithItsExitCodeAndWhetherARetryIsSafe() throws {
        let summary = CommandCatalog.summary(of: try tool(), writing: [])
        #expect(summary.errors.count == PoolError.catalog.count)
        #expect(summary.errors.first { $0.code == "indexing" } == CommandCatalog.ErrorLine(code: "indexing", exitCode: 4, retrySafe: true))
        #expect(summary.errors.first { $0.code == "query.unknown_source" }?.exitCode == 64)
    }
}

@Suite(.hermetic) struct DocumentShapeTests {
    private func decode(_ json: String) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    }

    @Test func aListingKeepsFactsAboutTheWholeBesideItsItems() throws {
        struct Check: Encodable { let name: String }
        struct Report: Encodable { let healthy: Bool }
        let data = try #require(try decode(Output.list("pool.doctor/1", [Check(name: "index")], extra: Report(healthy: true)))["data"] as? [String: Any])
        #expect(data["healthy"] as? Bool == true && data["totalCount"] as? Int == 1)
        #expect((data["items"] as? [[String: Any]])?.first?["name"] as? String == "index")
        let plain = try #require(try decode(Output.list("pool.sources/1", [Check(name: "photos")], totalCount: 3))["data"] as? [String: Any])
        #expect(Set(plain.keys) == ["items", "totalCount"] && plain["totalCount"] as? Int == 3)
    }

    @Test func aPhotoCountIsCalledPhotosWhateverHoldsThem() throws {
        let documents = [
            Output.json(PhotoStore.PlaceSummary(id: 1, name: "Town", region: nil, country: "Georgia", count: 4, latitude: 41, longitude: 44)),
            Output.json(PhotoStore.CategorySummary(category: "Food", count: 4, newest: nil)),
            Output.json(PhotoStore.AlbumSummary(source: "a", id: "1", title: "Trip", kind: .album, count: 4)),
            Output.json(EventSummary(id: 1, start: Date(timeIntervalSince1970: 0), end: Date(timeIntervalSince1970: 1), count: 4, cover: "a")),
            Output.json(AreaResult(feature: 0, name: nil, count: 4, matches: [])),
        ]
        for document in documents {
            let item = try decode(document)
            #expect(item["photos"] as? Int == 4 && item["count"] == nil, "\(document)")
        }
    }

    @Test func aGroupNamesItsPersonAndItsLikenessByIDAndName() throws {
        let named = PeopleDesk.GroupRow(id: "g1", faces: 12, photos: 12, person: "Anna", personID: "p1", suggested: false, ignored: false, looksLike: nil)
        #expect(try decode(Output.json(named))["person"] as? [String: String] == ["id": "p1", "name": "Anna"])
        let unnamed = PeopleDesk.GroupRow(
            id: "g2", faces: 8, photos: 8, person: nil, personID: nil, suggested: false, ignored: false,
            looksLike: People.Likeness(person: "p1", name: "Anna", similarity: 0.5))
        let item = try decode(Output.json(unnamed))
        #expect(item["person"] == nil)
        let likeness = try #require(item["looksLike"] as? [String: Any])
        #expect(likeness["person"] as? [String: String] == ["id": "p1", "name": "Anna"] && likeness["similarity"] as? Double == 0.5)
    }
}

@Suite(.hermetic) struct NextTests {
    /// The commands that write, as the executable hands them to the encoder from its `Writes` commands.
    private let writing: Set<String> = ["pool service install", "pool permissions request", "pool places install", "pool people name"]

    private func marks(_ next: [Next]) throws -> [Bool?] {
        let data = try Output.encoder(writing: writing).encode(next)
        let entries = try #require(try JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        return entries.map { $0["writes"] as? Bool }
    }

    @Test func aNextThatChangesSomethingOrNeedsThePersonAtTheMacSaysSo() throws {
        let next = [
            Next("pool service install", why: "Keeps the index current in the background."),
            Next("pool permissions request", why: "Shows the Photos prompt."),
            Next(#"open "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles""#, why: "Opens Full Disk Access."),
            Next("pool people name g12 \(Argv.quoted("Anna"))", why: "Names the group."),
            Next("pool status", why: "Shows indexing progress."),
            Next("pool search --album=install --limit 20", why: "Lists those photos."),
            Next("pool people groups --unnamed", why: "The groups nobody has named."),
            Next("pool service install --help", why: "The options it takes."),
            Next("pool people name g12 \(Argv.quoted("Alex --help Team")) --merge", why: "Says these faces are that person too."),
            Next("pool people name g12 \(Argv.quoted("Alex --help"))", why: "Names the group."),
        ]
        #expect(try marks(next) == [true, true, true, true, nil, nil, nil, nil, true, true])
    }

    @Test func anErrorWhoseFixNeedsThePersonMarksIt() throws {
        #expect(try marks(PoolError.access(.notDetermined).next) == [true])
        #expect(try marks(PoolError.access(.denied).next) == [true])
        #expect(try marks(PoolError.places(.notInstalled).next) == [true])
    }

    @Test func anAlbumSearchIsOfferedForAnAlbumThatHoldsPhotos() {
        let empty = PhotoStore.AlbumSummary(source: "a", id: "1", title: "Empty", kind: .album, count: 0)
        let trip = PhotoStore.AlbumSummary(source: "a", id: "2", title: "Trip 2026", kind: .album, count: 4)
        #expect(Next.albumSearch(in: [empty, trip])?.command == "pool search --album=\(Argv.quoted("Trip 2026")) --limit 20")
        #expect(Next.albumSearch(in: [empty]) == nil)
        #expect(Next.albumSearch(in: []) == nil)
    }

    @Test func aPageThatLeavesItemsOutOffersTheCommandForTheRest() {
        #expect(Next.page(offset: 50, shown: 50, of: 198, "places", in: ["places", "--offset", "50"])
            == [Next("pool places --offset 100", why: "The next page of 198 places.")])
        #expect(Next.page(offset: 150, shown: 48, of: 198, "places", in: ["places"]).isEmpty)
        // No page starts past the largest offset, so none is offered there.
        #expect(Next.page(offset: 99_990, shown: 50, of: 200_000, "places", in: ["places"]).isEmpty)
    }
}

/// Ids handed from one command to the next: a folder photo's id is its path, spaces and all.
@Suite(.hermetic) struct PhotoIDTests {
    @Test func aDashReadsOneIDALineFromStdin() throws {
        let piped = "/Users/a/img dir/1.jpg\n/Users/a/img dir/2.jpg\r\n\n/Users/a/odd\u{2028}name.jpg\n"
        #expect(try Argv.photoIDs(["-"]) { piped } == ["/Users/a/img dir/1.jpg", "/Users/a/img dir/2.jpg", "/Users/a/odd\u{2028}name.jpg"])
        #expect(try Argv.photoIDs(["A/L0/001", "B/L0/001"]) { Issue.record("stdin read without a dash"); return "" } == ["A/L0/001", "B/L0/001"])
    }

    @Test func aDashBesideIDsOrOnEmptyStdinIsRefused() {
        #expect(throws: PoolError.self) { try Argv.photoIDs(["-", "A/L0/001"]) { "" } }
        #expect(throws: PoolError.self) { try Argv.photoIDs(["-"]) { "\n" } }
    }
}
