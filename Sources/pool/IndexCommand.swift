import ArgumentParser
import AsyncAlgorithms
import Darwin
import Foundation
@_spi(PoolCLI) import PoolCLICore
@_spi(PoolCLI) import PoolModelsSigLIP
@_spi(PoolCLI) import PoolCategoriesHead

struct IndexCommand: AsyncParsableCommand, Writes {
    static let configuration = CommandConfiguration(
        commandName: "index",
        abstract: "Read the library and embed every photo, newest first. Safe to stop and run again.",
        discussion: """
            Plain `pool index` always covers every photo of every source. The opt-in jobs (--videos, --creators, --read-text, \
            --describe, --people) run after it, and the filters, --areas and --radius say which photos a job covers: \
            without a job they are refused, since they would do nothing.
            """,
    )

    @Option(help: ArgumentHelp("Add a folder of images and videos as a source. Repeatable; remembered for later runs.", valueName: "dir"))
    var folder: [String] = []

    @Flag(help: "Try photos that failed before again, for example after iCloud downloaded them.")
    var retryFailures = false

    @Option(help: ArgumentHelp("Embed at most this many photos in this run; the opt-in jobs are scoped by the filters instead.", valueName: "n"))
    var limit: Int?

    @Flag(help: "Keep running and pick up new photos, for example while iCloud Photos downloads a library.")
    var watch = false

    @Option(help: ArgumentHelp("Time between passes with --watch.", valueName: "seconds"))
    var interval = 60

    @Option(help: ArgumentHelp("Image encoders: 1 is the Neural Engine alone, 2 adds the GPU, 3 adds the CPU as well. Defaults to `search.encoders` in the settings, else 3.", valueName: "1-3"))
    var encoders: Int?

    @Option(help: ArgumentHelp("Concurrent iCloud thumbnail fetches.", valueName: "n"))
    var remoteWorkers = 48

    @Flag(name: .customLong("no-icloud"), help: "Index only photos already on this Mac.")
    var noICloud = false

    @Flag(help: ArgumentHelp(
        "Also analyze videos: sample frames inside them so search finds the moment in a clip.",
        discussion: "Off by default and never run by the background service: a video in iCloud takes about 18 s. Scope it with --areas, --from and --to.",
    ))
    var videos = false

    @Flag(help: ArgumentHelp(
        "Also read which app made each photo (Camera, Telegram, X…) from its original, for --creator.",
        discussion: "Off by default and never run by the background service: an original not on this Mac downloads from iCloud, about a second each, or is skipped with --no-icloud. Scope it with --areas and the filters.",
    ))
    var creators = false

    @Flag(help: ArgumentHelp(
        "Also read the text in each photo (screenshots, signs, tickets) with Apple Vision, for --words.",
        discussion: "Off by default and never run by the background service: about 20 ms a photo on this Mac, plus a download Photos keeps (about 0.7 MB) for each photo stored only in iCloud (--no-icloud skips those). Scope it, e.g. --screenshot.",
    ))
    var readText = false

    @Flag(help: ArgumentHelp(
        "Also describe each photo in words with a vision model; `pool search --hybrid` uses them beside the text it read.",
        discussion: "Off by default and never run by the background service: 6 to 22 s a screenshot on this Mac. Scope it with the filters; `pool describers` lists the models.",
    ))
    var describe = false

    @Flag(help: ArgumentHelp(
        "Also find the faces in each photo and group them into people, for `pool people` and --person.",
        discussion: "Off by default and never run by the background service: 4 to 8 ms a photo for photos on this Mac, plus a download Photos keeps for each photo stored only in iCloud (--no-icloud skips those). Screenshots are left out unless --screenshot asks for them. Finding and grouping faces sends nothing anywhere. The rest of `pool index` runs as always: with a remote search model you installed and agreed to, new photos are still indexed there.",
    ))
    var people = false

    @Option(help: ArgumentHelp("With --people: which face model (`pool people models`); macOS's own where it has one, else an installed open model.", valueName: "id"))
    var faceModel: String?

