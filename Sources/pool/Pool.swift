public import ArgumentParser
import Darwin
import Foundation
@_spi(PoolCLI) import PoolCLICore
import PoolPhotosSPI
import PoolProcessSPI
public import PoolSearch
import PoolTerminalUI
import PoolVisionSPI
import Synchronization

/// The one place the core is given the platform extras this tool links, and the PoolKit config it starts from.
let macInternals = HostInternals(
    photoLibrary: MacPhotoLibraryInternals(), appleFaceEmbedder: { AppleFaceprintEmbedder.available },
    config: .standard(directory: PoolData.directory))

extension ToolVersion {
    /// This binary's version, from the Info.plist section the linker embeds in it.
    static var current: String? { read(Bundle.main.infoDictionary) }
}

/// The binary this process runs, before links are resolved.
var runningProgram: URL { Bundle.main.executableURL ?? URL(filePath: CommandLine.arguments[0]) }

@main
struct Pool: AsyncParsableCommand, NeedsNoPrivacyGrant {
    static let configuration = CommandConfiguration(
        commandName: "pool",
        abstract: "Search the photo library on this Mac by what photos show, when and where they were taken.",
        discussion: """
            To try pool without touching the real index or settings, point both at a folder of their own and add a folder of \
            images before the first index, so Photos stays out: with POOL_DATABASE unset, POOL_DATA=/tmp/pool-try \
            POOL_CONFIG=/tmp/pool-try/config.json pool sources add <folder>, then the same with pool index. POOL_DATA moves everything pool keeps (index, models, \
            places, keys), so the first index there downloads the search model again; POOL_CONFIG moves the settings file, \
            which `pool config set` and `pool telemetry disable` write.
            """,
        version: ToolVersion.current ?? "unknown",
        subcommands: [
            SearchCommand.self, SimilarCommand.self, ShowCommand.self, SheetCommand.self, ExportCommand.self,
            DeleteCommand.self, FavoriteCommand.self, UnfavoriteCommand.self, HideCommand.self, ChangesCommand.self,
            AreasCommand.self, IndexCommand.self, StatusCommand.self, SourcesCommand.self, ServiceCommand.self, BenchCommand.self, PermissionsCommand.self, ModelsCommand.self,
            PlacesCommand.self, CategoriesCommand.self, AlbumsCommand.self, ConfigCommand.self, TelemetryCommand.self, ProvidersCommand.self, KeysCommand.self, DescribersCommand.self, DecidersCommand.self, LabelCommand.self, PeopleCommand.self, EventsCommand.self, DoctorCommand.self, CommandsCommand.self, SkillCommand.self, UninstallCommand.self,
        ],
    )

    /// Bare `pool`.
    func run() async throws {
        print(try welcome(onTerminal: isatty(STDOUT_FILENO) == 1), terminator: "")
    }

    /// The welcome screen on a terminal; elsewhere the help, as `--help` prints it.
    func welcome(onTerminal: Bool) throws -> String {
        guard onTerminal else { throw CleanExit.helpRequest(self) }
        var window = winsize()
        let columns = ioctl(STDOUT_FILENO, TIOCGWINSZ, &window) == 0 && window.ws_col > 0 ? Int(window.ws_col) : 80
        let colour = WelcomeScreen.colour(environment: ProcessInfo.processInfo.environment)
        return WelcomeScreen.text(columns: columns, colour: colour, version: ToolVersion.current)
    }

    /// The commands that change what pool keeps, as `pool models use`.
    static let writing = commands { $0 is any Writes.Type }

    /// The commands that change something as a `next` prints them: one that waits for `--yes` only previews, since no `next` carries it.
    static let writingWhenSuggested = commands { $0 is any Writes.Type && !($0 is any NeedsAgreement.Type) }

    private static func commands(where matches: (any ParsableCommand.Type) -> Bool) -> Set<String> {
        var found = Set<String>()
        func walk(_ command: any ParsableCommand.Type, path: [String]) {
            if matches(command) { found.insert(path.joined(separator: " ")) }
            for child in command.configuration.subcommands { walk(child, path: path + [child._commandName]) }
        }
        walk(Pool.self, path: ["pool"])
        return found
    }

    /// ArgumentParser's own description of `command`, its options and the commands under it (its --experimental-dump-help).
    static func description(of command: any ParsableCommand.Type) -> JSONValue? {
        try? JSONDecoder().decode(JSONValue.self, from: Data(command._dumpHelp().utf8))
    }

    /// Whether a run of `command` may read what a privacy grant guards, asked once the line is parsed: a refused line,
    /// help and --version never relaunch. ArgumentParser's own `help` prints text only.
    static func ownsPrivacyGrants(_ command: any ParsableCommand) -> Bool {
        guard registered.contains(ObjectIdentifier(type(of: command))) else { return false }
        guard let reader = command as? any NeedsNoPrivacyGrant else { return true }
        return reader.readsGuardedFile
    }

    /// Every command `Pool` registers, the root included.
    private static let registered: Set<ObjectIdentifier> = {
        var found = Set<ObjectIdentifier>()
        func walk(_ command: any ParsableCommand.Type) {
            found.insert(ObjectIdentifier(command))
            command.configuration.subcommands.forEach(walk)
        }
        walk(Pool.self)
        return found
    }()

