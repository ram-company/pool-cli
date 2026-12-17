import Foundation
@_spi(PoolCLI) @testable import PoolCLICore
@_spi(PoolCLI) import PoolPeopleTesting
import SQLite3
import Synchronization
import Testing
@_spi(PoolCLI) import PoolCategoriesHead

@Suite(.hermetic) struct UninstallTests {
    /// Everything pool keeps, laid out under one temp folder; nothing points at this Mac's own places.
    struct Mac {
        let root: URL
        var locations: Uninstall.Locations
        /// The installer's layout with this root as its prefix.
        let copy: InstalledCopy
        let service = FakeService()
        let privacy = FakePrivacy()

        init() throws {
            root = FileManager.default.temporaryDirectory.appending(path: "pool-uninstall-\(UUID().uuidString)")
            locations = Uninstall.Locations(
                data: root.appending(path: "Application Support/Pool"), index: root.appending(path: "Elsewhere/index.sqlite"),
                settings: root.appending(path: "config/pool/config.json"), logs: root.appending(path: "Logs/Pool"), logFiles: ["index.log"],
                serviceLabel: "day.pool.index", servicePlist: root.appending(path: "LaunchAgents/day.pool.index.plist"),
                temporary: root.appending(path: "tmp"), bundleIdentifier: "day.pool.cli",
            )
            copy = InstalledCopy(prefix: root)
            try write("people.json", 10, in: locations.data)
            try Keys.change(in: locations.data.appending(path: Keys.fileName)) { $0["gemini"] = "made-up" }
            try write("Models/siglip2/model.bin", 300, in: locations.data)
            try write("Places/cities500.txt", 50, in: locations.data)
            try write("index.sqlite", 100, in: locations.index.deletingLastPathComponent())
            try write("index.sqlite-wal", 20, in: locations.index.deletingLastPathComponent())
            try write("config.json", 7, in: locations.settings.deletingLastPathComponent())
            try write("index.log", 30, in: locations.logs)
            try write("day.pool.index.plist", 5, in: locations.servicePlist.deletingLastPathComponent())
            try write("pool-review-1-x/sheet.jpg", 40, in: locations.temporary)
            try write("pool-faces-1-x/face.png", 8, in: locations.temporary)
            try write("pool-bench-background/1.jpg", 9, in: locations.temporary)
            try write("someone-else/keep.txt", 1, in: locations.temporary)
            try write("Contents/MacOS/pool", 60, in: copy.app)
            try write(InstalledCopy.markerName, 1, in: copy.folder)
            try FileManager.default.createDirectory(at: copy.link.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: copy.link, withDestinationURL: copy.binary)
            service.loaded.withLock { $0 = true }
        }

        func uninstall(program: URL? = nil) -> Uninstall {
            Uninstall(locations: locations, host: Uninstall.Host(
                serviceLoaded: { [service] in service.loaded.withLock { $0 } },
                stopService: { [service] () throws(PoolError) in
                    guard !service.failsToStop.withLock({ $0 }) else { throw .io("launchctl could not stop day.pool.index") }
                    service.loaded.withLock { $0 = false }
                },
                resetPrivacy: { [privacy] identifier throws(PoolError) in privacy.reset.withLock { $0.append(identifier) } },
                program: program ?? copy.link,
            ))
        }

        func write(_ path: String, _ count: Int, in folder: URL) throws {
            let file = folder.appending(path: path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: 7, count: count).write(to: file)
        }

        /// Every file under the root with its bytes, and every link with where it points.
        func snapshot() -> [String: Data] {
            var files = [String: Data]()
            let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)
            while let url = enumerator?.nextObject() as? URL {
                if let target = try? FileManager.default.destinationOfSymbolicLink(atPath: url.path) {
                    files[url.path] = Data(target.utf8)
                } else if let data = try? Data(contentsOf: url) {
                    files[url.path] = data
                }
            }
            return files
        }

        func exists(_ url: URL) -> Bool { (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil }

        func remove() { try? FileManager.default.removeItem(at: root) }
    }

    final class FakeService: Sendable {
        let loaded = Mutex(false)
        let failsToStop = Mutex(false)
    }

    final class FakePrivacy: Sendable {
        let reset = Mutex([String]())
    }

