public import Foundation
@_spi(PoolCLI) import PoolSources

extension ImageFailure {
    /// Stable, for scripts and agents: what `pool export` lists beside a photo it could not load.
    public var code: String {
        switch self {
        case .missing: "image.missing"
        case .notOnDevice: "image.not_on_this_mac"
        case .timedOut: "image.timed_out"
        case .cancelled: "cancelled"
        case .unreadable: "image.unreadable"
        case .notAnswering: "source.not_answering"
        @unknown default: "image.unreadable"
        }
    }

    public var message: String {
        switch self {
        case .missing: "Its source no longer has it."
        case .notOnDevice: "It is only in iCloud and was not downloaded."
        case .timedOut: "Loading it ran out of time; one that is only in iCloud has to download first."
        case .cancelled: "Cancelled."
        case .unreadable(let reason): reason
        case .notAnswering(let path):
            "The file \(path) did not open within \(FolderSource.answerLimit.components.seconds) s: most likely macOS is asking at the Mac whether pool may read its folder, and nobody has answered."
        @unknown default: "It could not be loaded."
        }
    }
}

/// Every failure `pool` reports: a stable code for scripts and agents, a message, a hint with the
/// fix, and the process exit code.
public enum PoolError: Error, Sendable, Hashable {
    case access(AccessFailure)
    case indexing(IndexProgress)
    case query(QueryFailure)
    case model(ModelFailure)
    case notFound([String])
    case indexerRunning(pid: Int32)
    case storage(String)
    /// The index holds migrations this build does not know: a newer pool made it.
    case newerIndex
    case io(String)
    case verifier(String)
    case places(PlacesFailure)
    case config(String)
    case people(PeopleFailure)
    /// `pool uninstall --yes` removed what it could; each entry is one thing left, with why.
    case uninstallIncomplete([String])
    case change(ChangeProblem)
    /// A folder (its path) that did not open in time: macOS may be asking the person whether pool may read it.
    case notAnswering(String)
    case cancelled

    /// What can go wrong with people: the faces in the index, and what the person said about them.
    public enum PeopleFailure: Sendable, Hashable {
        /// This macOS gives no face vector and no open face model is installed.
        case noFaceModel
        case faceModelNotInstalled(String)
        /// No photo has been read for faces yet.
        case notIndexed
        /// The name already belongs to someone.
        case nameTaken(String)
        /// Another writer saved the people file first.
        case changed
        case nothingToUndo
        case unknownFace(String)
        case storeUnreadable(String)
        /// The command draws on a terminal, and there is none.
        case noTerminal
        /// The program a face model of the settings names is not there or cannot run: its id and command.
        case connectorMissing(String, command: String)
        /// The program exited, or said something that is not `pool-faces/1`: its id and what happened.
        case connectorFailed(String, reason: String)
        /// The program gave no answer in time: its id, the request and the seconds waited.
        case connectorTimedOut(String, request: String, seconds: Int)
        /// A face model's own licence, which only the person accepts: its id, licence and where to read it.
        case licenseNotAccepted(String, license: String, url: String?)
    }

    public typealias AccessFailure = SourceError.AccessFailure

    /// Why a change to a library was not made.
    public enum ChangeProblem: Sendable, Hashable {
        /// This source makes no change of this kind.
        case unsupported(source: String, kind: String)
        /// The source's reason for refusing, as a sentence.
        case refused(String)
        /// Several albums go by this title; their ids.
        case ambiguousAlbum(String, ids: [String])
        /// The person said no when macOS asked whether pool may make the change.
        case declined
        /// macOS asked and nobody answered within this many seconds.
        case unanswered(seconds: Int)
        /// An earlier change of this kind is still waiting on the person's answer since then.
        case pending(kind: String, since: Date)
        case failed(String)
    }

    /// A source's `ChangeFailure`, as the CLI reports it.
    public init(_ failure: ChangeFailure, source: String) {
        self = switch failure {
        case .access(let failure): .access(failure)
        case .unsupported(let kind): .change(.unsupported(source: source, kind: kind.rawValue))
        case .unknownAlbum(let id): .query(.unknownName(.album, id, known: []))
        case .refused(let reason): .change(.refused(reason))
        case .declined: .change(.declined)
        case .failed(let reason): .change(.failed(reason))
        @unknown default: .change(.failed(String(describing: failure)))
        }
    }

    public init(_ error: SourceError) {
        self = switch error {
        case .access(let failure): .access(failure)
        case .unreadable(let reason): .io(reason)
        case .notAnswering(let path): .notAnswering(path)
        case .unknownSource(let id): .io("Unknown source \(id)")
        @unknown default: .io(String(describing: error))
        }
    }

