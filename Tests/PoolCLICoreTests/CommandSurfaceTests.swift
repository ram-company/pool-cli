import ArgumentParser
@_spi(PoolCLI) @testable import pool
@_spi(PoolCLI) import PoolCLICore
import Testing

/// The commands as `pool` registers them, read through their help.
@Suite(.hermetic) struct CommandSurfaceTests {
    /// Every command with the words that run it.
    private func commands() -> [(path: String, type: any ParsableCommand.Type)] {
        var found = [(path: String, type: any ParsableCommand.Type)]()
        func walk(_ command: any ParsableCommand.Type, path: [String]) {
            found.append((path.joined(separator: " "), command))
            for child in command.configuration.subcommands { walk(child, path: path + [child._commandName]) }
        }
        walk(Pool.self, path: ["pool"])
        return found
    }

    private func help(_ command: any ParsableCommand.Type) -> String {
        command.helpMessage(includeHidden: false, columns: 10_000)
    }

    @Test func everyListingTakesALimitAndAnOffset() {
        // These take a listing's formats without listing a library: the photos named on the line, a full screen.
        let exempt: Set = ["pool show", "pool people review"]
        let listings = commands().filter { command in
            command.type.configuration.shouldDisplay && help(command.type).contains("json|ndjson|table|ids") && !exempt.contains(command.path)
        }
        #expect(listings.count > 15)
        for listing in listings {
            let text = help(listing.type)
            #expect(text.contains("--limit <n>") && text.contains("--offset <n>"), "\(listing.path) lists without --limit and --offset")
        }
    }

    /// `--limit -5` reached the parser as an option and came back "Missing value"; now the range check answers.
    @Test func aNegativeLimitOrOffsetIsANumberOutOfRangeAndTheHelpGivesTheBounds() throws {
        let search = try SearchCommand.parse(["dog", "--limit", "-5", "--offset", "-1"])
        #expect(search.filters.page.limit == -5 && search.filters.page.offset == -1)
        #expect(throws: PoolError.query(.limitOutOfRange(-5))) { _ = try search.filters.page.page(of: [1], "photos") }
        let changes = try ChangesCommand.parse(["--offset", "-3"])
        #expect(changes.offset == -3)
        let listings = commands().filter { help($0.type).contains("--limit <n>") && help($0.type).contains("--offset <n>") }
        #expect(listings.count > 15)
        for listing in listings {
            let text = help(listing.type)
            #expect(text.contains("1 to 10000") && text.contains("0 to 100000"), "\(listing.path) gives no bounds for --limit and --offset")
        }
    }

    /// Every text format says a page left items out; stdout keeps the items alone.
    @Test func aCutListingSaysSoOnStderrInEveryTextFormat() {
        let page = [Next("pool places --offset 50", why: "The next page of 198 places.")]
        let next = "next: pool places --offset 50  (The next page of 198 places.)\n"
        #expect(listFooter(shown: 50, of: 198, page: page, format: .table) == "50 of 198 shown\n" + next)
        #expect(listFooter(shown: 50, of: 198, page: page, format: .ids) == next)
        #expect(listFooter(shown: 50, of: 198, page: page, format: .ndjson) == next)
        // The document carries `totalCount` and `next` itself.
        #expect(listFooter(shown: 50, of: 198, page: page, format: .json).isEmpty)
        #expect(listFooter(shown: 198, of: 198, page: [], format: .table).isEmpty)
    }

    @Test func showReturnsTheIDsItFoundAndFailsOnlyWhenItFoundNone() throws {
        #expect(try ShowCommand.missing(["a", "gone"], found: ["a"]) == ["gone"])
        #expect(try ShowCommand.missing(["a"], found: ["a"]).isEmpty)
        #expect(throws: PoolError.notFound(["gone", "lost"])) { try ShowCommand.missing(["lost", "gone"], found: []) }
    }

