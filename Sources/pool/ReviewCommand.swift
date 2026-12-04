import ArgumentParser
import CoreGraphics
import Darwin
import Foundation
@_spi(PoolCLI) import PoolCLICore
@_spi(PoolCLI) import PoolTerminalUI
import Synchronization

extension PeopleCommand {
    /// `Writes`: it saves the names the person gives, and only the person at the terminal can answer it.
    struct Review: AsyncParsableCommand, Writes {
        static let configuration = CommandConfiguration(
            abstract: "Go through the groups of faces nobody named, one at a time, on a full screen.",
            discussion: """
                Shows each group's best faces and asks who it is; then asks, for groups that look like someone with a name, \
                whether they are the same person. Every answer is saved at once, so quitting loses nothing, and each is one of \
                the plain `pool people` commands: they are printed at the end. Pictures use the terminal's own image support \
                where it has one (the kitty protocol, or inline images) and blocks of colour elsewhere; `o` writes the sheet \
                and opens it. It needs a terminal: an agent uses the plain commands instead.
                """,
        )

        @Option(help: "How to show pictures: auto, kitty, iterm, blocks or none.") var images = "auto"
        @Option(help: ArgumentHelp("Only groups with at least this many faces. 5 by default, the groups worth a person's time; `pool people groups` lists the smaller ones.", valueName: "n")) var minFaces = 5
        @Flag(help: "Start with the \"same person?\" questions.") var same = false
        @OptionGroup var output: OutputOptions

        func run() async throws {
            let format = output.resolved
            try await runCommand(format: format) { [images, minFaces, same] () throws(PoolError) in
                guard isatty(STDIN_FILENO) == 1, isatty(STDOUT_FILENO) == 1 else { throw .people(.noTerminal) }
                let forced = images == "auto" ? nil : TerminalImages.Mode(rawValue: images)
                guard images == "auto" || forced != nil else { throw .query(.invalidArgument("--images is auto, kitty, iterm, blocks or none.")) }
                let desk = PeopleDesk(store: try makeStore().0)
                var review = try PeopleReview(desk: desk, minimumFaces: minFaces, samePass: same)
                if case .finished = review.screen {
                    print(same
                        ? "Nothing to ask: no unnamed group of \(minFaces) faces or more looks like someone with a name."
                        : "Nothing to review: no unnamed group has \(minFaces) faces or more.")
                    return printNext([Next("pool people groups", why: "Every group, with who it is."), Next("pool index --people", why: "Reads faces in photos not read yet.")])
                }
                let screen = try ReviewScreen(mode: forced)
                let ending: Result<ReviewScreen.Ending, PoolError>
                do throws(PoolError) {
                    ending = .success(try await screen.run(&review, desk: desk))
                } catch {
                    ending = .failure(error)
                }
                screen.leave()
                // However it ended, the answers given are saved: say which.
                if review.commands.isEmpty {
                    print("No answers given; nothing changed.")
                } else {
                    print("Saved \(review.commands.count) answer\(review.commands.count == 1 ? "" : "s"). The same as:")
                    for command in review.commands { print("  " + Output.terminalSafe(command)) }
                }
                switch ending {
                case .success(.quit): break
                case .success(.interrupted): throw .cancelled
                case .success(.signal(let number)):
                    // Ended from outside: end the way the signal asked, now that the terminal is back.
                    signal(number, SIG_DFL)
                    raise(number)
                    throw .cancelled
                case .failure(let error): throw error
                }
            }
        }
    }
}

