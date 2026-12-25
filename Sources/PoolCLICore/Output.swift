public import Foundation
@_spi(PoolCLI) import PoolIndex
@_spi(PoolCLI) import PoolSearch
@_spi(PoolCLI) import PoolPeople

/// Versioned JSON envelopes; a schema changes only with a new version, except for an added field a reader may ignore.
public enum Output: Sendable {
    /// Every document's encoder. The executable gives it the commands that write (`Next.writingKey`) before it prints anything.
    public static let encoder = encoder(writing: [])

    /// - Parameter writing: the commands that change something, as `pool models use`; a `next` that runs one is marked.
    public static func encoder(writing: Set<String>) -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        // A score that is not a number must not cost the whole document.
        encoder.nonConformingFloatEncodingStrategy = .convertToString(positiveInfinity: "Infinity", negativeInfinity: "-Infinity", nan: "NaN")
        encoder.userInfo[Next.writingKey] = writing
        return encoder
    }

    struct Success<Data: Encodable>: Encodable {
        let schema: String
        let success = true
        let data: Data
        let next: [Next]?
    }

    struct Failure: Encodable {
        struct Body: Encodable {
            let code: String
            let message: String
            let hint: String?
            let retrySafe: Bool
            let suggestions: [String]?
            let progress: IndexProgress?
        }

        let schema = "pool.error/1"
        let success = false
        let error: Body
        let partial: PartialAreas?
        let next: [Next]?
    }

    /// What `pool areas --verify` finished before it failed, as `partial` of the error document: never a result of its own.
    @_spi(PoolCLI) public struct PartialAreas: Sendable, Encodable {
        /// The finished areas, as `data.items` lists them. Nil with ndjson, whose lines came before.
        public var items: [AreaResult]?
        /// The numbers of the features that were not finished.
        public let missing: [Int]
        /// How many areas a complete result has.
        public let totalCount: Int

        /// Nil when nothing was finished.
        public init?(finished: [AreaResult], of all: [AreaResult]) {
            guard !finished.isEmpty else { return nil }
            items = finished
            missing = Set(all.map(\.feature)).subtracting(finished.map(\.feature)).sorted()
            totalCount = all.count
        }
    }

    private struct Listing<Item: Encodable, Extra: Encodable>: Encodable {
        let items: [Item]
        let totalCount: Int
        let extra: Extra?

        enum Key: String, CodingKey { case items, totalCount }

        func encode(to encoder: any Encoder) throws {
            try extra?.encode(to: encoder)
            var container = encoder.container(keyedBy: Key.self)
            try container.encode(items, forKey: .items)
            try container.encode(totalCount, forKey: .totalCount)
        }
    }

    private struct Nothing: Encodable { }

    /// Every listing command's document: the items, and how many there are in all when a limit cut them.
    public static func list<Item: Encodable>(_ schema: String, _ items: [Item], totalCount: Int? = nil, next: [Next] = []) -> String {
        envelope(schema, Listing<Item, Nothing>(items: items, totalCount: totalCount ?? items.count, extra: nil), next: next)
    }

    /// A listing with facts about the whole of it beside `items`: `extra`'s own keys.
    public static func list<Item: Encodable>(_ schema: String, _ items: [Item], totalCount: Int? = nil, extra: some Encodable, next: [Next] = []) -> String {
        envelope(schema, Listing(items: items, totalCount: totalCount ?? items.count, extra: extra), next: next)
    }

    /// `next` names the commands that usually follow, so an agent never has to guess one.
    public static func envelope(_ schema: String, _ data: some Encodable, next: [Next] = []) -> String {
        json(Success(schema: schema, data: data, next: next.isEmpty ? nil : next))
    }

    public static func envelope(_ error: PoolError, next extra: [Next] = []) -> String {
        envelope(error, partial: nil, next: extra)
    }

    @_spi(PoolCLI) public static func envelope(_ error: PoolError, partial: PartialAreas?, next extra: [Next] = []) -> String {
        let next = error.next + extra
        var progress: IndexProgress?
        if case .indexing(let value) = error { progress = value }
        return json(Failure(error: .init(
            code: error.code, message: error.message, hint: error.hint, retrySafe: error.isRetrySafe,
            suggestions: error.suggestions.isEmpty ? nil : error.suggestions, progress: progress,
        ), partial: partial, next: next.isEmpty ? nil : next))
    }

    /// Text from files and the library made safe to print on a terminal (PoolKit's `PeopleNames.terminalSafe`).
    public static func terminalSafe(_ text: String) -> String {
        PeopleNames.terminalSafe(text)
    }

    public static func json(_ value: some Encodable) -> String {
        do {
            return String(decoding: try encoder.encode(value), as: UTF8.self)
        } catch {
            // Every document is pool's own type: an empty one printed as a success would be a lie.
            preconditionFailure("A pool document failed to encode: \(error)")
        }
    }
}

