import Foundation
import PoolCLICore

/// A colour of the review screen, by what it is for. The screen has these and no others.
public enum ReviewTone: Sendable, Hashable {
    case title, text, weak, faint, rule, pool, red
    /// Text on the name field: white, and the paler blue of what is only suggested.
    case onPool, pale
}

/// A run of text in one colour.
public struct ReviewSpan: Sendable, Hashable {
    public var text: String
    public var tone: ReviewTone
    public var bold: Bool

    public init(_ text: String, _ tone: ReviewTone = .text, bold: Bool = false) {
        self.text = text
        self.tone = tone
        self.bold = bold
    }

    static func pad(_ count: Int) -> ReviewSpan { ReviewSpan(String(repeating: " ", count: max(0, count))) }
}

/// The screen's colours on a dark or a light terminal: Pool's greys, its one blue, and red for a
/// face marked as someone else.
public struct ReviewPalette: Sendable, Hashable {
    public struct RGB: Sendable, Hashable {
        public var red, green, blue: UInt8

        public init(_ hex: UInt32) {
            red = UInt8(hex >> 16 & 0xFF)
            green = UInt8(hex >> 8 & 0xFF)
            blue = UInt8(hex & 0xFF)
        }

        public init(red: UInt8, green: UInt8, blue: UInt8) {
            self.red = red
            self.green = green
            self.blue = blue
        }

        var code: String { "\(red);\(green);\(blue)" }
        /// 0 for black, 1 for white.
        var luminance: Double { (0.2126 * Double(red) + 0.7152 * Double(green) + 0.0722 * Double(blue)) / 255 }
    }

    public var title, text, weak, faint, rule, red: RGB
    /// The terminal's own background, as far as it said: colour blocks are blended onto it.
    public var background: RGB
    public let pool = RGB(0x559FEF), onPool = RGB(0xFFFFFF), pale = RGB(0xDFEBFA)

    public static let dark = ReviewPalette(
        title: RGB(0xEEF1F6), text: RGB(0xD1D3D6), weak: RGB(0x989CA4), faint: RGB(0x82868C), rule: RGB(0x37383D), red: RGB(0xFF6B6B),
        background: RGB(0x0E0E10))
    public static let light = ReviewPalette(
        title: RGB(0x334558), text: RGB(0x334558), weak: RGB(0x9198A0), faint: RGB(0xB8B8B8), rule: RGB(0xD6D9DD), red: RGB(0xFF2C2C),
        background: RGB(0xFFFFFF))

    public func colour(_ tone: ReviewTone) -> RGB {
        switch tone {
        case .title: title
        case .text: text
        case .weak: weak
        case .faint: faint
        case .rule: rule
        case .pool: pool
        case .red: red
        case .onPool: onPool
        case .pale: pale
        }
    }

    /// Asks the terminal for its background colour (OSC 11).
    public static let backgroundQuery = "\u{1B}]11;?\u{1B}\\"

    /// The colour in a terminal's answer to `backgroundQuery`: `rgb:` and three groups of one to
    /// four hex digits. Nil when `reply` holds no such answer.
    public static func background(in reply: [UInt8]) -> RGB? {
        let text = String(decoding: reply, as: UTF8.self)
        guard let start = text.range(of: "]11;rgb:") else { return nil }
        let groups = text[start.upperBound...].prefix { $0.isHexDigit || $0 == "/" }.split(separator: "/")
        guard groups.count == 3 else { return nil }
        var parts = [UInt8]()
        for group in groups {
            guard (1...4).contains(group.count), let value = UInt32(group, radix: 16) else { return nil }
            // The most significant eight bits of however many digits were sent.
            let bits = group.count * 4
            parts.append(UInt8(bits >= 8 ? value >> UInt32(bits - 8) : value << 4 | value))
        }
        return RGB(red: parts[0], green: parts[1], blue: parts[2])
    }

    /// Dark unless the terminal said its background is a light one.
    public static func choose(background: RGB?) -> ReviewPalette {
        guard let background else { return .dark }
        var palette = background.luminance > 0.5 ? light : dark
        palette.background = background
        return palette
    }
}

/// How the name field is drawn, best first: a smooth rounded shape under the text where the
/// terminal draws pictures under text, one row of blue with round caps where it draws those caps
/// itself, one row of blue with half-cell ends anywhere.
public enum ReviewFieldForm: Sendable, Hashable {
    case picture, caps, halves

