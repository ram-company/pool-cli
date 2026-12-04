import CoreGraphics
import Foundation
@_spi(PoolCLI) @testable import PoolCLICore
@_spi(PoolCLI) import PoolSourcesTesting
import Testing
@_spi(PoolCLI) import PoolIndexSQLite

@Suite(.hermetic) struct LibraryDeskTests {
    let store: PhotoStore
    let library: ChangeableSource
    let log: ChangeLog
    let desk: LibraryDesk

    /// A Photos library of three photos (`3` a favourite) with albums of the person's own, a shared
    /// one and two that share a title, and a folder source that is only read.
    init() throws {
        store = try PhotoStore(url: temporaryURL("changes"), signature: "test")
        var favourite = record("3", source: "photos")
        favourite.isFavorite = true
        let photos = [record("1", source: "photos"), record("2", source: "photos"), favourite]
        let albums = [
            PhotoAlbum(id: "trip", title: "Trip", kind: .album, photoIDs: ["1", "2"]),
            PhotoAlbum(id: "best", title: "Best", kind: .album, photoIDs: ["2"]),
            PhotoAlbum(id: "Best", title: "Elsewhere", kind: .album, photoIDs: ["3"]),
            PhotoAlbum(id: "twin-1", title: "Twin", kind: .album, photoIDs: ["1"]),
            PhotoAlbum(id: "twin-2", title: "twin", kind: .album, photoIDs: ["2"]),
            PhotoAlbum(id: "family", title: "Family", kind: .shared, photoIDs: ["2"]),
        ]
        let library = ChangeableSource(id: "photos", photos: photos, albums: albums)
        self.library = library
        _ = try store.sync(photos, source: "photos")
        try store.syncAlbums(albums, source: "photos")
        _ = try store.sync([record("/f/a.jpg", source: "folder:/f")], source: "folder:/f")
        log = ChangeLog(url: temporaryURL("changes").appendingPathExtension("jsonl"))
        desk = LibraryDesk(store: store, patience: .seconds(5), log: log) { id throws(PoolError) in
            if id == "photos" { return library }
            return InMemoryAssetSource(id: id)
        }
    }

    /// A library whose answer to every change waits on the person for good.
    private struct Unanswering: AssetSource {
        let id = "photos"
        let hold: AsyncStream<Void>
        var changeKinds: Set<LibraryChange.Kind> { Set(LibraryChange.Kind.allCases) }
        func requireAccess() throws(SourceError) { }
        func assets() async throws(SourceError) -> [PhotoRecord] { [] }
        func image(for asset: PhotoRecord, longSide: CGFloat) async throws(ImageFailure) -> CGImage { throw .missing }
        func apply(_ change: LibraryChange) async throws(ChangeFailure) -> ChangeOutcome {
            for await _ in hold { }
            throw .declined
        }
    }

    private func held(_ album: String) throws -> Int? {
        try store.albums().first { $0.id == album }?.count
    }

    private func indexed(_ ids: String...) throws -> [String] {
        try store.records(ids: ids).map(\.id)
    }

    @Test func aDeleteWithoutAgreementChangesNothingAndCountsTheFavourites() async throws {
        let report = try await desk.run(.delete, photos: ["1", "3"], preview: true)
        #expect(!report.applied && report.photos == 2 && report.changed == nil)
        #expect(report.message.contains("1 of them favourites"))
        #expect(library.applied.isEmpty)
        #expect(try indexed("1", "3") == ["1", "3"])
    }

    @Test func aDeleteAsksTheLibraryOnceAndLeavesTheIndexWithoutThePhotos() async throws {
        let report = try await desk.run(.delete, photos: ["1", "2", "1"], preview: false)
        #expect(library.applied == [.delete(photos: ["1", "2"])])
        #expect(report.applied && report.changed == 2 && report.undo.isEmpty)
        #expect(try indexed("1", "2", "3") == ["3"])
        #expect(try held("trip") == 0)
    }

