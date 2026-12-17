public import Foundation
@_spi(PoolCLI) import PoolIndexSQLite

/// Folders pool writes under the temporary directory, by the prefix of their names.
public enum TemporaryFolders: Sendable {
    /// Sheets `pool people review` writes when the person presses `o`.
    public static let reviewSheets = "pool-review-"
    /// Copies of face models `pool bench --faces` measures.
    public static let faceBench = "pool-face-bench-"
    /// The pictures a face connector's session hands its program.
    public static let connectorPictures = "pool-faces-"
    /// The generated photos `pool bench --background` keeps between runs.
    public static let backgroundBench = "pool-bench-background"
    public static let prefixes = [reviewSheets, faceBench, connectorPictures]

    /// Whether `name` is one of these folders' names; the bench's folder by its whole name.
    public static func owns(_ name: String) -> Bool {
        name == backgroundBench || prefixes.contains { name.hasPrefix($0) }
    }

    /// A folder named `<prefix><pid>-<UUID>` whose process ended without removing it (a crash, a kill): removed by
    /// the next process that writes such folders. Anything else of that prefix, a file or a link included, stays.
    public static func removeLeftovers(_ prefix: String) {
        let manager = FileManager.default
        let folder = manager.temporaryDirectory
        for name in (try? manager.contentsOfDirectory(atPath: folder.path)) ?? [] where name.hasPrefix(prefix) {
            let parts = name.dropFirst(prefix.count).split(separator: "-", maxSplits: 1)
            guard parts.count == 2, let owner = pid_t(parts[0]), UUID(uuidString: String(parts[1])) != nil else { continue }
            let url = folder.appending(path: name)
            guard (try? manager.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType == .typeDirectory else { continue }
            if owner == getpid() || kill(owner, 0) == 0 || errno == EPERM { continue }
            try? manager.removeItem(at: url)
        }
    }
}

/// How `pool uninstall` treats one entry pool wrote, recognised by name or by what is inside.
public enum OwnedEntry: Sendable {
    /// A file: removed only when a regular file or a link stands there.
    case file
    /// A folder pool made whole, recognised by its mark: removed with everything in it.
    case tree
    /// A folder pool writes into: only the entries it recognises go, then the folder when empty.
    case folder(@Sendable (String, URL) -> OwnedEntry?)
}

/// The copy pool's installer (`install.sh`) puts in place:
/// `<prefix>/share/pool` with the app `pool` is the executable of and a release's licence files, and
/// the link `<prefix>/bin/pool` to that executable.
public struct InstalledCopy: Sendable, Hashable {
    public var folder: URL
    public var link: URL

    public init(folder: URL, link: URL) {
        self.folder = folder
        self.link = link
    }

    /// The installer's layout under a prefix (`POOL_INSTALL_PREFIX`, `~/.local` by default).
    public init(prefix: URL) {
        self.init(folder: prefix.appending(path: "share/pool"), link: prefix.appending(path: "bin/pool"))
    }

    /// The copy `program` is, for any prefix, when the installer's mark, by either name, stands beside
    /// it; nil when it was installed some other way, since a package manager may use the same layout.
    public static func layout(of program: URL) -> InstalledCopy? {
        guard isPlaced(program) else { return nil }
        let prefix = placement.reduce(program.resolvingSymlinksInPath()) { url, _ in url.deletingLastPathComponent() }
        let copy = InstalledCopy(prefix: prefix)
        let marked = markerNames.contains { name in
            (try? FileManager.default.attributesOfItem(atPath: copy.folder.appending(path: name).path))?[.type] as? FileAttributeType == .typeRegular
        }
        return marked ? copy : nil
    }

    /// The app `pool` is the executable of, which `Release/app.sh` assembles.
    public static let appName = "Pool CLI.app"
    public var app: URL { folder.appending(path: Self.appName) }
    public var binary: URL { app.appending(path: "Contents/MacOS/pool") }

    /// Where the executable sits under a prefix.
    private static let placement = ["share", "pool", appName, "Contents", "MacOS", "pool"]