    @Test func aResultsKindIsItsMediaTypeAndTheHelpSaysWhatAScreenshotIs() {
        let text = help(SearchCommand.self)
        #expect(text.contains("A result's `kind` is its media type (photo, live, video): a screenshot is a photo with `screenshot: true`"))
    }

    @Test func similarAndMinScoreSayTheirScoresAreOnAnotherScale() {
        #expect(help(SimilarCommand.self).contains("never carry a --min-score from one to the other"))
        #expect(help(SearchCommand.self).contains("Drop matches scoring below this, on `pool similar` too."))
    }

    @Test func aSearchLeavesTheRankingOpenUnlessHybridOrNoHybridDecidesIt() throws {
        let plain = try SearchCommand.parse(["dog"])
        #expect(plain.filters.ranking.hybrid == nil)
        #expect(try !plain.query().hybrid)
        #expect(try SearchCommand.parse(["dog", "--hybrid"]).query().hybrid)
        let meaning = try SearchCommand.parse(["dog", "--no-hybrid"])
        #expect(meaning.filters.ranking.hybrid == false)
        #expect(try !meaning.query().hybrid)
        // Where nothing ranks by words it asks for what happens anyway, so a search --understand turned into filters still runs.
        #expect(try !SearchCommand.parse(["--photo", "--no-hybrid"]).query().hybrid)
        #expect(try SearchCommand.parse(["dog", "--no-hybrid", "--sort", "newest"]).query().sort == .newest)
        #expect(throws: PoolError.self) { _ = try EventsCommand.parse(["--no-hybrid"]).filters.query(for: "pool events") }
    }

    @Test(arguments: ["inf", "nan", "1e30", "-1"])
    func aVideoLengthNoVideoCanHaveIsAUsageError(seconds: String) throws {
        for flag in ["--min-duration", "--max-duration"] {
            let command = try SearchCommand.parse(["--video", "\(flag)=\(seconds)"])
            #expect(throws: PoolError.query(.invalidArgument("\(flag) takes a number of seconds from 0."))) { try command.query() }
        }
    }

    @Test func searchAsksForSeveralShortWordingsAndSaysHybridScoresAreNotInOrder() {
        let text = help(SearchCommand.self)
        #expect(text.contains("Give several short wordings: they are averaged, which beats one long wording."))
        #expect(text.contains("`score` stays the image's similarity, so scores are not in order."))
    }

    @Test func theRootHelpSaysHowToTryPoolWithoutTheRealIndexAndPhotosJoinsOnlyAnEmptyIndex() {
        let root = help(Pool.self)
        #expect(root.contains("POOL_DATA") && root.contains("POOL_CONFIG"))
        let add = help(SourcesCommand.Add.self)
        #expect(add.contains("only when the index has no source yet") && !add.contains("from the first `pool index` on"))
    }

    @Test func doctorCallsAnEmptyIndexAWarningAndNamesPhotosItCouldNotRead() {
        let empty = DoctorCommand.indexCheck(IndexProgress(total: 0, embedded: 0, failed: 0, located: 0))
        #expect(empty.status == .warn && empty.next?.command == "pool index")
        let failed = DoctorCommand.indexCheck(IndexProgress(total: 12, embedded: 10, failed: 2, located: 4))
        #expect(failed.status == .ok && failed.detail.hasPrefix("10 photos") && failed.next?.command == "pool index --retry-failures")
        let whole = DoctorCommand.indexCheck(IndexProgress(total: 10, embedded: 10, failed: 0, located: 4))
        #expect(whole.status == .ok && whole.detail.hasPrefix("10 photos") && whole.next == nil)
    }

    /// What the parser says of `line`: nil when it takes it, else its message, as a refused line's error document carries it.
    /// The refusal is `query.invalid_argument`, exit 64.
    private func refusal(_ line: [String]) -> String? {
        do {
            _ = try Pool.parseAsRoot(line)
            return nil
        } catch {
            #expect(Pool.exitCode(for: error) == .validationFailure, "\(line)")
            return Pool.message(for: error)
        }
    }