    @Option(help: ArgumentHelp("With --describe: which describer (`pool describers`); `describe.describer` in the config, else the Apple on-device model.", valueName: "id"))
    var describer: String?

    @Flag(help: "Agree that a remote describer or model uploads the photos it reads to its provider.")
    var acceptUpload = false

    @Option(help: ArgumentHelp("With --videos, --creators, --read-text, --describe or --people: only inside these areas (GeoJSON, or CSV with lat,lon[,name]).", valueName: "file"))
    var areas: String?

    @Option(help: ArgumentHelp("With --areas: radius for points without their own: 100m, 1.5km. (default: \(RegionOptions.defaultRadius))", valueName: "150m"))
    var radius: String?

    @OptionGroup(title: "With --videos, --creators, --read-text, --describe or --people: which photos the job covers") var photos: PhotoFilters

    @OptionGroup var model: ModelOption

    @OptionGroup var output: DocumentOptions

    /// The flags that start an opt-in job, for the sentences that name them.
    static let jobFlags = "--videos, --creators, --read-text, --describe or --people"

    /// The options that set up the pass itself, not a job or its scope (true for one that takes a value). Not
    /// `--folder`: the index holds the folder it resolved, and a relative path elsewhere names another.
    static let passOptions: [String: Bool] = [
        "--retry-failures": false, "--limit": true, "--encoders": true, "--remote-workers": true,
        "--no-icloud": false, "--model": true, "--format": true, "--json": false,
    ]