    /// The installer writes this beside the app; without it the copy is someone else's.
    public static let markerName = ".installed-by-pool-installer"
    public var marker: URL { folder.appending(path: Self.markerName) }
    /// The mark's name in installs before it was renamed; an upgrade replaces it with `markerName`.
    public static let oldMarkerName = ".installed-by-mise-sdk-cli-install"
    public static let markerNames: Set<String> = [markerName, oldMarkerName]

    /// Whether `program` sits where an installer puts it, under any prefix: a place that stays the
    /// same across updates, which the background service's launch agent names.
    public static func isPlaced(_ program: URL) -> Bool {
        program.resolvingSymlinksInPath().pathComponents.suffix(placement.count) == placement
    }

    /// The licence files a release carries beside the app; `LICENSE.md` and `LICENSES` are those of releases before Apache-2.0.
    static let licences: [String: OwnedEntry] = [
        "LICENSE": .file, "NOTICE": .file, "POOLKIT-TERMS.md": .file, "THIRD_PARTY_NOTICES.md": .file, "LICENSE.md": .file,
        "LICENSES": .folder { name, _ in oldLicenceTexts.contains(name) ? .file : nil },
    ]

    /// What an earlier release put in `LICENSES`; `install.sh` recognises the folder by the same two names.
    static let oldLicenceTexts: Set<String> = ["PolyForm-Noncommercial-1.0.0.md", "PolyForm-Small-Business-1.0.0.md"]

    /// What the installer copies into the folder: the app, the licence files and the mark.
    static func owned(_ name: String, _ url: URL) -> OwnedEntry? {
        name == appName ? .tree : markerNames.contains(name) ? .file : licences[name]
    }
}

/// `pool uninstall`: what pool wrote on this Mac, listed with its size, and removed only when the
/// person agreed. Only what pool wrote goes, recognised by name and kind; one item that cannot be
/// removed never stops the rest.
public struct Uninstall: Sendable {
    public enum Kind: String, Sendable, Hashable, Codable {
        case service, index, data, settings, logs, temporary, privacy, program
    }

    public enum State: String, Sendable, Hashable, Codable {
        /// `kept`: left in place, a folder holding entries pool did not put there or a link pointing elsewhere.
        case wouldRemove = "would_remove", removed, absent, failed, kept
    }

    public struct Item: Sendable, Hashable, Codable {
        public var kind: Kind
        /// A path, or a name for what has none: the service's label, a key's name, a bundle identifier.
        public var name: String
        /// For files and folders, what they hold.
        public var bytes: Int64?
        public var state: State
        public var reason: String?
        /// For a kept folder, how many of its entries pool did not put there.
        public var kept: Int?
    }

    /// Where each thing lives; the executable builds it from the code that owns each place.
    public struct Locations: Sendable {
        public var data: URL
        /// What pool writes in the data folder; nothing else there is touched.
        public var dataEntries: @Sendable (String, URL) -> OwnedEntry?
        public var index: URL
        /// The variable that put the index or the settings file where it is, when one did.
        public var indexOverride: String?
        public var settings: URL
        public var settingsOverride: String?
        public var logs: URL
        /// The names pool writes in the log folder.
        public var logFiles: [String]
        public var serviceLabel: String
        public var servicePlist: URL
        public var temporary: URL
        /// The identifier macOS holds the privacy grants under; nil when the binary carries none.
        public var bundleIdentifier: String?

        public init(
            data: URL, dataEntries: @escaping @Sendable (String, URL) -> OwnedEntry? = PoolData.owned, index: URL, indexOverride: String? = nil,
            settings: URL, settingsOverride: String? = nil, logs: URL, logFiles: [String], serviceLabel: String, servicePlist: URL,
            temporary: URL, bundleIdentifier: String?,
        ) {
            self.data = data
            self.dataEntries = dataEntries
            self.index = index
            self.indexOverride = indexOverride
            self.settings = settings
            self.settingsOverride = settingsOverride
            self.logs = logs
            self.logFiles = logFiles
            self.serviceLabel = serviceLabel
            self.servicePlist = servicePlist
            self.temporary = temporary
            self.bundleIdentifier = bundleIdentifier
        }