    static func main() async {
        // A reader that leaves (`pool search … | head`) costs the rest of the output, never the command:
        // writes fail quietly and the exit code stays the command's own. The relaunched copy inherits this.
        signal(SIGPIPE, SIG_IGN)
        Output.encoder.userInfo[Next.writingKey] = writingWhenSuggested
        _ = RunRecord.started
        var parsed: (any ParsableCommand.Type)?
        do {
            var command = try parseAsRoot()
            if ownsPrivacyGrants(command) { Responsibility.disclaimIfNeeded() }
            parsed = type(of: command)
            if var command = command as? any AsyncParsableCommand {
                try await command.run()
            } else {
                try command.run()
            }
            RunRecord.finish(exitCode: 0, command: parsed)
        } catch {
            // A command's own failure was printed by `runCommand`; help and --version are not errors.
            // What is left is the parser refusing the arguments.
            guard !(error is ExitCode), exitCode(for: error) == .validationFailure else {
                RunRecord.finish(exitCode: exitCode(for: error).rawValue, command: parsed)
                exit(withError: error)
            }
            let reading = Usage.read(Argv.typed)
            let refusal: PoolError
            if let stray = reading.stray {
                let meant = reading.suggestions.isEmpty ? "" : " Did you mean \(reading.suggestions.map { "`\($0)`" }.joined(separator: " or "))?"
                refusal = .query(.usage("`\(reading.command)` has no command '\(stray)'.\(meant)", suggestions: reading.suggestions))
            } else {
                // The parser's full message ends with the option's own help ("Help:  --min-duration … seconds"),
                // which says what the value should have been.
                let help = fullMessage(for: error).split(separator: "\n").first { $0.hasPrefix("Help:") }
                    .map { " " + $0.split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ") } ?? ""
                let option = Usage.option(in: message(for: error))
                refusal = .query(.usage(option.message + help, suggestions: option.suggestions))
            }
            if OutputOptions.wantsText(Argv.typed) {
                printFailure(refusal, next: [reading.help])
            } else {
                print(Output.envelope(refusal, next: [reading.help]))
            }
            RunRecord.failure.withLock { $0 = refusal.code }
            RunRecord.finish(exitCode: ExitCode.validationFailure.rawValue, command: nil)
            Darwin.exit(ExitCode.validationFailure.rawValue)
        }
    }
}

/// A command that changes what pool keeps: the index, settings, keys, people, models or the service.
protocol Writes { }

/// A command that changes nothing without `--yes`, the person's agreement (`Argv.agreements`), and only says what it would do.
protocol NeedsAgreement: Writes { }

/// A command that reads only the index, the settings and pool's own files, so nothing it does asks macOS for a privacy
/// grant: it runs without the relaunch that makes the grant Pool CLI's (about 40 ms of every run). Not `status`, which
/// reports the Photos grant, and the grant is the relaunched process's.
protocol NeedsNoPrivacyGrant {
    /// True when this run reads a file macOS may guard as it guards Photos: an areas file in Documents or on the Desktop.
    var readsGuardedFile: Bool { get }
}

extension NeedsNoPrivacyGrant {
    var readsGuardedFile: Bool { false }
}

extension Usage {
    /// Follows the leading words of `arguments` down the commands `root` registers. A word that is no command stops
    /// the walk; it is `stray` only where a command was expected, so search text is never taken for a typo.
    static func read(_ arguments: [String], from root: any ParsableCommand.Type = Pool.self) -> Reading {
        var command = root, path = [root._commandName]
        for word in arguments {
            guard !word.hasPrefix("-") else { break }
            let children = command.configuration.subcommands
            if let child = children.first(where: { $0._commandName == word || $0.configuration.aliases.contains(word) }) {
                command = child
                path.append(child._commandName)
            } else {
                guard !children.isEmpty else { break }
                let shown = children.filter { $0.configuration.shouldDisplay }.flatMap { [$0._commandName] + $0.configuration.aliases }
                return Reading(path: path, stray: word, suggestions: nearest(word, among: shown))
            }
        }
        return Reading(path: path, stray: nil, suggestions: [])
    }
}

// MARK: - Shared options

enum Format: String, ExpressibleByArgument, CaseIterable {
    case json, ndjson, table, ids
}

/// PoolKit's values an option names: the parser refuses any other and lists them in the help.
extension PhotoQuery.Sort: @retroactive ExpressibleByArgument {
    public static var allValueStrings: [String] { [Self.relevance, .newest, .oldest].map(\.rawValue) }
}
extension PhotoQuery.Orientation: @retroactive ExpressibleByArgument { }
extension ComputeUnits: @retroactive ExpressibleByArgument { }
extension PeopleScore.Truth: ExpressibleByArgument { }

/// The formats of a command that prints one thing, not a list.
enum DocumentFormat: String, ExpressibleByArgument, CaseIterable {
    case json, table
}

/// For a command that lists: one document, one item a line, or one id a line.
struct OutputOptions: ParsableArguments {
    @Option(help: ArgumentHelp("Output format: one document (json), one item a line (ndjson) or one id a line (ids). Defaults to a table on a terminal and JSON when piped.", valueName: "json|ndjson|table|ids"))
    var format: Format?

