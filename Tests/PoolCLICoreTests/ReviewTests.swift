import CoreGraphics
import Foundation
import Synchronization
@_spi(PoolCLI) @testable import PoolCLICore
import PoolFacesTesting
@_spi(PoolCLI) import PoolPeopleTesting
@testable import PoolTerminalUI
import Testing

@Suite(.hermetic) struct TerminalInputTests {
    @Test func bytesBecomeKeysHoweverTheReadsSplitThem() {
        var parser = TerminalKeyParser()
        #expect(parser.feed(Array("An".utf8)) == [.character("A"), .character("n")])
        #expect(parser.feed([0x0D, 0x09, 0x7F, 0x03]) == [.enter, .tab, .backspace, .control("c")])
        // An arrow key arriving in two reads, and a letter of two bytes arriving in two reads.
        #expect(parser.feed([0x1B, 0x5B]) == [])
        #expect(parser.feed([0x44]) == [.left])
        let letter = Array("é".utf8)
        #expect(parser.feed([letter[0]]) == [])
        #expect(parser.feed([letter[1]]) == [.character("é")])
        #expect(parser.feed(Array("\u{1B}[3~\u{1B}[H\u{1B}OF".utf8)) == [.delete, .home, .end])
        // A sequence that means nothing here is dropped whole, not typed as letters.
        #expect(parser.feed(Array("\u{1B}[?62;4cx".utf8)) == [.character("x")])
    }

    @Test func aLoneEscapeIsAKeyOnceNothingFollows() {
        var parser = TerminalKeyParser()
        #expect(parser.feed([0x1B]) == [])
        #expect(parser.flush() == [.escape])
        #expect(parser.flush() == [])
        // Half a sequence waits for its end however long that takes: an arrow key split by a pause is still an arrow.
        #expect(parser.feed([0x1B, 0x5B]) == [])
        #expect(parser.flush() == [])
        #expect(parser.feed(Array("A".utf8)) == [.up])
    }

    @Test func pastedTextIsOneKeyAndNeverCommands() {
        var parser = TerminalKeyParser()
        #expect(parser.feed(Array("\u{1B}[200~q x\u{1B}[2".utf8)) == [])
        #expect(parser.feed(Array("01~s".utf8)) == [.paste("q x"), .character("s")])
        // A paste whose end comes after any number of quiet reads is still one paste: its Enter and
        // its `x` never save a name and ignore the next group.
        #expect(parser.feed(Array("\u{1B}[200~Anna".utf8)) == [])
        for _ in 0..<40 { #expect(parser.flush() == []) }
        #expect(parser.feed(Array("\rx\u{1B}[201~q".utf8)) == [.paste("Anna\rx"), .character("q")])
        // Text that only looks like the start of the closing mark is text.
        #expect(parser.feed(Array("\u{1B}[200~a\u{1B}[20".utf8)) == [])
        #expect(parser.feed(Array("9b\u{1B}[201~".utf8)) == [.paste("a\u{1B}[209b")])
        // A paste far longer than a name keeps its start only, and the rest goes with it up to the mark.
        let long = Array("\u{1B}[200~".utf8) + [UInt8](repeating: 0x61, count: 3 * TerminalKeyParser.pasteLimit)
        #expect(parser.feed(long) == [])
        #expect(parser.feed(Array("xs\u{1B}[201~".utf8)) == [.paste(String(repeating: "a", count: TerminalKeyParser.pasteLimit))])
    }

    @Test func whatIsNotAKeyNeverActsAsOne() {
        var parser = TerminalKeyParser()
        // A terminal's reply to the picture query, whole and split over two reads, then a real key.
        #expect(parser.feed(Array("\u{1B}_Gi=31;OK\u{1B}\\s".utf8)) == [.character("s")])
        #expect(parser.feed(Array("\u{1B}_Gi=31;O".utf8)) == [])
        // The rest of a reply may come after a pause, and after any length: it never starts a name.
        #expect(parser.flush() == [])
        #expect(parser.feed([UInt8](repeating: 0x4B, count: 10_000)) == [])
        #expect(parser.feed(Array("K\u{1B}\\\u{1B}]11;rgb:0000/0000/0000\u{07}\u{1B}P1$r0m\u{1B}\\n".utf8)) == [.character("n")])
        // Alt with a letter is not Escape and then that letter: Alt-x must not cancel a name and ignore a group.
        #expect(parser.feed([0x1B, 0x78]) == [])
        // Escape and Ctrl-C in one read are both keys.
        #expect(parser.feed([0x1B, 0x03]) == [.escape, .control("c")])
        // Ctrl-C ends a sequence or a reply left open; it is never swallowed with it.
        #expect(parser.feed([0x1B, 0x5B, 0x31, 0x03]) == [.control("c")])
        #expect(parser.feed([0x1B, 0x50, 0x61, 0x03, 0x62]) == [.control("c"), .character("b")])
        // Bytes that are not UTF-8 are dropped without taking the key after them.
        #expect(parser.feed([0x80, 0x61]) == [.character("a")])
        #expect(parser.feed([0xC3, 0x62]) == [.character("b")])
        #expect(parser.feed([0xFF, 0xC0, 0xAF, 0xED, 0xA0, 0x80, 0x63]) == [.character("c")])
    }

    @Test func theNameLineEditsByWholeCharactersAndCompletes() {
        var line = LineEditor()
        for key in [TerminalKey.character("A"), .character("n"), .character("👩‍👧"), .left, .backspace, .character("a")] { line.handle(key) }
        #expect(line.text == "Aa👩‍👧")
        #expect(line.cursor == 2)
        line.handle(.end)
        line.handle(.backspace)
        #expect(line.text == "Aa")
        // An accent typed after its letter joins it: one character, one step of the cursor.
        var accented = LineEditor("Rene")
        accented.handle(.character("\u{301}"))
        #expect(accented.characters.count == 4 && accented.cursor == 4)
        accented.handle(.backspace)
        #expect(accented.text == "Ren")
        // One match fills in; several fill in as far as they agree.
        var one = LineEditor("an")
        #expect(one.complete(from: ["Anna", "Bob"]) == ["Anna"])
        #expect(one.text == "Anna")
        var several = LineEditor("a")
        #expect(several.complete(from: ["Anna", "Anton", "Bob"]) == ["Anna", "Anton"])
        #expect(several.text == "An")
        // A paste is one line with nothing a terminal would act on.
        var pasted = LineEditor()
        pasted.handle(.paste("Jordan\u{1B}[31m\nrm -rf"))
        #expect(pasted.text == "Jordan[31m")
        // The joiners that hold an emoji or a Persian word together stay; other invisible marks go.
        var joined = LineEditor()
        joined.handle(.paste("👩\u{200D}👧 می\u{200C}خواهم\u{200B}\u{202E}"))
        #expect(joined.text == "👩\u{200D}👧 می\u{200C}خواهم")
        #expect(joined.characters.first == "👩\u{200D}👧")
    }
}

@Suite(.hermetic) struct TerminalImagesTests {
    @Test func aKittyPictureIsSentOnceInPiecesAndPlacedByItsNumber() {
        let png = Data((0..<7000).map { UInt8($0 % 251) })
        let sent = TerminalImages.kittyTransmit(png: png, id: 7)
        let pieces = sent.components(separatedBy: "\u{1B}\\").filter { !$0.isEmpty }
        #expect(pieces.count == 3)
        #expect(pieces[0].hasPrefix("\u{1B}_Ga=t,f=100,t=d,q=2,i=7,m=1;"))
        #expect(pieces[1].hasPrefix("\u{1B}_Gm=1;"))
        #expect(pieces[2].hasPrefix("\u{1B}_Gm=0;"))
        let payload = pieces.map { String($0.split(separator: ";", maxSplits: 1)[1]) }
        #expect(payload.dropLast().allSatisfy { $0.utf8.count == 4096 })
        #expect(Data(base64Encoded: payload.joined()) == png)
        // A small picture is one piece that says nothing follows; no picture is nothing at all.
        #expect(TerminalImages.kittyTransmit(png: Data([1, 2, 3]), id: 1) == "\u{1B}_Ga=t,f=100,t=d,q=2,i=1,m=0;AQID\u{1B}\\")
        #expect(TerminalImages.kittyTransmit(png: Data(), id: 1).isEmpty)
        // Drawing a frame places what was sent, as that picture's one placement, and takes it off
        // the screen without freeing it; only a new card, a suspend and the way out free pictures.
        #expect(TerminalImages.kittyPlace(id: 7, columns: 12, rows: 6) == "\u{1B}_Ga=p,i=7,p=1,q=2,C=1,c=12,r=6\u{1B}\\")
        #expect(TerminalImages.kittyUnplace(id: 7) == "\u{1B}_Ga=d,d=i,i=7,q=2\u{1B}\\")
        #expect(TerminalImages.kittyFree(id: 7) == "\u{1B}_Ga=d,d=I,i=7,q=2\u{1B}\\")
        #expect(TerminalImages.kittyFreeAll.description == TerminalImages.kittyIDs.map(TerminalImages.kittyFree).joined())
        // Two rows of faces fit the ids a screen frees.
        #expect(TerminalImages.kittyIDs.count == 2 * PeopleReview.shown + 1 && TerminalImages.kittyIDs.contains(TerminalImages.fieldID))
    }