    public static func choose(mode: TerminalImages.Mode, environment: [String: String]) -> ReviewFieldForm {
        let term = environment["TERM"] ?? "", program = environment["TERM_PROGRAM"] ?? ""
        // Through tmux neither a picture under text nor the caps are sure to arrive.
        guard environment["TMUX"] == nil else { return .halves }
        let drawsUnderText = environment["GHOSTTY_RESOURCES_DIR"] != nil || term.contains("ghostty") || program == "ghostty"
            || environment["KITTY_WINDOW_ID"] != nil || term.contains("kitty")
        if drawsUnderText { return mode == .kitty ? .picture : .caps }
        if environment["WEZTERM_EXECUTABLE"] != nil || program == "WezTerm" { return .caps }
        return .halves
    }
}

/// One frame of the review: lines of coloured text, where the pictures go, and the name field.
public struct ReviewFrame: Sendable, Hashable {
    public struct Tile: Sendable, Hashable {
        /// Rows and columns from the top left of the window, from 0.
        public var row, column, columns, rows: Int
        /// Which face: the first row's are 0 to 5, the second row's 6 to 11.
        public var picture: Int
        /// Marked as someone else: shown faded.
        public var faded: Bool
    }

    public struct Field: Sendable, Hashable {
        public var row, column, width: Int
        /// The field's text, exactly `width` cells with its padding.
        public var cells: [ReviewSpan]
        /// The cell, from the field's left edge, the cursor stands before; nil when no name is being typed.
        public var cursor: Int?
    }

    public var lines: [[ReviewSpan]]
    public var tiles: [Tile] = []
    public var field: Field?

    /// The lines without their colours.
    public var plain: [String] { lines.map { $0.map(\.text).joined() } }

    static func colour(_ span: ReviewSpan, palette: ReviewPalette, on fill: ReviewPalette.RGB? = nil) -> String {
        "\u{1B}[0;\(span.bold ? "1;" : "")38;2;\(palette.colour(span.tone).code)\(fill.map { ";48;2;\($0.code)" } ?? "")m" + span.text
    }

    /// A line as the bytes that draw it, ending with the colours switched off.
    public static func rendered(_ line: [ReviewSpan], palette: ReviewPalette) -> String {
        line.isEmpty ? "" : line.map { $0.text.allSatisfy { $0 == " " } ? "\u{1B}[0m" + $0.text : colour($0, palette: palette) }.joined() + "\u{1B}[0m"
    }

    /// The field's one row of text as the bytes that draw it. As a picture, the text has no
    /// background: the blue shape lies under it. As a row of blue, the first and last cell are the
    /// end pieces, in blue on the terminal's own background.
    public static func rendered(_ field: Field, form: ReviewFieldForm, palette: ReviewPalette) -> String {
        guard form != .picture else { return field.cells.map { colour($0, palette: palette) }.joined() + "\u{1B}[0m" }
        let ends: (left: String, right: String) = form == .caps ? ("\u{E0B6}", "\u{E0B4}") : ("▐", "▌")
        var cells = field.cells
        // The padding gives up its outermost cells to the end pieces.
        if let first = cells.first, first.text.hasPrefix(" ") { cells[0].text.removeFirst() }
        if let last = cells.last, last.text.hasSuffix(" ") { cells[cells.count - 1].text.removeLast() }
        return colour(ReviewSpan(ends.left, .pool), palette: palette) + cells.map { colour($0, palette: palette, on: palette.pool) }.joined()
            + colour(ReviewSpan(ends.right, .pool), palette: palette) + "\u{1B}[0m"
    }

    /// The terminal's own steady bar as the cursor, and its own cursor back.
    public static let barCursor = "\u{1B}[6 q", ownCursor = "\u{1B}[0 q"

    /// Puts the terminal's cursor at the insertion point and shows it, or hides it when no name is being typed.
    public func cursor() -> String {
        guard let field, let cell = field.cursor else { return "\u{1B}[?25l" }
        return "\u{1B}[\(field.row + 1);\(field.column + cell + 1)H\u{1B}[?25h"
    }
}

extension LineEditor {
    /// What Tab would add to the line: the rest of the one known value that starts with what is
    /// typed, or as far as several agree. Nothing unless the cursor is at the end.
    public func suggestion(from values: [String]) -> String {
        let typed = text.lowercased()
        guard !typed.isEmpty, cursor == characters.count else { return "" }
        let matches = values.filter { $0.lowercased().hasPrefix(typed) }.sorted()
        guard var common = matches.first else { return "" }
        for match in matches.dropFirst() { common = String(zip(common, match).prefix { $0.lowercased() == $1.lowercased() }.map(\.0)) }
        return common.count > characters.count ? String(common.dropFirst(characters.count)) : ""
    }
}

extension PeopleReview {
    /// The measures of the screen for a window this wide: a left margin, a column of content at
    /// most 88 cells wide, six tiles with gaps between them, and the name field.
    public struct Geometry: Sendable, Hashable {
        public var margin, content, gap, tile, field: Int