/// What a signal handler may touch: plain globals, each read once before any handler is installed
/// so that none is first set up inside one.
private nonisolated(unsafe) var savedTerminal = termios()
private nonisolated(unsafe) var terminalIsRaw = false
private nonisolated(unsafe) var showsKittyPictures = false
/// Set by handlers on whatever thread the signal lands on and read by the review's task: atomics,
/// which a handler may store to. The signal that asked the review to end is never cleared, so a
/// stop in between cannot lose it.
private let endSignal = Atomic<Int32>(0)
private let stopRequested = Atomic<Bool>(false)
private let windowChanged = Atomic<Bool>(false)
/// The folder of sheets opened from the review, removed however the process ends short of a crash.
private nonisolated(unsafe) var sheetFolder: URL?
/// Ends a frame left open, ends bracketed paste, shows the cursor and leaves the alternate screen.
/// The cursor gets its own shape back too: while a name is typed it is a steady bar.
private let restoreSequence: StaticString = "\u{1B}[?2026l\u{1B}[?2004l\u{1B}[0 q\u{1B}[?25h\u{1B}[?1049l"
private let enterSequence = "\u{1B}[?1049h\u{1B}[?25l\u{1B}[?2004h" + ReviewFrame.barCursor
private let sheetFolderPrefix = TemporaryFolders.reviewSheets

private func removeSheets() {
    if let sheetFolder { try? FileManager.default.removeItem(at: sheetFolder) }
    sheetFolder = nil
}

/// A review that crashed could not remove its sheets: the next one does, for every review that is no longer running.
private func removeLeftoverSheets() {
    let folder = FileManager.default.temporaryDirectory
    for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where name.hasPrefix(sheetFolderPrefix) {
        let owner = name.dropFirst(sheetFolderPrefix.count).split(separator: "-").first.flatMap { pid_t($0) }
        if let owner, owner == getpid() || kill(owner, 0) == 0 || errno == EPERM { continue }
        try? FileManager.default.removeItem(at: folder.appending(path: name))
    }
}

private func emit(_ text: StaticString) {
    _ = Darwin.write(STDOUT_FILENO, text.utf8Start, text.utf8CodeUnitCount)
}

/// Puts the terminal back. Called from signal handlers and at exit too, so it only sets attributes
/// and writes. The attributes go first and at once: a terminal that takes no output must not keep
/// them raw. The flag is cleared last, so a signal in the middle restores again instead of skipping.
private func restoreTerminal() {
    guard terminalIsRaw else { return }
    tcsetattr(STDIN_FILENO, TCSANOW, &savedTerminal)
    if showsKittyPictures { emit(TerminalImages.kittyFreeAll) }
    emit(restoreSequence)
    terminalIsRaw = false
}

@discardableResult
private func enterRaw() -> Bool {
    var raw = savedTerminal
    cfmakeraw(&raw)
    // Marked raw before it is: a signal between the two restores a terminal that needs it or one that does not mind.
    terminalIsRaw = true
    guard tcsetattr(STDIN_FILENO, TCSAFLUSH, &raw) == 0 else {
        terminalIsRaw = false
        return false
    }
    return true
}

/// The pictures of the card on screen, handed from the task that loads them to the review's loop.
private struct Pictures: Sendable {
    var card = 0
    /// 0 while nothing has arrived, 1 with what this Mac has, 2 with what had to be fetched as well.
    var stage = 0
    var rows = [[CGImage?]]()
}

/// Shared by the loading task and the loop, which run on different threads.
private final class PictureBox: Sendable {
    let pictures = Mutex(Pictures())
}

/// The full-screen side of the review: raw mode, the alternate screen, signals, reading keys and
/// drawing frames. Whatever way it ends, the terminal is put back as it was.
private final class ReviewScreen {
    enum Ending {
        case quit, interrupted
        case signal(Int32)
    }

    private enum Input {
        case bytes([UInt8])
        /// Nothing arrived for a tenth of a second.
        case quiet
        /// The terminal is gone.
        case closed
    }

    private var mode: TerminalImages.Mode
    private var parser = TerminalKeyParser()
    private var palette = ReviewPalette.dark
    private var form = ReviewFieldForm.halves
    /// Each face on screen cut out square, by row; the tiles drawn from them, by picture number.
    private var portraits = [[CGImage?]]()
    private var tiles = [Int: CGImage]()
    private var tilePNGs = [Int: Data]()
    private var poolPNG: Data?
    /// What the tiles and the field's shape were last drawn for: sizes, faces and which are faded.
    private var drawnFor = ""
    private let loaded = PictureBox()
    private var loading: Task<Void, Never>?
    private var card = 0
    private var stage = 0
    /// Whether the card's faces are on screen (or it has none to show): before that, no answer is taken.
    private var cardShown = false
    /// Whether the frame last written shows the question, so a key can be an answer to it.
    private var answerable = false