        /// Every index the run may remove: the one in use, and the data folder's own when `POOL_DATABASE`
        /// points elsewhere. Paths that reach one file are one index: it is an override when any of
        /// them came from a variable, and every lock an indexer could hold for it is taken once.
        var indexes: [IndexGroup] {
            var groups = [IndexGroup]()
            for (url, override) in [(index, indexOverride), (data.appending(path: PhotoStore.fileName), nil)] {
                if let at = groups.firstIndex(where: { $0.paths.contains { Uninstall.isSameFile($0, url) } }) {
                    if !groups[at].paths.contains(where: { $0.standardizedFileURL.path == url.standardizedFileURL.path }) { groups[at].paths.append(url) }
                    groups[at].override = groups[at].override ?? override
                } else {
                    groups.append(IndexGroup(paths: [url], override: override))
                }
            }
            return groups
        }
    }

    /// One index under every path it is reached by.
    struct IndexGroup {
        /// The paths as given, the one in use first; each goes as what stands there, a link as a link.
        var paths: [URL]
        /// The variable that named one of the paths: then the file must prove itself pool's.
        var override: String?

        /// Each path's own lock and its resolved one, once each: an indexer locks the path it was given.
        /// A resolved path's lock counts only when its file is a pool index: beside anyone else's
        /// database no lock file is created, written or removed.
        var locks: [URL] {
            var seen = Set<String>()
            return paths.flatMap { path in
                let resolved = path.resolvingSymlinksInPath()
                return resolved.path == path.path || !PhotoStore.isPoolIndex(at: resolved) ? [path] : [path, resolved]
            }.filter { path in
                seen.insert(path.deletingLastPathComponent().resolvingSymlinksInPath().appending(path: path.lastPathComponent).path).inserted
            }
        }
    }

    /// What reaches past the file system: launchd, the privacy database, the running binary.
    public struct Host: Sendable {
        public var serviceLoaded: @Sendable () -> Bool
        public var stopService: @Sendable () throws(PoolError) -> Void
        public var resetPrivacy: @Sendable (String) async throws(PoolError) -> Void
        public var program: URL

        public init(
            serviceLoaded: @escaping @Sendable () -> Bool, stopService: @escaping @Sendable () throws(PoolError) -> Void,
            resetPrivacy: @escaping @Sendable (String) async throws(PoolError) -> Void, program: URL,
        ) {
            self.serviceLoaded = serviceLoaded
            self.stopService = stopService
            self.resetPrivacy = resetPrivacy
            self.program = program
        }
    }

    public struct Program: Sendable, Hashable, Codable {
        public var path: String
        /// True for a copy pool's installer made, which uninstall removes; anything else is left to what installed it.
        public var installedCopy: Bool
    }

    public struct Totals: Sendable, Hashable, Codable {
        public var bytes: Int64
        public var wouldRemove: Int
        public var removed: Int
        public var absent: Int
        public var failed: Int
        public var kept: Int
    }

    public struct Report: Sendable, Hashable, Codable {
        /// False for the listing, true once removal ran.
        public var applied: Bool
        /// Ctrl-C stopped the removal: the items after the point it reached are as the listing shows them.
        public var cancelled: Bool
        public var items: [Item]
        public var totalCount: Int
        public var totals: Totals
        public var program: Program

        init(applied: Bool, cancelled: Bool = false, items: [Item], program: Program) {
            self.applied = applied
            self.cancelled = cancelled
            self.items = items
            self.program = program
            totalCount = items.count
            let counted = items.filter { $0.state == .wouldRemove || $0.state == .removed }
            totals = Totals(
                bytes: counted.reduce(0) { $0 + ($1.bytes ?? 0) },
                wouldRemove: items.count { $0.state == .wouldRemove }, removed: items.count { $0.state == .removed },
                absent: items.count { $0.state == .absent }, failed: items.count { $0.state == .failed },
                kept: items.count { $0.state == .kept },
            )
        }