    @Test func anInlineImageSaysItsSizeInCells() {
        #expect(TerminalImages.iterm(png: Data([1, 2, 3]), columns: 10, rows: 5) == "\u{1B}]1337;File=inline=1;size=3;width=10;height=5;preserveAspectRatio=1:AQID\u{07}")
        #expect(TerminalImages.iterm(png: Data(), columns: 10, rows: 5).isEmpty)
    }

    @Test func blocksShowTwoPixelsACell() throws {
        // Red over blue: one cell with a red upper half and a blue lower half.
        let context = try #require(CGContext(
            data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 2, height: 1))
        context.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 1, width: 2, height: 1))
        let lines = TerminalImages.blocks(try #require(context.makeImage()), columns: 1, rows: 1)
        #expect(lines == ["\u{1B}[38;2;255;0;0;48;2;0;0;255m▀\u{1B}[0m"])
        // A window that claims an absurd size gets no picture rather than an absurd buffer.
        #expect(TerminalImages.blocks(try #require(context.makeImage()), columns: 60000, rows: 60000).isEmpty)
        #expect(TerminalImages.blocks(try #require(context.makeImage()), columns: 0, rows: 4).isEmpty)
    }

    @Test func theTerminalsAnswerThenItsNameDecideHowPicturesShow() {
        let kitty = Array("\u{1B}_Gi=31;OK\u{1B}\\\u{1B}[?62;4c".utf8), plain = Array("\u{1B}[?1;2c".utf8)
        #expect(TerminalImages.deviceAttributesAnswered(in: kitty))
        #expect(!TerminalImages.deviceAttributesAnswered(in: Array("\u{1B}_Gi=31;OK\u{1B}\\".utf8)))
        #expect(TerminalImages.kittyAnswered(in: kitty))
        #expect(!TerminalImages.kittyAnswered(in: plain))
        #expect(TerminalImages.mode(kittyAnswered: true, environment: [:]) == .kitty)
        #expect(TerminalImages.mode(kittyAnswered: false, environment: ["TERM_PROGRAM": "iTerm.app", "TERM": "xterm-256color"]) == .iterm)
        #expect(TerminalImages.mode(kittyAnswered: false, environment: ["TERM_PROGRAM": "Apple_Terminal", "TERM": "xterm-256color"]) == .blocks)
        // Inside tmux a picture may not arrive whole, whatever the outer terminal answered.
        #expect(TerminalImages.mode(kittyAnswered: true, environment: ["TMUX": "/tmp/tmux-501/default,1,0"]) == .blocks)
        #expect(TerminalImages.mode(kittyAnswered: false, environment: ["TERM": "dumb"]) == .none)
    }
}