    @Test func aFavouriteReachesTheLibraryAndTheIndexFollowsItsAnswer() async throws {
        let report = try await desk.run(.favorite, photos: ["1", "3"], preview: false)
        #expect(library.applied == [.favorite(photos: ["1", "3"], isFavorite: true)])
        #expect(report.changed == 1 && report.unchanged == 1 && report.undo == ["pool unfavorite 1"])
        #expect(try store.records(ids: ["1"]).first?.isFavorite == true)

        _ = try await desk.run(.unfavorite, photos: ["1"], preview: false)
        #expect(try store.records(ids: ["1"]).first?.isFavorite == false)
    }

    @Test func albumChangesKeepTheIndexInStep() async throws {
        let made = try await desk.run(.createAlbum(title: " Skate days "), photos: ["3"], preview: false)
        let id = try #require(made.album?.id)
        #expect(made.album?.title == "Skate days")
        #expect(try held(id) == 1)

        let added = try await desk.run(.addToAlbum("skate days"), photos: ["1", "3"], preview: false)
        #expect(added.changed == 1 && added.unchanged == 1)
        #expect(try held(id) == 2)

        _ = try await desk.run(.removeFromAlbum(id), photos: ["3"], preview: false)
        #expect(try held(id) == 1)

        _ = try await desk.run(.renameAlbum(id, title: "Skate"), photos: [], preview: false)
        #expect(try store.albums().first { $0.id == id }?.title == "Skate")

        _ = try await desk.run(.moveBetweenAlbums(from: "Trip", to: "best"), photos: ["1", "2", "3"], preview: false)
        #expect(try held("trip") == 0)
        #expect(try held("best") == 2)

        _ = try await desk.run(.deleteAlbum("Skate"), photos: [], preview: false)
        #expect(try held(id) == nil)
        #expect(try indexed("1", "2", "3") == ["1", "2", "3"])
    }

    @Test func anAlbumIsNamedByItsIdBeforeAnyTitle() async throws {
        _ = try await desk.run(.renameAlbum("Best", title: "Far"), photos: [], preview: false)
        #expect(library.applied == [.renameAlbum(album: "Best", title: "Far")])
    }

    /// The index still calls `trip` "Trip" after Photos renamed it, and another album took the title.
    @Test func aTitleTheLibraryNoLongerGivesThatAlbumIsRefusedAndItsIdStillWorks() async throws {
        _ = try await library.apply(.renameAlbum(album: "trip", title: "Archive"))
        _ = try await library.apply(.createAlbum(title: "Trip", photos: []))
        for preview in [true, false] {
            let error = await #expect(throws: PoolError.self) { try await desk.run(.deleteAlbum("Trip"), photos: [], preview: preview) }
            #expect(error?.code == "change.refused")
        }
        #expect(!library.applied.contains(.deleteAlbum(album: "trip")))

        _ = try await desk.run(.deleteAlbum("trip"), photos: [], preview: false)
        #expect(library.applied.last == .deleteAlbum(album: "trip"))

        // "Elsewhere" keeps its title, and the library gained a second album of it since the index was made.
        _ = try await library.apply(.createAlbum(title: "Elsewhere", photos: []))
        let twin = await #expect(throws: PoolError.self) { try await desk.run(.addToAlbum("Elsewhere"), photos: ["1"], preview: false) }
        #expect(twin?.code == "change.refused")
        #expect(!library.applied.contains(.addToAlbum(album: "Best", photos: ["1"])))
    }