/// A command that usually comes next, and when to run it.
/// Encoded with `writes: true` when running it changes something or needs the person at the Mac,
/// worked out from the commands the encoder was given, so every `next` is marked the same way.
public struct Next: Sendable, Hashable, Codable {
    public var command: String
    public var why: String

    public init(_ command: String, why: String) {
        self.command = command
        self.why = why
    }

    /// The encoder's `Set<String>` of the commands that write, as the commands document lists them.
    public static let writingKey = CodingUserInfoKey(rawValue: "pool.writing")!

    /// True for a command that writes, and for any command that is not pool's, such as opening System Settings for the person.
    /// A command's `--help` (`Usage.Reading.help`) only prints text.
    public static func writes(_ command: String, writing: Set<String>) -> Bool {
        let words = command.split(separator: " ")
        guard words.first == "pool" else { return true }
        // Last and bare: a value that holds `--help` is quoted (`Argv.quoted`), so its words carry the quotes.
        guard words.last != "--help" else { return false }
        var path = "pool"
        for word in words.dropFirst() {
            guard !word.hasPrefix("-") else { break }
            path += " \(word)"
            if writing.contains(path) { return true }
        }
        return false
    }

    /// Where a suggested sheet is written: the temporary folder, so following a suggestion never replaces a file of the person's.
    public static func sheetFile(_ name: String) -> String {
        Argv.quoted(URL.temporaryDirectory.appending(path: name).path)
    }

    /// The command for the page after `shown` items from `offset`, when `total` holds more.
    public static func page(offset: Int, shown: Int, of total: Int, _ noun: String, in arguments: [String] = Argv.typed) -> [Next] {
        // Past the last offset a page may start at, there is no page to offer.
        guard offset + shown < total, Paging.offsets.contains(offset + shown) else { return [] }
        return [Next(Argv.rerun(setting: "--offset", to: "\(offset + shown)", in: arguments), why: "The next page of \(total) \(noun).")]
    }

    /// A search of the first album that holds photos; an empty one would return nothing.
    @_spi(PoolCLI) public static func albumSearch(in albums: [AlbumSummary]) -> Next? {
        albums.first { $0.count > 0 }.map { album in
            // `--album=Title`: a shared album someone else named "--json" must stay a value.
            Next("pool search --album=\(Argv.quoted(album.title)) --limit 20", why: "Lists those photos; add text to search inside them.")
        }
    }

    private enum EncodingKey: String, CodingKey { case command, why, writes }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: EncodingKey.self)
        try container.encode(command, forKey: .command)
        try container.encode(why, forKey: .why)
        // Left out rather than false, as on the commands document.
        if let writing = encoder.userInfo[Self.writingKey] as? Set<String>, Self.writes(command, writing: writing) {
            try container.encode(true, forKey: .writes)
        }
    }
}

/// A filter whose opt-in job has not read every photo, as `data.filterCoverage` lists it.
public struct FilterCoverageRow: Sendable, Hashable, Encodable {
    /// The option as typed.
    public var filter: String
    public var covered: Int
    public var of: Int
    /// The command whose job covers the rest.
    public var job: String

    public init(_ coverage: FilterCoverage) {
        (filter, job) = switch coverage.filter {
        case .words: ("--words", "pool index --read-text")
        case .creator: ("--creator", "pool index --creators")
        case .hybrid: ("--hybrid", "pool index --read-text")
        case .alone: ("--alone", "pool index --people")
        }
        covered = coverage.covered
        of = coverage.of
    }
}

/// A `--place` name taken to mean another spelling or several places, as `data.resolved` lists it.
public struct ResolvedPlaceRow: Sendable, Hashable, Encodable {
    public var filter = "--place"
    public var asked: String
    public var places: [String]

    public init(_ place: ResolvedPlace) {
        asked = place.asked
        places = place.places
    }
}

/// `data` of `pool.search/1`.
public struct SearchDocument: Sendable, Encodable {
    public let matches: [MatchRow]
    public let totalCount: Int
    /// A text or similarity search ranks every photo that passes the filters; only filters make a match set.
    public let ranked: Bool
    public let coverage: IndexProgress
    public let partial: Bool
    public let filterCoverage: [FilterCoverageRow]?
    public let resolved: [ResolvedPlaceRow]?
    public let resolvedFilters: [ResolvedFilterRow]?
    /// What `--understand` read in the search text; absent without it.
    public var understood: UnderstoodDocument?

    public init(_ results: SearchResults, rows: [MatchRow]) {
        matches = rows
        totalCount = results.totalCount
        ranked = rows.contains { $0.score != nil }
        coverage = results.coverage
        partial = results.partial
        filterCoverage = results.filterCoverage.isEmpty ? nil : results.filterCoverage.map(FilterCoverageRow.init)
        resolved = results.resolved.isEmpty ? nil : results.resolved.map(ResolvedPlaceRow.init)
        resolvedFilters = results.resolvedFilters.isEmpty ? nil : results.resolvedFilters.map(ResolvedFilterRow.init)
    }
}