    @Test func theListingChangesNothingAndSaysWhatWouldGoWithItsSize() throws {
        let mac = try Mac()
        defer { mac.remove() }
        let before = mac.snapshot()
        let report = mac.uninstall().plan()
        #expect(mac.snapshot() == before)
        #expect(mac.service.loaded.withLock { $0 } && mac.privacy.reset.withLock { $0 }.isEmpty)
        #expect(!report.applied && report.failure == nil)
        #expect(report.items.allSatisfy { $0.state == .wouldRemove || $0.state == .absent })
        func item(_ path: URL) -> Uninstall.Item? { report.items.first { $0.name == path.path } }
        #expect(item(mac.locations.data.appending(path: "people.json"))?.bytes == 10)
        #expect(item(mac.locations.data.appending(path: "Models/siglip2"))?.bytes == 300)
        #expect(item(mac.locations.data.appending(path: "Places/cities500.txt"))?.bytes == 50)
        #expect(item(mac.locations.data)?.state == .wouldRemove && item(mac.locations.data)?.bytes == nil)
        #expect(item(mac.locations.index)?.bytes == 100)
        #expect(item(URL(filePath: mac.locations.index.path + "-wal"))?.bytes == 20)
        #expect(item(URL(filePath: mac.locations.index.path + "-shm")) == nil)
        #expect(item(mac.locations.settings)?.bytes == 7)
        #expect(item(mac.locations.logs.appending(path: "index.log"))?.bytes == 30)
        #expect(item(mac.locations.temporary.appending(path: "pool-review-1-x"))?.bytes == 40)
        #expect(item(mac.locations.temporary.appending(path: "pool-faces-1-x"))?.bytes == 8)
        #expect(item(mac.locations.temporary.appending(path: "pool-bench-background"))?.bytes == 9)
        #expect(item(mac.locations.temporary.appending(path: "someone-else")) == nil)
        #expect(item(mac.copy.binary.deletingLastPathComponent())?.bytes == 60 && item(mac.copy.app)?.state == .wouldRemove)
        #expect(item(mac.copy.folder)?.state == .wouldRemove)
        #expect(item(mac.copy.link)?.state == .wouldRemove)
        #expect(report.items.first { $0.kind == .service }?.bytes == 5)
        let keys = try #require(item(mac.locations.data.appending(path: Keys.fileName))?.bytes)
        #expect(report.items.first { $0.kind == .privacy }?.name == "day.pool.cli")
        #expect(report.totals.bytes == 360 + keys + 100 + 20 + 7 + 30 + 40 + 8 + 9 + 60 + 1 + 5)
        #expect(report.program.installedCopy)
    }

    @Test func yesRemovesEverythingAndReportsEachItem() async throws {
        let mac = try Mac()
        defer { mac.remove() }
        let report = await mac.uninstall().run()
        #expect(report.applied && report.failure == nil)
        for url in [mac.locations.data, mac.locations.index, mac.locations.settings, mac.locations.logs, mac.locations.servicePlist,
                    mac.copy.folder, mac.copy.link, mac.locations.temporary.appending(path: "pool-review-1-x"),
                    mac.locations.temporary.appending(path: "pool-faces-1-x"), mac.locations.temporary.appending(path: "pool-bench-background")] {
            #expect(!mac.exists(url), "\(url.path)")
        }
        #expect(!mac.exists(URL(filePath: mac.locations.index.path + "-wal")) && !mac.exists(URL(filePath: mac.locations.index.path + ".lock")))
        // The run made that lock file itself: gone, and not reported as something found.
        #expect(!report.items.contains { $0.name.hasSuffix(".lock") })
        #expect(!mac.exists(mac.locations.settings.deletingLastPathComponent()))
        #expect(mac.exists(mac.locations.temporary.appending(path: "someone-else/keep.txt")))
        #expect(!mac.service.loaded.withLock { $0 })
        #expect(mac.privacy.reset.withLock { $0 } == ["day.pool.cli"])
        #expect(report.items.allSatisfy { $0.state == .removed || $0.state == .absent })
        #expect(Set(report.items.filter { $0.state == .removed }.map(\.kind)) == [.service, .index, .data, .settings, .logs, .temporary, .privacy, .program])
        #expect(report.items.last?.kind == .program)
        #expect(report.totals.removed == report.items.count { $0.state == .removed })
    }

    @Test func anItemThatCannotBeRemovedLeavesTheRestRemovedAndIsTheError() async throws {
        let mac = try Mac()
        defer {
            chmod(mac.locations.logs.path, 0o755)
            mac.remove()
        }
        // A folder whose entries cannot be unlinked.
        #expect(chmod(mac.locations.logs.path, 0o500) == 0)
        let report = await mac.uninstall().run()
        let logs = try #require(report.items.first { $0.kind == .logs })
        #expect(logs.state == .failed && logs.reason?.isEmpty == false)
        #expect(mac.exists(mac.locations.logs))
        for url in [mac.locations.data, mac.locations.index, mac.locations.settings, mac.locations.servicePlist] {
            #expect(!mac.exists(url), "\(url.path)")
        }
        // The program stays, so the person can run it again once the folder is fixed.
        #expect(mac.exists(mac.copy.binary))
        #expect(report.items.filter { $0.kind == .program && $0.name != mac.copy.folder.path }.allSatisfy { $0.state == .failed })
        #expect(report.items.first { $0.name == mac.copy.folder.path }?.state == .kept)
        let failure = try #require(report.failure)
        #expect(failure.code == "uninstall.incomplete" && failure.exitCode == 1 && failure.isRetrySafe)
        #expect(failure.message.contains(mac.locations.logs.path))
        #expect(!failure.next.contains { $0.command.contains("--yes") })
    }

    @Test func aSecondRunFindsNothingLeftAndSucceeds() async throws {
        let mac = try Mac()
        defer { mac.remove() }
        _ = await mac.uninstall().run()
        let again = await mac.uninstall().run()
        #expect(again.failure == nil && again.totals.failed == 0)
        // macOS cannot say whether it holds a grant, so the best-effort reset runs every time.
        #expect(again.items.filter { $0.kind != .privacy }.allSatisfy { $0.state == .absent })
        #expect(again.totals.bytes == 0)
        #expect(mac.uninstall().plan().items.filter { $0.kind != .privacy }.allSatisfy { $0.state == .absent })
    }