    /// `pool index --remote-workers=-1` was taken as it stood and ended the pass with a range that could not be made.
    @Test(arguments: [
        ("--remote-workers=-1", "--remote-workers takes 0 to 1024; got -1."),
        ("--remote-workers=1000000000", "--remote-workers takes 0 to 1024; got 1000000000."),
        ("--limit=-1", "--limit takes 0 or more photos; got -1."),
        ("--interval=0", "--interval takes 1 second or more; got 0."),
        ("--interval=-1", "--interval takes 1 second or more; got -1."),
    ])
    func anIndexPassRefusesANumberItCannotRunWith(option: String, message: String) {
        #expect(refusal(["index", option]) == message)
    }

    @Test func anIndexPassTakesTheNumbersAtTheEdgeOfEachRange() {
        #expect(refusal(["index"]) == nil)
        #expect(refusal(["index", "--remote-workers=0", "--encoders=1", "--limit=0", "--interval=1"]) == nil)
        #expect(refusal(["index", "--remote-workers=1024", "--encoders=3"]) == nil)
    }

    /// A service installed with such a number starts `pool index` with it at every login, so the pass must go on.
    /// The arguments are the plist's own: the number is a word of its own, which for `-1` reads like an option.
    @Test(arguments: [0, -1, 4])
    func anIndexPassStillRunsWithAnEncoderCountOutsideOneToThree(encoders: Int) throws {
        let command = try IndexCommand.parse(["--watch", "--interval", "600", "--encoders", "\(encoders)", "--format", "json"])
        #expect(command.encoders == encoders)
    }

    /// A sheet of cells without a size was written and reported as done; a size nothing can hold never came back.
    @Test func theOtherCommandsRefuseASizeOrCountTheyCannotWorkWith() {
        for cell in ["0", "-5", "100000"] {
            #expect(refusal(["sheet", "a", "--cell=\(cell)"]) == "--cell takes 64 to 1024 pixels; got \(cell).")
        }
        #expect(refusal(["sheet", "a"]) == nil)
        for size in ["0", "-1"] {
            #expect(refusal(["export", "a", "--out", "copies", "--size=\(size)"]) == "--size takes 1 pixel or more; got \(size).")
        }
        #expect(refusal(["export", "a", "--out", "copies"]) == nil)
        for count in ["0", "-1"] {
            #expect(refusal(["bench", "--count=\(count)"]) == "--count takes 1 photo or more; got \(count).")
        }
        #expect(refusal(["bench"]) == nil)
        for encoders in ["0", "4"] {
            #expect(refusal(["service", "install", "--encoders=\(encoders)"]) == "--encoders takes 1, 2 or 3; got \(encoders).")
        }
        #expect(refusal(["service", "install"]) == nil)
    }

    /// Options that can only cancel each other, and values outside what an option takes, are refused as the line is read.
    @Test func optionsThatCannotStandTogetherAreRefusedAsTheLineIsRead() {
        #expect(refusal(["search", "--rating", "6"]) == "--rating must be 1 to 5")
        #expect(refusal(["events", "--with-location", "--without-location"]) == "--with-location and --without-location exclude each other")
        #expect(refusal(["search", "--radius", "1km"]) == "--radius is the distance around --near points and --areas; without either it would do nothing.")
        #expect(refusal(["search", "dog", "--apply-understood"]) == "--apply-understood applies what --understand reads; add --understand.")
        #expect(refusal(["search", "--sort", "newest", "--orientation", "square", "--rating", "5", "--near", "1,2", "--radius", "1km"]) == nil)
        for (line, value) in [(["search", "--sort"], "latest"), (["search", "--orientation"], "round"), (["people", "review", "--images"], "sixel")] {
            let message = refusal(line + [value]) ?? ""
            #expect(message.contains("'\(value)' is invalid") && message.contains("Please provide one of"), "\(message)")
        }
    }