    @Flag(help: "Same as --format json.")
    var json = false

    var resolved: Format {
        if json { return .json }
        return format ?? (isatty(STDOUT_FILENO) == 1 ? .table : .json)
    }

    /// Whether a line that could not be parsed asked for text: by `--format`, else by being on a terminal.
    /// `ids` counts as text, so a command substitution never captures an error document. The parser refused the line
    /// and hands back no value of it, and a second parse can fail on the same words, so the words are read here;
    /// past `--` every word is search text.
    static func wantsText(_ arguments: [String]) -> Bool {
        let options = arguments.prefix { $0 != "--" }
        if options.contains("--json") { return false }
        var asked: String?
        for (index, word) in options.enumerated() {
            if word == "--format", index + 1 < options.count { asked = options[options.startIndex + index + 1] }
            if word.hasPrefix("--format=") { asked = String(word.dropFirst("--format=".count)) }
        }
        if let asked { return asked == Format.table.rawValue || asked == Format.ids.rawValue }
        return isatty(STDOUT_FILENO) == 1
    }
}

/// For a command that prints one thing: there is no list to give line by line.
struct DocumentOptions: ParsableArguments {
    @Option(help: ArgumentHelp("Output format. Defaults to text on a terminal and JSON when piped.", valueName: "json|table"))
    var format: DocumentFormat?

    @Flag(help: "Same as --format json.")
    var json = false

    var resolved: Format {
        if json { return .json }
        return format.map { $0 == .json ? .json : .table } ?? (isatty(STDOUT_FILENO) == 1 ? .table : .json)
    }
}

/// `pool albums list` is `pool albums`: a listing takes the word every other listing has.
struct ListWord: ParsableArguments {
    @Argument(help: .hidden) var word: String?

    func check(_ command: String) throws(PoolError) {
        guard let word, word != "list" else { return }
        throw .query(.invalidArgument("`\(command)` takes no argument besides `list`; got '\(word)'."))
    }
}

/// Which search model to use for one command; `pool models use` sets the default.
struct ModelOption: ParsableArguments {
    @Option(help: ArgumentHelp("Search model for this command (`pool models` lists them); defaults to the active one.", valueName: "id"))
    var model: String?

    var resolved: SearchModel {
        get throws(PoolError) { try Self.resolve(model) }
    }

    static func resolve(_ id: String?) throws(PoolError) -> SearchModel {
        guard let id else { return try .active }
        return try SearchModel.named(id)
    }
}

/// What kind of photo, how it was made, where it came from: shared by search, the listings, areas and the index jobs.
struct PhotoFilters: ParsableArguments {
    @Option(help: ArgumentHelp("Taken on or after this day.", valueName: "YYYY-MM-DD"))
    var from: String?

    @Option(help: ArgumentHelp("Taken before this day.", valueName: "YYYY-MM-DD"))
    var to: String?

    @Flag(help: "Photos (not Live Photos).") var photo = false
    @Flag(help: "Videos.") var video = false
    @Flag(help: "Live Photos.") var live = false
    @Flag(help: "Screenshots.") var screenshot = false
    @Flag(help: "Screen recordings.") var screenRecording = false

    @Flag(help: "Portrait mode.") var portrait = false
    @Flag(help: "Panoramas.") var panorama = false
    @Flag(help: "Bursts.") var burst = false
    @Flag(help: "Slow-motion videos.") var sloMo = false
    @Flag(help: "Time-lapse videos.") var timelapse = false
    @Flag(help: "Cinematic videos.") var cinematic = false
    @Flag(help: "Spatial photos and videos.") var spatial = false
    @Flag(help: "HDR photos.") var hdr = false
    @Option(help: ArgumentHelp(
        "Made by this app, as Photos records on the original: camera, telegram, x, or a bundle id. Repeatable.",
        discussion: "Matches only photos whose creator `pool index --creators` has read.",
        valueName: "app",
    )) var creator: [String] = []
    @Option(help: ArgumentHelp("In this album: its title as `pool albums` lists it, or its id. Repeatable.", valueName: "title|id")) var album: [String] = []
    @Option(help: ArgumentHelp("In this event: an id from `pool events` or a result's `event`. Repeatable.", valueName: "id")) var event: [Int64] = []
    @Option(help: ArgumentHelp("Auto album (`pool categories` lists them), e.g. food, people, nature, music, \"twitter post\". Repeatable.", valueName: "name")) var category: [String] = []
    @Option(help: ArgumentHelp("The text in the photo holds all these words (after `pool index --read-text`), e.g. --words \"booking code\". Repeatable.", valueName: "text")) var words: [String] = []
    @Option(help: ArgumentHelp("Taken in this town, city, region or country, in any language: Tbilisi, Тбилиси, Georgia, GE. Repeatable.", valueName: "name")) var place: [String] = []
    @Option(help: ArgumentHelp("This person is in the photo: a name from `pool people`, or `me`. Repeat for photos with all of them.", valueName: "name|me")) var person: [String] = []
    @Flag(help: "With --person: nobody else is in the photo, by the faces pool read. Someone turned away or far off is not read, so look at the result before acting on it; photos `pool index --people` has not read are left out.") var alone = false