@Suite(.hermetic) struct PeopleReviewTests {
    /// Three groups of 12, 10 and 8 faces, none named.
    private func world(wrapping: ((InMemoryPeopleStore) -> any PeopleStore)? = nil) throws -> PeopleWorld {
        let world = try PeopleWorld(wrapping: wrapping)
        var faces = MadeUpFaces()
        try world.add(person: 1, count: 12, faces: &faces)
        try world.add(person: 2, count: 10, faces: &faces)
        try world.add(person: 3, count: 8, faces: &faces)
        try world.regroup()
        return world
    }

    /// Counts how often the record is read: each reading derives everyone from every face.
    private final class CountingStore: PeopleStore {
        let inner: InMemoryPeopleStore
        let loads = Mutex(0)

        init(_ inner: InMemoryPeopleStore) { self.inner = inner }

        func load() -> PeopleRecord {
            loads.withLock { $0 += 1 }
            return inner.load()
        }

        func save(_ record: PeopleRecord, replacing revision: Int) throws(PeopleError) { try inner.save(record, replacing: revision) }
    }

    @Test func theNextCardIsOneReadingOfEveryone() throws {
        let counting = Mutex<CountingStore?>(nil)
        let world = try world { inner in
            let store = CountingStore(inner)
            counting.withLock { $0 = store }
            return store
        }
        let store = try #require(counting.withLock { $0 })
        var review = try PeopleReview(desk: world.desk)
        store.loads.withLock { $0 = 0 }
        #expect(try review.handle(.character("s")) == .newFaces)
        #expect(store.loads.withLock { $0 } == 1)
    }

    private func type(_ text: String, into review: inout PeopleReview) throws {
        for character in text { _ = try review.handle(.character(character)) }
    }

    @Test func everyAnswerIsOneCommandSavedAtOnce() throws {
        let world = try world()
        var review = try PeopleReview(desk: world.desk)
        guard case .who(let first) = review.screen else {
            Issue.record("expected the largest group first")
            return
        }
        #expect(first.group.faces == 12)
        #expect(first.faces.count == 6)
        #expect(review.position == 1 && review.total == 3)

        // Mark the second face as someone else, then name the group.
        _ = try review.handle(.character("2"))
        #expect(try review.handle(.character("r")) == .redraw)
        try type("Anna", into: &review)
        #expect(try review.handle(.enter) == .newFaces)
        // The name and the face left out are one save: either both are written or neither.
        #expect(world.people.load().decisions.count == 2)
        #expect(world.people.load().revision == 1)
        #expect(try world.photos(of: "Anna") == [1: 11])
        #expect(review.commands == ["pool people name \(first.group.id) Anna", "pool people remove-face \(first.faces[1].row.face) --person Anna"])

        // The next group: ignored with one key. The last: skipped, which writes nothing.
        guard case .who(let second) = review.screen else {
            Issue.record("expected the second group")
            return
        }
        #expect(second.group.faces == 10)
        #expect(try review.handle(.character("x")) == .newFaces)
        #expect(try review.handle(.character("s")) == .newFaces)
        #expect(review.commands.last == "pool people ignore \(second.group.id)")
        #expect(world.people.load().decisions.count == 3)
        guard case .finished = review.screen else {
            Issue.record("expected nothing left to ask")
            return
        }
        // The last screen stays until the person leaves it: a stray key neither quits nor writes.
        #expect(try review.handle(.character("x")) == .redraw)
        #expect(world.people.load().decisions.count == 3)
        #expect(try review.handle(.character("q")) == .quit)
    }

    @Test func lowercaseLettersAreCommandsUntilANameIsBeingTyped() throws {
        let world = try world()
        var review = try PeopleReview(desk: world.desk)
        // `n` starts the name; after it, s and x and q are letters.
        _ = try review.handle(.character("n"))
        // Enter on an empty name stays in the name: leaving would turn the next letters into commands.
        #expect(try review.handle(.enter) == .redraw)
        try type("sixq", into: &review)
        guard case .who(let card) = review.screen else {
            Issue.record("expected a card")
            return
        }
        #expect(card.typing && card.name.text == "sixq")
        #expect(world.people.load().decisions.isEmpty)
        // Escape leaves the name without saving; then q quits.
        _ = try review.handle(.escape)
        #expect(try review.handle(.character("q")) == .quit)
        #expect(try review.handle(.control("c")) == .quit)
    }

    @Test func aNameSomeoneHasNeedsASecondEnter() throws {
        let world = try world()
        var review = try PeopleReview(desk: world.desk)
        try type("Anna", into: &review)
        _ = try review.handle(.enter)
        let anna = try #require(try world.desk.list().first { $0.name == "Anna" })
        guard case .who(let second) = review.screen else {
            Issue.record("expected the second group")
            return
        }

        // The same name again: asked first, as the plain command asks for `--merge`.
        try type("Anna", into: &review)
        #expect(try review.handle(.enter) == .redraw)
        #expect(review.message?.contains("already called Anna") == true)
        #expect(world.people.load().decisions.count == 1)
        // Changing the name withdraws the question: the changed name is asked about afresh.
        _ = try review.handle(.backspace)
        _ = try review.handle(.character("a"))
        #expect(try review.handle(.enter) == .redraw)
        #expect(world.people.load().decisions.count == 1)
        #expect(try review.handle(.enter) == .newFaces)
        #expect(try world.photos(of: "Anna") == [1: 12, 2: 10])
        // The merge is by the person's id: two people may share a name.
        #expect(review.commands.last == "pool people merge \(second.group.id) --into \(anna.id)")
    }

