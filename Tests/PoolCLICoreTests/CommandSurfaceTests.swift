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

    @Test func theReviewScreenIsMarkedAsNeedingThePerson() {
        #expect(Pool.writing.contains("pool people review"))
    }

    @Test func aDateIsYearMonthDayWithDashesOnly() throws {
        #expect(throws: PoolError.self) { _ = try Dates.day("2024/06/15") }
        _ = try Dates.day("2024-06-15")
        #expect(!PoolError.query(.emptyQuery).message.contains("image"))
        #expect(!PoolError(QueryError.fromNotBeforeTo).message.hasPrefix("Invalid date"))
    }

    @Test func anEmptySearchOffersWhatCouldFindMore() {
        var results = SearchResults(matches: [], totalCount: 0, hasMore: false, coverage: IndexProgress(total: 20, embedded: 20, failed: 0, located: 0), partial: false)
        results.filterCoverage = [FilterCoverage(filter: .words, covered: 0, of: 20)]
        let next = searchPage(results, rows: [], offset: 0, arguments: ["search", "dog", "--words", "invoice", "--min-score", "2"], understood: nil, more: []).next
        #expect(next.map(\.command) == ["pool index --read-text", "pool search dog --words invoice"])
        // The face pass reads screenshots only when asked to.
        results.filterCoverage = [FilterCoverage(filter: .alone, covered: 0, of: 20)]
        let alone = searchPage(results, rows: [], offset: 0, arguments: ["search", "--person", "me", "--alone", "--screenshot"], understood: nil, more: []).next
        #expect(alone.map(\.command) == ["pool index --people --screenshot"])
    }
}