    @Test func theReviewScreenIsMarkedAsNeedingThePerson() {
        #expect(Pool.writing.contains("pool people review"))
    }

    @Test func aDateIsYearMonthDayWithDashesOnly() throws {
        #expect(throws: PoolError.self) { _ = try Dates.day("2024/06/15") }
        _ = try Dates.day("2024-06-15")
        #expect(!PoolError.query(.emptyQuery).message.contains("image"))
        #expect(!PoolError(QueryError.fromNotBeforeTo).message.hasPrefix("Invalid date"))
    }

    @Test func anEmptySearchOffersWhatCouldFindMore() throws {
        var results = SearchResults(matches: [], totalCount: 0, hasMore: false, coverage: IndexProgress(total: 20, embedded: 20, failed: 0, located: 0), partial: false)
        results.filterCoverage = [FilterCoverage(filter: .words, covered: 0, of: 20)]
        let typed = ["dog", "--words", "invoice", "--min-score", "2"]
        let next = searchPage(results, rows: [], query: try SearchCommand.parse(typed).query(), arguments: ["search"] + typed, understood: nil, more: []).next
        #expect(next.map(\.command) == ["pool index --read-text", "pool search dog --words invoice"])
        // The face pass reads screenshots only when asked to.
        results.filterCoverage = [FilterCoverage(filter: .alone, covered: 0, of: 20)]
        for scope in [["--screenshot"], ["--kind", "screenshot"]] {
            let typed = ["--person", "me", "--alone"] + scope
            let alone = searchPage(results, rows: [], query: try SearchCommand.parse(typed).query(), arguments: ["search"] + typed, understood: nil, more: []).next
            #expect(alone.map(\.command) == ["pool index --people --screenshot"])
        }
        let text = ["--", "--min-score"]
        #expect(searchPage(results, rows: [], query: try SearchCommand.parse(text).query(), arguments: ["search"] + text, understood: nil, more: []).next.map(\.command) == ["pool index --people"])
    }

    /// An install starts `models time-text` once per compute unit: those are pool's own processes, not uses.
    @Test func theRunsPoolStartsItselfRecordNothing() {
        #expect(!RunRecord.records(["models", "time-text"]))
        #expect(!RunRecord.records(["telemetry", "flush"]))
        #expect(RunRecord.records(["models", "install"]) && RunRecord.records(["search"]))
    }

    /// A command run without the relaunch would ask for Photos or Full Disk Access as the terminal, not as Pool CLI.
    @Test func onlyCommandsThatReadNoPhotosSkipTheRelaunch() throws {
        let reading: Set<String> = ["search", "similar", "events", "places", "categories", "commands", "skill", "config", "keys", "providers", "changes", "telemetry"]
        for (path, type) in commands() {
            let first = path.split(separator: " ").dropFirst().first.map(String.init) ?? ""
            #expect((type is any NeedsNoPrivacyGrant.Type) == (first.isEmpty || reading.contains(first)), "\(path)")
        }
        func owns(_ line: [String]) throws -> Bool { Pool.ownsPrivacyGrants(try Pool.parseAsRoot(line)) }
        for line in [["index"], ["status"], ["people"], ["albums"], ["doctor"], ["show", "a"]] { #expect(try owns(line), "\(line)") }
        for line in [[], ["search", "a dog"], ["places"], ["config"], ["help", "index"], ["search", "--", "--areas"]] { #expect(try !owns(line), "\(line)") }
        for line in [["search", "a dog", "--areas", "~/Documents/spots.csv"], ["events", "--areas=a.csv"], ["places", "--areas", "a.csv"], ["similar", "a", "--areas", "a.csv"]] {
            #expect(try owns(line), "\(line)")
        }
    }
}