    @Test func undoTakesBackThisSessionsWholeAnswersOnly() throws {
        let world = try world()
        // An answer from before this review: not this screen's to take back.
        _ = try world.desk.ignore(try world.group(of: 3))
        var review = try PeopleReview(desk: world.desk)
        #expect(review.total == 2)
        _ = try review.handle(.character("2"))
        _ = try review.handle(.character("r"))
        try type("Anna", into: &review)
        _ = try review.handle(.enter)
        #expect(try world.photos(of: "Anna") == [1: 11])

        // One `u` takes back the name and the removed face together, in one save, and the group is asked again.
        let before = world.people.load().revision
        #expect(try review.handle(.character("u")) == .newFaces)
        #expect(world.people.load().revision == before + 1)
        #expect(review.commands.isEmpty)
        #expect(try world.desk.list().isEmpty)
        guard case .who(let back) = review.screen else {
            Issue.record("expected the undone group again")
            return
        }
        #expect(back.group.faces == 12 && back.removed.isEmpty)
        #expect(try review.handle(.character("u")) == .redraw)
        #expect(review.message == "Nothing to take back in this session.")
        #expect(try world.desk.groups(unnamed: true, minimumFaces: 5).count == 2)

        // `m` with nobody to merge into says so and writes nothing.
        let written = world.people.load().decisions.count
        _ = try review.handle(.character("m"))
        #expect(review.message?.contains("does not look like anyone") == true)
        #expect(world.people.load().decisions.count == written)
    }

    @Test func undoNeverTakesBackAnotherWritersDecision() throws {
        let world = try world()
        var review = try PeopleReview(desk: world.desk)
        try type("Anna", into: &review)
        _ = try review.handle(.enter)
        // Another `pool` ignores the smallest group after the answer here: its decision is now the latest.
        _ = try world.desk.ignore(try world.group(of: 3))
        #expect(try review.handle(.character("u")) == .newFaces)
        #expect(try world.desk.list().isEmpty)
        #expect(try world.desk.groups(unnamed: true, minimumFaces: 5).map(\.faces) == [12, 10])
        #expect(review.commands.isEmpty)

        // An answer someone else already took back is gone from this session too, and nothing else goes with it.
        try type("Anna", into: &review)
        _ = try review.handle(.enter)
        _ = try world.desk.undo()
        #expect(try review.handle(.character("u")) == .newFaces)
        #expect(review.commands.isEmpty)
        #expect(try world.desk.groups(unnamed: true, minimumFaces: 5).map(\.faces) == [12, 10])
    }

    @Test func aNameTwoPeopleShareIsNotGuessedAt() throws {
        let world = try world()
        // Photos names two different people "Sam", each by where their faces are.
        let named = (0..<9).map { NamedFace(person: "AAAA-1111", name: "Sam", isOwner: false, photo: "photo-1-\($0)", x: 0.5, y: 0.5) }
            + (0..<8).map { NamedFace(person: "BBBB-2222", name: "Sam", isOwner: false, photo: "photo-2-\($0)", x: 0.5, y: 0.5) }
        try world.store.syncNamedFaces(named, source: "a")
        try world.store.syncAlbums([
            PhotoAlbum(id: "AAAA-1111", title: "Sam", kind: .person, photoIDs: (0..<9).map { "photo-1-\($0)" }),
            PhotoAlbum(id: "BBBB-2222", title: "Sam", kind: .person, photoIDs: (0..<8).map { "photo-2-\($0)" }),
        ], source: "a")
        var review = try PeopleReview(desk: world.desk)
        guard case .who(let card) = review.screen else {
            Issue.record("expected the group nobody named")
            return
        }
        #expect(card.group.faces == 8)
        try type("Sam", into: &review)
        #expect(try review.handle(.enter) == .redraw)
        #expect(try review.handle(.enter) == .redraw)
        #expect(review.message?.contains("2 people are called Sam") == true)
        #expect(world.people.load().decisions.isEmpty)
    }

    @Test func aFaceLeftOutOfSomeoneOnlyPhotosNamesIsLeftOut() throws {
        let world = try world()
        // Photos names the first made-up person "Sam"; pool has no person of its own for them yet.
        let named = (0..<9).map { NamedFace(person: "AAAA-1111", name: "Sam", isOwner: false, photo: "photo-1-\($0)", x: 0.5, y: 0.5) }
        try world.store.syncNamedFaces(named, source: "a")
        try world.store.syncAlbums([PhotoAlbum(id: "AAAA-1111", title: "Sam", kind: .person, photoIDs: (0..<9).map { "photo-1-\($0)" })], source: "a")
        var review = try PeopleReview(desk: world.desk)
        guard case .who(let card) = review.screen else {
            Issue.record("expected the largest group nobody named")
            return
        }
        #expect(card.group.faces == 10)
        _ = try review.handle(.character("2"))
        _ = try review.handle(.character("r"))
        try type("Sam", into: &review)
        #expect(try review.handle(.enter) == .redraw)
        #expect(try review.handle(.enter) == .newFaces)
        // The first decision about Sam gives them an id of pool's own; the face left out follows that id.
        #expect(try world.photos(of: "Sam") == [1: 12, 2: 9])
        #expect(world.people.load().revision == 1)
        let sam = try #require(world.people.load().people.first)
        #expect(review.commands == ["pool people merge \(card.group.id) --into \(sam.id)", "pool people remove-face \(card.faces[1].row.face) --person \(sam.id)"])
        #expect(try review.handle(.character("u")) == .newFaces)
        #expect(world.people.load().people.isEmpty)
    }