    public init(_ error: PeopleError) {
        self = switch error {
        case .nameTaken(let name): .people(.nameTaken(name))
        case .nameInUse(let other, let current):
            .query(.invalidArgument("Someone else is already called \(other): pick another name, or say they are one person with `pool people merge \(Argv.quoted(current)) --into \(Argv.quoted(other))`."))
        case .changed: .people(.changed)
        case .nothingToUndo: .people(.nothingToUndo)
        case .unknownPerson(let id, let known): .query(.unknownName(.person, id, known: known))
        case .invalid(let reason): .query(.invalidArgument(reason))
        case .storeUnreadable(let reason): .people(.storeUnreadable(reason))
        case .unwritable(let reason), .locked(let reason): .io(reason)
        @unknown default: .io(String(describing: error))
        }
    }

    public init(_ error: FaceModelError) {
        self = switch error {
        case .unreadable(let reason): .model(.loadFailed(reason))
        case .readFailed(let reason): .io(reason)
        @unknown default: .io(String(describing: error))
        }
    }

    public init(_ error: CategoryError) {
        self = switch error {
        case .unreadable(let reason): .io(reason)
        case .downloadFailed(let reason): .model(.downloadFailed(reason))
        case .cancelled: .cancelled
        @unknown default: .io(String(describing: error))
        }
    }

    public init(_ error: IndexError) {
        self = switch error {
        case .storage(let reason): .storage(reason)
        case .newerIndex: .newerIndex
        case .indexerRunning(let pid): .indexerRunning(pid: pid)
        case .io(let reason): .io(reason)
        case .cancelled: .cancelled
        case .unknownName(let name, let value, let known): .query(.unknownName(NameKind(name), value, known: known))
        case .ambiguousAlbum(let title, let ids): .change(.ambiguousAlbum(title, ids: ids))
        @unknown default: .io(String(describing: error))
        }
    }

    /// A pass's failure as it was reported before the index had an error of its own; a screenshot
    /// labeler that cannot run is a model failing to load.
    public init(_ error: IndexingError<PoolError>) {
        self = switch error {
        case .index(let error): PoolError(error)
        case .source(let error): PoolError(error)
        case .photoLabeler(let error): PoolError(error)
        case .screenshotLabeler(.unreadable(let reason)): .model(.loadFailed(reason))
        case .screenshotLabeler(let error): PoolError(error)
        case .failed(let error): error
        case .cancelled: .cancelled
        @unknown default: .io(String(describing: error))
        }
    }

    /// A refused query in the words of the options that made it.
    public init(_ error: QueryError) {
        self = switch error {
        case .empty: .query(.emptyQuery)
        case .conflict(.screenshotsExcluded): .query(.invalidArgument("--screenshot and --no-screenshots exclude each other"))
        case .conflict(.durationsCrossed): .query(.invalidArgument("--min-duration is above --max-duration, so no video can match"))
        case .conflict(.aloneWithoutPeople): .query(.invalidArgument("--alone needs --person: it leaves out photos that show anyone but the people named"))
        case .limitOutOfRange(let limit): .query(.limitOutOfRange(limit))
        case .offsetOutOfRange(let offset): .query(.offsetOutOfRange(offset))
        case .fromNotBeforeTo: .query(.invalidDate("--from must be before --to: --to is the first day left out."))
        case .blankWord: .query(.invalidArgument("--words needs at least one word"))
        case .hybridWithoutRankedText: .query(.invalidArgument("--hybrid needs search text and relevance order"))
        case .invalidRegion(let reason): .query(.invalidRegion(reason))
        case .invalidAreas(let reason): .query(.invalidAreas(reason))
        @unknown default: .query(.invalidArgument(String(describing: error)))
        }
    }

    /// A failed search: its own refusals, and what the index, the people code or the model threw, as it was.
    public init(_ error: SearchError<PoolError>) {
        self = switch error {
        case .invalidQuery(let error): PoolError(error)
        case .notIndexed(let model): .model(.notIndexed(model))
        case .indexing(let progress): .indexing(progress)
        case .notFound(let id): .notFound([id])
        case .failed(let error): error
        @unknown default: .io(String(describing: error))
        }
    }

    public init(_ error: PlacesError) {
        self = switch error {
        case .downloadFailed(let reason): .places(.downloadFailed(reason))
        case .unverifiedArchive: .places(.downloadFailed("POOL_PLACES_URL is not a file, so set POOL_PLACES_SHA256 to the archive's SHA-256"))
        case .failed(let reason): .io(reason)
        case .cancelled: .cancelled
        @unknown default: .io(String(describing: error))
        }
    }

    public init(_ error: ModelError) {
        self = switch error {
        case .unknown(let id): .model(.unknown(id))
        case .notInstalled(let id): .model(.notInstalled(id))
        case .downloadFailed(let reason): .model(.downloadFailed(reason))
        case .checksumMismatch(let file): .model(.checksumMismatch(file))
        case .unwritable(let reason): .io(reason)
        case .loadFailed(let reason): .model(.loadFailed(reason))
        case .conversionFailed(let reason): .model(.conversionFailed(reason))
        case .invalidArgument(let reason): .query(.invalidArgument(reason))
        case .cancelled: .cancelled
        @unknown default: .io(String(describing: error))
        }
    }