    init(mode forced: TerminalImages.Mode?) throws(PoolError) {
        mode = forced ?? .none
        guard tcgetattr(STDIN_FILENO, &savedTerminal) == 0 else { throw .people(.noTerminal) }
        showsKittyPictures = false
        endSignal.store(0, ordering: .relaxed)
        stopRequested.store(false, ordering: .relaxed)
        windowChanged.store(false, ordering: .relaxed)
        _ = (restoreSequence.utf8CodeUnitCount, TerminalImages.kittyFreeAll.utf8CodeUnitCount)
        removeLeftoverSheets()
        // Handlers first, raw mode after: `exit` from anywhere, a crash or a kill must never find
        // the terminal raw with nobody to put it back. They only write and restore.
        atexit {
            restoreTerminal()
            removeSheets()
        }
        for crash in [SIGSEGV, SIGBUS, SIGILL, SIGTRAP, SIGABRT, SIGFPE] {
            signal(crash) { number in
                restoreTerminal()
                signal(number, SIG_DFL)
                raise(number)
            }
        }
        for end in [SIGTERM, SIGHUP, SIGQUIT] { signal(end) { endSignal.store($0, ordering: .relaxed) } }
        signal(SIGTSTP) { _ in stopRequested.store(true, ordering: .relaxed) }
        signal(SIGWINCH) { _ in windowChanged.store(true, ordering: .relaxed) }
        signal(SIGCONT) { _ in windowChanged.store(true, ordering: .relaxed) }
        guard enterRaw() else {
            leave()
            throw .people(.noTerminal)
        }
        let answer = probe()
        if forced == nil { mode = answer.mode }
        palette = ReviewPalette.choose(background: answer.background)
        form = ReviewFieldForm.choose(mode: mode, environment: ProcessInfo.processInfo.environment)
        showsKittyPictures = mode == .kitty
        write(enterSequence)
    }

    func leave() {
        loading?.cancel()
        restoreTerminal()
        for number in [SIGSEGV, SIGBUS, SIGILL, SIGTRAP, SIGABRT, SIGFPE, SIGTERM, SIGHUP, SIGQUIT, SIGTSTP, SIGWINCH, SIGCONT] { signal(number, SIG_DFL) }
        // The sheets opened from here show faces: they do not outlive the review.
        removeSheets()
    }

    /// Whether `descriptor` can be read (or written) within a tenth of a second.
    private func wait(for descriptor: Int32, writing: Bool, seconds: Double = 0.1) -> Int32 {
        var ready = fd_set()
        ready.fds_bits.0 = 1 << descriptor
        var wait = timeval(tv_sec: 0, tv_usec: Int32(seconds * 1_000_000))
        return writing ? select(descriptor + 1, nil, &ready, nil, &wait) : select(descriptor + 1, &ready, nil, nil, &wait)
    }

    /// Writes in pieces the terminal has room for, so a terminal that stopped taking output cannot
    /// hold the review: a signal to end stops the write, and five seconds without room give the frame up.
    private func write(_ text: String) {
        var bytes = Array(text.utf8)[...], stalled = 0
        while !bytes.isEmpty, endSignal.load(ordering: .relaxed) == 0, stalled < 50 {
            let room = wait(for: STDOUT_FILENO, writing: true)
            guard room > 0 else {
                if room < 0, errno != EINTR { return }
                stalled += room == 0 ? 1 : 0
                continue
            }
            stalled = 0
            let written = bytes.prefix(1024).withUnsafeBytes { Darwin.write(STDOUT_FILENO, $0.baseAddress, $0.count) }
            guard written > 0 else {
                if errno == EINTR || errno == EAGAIN { continue }
                return
            }
            bytes = bytes.dropFirst(written)
        }
    }