    @Test func anAnswerCarriesWhatWasOnScreen() throws {
        let world = try world()
        let shown = try #require(try world.desk.reviewable(minimumFaces: 5).first)
        // The same group number and the same counts, but one face is another face: not what was shown.
        var other = shown.seen
        let face = try #require(other.faces.first)
        other.faces.remove(face)
        other.faces.insert(FaceAnchor(photo: "photo-9-0", box: face.box))
        #expect(throws: PoolError.people(.changed)) { try world.desk.ignore(shown.group.id, seen: other) }
        #expect(throws: PoolError.people(.changed)) { try world.desk.name(shown.group.id, as: "Anna", seen: other) }
        // Anything said since the card was read makes it stale too, whoever said it and about whom.
        _ = try world.desk.ignore(try world.group(of: 3))
        #expect(throws: PoolError.people(.changed)) { try world.desk.name(shown.group.id, as: "Anna", seen: shown.seen) }
        #expect(world.people.load().decisions.count == 1)
        // A fresh look is taken as it is.
        let fresh = try #require(try world.desk.reviewable(minimumFaces: 5).first)
        #expect(try world.desk.name(fresh.group.id, as: "Anna", seen: fresh.seen).decisions.count == 1)
    }

    @Test func aSavedChangeIsReportedEvenWhenLookingAgainFails() throws {
        let forgetful = Mutex<ForgetfulPeopleStore?>(nil)
        let world = try PeopleWorld { base in
            let store = ForgetfulPeopleStore(base)
            forgetful.withLock { $0 = store }
            return store
        }
        var faces = MadeUpFaces()
        try world.add(person: 1, count: 12, faces: &faces)
        try world.add(person: 2, count: 10, faces: &faces)
        try world.regroup()
        _ = try world.desk.name(try world.group(of: 1), as: "Anna")
        // The merge is saved, then the look that words its sentence fails: it is still a merge, with its decision.
        forgetful.withLock { $0?.arm() }
        let outcome = try world.desk.merge([try world.group(of: 2)], into: "Anna")
        #expect(outcome.decisions.count == 1)
        #expect(outcome.message.hasSuffix("merged into Anna."))
        #expect(try world.photos(of: "Anna") == [1: 12, 2: 10])
        #expect(try world.desk.undo(decisions: outcome.decisions).decisions.count == 1)
        #expect(try world.photos(of: "Anna") == [1: 12])
    }

    @Test func anAnswerAboutAGroupThatChangedMeanwhileWritesNothing() throws {
        let world = try world()
        var review = try PeopleReview(desk: world.desk)
        guard case .who(let first) = review.screen else {
            Issue.record("expected a card")
            return
        }
        // Another `pool` names the group on screen while the card is open.
        _ = try world.desk.name(first.group.id, as: "Zed")
        try type("Anna", into: &review)
        #expect(try review.handle(.enter) == .newFaces)
        #expect(review.message?.contains("changed while it was on screen") == true)
        #expect(world.people.load().decisions.count == 1)
        #expect(try world.desk.list().map(\.name) == ["Zed"])
        guard case .who(let next) = review.screen else {
            Issue.record("expected the next group")
            return
        }
        #expect(next.group.id != first.group.id)
        #expect(try review.handle(.character("x")) == .newFaces)
        #expect(review.commands == ["pool people ignore \(next.group.id)"])
    }

    @Test func theSamePersonPassMergesOrTellsApart() throws {
        let world = try PeopleWorld()
        var faces = MadeUpFaces()
        try world.add(person: 1, count: 10, faces: &faces, noise: 0.01)
        try world.add(person: 9, count: 10, faces: &faces, noise: 0.01, around: faces.between(1, 2, share: 0.22))
        let apart = FaceGrouping.Options(link: 0.98, minimumNeighbours: 3, accept: 0.6, merge: 0.999)
        try People.regroup(store: world.store, record: world.people.load(), options: apart)
        _ = try world.desk.name(try world.group(of: 1), as: "Anna")

        var review = try PeopleReview(desk: world.desk, samePass: true)
        guard case .same(let pair) = review.screen else {
            Issue.record("expected a pair to ask about")
            return
        }
        #expect(pair.likeness.name == "Anna")
        #expect(pair.groupFaces.count == 6 && pair.personFaces.count == 6)
        #expect(try review.handle(.character("n")) == .newFaces)
        // By the person's id, which is whose faces were shown.
        #expect(review.commands == ["pool people different \(pair.group.id) \(pair.likeness.person)"])
        guard case .finished = review.screen else {
            Issue.record("expected nothing left to ask")
            return
        }
        #expect(try review.handle(.character("u")) == .newFaces)

        #expect(try review.handle(.character("y")) == .newFaces)
        #expect(try world.photos(of: "Anna") == [1: 10, 9: 10])
        #expect(review.commands == ["pool people merge \(pair.group.id) --into \(pair.likeness.person)"])
    }

    @Test func wideCharactersCountAsTheCellsTheyTake() {
        #expect(PeopleReview.cells("Anna") == 4)
        #expect(PeopleReview.cells("日本語") == 6)
        #expect(PeopleReview.cells("e\u{301}") == 1)
        #expect(PeopleReview.clipped("日本語", to: 5) == "日本")
        #expect(PeopleReview.wrapped("one two three", to: 7) == ["one two", "three"])
    }
}

@Suite(.hermetic) struct ReviewLookTests {
    /// Three groups of 12, 10 and 8 faces, none named.
    private func review() throws -> (PeopleWorld, PeopleReview) {
        let world = try PeopleWorld()
        var faces = MadeUpFaces()
        try world.add(person: 1, count: 12, faces: &faces)
        try world.add(person: 2, count: 10, faces: &faces)
        try world.add(person: 3, count: 8, faces: &faces)
        try world.regroup()
        return (world, try PeopleReview(desk: world.desk))
    }

    private func cells(_ line: [ReviewSpan]) -> Int { line.reduce(0) { $0 + PeopleReview.cells($1.text) } }