        /// The run's one error: cancelled, or everything that failed. A listing never has one, and the
        /// privacy reset is best effort: reported, never the error.
        public var failure: PoolError? {
            guard applied else { return nil }
            if cancelled { return .cancelled }
            let failed = items.filter { $0.state == .failed && $0.kind != .privacy }
            guard !failed.isEmpty else { return nil }
            return .uninstallIncomplete(failed.map { "\($0.name) (\($0.reason ?? "unknown reason"))" })
        }
    }

    static let notAFile = "not a file pool writes"
    static let notAFolder = "not a folder pool writes"
    static let serviceStillLoaded = "the background service is still loaded"

    public let locations: Locations
    public let host: Host

    public init(locations: Locations, host: Host) {
        self.locations = locations
        self.host = host
    }

    private var installedCopy: InstalledCopy? { InstalledCopy.layout(of: host.program) }

    private var program: Program {
        Program(path: host.program.resolvingSymlinksInPath().path, installedCopy: installedCopy != nil)
    }

    private var logEntries: @Sendable (String, URL) -> OwnedEntry? {
        let names = Set(locations.logFiles)
        return { name, _ in names.contains(name) ? .file : nil }
    }

    /// Names in the data folder that the index items cover, so they are neither acted on twice nor counted as foreign.
    private var indexNamesInData: Set<String> {
        Set(locations.indexes.flatMap { group in group.paths.flatMap(Self.family) + group.locks.map(Self.lockFile) }
            .filter { Self.isSameFile($0.deletingLastPathComponent(), locations.data) }.map(\.lastPathComponent))
    }

    /// Whether two paths name one file: the same path with every link resolved, or, when both
    /// exist, the same device and inode.
    static func isSameFile(_ a: URL, _ b: URL) -> Bool {
        let (resolvedA, resolvedB) = (a.standardizedFileURL.resolvingSymlinksInPath(), b.standardizedFileURL.resolvingSymlinksInPath())
        if resolvedA.path == resolvedB.path { return true }
        func identity(_ url: URL) -> [Int]? {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let device = (attributes[.systemNumber] as? NSNumber)?.intValue,
                  let inode = (attributes[.systemFileNumber] as? NSNumber)?.intValue else { return nil }
            return [device, inode]
        }
        guard let first = identity(resolvedA), let second = identity(resolvedB) else { return false }
        return first == second
    }

    /// The index file first, then what SQLite writes beside it; the lock file is apart and goes last.
    private static func family(of index: URL) -> [URL] {
        ([""] + PhotoStore.companionSuffixes.filter { $0 != IndexLock.suffix }).map { URL(filePath: index.path + $0) }
    }

    private static func lockFile(of index: URL) -> URL { URL(filePath: index.path + IndexLock.suffix) }

    /// An index a variable named is removed only when it holds what pool writes there.
    private func indexRefusal(_ group: IndexGroup) -> String? {
        guard let variable = group.override, !PhotoStore.isPoolIndex(at: group.paths[0]) else { return nil }
        return "\(variable) points at a file that is not a pool index"
    }

    /// Each path of the index, then its companions only once it is gone: they hold changes not yet written back into it.
    private func indexItems(_ group: IndexGroup, acting: Bool, refusing: String?) -> [Item] {
        let ownership = indexRefusal(group)
        return group.paths.flatMap { indexItems($0, ownership: ownership, acting: acting, refusing: refusing) }
    }

    private func indexItems(_ url: URL, ownership: String?, acting: Bool, refusing: String?) -> [Item] {
        let index = (url: url, override: ownership)
        var main = file(.index, index.url, acting: false)
        if main.state == .wouldRemove {
            if let refusal = ownership {
                main.state = .failed
                main.reason = refusal
            } else {
                main = act(main, index.url, acting: acting, refusing: refusing)
            }
        }
        let mainStays = main.state == .failed || main.state == .kept
        let companions = Self.family(of: index.url).dropFirst().map { url -> Item in
            var item = file(.index, url, acting: false)
            guard item.state == .wouldRemove else { return item }
            if mainStays {
                item.state = .failed
                item.reason = "left in place: the index it belongs to is still there"
                return item
            }
            return act(item, url, acting: acting, refusing: refusing)
        }
        return ([main].filter { $0.state != .absent || index.url == locations.index } + companions.filter { $0.state != .absent })
    }