    /// Waits a tenth of a second for input, so signals and a lone Escape are noticed, and tells
    /// "nothing yet" from "the terminal is gone", which a read alone cannot.
    private func input(seconds: Double = 0.1) -> Input {
        switch wait(for: STDIN_FILENO, writing: false, seconds: seconds) {
        case 0: return .quiet
        case ..<0: return errno == EINTR ? .bytes([]) : .closed
        default: break
        }
        var buffer = [UInt8](repeating: 0, count: 4096)
        let count = read(STDIN_FILENO, &buffer, buffer.count)
        if count > 0 { return .bytes(Array(buffer[..<count])) }
        return count < 0 && (errno == EINTR || errno == EAGAIN) ? .bytes([]) : .closed
    }

    /// Asks the terminal what it can show and what colour its background is, waiting at most a
    /// second for its answers. The answers go through the key parser too: one that arrives late or
    /// in pieces is still read as an answer.
    private func probe() -> (mode: TerminalImages.Mode, background: ReviewPalette.RGB?) {
        write(ReviewPalette.backgroundQuery + TerminalImages.kittyQuery + TerminalImages.deviceAttributes)
        var reply = [UInt8]()
        let deadline = ContinuousClock.now + .seconds(1)
        reading: while ContinuousClock.now < deadline, !TerminalImages.deviceAttributesAnswered(in: reply) {
            switch input() {
            case .bytes(let bytes):
                reply += bytes
                _ = parser.feed(bytes)
            case .quiet: continue
            case .closed: break reading
            }
        }
        let mode = TerminalImages.mode(kittyAnswered: TerminalImages.kittyAnswered(in: reply), environment: ProcessInfo.processInfo.environment)
        return (mode, ReviewPalette.background(in: reply))
    }

    private var size: (columns: Int, rows: Int, cellWidth: Int, cellHeight: Int) {
        var window = winsize()
        guard ioctl(STDOUT_FILENO, TIOCGWINSZ, &window) == 0, window.ws_col > 0, window.ws_row > 0 else { return (80, 24, 8, 16) }
        let columns = Int(window.ws_col), rows = Int(window.ws_row)
        // Without pixel sizes, a cell is taken as twice as tall as it is wide.
        guard window.ws_xpixel > 0, window.ws_ypixel > 0 else { return (columns, rows, 8, 16) }
        return (columns, rows, max(1, Int(window.ws_xpixel) / columns), max(1, Int(window.ws_ypixel) / rows))
    }

    private var fits: Bool {
        let size = size
        return size.columns >= PeopleReview.minimumSize.columns && size.rows >= PeopleReview.minimumSize.rows
    }

    private func faces(of review: PeopleReview) -> [[FaceRecord]] {
        switch review.screen {
        case .who(let card): [card.faces.map(\.face)]
        case .same(let pair): [pair.groupFaces.map(\.face), pair.personFaces.map(\.face)]
        case .finished: []
        }
    }

    /// Starts cutting the faces on screen out of their photos in a task of its own: the loop keeps
    /// reading keys, so Ctrl-C and Ctrl-Z never wait for a photo. What this Mac has comes first;
    /// what must be fetched follows. With `newCard` the pictures on screen belong to another
    /// question and go at once.
    private func load(_ review: PeopleReview, desk: PeopleDesk, newCard: Bool) {
        loading?.cancel()
        card += 1
        stage = 0
        let faces = faces(of: review)
        if newCard {
            portraits = []
            tiles = [:]
            tilePNGs = [:]
            drawnFor = ""
            transmit()
            cardShown = mode == .none || faces.isEmpty
        }
        guard mode != .none, !faces.isEmpty else { return }
        // Large enough for the largest tile; the tile itself is drawn at its exact size from this.
        let size = size, tile = PeopleReview.Geometry(columns: size.columns).tile
        let side = min(480, max(96, max(tile * size.cellWidth, tile / 2 * size.cellHeight)))
        let card = card, loaded = loaded, store = desk.store
        loading = Task {
            func deliver(_ photos: [String: CGImage], stage: Int) {
                let rows = faces.map { Images.portraits(of: $0, from: photos, side: side, inside: true) }
                loaded.pictures.withLock { if $0.card <= card { $0 = Pictures(card: card, stage: stage, rows: rows) } }
            }
            let all = faces.flatMap { $0 }
            // A photo that cannot be listed or read shows as an empty tile; `o` says why.
            var photos = (try? await Images.facePhotos(of: all, store: store, localOnly: true)) ?? [:]
            guard !Task.isCancelled else { return }
            deliver(photos, stage: 1)
            let missing = all.filter { photos[$0.photo] == nil }
            guard !missing.isEmpty else { return }
            photos.merge((try? await Images.facePhotos(of: missing, store: store)) ?? [:]) { first, _ in first }
            guard !Task.isCancelled else { return }
            deliver(photos, stage: 2)
        }
    }