    @Test func theScreenAtAHundredColumnsIsTheApprovedLayoutCellForCell() throws {
        var (_, review) = try review()
        _ = try review.handle(.character("5"))
        _ = try review.handle(.character("r"))
        let frame = review.frame(columns: 100, rows: 30, pictures: true)
        let lines = frame.plain
        // A row down from the top, a six-cell margin, 88 cells of content; the header ends with the count and the progress line.
        #expect(lines[0].isEmpty && lines[2].isEmpty && lines[3].isEmpty)
        #expect(lines[1] == "      ● pool  people" + String(repeating: " ", count: 42) + "1 of 3  " + String(repeating: "━", count: 8) + String(repeating: "─", count: 16))
        #expect(cells(frame.lines[1]) == 6 + 88)
        #expect(lines[4] == "      Who is this?")
        #expect(lines[5] == "      12 photos that look like one person")
        // Six tiles of 12 by 6 cells, three cells apart, on rows 7 to 12; nothing drawn around them.
        #expect(frame.tiles.map(\.column) == [6, 21, 36, 51, 66, 81])
        #expect(frame.tiles.allSatisfy { $0.row == 7 && $0.columns == 12 && $0.rows == 6 })
        #expect(frame.tiles.map(\.faded) == [false, false, false, false, true, false])
        #expect((6...12).allSatisfy { lines[$0].isEmpty })
        // Each number is centred under its tile; the marked one carries a cross.
        #expect(lines[13] == "           1              2              3              4             × 5             6      ")
        #expect((14...16).allSatisfy { lines[$0].isEmpty } && (18...20).allSatisfy { lines[$0].isEmpty })
        // The name field is on row 17, 58 cells from the margin.
        #expect(frame.field.map { [$0.row, $0.column, $0.width] } == [17, 6, 58])
        #expect(lines[21] == "      n name    s skip    x not someone    5 r not this one    u undo    q quit")
        #expect(lines[22].isEmpty && lines[23] == "      Marked faces are left out when you save a name.")
        #expect(lines.count == 24)
        // The colours are the roles of the design, and only the title parts are bold.
        #expect(frame.lines[1].filter { !$0.text.allSatisfy { $0 == " " } }.map(\.tone) == [.pool, .title, .weak, .weak, .pool, .rule])
        #expect(frame.lines[13].filter { !$0.text.allSatisfy { $0 == " " } }.map(\.tone) == [.faint, .faint, .faint, .faint, .red, .faint])
        #expect(frame.lines[21].filter { !$0.text.allSatisfy { $0 == " " } }.map(\.tone) == [.text, .weak, .text, .weak, .text, .weak, .text, .weak, .text, .weak, .text, .weak])
        #expect(frame.lines.flatMap(\.self).filter(\.bold).map(\.text) == [" pool", "Who is this?"])
    }

    @Test func aNarrowerOrShorterWindowKeepsThePartsAndShedsFromTheRight() throws {
        let (_, review) = try review()
        // 80 columns: a two-cell margin so that every key still fits, tiles of 10 by 5 two cells apart, everything inside the window.
        let eighty = review.frame(columns: 80, rows: 30, pictures: true)
        #expect(eighty.tiles.map(\.column) == [2, 14, 26, 38, 50, 62] && eighty.tiles.allSatisfy { $0.columns == 10 && $0.rows == 5 })
        #expect(eighty.lines.allSatisfy { cells($0) <= 80 })
        #expect(eighty.plain.contains("  n name    s skip    x not someone    1-6 r not this one    u undo    q quit"))
        // 60 columns: tiles of 8 by 4 one cell apart, the field as wide as the content, the last key shed.
        let sixty = review.frame(columns: 60, rows: 30, pictures: true)
        #expect(sixty.tiles.map(\.column) == [2, 11, 20, 29, 38, 47] && sixty.tiles.allSatisfy { $0.columns == 8 && $0.rows == 4 })
        #expect(sixty.field?.width == 56 && sixty.lines.allSatisfy { cells($0) <= 60 })
        #expect(sixty.plain.contains("  n name    s skip    x not someone    1-6 r not this one"))
        // A window too short for the mock's rhythm keeps one blank row between parts and smaller tiles.
        let short = review.frame(columns: 100, rows: 17, pictures: true)
        #expect(short.tiles.allSatisfy { $0.rows == 4 && $0.columns == 8 } && short.lines.count <= 17)
        // With no room or no pictures at all, the faces are a key away.
        for bare in [review.frame(columns: 100, rows: 13, pictures: true), review.frame(columns: 100, rows: 30, pictures: false)] {
            #expect(bare.tiles.isEmpty)
            #expect(bare.plain.contains("      n name    s skip    x not someone    o open the faces    u undo    q quit"))
        }
    }

    @Test func theNameFieldShowsTheTypedTextTheSuggestedRestAndWhereTheCursorIs() throws {
        var (world, review) = try review()
        // Empty: a pale placeholder, no cursor.
        var field = try #require(review.frame(columns: 100, rows: 30, pictures: true).field)
        #expect(field.cells.map(\.text) == ["   ", "Type a name", String(repeating: " ", count: 41), "   "])
        #expect(field.cells[1].tone == .pale && field.cursor == nil)
        #expect(review.frame(columns: 100, rows: 30, pictures: true).cursor() == "\u{1B}[?25l")

        _ = try world.desk.name(try world.group(of: 3), as: "Maria Lopez")
        review = try PeopleReview(desk: world.desk)
        for character in "Mar" { _ = try review.handle(.character(character)) }
        let frame = review.frame(columns: 100, rows: 30, pictures: true)
        field = try #require(frame.field)
        // Typed text white and bold, the suggested rest pale, a pale `tab` three cells from the right edge.
        #expect(field.cells.map(\.text) == ["   ", "Mar", "ia Lopez", String(repeating: " ", count: 38), "tab", "   "])
        #expect(field.cells.map(\.tone) == [.text, .onPool, .pale, .text, .pale, .text] && field.cells[1].bold)
        #expect(field.cells.reduce(0) { $0 + PeopleReview.cells($1.text) } == 58)
        // The terminal's own cursor stands before the suggestion: row 17, margin 6, padding 3, three letters.
        #expect(field.cursor == 6 && frame.cursor() == "\u{1B}[18;13H\u{1B}[?25h")
        #expect(frame.plain[21] == "      enter save    tab accept    esc cancel")
        // Right at the end of the text takes the suggestion, as Tab does.
        _ = try review.handle(.right)
        #expect(try #require(review.frame(columns: 100, rows: 30, pictures: true).field).cells.map(\.text).prefix(2) == ["   ", "Maria Lopez"])
        // `tab` is gone once the text comes within two cells of it, and a long name shows its end.
        #expect(PeopleReview.field(typed: String(repeating: "a", count: 46), cursor: 46, suggestion: "b", placeholder: "", width: 58).cells.map(\.text).contains("tab"))
        #expect(!PeopleReview.field(typed: String(repeating: "a", count: 47), cursor: 47, suggestion: "b", placeholder: "", width: 58).cells.map(\.text).contains("tab"))
        let long = PeopleReview.field(typed: String(repeating: "a", count: 60) + "z", cursor: 61, suggestion: "", placeholder: "", width: 58)
        #expect(long.cells[1].text.count == 52 && long.cells[1].text.hasSuffix("z") && long.cursor == 55)
    }