    @Flag(help: "Edited in Photos.") var edited = false
    @Flag(help: "Only favorites.") var favorites = false
    @Flag(help: "Leave out screenshots.") var noScreenshots = false
    @Option(help: ArgumentHelp("Rated at least this many stars in Photos.", valueName: "1-5")) var rating: Int?
    @Option(help: ArgumentHelp("Text in the caption or keywords set in Photos.", valueName: "text")) var caption: String?
    @Flag(help: "Only photos with a location.") var withLocation = false
    @Flag(help: "Only photos without a location.") var withoutLocation = false
    @Option(help: ArgumentHelp("Videos at least this long.", valueName: "seconds")) var minDuration: Double?
    @Option(help: ArgumentHelp("Videos at most this long.", valueName: "seconds")) var maxDuration: Double?
    @Option(help: ArgumentHelp("The photo's shape.", valueName: "landscape|portrait|square")) var orientation: PhotoQuery.Orientation?
    @Option(help: ArgumentHelp("photo, video, live, screenshot or screen-recording, comma separated. A result's `kind` is its media type (photo, live, video): a screenshot is a photo with `screenshot: true`, a screen recording a video with the `screen-recording` trait.", valueName: "kind,…")) var kind: String?
    @Option(help: ArgumentHelp("Only photos from this source: `photos` or a folder path, as `pool sources` lists them. Repeatable.", valueName: "photos|folder")) var source: [String] = []

    func validate() throws {
        if let rating, !(1...5).contains(rating) { throw ValidationError("--rating must be 1 to 5") }
        if withLocation, withoutLocation { throw ValidationError("--with-location and --without-location exclude each other") }
    }

    func apply(to query: inout PhotoQuery) throws(PoolError) {
        query.from = try from.map { value throws(PoolError) in try Dates.day(value) }
        query.to = try to.map { value throws(PoolError) in try Dates.day(value) }
        let kindFlags: [(Bool, PhotoQuery.Kind)] = [
            (photo, .photo), (video, .video), (live, .live), (screenshot, .screenshot), (screenRecording, .screenRecording),
        ]
        for (on, value) in kindFlags where on { query.kinds.insert(value) }
        for name in kind?.split(separator: ",") ?? [] {
            guard let value = PhotoQuery.Kind(rawValue: name.trimmingCharacters(in: .whitespaces).lowercased()) else {
                throw .query(.invalidArgument("Unknown kind \(name); use photo, video, live, screenshot or screen-recording."))
            }
            query.kinds.insert(value)
        }
        let styleFlags: [(Bool, PhotoTraits)] = [
            (portrait, .portrait), (panorama, .panorama), (burst, .burst), (sloMo, .sloMo), (timelapse, .timelapse),
            (cinematic, .cinematic), (spatial, .spatial), (hdr, .hdr),
        ]
        for (on, value) in styleFlags where on { query.traits.insert(value) }
        query.creators = creator.reduce(into: []) { $0.formUnion(Creator.bundleIDs(matching: $1)) }
        query.albums = Set(album)
        query.events = Set(event)
        query.people = Set(person)
        query.alone = alone
        if !place.isEmpty, !Places.isInstalled { throw .places(.notInstalled) }
        PlaceOutlines.apply(place, to: &query, outlines: place.isEmpty ? nil : PlaceOutlines.load())
        query.words = Set(words)
        query.categories = Set(category)
        query.editedOnly = edited
        query.favoritesOnly = favorites
        query.excludeScreenshots = noScreenshots
        query.minimumRating = rating
        query.caption = caption
        query.hasLocation = withLocation ? true : withoutLocation ? false : nil
        query.minimumDuration = try Self.length(minDuration, flag: "--min-duration")
        query.maximumDuration = try Self.length(maxDuration, flag: "--max-duration")
        query.orientation = orientation
        // An id as `pool sources` lists it, or a folder's path; whether the index has it is `resolved`'s to say.
        query.sources = Set(source.map { value in
            value == PhotoLibrarySource.sourceID || value.hasPrefix(AssetSources.folderIDPrefix) ? value : FolderSource.id(forPath: value)
        })
        do throws(QueryError) { try query.requireNoConflicts() } catch { throw PoolError(error) }
    }

    private static func length(_ seconds: Double?, flag: String) throws(PoolError) -> Duration? {
        guard let seconds else { return nil }
        guard let length = Duration(seconds: seconds) else { throw .query(.invalidArgument("\(flag) takes a number of seconds from 0.")) }
        return length
    }
}

/// Where: points with a radius, an areas file, or a box.
struct RegionOptions: ParsableArguments {
    static let defaultRadius = "150m"

    @Option(parsing: .unconditionalSingleValue, help: ArgumentHelp("Near this point. Repeatable.", valueName: "lat,lon"))
    var near: [String] = []

    @Option(help: ArgumentHelp("Radius around every --near point and every area without its own: 100m, 1.5km. (default: \(RegionOptions.defaultRadius))", valueName: "150m"))
    var radius: String?

    @Option(help: ArgumentHelp("Areas: GeoJSON points, polygons or multipolygons, or CSV with lat,lon[,name].", valueName: "file"))
    var areas: String?

    @Option(parsing: .unconditional, help: ArgumentHelp("A box, south,west,north,east.", valueName: "s,w,n,e"))
    var bbox: String?