    /// Takes over pictures the loading task has ready for the card on screen. True when there were some.
    private func takePictures() -> Bool {
        let fresh: Pictures? = loaded.pictures.withLock { $0.card == card && $0.stage > stage ? $0 : nil }
        guard let fresh else { return false }
        stage = fresh.stage
        portraits = fresh.rows
        drawnFor = ""
        cardShown = true
        return true
    }

    /// Draws the tiles and the field's shape at the exact pixel size their cells have, when the
    /// frame asks for other sizes, other faces or other faded ones than the last: rounded corners
    /// and the fade are part of the picture, since nothing can be drawn over or around one.
    private func prepare(_ frame: ReviewFrame) {
        let size = size
        let wanted = "\(card).\(stage).\(size.cellWidth)x\(size.cellHeight)." + frame.tiles.map { "\($0.picture):\($0.columns)x\($0.rows)\($0.faded ? "f" : "")" }.joined(separator: ",")
            + ".\(form == .picture ? frame.field?.width ?? 0 : 0)"
        guard wanted != drawnFor else { return }
        drawnFor = wanted
        tiles = [:]
        tilePNGs = [:]
        for tile in frame.tiles {
            let band = tile.picture / PeopleReview.shown, index = tile.picture % PeopleReview.shown
            guard band < portraits.count, index < portraits[band].count, let portrait = portraits[band][index] else { continue }
            let image = TerminalImages.tile(
                portrait, width: tile.columns * size.cellWidth, height: tile.rows * size.cellHeight, radius: 0.9 * Double(size.cellWidth),
                opacity: tile.faded ? 0.28 : 1)
            tiles[tile.picture] = image
            if mode != .blocks { tilePNGs[tile.picture] = image.flatMap(Images.pngData) }
        }
        poolPNG = nil
        if form == .picture, let field = frame.field {
            poolPNG = TerminalImages.pool(width: field.width * size.cellWidth, rowHeight: size.cellHeight).flatMap(Images.pngData)
        }
        transmit()
    }

    /// Hands the pictures on screen to a kitty terminal once, in place of the ones it held; every
    /// frame then only places them.
    private func transmit() {
        guard mode == .kitty else { return }
        var text = TerminalImages.kittyFreeAll.description
        for (picture, png) in tilePNGs.sorted(by: { $0.key < $1.key }) where picture + 1 < TerminalImages.fieldID {
            text += TerminalImages.kittyTransmit(png: png, id: picture + 1)
        }
        if let poolPNG { text += TerminalImages.kittyTransmit(png: poolPNG, id: TerminalImages.fieldID) }
        write(text)
    }

    /// Writes `lines` from the top, each over what its row held, and blanks the rows below. The
    /// display is never erased as a whole: a kitty terminal frees pictures that are sent but not
    /// yet placed when it is.
    private func rows(_ lines: [String], count: Int) -> String {
        var text = "\u{1B}[H"
        for row in 0..<count { text += (row < lines.count ? lines[row] : "") + "\u{1B}[0m\u{1B}[K" + (row < count - 1 ? "\r\n" : "") }
        return text
    }