    public enum QueryFailure: Sendable, Hashable {
        case emptyQuery
        case invalidRegion(String)
        case invalidDate(String)
        case invalidAreas(String)
        case limitOutOfRange(Int)
        case offsetOutOfRange(Int)
        case invalidArgument(String)
        /// Arguments the parser refused, with what a mistyped command or option could have meant.
        case usage(String, suggestions: [String])
        /// A filter value that names nothing the index knows, with the closest names it does know.
        case unknownName(NameKind, String, known: [String])
    }

    public enum NameKind: String, Sendable, Hashable, CaseIterable {
        case place, category, album, person, event, source, group

        init(_ name: IndexError.Name) {
            self = switch name {
            case .place: .place
            case .category: .category
            case .album: .album
            case .event: .event
            case .source: .source
            @unknown default: NameKind(rawValue: name.rawValue) ?? .source
            }
        }

        /// The command that lists the valid names.
        var listCommand: String {
            switch self {
            case .place: "pool places"
            case .category: "pool categories"
            case .album: "pool albums"
            case .person: "pool people"
            case .event: "pool events"
            case .source: "pool sources"
            case .group: "pool people groups"
            }
        }
    }

    public enum PlacesFailure: Sendable, Hashable {
        case notInstalled
        case downloadFailed(String)
    }

    public enum ModelFailure: Sendable, Hashable {
        case notInstalled(String)
        /// Installed, but no photo has a vector from it and nothing is indexing with it.
        case notIndexed(String)
        case unknown(String)
        case licenseNotAccepted(String)
        case converterMissing
        case conversionFailed(String)
        case keyMissing(String)
        /// The provider refused the key it was sent.
        case keyRejected(String)
        /// The model, and the host its photos would go to when that is known.
        case uploadNotAccepted(String, host: String?)
        case remoteFailed(String)
        /// The provider refused this request's content (one photo it will not take); others may pass.
        case remoteRejected(String)
        case downloadFailed(String)
        case checksumMismatch(String)
        case loadFailed(String)
    }

    public var code: String {
        switch self {
        case .access(.notDetermined): "access.not_determined"
        case .access(.denied): "access.denied"
        case .access(.restricted): "access.restricted"
        case .access(.limited): "access.limited"
        case .indexing: "indexing"
        case .query(.emptyQuery): "query.empty"
        case .query(.invalidRegion): "query.invalid_region"
        case .query(.invalidDate): "query.invalid_date"
        case .query(.invalidAreas): "query.invalid_areas"
        case .query(.limitOutOfRange): "query.limit_out_of_range"
        case .query(.offsetOutOfRange): "query.offset_out_of_range"
        case .query(.invalidArgument), .query(.usage): "query.invalid_argument"
        case .query(.unknownName(let kind, _, _)): "query.unknown_\(kind.rawValue)"
        case .model(.notInstalled): "model.not_installed"
        case .model(.notIndexed): "model.not_indexed"
        case .model(.unknown): "model.unknown"
        case .model(.licenseNotAccepted): "model.license_not_accepted"
        case .model(.converterMissing): "model.converter_missing"
        case .model(.conversionFailed): "model.conversion_failed"
        case .model(.keyMissing): "model.key_missing"
        case .model(.uploadNotAccepted): "model.upload_not_accepted"
        case .model(.keyRejected): "model.key_rejected"
        case .model(.remoteFailed): "model.remote_failed"
        case .model(.remoteRejected): "model.remote_rejected"
        case .model(.downloadFailed): "model.download_failed"
        case .model(.checksumMismatch): "model.checksum_mismatch"
        case .model(.loadFailed): "model.load_failed"
        case .notFound: "not_found"
        case .indexerRunning: "indexing.busy"
        case .storage: "storage"
        case .newerIndex: "storage.newer_version"
        case .io: "io"
        case .verifier: "verify.failed"
        case .config: "config.invalid"
        case .people(.noFaceModel): "people.no_face_model"
        case .people(.faceModelNotInstalled): "people.face_model_not_installed"
        case .people(.notIndexed): "people.not_indexed"
        case .people(.nameTaken): "people.name_taken"
        case .people(.changed): "people.changed"
        case .people(.nothingToUndo): "people.nothing_to_undo"
        case .people(.unknownFace): "people.unknown_face"
        case .people(.storeUnreadable): "people.store_unreadable"
        case .people(.noTerminal): "people.no_terminal"
        case .people(.connectorMissing): "people.connector_missing"
        case .people(.connectorFailed): "people.connector_failed"
        case .people(.connectorTimedOut): "people.connector_timed_out"
        case .people(.licenseNotAccepted): "people.license_not_accepted"
        case .places(.notInstalled): "places.not_installed"
        case .places(.downloadFailed): "places.download_failed"
        case .uninstallIncomplete: "uninstall.incomplete"
        case .change(.unsupported): "change.unsupported"
        case .change(.refused): "change.refused"
        case .change(.ambiguousAlbum): "change.ambiguous_album"
        case .change(.declined): "change.declined"
        case .change(.unanswered): "change.unanswered"
        case .change(.pending): "change.pending"
        case .change(.failed): "change.failed"
        case .notAnswering: "source.not_answering"
        case .cancelled: "cancelled"
        @unknown default: "access.unavailable"
        }
    }