    func run() async throws {
        let format = output.resolved
        // Watching never ends by itself, so a reader that leaves still ends it.
        if watch { signal(SIGPIPE, SIG_DFL) }
        // A newer index refuses every pass, so the watching service stops for good instead of restarting.
        try await runCommand(format: format, stopsCleanly: { [watch] in watch && $0 == .newerIndex }) { [folder, retryFailures, limit, watch, interval, encoders, remoteWorkers, noICloud, videos, creators, readText, describe, describer, acceptUpload, people, faceModel, areas, radius, photos, model] () throws(PoolError) in
            // The on-demand jobs run where the filters and areas point.
            var asked = PhotoQuery()
            try photos.apply(to: &asked)
            // A scope without a job would be ignored, and `--video` for `--videos` would pass for a job that ran.
            guard videos || creators || readText || describe || people || (asked == PhotoQuery() && areas == nil && radius == nil) else {
                throw .query(.invalidArgument("Filters, --areas and --radius say which photos an opt-in job covers, and no job was asked for: add \(Self.jobFlags), or leave them out. Plain `pool index` covers every photo."))
            }
            guard radius == nil || areas != nil else { throw .query(.invalidArgument("--radius is the distance around the points in --areas; without --areas it would do nothing.")) }
            guard !(people && asked.alone) else {
                throw .query(.invalidArgument("--alone goes by the faces a pass has read, so it cannot say which photos --people reads. Scope the pass with --person alone."))
            }
            guard faceModel == nil || people else { throw .query(.invalidArgument("--face-model picks the model for --people; without --people it would do nothing.")) }
            guard describer == nil || describe else { throw .query(.invalidArgument("--describer picks the model for --describe; without --describe it would do nothing.")) }
            if let areas {
                let meters = try Distance.meters(radius ?? RegionOptions.defaultRadius)
                do throws(QueryError) {
                    asked.areas = try AreaFile.load(URL(filePath: (areas as NSString).expandingTildeInPath), defaultRadius: meters)
                } catch {
                    throw PoolError(error)
                }
            }
            let searchModel = try model.resolved
            // Resolved only for --describe: a describer setting that went stale must not stop plain indexing.
            let config = try PoolSettings.load()
            let describerModel = describe ? try Describer.named(describer ?? config.describe?.describer ?? Describer.apple.id, config: config) : nil
            if let describerModel, describerModel.uploadsPhotos(config: config), !acceptUpload { throw .model(.uploadNotAccepted(describerModel.id, host: describerModel.uploadHost(config: config))) }
            // The provider consent was checked against, resolved once: the settings may change while this waits for the lock.
            let chat = try describerModel?.chat(config: config)
            // Chosen before the lock: a model that is missing must not cost a wait.
            let faceEmbedding = people ? try FaceEmbedding(model: faceModel, embedders: macInternals.faces, connectors: try macInternals.faceConnectors(), openModel: macInternals.openFaceModel) : nil
            if searchModel.isBuiltIn, !searchModel.isInstalled {
                try await installModels()
            }
            // Before the store, which knows filters by the head's categories; after a failure the service waits an hour.
            var photoHeadDue = ContinuousClock.now
            if searchModel.isBuiltIn, !(try await installPhotoHead()) { photoHeadDue = .now + .seconds(3600) }
            let (store, embedding) = try makeStore(model: searchModel.id)
            // Sources first: a job's `--source` may name a folder this very run adds.
            for path in folder {
                let source: FolderSource
                do throws(SourceError) { source = try FolderSource(root: URL(filePath: (path as NSString).expandingTildeInPath)) } catch { throw PoolError(error) }
                try fromIndex { () throws(IndexError) in try store.addSource(source.id) }
            }
            if try fromIndex({ () throws(IndexError) in try store.sources() }).isEmpty { try fromIndex { () throws(IndexError) in try store.addSource(PhotoLibrarySource.sourceID) } }
            // A name the index does not have fails here, before a pass is spent on it.
            _ = try store.resolved(asked)
            let photoLibrary = macInternals.photoLibrary(fetchesFromICloud: !noICloud)
            let sources = try fromIndex { () throws(IndexError) in try store.sources() }.map { id throws(PoolError) -> any AssetSource in
                do throws(SourceError) { return try AssetSources.source(id: id, photoLibrary: photoLibrary) } catch { throw PoolError(error) }
            }
            var options = Indexer.Options()
            options.encoders = encoders ?? config.search?.encoders ?? 3
            options.remoteWorkers = remoteWorkers
            options.retryFailures = retryFailures
            options.limit = limit
            let indexer = Indexer(store: store, embedding: embedding)
            let screenshotLabeler = ScreenshotLabeler(model: embedding.model)
            // One wake-up sequence for the life of the process: a library change (settled, since iCloud
            // delivers changes in bursts) or the interval. Cancelling an iteration of `changes` would end it.
            // Only once access is granted: nothing but `pool permissions request` may bring up the Photos prompt.
            let observesLibrary = watch && PhotoLibrarySource.access == .authorized && sources.contains { $0.id == PhotoLibrarySource.sourceID }
            let changes = (observesLibrary ? PhotoLibrarySource.changes() : AsyncStream { $0.finish() })
                .debounce(for: .seconds(5))
            var wakeups = merge(changes, AsyncTimerSequence(interval: .seconds(interval), clock: .continuous).map { _ in })
                .makeAsyncIterator()
            repeat {
                if searchModel.isBuiltIn, ContinuousClock.now >= photoHeadDue, !(try await installPhotoHead()) {
                    photoHeadDue = .now + .seconds(3600)
                }
                // The lock is held per pass, so another `pool index` (say with --videos) runs between the service's passes.
                do {
                    // On-demand jobs and the service wait out another indexer's pass rather than failing.
                    let lock = try await fromIndex { () async throws(IndexError) in try await IndexLock.acquire(for: PhotoStore.defaultURL, waiting: watch || videos || creators || readText || describe || people) { pid in
                        Progress.line("Waiting for the indexer (pid \(pid)) to finish its pass")
                    } }
                    // The service keeps to the power setting; a pass the person runs by hand does not.
                    var passOptions = options
                    if watch {
                        // Read again each pass, so `pool config set service.power` reaches a running service.
                        // The startup settings only when the file cannot be read now; unset means the default.
                        let policy = ((try? PoolSettings.load()) ?? config).service?.policy ?? .pauseOnLowPower
                        passOptions.pause = policy.check(origin: .backgroundWake)
                    }
                    let summary = try await indexPass(indexer, sources: sources, options: passOptions)
                    // A folder that did not answer would hold every job's reads of its photos the same way.
                    let answering = sources.filter { !summary.notAnswering.contains($0.id) }
                    // A suggestion never carries an agreement, and the job that needed it would be refused without one.
                    let retry = describerModel?.uploadsPhotos(config: config) == true ? Argv.rerun(keeping: Self.passOptions) : Argv.rerun()
                    // A paused pass leaves the categories for one the setting lets run; only the service pauses, and it runs no jobs.
                    if summary.paused == nil {
                        let screenshots = try screenshotLabeler?.readyForPool()
                        _ = try await fromIndexer { () async throws(IndexingError<PoolError>) in try await indexer.labelCategories(screenshots: screenshots, photoHead: PhotoCategoryHead.installed) }
                    }
                    // Settled against the index as this pass left it: a photo it imported has its place only now.
                    let scope = try store.resolved(asked)
                    let videoScope = videos ? scope : nil
                    // Each job runs on every source that can do it; one that no source can is an error, not a skip.
                    var creatorSummary: Indexer.CreatorSummary?
                    if creators {
                        guard let library = answering.first(where: { $0.id == PhotoLibrarySource.sourceID }) else {
                            throw .query(.invalidArgument("--creators reads what Photos records on an original; this index has no Photos library."))
                        }
                        guard photoLibrary.readsCreators else {
                            throw .query(.invalidArgument("--creators reads an attribute Photos writes on an original, which this build of pool cannot read."))
                        }
                        creatorSummary = try await fromIndexer { () async throws(IndexingError<PoolError>) in try await indexer.readCreators(source: library, query: scope, network: !noICloud) }
                        Progress.finish()
                    }
                    var textSummary: Indexer.TextSummary?
                    if readText {
                        for source in answering {
                            let part = try await fromIndexer { () async throws(IndexingError<PoolError>) in try await indexer.readText(source: source, query: scope) }
                            textSummary = textSummary.map { $0 + part } ?? part
                        }
                        Progress.finish()
                    }
                    var describeSummary: Indexer.DescribeSummary?
                    if let describerModel {
                        for source in answering {
                            let part = try await indexer.describe(source: source, query: scope, describer: describerModel, chat: chat)
                            describeSummary = describeSummary.map { $0 + part } ?? part
                        }
                        Progress.finish()
                    }
                    var peopleSummary: Indexer.PeopleSummary?
                    if let faceEmbedding {
                        // A connector's program runs for this pass alone.
                        let facePass = try faceEmbedding.pass(connectors: try macInternals.faceConnectors())
                        defer { facePass.end() }
                        for source in answering {
                            let part = try await indexer.readFaces(source: source, query: scope, pass: facePass)
                            peopleSummary = peopleSummary.map { $0 + part } ?? part
                        }
                        Progress.finish()
                        Progress.line("Grouping faces")
                        // What the person said (names, "different") is read as constraints; the file is never written here.
                        let record: PeopleRecord
                        do throws(PeopleError) { record = try store.people.load() } catch { throw PoolError(error) }
                        peopleSummary?.grouping = try People.regroup(
                            store: store, record: record, source: facePass.source, revision: facePass.revision) { source, revision throws(PoolError) in
                                try macInternals.grouper(for: source, revision: revision, pass: facePass)
                            }
                        Progress.finish()
                    }
                    var videoSummary: IndexSummary?
                    if let videoScope {
                        var videoOptions = options
                        videoOptions.job = .videoFrames(videoScope)
                        // iCloud serves whole video renditions, slower and larger than thumbnails.
                        videoOptions.remoteWorkers = min(remoteWorkers, 24)
                        videoSummary = try await indexPass(indexer, sources: answering, options: videoOptions)
                    }
                    // The lock ends with this block, before the wait for the next pass: held across it, the
                    // service would keep every other `pool index` out for the whole interval.
                    withExtendedLifetime(lock) { }
                    let frames = videoSummary == nil ? nil : try fromIndex { () throws(IndexError) in try store.frameProgress() }
                    if format != .table {
                        // One document for the pass and every job it ran.
                        struct Videos: Encodable { let summary: IndexSummary; let library: PhotoStore.FrameProgress }
                        struct Report: Encodable {
                            let index: IndexSummary; let creators: Indexer.CreatorSummary?; let text: Indexer.TextSummary?
                            let describe: Indexer.DescribeSummary?; let people: Indexer.PeopleSummary?; let videos: Videos?
                            let problems: [SourceProblem]?
                        }
                        print(Output.envelope("pool.index/1", Report(
                            index: summary, creators: creatorSummary, text: textSummary, describe: describeSummary, people: peopleSummary,
                            videos: videoSummary.flatMap { summary in frames.map { Videos(summary: summary, library: $0) } },
                            problems: summary.problems.isEmpty ? nil : summary.problems,
                        ), next: summary.problemNext(retry: retry) + (peopleSummary == nil ? [] : [PeopleDesk.unnamedGroups, Next("pool people", why: "Everyone with a name, named here or in Photos.")])))
                    } else {
                        let rate = summary.embeddingDuration > .zero ? Double(summary.embedded) / summary.embeddingDuration.seconds : 0
                        print("Embedded \(summary.embedded) photos in \(Int(summary.duration.seconds)) s (\(String(format: "%.0f", rate))/s while embedding; \(summary.fromLocal) on this Mac, \(summary.fromRemote) from iCloud, \(summary.encoders) encoders). \(summary.progress.embedded) of \(summary.progress.total) indexed, \(summary.unavailable) unavailable this pass, \(summary.progress.failed) failed, \(summary.progress.located) with a location.")
                        if let paused = summary.paused { print("Paused for \(paused.code) by service.power; the next pass goes on from here.") }
                        for problem in summary.problems {
                            printError("warning: \(Output.terminalSafe(problem.message)) Its photos stay in the index as they were.\n")
                            if let hint = problem.hint { printError("hint: \(Output.terminalSafe(hint))\n") }
                        }
                        printNext(summary.problemNext(retry: retry))
                        if let creatorSummary {
                            print("Read the creator app of \(creatorSummary.checked) photos in \(Int(creatorSummary.duration.seconds)) s; \(creatorSummary.found) had one recorded, \(creatorSummary.unreadable) could not be read and wait for the next run.")
                        }
                        if let textSummary {
                            print("Read the text in \(textSummary.read) photos in \(Int(textSummary.duration.seconds)) s; \(textSummary.withText) have some, \(textSummary.unreadable) could not be loaded and wait for the next run.")
                        }
                        if let describeSummary, let describerModel {
                            print("Described \(describeSummary.described) photos with \(describerModel.name) in \(Int(describeSummary.seconds)) s; \(describeSummary.unreadable) could not be loaded and wait for the next run.")
                        }
                        if let peopleSummary {
                            let grouping = peopleSummary.grouping
                            print("Read \(peopleSummary.read) photos for faces in \(Int(peopleSummary.seconds)) s and found \(peopleSummary.faces); \(peopleSummary.unreadable) could not be loaded and wait for the next run. \(grouping?.grouped ?? 0) of \(grouping?.faces ?? 0) faces are in \(grouping?.groups ?? 0) groups.")
                            printNext([PeopleDesk.unnamedGroups])
                        }
                        if let videoSummary, let frames {
                            print("Analyzed \(videoSummary.embedded) videos in \(Int(videoSummary.duration.seconds)) s (\(videoSummary.fromLocal) on this Mac, \(videoSummary.fromRemote) from iCloud, \(videoSummary.unavailable) unreadable). \(frames.indexed) of \(frames.videos) videos analyzed, \(frames.frames) frames.")
                        }
                    }
                    // A file gets output in blocks: without this the service's log trails its passes by hours.
                    if watch { fflush(nil) }
                    // The store stays open, so SQLite never empties the log; a paused pass leaves that disk work.
                    if watch, summary.paused == nil { store.reclaimLog() }
                }
                guard watch else { break }
                guard await wakeups.next() != nil, !Task.isCancelled else { throw .cancelled }
            } while true
        }
    }
}