    private func at(_ row: Int, _ column: Int) -> String { "\u{1B}[\(row + 1);\(column + 1)H" }

    private func draw(_ review: PeopleReview) {
        let size = size
        // Everything between these two marks reaches the screen as one frame.
        var text = "\u{1B}[?2026h"
        if mode == .kitty { text += TerminalImages.kittyIDs.map(TerminalImages.kittyUnplace).joined() }
        guard fits else {
            let lines = [" This window is too small.", " Make it larger to go on,", " or press Ctrl-C to quit.", " Your answers are saved."]
            answerable = false
            return write(text + rows(lines.map { String($0.prefix(size.columns)) }, count: size.rows) + "\u{1B}[?25l\u{1B}[?2026l")
        }
        let frame = review.frame(columns: size.columns, rows: size.rows, pictures: mode != .none)
        prepare(frame)
        text += rows(frame.lines.prefix(size.rows).map { ReviewFrame.rendered($0, palette: palette) }, count: size.rows)
        if !cardShown, let first = frame.tiles.first {
            text += at(first.row, first.column) + ReviewFrame.rendered([ReviewSpan("Loading the faces", .faint)], palette: palette)
        }
        for tile in frame.tiles where tile.row + tile.rows <= size.rows && tile.column + tile.columns <= size.columns {
            switch mode {
            case .kitty where tilePNGs[tile.picture] != nil:
                text += at(tile.row, tile.column) + TerminalImages.kittyPlace(id: tile.picture + 1, columns: tile.columns, rows: tile.rows)
            case .iterm:
                guard let png = tilePNGs[tile.picture] else { continue }
                text += at(tile.row, tile.column) + TerminalImages.iterm(png: png, columns: tile.columns, rows: tile.rows)
            case .blocks:
                guard let image = tiles[tile.picture] else { continue }
                let background = (palette.background.red, palette.background.green, palette.background.blue)
                for (offset, line) in TerminalImages.blocks(image, columns: tile.columns, rows: tile.rows, on: background).enumerated() {
                    text += at(tile.row + offset, tile.column) + line
                }
            case .kitty, .none: break
            }
        }
        if let field = frame.field, field.row < size.rows {
            // The shape's picture covers the rows above and below the text's row too, half of each, so the text stands in its middle.
            let shaped = form == .picture && poolPNG != nil && field.row > 0 && field.row + 1 < size.rows
            if shaped {
                text += at(field.row - 1, field.column) + TerminalImages.kittyPlaceUnder(id: TerminalImages.fieldID, columns: field.width, rows: 3)
            }
            text += at(field.row, field.column) + ReviewFrame.rendered(field, form: shaped ? .picture : form == .picture ? .caps : form, palette: palette)
        }
        write(text + frame.cursor() + "\u{1B}[?2026l")
        answerable = cardShown
    }

    /// Draws again because the window or the pictures changed. When the frame before could not be
    /// answered (a warning, faces still loading), what was typed at it is dropped; the keys kept are returned.
    private func redraw(_ review: PeopleReview) -> [TerminalKey] {
        let couldAnswer = answerable
        draw(review)
        return couldAnswer ? [] : typedAhead()
    }

    /// What was typed before the frame now on screen was written is not an answer to it: it is
    /// read and dropped, except the keys that end or stop the review.
    private func typedAhead() -> [TerminalKey] {
        var kept = [TerminalKey]()
        while case .bytes(let bytes) = input(seconds: 0), !bytes.isEmpty {
            kept += parser.feed(bytes).filter(Self.alwaysTaken)
        }
        return kept
    }

    private static func alwaysTaken(_ key: TerminalKey) -> Bool {
        key == .control("c") || key == .control("d") || key == .control("z")
    }