    func validate() throws {
        guard radius == nil || !near.isEmpty || areas != nil else {
            throw ValidationError("--radius is the distance around --near points and --areas; without either it would do nothing.")
        }
    }

    func apply(to query: inout PhotoQuery) throws(PoolError) {
        let meters = try Distance.meters(radius ?? Self.defaultRadius)
        do throws(QueryError) {
            query.areas = try near.map { value throws(QueryError) in
                Area(shape: .circle(center: try Coordinate(parsing: value), radius: meters))
            }
            if let areas {
                query.areas += try AreaFile.load(URL(filePath: (areas as NSString).expandingTildeInPath), defaultRadius: meters)
            }
            if let bbox { query.boxes = [try BoundingBox(parsing: bbox)] }
        } catch {
            throw PoolError(error)
        }
    }
}

/// How matches are ranked and cut: only a search ranks.
struct RankingOptions: ParsableArguments {
    @Option(help: ArgumentHelp("Drop matches scoring below this, on `pool similar` too. A photo against text scores low (about 0 to 0.2) and against another photo high (about 0.5 to 1), and where matches stop differs by text, so look at results first.", valueName: "score"))
    var minScore: Double?

    @Option(name: .customLong("not"), help: ArgumentHelp("Leave out photos closer to this text than to the search, e.g. --not \"a selfie\". Repeatable.", valueName: "text"))
    var excluded: [String] = []

    @Flag(help: "Fold near-duplicates (bursts, retakes) so every result differs.")
    var distinct = false

    @Flag(inversion: .prefixedNo, help: "Rank by the text in the photos (`pool index --read-text`) as well as the image model: photos with words are then ordered by `fusion`, and `score` stays the image's similarity, so scores are not in order. A text search does so by itself once text was read in any photo; --hybrid asks for it before that too, and --no-hybrid never ranks by words.")
    var hybrid: Bool?

    @Option(help: ArgumentHelp("The order of results.", valueName: "relevance|newest|oldest"))
    var sort: PhotoQuery.Sort?

    @Flag(help: "Search what is indexed so far instead of failing while indexing.")
    var partial = false

    var isEmpty: Bool { excluded.isEmpty && !distinct && hybrid == nil && minScore == nil && sort == nil && !partial }

    func apply(to query: inout PhotoQuery) throws(PoolError) {
        query.minimumScore = minScore
        if let sort { query.sort = sort }
        query.excludedTexts = excluded
        query.distinct = distinct
        query.hybrid = hybrid == true
        query.allowPartial = partial
    }
}

/// A number an option takes only within a range, refused as the line is read (a command's `validate()`): before
/// anything opens the index, loads a model or writes. The parser's refusal is `query.invalid_argument`.
func requireNumber(_ flag: String, _ value: Int, in range: some RangeExpression<Int>, takes: String) throws(ValidationError) {
    guard range.contains(value) else { throw ValidationError("\(flag) takes \(takes); got \(value).") }
}

/// Unconditional, so `--limit -5` is a number out of range rather than a missing value followed by an option.
struct PageOptions: ParsableArguments {
    static let limitHelp = "1 to \(Paging.limits.upperBound)"
    static let offsetHelp = "Skip this many, 0 to \(Paging.offsets.upperBound)."

    @Option(parsing: .unconditional, help: ArgumentHelp("How many to return, \(limitHelp).", valueName: "n"))
    var limit = 50

    @Option(parsing: .unconditional, help: ArgumentHelp(offsetHelp, valueName: "n"))
    var offset = 0

    /// The page of a listing that reads everything it lists, and the command for the next page when one is left.
    func page<Item>(of all: [Item], _ noun: String) throws(PoolError) -> (items: [Item], next: [Next]) {
        try Paging.check(limit: limit, offset: offset)
        let items = Array(all.dropFirst(offset).prefix(limit))
        return (items, Next.page(offset: offset, shown: items.count, of: all.count, noun))
    }
}

/// Everything a search takes besides its text.
struct FilterOptions: ParsableArguments {
    @OptionGroup(title: "Filters") var photos: PhotoFilters
    @OptionGroup var region: RegionOptions
    @OptionGroup var ranking: RankingOptions
    @OptionGroup var page: PageOptions

    func apply(to query: inout PhotoQuery) throws(PoolError) {
        try photos.apply(to: &query)
        try region.apply(to: &query)
        try ranking.apply(to: &query)
        query.limit = page.limit
        query.offset = page.offset
    }
}

/// What a listing takes: the filters and a page. It ranks nothing, so the ranking options stay out
/// of its help, and one typed anyway is refused rather than ignored.
struct ListingOptions: ParsableArguments {
    @OptionGroup(title: "Filters") var photos: PhotoFilters
    @OptionGroup var region: RegionOptions
    @OptionGroup(visibility: .hidden) var ranking: RankingOptions
    @OptionGroup var page: PageOptions

    func query(for command: String) throws(PoolError) -> PhotoQuery {
        guard ranking.isEmpty else {
            throw .query(.invalidArgument("`\(command)` lists; --not, --distinct, --hybrid, --no-hybrid, --min-score, --sort and --partial belong to `pool search`."))
        }
        return try Self.query(photos, region, page)
    }