/// What a filter's name was taken for, as `data.resolvedFilters` lists it: every `--place`,
/// `--person`, `--album` and `--category` name, whether or not any photo matched.
public struct ResolvedFilterRow: Sendable, Hashable, Encodable {
    /// The option as typed.
    public var filter: String
    public var asked: String
    /// Places as `pool places` prints them, the person's name, album titles, or the category.
    public var means: [String]
    /// The person's id, or each album's.
    public var ids: [String]?
    /// True when a `--place` name nothing is filed under (a district) was taken for its real outline.
    public var outline: Bool?

    public init(_ resolved: ResolvedFilter) {
        filter = "--" + resolved.filter.rawValue
        asked = resolved.asked
        means = resolved.means
        ids = resolved.ids
        outline = resolved.outline
    }
}

public struct MatchRow: Sendable, Hashable, Codable {
    public var id: String
    public var date: Date?
    /// The same moment on this Mac's clock, which is what `--from` and `--to` compare with.
    public var localDate: String?
    /// The media type: photo, live or video. A screenshot is a photo with `screenshot`, and a screen
    /// recording a video with the `screen-recording` trait: what `--kind` means by those two.
    public var kind: String
    /// Seconds, for videos and Live Photos.
    public var duration: Double?
    public var latitude: Double?
    public var longitude: Double?
    /// Similarity to the search text or photo; with `--hybrid`, still the image's.
    public var score: Double?
    /// With `--hybrid`, the fused value that ordered this photo among the photos with words.
    public var fusion: Double?
    public var area: Int?
    public var areaName: String?
    public var meters: Double?
    /// Seconds into a video where the best-matching frame is.
    public var moment: Double?
    public var favorite: Bool
    public var screenshot: Bool
    /// The event the photo belongs to, for `--event`.
    public var event: Int64?
    /// "Tbilisi, Georgia".
    public var place: String?
    /// What the index holds that helps judge a search result without `pool show`; left out when empty.
    public var category: String?
    public var traits: [String]?
    public var keywords: [String]?
    /// Whether text was read in it; left out until `pool index --read-text` has looked.
    public var hasText: Bool?
    /// With `--words` or `--hybrid`, the piece of its read text that holds the words asked about.
    public var textMatch: String?

    @_spi(PoolCLI) public init(_ match: Match, evidence: PhotoEvidence? = nil) {
        id = match.photo.id
        date = match.photo.creationDate
        localDate = match.photo.creationDate?.formatted(Date.ISO8601FormatStyle(timeZone: .current).timeZoneSeparator(.colon))
        kind = match.photo.kind.rawValue
        duration = match.photo.duration > .zero ? (match.photo.duration.seconds * 10).rounded() / 10 : nil
        latitude = match.photo.location?.latitude
        longitude = match.photo.location?.longitude
        score = match.score.map { ($0 * 10_000).rounded() / 10_000 }
        fusion = match.fusion.map { ($0 * 1_000_000).rounded() / 1_000_000 }
        area = match.area?.index
        areaName = match.area?.name
        meters = match.area?.meters
        moment = match.moment.map { ($0.seconds * 10).rounded() / 10 }
        favorite = match.photo.isFavorite
        screenshot = match.photo.isScreenshot
        event = match.photo.event
        place = match.photo.place
        if let evidence {
            category = evidence.category
            traits = match.photo.traits.labels.isEmpty ? nil : match.photo.traits.labels
            keywords = match.photo.keywords.isEmpty ? nil : match.photo.keywords
            hasText = evidence.hasText
            textMatch = evidence.textMatch
        }
    }

    public init(_ record: PhotoRecord) {
        self.init(Match(photo: record, score: nil, area: nil))
    }
}

extension String {
    /// The form album and person names are compared in: lower case with composed letters.
    var nameKey: String { PeopleNames.key(self) }
}

extension AreaSearch {
    /// The input GeoJSON with each feature's `properties.pool` set to its result.
    @_spi(PoolCLI) public static func geoJSON(_ collection: AreaCollection, results: [AreaResult]) -> String {
        let features: [Any] = zip(collection.features, results).map { data, result in
            var feature = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any]) ?? [:]
            var properties = feature["properties"] as? [String: Any] ?? [:]
            let encoded = (try? Output.encoder.encode(result)).flatMap { try? JSONSerialization.jsonObject(with: $0) }
            if var pool = encoded as? [String: Any] {
                pool["feature"] = nil
                pool["name"] = nil
                properties["pool"] = pool
            }
            feature["properties"] = properties
            return feature
        }
        let root: [String: Any] = ["type": "FeatureCollection", "features": features]
        guard let data = try? JSONSerialization.data(withJSONObject: root, options: [.sortedKeys, .withoutEscapingSlashes]) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }
}

extension DateFormatter {
    /// A date in a format of pool's own, in this Mac's time zone.
    @_spi(PoolCLI) public static func fixed(_ format: String) -> DateFormatter {
        let formatter = DateFormatter()
        // Without it the year is the Mac's calendar's: 2569 for 2026 in the Buddhist one.
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = format
        return formatter
    }
}