    @Test func theFieldHasThreeFormsAndTheTerminalDecidesWhich() {
        let field = ReviewFrame.Field(row: 17, column: 6, width: 12, cells: PeopleReview.field(typed: "Mar", cursor: 3, suggestion: "ia", placeholder: "", width: 12).cells, cursor: 6)
        let blue = "38;2;85;159;239", fill = "48;2;85;159;239"
        // As a picture the text has no background of its own: the blue shape lies under it.
        let picture = ReviewFrame.rendered(field, form: .picture, palette: .dark)
        #expect(!picture.contains("48;2") && picture.contains("\u{1B}[0;1;38;2;255;255;255mMar") && picture.contains("\u{1B}[0;38;2;223;235;250mia"))
        // As one row of blue: round caps where the terminal draws them, half-cell ends anywhere, the cells between filled.
        let caps = ReviewFrame.rendered(field, form: .caps, palette: .dark), halves = ReviewFrame.rendered(field, form: .halves, palette: .light)
        #expect(caps.hasPrefix("\u{1B}[0;\(blue)m\u{E0B6}") && caps.hasSuffix("\u{1B}[0;\(blue)m\u{E0B4}\u{1B}[0m"))
        #expect(halves.hasPrefix("\u{1B}[0;\(blue)m▐") && halves.hasSuffix("\u{1B}[0;\(blue)m▌\u{1B}[0m"))
        #expect(caps.contains("\u{1B}[0;1;38;2;255;255;255;\(fill)mMar") && caps.components(separatedBy: fill).count == 6)
        // Every form is as wide as the field.
        for text in [picture, caps, halves] {
            let shown = text.replacing(/\u{1B}\[[0-9;]*m/, with: "")
            #expect(shown.count == 12)
        }

        let ghostty = ["TERM": "xterm-ghostty", "GHOSTTY_RESOURCES_DIR": "/x"], kitty = ["TERM": "xterm-kitty", "KITTY_WINDOW_ID": "1"]
        #expect(ReviewFieldForm.choose(mode: .kitty, environment: ghostty) == .picture)
        #expect(ReviewFieldForm.choose(mode: .kitty, environment: kitty) == .picture)
        // Without pictures the same terminals still draw the caps.
        #expect(ReviewFieldForm.choose(mode: .blocks, environment: ghostty) == .caps)
        #expect(ReviewFieldForm.choose(mode: .iterm, environment: ["TERM_PROGRAM": "WezTerm"]) == .caps)
        #expect(ReviewFieldForm.choose(mode: .iterm, environment: ["TERM_PROGRAM": "iTerm.app"]) == .halves)
        #expect(ReviewFieldForm.choose(mode: .blocks, environment: ["TERM_PROGRAM": "Apple_Terminal"]) == .halves)
        #expect(ReviewFieldForm.choose(mode: .kitty, environment: ["TERM_PROGRAM": "WarpTerminal"]) == .halves)
        #expect(ReviewFieldForm.choose(mode: .kitty, environment: ghostty.merging(["TMUX": "1"]) { $1 }) == .halves)
        // The cursor is the terminal's own steady bar while the review runs, and its own again after.
        #expect(ReviewFrame.barCursor == "\u{1B}[6 q")
    }

    @Test func thePaletteFollowsTheTerminalsBackground() {
        func reply(_ colour: String, end: String = "\u{1B}\\") -> [UInt8] { Array("\u{1B}]11;rgb:\(colour)\(end)\u{1B}[?62;4c".utf8) }
        #expect(ReviewPalette.background(in: reply("ffff/ffff/ffff")) == .init(0xFFFFFF))
        #expect(ReviewPalette.background(in: reply("1e1e/2020/2e2e", end: "\u{07}")) == .init(0x1E202E))
        #expect(ReviewPalette.background(in: reply("f/8/0")) == .init(0xFF8800) && ReviewPalette.background(in: reply("12/34/56")) == .init(0x123456))
        #expect(ReviewPalette.background(in: Array("\u{1B}[?62;4c".utf8)) == nil && ReviewPalette.background(in: reply("zz/00/00")) == nil)
        // Light only when the terminal says its background is light; dark when it says nothing.
        let light = ReviewPalette.choose(background: .init(0xF1F1F1)), dark = ReviewPalette.choose(background: .init(0x1E202E))
        #expect(light.title == .init(0x334558) && light.text == .init(0x334558) && light.weak == .init(0x9198A0) && light.faint == .init(0xB8B8B8))
        #expect(light.rule == .init(0xD6D9DD) && light.red == .init(0xFF2C2C) && light.background == .init(0xF1F1F1))
        #expect(dark.title == .init(0xEEF1F6) && dark.text == .init(0xD1D3D6) && dark.weak == .init(0x989CA4) && dark.faint == .init(0x82868C))
        #expect(dark.rule == .init(0x37383D) && dark.red == .init(0xFF6B6B) && dark.background == .init(0x1E202E))
        #expect(ReviewPalette.choose(background: nil) == .dark)
        // One blue and the field's two text colours on both.
        for palette in [light, dark] { #expect(palette.pool == .init(0x559FEF) && palette.onPool == .init(0xFFFFFF) && palette.pale == .init(0xDFEBFA)) }
        #expect(ReviewFrame.rendered([ReviewSpan("pool", .title, bold: true), .init("  ", .text), .init("x", .weak)], palette: .dark)
            == "\u{1B}[0;1;38;2;238;241;246mpool\u{1B}[0m  \u{1B}[0;38;2;152;156;164mx\u{1B}[0m")
    }

    @Test func tilesHaveRoundedCornersAndTheFieldsShapeRoundEnds() throws {
        func alpha(_ image: CGImage, _ x: Int, _ y: Int) throws -> UInt8 {
            let data = try #require(image.dataProvider?.data), bytes = try #require(CFDataGetBytePtr(data))
            return bytes[y * image.bytesPerRow + x * 4 + 3]
        }
        let context = try #require(CGContext(
            data: nil, width: 40, height: 40, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 40, height: 40))
        let portrait = try #require(context.makeImage())
        // A tile is exactly the pixels of its cells, opaque in the middle, nothing at the corners.
        let tile = try #require(TerminalImages.tile(portrait, width: 96, height: 108, radius: 8))
        #expect(tile.width == 96 && tile.height == 108)
        #expect(try alpha(tile, 48, 54) == 255 && alpha(tile, 0, 0) == 0 && alpha(tile, 95, 107) == 0)
        // Marked as someone else, it is the same tile at a little over a quarter of its strength.
        let faded = try #require(TerminalImages.tile(portrait, width: 96, height: 108, radius: 8, opacity: 0.28))
        #expect((68...74).contains(try alpha(faded, 48, 54)))
        // The field's shape is two rows tall, as round at its ends as it is tall, in a picture of
        // three rows: half a row of nothing above and below, so it is placed on whole cells with
        // the text's row in its middle. (Placed with a pixel offset, a terminal squeezed it.)
        let pool = try #require(TerminalImages.pool(width: 464, rowHeight: 18))
        #expect(pool.width == 464 && pool.height == 54)
        #expect(try alpha(pool, 232, 27) == 255 && alpha(pool, 232, 10) == 255 && alpha(pool, 232, 44) == 255)
        #expect(try alpha(pool, 232, 4) == 0 && alpha(pool, 232, 49) == 0 && alpha(pool, 0, 9) == 0 && alpha(pool, 2, 27) == 255 && alpha(pool, 463, 44) == 0)
        #expect(TerminalImages.kittyPlaceUnder(id: 13, columns: 58, rows: 3) == "\u{1B}_Ga=p,i=13,p=1,q=2,C=1,c=58,r=3,z=-1\u{1B}\\")