        public init(columns: Int) {
            // At 80 columns the whole line of keys still has to fit, so the margin gives way first.
            margin = columns >= 100 ? 6 : columns >= 84 ? 4 : 2
            content = max(20, min(88, columns - 2 * margin))
            gap = content >= 87 ? 3 : content >= 64 ? 2 : 1
            tile = max(4, min(12, (content - (PeopleReview.shown - 1) * gap) / PeopleReview.shown))
            field = min(58, content)
        }
    }

    /// How many of the 24 cells of the progress line are done.
    static func progress(_ position: Int, of total: Int, cells: Int = 24) -> Int {
        guard total > 0 else { return cells }
        return max(1, min(cells, Int((Double(position) / Double(total) * Double(cells)).rounded())))
    }

    private func header(_ geometry: Geometry, done: Bool) -> [ReviewSpan] {
        let left = [ReviewSpan("●", .pool), ReviewSpan(" pool", .title, bold: true), ReviewSpan("  people", .weak)]
        let count = done ? "" : "\(position) of \(total)  "
        let bar = min(24, max(0, geometry.content - 14 - Self.cells(count) - 2))
        let filled = done ? bar : Self.progress(position, of: total, cells: bar)
        let right = [ReviewSpan(count, .weak), ReviewSpan(String(repeating: "━", count: min(bar, filled)), .pool), ReviewSpan(String(repeating: "─", count: max(0, bar - filled)), .rule)]
        let used = 14 + right.reduce(0) { $0 + Self.cells($1.text) }
        return [.pad(geometry.margin)] + left + [.pad(geometry.content - used)] + right
    }

    /// The keys as one line: the key in the text colour, what it does in the weak grey, four spaces
    /// between them, as many from the left as fit.
    static func keys(_ items: [(key: String, label: String)], width: Int) -> [ReviewSpan] {
        var spans = [ReviewSpan](), used = 0
        for item in items {
            let cost = (spans.isEmpty ? 0 : 4) + cells(item.key) + 1 + cells(item.label)
            guard used + cost <= width else { break }
            if !spans.isEmpty { spans.append(.pad(4)) }
            spans += [ReviewSpan(item.key, .text), ReviewSpan(" " + item.label, .weak)]
            used += cost
        }
        return spans
    }

    /// The name field's cells: three cells of padding, the typed text in white, the suggested rest
    /// in the paler blue, and a pale `tab` at the right edge while the text stays two cells clear of it.
    static func field(typed: String, cursor: Int?, suggestion: String, placeholder: String, width: Int) -> (cells: [ReviewSpan], cursor: Int?) {
        let room = max(1, width - 6)
        // A name longer than the field shows its end, where the cursor is.
        var shown = Array(typed), before = cursor ?? shown.count
        while cells(String(shown)) > room, !shown.isEmpty {
            shown.removeFirst()
            before = max(0, before - 1)
        }
        let typedCells = cells(String(shown))
        let hint = typed.isEmpty && suggestion.isEmpty ? placeholder : suggestion
        let rest = clipped(hint, to: room - typedCells), textCells = typedCells + cells(rest)
        let tab = !suggestion.isEmpty && 3 + textCells + 2 <= width - 6 ? "tab" : ""
        let spans = [ReviewSpan.pad(3), ReviewSpan(String(shown), .onPool, bold: true), ReviewSpan(rest, .pale), .pad(width - 6 - textCells - tab.count), ReviewSpan(tab, .pale), .pad(3)]
        return (spans.filter { !$0.text.isEmpty }, cursor == nil ? nil : 3 + cells(String(shown.prefix(before))))
    }

