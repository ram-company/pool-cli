import ArgumentParser
import Foundation
@_spi(PoolCLI) @testable import pool
@_spi(PoolCLI) @testable import PoolCLICore
import Testing
@_spi(PoolCLI) import PoolIndexSQLite
@_spi(PoolCLI) import PoolCategories

@Suite(.hermetic) struct UnderstandTests {
    let store: PhotoStore
    let search: Search
    /// Monday 30 November 2026, noon, on this Mac's clock: what `--from` and `--to` are read on.
    let context: InterpretationContext = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return InterpretationContext(now: calendar.date(from: DateComponents(year: 2026, month: 11, day: 30, hour: 12))!, calendar: calendar, hemisphere: .northern)
    }()

    init() throws {
        store = try PhotoStore(url: temporaryURL("understand"), signature: "test")
        search = Search(store: store, embedding: EmbeddingService(model: .siglip2))
        var video = record("video", date: Date(timeIntervalSince1970: 1_720_000_000))
        video.kind = .video
        var shot = record("screenshot", date: Date(timeIntervalSince1970: 1_720_000_000))
        shot.isScreenshot = true
        _ = try store.sync([video, shot, record("old", date: Date(timeIntervalSince1970: 1_000)), record("plain", date: Date(timeIntervalSince1970: 1_700_000_000))], source: "a")
        try store.saveCategories([(try #require(try store.rowIDs()["plain"]), PhotoStore.CategoryLabel(category: "receipt", inPool: true, confidence: 0.9, margin: 0.5, zeroShotCategory: nil))], version: "v1")
    }

    private func understanding(_ text: String, literal: PhotoQuery = PhotoQuery()) throws -> Understanding {
        try Understanding(text, store: store, people: try People.current(store: store), literal: literal, context: context)
    }

    /// The pages a search printed before `--understand`, through the same document and `next`.
    @Test(arguments: [["search", "--video", "--limit", "1"], ["search", "--screenshot", "--no-screenshots"], ["search", "--category", "receipt", "--partial"], ["search", "--from", "2020-01-01", "--limit", "1", "--offset", "1"]])
    func withoutUnderstandAPageIsPrintedByteForByteAsBefore(_ arguments: [String]) async throws {
        let command = try SearchCommand.parse(Array(arguments.dropFirst()))
        #expect(!command.understand && !command.applyUnderstood)
        var query: PhotoQuery
        do throws(PoolError) { query = try command.query() } catch {
            // A refused query is refused as before: --understand only adds to what a search prints.
            #expect(error.code == "query.invalid_argument")
            return
        }
        query.allowPartial = true
        let results = try await search.results(for: query)
        let rows = try search.rows(for: results, query: query)
        let page = searchPage(results, rows: rows, query: query, arguments: arguments, understood: nil, more: [])
        // What `printMatches` built before this change, word for word.
        var before = [Next]()
        let shown = query.offset + rows.count
        let document = SearchDocument(results, rows: rows)
        if !rows.isEmpty, results.hasMore {
            before.append(Next(
                Argv.rerun(setting: "--offset", to: "\(shown)", in: arguments),
                why: document.ranked ? "The next page; all \(results.totalCount) photos that pass the filters are ranked, so later pages match less." : "The next page of \(results.totalCount) matches."))
        }
        if results.partial { before.append(Next("pool status", why: "The index is still growing; later searches find more.")) }
        let printed = Output.envelope("pool.search/1", page.document, next: page.next)
        #expect(printed == Output.envelope("pool.search/1", document, next: before))
        #expect(!printed.contains("understood"))
    }

    @Test func aPageOfVideosIsTheSameDocumentToTheByte() async throws {
        var query = try SearchCommand.parse(["--video"]).query()
        query.allowPartial = true
        let results = try await search.results(for: query)
        let page = searchPage(results, rows: try search.rows(for: results, query: query), query: query, arguments: ["search", "--video"], understood: nil, more: [])
        let date = ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: 1_720_000_000))
        #expect(Output.envelope("pool.search/1", page.document, next: page.next)
            == #"{"data":{"coverage":{"embedded":0,"failed":0,"located":0,"total":4},"matches":[{"date":"\#(date)","favorite":false,"id":"video","kind":"video","localDate":"\#(page.document.matches.first?.localDate ?? "")","screenshot":false}],"partial":true,"ranked":false,"totalCount":1},"next":[{"command":"pool status","why":"The index is still growing; later searches find more."}],"schema":"pool.search/1","success":true}"#)
    }

    @Test func certainReadingsComeWithOptionsThatSearchExactlyTheSame() throws {
        let text = "videos of the beach from 2024"
        let understood = try understanding(text)
        let applicable = understood.applicable.map(\.payload)
        #expect(applicable.contains(.kind(.video)) && applicable.contains { if case .dates = $0 { true } else { false } })
        let flags = understood.applicable.flatMap { understood.flags(for: $0) ?? [] }
        #expect(flags == ["--video", "--from", "2024-01-01", "--to", "2025-01-01"])
        let typed = ["search", "--understand", "--apply-understood", text, "--limit", "5"]
        let command = Understanding.command(typed: typed, textAt: SearchCommand.textIndex(in: typed, text: text), adding: flags, searching: understood.searchedText)
        #expect(command == ["search", "--limit", "5", "--video", "--from", "2024-01-01", "--to", "2025-01-01", "beach"])
        // Parsed as typed, the command is the query the readings make: a later page replays it exactly.
        let replayed = try SearchCommand.parse(Array(command.dropFirst())).query()
        let accepted = understood.interpretation.query(accepting: Set(understood.applicable.map(\.id)))
        #expect(replayed.texts == accepted.texts && replayed.kinds == accepted.kinds && replayed.from == accepted.from && replayed.to == accepted.to)
        #expect(replayed.limit == 5 && replayed.offset == 0)
        let paged = Argv.rerun(setting: "--offset", to: "5", in: command)
        #expect(paged == "pool search --limit 5 --video --from 2024-01-01 --to 2025-01-01 beach --offset 5")

        let document = understood.document(applied: true)
        #expect(document.applied && document.searched == "beach" && document.flags == flags)
        #expect(document.candidates.filter { $0.state == .applied }.map(\.filter) == ["kind", "date"])
        let json = Output.json(document)
        #expect(json.contains(#""filter":"date","flags":["--from","2024-01-01","--to","2025-01-01"],"from":"2024-01-01","id":2,"range":[20,29],"state":"applied","text":"from 2024","to":"2025-01-01"}"#))
    }

    @Test func aFlagGivenOnTheCommandWinsOverWhatWasRead() throws {
        var literal = PhotoQuery()
        literal.from = context.calendar.date(from: DateComponents(year: 2020, month: 1, day: 1))
        literal.excludeScreenshots = true
        let understood = try understanding("screenshots from 2024", literal: literal)
        #expect(understood.applicable.isEmpty)
        #expect(Set(understood.document(applied: true).candidates.map(\.state)) == [.overridden])
        // Nothing applies, so the text is searched as typed.
        #expect(understood.searchedText == "screenshots from 2024")
    }

    @Test func onlyEnglishDatesPlacesAndKindsAreCertainAndTheRestCarryTheirOptions() throws {
        let english = try understanding("receipts without people, newest first")
        #expect(english.applicable.isEmpty)
        let rows = english.document(applied: false).candidates
        #expect(rows.allSatisfy { $0.state == .suggested && $0.reason != nil })
        #expect(rows.first { $0.filter == "category" }?.flags == ["--category", "receipt"])
        #expect(rows.first { $0.filter == "not" }?.flags == ["--not", "people"])
        #expect(try understanding("Videos vom Sommer 2024").applicable.isEmpty)
        #expect(try understanding("видео 2024 года").applicable.isEmpty)
    }

    @Test func aReadingThatWouldLeaveNoTextToRankByIsNotApplied() throws {
        var literal = PhotoQuery()
        literal.excludedTexts = ["a selfie"]
        let ranked = try understanding("videos from 2024", literal: literal)
        #expect(ranked.applicable.isEmpty && ranked.searchedText == "videos from 2024")
        #expect(try understanding("videos from 2024").applicable.count == 2)
    }

    @Test func understandReadsExactlyOneText() throws {
        #expect(try Understanding.text(of: ["a dog"]) == "a dog")
        for texts in [[], ["a dog", "a puppy"], ["  "]] {
            #expect(throws: PoolError.query(.invalidArgument("--understand reads one search text; give exactly one."))) { try Understanding.text(of: texts) }
        }
    }

    @Test func theTextKeepsItsPlaceAmongTheOptionsAndAfterATerminator() {
        func command(_ typed: [String], _ text: String, adding flags: [String], searching searched: String?) -> [String] {
            Understanding.command(typed: typed, textAt: SearchCommand.textIndex(in: typed, text: text), adding: flags, searching: searched)
        }
        #expect(command(["search", "--understand", "--", "-30 degrees videos"], "-30 degrees videos", adding: ["--video"], searching: "-30 degrees")
            == ["search", "--video", "--", "-30 degrees"])
        #expect(command(["search", "--understand", "videos"], "videos", adding: ["--video"], searching: nil) == ["search", "--video"])
        // An option's value that equals the text is left alone, after the text as before it.
        #expect(command(["search", "--caption", "videos", "videos", "--understand"], "videos", adding: ["--video"], searching: nil)
            == ["search", "--caption", "videos", "--video"])
        #expect(command(["search", "--understand", "paris", "--place", "paris"], "paris", adding: [], searching: "paris")
            == ["search", "--place", "paris", "paris"])
    }
}