    public var message: String {
        switch self {
        case .access(.notDetermined): "pool has not been given Photos access yet."
        case .access(.denied): "Photos access is denied."
        case .access(.restricted): "Photos access is restricted on this Mac."
        case .access(.limited): "Photos access is limited to selected photos."
        case .indexing(let progress): "Indexed \(progress.embedded) of \(progress.total) photos."
        case .query(.emptyQuery): "The search has no text and no filters."
        case .query(.invalidRegion(let reason)): "Invalid region: \(reason)"
        case .query(.invalidDate(let reason)): reason
        case .query(.invalidAreas(let reason)): "Invalid areas file: \(reason)"
        case .query(.limitOutOfRange(let limit)): "--limit must be \(Paging.limits.lowerBound) to \(Paging.limits.upperBound); got \(limit)."
        case .query(.offsetOutOfRange(let offset)): "--offset must be \(Paging.offsets.lowerBound) to \(Paging.offsets.upperBound); got \(offset)."
        case .query(.invalidArgument(let reason)), .query(.usage(let reason, _)): reason
        case .query(.unknownName(let kind, let value, let known)):
            "There is no \(kind.rawValue) called \(value) in the index." + (known.isEmpty ? "" : " Close: \(known.joined(separator: ", ")).")
        case .model(.notInstalled(let id)): "The search model \(id) is not installed."
        case .model(.notIndexed(let id)): "No photo has been indexed with \(id) yet, and nothing is indexing with it."
        case .model(.unknown(let id)): "There is no search model called \(id)."
        case .model(.licenseNotAccepted(let id)):
            "\(id) is under \((try? SearchModel.named(id))?.license ?? "its own licence"); installing it means accepting that licence."
        case .model(.converterMissing): "Converting an optional model needs uv, which is not installed."
        case .model(.conversionFailed(let reason)): "The model conversion failed: \(reason)"
        case .model(.keyMissing(let provider)): "There is no API key for \(provider)."
        case .model(.uploadNotAccepted(let id, let host)): "\(id) runs at \(host ?? "a provider"): it uploads every photo it reads there."
        case .model(.keyRejected(let reason)): "The provider refused the API key: \(reason)"
        case .model(.remoteFailed(let reason)): "The remote model failed: \(reason)"
        case .model(.remoteRejected(let reason)): "The provider refused the request: \(reason)"
        case .model(.downloadFailed(let reason)): "The model download failed: \(reason)"
        case .model(.checksumMismatch(let file)): "A downloaded model file failed verification: \(file)"
        case .model(.loadFailed(let reason)): "The search model could not load: \(reason)"
        case .notFound(let ids): "No photo with id \(ids.joined(separator: ", "))."
        case .indexerRunning(let pid): "Another pool index is already running (pid \(pid))."
        case .storage(let reason): "The index database failed: \(reason)"
        case .newerIndex: "The index was made by a newer version of pool."
        case .io(let reason): reason
        case .verifier(let reason): "The decision model could not answer: \(reason)"
        case .config(let reason): reason
        case .people(.noFaceModel): "This macOS gives no face vector of its own, and no open face model is installed."
        case .people(.faceModelNotInstalled(let id)): "The face model \(id) is not installed."
        case .people(.notIndexed): "No photo has been read for faces yet."
        case .people(.nameTaken(let name)): "Someone is already called \(name)."
        case .people(.changed): "The people file changed while this ran; nothing was written."
        case .people(.nothingToUndo): "There is no decision to take back."
        case .people(.unknownFace(let id)): "There is no face \(id) in the index."
        case .people(.storeUnreadable(let reason)): "The people file could not be read: \(reason)"
        case .people(.noTerminal): "`pool people review` draws on a terminal, and this is not one."
        case .people(.connectorMissing(let id, let command)): "The face model \(id) runs \(command), which is not there or cannot run."
        case .people(.connectorFailed(let id, let reason)): "The face model \(id) stopped: \(reason)"
        case .people(.connectorTimedOut(let id, let request, let seconds)): "The face model \(id) gave no answer to \(request) within \(seconds) s; pool ended it."
        case .people(.licenseNotAccepted(let id, let license, _)): "The face model \(id) comes under \(license), which only the person accepts."
        case .places(.notInstalled): "Place names and outlines are not installed, so places cannot be searched by name yet."
        case .places(.downloadFailed(let reason)): "The place data download failed: \(reason)"
        case .uninstallIncomplete(let left): "Some of pool could not be removed: \(left.joined(separator: "; "))."
        case .change(.unsupported(let source, let kind)): "pool only reads \(source): changes such as \(kind) go to the Photos library alone."
        case .change(.refused(let reason)): reason
        case .change(.ambiguousAlbum(let title, let ids)): "\(ids.count) albums are called \(title)."
        case .change(.declined): "macOS asked whether pool may make this change, and the answer was no. Nothing was changed."
        case .change(.unanswered(let seconds)): "The change was not finished within \(seconds) seconds: most likely macOS is asking at the Mac whether pool may make it, and nobody has answered. A question on the screen stays there: if the person agrees later, the change is still made."
        case .change(.pending(let kind, let since)):
            "macOS may still be asking at the Mac about an earlier change (\(kind), \(since.formatted(date: .abbreviated, time: .shortened))), so pool does not ask about another."
        case .change(.failed(let reason)): "The change was not made: \(reason)"
        case .notAnswering(let path):
            "The folder \(path) did not open within \(FolderSource.answerLimit.components.seconds) s: most likely macOS is asking at the Mac whether pool may read it, and nobody has answered."
        case .cancelled: "Cancelled."
        @unknown default: "Photos access is not available."
        }
    }

