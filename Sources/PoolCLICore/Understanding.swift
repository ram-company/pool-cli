public import Foundation
@_spi(PoolCLI) public import PoolIndexSQLite
@_spi(PoolCLI) import PoolKit
@_spi(PoolCLI) public import PoolSearch
@_spi(PoolCLI) import PoolSearchGrammar

/// What `pool search --understand` reads in its one text: candidates for dates, places, kinds and the rest, each with
/// the flags that say the same, and which of them an explicit flag already decides.
public struct Understanding: Sendable {
    public let interpretation: Interpretation
    /// Certain candidates an explicit flag on the same command decides instead.
    public let overridden: Set<Candidate.ID>
    let calendar: Calendar
    /// `--hybrid`, `--not` and `--min-score` rank against the search text, so a reading may not take all of it.
    let ranksByText: Bool

    /// The one search text `--understand` reads: several wordings are alternatives, which one reading cannot hold.
    public static func text(of texts: [String]) throws(PoolError) -> String {
        guard texts.count == 1, let text = texts.first, !text.trimmingCharacters(in: .whitespaces).isEmpty else {
            throw .query(.invalidArgument("--understand reads one search text; give exactly one."))
        }
        return text
    }

    /// Reads `text` against the places and auto albums the index has photos of and the people `pool people` knows.
    /// `literal` is the query the command's own flags make, which wins over anything read.
    @_spi(PoolCLI) public init(_ text: String, store: PhotoStore, people: People, literal: PhotoQuery, context: InterpretationContext) throws(PoolError) {
        var names = try fromIndex { () throws(IndexError) in try store.queryNames() }
        // Without the place files `--place` is refused, so a place can only be suggested.
        if !Places.isInstalled { names.unplacedPhotos = max(names.unplacedPhotos, 1) }
        var vocabulary = QueryVocabulary(names)
        vocabulary.people = people.people.filter { !$0.isOwner && !$0.hidden }.map { QueryVocabulary.Person(id: $0.id, aliases: [$0.name]) }
        vocabulary.supportsMe = people.people.contains(where: \.isOwner)
        self.init(QueryInterpreter(vocabulary: vocabulary).interpret(text, in: context).limited(to: names, searchesPeople: true), literal: literal, calendar: context.calendar)
    }

    init(_ interpretation: Interpretation, literal: PhotoQuery, calendar: Calendar) {
        self.interpretation = interpretation
        self.calendar = calendar
        ranksByText = literal.hybrid || !literal.excludedTexts.isEmpty || literal.minimumScore != nil
        overridden = Set(interpretation.candidates.filter { $0.confidence == .certain && Self.decided($0.payload, by: literal) }.map(\.id))
    }

    /// The certain candidates no explicit flag decides, each with flags that say exactly the same.
    public var applicable: [Candidate] {
        let candidates = interpretation.candidates.filter { $0.confidence == .certain && !overridden.contains($0.id) && flags(for: $0) != nil }
        guard ranksByText, interpretation.query(accepting: Set(candidates.map(\.id))).texts.isEmpty else { return candidates }
        return []
    }

    /// The text the search ranks by once `applicable` is applied: every other word stays where it was typed.
    public var searchedText: String? { interpretation.query(accepting: Set(applicable.map(\.id))).texts.first }

    /// The options that ask for what a candidate means, or nil when no option says exactly that: a date that does
    /// not fall on midnight in this Mac's time zone, or a clause no filter can express.
    public func flags(for candidate: Candidate) -> [String]? {
        switch candidate.payload {
        case .dates(let from, let to):
            guard from != nil || to != nil else { return nil }
            var flags = [String]()
            for (name, date) in [("--from", from), ("--to", to)] {
                guard let date else { continue }
                guard let day = Self.day(date, in: calendar) else { return nil }
                flags += [name, day]
            }
            return flags
        case .place(let name): return ["--place", name]
        case .person(let id): return ["--person", id]
        // Each kind's flag is its name: --photo, --video, --live, --screenshot, --screen-recording.
        case .kind(let kind): return ["--" + kind.rawValue]
        case .trait(let traits):
            let names: [(PhotoTraits, String)] = [(.portrait, "--portrait"), (.panorama, "--panorama"), (.burst, "--burst"), (.sloMo, "--slo-mo"), (.timelapse, "--timelapse")]
            let flags = names.filter { traits.contains($0.0) }.map(\.1)
            return flags.isEmpty ? nil : flags
        case .textInPhoto(let words): return words.flatMap { ["--words", $0] }
        case .favorites: return ["--favorites"]
        case .excludeScreenshots: return ["--no-screenshots"]
        case .excludedText(let text): return ["--not", text]
        case .sort(let order): return ["--sort", order.rawValue]
        case .category(let name): return ["--category", name]
        case .unsupported: return nil
        }
    }

    /// `pool search` as typed, without `--understand` and `--apply-understood`, with `flags` added and `text` in
    /// place of the one search text: the command that searches exactly what was applied.
    public static func command(typed: [String], text: String, adding flags: [String], searching searched: String?) -> [String] {
        var words = typed.filter { $0 != "--understand" && $0 != "--apply-understood" }
        // The text is the last word that equals it: an option's value comes right after its name, before the text.
        if let index = words.lastIndex(of: text) { words.remove(at: index) }
        let terminator = words.firstIndex(of: "--")
        let options = (terminator.map { Array(words[..<$0]) } ?? words) + flags
        let rest = terminator.map { Array(words[($0 + 1)...]) } ?? []
        guard let searched else { return options + (rest.isEmpty ? [] : ["--"] + rest) }
        return options + (terminator != nil || searched.hasPrefix("-") ? ["--"] + rest + [searched] : [searched])
    }