    /// The settings file; at a path `POOL_CONFIG` gave, only when it reads as pool's settings.
    private func settingsItem(acting: Bool) -> Item {
        var item = file(.settings, locations.settings, acting: false)
        guard item.state == .wouldRemove else { return item }
        if let variable = locations.settingsOverride, !PoolSettings.isPoolSettings(at: locations.settings) {
            item.state = .failed
            item.reason = "\(variable) points at a file that is not pool's settings"
            return item
        }
        return act(item, locations.settings, acting: acting)
    }

    /// Saves of the settings file a crash left unfinished beside it.
    private func settingsSaves(acting: Bool) -> [Item] {
        let folder = locations.settings.deletingLastPathComponent(), name = locations.settings.lastPathComponent
        return ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted().map { folder.appending(path: $0) }
            .filter { PrivateFile.isUnfinishedSave($0.lastPathComponent, of: name, at: $0, isOwn: PoolSettings.isPoolSettings(at:)) }
            .map { act(file(.settings, $0, acting: false), $0, acting: acting) }
    }

    // MARK: - Listing

    /// What removal would take, changing nothing.
    public func plan() -> Report {
        var items = [service(acting: false)]
        for group in locations.indexes {
            let indexed = indexItems(group, acting: false, refusing: nil)
            items += indexed
            if indexed.first?.state == .wouldRemove { items += group.locks.map { file(.index, Self.lockFile(of: $0), acting: false) }.filter { $0.state != .absent } }
        }
        items += entries(.data, in: locations.data, owned: locations.dataEntries, skipping: indexNamesInData, acting: false)
        items.append(verdict(.data, locations.data, owned: locations.dataEntries, skipping: indexNamesInData, acting: false))
        items.append(settingsItem(acting: false))
        items += settingsSaves(acting: false)
        items += folder(.logs, locations.logs, owned: logEntries, acting: false)
        items += entries(.temporary, in: locations.temporary, owned: Self.temporaryEntry, acting: false)
        items.append(privacyItem(state: .wouldRemove))
        items += programItems(acting: false, blocked: false)
        return Report(applied: false, items: items, program: program)
    }

    // MARK: - Removal