    public var hint: String? {
        switch self {
        case .access(.notDetermined): "Run `pool permissions request` in Terminal."
        case .access(.denied), .access(.limited):
            "In System Settings > Privacy & Security > Photos, turn on full access for Pool CLI; the person at the Mac must do it."
        case .access(.restricted): "A device management profile blocks Photos access."
        case .indexing: "Run `pool index`, or pass --partial to search what is indexed."
        case .model(.notInstalled(let id)): "Run `pool models install \(id)`, or `pool models use siglip2`."
        case .model(.downloadFailed), .model(.checksumMismatch): "Run `pool models install`."
        case .model(.notIndexed(let id)):
            "Search without --model to use the active one. Indexing with \(id) is a long job (`pool index --model \(id)`; minutes to an hour for a large library): ask the person first."
        case .model(.unknown): "`pool models` lists them."
        case .model(.licenseNotAccepted(let id)):
            "Read it at \((try? SearchModel.named(id))?.licenseURL?.absoluteString ?? "the model's page"), then add --accept-license. Pool never hosts these weights: they download from the author's Hugging Face page and convert on this Mac."
        case .model(.converterMissing): "`brew install uv` (or see docs.astral.sh/uv); uv fetches the Python and packages the converter needs."
        case .model(.conversionFailed): "Run it again; downloads resume. The converter needs about 10 GB free while it works."
        case .model(.keyMissing(let provider)):
            "Pipe it in with `pbpaste | pool keys set \(Argv.quoted(provider))`\(Provider.builtIn.first { $0.id == provider }?.environment.first.map { ", or set \($0)" } ?? "")."
        case .model(.uploadNotAccepted): "Ask the person first. Only with their agreement, run it again with --accept-upload; for a search model that is `pool models install <id> --accept-upload`, which records where its photos go."
        case .model(.keyRejected): "`pool providers` shows which key is set; store a working one with `pbpaste | pool keys set <provider>`."
        case .model(.remoteFailed): "Check the network and `pool keys`; it is safe to run again."
        case .query(.emptyQuery): "Pass search text or at least one filter; `pool similar <id>` finds photos like one."
        case .query(.invalidDate): "Dates are YYYY-MM-DD, in this Mac's time zone; --from is included, --to is not, so --from must be before --to."
        case .query(.invalidRegion): "A point is lat,lon (41.69,44.80); a box is south,west,north,east; a radius is 150m or 1.5km."
        case .query(.invalidAreas): "Areas are GeoJSON (points, polygons, multipolygons) or CSV lines of lat,lon[,name]."
        case .query(.invalidArgument), .query(.usage): "`pool <command> --help` lists a command's options; `pool commands --summary` lists every command."
        case .query(.unknownName(.event, _, _)): "`pool events` lists them; a result's `event` is the id to pass."
        case .query(.unknownName(.source, _, _)): "`pool sources` lists them; pass an id exactly as it is listed."
        case .query(.unknownName(.group, _, _)): "`pool people groups` lists them; a group is g and its number, a person their name or id."
        case .query(.unknownName(let kind, _, _)): "`\(kind.listCommand)` lists the names the index knows; spelling counts, case does not."
        case .notFound: "Ids come from results: run a search and use a result's `id` unchanged."
        case .query(.limitOutOfRange), .query(.offsetOutOfRange): Paging.hint
        case .verifier:
            "The default decider is Clef-flash through Ollama on this Mac: `brew install ollama`, `brew services start ollama`, `ollama pull \(Deciders.localClef)`. `pool deciders` lists the others; `--decider` or `pool config set verify.decider` picks one."
        case .places(.notInstalled):
            "Run `pool places install` first (about \(Places.megabytes) MB, once). Coordinates work without it: --near, --bbox and --areas."
        case .places(.downloadFailed): "Run `pool places install` again."
        case .people(.noFaceModel): "Run `pool people models install sface` (a download and a conversion on this Mac, a few minutes)."
        case .people(.faceModelNotInstalled(let id)): "Run `pool people models install \(id)`, then run the command again."
        case .people(.notIndexed): "Run `pool index --people`; it reads every photo once, minutes for a large library, longer for photos stored only in iCloud."
        case .people(.nameTaken(let name)): "Add --merge to say these faces are \(name) too, or pick another name."
        case .people(.changed): "Run the command again."
        case .people(.unknownFace): "Face ids come from `pool people sheet`; a rebuilt index gives faces new ids."
        case .people(.storeUnreadable): "Names and merges live in people.json in pool's data folder. Move the broken file aside to start empty; nothing in the index is lost."
        case .people(.noTerminal): "An agent names people with the plain commands: list the groups, write a sheet, show it to the person, name by id."
        case .people(.connectorMissing(let id, _)): "Install the program, or correct the command of the face model \(id) in pool's settings file (`pool config show` names it)."
        case .people(.connectorFailed): "The program is the person's own, not pool's: its maker or its own log says why it stopped. Faces read before it stopped are kept."
        case .people(.connectorTimedOut): "Run the command again; faces read before the stop are kept. When it keeps happening, the program is stuck: ask its maker."
        case .people(.licenseNotAccepted(_, _, let url)):
            "Read it at \(url ?? "its maker's page") and ask the person; only they add --accept-license. The program and the model are theirs, not pool's."
        case .newerIndex: "Update pool to the version that made the index, or a later one; this version leaves the index as it is."
        case .uninstallIncomplete: "Everything else is removed. Fix what each reason says (a folder's permissions, a file that is locked), then run the same command again: what is gone stays gone."
        case .notAnswering:
            "Ask the person at the Mac to answer the question macOS shows about this folder (a disk that is asleep or a network share answers on its own), then run the command again."
        case .indexerRunning: "Search works meanwhile. `pool status` shows its progress; `pool service uninstall` stops the background service."
        case .change(.unsupported): "Only the Photos library takes changes; a folder is read as it is."
        case .change(.ambiguousAlbum(_, let ids)): "Name the album by its id: \(ids.joined(separator: ", "))."
        case .change(.declined): "Run it again only once the person wants it."
        case .change(.pending): "Ask the person to answer the question on the Mac's screen, then run `pool index`: once the index shows that the earlier change went through, this command runs. If they said no, or no question is there, add --ask-again."
        case .change(.unanswered): "Do not run it again: that could ask a second time. Ask the person to look at the Mac's screen for a question from macOS. What happened shows once `pool index` has read the library again: `pool show` and `pool albums` read the index, which this command left as it was."
        case .change(.refused): "Nothing was changed. Run `pool index` so the index matches the library, or name the album by its id from `pool albums`."
        case .change(.failed): "Photos did not make the change; nothing else was changed. `pool changes` lists what pool changed before."
        case .model(.remoteRejected): "The provider refused this one request, not the key; the rest of the run goes on without it."
        case .model(.loadFailed): "`pool doctor` checks the model; `pool models install` fetches the built-in one again."
        case .people(.nothingToUndo): "`pool people groups` lists the groups and who they are now."
        case .storage: "`pool doctor` checks the index; run the command again, and when it keeps failing, report the message."
        case .io: "The message names the file or folder: check that it exists and that this user may read and write it, then run the command again."
        case .config: "`pool config show` lists every setting in effect and the file it comes from; the message says which key or value is wrong."
        case .cancelled: "Run the command again to finish; what it saved before the stop is kept."
        default: nil
        }
    }