    /// Whether an explicit flag already decides what this payload would.
    static func decided(_ payload: Candidate.Payload, by literal: PhotoQuery) -> Bool {
        switch payload {
        case .dates: literal.from != nil || literal.to != nil
        case .place: !literal.places.isEmpty || !literal.placeCandidates.isEmpty || !literal.resolution.placeAreas.isEmpty || literal.hasRegion || literal.hasLocation != nil
        case .kind(let kind): !literal.kinds.isEmpty || !literal.traits.isEmpty || (kind == .screenshot && literal.excludeScreenshots)
        case .person: !literal.people.isEmpty
        case .trait: !literal.traits.isEmpty || !literal.kinds.isEmpty
        case .textInPhoto: !literal.words.isEmpty
        case .favorites: literal.favoritesOnly
        case .excludeScreenshots: literal.excludeScreenshots || literal.kinds.contains(.screenshot)
        case .excludedText: !literal.excludedTexts.isEmpty
        case .sort: literal.sort != .relevance
        case .category: !literal.categories.isEmpty
        case .unsupported: false
        }
    }

    /// `date` as the day `--from` and `--to` take, when it is that day's first moment in `calendar`.
    static func day(_ date: Date, in calendar: Calendar) -> String? {
        guard calendar.startOfDay(for: date) == date else { return nil }
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        guard let year = parts.year, let month = parts.month, let day = parts.day else { return nil }
        return String(format: "%04d-%02d-%02d", year, month, day)
    }

    /// `data.understood` of `pool.search/1`.
    public func document(applied: Bool) -> UnderstoodDocument {
        let taken = Set(applicable.map(\.id))
        let rows = interpretation.candidates.map { c in
            let state: UnderstoodDocument.State =
                if overridden.contains(c.id) { .overridden }
                else if taken.contains(c.id) { applied ? .applied : .certain }
                else { .suggested }
            return UnderstoodDocument.Candidate(c, in: interpretation, state: state, flags: flags(for: c), calendar: calendar)
        }
        let flags = applicable.flatMap { flags(for: $0) ?? [] }
        return UnderstoodDocument(text: interpretation.text, applied: applied, searched: applied ? searchedText : interpretation.text, flags: flags, candidates: rows)
    }
}

/// What `--understand` read, as `data.understood` of `pool.search/1` carries it.
public struct UnderstoodDocument: Sendable, Encodable {
    public enum State: String, Sendable, Encodable {
        /// Applied to this search.
        case applied
        /// Would be applied with `--apply-understood`.
        case certain
        /// Offered only: add its `flags` to use it.
        case suggested
        /// Certain, but a flag on the command decides the same filter.
        case overridden
    }

    public struct Candidate: Sendable, Encodable {
        public var id: Int
        /// The words it was read from, cue words included.
        public var text: String
        /// Where those words are in `understood.text`, in UTF-16 code units, start and end.
        public var range: [Int]
        public var filter: String
        public var value: String?
        public var values: [String]?
        public var from: String?
        public var to: String?
        public var state: State
        /// Why it is only suggested.
        public var reason: String?
        /// Readings of the same words that exclude each other share a group: use one.
        public var group: Int?
        /// The options that say the same; absent when none does.
        public var flags: [String]?

        init(_ c: PoolSearch.Candidate, in interpretation: Interpretation, state: State, flags: [String]?, calendar: Calendar) {
            id = c.id
            text = String(interpretation.text[c.range])
            let range = interpretation.utf16Range(of: c)
            self.range = [range.lowerBound, range.upperBound]
            self.state = state
            reason = c.confidence == .certain ? nil : c.reason.rawValue
            group = c.group
            self.flags = flags
            switch c.payload {
            case .dates(let from, let to):
                filter = "date"
                let instant = ISO8601DateFormatter()
                instant.timeZone = calendar.timeZone
                self.from = from.map { Understanding.day($0, in: calendar) ?? instant.string(from: $0) }
                self.to = to.map { Understanding.day($0, in: calendar) ?? instant.string(from: $0) }
            case .place(let name): filter = "place"; value = name
            case .person(let id): filter = "person"; value = id
            case .kind(let kind): filter = "kind"; value = kind.rawValue
            case .trait(let traits): filter = "style"; values = traits.labels
            case .textInPhoto(let words): filter = "words"; values = words
            case .favorites: filter = "favorites"
            case .excludeScreenshots: filter = "noScreenshots"
            case .excludedText(let text): filter = "not"; value = text
            case .sort(let order): filter = "sort"; value = order.rawValue
            case .category(let name): filter = "category"; value = name
            case .unsupported(let text): filter = "unsupported"; value = text
            }
        }
    }

    public var text: String
    /// Whether the certain candidates were applied to this search (`--apply-understood`).
    public var applied: Bool
    /// The text this search ranked by: the text as typed, or what applying left of it; absent when nothing was left.
    public var searched: String?
    /// The options that apply every certain candidate no flag overrides.
    public var flags: [String]
    public var candidates: [Candidate]
}