        // A face at the edge of its photo is cut from inside the photo for a tile: no black where the photo ends.
        let corner = FaceBox(x: 0, y: 0, width: 0.2, height: 0.2)
        func red(_ image: CGImage, _ x: Int, _ y: Int) throws -> UInt8 {
            let copy = try #require(CGContext(
                data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            copy.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return try #require(copy.data).load(fromByteOffset: (y * image.width + x) * 4, as: UInt8.self)
        }
        let padded = try #require(FacePoints.portrait(of: portrait, box: corner, side: 64))
        let inside = try #require(FacePoints.portrait(of: portrait, box: corner, side: 64, inside: true))
        let corners = [(1, 1), (62, 1), (1, 62), (62, 62)]
        #expect(try corners.contains { try red(padded, $0.0, $0.1) == 0 })
        #expect(try corners.allSatisfy { try red(inside, $0.0, $0.1) == 255 })
    }

    @Test func theSamePersonPassAndTheEndUseTheSameParts() throws {
        let world = try PeopleWorld()
        var faces = MadeUpFaces()
        try world.add(person: 1, count: 10, faces: &faces, noise: 0.01)
        try world.add(person: 9, count: 10, faces: &faces, noise: 0.01, around: faces.between(1, 2, share: 0.22))
        try People.regroup(store: world.store, record: world.people.load(), options: FaceGrouping.Options(link: 0.98, minimumNeighbours: 3, accept: 0.6, merge: 0.999))
        _ = try world.desk.name(try world.group(of: 1), as: "Anna")
        // The group that looks like Anna offers her name in the field; Tab takes it.
        var naming = try PeopleReview(desk: world.desk)
        #expect(try #require(naming.frame(columns: 100, rows: 30, pictures: true).field).cells.map(\.text).prefix(2) == ["   ", "Anna"])
        _ = try naming.handle(.tab)
        guard case .who(let card) = naming.screen else {
            Issue.record("expected the card")
            return
        }
        #expect(card.typing && card.name.text == "Anna")

        var review = try PeopleReview(desk: world.desk, samePass: true)
        let frame = review.frame(columns: 100, rows: 34, pictures: true)
        #expect(frame.plain[4] == "      Same person?" && frame.plain[5] == "      10 photos above, Anna below")
        // Two rows of the same tiles, a blank row between them, and no name field.
        #expect(frame.tiles.count == 12 && Set(frame.tiles.map(\.row)) == [7, 14] && frame.tiles.map(\.picture) == Array(0..<12))
        #expect(frame.field == nil && frame.cursor() == "\u{1B}[?25l")
        #expect(frame.plain.contains("      y same person    n different    s not sure    u undo    q quit"))
        #expect(review.frame(columns: 100, rows: 20, pictures: true).tiles.allSatisfy { $0.rows == 4 })
        _ = try review.handle(.character("y"))
        let done = review.frame(columns: 100, rows: 30, pictures: true)
        #expect(done.plain[4] == "      Nothing left to ask." && done.tiles.isEmpty && done.field == nil)
        #expect(done.plain.contains("      u undo    q quit"))
    }
}