    /// Commands that resolve the failure, for agents; `hint` says the same for people.
    public var next: [Next] {
        switch self {
        case .access(.notDetermined):
            [Next("pool permissions request", why: "Shows the Photos prompt; the person at the Mac must answer it.")]
        case .access(.denied), .access(.limited):
            [Next(#"open "x-apple.systempreferences:com.apple.preference.security?Privacy_Photos""#, why: "Opens that list in System Settings; the person turns on full access in the Pool CLI row.")]
        case .indexing:
            [Next("pool status", why: "Shows how far indexing has got.")]
        case .indexerRunning:
            [Next("pool status", why: "Shows the running indexer's progress.")]
        case .places:
            [Next("pool places install", why: "Downloads place names and outlines once; then run the command again.")]
        case .model(.notInstalled(let id)):
            [Next("pool models install \(id)", why: "Installs the model."), Next("pool models use siglip2", why: "Goes back to the default model.")]
        case .model(.downloadFailed), .model(.checksumMismatch):
            [Next("pool models install", why: "Downloads and verifies the search model.")]
        case .model(.unknown):
            [Next("pool models", why: "Lists every model and which are installed.")]
        case .query(.unknownName(let kind, _, _)):
            [Next(kind.listCommand, why: "Lists every \(kind.rawValue) the index knows.")]
        case .model(.keyMissing(let provider)):
            [Next("pool keys set \(Argv.quoted(provider))", why: "Stores the key from stdin in pool's keys file; the person provides it.")]
        case .people(.noFaceModel):
            [Next("pool people models install sface", why: "Converts the small open face model on this Mac; then run the command again.")]
        case .people(.faceModelNotInstalled(let id)):
            [Next("pool people models install \(Argv.quoted(id))", why: "Installs the face model the command asked for; then run the command again.")]
        case .people(.notIndexed):
            [PeopleDesk.findFaces]
        case .people(.nameTaken):
            [Next(Argv.rerun(setting: "--merge", to: nil), why: "Says these faces are that person too."), Next("pool people", why: "Lists everyone with a name.")]
        case .people(.changed):
            [Next(Argv.rerun(), why: "The same command again.")]
        case .people(.noTerminal):
            [
                PeopleDesk.unnamedGroups,
                Next("pool people sheet g1 --out \(Next.sheetFile("pool-faces.jpg"))", why: "Writes a group's best faces to one picture to show the person."),
                Next("pool people name --help", why: "How to name a group once the person says who it is."),
            ]
        case .people(.nothingToUndo), .people(.unknownFace):
            [Next("pool people groups", why: "Lists the groups of faces and who they are.")]
        case .people(.connectorMissing):
            [Next("pool config show", why: "Shows the settings file that names the program.")]
        case .people(.connectorFailed), .people(.licenseNotAccepted):
            [Next("pool people models", why: "Lists the face models, the programs of the settings file among them.")]
        case .people(.connectorTimedOut):
            [Next(Argv.rerun(), why: "The same command again.")]
        case .uninstallIncomplete:
            [Next("pool uninstall", why: "Lists what is left and changes nothing; removing it is the person's decision.")]
        case .change(.ambiguousAlbum):
            [Next("pool albums", why: "Lists every album with its id and kind.")]
        case .change(.pending), .change(.unanswered):
            [Next("pool changes", why: "Lists what pool changed and which change is still waiting on the person.")]
        case .notAnswering:
            [Next(Argv.rerun(), why: "The same command again, once the person has answered macOS's question at the Mac.")]
        case .model(.loadFailed), .storage:
            [Next("pool doctor", why: "Checks access, model, index and service in one go.")]
        default: []
        }
    }

    /// Names close to what was typed, for an unknown name or a mistyped command or option.
    public var suggestions: [String] {
        switch self {
        case .query(.unknownName(_, _, let known)): known
        case .query(.usage(_, let suggestions)): suggestions
        case .change(.ambiguousAlbum(_, let ids)): ids
        default: []
        }
    }

    /// One instance of every code, for `pool commands`.
    public static let catalog: [PoolError] = [
        .access(.notDetermined), .access(.denied), .access(.restricted), .access(.limited),
        .indexing(IndexProgress(total: 0, embedded: 0, failed: 0, located: 0)),
        .query(.emptyQuery), .query(.invalidRegion("")), .query(.invalidDate("")), .query(.invalidAreas("")),
        .query(.limitOutOfRange(0)), .query(.offsetOutOfRange(0)), .query(.invalidArgument("")),
        .query(.unknownName(.place, "<name>", known: [])), .query(.unknownName(.category, "<name>", known: [])),
        .query(.unknownName(.album, "<name>", known: [])), .query(.unknownName(.person, "<name>", known: [])),
        .query(.unknownName(.event, "<id>", known: [])), .query(.unknownName(.source, "<id>", known: [])),
        .query(.unknownName(.group, "<id>", known: [])),
        .people(.noFaceModel), .people(.faceModelNotInstalled("<id>")), .people(.notIndexed), .people(.nameTaken("<name>")), .people(.changed),
        .people(.nothingToUndo), .people(.unknownFace("<id>")), .people(.storeUnreadable("")), .people(.noTerminal),
        .people(.connectorMissing("<id>", command: "<path>")), .people(.connectorFailed("<id>", reason: "")),
        .people(.connectorTimedOut("<id>", request: "<request>", seconds: 0)), .people(.licenseNotAccepted("<id>", license: "", url: nil)),
        .model(.notInstalled("<id>")), .model(.notIndexed("<id>")), .model(.unknown("<id>")), .model(.licenseNotAccepted("<id>")), .model(.converterMissing),
        .model(.conversionFailed("")), .model(.keyMissing("<provider>")), .model(.keyRejected("")), .model(.uploadNotAccepted("", host: nil)), .model(.remoteFailed("")), .model(.remoteRejected("")),
        .model(.downloadFailed("")), .model(.checksumMismatch("")), .model(.loadFailed("")),
        .notFound([]), .indexerRunning(pid: 0), .storage(""), .newerIndex, .io(""), .verifier(""), .places(.notInstalled), .places(.downloadFailed("")), .config(""), .uninstallIncomplete([]), .cancelled,
        .change(.unsupported(source: "<id>", kind: "<kind>")), .change(.refused("")), .change(.ambiguousAlbum("<title>", ids: ["<id>", "<id>"])),
        .change(.declined), .change(.unanswered(seconds: 0)), .change(.pending(kind: "<kind>", since: Date(timeIntervalSince1970: 0))), .change(.failed("")),
        .notAnswering("<path>"),
    ]

    public var isRetrySafe: Bool {
        switch self {
        case .indexing, .model(.downloadFailed), .model(.conversionFailed), .model(.remoteFailed), .verifier, .places(.downloadFailed), .people(.changed), .people(.connectorTimedOut), .uninstallIncomplete, .cancelled: true
        default: false
        }
    }

    /// Exit codes: 0 ok, 1 error, 3 Photos access, 4 still indexing, 64 bad arguments, 130 cancelled.
    public var exitCode: Int32 {
        switch self {
        case .access: 3
        case .indexing, .indexerRunning: 4
        case .query, .config, .model(.unknown), .model(.licenseNotAccepted), .model(.uploadNotAccepted): 64
        case .people(.nameTaken), .people(.unknownFace), .people(.noTerminal), .people(.licenseNotAccepted): 64
        case .change(.unsupported), .change(.ambiguousAlbum): 64
        case .cancelled: 130
        default: 1
        }
    }

    /// At a model boundary: a `PoolError` keeps its own code and hint, a cancellation stays one,
    /// and anything else is the model failing to load or run.
    static func loadFailure(_ error: any Error) -> PoolError {
        switch error {
        case let error as PoolError: error
        case let error as SourceError: PoolError(error)
        case let error as PeopleError: PoolError(error)
        case let error as FaceModelError: PoolError(error)
        case let error as QueryError: PoolError(error)
        case let error as PlacesError: PoolError(error)
        case let error as ModelError: PoolError(error)
        case let error as IndexError: PoolError(error)
        case is CancellationError: .cancelled
        default: .model(.loadFailed(error.localizedDescription))
        }
    }

    /// Maps any error at a boundary into `PoolError`, keeping cancellation as a case.
    public static func wrap(_ error: any Error) -> PoolError {
        switch error {
        case let error as PoolError: error
        case let error as SourceError: PoolError(error)
        case let error as PeopleError: PoolError(error)
        case let error as FaceModelError: PoolError(error)
        case let error as QueryError: PoolError(error)
        case let error as PlacesError: PoolError(error)
        case let error as ModelError: PoolError(error)
        case let error as IndexError: PoolError(error)
        case is CancellationError: .cancelled
        default: .io(error.localizedDescription)
        }
    }
}

extension PoolError: LocalizedError {
    public var errorDescription: String? { message }
    public var recoverySuggestion: String? { hint }
}

/// A source a pass left as it was, as `pool.index/1` lists it under `problems`: what a command reading it
/// alone would have failed with.
public struct SourceProblem: Sendable, Hashable, Encodable {
    public var source: String
    public var code: String
    public var message: String
    public var hint: String?
}

extension IndexSummary {
    public var problems: [SourceProblem] {
        notAnswering.map { id in
            let error = PoolError.notAnswering(id.hasPrefix(AssetSources.folderIDPrefix) ? String(id.dropFirst(AssetSources.folderIDPrefix.count)) : id)
            return SourceProblem(source: id, code: error.code, message: error.message, hint: error.hint)
        }
    }

    /// What the person can do about `problems`, `retry` being the pass to run again: both need them, so
    /// both are marked `writes`.
    public func problemNext(retry: String) -> [Next] {
        guard !notAnswering.isEmpty else { return [] }
        return [Next(retry, why: "The same pass again, once the person has answered macOS's question at the Mac.")]
            + notAnswering.map { Next("pool sources remove \(Argv.quoted($0))", why: "Forgets the folder and its photos instead; the person's decision.") }
    }
}

/// The bounds of every `--limit` and `--offset`, a search's (`PhotoQuery.validated`) and a listing's alike.
public enum Paging: Sendable {
    public static let limits = PhotoQuery.limits
    public static let offsets = PhotoQuery.offsets
    public static let hint = "--limit takes \(limits.lowerBound) to \(limits.upperBound) and --offset \(offsets.lowerBound) to \(offsets.upperBound); the `--offset` in `next` is the next page."

    public static func check(limit: Int, offset: Int) throws(PoolError) {
        guard limits.contains(limit) else { throw .query(.limitOutOfRange(limit)) }
        guard offsets.contains(offset) else { throw .query(.offsetOutOfRange(offset)) }
    }
}