    /// The screen for a window of `columns` by `rows` cells. With `pictures`, room is left for the
    /// tiles, as many rows as the window allows; without, or in a window too short, the faces are
    /// only a key away as a sheet.
    public func frame(columns: Int, rows: Int, pictures: Bool) -> ReviewFrame {
        let geometry = Geometry(columns: columns), margin = ReviewSpan.pad(geometry.margin)
        func line(_ spans: ReviewSpan...) -> [ReviewSpan] { [margin] + spans }
        var frame = ReviewFrame(lines: [])
        var blank: [[ReviewSpan]] { [[]] }
        func footer() -> [[ReviewSpan]] {
            guard let message else { return [line(ReviewSpan("Every answer is saved as you go.", .faint))] }
            return Self.wrapped(Output.terminalSafe(message), to: geometry.content).prefix(2).map { line(ReviewSpan($0, .weak)) }
        }
        /// One row of tiles starting at the line count so far, and the blank lines that hold its place.
        func tiles(_ count: Int, tileRows: Int, band: Int, faded: Set<Int> = []) -> [[ReviewSpan]] {
            let width = min(geometry.tile, tileRows * 2)
            for index in 0..<count {
                frame.tiles.append(.init(
                    row: frame.lines.count, column: geometry.margin + index * (width + geometry.gap), columns: width, rows: tileRows,
                    picture: band * Self.shown + index, faded: faded.contains(index)))
            }
            return [[ReviewSpan]](repeating: [], count: tileRows)
        }

        switch screen {
        case .who(let card):
            // The mock's rhythm when the window has the rows for it; one blank row between parts when not.
            let ideal = pictures ? geometry.tile / 2 : 0
            let roomy = rows >= 19 + ideal
            let tileRows = roomy ? ideal : max(0, min(ideal, rows - 13))
            let shows = tileRows >= 2
            frame.lines += blank + [header(geometry, done: false)] + blank + (roomy ? blank : [])
            frame.lines += [line(ReviewSpan("Who is this?", .title, bold: true))]
            frame.lines += [line(ReviewSpan("\(card.group.photos) photo\(card.group.photos == 1 ? "" : "s") that look like one person", .weak))]
            frame.lines += blank
            if shows {
                frame.lines += tiles(card.faces.count, tileRows: tileRows, band: 0, faded: card.removed)
                let width = min(geometry.tile, tileRows * 2)
                var numbers = [margin]
                for index in card.faces.indices {
                    let marked = card.removed.contains(index), text = marked ? "× \(index + 1)" : "\(index + 1)"
                    let left = (width - text.count) / 2
                    numbers += [.pad((index == 0 ? 0 : geometry.gap) + left)]
                    numbers += [ReviewSpan(text, marked ? .red : index == card.selected ? .title : .faint, bold: index == card.selected && !marked)]
                    numbers += [.pad(width - left - text.count)]
                }
                frame.lines += [numbers]
            }
            frame.lines += [[ReviewSpan]](repeating: [], count: roomy ? 3 : 1)
            let likeness = card.group.looksLike.map { Output.terminalSafe($0.name) } ?? ""
            let field = Self.field(
                typed: card.name.text, cursor: card.typing ? card.name.cursor : nil,
                suggestion: card.typing ? card.name.suggestion(from: names) : likeness, placeholder: "Type a name", width: geometry.field)
            frame.field = .init(row: frame.lines.count, column: geometry.margin, width: geometry.field, cells: field.cells, cursor: field.cursor)
            frame.lines += blank + [[ReviewSpan]](repeating: [], count: roomy ? 3 : 1)
            let marking = card.selected.map { "\($0 + 1) r" } ?? card.removed.max().map { "\($0 + 1) r" } ?? "1-\(card.faces.count) r"
            var items: [(key: String, label: String)] = card.typing
                ? [("enter", "save")] + (field.cells.contains { $0.text == "tab" } ? [("tab", "accept")] : []) + [("esc", "cancel")]
                : [("n", "name"), ("s", "skip"), ("x", "not someone")] + (shows ? [(marking, "not this one")] : []) + [("u", "undo"), ("q", "quit")]
            if !card.typing, !shows { items.insert(("o", "open the faces"), at: 3) }
            frame.lines += [[margin] + Self.keys(items, width: geometry.content)] + blank + footer()
        case .same(let pair):
            let ideal = pictures ? geometry.tile / 2 : 0
            let roomy = rows >= 14 + 2 * ideal
            let tileRows = roomy ? ideal : max(0, min(ideal, (rows - 11) / 2))
            let shows = tileRows >= 2
            frame.lines += blank + [header(geometry, done: false)] + blank + (roomy ? blank : [])
            frame.lines += [line(ReviewSpan("Same person?", .title, bold: true))]
            let name = Output.terminalSafe(pair.likeness.name)
            frame.lines += [line(ReviewSpan(shows ? "\(pair.group.photos) photos above, \(name) below" : "A group of \(pair.group.photos) photos, and \(name)", .weak))]
            frame.lines += blank
            if shows {
                frame.lines += tiles(pair.groupFaces.count, tileRows: tileRows, band: 0) + blank
                frame.lines += tiles(pair.personFaces.count, tileRows: tileRows, band: 1) + blank
            }
            frame.lines += roomy ? blank : []
            let items: [(key: String, label: String)] = [("y", "same person"), ("n", "different"), ("s", "not sure")]
                + (shows ? [] : [("o", "open the faces")]) + [("u", "undo"), ("q", "quit")]
            frame.lines += [[margin] + Self.keys(items, width: geometry.content)] + blank + footer()
        case .finished:
            frame.lines += blank + [header(geometry, done: true)] + blank + blank
            frame.lines += [line(ReviewSpan("Nothing left to ask.", .title, bold: true))]
            frame.lines += [line(ReviewSpan("Every group has an answer, or was skipped.", .weak))] + blank + blank
            frame.lines += [[margin] + Self.keys([("u", "undo"), ("q", "quit")], width: geometry.content)] + blank + footer()
        }
        return frame
    }
}