    /// Removes what pool wrote and reports each item.
    public func run(onWait: (Int32) -> Void = { _ in }) async -> Report {
        // Read once: the program's own files are among the last to go.
        let program = program
        // Nothing may write while files go: the service first, then the lock a running pass holds.
        let service = service(acting: true)
        var items = [service]
        var refusal: String? = service.state == .failed ? Self.serviceStillLoaded : nil

        // Every index the run removes is locked first, each waited for as an on-demand job waits.
        var locks = [IndexLock]()
        var lockWasThere = Set<String>()
        for group in locations.indexes where refusal == nil && group.paths.contains(where: isFileOrLink) && indexRefusal(group) == nil {
            for lock in group.locks where refusal == nil {
                if present(Self.lockFile(of: lock)) { lockWasThere.insert(lock.path) }
                do throws(PoolError) {
                    locks.append(try await fromIndex { () async throws(IndexError) in try await IndexLock.acquire(for: lock, waiting: true, onWait: onWait) })
                } catch .cancelled {
                    return cancelled(done: items)
                } catch {
                    refusal = "the index lock could not be taken: \(error.message)"
                }
            }
        }
        withExtendedLifetime(locks) {
            var gone = [IndexGroup]()
            for group in locations.indexes {
                let indexed = indexItems(group, acting: true, refusing: refusal)
                items += indexed
                if indexed.contains(where: { $0.state == .removed }), !indexed.contains(where: { $0.state == .failed }) { gone.append(group) }
            }
            items += entries(.data, in: locations.data, owned: locations.dataEntries, skipping: indexNamesInData, acting: true, refusing: refusal)
            // Last, while the locks are held, so a waiting indexer cannot take a fresh lock file and run meanwhile.
            for lock in gone.flatMap(\.locks) {
                let lockItem = file(.index, Self.lockFile(of: lock), acting: true)
                if lockWasThere.contains(lock.path) || lockItem.state == .failed { items.append(lockItem) }
            }
            items.append(verdict(.data, locations.data, owned: locations.dataEntries, skipping: indexNamesInData, acting: true))
        }

        items.append(settingsItem(acting: true))
        items += settingsSaves(acting: true)
        let settingsFolder = locations.settings.deletingLastPathComponent()
        if settingsFolder.lastPathComponent == "pool", isDirectory(settingsFolder),
           (try? FileManager.default.contentsOfDirectory(atPath: settingsFolder.path))?.allSatisfy({ isFinderFile(settingsFolder.appending(path: $0)) }) == true {
            try? FileManager.default.removeItem(at: settingsFolder)
        }
        items += folder(.logs, locations.logs, owned: logEntries, acting: true)
        items += entries(.temporary, in: locations.temporary, owned: Self.temporaryEntry, acting: true)

        var privacy = privacyItem(state: .removed)
        if let identifier = locations.bundleIdentifier {
            do throws(PoolError) {
                try await host.resetPrivacy(identifier)
            } catch .cancelled {
                return cancelled(done: items)
            } catch {
                privacy.state = .failed
                privacy.reason = error.message
            }
        }
        items.append(privacy)

        // Last, and only when the rest is gone: the program is what runs `pool uninstall` again.
        let blocked = Report(applied: true, items: items, program: program).failure != nil
        items += programItems(acting: true, blocked: blocked)
        return Report(applied: true, items: items, program: program)
    }

    /// What was done, then the rest as the listing shows it, untouched.
    private func cancelled(done: [Item]) -> Report {
        let seen = Set(done.map { "\($0.kind.rawValue) \($0.name)" })
        let rest = plan().items.filter { !seen.contains("\($0.kind.rawValue) \($0.name)") }
        return Report(applied: true, cancelled: true, items: done + rest, program: program)
    }

    // MARK: - Items

    private func service(acting: Bool) -> Item {
        let loaded = host.serviceLoaded()
        var item = file(.service, locations.servicePlist, acting: false)
        item.name = locations.serviceLabel
        if item.state == .absent, loaded { item.state = .wouldRemove }
        guard acting, item.state == .wouldRemove else { return item }
        do throws(PoolError) {
            if loaded { try host.stopService() }
            if present(locations.servicePlist) { try removeItem(locations.servicePlist) }
            item.state = .removed
        } catch {
            item.state = .failed
            item.reason = error.message
        }
        return item
    }

    /// A name pool writes as a file: only a regular file or a link standing there goes.
    private func file(_ kind: Kind, _ url: URL, acting: Bool, refusing: String? = nil) -> Item {
        guard present(url) else { return Item(kind: kind, name: url.path, state: .absent) }
        guard isFileOrLink(url) else { return Item(kind: kind, name: url.path, state: .failed, reason: Self.notAFile) }
        return act(Item(kind: kind, name: url.path, bytes: size(url), state: .wouldRemove), url, acting: acting, refusing: refusing)
    }

    /// The entries of `folder` that pool recognises as its own, each as its entry says.
    private func entries(
        _ kind: Kind, in folder: URL, owned: (String, URL) -> OwnedEntry?, skipping: Set<String> = [], acting: Bool, refusing: String? = nil,
    ) -> [Item] {
        guard isDirectory(folder) else { return [] }
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
        return names.filter { !skipping.contains($0) }.flatMap { name -> [Item] in
            let url = folder.appending(path: name)
            switch owned(name, url) {
            case nil: return []
            case .file?: return [file(kind, url, acting: acting, refusing: refusing)]
            case .tree?:
                guard isDirectory(url) else { return [Item(kind: kind, name: url.path, state: .failed, reason: Self.notAFolder)] }
                return [act(Item(kind: kind, name: url.path, bytes: size(url), state: .wouldRemove), url, acting: acting, refusing: refusing)]
            case .folder(let inner)?:
                guard isDirectory(url) else { return [Item(kind: kind, name: url.path, state: .failed, reason: Self.notAFolder)] }
                return entries(kind, in: url, owned: inner, acting: acting, refusing: refusing)
                    + [verdict(kind, url, owned: inner, acting: acting)]
            }
        }
    }