/// One indexing pass with a progress line on a terminal. The progress line is finished before
/// the caller prints, or its last update lands after the summary.
func indexPass(_ indexer: Indexer, sources: [any AssetSource], options: Indexer.Options) async throws(PoolError) -> IndexSummary {
    let updates = indexer.updates
    let renderer = Task {
        var last = ContinuousClock.now - .seconds(10)
        for await status in updates {
            let now = ContinuousClock.now
            if case .embedding = status, now - last < .seconds(1) { continue }
            last = now
            Progress.show(status)
        }
    }
    defer { Progress.finish() }
    do throws(PoolError) {
        let summary = try await fromIndexer { () async throws(IndexingError<PoolError>) in try await indexer.update(sources: sources, options: options) }
        renderer.cancel()
        await renderer.value
        return summary
    } catch {
        renderer.cancel()
        await renderer.value
        throw error
    }
}

func installModels() async throws(PoolError) {
    try await Models.install { done, total in
        let percent = total > 0 ? Int(Double(done) / Double(total) * 100) : 0
        Progress.line("Downloading the search model: \(percent)% of \(total / 1_000_000) MB")
    }
    Progress.finish()
}

/// Fetches the photo category head when it is missing; true once it is in place. Without it only
/// screenshots get categories, so a failed download is a warning, never the command's failure.
func installPhotoHead() async throws(PoolError) -> Bool {
    guard !PhotoCategoryHead.isInstalled else { return true }
    Progress.line("Downloading the photo categories")
    do throws(CategoryError) {
        try await PhotoCategoryHead.install()
        Progress.finish()
        return true
    } catch {
        Progress.finish()
        let reason = switch error {
        case .cancelled: throw PoolError.cancelled
        case .downloadFailed(let reason), .unreadable(let reason): reason
        @unknown default: String(describing: error)
        }
        printError("warning: the photo categories could not be downloaded (\(reason)); until they are, only screenshots get a category, and a later `pool index` tries again.\n")
        return false
    }
}