    /// A preview has no wait that would notice the cancel, so it proves the check after the library was asked.
    @Test(arguments: [true, false]) func aCommandCancelledBeforeItsChangeNeitherPreviewsNorAsksTheLibrary(preview: Bool) async throws {
        let desk = desk
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await desk.run(.renameAlbum("Trip", title: "Archive"), photos: [], preview: preview)
        }
        let error = await #expect(throws: PoolError.self) { try await cancelled.value }
        #expect(error == .cancelled)
        #expect(library.applied.isEmpty)
    }

    @Test func theCommandThatTakesAChangeBackQuotesItsWordsAndGuardsADash() {
        let commands: [(LibraryChange, String?)] = [
            (.delete(photos: ["1"]), nil),
            (.favorite(photos: ["1", "2"], isFavorite: false), "pool unfavorite 1 2"),
            (.hide(photos: ["A/L0/001"], isHidden: false), nil),
            (.createAlbum(title: "Mum's 60th", photos: ["1"]), "pool albums create 'Mum'\\''s 60th' 1"),
            (.createAlbum(title: "--yes", photos: ["1"]), "pool albums create -- --yes 1"),
            (.renameAlbum(album: "a", title: "Old; rm -rf ~"), "pool albums rename a 'Old; rm -rf ~'"),
            (.deleteAlbum(album: "a"), "pool albums delete a"),
            (.moveBetweenAlbums(from: "a", to: "b", photos: ["1"]), "pool albums move a b 1"),
        ]
        for (change, command) in commands {
            #expect(LibraryDesk.command(for: change) == command)
        }
    }

    @Test func whatCannotBeDoneIsRefusedBeforeTheLibraryIsAsked() async throws {
        let refusals: [(LibraryDesk.Action, [String], String)] = [
            (.favorite, [], "query.invalid_argument"),
            (.favorite, ["1", "nope"], "not_found"),
            (.delete, ["/f/a.jpg"], "change.unsupported"),
            (.delete, ["1", "/f/a.jpg"], "change.refused"),
            (.addToAlbum("Family"), ["1"], "change.refused"),
            (.addToAlbum("Trip"), ["/f/a.jpg"], "change.refused"),
            (.removeFromAlbum("Trp"), ["1"], "query.unknown_album"),
            (.deleteAlbum("Twin"), [], "change.ambiguous_album"),
            (.moveBetweenAlbums(from: "Trip", to: "trip"), ["1"], "query.invalid_argument"),
            (.createAlbum(title: "  "), ["1"], "query.invalid_argument"),
        ]
        for (action, photos, code) in refusals {
            let error = await #expect(throws: PoolError.self) { try await desk.run(action, photos: photos, preview: false) }
            #expect(error?.code == code, "\(action)")
        }
        #expect(library.applied.isEmpty)
    }

    @Test func whatPoolCannotTakeBackIsThePersonsToAgreeTo() {
        let agreed: [LibraryDesk.Action] = [.delete, .hide, .deleteAlbum("Trip")]
        let free: [LibraryDesk.Action] = [.favorite, .unfavorite, .createAlbum(title: "A"), .renameAlbum("Trip", title: "A"), .addToAlbum("Trip"), .removeFromAlbum("Trip"), .moveBetweenAlbums(from: "Trip", to: "Best")]
        #expect(agreed.allSatisfy(\.needsAgreement) && !free.contains(where: \.needsAgreement))
    }

    /// A hidden photo leaves the index and pool has no way back to it; an album made again still names it.
    @Test func aHideHasNoWayBackAndADeletedAlbumIsMadeAgainWithPhotosTheIndexLost() async throws {
        let hidden = try await desk.run(.hide, photos: ["2"], preview: false)
        #expect(library.applied == [.hide(photos: ["2"], isHidden: true)])
        #expect(hidden.changed == 1 && hidden.undo.isEmpty)
        #expect(try indexed("2").isEmpty)

        let deleted = try await desk.run(.deleteAlbum("Trip"), photos: [], preview: false)
        #expect(deleted.undo == ["pool albums create Trip 1 2"])
        let again = try await desk.run(.createAlbum(title: "Trip"), photos: ["1", "2"], preview: false)
        #expect(again.changed == 1 && again.missing == ["2"])
    }

    @Test func whatTheLibraryNoLongerHasOrOnlyShowsIsReportedAndTheIndexFollows() async throws {
        _ = try store.sync(try store.records(ids: ["1", "2", "3"]) + [record("gone", source: "photos"), record("lost", source: "photos")], source: "photos")
        library.showOnly(["1"])
        let report = try await desk.run(.delete, photos: ["1", "2", "gone"], preview: false)
        #expect(report.changed == 1 && report.missing == ["gone"] && report.refused == ["1"])
        #expect(try indexed("1", "2", "gone") == ["1"])

        #expect(try await desk.run(.favorite, photos: ["lost"], preview: false).missing == ["lost"])
        #expect(try indexed("lost").isEmpty)
    }

    @Test func thePersonsNoIsItsOwnFailureAndLeavesTheIndexAlone() async throws {
        library.fail(with: .declined)
        await #expect(throws: PoolError.change(.declined)) { try await desk.run(.delete, photos: ["1"], preview: false) }
        #expect(try indexed("1") == ["1"])
        #expect(try log.entries().map(\.state) == [.declined])
    }

    @Test func aChangeIsWrittenDownWithItsWayBackAndAPreviewIsNot() async throws {
        _ = try await desk.run(.favorite, photos: ["1"], preview: true)
        let report = try await desk.run(.favorite, photos: ["1", "3"], preview: false)
        let entries = try log.entries()
        #expect(entries.count == 1)
        #expect(entries.first?.state == .applied && entries.first?.change == "favorite" && entries.first?.changed == 1)
        #expect(entries.first?.undo == report.undo && entries.first?.message == report.message)
    }

    /// The system's question cannot be withdrawn, so a second one is not put beside it.
    @Test func noSecondQuestionIsAskedWhileOneIsUnansweredUntilTheIndexShowsItWentThrough() async throws {
        let (hold, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let waiting = LibraryDesk(store: store, patience: .milliseconds(20), log: log) { _ throws(PoolError) in Unanswering(hold: hold) }
        let first = await #expect(throws: PoolError.self) { try await waiting.run(.delete, photos: ["1"], preview: false) }
        #expect(first?.code == "change.unanswered")
        #expect(try log.entries().last?.state == .unanswered)

        let second = await #expect(throws: PoolError.self) { try await desk.run(.delete, photos: ["2"], preview: false) }
        #expect(second?.code == "change.pending")
        #expect(library.applied.isEmpty)
        // A change the system does not ask about goes ahead, and so does a preview.
        #expect(try await desk.run(.favorite, photos: ["2"], preview: false).applied)
        #expect(try await desk.run(.delete, photos: ["2"], preview: true).applied == false)

        // The person said yes after all: the photo left the library, and the index after its next pass.
        _ = try store.sync(try store.records(ids: ["2", "3"]), source: "photos")
        #expect(try await desk.run(.delete, photos: ["2"], preview: false).changed == 1)
    }

    @Test func aQuestionIsWrittenDownBeforeItIsAskedAndStaysAfterACancel() async throws {
        let (hold, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let waiting = LibraryDesk(store: store, patience: .seconds(60), log: log) { _ throws(PoolError) in Unanswering(hold: hold) }
        let asking = Task { try await waiting.run(.delete, photos: ["1"], preview: false) }
        while try log.entries().isEmpty { try await Task.sleep(for: .milliseconds(5)) }

        let second = await #expect(throws: PoolError.self) { try await desk.run(.hide, photos: ["2"], preview: false) }
        #expect(second?.code == "change.pending" && library.applied.isEmpty)

        asking.cancel()
        await #expect(throws: PoolError.cancelled) { try await asking.value }
        #expect(try log.entries().map(\.state) == [.unanswered])
    }

    @Test func anAlbumDeleteNobodyAnsweredKeepsTheCommandThatWouldRemakeIt() async throws {
        let (hold, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let waiting = LibraryDesk(store: store, patience: .milliseconds(20), log: log) { _ throws(PoolError) in Unanswering(hold: hold) }
        _ = await #expect(throws: PoolError.self) { try await waiting.run(.deleteAlbum("trip"), photos: [], preview: false) }
        let entries = try log.entries()
        #expect(entries.map(\.state) == [.unanswered] && entries.first?.undo == ["pool albums create Trip 1 2"])
    }

    /// A photo can leave the index while the question is up, for a reason that is not the answer:
    /// it was gone from the library before the question. So one photo gone lifts nothing.
    @Test func aQuestionHoldsUntilEveryPhotoItNamedHasLeftTheIndex() async throws {
        let (hold, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let waiting = LibraryDesk(store: store, patience: .milliseconds(20), log: log) { _ throws(PoolError) in Unanswering(hold: hold) }
        _ = await #expect(throws: PoolError.self) { try await waiting.run(.delete, photos: ["1", "2"], preview: false) }

        _ = try store.sync(try store.records(ids: ["1", "3"]), source: "photos")
        let held = await #expect(throws: PoolError.self) { try await desk.run(.delete, photos: ["3"], preview: false) }
        #expect(held?.code == "change.pending")

        _ = try store.sync(try store.records(ids: ["3"]), source: "photos")
        #expect(try await desk.run(.delete, photos: ["3"], preview: false).changed == 1)
    }

    /// The cancel lands while the command waits its turn at the log, held here as another writer
    /// holds it. From opening the source to that wait the command does not suspend, so once the
    /// source is opened it is past its own check for a cancel.
    @Test func aCancelBeforeTheLibraryIsAskedLeavesNoQuestionOnRecord() async throws {
        _ = try await desk.run(.favorite, photos: ["1"], preview: false)
        let other = open(log.url.path, O_RDWR)
        #expect(other >= 0 && flock(other, LOCK_EX) == 0)
        let (opened, signal) = AsyncStream<Void>.makeStream()
        let cancelled = LibraryDesk(store: store, patience: .seconds(5), log: log) { [library] _ throws(PoolError) in
            signal.yield()
            return library
        }
        let asking = Task { try await cancelled.run(.delete, photos: ["2"], preview: false) }
        for await _ in opened { break }
        try await Task.sleep(for: .milliseconds(100))
        asking.cancel()
        flock(other, LOCK_UN)
        close(other)
        await #expect(throws: PoolError.cancelled) { try await asking.value }
        // The line was written and then closed as failed, and the library was never asked.
        #expect(try log.latestAsked(in: "photos")?.state == .failed)
        #expect(library.applied.count == 1)
        #expect(try await desk.run(.delete, photos: ["2"], preview: false).changed == 1)
    }

    /// The worker and a cancel race for the change; whichever asks first has it, for good.
    @Test func aChangeIsTakenOrWithdrawnOnce() {
        let taken = LibraryDesk.Handoff()
        #expect(taken.take() && !taken.withdraw() && taken.take())
        let withdrawn = LibraryDesk.Handoff()
        #expect(withdrawn.withdraw() && !withdrawn.take() && withdrawn.withdraw())
    }

    @Test func anAskedChangeThatFailsIsWrittenAsFailedAndHoldsNothingUp() async throws {
        library.fail(with: .failed("Photos is not answering."))
        _ = await #expect(throws: PoolError.self) { try await desk.run(.delete, photos: ["1"], preview: false) }
        #expect(try log.entries().map(\.state) == [.failed])
        library.fail(with: nil)
        #expect(try await desk.run(.delete, photos: ["1"], preview: false).changed == 1)
        #expect(try log.entries().map(\.state) == [.failed, .applied])
    }

    @Test func aLogThatCannotTakeTheQuestionStopsTheChange() async throws {
        // Readable, so the check for an earlier question passes, and closed to writing.
        _ = try await desk.run(.favorite, photos: ["1"], preview: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: log.url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: log.url.path) }
        let refused = await #expect(throws: PoolError.self) { try await desk.run(.delete, photos: ["2"], preview: false) }
        #expect(refused?.code == "io" && library.applied.count == 1)
        #expect(try indexed("2") == ["2"])
    }

    @Test func thePersonCanHaveItAskedAgain() async throws {
        let (hold, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let waiting = LibraryDesk(store: store, patience: .milliseconds(20), log: log) { _ throws(PoolError) in Unanswering(hold: hold) }
        _ = await #expect(throws: PoolError.self) { try await waiting.run(.hide, photos: ["1"], preview: false) }
        #expect(try await desk.run(.delete, photos: ["2"], preview: false, askAgain: true).changed == 1)
    }

    @Test func aQuestionNobodyAnswersEndsTheWaitAndACancelEndsItSooner() async {
        let (hold, release) = AsyncStream<Void>.makeStream()
        let unanswered = await #expect(throws: PoolError.self) {
            try await LibraryDesk.answered(within: .milliseconds(20)) { () throws(PoolError) in
                for await _ in hold { }
                return 1
            }
        }
        #expect(unanswered?.code == "change.unanswered")

        let waiting = Task {
            try await LibraryDesk.answered(within: .seconds(60)) { () throws(PoolError) in
                for await _ in hold { }
                return 1
            }
        }
        waiting.cancel()
        let cancelled = await #expect(throws: PoolError.self) { try await waiting.value }
        #expect(cancelled == .cancelled)
        release.finish()
    }
}