    /// A folder pool writes into: its own entries, then the folder itself.
    private func folder(_ kind: Kind, _ url: URL, owned: (String, URL) -> OwnedEntry?, acting: Bool) -> [Item] {
        entries(kind, in: url, owned: owned, acting: acting) + [verdict(kind, url, owned: owned, acting: acting)]
    }

    private static let finderFile = ".DS_Store"

    /// Finder's file only when a regular file of that name stands there; anything else by that name is someone's.
    private func isFinderFile(_ url: URL) -> Bool {
        url.lastPathComponent == Self.finderFile && type(url) == .typeRegular
    }

    /// The folder itself, after its own entries: removed only when nothing is left in it, otherwise
    /// kept with the count of entries pool did not put there.
    private func verdict(_ kind: Kind, _ url: URL, owned: (String, URL) -> OwnedEntry?, skipping: Set<String> = [], acting: Bool) -> Item {
        var item = Item(kind: kind, name: url.path, state: .absent)
        guard present(url) else { return item }
        guard isDirectory(url) else {
            item.state = .failed
            item.reason = Self.notAFolder
            return item
        }
        // Finder leaves this file in any folder it has shown: it is nobody's, and goes with the folder.
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []).filter { !isFinderFile(url.appending(path: $0)) }
        let foreign = names.count { !skipping.contains($0) && owned($0, url.appending(path: $0)) == nil }
        if foreign > 0 {
            item.state = .kept
            item.kept = foreign
        } else if acting, !names.isEmpty {
            item.state = .kept
            item.kept = 0
            item.reason = "pool's own entries above are still in it"
        } else {
            item = act(Item(kind: kind, name: url.path, state: .wouldRemove), url, acting: acting)
        }
        return item
    }

    private func act(_ item: Item, _ url: URL, acting: Bool, refusing: String? = nil) -> Item {
        guard acting else { return item }
        var item = item
        if let refusing {
            item.state = .failed
            item.reason = refusing
            return item
        }
        do throws(PoolError) {
            try removeItem(url)
            item.state = .removed
        } catch {
            item.state = .failed
            item.reason = error.message
        }
        return item
    }

    private func privacyItem(state: State) -> Item {
        guard let identifier = locations.bundleIdentifier else {
            return Item(kind: .privacy, name: "privacy grants", state: .failed, reason: "this binary carries no bundle identifier")
        }
        return Item(kind: .privacy, name: identifier, state: state)
    }

    /// Only a folder with one of pool's prefixes, never a file or a link standing there.
    private static let temporaryEntry: @Sendable (String, URL) -> OwnedEntry? = { name, url in
        let isFolder = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType == .typeDirectory
        return isFolder && TemporaryFolders.owns(name) ? .tree : nil
    }