/// Progress on stderr as one rewritten line, only on a terminal: logs and pipes get the summaries.
enum Progress {
    private static let isTerminal = isatty(STDERR_FILENO) == 1

    static func show(_ status: IndexStatus) {
        guard isTerminal else { return }
        switch status {
        case .idle: break
        case .readingLibrary(let listing?): line("Reading the library: \(listing.total - listing.remaining) of \(listing.total) photos")
        case .readingLibrary: line("Reading the library…")
        case .listingLibrary(.people): line("Reading the library: people")
        case .listingLibrary(.albums): line("Reading the library: albums")
        case .listingLibrary(.namedFaces): line("Reading the library: named faces")
        case .listingLibrary: line("Reading the library…")
        case .savingLibrary(.photos, let done, let total): line("Saving the listing: \(done * 100 / max(total, 1))%")
        case .savingLibrary(.albums, let done, let total): line("Saving albums: \(done) of \(total) album photos")
        case .savingLibrary(.events, let done, let total): line("Grouping photos into events: \(done * 100 / max(total, 1))%")
        case .savingLibrary(.places, let done, let total): line("Naming places: \(done * 100 / max(total, 1))%")
        case .savingLibrary: line("Saving the listing…")
        case .loadingModel: line("Loading the model (the first run compiles it for the Neural Engine)…")
        case .embedding(let progress, let rate):
            let left = rate > 0 ? " · \(Int(Double(progress.remaining) / rate / 60)) min left" : ""
            line("Embedding \(progress.embedded) of \(progress.total) · \(String(format: "%.1f", rate))/s\(left)")
        case .ready(let progress): line("Ready: \(progress.embedded) of \(progress.total) photos")
        case .readingCreators(let checked, let found): line("Reading creator apps: \(found) recorded in \(checked) originals")
        case .readingText(let read, let withText): line("Reading text: \(withText) of \(read) photos have some")
        case .describing(let described): line("Describing photos: \(described) done")
        case .readingFaces(let read, let faces): line("Reading faces: \(faces) in \(read) photos")
        case .paused(let reason, let progress): line("Paused (\(reason.code)): \(progress.embedded) of \(progress.total) photos")
        @unknown default: break
        }
    }

    static func line(_ text: String) {
        guard isTerminal else { return }
        printError("\r\u{1B}[2K" + text)
    }

    static func finish() {
        if isTerminal { printError("\n") }
    }
}