    @Test func theProgramGoesOnlyWhenItIsTheInstalledCopy() async throws {
        let mac = try Mac()
        defer { mac.remove() }
        try mac.write("brew/pool", 9, in: mac.root)
        let elsewhere = mac.root.appending(path: "brew/pool")
        let report = await mac.uninstall(program: elsewhere).run()
        #expect(!report.program.installedCopy && report.program.path == elsewhere.resolvingSymlinksInPath().path)
        #expect(!report.items.contains { $0.kind == .program })
        #expect(mac.exists(elsewhere) && mac.exists(mac.copy.binary) && mac.exists(mac.copy.link))
        #expect(!mac.exists(mac.locations.data))

        // A release puts its licence files beside the app, older releases under other names; they go with it.
        for name in ["LICENSE", "NOTICE", "POOLKIT-TERMS.md", "THIRD_PARTY_NOTICES.md", "LICENSE.md"] + Self.oldLicenceTexts {
            try mac.write(name, 3, in: mac.copy.folder)
        }
        let installed = await mac.uninstall(program: mac.copy.binary).run()
        #expect(installed.program.installedCopy)
        #expect(!mac.exists(mac.copy.folder) && !mac.exists(mac.copy.link))
    }

    @Test func aCopyMarkedByAnEarlierInstallerIsStillPoolsAndItsMarkGoes() async throws {
        let mac = try Mac()
        defer { mac.remove() }
        try FileManager.default.removeItem(at: mac.copy.marker)
        // The name installs used before the rename, spelled out so dropping it from the code fails here.
        try mac.write(".installed-by-mise-sdk-cli-install", 1, in: mac.copy.folder)
        #expect(InstalledCopy.markerName == ".installed-by-pool-installer")
        #expect(InstalledCopy.layout(of: mac.copy.link) == mac.copy)
        let report = await mac.uninstall().run()
        #expect(report.program.installedCopy)
        #expect(!mac.exists(mac.copy.folder) && !mac.exists(mac.copy.link))
    }

    /// What releases before Apache-2.0 shipped in `LICENSES`, spelled out so a name dropped from the code fails here.
    static let oldLicenceTexts = ["LICENSES/PolyForm-Noncommercial-1.0.0.md", "LICENSES/PolyForm-Small-Business-1.0.0.md"]

    @Test func aFileThePersonPutInTheOldLicenceFolderStays() async throws {
        let mac = try Mac()
        defer { mac.remove() }
        for name in Self.oldLicenceTexts + ["LICENSES/notes.txt"] {
            try mac.write(name, 3, in: mac.copy.folder)
        }
        _ = await mac.uninstall().run()
        #expect(mac.exists(mac.copy.folder.appending(path: "LICENSES/notes.txt")))
        #expect(!Self.oldLicenceTexts.contains { mac.exists(mac.copy.folder.appending(path: $0)) })
        #expect(!mac.exists(mac.copy.binary))
    }

    @Test func aProgramIsPlacedWhereverAnInstallerPutsItUnderAnyPrefix() throws {
        let mac = try Mac()
        defer { mac.remove() }
        #expect(InstalledCopy.isPlaced(mac.copy.link) && InstalledCopy.isPlaced(mac.copy.binary))
        #expect(InstalledCopy.isPlaced(URL(filePath: "/opt/homebrew/share/pool/Pool CLI.app/Contents/MacOS/pool")))
        #expect(!InstalledCopy.isPlaced(URL(filePath: "/opt/homebrew/share/pool/pool")))
        #expect(!InstalledCopy.isPlaced(URL(filePath: "/Users/someone/pool/.build/release/pool")))
    }