    /// The photos the filters and the region leave, a page at a time.
    static func query(_ photos: PhotoFilters, _ region: RegionOptions, _ page: PageOptions) throws(PoolError) -> PhotoQuery {
        try Paging.check(limit: page.limit, offset: page.offset)
        var query = PhotoQuery()
        try photos.apply(to: &query)
        try region.apply(to: &query)
        query.limit = page.limit
        query.offset = page.offset
        return query
    }
}

enum Dates {
    static func day(_ text: String) throws(PoolError) -> Date {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd"
        // The formatter alone also takes other separators, such as 2024/06/15.
        guard text.wholeMatch(of: /\d{4}-\d{2}-\d{2}/) != nil, let date = formatter.date(from: text) else {
            throw .query(.invalidDate("\(text) is not a date: dates are YYYY-MM-DD."))
        }
        return date
    }
}

enum Distance {
    static func meters(_ text: String) throws(PoolError) -> Double {
        let lower = text.lowercased().trimmingCharacters(in: .whitespaces)
        let (number, scale): (Substring, Double) =
            if lower.hasSuffix("km") { (lower.dropLast(2), 1000) }
            else if lower.hasSuffix("m") { (lower.dropLast(), 1) }
            else { (Substring(lower), 1) }
        guard let value = Double(number), value > 0 else { throw .query(.invalidRegion("bad radius \(text)")) }
        return value * scale
    }
}

// MARK: - Running

/// Runs a command's work in a task that Ctrl-C, SIGTERM and SIGHUP cancel, prints failures in the requested format,
/// and exits with the error's code; one ended by SIGTERM or SIGHUP exits 128 plus the signal, as the default action would.
/// A failure `stopsCleanly` names is printed like any other but exits 0, which the service's launch agent does not restart.
/// `endSignals` false leaves SIGTERM and SIGHUP to a command that restores something of its own first.
func runCommand(
    format: Format, endSignals: Bool = true, stopsCleanly: @Sendable (PoolError) -> Bool = { _ in false }, nextWhenCancelled: [Next] = [],
    partial: @Sendable () -> Output.PartialAreas? = { nil },
    _ work: @escaping @Sendable () async throws(PoolError) -> Void,
) async throws {
    let task = Task { () async -> PoolError? in
        do throws(PoolError) {
            try await work()
            return nil
        } catch {
            return error
        }
    }
    // The relaunching parent forwards SIGINT, SIGTERM and SIGHUP to this process, which does the work.
    let stops = [SIGINT] + (endSignals ? [SIGTERM, SIGHUP] : [])
    let firstStop = Mutex<(signal: Int32, at: ContinuousClock.Instant)?>(nil)
    let sources = stops.map { number in
        signal(number, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
        source.setEventHandler {
            // The first stop cancels and lets the work stop cleanly; a later one quits now. A repeat within half
            // a second is the relaunching parent forwarding the same signal.
            let now = ContinuousClock.now
            let first = firstStop.withLock { first in
                defer { first = first ?? (number, now) }
                return first
            }
            if let first, now - first.at > .milliseconds(500) { exit(number == SIGINT ? 130 : 128 + number) }
            guard first == nil else { return }
            task.cancel()
            // Nobody presses a second Ctrl-C for launchd or `timeout`: work stuck where a cancel cannot reach
            // (a read from a pipe) ends as the default action would have ended it.
            if number != SIGINT { DispatchQueue.main.asyncAfter(deadline: .now() + 10) { exit(128 + number) } }
        }
        source.resume()
        return source
    }
    defer { for source in sources { source.cancel() } }
    guard let error = await task.value else { return }
    RunRecord.failure.withLock { $0 = error.code }
    // Only search fails while indexing, and it takes --partial.
    let extra: [Next] = switch error {
    case .indexing: [Next(Argv.rerun(setting: "--partial", to: nil), why: "Searches what is indexed now.")]
    case .model(.notIndexed): [Next(Argv.rerun(dropping: "--model"), why: "The same search with the active model, which is indexed.")]
    case .query(.invalidArgument): [Usage.read(Argv.typed).help]
    case .cancelled: nextWhenCancelled
    default: []
    }
    // With `ids` stdout is ids or nothing: a command substitution must never capture an error document.
    if format == .table || format == .ids {
        printFailure(error, next: extra)
    } else {
        print(Output.envelope(error, partial: partial(), next: extra))
    }
    let ended = firstStop.withLock { $0?.signal }.flatMap { $0 == SIGINT ? nil : 128 + $0 }
    throw ExitCode(stopsCleanly(error) ? 0 : error == .cancelled ? ended ?? error.exitCode : error.exitCode)
}

/// Text on stderr. `FileHandle.write(_:)` raises an exception when the reader is gone, which ends the
/// process as a crash; this loses the text and nothing else.
func printError(_ text: String) {
    try? FileHandle.standardError.write(contentsOf: Data(text.utf8))
}

/// Lines on stdout from a command that pays for what it prints next, such as an upload per photo.
/// False once the reader has left, so the command stops there and works on for nobody; any other
/// failure to write (a full disk under a redirect) is the command's failure.
func printStreamed(_ text: String) throws(PoolError) -> Bool {
    fflush(nil)
    var bytes = Array(text.utf8)[...]
    while !bytes.isEmpty {
        let written = bytes.withUnsafeBytes { Darwin.write(STDOUT_FILENO, $0.baseAddress, $0.count) }
        if written >= 0 {
            bytes = bytes.dropFirst(written)
        } else if errno == EPIPE {
            return false
        } else if errno != EINTR {
            throw .io("Could not write the results: \(String(cString: strerror(errno))).")
        }
    }
    return true
}

/// A failure as text on stderr: what went wrong, the fix, and the commands that follow.
func printFailure(_ error: PoolError, next extra: [Next] = []) {
    printError("error: \(Output.terminalSafe(error.message))\n")
    if let hint = error.hint { printError("hint: \(Output.terminalSafe(hint))\n") }
    printNext(error.next + extra)
}

/// A listing in the format asked: one document, one item a line, one id a line, or the command's own table.
/// `more` is the next page of the listing (`Next.page`), which every text format names on stderr.
func printList<Item: Encodable>(
    _ schema: String, _ items: [Item], totalCount: Int? = nil, extra: (any Encodable)? = nil, next: [Next] = [], more: [Next] = [],
    format: Format, id: (Item) -> String, table: () -> Void,
) {
    switch format {
    case .json:
        if let extra {
            print(Output.list(schema, items, totalCount: totalCount, extra: extra, next: next + more))
        } else {
            print(Output.list(schema, items, totalCount: totalCount, next: next + more))
        }
    case .ndjson: for item in items { print(Output.json(item)) }
    case .ids: for item in items { print(id(item)) }
    case .table: table()
    }
    printError(listFooter(shown: items.count, of: totalCount, page: more, format: format))
}

/// What a text format says on stderr about a page that left items out: stdout keeps the items alone,
/// and a table also says how many it showed. The JSON document carries `totalCount` and `next` itself.
func listFooter(shown: Int, of total: Int?, page: [Next], format: Format) -> String {
    guard format != .json else { return "" }
    let count = format == .table && shown < (total ?? shown) ? "\(shown) of \(total ?? shown) shown\n" : ""
    return count + page.map { "next: \(Output.terminalSafe($0.command))  (\(Output.terminalSafe($0.why)))\n" }.joined()
}

/// `--place` names that were taken to mean another spelling or several places, for a listing's document.
struct Resolved: Encodable {
    let resolved: [ResolvedPlaceRow]?
    /// What every name a filter was given was taken for.
    let resolvedFilters: [ResolvedFilterRow]?
    /// A filter whose opt-in job has not read every photo the listing counts from.
    let filterCoverage: [FilterCoverageRow]?

    init(_ query: PhotoQuery, coverage: [FilterCoverage] = []) {
        resolved = query.resolution.resolvedPlaces.isEmpty ? nil : query.resolution.resolvedPlaces.map(ResolvedPlaceRow.init)
        resolvedFilters = query.resolution.resolvedFilters.isEmpty ? nil : query.resolution.resolvedFilters.map(ResolvedFilterRow.init)
        filterCoverage = coverage.isEmpty ? nil : coverage.map(FilterCoverageRow.init)
    }
}

func printCoverage(_ coverage: [FilterCoverage]) {
    for item in coverage.map(FilterCoverageRow.init) {
        printError("note: \(item.filter) only sees \(item.covered) of \(item.of) photos; `\(item.job)` covers the rest\n")
    }
}

/// The same on a terminal, where the reader cannot see what a name was matched to.
func printResolved(_ places: [ResolvedPlace]) {
    for place in places.map(ResolvedPlaceRow.init) {
        printError("note: \(place.filter) \(Output.terminalSafe(place.asked)) means \(Output.terminalSafe(place.places.joined(separator: "; ")))\n")
    }
}

func printResolvedFilters(_ filters: [ResolvedFilter]) {
    for filter in filters.map(ResolvedFilterRow.init) {
        let means = filter.outline == true ? "the outline of \(filter.means.joined(separator: "; "))"
            : filter.means.isEmpty ? "nothing the index holds" : filter.means.joined(separator: "; ")
        printError("note: \(filter.filter) \(Output.terminalSafe(filter.asked)) was taken for \(Output.terminalSafe(means))\n")
    }
}

func makeStore(model id: String? = nil) throws(PoolError) -> (PhotoStore, EmbeddingService) {
    let embedding = EmbeddingService(model: try ModelOption.resolve(id))
    return (try fromIndex { () throws(IndexError) in try PhotoStore(signature: embedding.signature, people: macInternals.config.people) }, embedding)
}

/// `rows` are the results as printed, by default without what the index holds beside them.
/// `query` is what was searched. With `understood`, `arguments` are the command a later page runs (default: as typed) and
/// `more` comes after the rest of `next`.
func printMatches(
    _ results: SearchResults, rows: [MatchRow]? = nil, query: PhotoQuery = PhotoQuery(), format: Format, understood: UnderstoodDocument? = nil,
    arguments: [String]? = nil, more: [Next] = [],
) {
    let rows = rows ?? results.matches.map { MatchRow($0) }
    let (document, next, page) = searchPage(results, rows: rows, query: query, arguments: arguments ?? Argv.typed, understood: understood, more: more)
    let ranked = document.ranked
    switch format {
    case .json:
        print(Output.envelope("pool.search/1", document, next: next))
    case .ndjson, .ids:
        for row in rows { print(format == .ids ? row.id : Output.json(row)) }
        printError(listFooter(shown: rows.count, of: results.totalCount, page: rows.isEmpty ? next : page, format: format))
    case .table:
        Table.print(rows)
        let note = results.partial ? " (index \(results.coverage.embedded)/\(results.coverage.total), partial)" : ""
        let count = ranked ? "\(rows.count) shown, ranked from \(results.totalCount) photos" : "\(rows.count) of \(results.totalCount) matches"
        printError("\(count)\(note)\n")
        if let understood { printUnderstood(understood) }
        printCoverage(results.filterCoverage)
        printResolved(results.resolved)
        // With nothing found, what each name was taken for says whether the name or the photos are missing; an outline always says so.
        printResolvedFilters(rows.isEmpty ? results.resolvedFilters : results.resolvedFilters.filter { $0.outline == true })
        printNext(next)
    }
}

/// What an action did: its sentence on a terminal, one document when piped.
func printDone(_ message: String, format: Format, next: [Next] = []) {
    guard format != .table else {
        print(Output.terminalSafe(message))
        return printNext(next)
    }
    struct Done: Encodable { let message: String }
    print(Output.envelope("pool.done/1", Done(message: message), next: next))
}

/// The document of a page of matches of `query` and its `next` steps; `arguments` are the command a later page runs.
func searchPage(
    _ results: SearchResults, rows: [MatchRow], query: PhotoQuery, arguments: [String], understood: UnderstoodDocument?, more: [Next],
) -> (document: SearchDocument, next: [Next], page: [Next]) {
    let shown = query.offset + rows.count
    var document = SearchDocument(results, rows: rows)
    document.understood = understood
    var page = [Next]()
    if !rows.isEmpty, results.hasMore, Paging.offsets.contains(shown) {
        page.append(Next(
            Argv.rerun(setting: "--offset", to: "\(shown)", in: arguments),
            why: document.ranked ? "The next page; all \(results.totalCount) photos that pass the filters are ranked, so later pages match less." : "The next page of \(results.totalCount) matches."))
    }
    var next = page
    if results.partial {
        next.append(Next("pool status", why: "The index is still growing; later searches find more."))
    }
    // Nothing found among the photos a job has read: the job is what can find more.
    if rows.isEmpty {
        for row in results.filterCoverage.map(FilterCoverageRow.init) where row.covered < row.of && !next.contains(where: { $0.command == row.job }) {
            // The face pass leaves screenshots out unless its scope asks for them.
            let job = row.filter == "--alone" && query.kinds.contains(.screenshot) ? row.job + " --screenshot" : row.job
            next.append(Next(job, why: "\(row.filter) only saw \(row.covered) of \(row.of) photos; this job reads the rest, then search again. Ask the person first: it can take long."))
        }
        if query.minimumScore != nil {
            next.append(Next(
                Argv.rerun(dropping: "--min-score", in: arguments),
                why: "No photo scored above --min-score. Text scores run about 0 to 0.2: look at where matches stop before setting one."))
        }
    }
    return (document, next + more, page)
}

func printUnderstood(_ understood: UnderstoodDocument) {
    for candidate in understood.candidates {
        let flags = candidate.flags.map { " -> " + $0.map(Argv.quoted).joined(separator: " ") } ?? ""
        let state = candidate.reason.map { "\(candidate.state.rawValue), \($0)" } ?? candidate.state.rawValue
        printError("understood: \(Output.terminalSafe(candidate.text))\(Output.terminalSafe(flags))  (\(state))\n")
    }
    if understood.candidates.isEmpty { printError("understood: nothing; searched as typed\n") }
}

func printNext(_ next: [Next]) {
    for step in next { printError("next: \(Output.terminalSafe(step.command))  (\(Output.terminalSafe(step.why)))\n") }
}

enum Table {
    static func print(_ rows: [MatchRow]) {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        var lines = [["#", "date", "kind", "score", "place", "area", "m", "id"]]
        for (index, row) in rows.enumerated() {
            lines.append([
                "\(index + 1)",
                row.date.map(formatter.string(from:)) ?? "",
                row.kind,
                row.score.map { String(format: "%.3f", $0) } ?? "",
                row.place.map(Output.terminalSafe) ?? row.latitude.map { lat in String(format: "%.4f,%.4f", lat, row.longitude ?? 0) } ?? "",
                row.areaName.map(Output.terminalSafe) ?? row.area.map { "#\($0 + 1)" } ?? "",
                row.meters.map { "\(Int($0))" } ?? "",
                Output.terminalSafe(row.id),
            ])
        }
        // Score, place, area and distance only show when some row has one.
        let kept = lines[0].indices.filter { column in rows.isEmpty || lines.dropFirst().contains { !$0[column].isEmpty } }
        let widths = kept.map { column in lines.map { $0[column].count }.max() ?? 0 }
        for line in lines {
            Swift.print(zip(kept.map { line[$0] }, widths).map { $0.padding(toLength: $1, withPad: " ", startingAt: 0) }.joined(separator: "  "))
        }
    }
}
