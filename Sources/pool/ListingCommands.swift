import ArgumentParser
import Foundation
@_spi(PoolCLI) import PoolCLICore

struct EventsCommand: AsyncParsableCommand, NeedsNoPrivacyGrant {
    static let configuration = CommandConfiguration(
        commandName: "events",
        abstract: "Photos grouped into events (a new one after 3 hours without photos or a 30 km move), newest first.",
        discussion: "Filters pick the events holding any matching photo, so `pool events --near 41.7,44.8 --from 2025-06-01` finds the days you were there. Pass an id to `--event` to see everything from it.",
    )

    @OptionGroup var list: ListWord
    @OptionGroup var filters: ListingOptions
    @OptionGroup var output: OutputOptions

    /// An areas file may sit in Documents or on the Desktop.
    var readsGuardedFile: Bool { filters.region.areas != nil }

    func run() async throws {
        let format = output.resolved
        try await runCommand(format: format) { [list, filters] () throws(PoolError) in
            try list.check("pool events")
            var query = try filters.query(for: "pool events")
            let (store, _) = try makeStore()
            query = try store.resolved(query)
            let (events, totalCount) = try fromIndex { () throws(IndexError) in try store.events(query, limit: query.limit, offset: query.offset) }
            let coverage = try fromIndex { () throws(IndexError) in try store.filterCoverage(for: query, listing: .events) }
            let next = events.first.map { [Next("pool search --event \($0.id) --limit 50", why: "Every photo from the first event listed.")] } ?? []
            let more = Next.page(offset: query.offset, shown: events.count, of: totalCount, "events")
            printList("pool.events/1", events, totalCount: totalCount, extra: Resolved(query, coverage: coverage), next: next, more: more, format: format, id: { "\($0.id)" }) {
                let formatter = DateFormatter()
                formatter.dateFormat = "yyyy-MM-dd HH:mm"
                for event in events {
                    let coordinates = event.latitude.map { String(format: "%.4f,%.4f", $0, event.longitude ?? 0) } ?? ""
                    let place: String = event.place.map(Output.terminalSafe) ?? coordinates
                    print("\(event.id)  \(formatter.string(from: event.start))  \(String(event.count).padding(toLength: 5, withPad: " ", startingAt: 0)) \(place)")
                }
                printResolved(query.resolution.resolvedPlaces)
                printCoverage(coverage)
            }
        }
    }
}

struct PlacesCommand: AsyncParsableCommand, NeedsNoPrivacyGrant {
    static let configuration = CommandConfiguration(
        commandName: "places",
        abstract: "Search by place name: install the place data, and list where photos were taken.",
        discussion: """
            Place names and outlines are optional and install only when asked: `pool places install` downloads them once \
            (about \(Places.megabytes) MB) and gives every indexed photo its place in seconds. After that `--place Tbilisi` and \
            `--place Тбилиси` return the photos `pool places` lists under that place, in any language, offline, and a name nothing is filed under (a district such as `--place Kadıköy`, or a town with no photo filed under it yet) filters by its real outline.
            """,
        subcommands: [List.self, Install.self],
        defaultSubcommand: List.self,
    )

    struct Install: AsyncParsableCommand, Writes, NeedsNoPrivacyGrant {
        static let configuration = CommandConfiguration(abstract: "Download place names and outlines once, and give indexed photos their places.")

        @OptionGroup var output: DocumentOptions

        func run() async throws {
            let format = output.resolved
            try await runCommand(format: format) { () throws(PoolError) in
                if !Places.isInstalled {
                    Progress.line("Downloading place data (about \(Places.megabytes) MB, once)")
                    try await Places.install()
                    Progress.finish()
                }
                let (store, embedding) = try makeStore()
                let start = ContinuousClock.now
                let indexer = Indexer(store: store, embedding: embedding)
                let placed = try fromIndexer { () throws(IndexingError<PoolError>) in try indexer.assignPlaces() }
                let seconds = (ContinuousClock.now - start).seconds
                let next = [Next("pool places", why: "Where the photos were taken, most photos first.")]
                guard format == .table else {
                    struct Installed: Encodable { let placed: Int; let seconds: Double; let credit: String }
                    return print(Output.envelope("pool.places.install/1", Installed(placed: placed, seconds: seconds, credit: Places.credit), next: next))
                }
                print("Places are installed. \(placed) located photos got their place in \(String(format: "%.1f", seconds)) s; `pool index` keeps new photos current.")
                print(Places.credit)
                printNext(next)
            }
        }
    }

    struct List: AsyncParsableCommand, NeedsNoPrivacyGrant {
        static let configuration = CommandConfiguration(
            abstract: "The towns and cities photos were taken in, most photos first, for `--place`.",
            discussion: "Filters narrow the list, e.g. `pool places --from 2025-01-01`.",
        )

        @OptionGroup var filters: ListingOptions
        @OptionGroup var output: OutputOptions

        /// An areas file may sit in Documents or on the Desktop.
        var readsGuardedFile: Bool { filters.region.areas != nil }

        func run() async throws {
            let format = output.resolved
            try await runCommand(format: format) { [filters] () throws(PoolError) in
                guard Places.isInstalled else { throw .places(.notInstalled) }
                try await list(filters: filters, format: format)
            }
        }
    }

    static func list(filters: ListingOptions, format: Format) async throws(PoolError) {
        var query = try filters.query(for: "pool places")
        let (store, _) = try makeStore()
        query = try store.resolved(query)
        let (places, totalCount) = try fromIndex { () throws(IndexError) in try store.places(query, limit: query.limit, offset: query.offset) }
        let coverage = try fromIndex { () throws(IndexError) in try store.filterCoverage(for: query, listing: .places) }
        // The full line: a bare name can belong to several places.
        func line(_ place: PhotoStore.PlaceSummary) -> String { [place.name, place.region, place.country].compactMap(\.self).joined(separator: ", ") }
        let next = places.first.map { [Next("pool search --place=\(Argv.quoted(line($0))) --limit 20", why: "Photos taken there; add text to search inside them.")] } ?? []
        let more = Next.page(offset: query.offset, shown: places.count, of: totalCount, "places")
        printList("pool.places/1", places, totalCount: totalCount, extra: Resolved(query, coverage: coverage), next: next, more: more, format: format, id: line) {
            for place in places {
                print("\(String(place.count).padding(toLength: 7, withPad: " ", startingAt: 0))\(Output.terminalSafe(line(place)))")
            }
            printResolved(query.resolution.resolvedPlaces)
            printCoverage(coverage)
        }
    }
}