    @Test func onlyWhatPoolWroteGoesAndAFolderWithOtherFilesStays() async throws {
        let mac = try Mac()
        defer { mac.remove() }
        try mac.write("Categories/labels.csv", 11, in: mac.locations.data)
        try mac.write("index-backup.sqlite", 12, in: mac.locations.data)
        try mac.write("notes.txt", 13, in: mac.locations.logs)
        let listing = mac.uninstall().plan()
        let report = await mac.uninstall().run()
        for report in [listing, report] {
            let data = try #require(report.items.first { $0.name == mac.locations.data.path })
            #expect(data.state == .kept && data.kept == 2 && data.bytes == nil)
            let logs = try #require(report.items.first { $0.name == mac.locations.logs.path })
            #expect(logs.state == .kept && logs.kept == 1)
            #expect(!report.items.contains { $0.name.hasSuffix("labels.csv") || $0.name.hasSuffix("index-backup.sqlite") || $0.name.hasSuffix("notes.txt") })
        }
        #expect(report.failure == nil && report.totals.kept == 2)
        #expect(mac.exists(mac.locations.data.appending(path: "Categories/labels.csv")) && mac.exists(mac.locations.data.appending(path: "index-backup.sqlite")))
        #expect(mac.exists(mac.locations.logs.appending(path: "notes.txt")))
        for name in ["people.json", "Models", "Places"] { #expect(!mac.exists(mac.locations.data.appending(path: name)), "\(name)") }
        #expect(!mac.exists(mac.locations.logs.appending(path: "index.log")))
        // The program goes too: a kept folder is not a failure.
        #expect(!mac.exists(mac.copy.folder))
    }

    @Test func theListingsSizesAreWhatTheRemovalRemoves() async throws {
        let mac = try Mac()
        defer { mac.remove() }
        try mac.write("theirs/file", 99, in: mac.locations.data)
        let listed = mac.uninstall().plan().items.filter { $0.state == .wouldRemove }
        let removed = await mac.uninstall().run().items.filter { $0.state == .removed }
        #expect(Dictionary(uniqueKeysWithValues: listed.map { ($0.name, $0.bytes) }) == Dictionary(uniqueKeysWithValues: removed.map { ($0.name, $0.bytes) }))
        #expect(listed.reduce(0) { $0 + ($1.bytes ?? 0) } == removed.reduce(0) { $0 + ($1.bytes ?? 0) })
    }

    @Test(arguments: ["index", "settings", "people"])
    func aFolderWherePoolWritesAFileIsNeverDeleted(_ which: String) async throws {
        let mac = try Mac()
        defer { mac.remove() }
        let path = switch which {
        case "index": mac.locations.index
        case "settings": mac.locations.settings
        default: mac.locations.data.appending(path: "people.json")
        }
        try FileManager.default.removeItem(at: path)
        try mac.write("photos/keep.jpg", 3, in: path)
        let report = await mac.uninstall().run()
        #expect(mac.exists(path.appending(path: "photos/keep.jpg")))
        let item = try #require(report.items.first { $0.name == path.path })
        #expect(item.state == .failed && item.reason == "not a file pool writes")
        #expect(report.failure?.code == "uninstall.incomplete")
    }

    @Test func aServiceThatWouldNotStopLeavesTheIndexAndDataAlone() async throws {
        let mac = try Mac()
        defer { mac.remove() }
        mac.service.failsToStop.withLock { $0 = true }
        let report = await mac.uninstall().run()
        #expect(report.items.first { $0.kind == .service }?.state == .failed)
        #expect(mac.exists(mac.locations.index) && mac.exists(mac.locations.data.appending(path: "people.json")))
        #expect(mac.exists(mac.locations.data.appending(path: "Models/siglip2/model.bin")))
        let held = report.items.filter { $0.kind == .index || ($0.kind == .data && $0.state == .failed) }
        #expect(!held.isEmpty && held.allSatisfy { $0.reason == "the background service is still loaded" || $0.reason?.hasPrefix("left in place") == true })
        #expect(!mac.exists(mac.locations.settings) && mac.exists(mac.locations.data.appending(path: Keys.fileName)))
    }

    @Test func aKeysFileThatIsNotPoolsStays() async throws {
        let mac = try Mac()
        defer { mac.remove() }
        let theirs = mac.locations.data.appending(path: Keys.fileName)
        try Data(#"{"shortcuts":["open","save"]}"#.utf8).write(to: theirs)
        let report = await mac.uninstall().run()
        #expect(mac.exists(theirs) && !report.items.contains { $0.name == theirs.path })
        #expect(report.items.first { $0.name == mac.locations.data.path }?.kept == 1)
    }

    /// A save killed before it wrote anything is an empty file under the name only pool gives one.
    @Test func aSaveKilledBeforeItWroteGoesAndALookAlikeStays() async throws {
        let mac = try Mac()
        defer { mac.remove() }
        let data = mac.locations.data
        let killed = [Keys.fileName, Telemetry.fileName, ChangeLog.fileName].map { data.appending(path: "\($0).\(UUID().uuidString).partial") }
            + [mac.locations.settings.deletingLastPathComponent().appending(path: "config.json.\(UUID().uuidString).partial")]
        for file in killed { #expect(FileManager.default.createFile(atPath: file.path, contents: Data())) }
        let lookAlike = data.appending(path: "\(Keys.fileName).draft.partial")
        let theirs = data.appending(path: "\(Telemetry.fileName).\(UUID().uuidString).partial")
        #expect(FileManager.default.createFile(atPath: lookAlike.path, contents: Data()))
        #expect(FileManager.default.createFile(atPath: theirs.path, contents: Data("theirs".utf8)))
        let report = await mac.uninstall().run()
        for file in killed { #expect(!mac.exists(file), "\(file.lastPathComponent)") }
        #expect(!mac.exists(mac.locations.settings.deletingLastPathComponent()))
        #expect(mac.exists(lookAlike) && mac.exists(theirs))
        #expect(report.items.first { $0.name == data.path }?.kept == 2)
    }

    @Test func aChangeLogGoesOnlyWhenItIsPools() async throws {
        let theirs = try Mac()
        defer { theirs.remove() }
        let file = theirs.locations.data.appending(path: ChangeLog.fileName)
        try Data(#"{"version":"1.2.0","note":"fixed the build"}"#.utf8).write(to: file)
        let kept = await theirs.uninstall().run()
        #expect(theirs.exists(file) && !kept.items.contains { $0.name == file.path })

        let ours = try Mac()
        defer { ours.remove() }
        let log = ours.locations.data.appending(path: ChangeLog.fileName)
        try ChangeLog(url: log).append(.init(
            id: "a", date: Date(), source: "photos", change: "favorite", state: .applied, asked: false, photos: 1, changed: 1, album: nil, undo: [], message: "", waiting: nil))
        _ = await ours.uninstall().run()
        #expect(!ours.exists(log))
    }

    @Test func aPersonsOwnEntriesInsideModelsAndPlacesStay() async throws {
        let mac = try Mac()
        defer { mac.remove() }
        try mac.write("Models/my-notes/readme.txt", 4, in: mac.locations.data)
        try mac.write("Models/gemini-embedding-2/.complete", 1, in: mac.locations.data)
        try mac.write("Models/metaclip2.partial-\(UUID().uuidString)/text.mlpackage", 2, in: mac.locations.data)
        try mac.write("FaceModels/sface/.complete", 3, in: mac.locations.data)
        try mac.write("Places/my-map.geojson", 5, in: mac.locations.data)
        try mac.write("Places/outlines/areas.bin", 6, in: mac.locations.data)
        try mac.write("Places/.installed-2026.11", 0, in: mac.locations.data)
        let report = await mac.uninstall().run()
        #expect(report.failure == nil)
        let data = mac.locations.data
        #expect(mac.exists(data.appending(path: "Models/my-notes/readme.txt")) && mac.exists(data.appending(path: "Places/my-map.geojson")))
        for gone in ["Models/siglip2", "Models/gemini-embedding-2", "FaceModels", "Places/outlines", "Places/.installed-2026.11", "Places/cities500.txt"] {
            #expect(!mac.exists(data.appending(path: gone)), "\(gone)")
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: data.appending(path: "Models").path) == ["my-notes"])
        #expect(report.items.first { $0.name == data.appending(path: "Models").path }?.kept == 1)
        #expect(report.items.first { $0.name == data.appending(path: "Places").path }?.kept == 1)
        #expect(report.items.first { $0.name == data.appending(path: "FaceModels").path }?.state == .removed)
    }

    @Test func aConnectorsEmptyFolderGoesWithTheRest() async throws {
        let mac = try Mac()
        defer { mac.remove() }
        try FileManager.default.createDirectory(at: mac.locations.data.appending(path: "FaceModels/madeup"), withIntermediateDirectories: true)
        try mac.write("FaceModels/theirs/weights.bin", 2, in: mac.locations.data)
        let report = await mac.uninstall().run()
        #expect(!mac.exists(mac.locations.data.appending(path: "FaceModels/madeup")))
        #expect(report.items.first { $0.name == mac.locations.data.appending(path: "FaceModels").path }?.kept == 1)
    }

    @Test func aLinkPointingElsewhereIsKept() async throws {
        let mac = try Mac()
        defer { mac.remove() }
        try mac.write("other/pool", 1, in: mac.root)
        try FileManager.default.removeItem(at: mac.copy.link)
        try FileManager.default.createSymbolicLink(at: mac.copy.link, withDestinationURL: mac.root.appending(path: "other/pool"))
        let report = await mac.uninstall(program: mac.copy.binary).run()
        #expect(report.failure == nil)
        #expect(mac.exists(mac.copy.link) && mac.exists(mac.root.appending(path: "other/pool")))
        #expect(report.items.first { $0.name == mac.copy.link.path }?.state == .kept)
        #expect(!mac.exists(mac.copy.folder))
    }

    @Test func ctrlCWhileWaitingForTheIndexLockReportsWhatWasDone() async throws {
        let mac = try Mac()
        defer { mac.remove() }
        // Another indexer holds the lock; the first wait is the moment the person presses Ctrl-C.
        let indexer = try IndexLock(for: mac.locations.index)
        defer { withExtendedLifetime(indexer) { } }
        let report = await mac.uninstall().run(onWait: { _ in withUnsafeCurrentTask { $0?.cancel() } })
        #expect(report.cancelled && report.failure == .cancelled)
        #expect(report.items.first { $0.kind == .service }?.state == .removed && !mac.service.loaded.withLock { $0 })
        #expect(mac.exists(mac.locations.index) && mac.exists(mac.locations.data.appending(path: "people.json")) && mac.exists(mac.locations.settings))
        #expect(report.items.filter { $0.kind != .service }.allSatisfy { $0.state == .wouldRemove || $0.state == .absent })
    }

    /// An index at a path a variable gave, as pool makes one.
    private func poolIndex(at url: URL) throws {
        try? FileManager.default.removeItem(at: url)
        _ = try PhotoStore(url: url, signature: "test", people: InMemoryPeopleStore())
    }

    @Test func anOverrideThatNamesSomeoneElsesFileLeavesIt() async throws {
        var mac = try Mac()
        defer { mac.remove() }
        mac.locations.indexOverride = "POOL_DATABASE"
        mac.locations.settingsOverride = "POOL_CONFIG"
        try Data("my notes".utf8).write(to: mac.locations.index)
        try Data(#"{"editor": "vim"}"#.utf8).write(to: mac.locations.settings)
        let report = await mac.uninstall().run()
        #expect(try Data(contentsOf: mac.locations.index) == Data("my notes".utf8))
        #expect(mac.exists(mac.locations.settings) && mac.exists(URL(filePath: mac.locations.index.path + "-wal")))
        #expect(report.items.first { $0.name == mac.locations.index.path }?.reason == "POOL_DATABASE points at a file that is not a pool index")
        #expect(report.items.first { $0.name == mac.locations.settings.path }?.reason == "POOL_CONFIG points at a file that is not pool's settings")
        #expect(report.failure?.code == "uninstall.incomplete")
    }

    @Test func anOverrideThatNamesPoolsOwnFilesRemovesThem() async throws {
        var mac = try Mac()
        defer { mac.remove() }
        mac.locations.indexOverride = "POOL_DATABASE"
        mac.locations.settingsOverride = "POOL_CONFIG"
        try poolIndex(at: mac.locations.index)
        try Data(#"{"version": 1, "search": {"model": "siglip2"}}"#.utf8).write(to: mac.locations.settings)
        let report = await mac.uninstall().run()
        #expect(report.failure == nil)
        #expect(!mac.exists(mac.locations.index) && !mac.exists(mac.locations.settings))
    }

    @Test func aFolderWithOnlyAManifestInsideModelsIsThePersons() async throws {
        let mac = try Mac()
        defer { mac.remove() }
        try mac.write("Models/my-export/pool-model.json", 2, in: mac.locations.data)
        try mac.write("FaceModels/my-face/pool-face-model.json", 2, in: mac.locations.data)
        _ = await mac.uninstall().run()
        #expect(mac.exists(mac.locations.data.appending(path: "Models/my-export/pool-model.json")))
        #expect(mac.exists(mac.locations.data.appending(path: "FaceModels/my-face/pool-face-model.json")))
    }

    @Test func aFolderNamedLikeFindersFileIsSomeoneElses() async throws {
        let mac = try Mac()
        defer { mac.remove() }
        try mac.write(".DS_Store/photo.jpg", 2, in: mac.locations.data)
        let report = await mac.uninstall().run()
        #expect(mac.exists(mac.locations.data.appending(path: ".DS_Store/photo.jpg")))
        #expect(report.items.first { $0.name == mac.locations.data.path }?.kept == 1)
    }

    @Test func theDataFoldersOwnIndexWaitsForItsLockToo() async throws {
        let mac = try Mac()
        defer { mac.remove() }
        let dataIndex = mac.locations.data.appending(path: "index.sqlite")
        try mac.write("index.sqlite", 9, in: mac.locations.data)
        // A pass runs on the data folder's index; the first wait is when the person presses Ctrl-C.
        let indexer = try IndexLock(for: dataIndex)
        defer { withExtendedLifetime(indexer) { } }
        let report = await mac.uninstall().run(onWait: { _ in withUnsafeCurrentTask { $0?.cancel() } })
        #expect(report.cancelled)
        #expect(mac.exists(dataIndex) && mac.exists(mac.locations.index))
    }

    @Test func anIndexThatStaysKeepsItsCompanions() async throws {
        let mac = try Mac()
        let index = mac.locations.index
        defer {
            chflags(index.path, 0)
            mac.remove()
        }
        #expect(chflags(index.path, UInt32(UF_IMMUTABLE)) == 0)
        let report = await mac.uninstall().run()
        #expect(mac.exists(index) && mac.exists(URL(filePath: index.path + "-wal")))
        #expect(report.items.first { $0.name == index.path }?.state == .failed)
        let wal = try #require(report.items.first { $0.name == index.path + "-wal" })
        #expect(wal.state == .failed && wal.reason == "left in place: the index it belongs to is still there")
    }

    @Test func theDownloadedPhotoHeadGoesAndAFileOfItsNameThatIsNoHeadStays() async throws {
        for (contents, isHead) in [(try photoHeadFile(labels: ["Food", "Other"]), true), (Data(#"{"labels":["mine"]}"#.utf8), false)] {
            let mac = try Mac()
            defer { mac.remove() }
            let head = mac.locations.data.appending(path: PhotoCategoryHead.fileName)
            try contents.write(to: head)
            let report = await mac.uninstall().run()
            #expect(report.failure == nil)
            #expect(mac.exists(head) != isHead)
            #expect(mac.exists(mac.locations.data) != isHead)
        }
    }

    @Test func aBundleThatStaysKeepsTheProgramRunnable() async throws {
        let mac = try Mac()
        let stuck = mac.copy.app.appending(path: "Contents/Resources/pool_pool.bundle/Contents/stuck")
        defer {
            chflags(stuck.path, 0)
            mac.remove()
        }
        try mac.write("Contents/Resources/pool_pool.bundle/Contents/stuck", 1, in: mac.copy.app)
        #expect(chflags(stuck.path, UInt32(UF_IMMUTABLE)) == 0)
        let report = await mac.uninstall().run()
        #expect(report.failure != nil)
        #expect(mac.exists(mac.copy.binary) && mac.exists(mac.copy.link))
    }

    @Test func aLicenceFileThatStaysLeavesTheAppWhole() async throws {
        let mac = try Mac()
        let stuck = mac.copy.folder.appending(path: "NOTICE")
        let guide = mac.copy.app.appending(path: "Contents/Resources/pool_pool.bundle/SKILL.md")
        defer {
            chflags(stuck.path, 0)
            mac.remove()
        }
        try mac.write("NOTICE", 1, in: mac.copy.folder)
        try mac.write("Contents/Resources/pool_pool.bundle/SKILL.md", 9, in: mac.copy.app)
        #expect(chflags(stuck.path, UInt32(UF_IMMUTABLE)) == 0)
        let report = await mac.uninstall().run()
        #expect(report.failure != nil)
        #expect(mac.exists(guide) && mac.exists(mac.copy.binary) && mac.exists(mac.copy.link))
    }

    @Test func anEmptiedAppThatStaysSaysToDeleteItByHand() async throws {
        let mac = try Mac()
        defer {
            chflags(mac.copy.app.path, 0)
            mac.remove()
        }
        // Its entries can go, but the folder that held them cannot be unlinked from it.
        #expect(chflags(mac.copy.app.path, UInt32(UF_IMMUTABLE)) == 0)
        let report = await mac.uninstall().run()
        #expect(!mac.exists(mac.copy.binary) && mac.exists(mac.copy.app))
        let left = try #require(report.items.first { $0.kind == .program && $0.state == .failed })
        #expect(left.reason?.contains("delete this folder by hand") == true)
        #expect(report.failure?.message.contains("by hand") == true)
    }

    @Test func aCopyWithoutTheInstallersMarkIsSomeoneElses() async throws {
        let mac = try Mac()
        defer { mac.remove() }
        try FileManager.default.removeItem(at: mac.copy.marker)
        let report = await mac.uninstall().run()
        #expect(!report.program.installedCopy && !report.items.contains { $0.kind == .program })
        #expect(mac.exists(mac.copy.binary) && mac.exists(mac.copy.link))
    }


    /// A database of someone else's, made with SQLite itself and closed, so no `-wal` or `-shm` stays.
    private func foreignDatabase(at url: URL, _ sql: String) throws {
        try? FileManager.default.removeItem(at: url)
        var db: OpaquePointer?
        #expect(sqlite3_open(url.path, &db) == SQLITE_OK)
        #expect(sqlite3_exec(db, "PRAGMA journal_mode=WAL; " + sql + "; PRAGMA wal_checkpoint(TRUNCATE);", nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)
        // macOS's SQLite may keep them after the last close: the case under test has none.
        for suffix in ["-wal", "-shm"] { try? FileManager.default.removeItem(at: URL(filePath: url.path + suffix)) }
    }

    private func names(in folder: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
    }

    @Test func oneIndexReachedByTwoPathsIsLockedAndRemovedOnce() async throws {
        var mac = try Mac()
        defer { mac.remove() }
        let own = mac.locations.data.appending(path: "index.sqlite")
        try poolIndex(at: own)
        let alias = mac.root.appending(path: "alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: mac.locations.data.deletingLastPathComponent())
        mac.locations.index = alias.appending(path: "Pool/index.sqlite")
        mac.locations.indexOverride = "POOL_DATABASE"
        // With the index listed twice, the run would wait on its own lock: a wait is the bug, so it cancels.
        let report = await mac.uninstall().run(onWait: { _ in withUnsafeCurrentTask { $0?.cancel() } })
        #expect(!report.cancelled && report.failure == nil)
        #expect(!mac.exists(own))
        #expect(report.items.count { $0.kind == .index && $0.name.hasSuffix("index.sqlite") && $0.state == .removed } == 1)
    }

    @Test func anOverrideReachedThroughTheDefaultIndexLinkIsStillChecked() async throws {
        var mac = try Mac()
        defer { mac.remove() }
        let folder = mac.root.appending(path: "Theirs")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let theirs = folder.appending(path: "notes.sqlite")
        try foreignDatabase(at: theirs, "CREATE TABLE note (text TEXT);")
        // Where pool keeps its index stands a link to their database, which `POOL_DATABASE` names too.
        try FileManager.default.createSymbolicLink(at: mac.locations.data.appending(path: "index.sqlite"), withDestinationURL: theirs)
        mac.locations.index = theirs
        mac.locations.indexOverride = "POOL_DATABASE"
        let report = await mac.uninstall().run()
        #expect(try mac.exists(theirs) && names(in: folder) == ["notes.sqlite"])
        #expect(report.items.contains { $0.reason == "POOL_DATABASE points at a file that is not a pool index" })
    }

    @Test func aDefaultIndexLinkToSomeoneElsesDatabaseGoesWithoutTouchingTheirLock() async throws {
        var mac = try Mac()
        defer { mac.remove() }
        let folder = mac.root.appending(path: "Theirs")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let theirs = folder.appending(path: "notes.sqlite"), theirLock = folder.appending(path: "notes.sqlite.lock")
        try foreignDatabase(at: theirs, "CREATE TABLE note (text TEXT);")
        try Data("their own lock record\n".utf8).write(to: theirLock)
        let then = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: then], ofItemAtPath: theirLock.path)
        let link = mac.locations.data.appending(path: "index.sqlite")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: theirs)
        mac.locations.index = link
        let databaseBytes = try Data(contentsOf: theirs), lockBytes = try Data(contentsOf: theirLock)
        func untouched() throws {
            #expect(try names(in: folder) == ["notes.sqlite", "notes.sqlite.lock"])
            #expect(try Data(contentsOf: theirs) == databaseBytes && Data(contentsOf: theirLock) == lockBytes)
            #expect(try FileManager.default.attributesOfItem(atPath: theirLock.path)[.modificationDate] as? Date == then)
        }
        _ = mac.uninstall().plan()
        try untouched()
        let report = await mac.uninstall().run()
        try untouched()
        #expect(!mac.exists(link))
        #expect(report.items.first { $0.name == link.path }?.state == .removed)
    }

    @Test func aLinkToTheDefaultIndexWaitsForTheDefaultLock() async throws {
        var mac = try Mac()
        defer { mac.remove() }
        let own = mac.locations.data.appending(path: "index.sqlite")
        try poolIndex(at: own)
        let link = mac.root.appending(path: "link.sqlite")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: own)
        mac.locations.index = link
        mac.locations.indexOverride = "POOL_DATABASE"
        // An indexer on the default path holds the default lock; the first wait is the person's Ctrl-C.
        let indexer = try IndexLock(for: own)
        defer { withExtendedLifetime(indexer) { } }
        let report = await mac.uninstall().run(onWait: { _ in withUnsafeCurrentTask { $0?.cancel() } })
        #expect(report.cancelled)
        #expect(mac.exists(own))
    }

    @Test func aBinaryThatStaysKeepsTheMarkForTheRetry() async throws {
        let mac = try Mac()
        defer {
            chflags(mac.copy.binary.path, 0)
            mac.remove()
        }
        #expect(chflags(mac.copy.binary.path, UInt32(UF_IMMUTABLE)) == 0)
        let first = await mac.uninstall().run()
        #expect(first.failure != nil && mac.exists(mac.copy.binary) && mac.exists(mac.copy.marker))
        let second = await mac.uninstall().run()
        #expect(second.program.installedCopy)
    }

    @Test func checkingAnOverrideLeavesNoFilesBesideIt() async throws {
        var mac = try Mac()
        defer { mac.remove() }
        let folder = mac.root.appending(path: "Theirs")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let database = folder.appending(path: "notes.sqlite")
        try foreignDatabase(at: database, "CREATE TABLE note (text TEXT); INSERT INTO note VALUES ('mine');")
        let before = try names(in: folder)
        #expect(before == ["notes.sqlite"])
        mac.locations.index = database
        mac.locations.indexOverride = "POOL_DATABASE"
        _ = mac.uninstall().plan()
        #expect(try names(in: folder) == before)
        let report = await mac.uninstall().run()
        #expect(try names(in: folder) == before)
        #expect(report.items.first { $0.name == database.path }?.state == .failed)
    }

    @Test func aPoolIndexWithoutSidecarsIsRecognisedWithoutTouchingTheFolder() async throws {
        var mac = try Mac()
        defer { mac.remove() }
        let folder = mac.root.appending(path: "Other index")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let index = folder.appending(path: "index.sqlite")
        try poolIndex(at: index)
        var db: OpaquePointer?
        #expect(sqlite3_open(index.path, &db) == SQLITE_OK && sqlite3_exec(db, "PRAGMA wal_checkpoint(TRUNCATE);", nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)
        for suffix in ["-wal", "-shm"] { try? FileManager.default.removeItem(at: URL(filePath: index.path + suffix)) }
        #expect(try names(in: folder) == ["index.sqlite"])
        mac.locations.index = index
        mac.locations.indexOverride = "POOL_DATABASE"
        #expect(mac.uninstall().plan().items.first { $0.name == index.path }?.state == .wouldRemove)
        #expect(try names(in: folder) == ["index.sqlite"])
        _ = await mac.uninstall().run()
        #expect(!mac.exists(index))
    }

    @Test func aDatabaseWithPoolsMigrationNameButAnotherSchemaIsNotAnIndex() async throws {
        var mac = try Mac()
        defer { mac.remove() }
        try foreignDatabase(at: mac.locations.index, """
            CREATE TABLE grdb_migrations (identifier TEXT NOT NULL PRIMARY KEY);
            INSERT INTO grdb_migrations VALUES ('v1');
            CREATE TABLE note (text TEXT);
            """)
        mac.locations.indexOverride = "POOL_DATABASE"
        let report = await mac.uninstall().run()
        #expect(mac.exists(mac.locations.index))
        #expect(report.items.first { $0.name == mac.locations.index.path }?.reason == "POOL_DATABASE points at a file that is not a pool index")
    }

    @Test func theAgreementNeverRidesInASuggestedCommand() {
        #expect(Argv.rerun(in: ["uninstall", "--yes", "--json"]) == "pool uninstall --json")
        #expect(Argv.rerun(setting: "--format", to: "json", in: ["uninstall", "--yes"]) == "pool uninstall --format json")
        // After the terminator a word is text, not the flag.
        #expect(Argv.rerun(in: ["search", "--yes", "--", "--yes"]) == "pool search -- --yes")
        for error in PoolError.catalog {
            #expect(!error.next.contains { $0.command.split(separator: " ").contains { Argv.agreements.contains(String($0)) } }, "\(error.code)")
        }
    }

    @Test func aFinderFileAloneDoesNotKeepAFolder() async throws {
        let mac = try Mac()
        defer { try? FileManager.default.removeItem(at: mac.root) }
        try mac.write(".DS_Store", 3, in: mac.locations.data)
        try mac.write(".DS_Store", 3, in: mac.locations.logs)
        try mac.write(".DS_Store", 3, in: mac.locations.settings.deletingLastPathComponent())

        let report = try await mac.uninstall().run()
        #expect(report.failure == nil)
        #expect(report.totals.kept == 0)
        #expect(!mac.exists(mac.locations.data))
        #expect(!mac.exists(mac.locations.logs))
        #expect(!mac.exists(mac.locations.settings.deletingLastPathComponent()))
    }


    /// Only a folder in the exact form a session writes, of a process that is gone, is a leftover: a program a
    /// person keeps under a name with the prefix is theirs.
    @Test func aLeftoverSweepRemovesOnlyFoldersOfEndedProcesses() throws {
        let temporary = FileManager.default.temporaryDirectory
        let prefix = TemporaryFolders.connectorPictures
        let program = temporary.appending(path: "\(prefix)lab-\(UUID().uuidString)")
        let ended = temporary.appending(path: "\(prefix)99999999-\(UUID().uuidString)")
        let running = temporary.appending(path: "\(prefix)\(getpid())-\(UUID().uuidString)")
        try Data("#!/bin/sh\n".utf8).write(to: program)
        try FileManager.default.createDirectory(at: ended, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: running, withIntermediateDirectories: true)
        defer { for url in [program, ended, running] { try? FileManager.default.removeItem(at: url) } }
        TemporaryFolders.removeLeftovers(prefix)
        #expect(FileManager.default.fileExists(atPath: program.path))
        #expect(!FileManager.default.fileExists(atPath: ended.path))
        #expect(FileManager.default.fileExists(atPath: running.path))
    }
}