    /// Reads keys until the review ends, and says how it ended.
    func run(_ review: inout PeopleReview, desk: PeopleDesk) async throws(PoolError) -> Ending {
        load(review, desk: desk, newCard: true)
        draw(review)
        var keys = typedAhead()
        while true {
            if Task.isCancelled { return .interrupted }
            let ended = endSignal.load(ordering: .relaxed)
            if ended != 0 { return .signal(ended) }
            if stopRequested.load(ordering: .relaxed) {
                guard suspend() else { return .interrupted }
                draw(review)
            }
            if windowChanged.exchange(false, ordering: .relaxed) {
                load(review, desk: desk, newCard: false)
                keys += redraw(review)
            }
            if takePictures() { keys += redraw(review) }
            if keys.isEmpty {
                switch input() {
                // An interrupted wait brought nothing: it is neither input nor a quiet tenth of a second.
                case .bytes(let bytes): keys = bytes.isEmpty ? [] : parser.feed(bytes)
                case .quiet: keys = parser.flush()
                // A terminal that went away is a hangup, and ends as one: there is nowhere left to report to.
                case .closed: return .signal(SIGHUP)
                }
            }
            var batch = keys[...]
            keys = []
            while let key = batch.popFirst() {
                if key == .control("z") {
                    guard suspend() else { return .interrupted }
                    draw(review)
                    continue
                }
                // A key answers the frame on screen: not a warning, not a card whose faces are still
                // loading, not a frame a resize has just made stale.
                guard Self.alwaysTaken(key) || (answerable && !windowChanged.load(ordering: .relaxed)) else { continue }
                switch try review.handle(key) {
                case .redraw: draw(review)
                case .newFaces:
                    load(review, desk: desk, newCard: true)
                    draw(review)
                    // The rest of this read was typed at the card that just left.
                    batch = ArraySlice(batch.filter(Self.alwaysTaken) + typedAhead())
                case .openSheet(let targets):
                    try await open(targets, review: &review, desk: desk)
                    draw(review)
                    batch = ArraySlice(batch.filter(Self.alwaysTaken) + typedAhead())
                case .quit:
                    return key == .control("c") ? .interrupted : .quit
                }
            }
        }
    }

    /// Writes the sheet of `targets` into a folder only this person can read, and opens it.
    private func open(_ targets: [String], review: inout PeopleReview, desk: PeopleDesk) async throws(PoolError) {
        do throws(PoolError) {
            let folder: URL
            if let sheetFolder {
                folder = sheetFolder
            } else {
                // The owner's process id is in the name, so a later review can tell a crashed one's leftovers.
                folder = FileManager.default.temporaryDirectory.appending(path: "\(sheetFolderPrefix)\(getpid())-\(UUID().uuidString)")
                do {
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                } catch {
                    throw PoolError.io("No folder for the sheet: \(error.localizedDescription)")
                }
                sheetFolder = folder
            }
            let file = folder.appending(path: "faces.jpg")
            _ = try await desk.sheet(for: targets, to: file)
            let opened = try await Subprocess.run(URL(filePath: "/usr/bin/open"), [file.path])
            review.say(opened.status == 0 ? "Opened the sheet. It is removed when the review ends." : "The sheet was written but could not be opened (open ended with \(opened.status)).")
        } catch {
            if case .cancelled = error { throw error }
            review.say("The sheet could not be shown: \(error.message)")
        }
    }

    /// Ctrl-Z: hand the terminal back, stop, and take it again when the shell continues us. The whole
    /// process group stops, as it would for a Ctrl-Z the terminal handled: `pool` runs under a parent
    /// of its own that only waits, and the shell is watching that parent. False when the terminal
    /// could not be taken again, which ends the review.
    private func suspend() -> Bool {
        restoreTerminal()
        signal(SIGTSTP, SIG_DFL)
        kill(0, SIGTSTP)
        // Cleared before the handler is back, so a stop asked for right after is not lost.
        stopRequested.store(false, ordering: .relaxed)
        signal(SIGTSTP) { _ in stopRequested.store(true, ordering: .relaxed) }
        guard enterRaw() else { return false }
        write(enterSequence)
        // Leaving freed the pictures a kitty terminal held.
        transmit()
        return true
    }
}