    /// The licence files, then what the app holds beside its executable, then the executable, each only
    /// when nothing before it failed, so a failure up to there leaves `pool` whole enough to run for the
    /// retry the error suggests. Then the emptied app, the mark (a retry knows the copy by it), the
    /// folder when empty and the link: no retry can run by then, so a folder that stays says to delete
    /// it by hand.
    private func programItems(acting: Bool, blocked: Bool) -> [Item] {
        guard let copy = installedCopy else { return [] }
        let keep = "kept so `pool uninstall` can run again once the failures above are fixed"
        let contents = copy.app.appending(path: "Contents")
        let executables = copy.binary.deletingLastPathComponent().lastPathComponent
        let licences: @Sendable (String, URL) -> OwnedEntry? = { name, _ in InstalledCopy.licences[name] }
        // The installer made the app whole, so everything in it is pool's: a folder goes with what it holds.
        let resources: (String, URL) -> OwnedEntry? = { name, url in name == executables ? nil : isDirectory(url) ? .tree : .file }
        let executable: @Sendable (String, URL) -> OwnedEntry? = { name, _ in name == executables ? .tree : nil }
        let mark: @Sendable (String, URL) -> OwnedEntry? = { name, url in InstalledCopy.markerNames.contains(name) ? InstalledCopy.owned(name, url) : nil }
        // Read before the binary goes: once it is gone the link no longer resolves to it.
        let link = copy.link
        let target = try? FileManager.default.destinationOfSymbolicLink(atPath: link.path)
        let linksHere = target.map { URL(filePath: $0, relativeTo: link.deletingLastPathComponent()).resolvingSymlinksInPath().path }
            == copy.binary.resolvingSymlinksInPath().path
        var items = entries(.program, in: copy.folder, owned: licences, acting: acting, refusing: blocked ? keep : nil)
        var refusal = blocked || items.contains { $0.state == .failed } ? keep : nil
        items += entries(.program, in: contents, owned: resources, acting: acting, refusing: refusal)
        if refusal == nil, items.contains(where: { $0.state == .failed }) { refusal = keep }
        items += entries(.program, in: contents, owned: executable, acting: acting, refusing: refusal)
        if refusal == nil, items.contains(where: { $0.state == .failed }) || (acting && present(copy.binary)) { refusal = keep }
        let byHand: (Item) -> Item = { item in
            guard refusal == nil, item.state == .failed else { return item }
            var item = item
            item.reason = (item.reason.map { $0 + "; " } ?? "") + "pool itself is removed, so delete this folder by hand"
            return item
        }
        if refusal == nil, present(copy.app) {
            items.append(byHand(verdict(.program, contents, owned: { _, _ in .tree }, acting: acting)))
            items.append(byHand(verdict(.program, copy.app, owned: { name, _ in name == contents.lastPathComponent ? .tree : nil }, acting: acting)))
        }
        items += entries(.program, in: copy.folder, owned: mark, acting: acting, refusing: refusal)
        if present(copy.folder) {
            items.append(byHand(verdict(.program, copy.folder, owned: InstalledCopy.owned, acting: acting)))
        }
        if present(link) {
            if linksHere {
                items.append(act(Item(kind: .program, name: link.path, state: .wouldRemove), link, acting: acting, refusing: refusal))
            } else {
                items.append(Item(kind: .program, name: link.path, state: .kept, reason: "it is not a link to \(copy.binary.path)"))
            }
        }
        return items
    }

    // MARK: - Files

    /// Whether anything is at `url`, a link that points nowhere included.
    private func present(_ url: URL) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil
    }

    private func type(_ url: URL) -> FileAttributeType? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType
    }

    private func isFileOrLink(_ url: URL) -> Bool {
        type(url) == .typeRegular || type(url) == .typeSymbolicLink
    }

    private func isDirectory(_ url: URL) -> Bool {
        type(url) == .typeDirectory
    }

    private func size(_ url: URL) -> Int64? {
        FileManager.default.bytes(at: url)
    }

    private func removeItem(_ url: URL) throws(PoolError) {
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            throw .io((error as NSError).localizedFailureReason ?? error.localizedDescription)
        }
    }
}

extension FileManager {
    /// What a file or folder holds, links not followed; nil for nothing there or a link.
    func bytes(at url: URL) -> Int64? {
        guard let attributes = try? attributesOfItem(atPath: url.path), let type = attributes[.type] as? FileAttributeType else { return nil }
        switch type {
        case .typeRegular: return (attributes[.size] as? NSNumber)?.int64Value ?? 0
        case .typeDirectory:
            guard let files = enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) else { return 0 }
            var total: Int64 = 0
            for case let file as URL in files {
                let values = try? file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
                if values?.isRegularFile == true { total += Int64(values?.fileSize ?? 0) }
            }
            return total
        default: return nil
        }
    }
}
